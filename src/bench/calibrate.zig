const std = @import("std");
const Pty = @import("pty.zig");
const vt = @import("vt.zig");
const Executable = @import("executable.zig").Executable;
const linux = std.os.linux;
const timeout = 5 * std.time.ns_per_s;

const Shape = enum { small, full, split };
const shapes = [_]Shape{ .small, .full, .split };
pub const Pair = struct { shape: Shape, online_ns: u64, drain_ns: u64 };

const begin = "\x1b[?2026h\x1b[m";
const end = "\x1b[?2026l";
const small = begin ++ "\x1b[8;9H\x1b[38:5:196m\x1b[48:5:24mabcdefgh" ++ end;
const full = blk: {
    @setEvalBranchQuota(50000);
    var buf: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    out.writeAll(begin) catch unreachable;
    for (0..vt.rows) |row| {
        out.print("\x1b[{d};1H\x1b[38:5:{d}m", .{ row + 1, 16 + row * 5 }) catch unreachable;
        out.splatByteAll('a' + @as(u8, row % 26), vt.cols) catch unreachable;
    }
    out.writeAll(end) catch unreachable;
    break :blk buf[0..out.end].*;
};

pub fn child(io: std.Io) !void {
    // Use the kernel layout for both calls, including when linked to libc.
    var term: std.posix.termios = undefined;
    if (linux.tcgetattr(0, &term) != 0) return error.GetTermios;
    term.iflag = .{};
    term.oflag = .{};
    term.lflag = .{};
    term.cc[@backingInt(std.posix.V.MIN)] = 1;
    term.cc[@backingInt(std.posix.V.TIME)] = 0;
    if (linux.tcsetattr(0, .FLUSH, &term) != 0) return error.SetTermios;
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, "R");
    var command: [1]u8 = undefined;
    while (true) {
        _ = try std.Io.File.stdin().readStreaming(io, &.{&command});
        switch (command[0]) {
            's' => try stdout.writeStreamingAll(io, small),
            'f' => try stdout.writeStreamingAll(io, &full),
            'p' => {
                // Split the same redraw across writes, including inside the
                // reset. The PTY can still coalesce writes into one read.
                try stdout.writeStreamingAll(io, full[0..2048]);
                try stdout.writeStreamingAll(io, full[2048 .. full.len - 1]);
                try stdout.writeStreamingAll(io, full[full.len - 1 ..]);
            },
            else => return error.InvalidCommand,
        }
    }
}

pub const Progress = struct {
    stage: []const u8 = "open",
    completed: usize = 0,
    shape: ?Shape = null,
    online: ?bool = null,
    bytes: usize = 0,
    elapsed_ns: u64 = 0,
    exit_status: ?u32 = null,
    failure: ?[]const u8 = null,
};

fn diagnostic(progress: *const Progress, stage: []const u8, reason: []const u8) void {
    const shape: []const u8 = if (progress.shape) |shape| @tagName(shape) else "none";
    const path: []const u8 = if (progress.online) |online| (if (online) "online" else "drain") else "none";
    std.debug.print("calibration {s}: {s} shape={s} path={s} bytes={d} elapsed_ns={d} completed={d} status={?d}\n", .{
        stage, reason, shape, path, progress.bytes, progress.elapsed_ns, progress.completed, progress.exit_status,
    });
}

fn measure(pty: *Pty, shape: Shape, online: bool, progress: *Progress) !u64 {
    progress.shape = shape;
    progress.online = online;
    progress.bytes = 0;
    progress.elapsed_ns = 0;
    const expected: []const u8 = if (shape == .small) small else &full;
    const cmd = "sfp"[@backingInt(shape)];
    var collected: [16384]u8 = undefined;
    var screen: vt.Screen = .{};
    var total: usize = 0;
    const start = Pty.now();
    errdefer {
        progress.bytes = total;
        progress.elapsed_ns = Pty.now() - start;
    }
    const deadline = start + timeout;
    try pty.write(&.{cmd}, deadline);
    while (true) {
        const n = try pty.read(collected[total..], deadline);
        const received = Pty.now();
        const previous = total;
        total += n;
        if (received > deadline) return error.Timeout;
        if (total > expected.len) return error.TrailingOutput;
        if (online) {
            for (collected[previous..total], previous + 1..) |b, index| {
                const event = try screen.feed(b);
                if (index == expected.len) {
                    if (event != .frame) return error.IncompleteFrame;
                } else if (event != .none) return error.UnexpectedEvent;
            }
        }
        if (total == expected.len) {
            if (!std.mem.eql(u8, collected[0..total], expected)) return error.PayloadMismatch;
            progress.bytes = total;
            progress.elapsed_ns = received - start;
            return received - start;
        }
    }
}

pub fn run(exe: Executable, cwd: [:0]const u8, pairs: []Pair, progress: *Progress) !void {
    const start = Pty.now();
    errdefer if (progress.shape == null) {
        progress.elapsed_ns = Pty.now() - start;
    };
    var pty = try Pty.open();
    defer {
        pty.deinit();
        progress.exit_status = pty.exit_status;
        if (progress.completed == pairs.len and !pty.cleanup_killed) {
            progress.failure = if (pty.exit_status == null) "UnreapedChild" else "UnexpectedExit";
            progress.elapsed_ns = Pty.now() - start;
            progress.stage = "cleanup";
            diagnostic(progress, progress.stage, progress.failure.?);
        }
    }
    progress.stage = "spawn";
    try pty.spawn(exe, "--child", cwd);
    progress.stage = "ready";
    var ready: [1]u8 = undefined;
    progress.bytes = try pty.read(&ready, start + timeout);
    if (ready[0] != 'R') return error.InvalidReady;
    progress.stage = "measure";
    for (pairs, 0..) |*pair, i| {
        const shape = shapes[i % shapes.len];
        const online_first = i / shapes.len % 2 == 0;
        const first = try measure(&pty, shape, online_first, progress);
        const second = try measure(&pty, shape, !online_first, progress);
        progress.completed += 1;
        pair.* = .{
            .shape = shape,
            .online_ns = if (online_first) first else second,
            .drain_ns = if (online_first) second else first,
        };
    }
}

test "a full redraw covers the last terminal cell without premature completion" {
    var screen: vt.Screen = .{};
    for (full[0 .. full.len - 1]) |byte| try std.testing.expect(try screen.feed(byte) == .none);
    try std.testing.expect(try screen.feed('l') == .frame);
    try std.testing.expectEqual(@as(u8, 'n'), screen.chars[39][119]);
    try std.testing.expectEqual(@as(u16, 211), screen.fg[39][119]);
}
