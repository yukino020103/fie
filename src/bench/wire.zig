//! Frame boundaries are byte offsets, not PTY read boundaries. A single
//! read may finish several updates, all with the same receipt timestamp.
const std = @import("std");
const Pty = @import("pty.zig");
const vt = @import("vt.zig");

pub const Wire = @This();
const probe_timeout = 500 * std.time.ns_per_ms;

/// Captured child output with the original read boundaries. Handshake rules
/// depend on read boundaries, so replay keeps them when splitting a stream.
pub const Capture = struct {
    bytes: std.ArrayList(u8) = .empty,
    chunks: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *Capture) void {
        self.bytes.deinit(std.heap.page_allocator);
        self.chunks.deinit(std.heap.page_allocator);
    }

    fn record(self: *Capture, data: []const u8) !void {
        try self.bytes.appendSlice(std.heap.page_allocator, data);
        try self.chunks.append(std.heap.page_allocator, data.len);
    }

    pub fn views(self: *const Capture, allocator: std.mem.Allocator) ![][]const u8 {
        const result = try allocator.alloc([]const u8, self.chunks.items.len);
        var pos: usize = 0;
        for (self.chunks.items, 0..) |len, i| {
            result[i] = self.bytes.items[pos .. pos + len];
            pos += len;
        }
        return result;
    }
};

pub const Decision = struct {
    frame_end: usize,
    frames: usize,
};

buf: [16384]u8 = undefined,
offset: usize = 0,
len: usize = 0,
received: u64 = 0,
bytes: usize = 0,
query_deadline: ?u64 = null,
ready: bool = false,
withhold: bool = false,
capture: ?*Capture = null,

/// Feed one terminal byte through the shared handshake and frame logic.
/// Returns true when a synchronized update closes.
fn feedByte(
    self: *Wire,
    child: ?*Pty,
    screen: *vt.Screen,
    byte: u8,
    start: u64,
    small: bool,
    deadline: u64,
    awaiting_paste: bool,
) !bool {
    switch (try screen.feed(byte)) {
        .none => return false,
        .reply => |reply| {
            if (child) |c| try c.write(reply, self.query_deadline orelse deadline);
            return false;
        },
        .da1 => {
            if (self.query_deadline != null or self.ready) return error.RepeatedHandshake;
            // Bytes queued behind DA1 were written before the runner could
            // reply. Reject them even when a later read finishes a bracketed
            // paste enable whose prefix appeared here.
            if (self.offset < self.len) return error.TrailingAfterDA1;
            self.query_deadline = @min(deadline, self.received + probe_timeout);
            if (!self.withhold) {
                if (child) |c| try c.write("\x1b[?62;22c", self.query_deadline.?);
            }
            return false;
        },
        .paste_enabled => {
            // A reply cannot account for output already in the DA1 read.
            // Large files can take over a second to open before DA1.
            if (!awaiting_paste or self.ready or self.withhold or !screen.paste_enabled or
                (small and self.received - start >= std.time.ns_per_s)) return error.InvalidHandshake;
            self.ready = true;
            self.query_deadline = null;
            return false;
        },
        .frame => {
            if (!self.ready) return error.MissingHandshake;
            if (!screen.paste_enabled) return error.InvalidHandshake;
            return true;
        },
    }
}

pub fn next(self: *Wire, child: *Pty, screen: *vt.Screen, start: u64, timeout: u64, small: bool) !u64 {
    while (true) {
        const deadline = self.query_deadline orelse start + timeout;
        if (self.offset == self.len) {
            self.len = child.read(&self.buf, deadline) catch |err| {
                if (err == error.Timeout and self.query_deadline != null) return error.HandshakeTimeout;
                return err;
            };
            self.received = Pty.now();
            self.bytes += self.len;
            self.offset = 0;
            if (self.received > deadline) return if (self.query_deadline != null) error.HandshakeTimeout else error.Timeout;
            if (self.capture) |capture| try capture.record(self.buf[0..self.len]);
        }
        const awaiting_paste = self.query_deadline != null;
        while (self.offset < self.len) {
            const byte = self.buf[self.offset];
            self.offset += 1;
            if (try self.feedByte(child, screen, byte, start, small, deadline, awaiting_paste)) {
                if (self.received < start) continue;
                return self.received - start;
            }
        }
    }
}

/// M1 wait: accept the first frame whose visible state matches the expected
/// state, skipping preliminary frames. Any bytes already queued after that
/// reset are unexpected trailing output and are rejected without waiting for
/// silence, even if they contain another complete frame.
pub fn expect(self: *Wire, child: *Pty, screen: *vt.Screen, start: u64, timeout: u64, small: bool, context: anytype) !u64 {
    var mismatch: ?anyerror = null;
    while (true) {
        const elapsed = self.next(child, screen, start, timeout, small) catch |err| {
            if (err == error.Timeout) {
                if (screen.sync_open) return error.IncompleteFrame;
                if (mismatch) |reason| return reason;
            }
            return err;
        };
        context.check(screen) catch |err| {
            mismatch = err;
            continue;
        };
        if (self.offset != self.len) return error.UnexpectedTrailingOutput;
        // Do not sleep for silence. Reject output already queued by the child,
        // even when the reset landed exactly at the end of the read buffer.
        var fds = [_]std.posix.pollfd{.{ .fd = child.master, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 0) != 0) return error.UnexpectedTrailingOutput;
        return elapsed;
    }
}

/// Replay captured output through the same wire decisions with synthetic read
/// boundaries. The returned decision identifies the accepted frame's byte
/// offset and the number of frames seen before it, so split replays can be
/// compared byte for byte.
pub fn replay(self: *Wire, screen: *vt.Screen, chunks: []const []const u8, start: u64, small: bool, context: anytype) !Decision {
    var total: usize = 0;
    var frames: usize = 0;
    var mismatch: ?anyerror = null;
    for (chunks, 0..) |chunk, chunk_index| {
        if (chunk.len > self.buf.len) return error.OutputTooLarge;
        if (self.offset != self.len) return error.InternalState;
        @memcpy(self.buf[0..chunk.len], chunk);
        self.offset = 0;
        self.len = chunk.len;
        self.received = start;
        self.bytes += chunk.len;
        const awaiting_paste = self.query_deadline != null;
        while (self.offset < self.len) {
            const byte = self.buf[self.offset];
            self.offset += 1;
            if (try self.feedByte(null, screen, byte, start, small, start, awaiting_paste)) {
                frames += 1;
                context.check(screen) catch |err| {
                    mismatch = err;
                    continue;
                };
                if (self.offset != self.len or chunk_index + 1 != chunks.len) return error.UnexpectedTrailingOutput;
                return .{ .frame_end = total + self.offset, .frames = frames };
            }
        }
        total += chunk.len;
    }
    if (screen.sync_open) return error.IncompleteFrame;
    if (mismatch) |reason| return reason;
    return error.MissingExpectedFrame;
}

const Probes = "\x1b[?1049h\x1b[?1016$p\x1b[?2027$p\x1b[?2031$p\x1b[?5522$p\x1b[6n\x1b[6n\x1b[c";
const Paste = "\x1b[?2004h";
const FrameB = "\x1b[?2026h\x1b[2;3HB\x1b[3;4HC\x1b[?2026l";
const FrameA = "\x1b[?2026h\x1b[2;3HA\x1b[?2026l";

const ExpectAny = struct {
    fn check(_: ExpectAny, _: *const vt.Screen) !void {}
};

const ExpectA = struct {
    fn check(_: ExpectA, screen: *const vt.Screen) !void {
        if (screen.chars[1][2] != 'A' or screen.chars[2][3] != 'C') return error.NotReady;
    }
};

test "coalesced updates expose each committed state, not the last state twice" {
    var wire: Wire = .{ .ready = true, .received = 100 };
    const stream = "\x1b[?2026hA\x1b[?2026l\x1b[?2026h\x1b[HB\x1b[?2026l";
    @memcpy(wire.buf[0..stream.len], stream);
    wire.len = stream.len;
    var screen: vt.Screen = .{ .paste_enabled = true };
    var pty = try Pty.open();
    defer pty.deinit();
    for ("AB") |c| {
        try std.testing.expectEqual(@as(u64, 20), try wire.next(&pty, &screen, 80, 100, false));
        try std.testing.expectEqual(c, screen.chars[0][0]);
    }
}

test "DA1 rejects bytes remaining in its read, including a fragmented paste enable" {
    var screen: vt.Screen = .{};
    var wire: Wire = .{};
    const fragmented = [_][]const u8{ Probes ++ "\x1b[?20", "04h", FrameB };
    try std.testing.expectError(error.TrailingAfterDA1, wire.replay(&screen, &fragmented, 100, true, ExpectAny{}));

    screen = .{};
    wire = .{};
    const same_read = [_][]const u8{ Probes ++ Paste, FrameB };
    try std.testing.expectError(error.TrailingAfterDA1, wire.replay(&screen, &same_read, 100, true, ExpectAny{}));

    // Fragmenting the DA1 query itself stays valid when the final byte ends its
    // own read; the paste enable then arrives in a later read.
    screen = .{};
    wire = .{};
    const split = Probes.len - 1;
    const split_query = [_][]const u8{ Probes[0..split], Probes[split..], Paste ++ FrameA };
    const decision = try wire.replay(&screen, &split_query, 100, true, ExpectAny{});
    try std.testing.expectEqual(Probes.len + Paste.len + FrameA.len, decision.frame_end);
}

test "expect skips preliminary frames and rejects queued trailing output including another final frame" {
    var screen: vt.Screen = .{};
    var wire: Wire = .{};
    const separate = [_][]const u8{ Probes, Paste ++ FrameB, FrameA };
    const decision = try wire.replay(&screen, &separate, 100, true, ExpectA{});
    try std.testing.expectEqual(@as(usize, 2), decision.frames);
    try std.testing.expectEqual(Probes.len + Paste.len + FrameB.len + FrameA.len, decision.frame_end);

    screen = .{};
    wire = .{};
    const coalesced = [_][]const u8{ Probes, Paste ++ FrameB ++ FrameA };
    const same = try wire.replay(&screen, &coalesced, 100, true, ExpectA{});
    try std.testing.expectEqual(decision.frame_end, same.frame_end);

    screen = .{};
    wire = .{};
    const trailing = [_][]const u8{ Probes, Paste ++ FrameB ++ FrameA ++ FrameA };
    try std.testing.expectError(error.UnexpectedTrailingOutput, wire.replay(&screen, &trailing, 100, true, ExpectA{}));

    screen = .{};
    wire = .{};
    const queued = [_][]const u8{ Probes, Paste ++ FrameB ++ FrameA, FrameA };
    try std.testing.expectError(error.UnexpectedTrailingOutput, wire.replay(&screen, &queued, 100, true, ExpectA{}));

    screen = .{};
    wire = .{};
    const truncated = [_][]const u8{ Probes, Paste ++ FrameA[0 .. FrameA.len - 1] };
    try std.testing.expectError(error.IncompleteFrame, wire.replay(&screen, &truncated, 100, true, ExpectA{}));

    screen = .{};
    wire = .{};
    const preliminary_only = [_][]const u8{ Probes, Paste ++ FrameB };
    try std.testing.expectError(error.NotReady, wire.replay(&screen, &preliminary_only, 100, true, ExpectA{}));
}
