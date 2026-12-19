const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const Key = @import("fie").key.Key;

pub const Panic = vaxis.Panic;

const Input = union(enum) {
    key_press: vaxis.Key, // native Windows reader
    translated: Event,
    winsize: vaxis.Winsize,
    paste: []const u8,
    background: void,
    input_discarded: void,
};

const WakeState = enum { idle, pending };

pub const Event = union(enum) {
    key: Key,
    resize: struct { width: u16, height: u16 },
    /// A single key that produced more than one Unicode scalar.
    text: []const u8,
    /// Never interpret pasted bytes as key bindings.
    paste: []const u8,
    /// Background state changed. This is an internal redraw opportunity.
    background: void,
    /// An oversized or malformed sequence was skipped.
    input_discarded: void,
};

const DiscardKind = enum { csi, string, osc, paste };

const Frame = union(enum) {
    /// More bytes are needed; the sequence cannot fill the buffer.
    wait,
    /// More bytes are needed for a CSI or string that can fill the buffer.
    incomplete: DiscardKind,
    /// More bytes are needed for an X10 mouse report; the poll timeout
    /// discards the partial report.
    x10_wait,
    /// A malformed or aborted unit to skip without parsing.
    discard: usize,
    /// A complete unit to parse.
    unit: usize,
};

/// Frame a legacy X10 mouse report, `ESC [ M Cb Cx Cy`. A payload byte below
/// 0x20 must not reach Vaxis, which subtracts 32 from the position bytes.
fn frameX10(input: []const u8) Frame {
    std.debug.assert(input.len >= 3 and input[0] == 0x1b and input[1] == '[' and input[2] == 'M');
    var malformed = false;
    var i: usize = 3;
    while (i < input.len and i < 6) : (i += 1) {
        const b = input[i];
        if (b == 0x1b) return .{ .discard = i };
        if (b == 0x18 or b == 0x1a) return .{ .discard = i + 1 };
        if (b < 0x20) malformed = true;
    }
    if (input.len < 6) return .x10_wait;
    if (malformed) return .{ .discard = 6 };
    return .{ .unit = 6 };
}

fn frameCsi(input: []const u8) Frame {
    if (input.len >= 3 and input[2] == 'M') return frameX10(input);
    var ignore = false;
    var i: usize = 2;
    while (i < input.len) : (i += 1) {
        const b = input[i];
        if (b == 0x1b) return .{ .discard = i };
        if (b == 0x18 or b == 0x1a) return .{ .discard = i + 1 };
        if (b >= 0x40 and b <= 0x7e)
            return if (ignore) .{ .discard = i + 1 } else .{ .unit = i + 1 };
        if (b >= 0x20 and b <= 0x3f) continue;
        ignore = true;
    }
    return .{ .incomplete = .csi };
}

fn frameString(input: []const u8, kind: DiscardKind) Frame {
    var i: usize = 2;
    while (i < input.len) : (i += 1) {
        const b = input[i];
        if (kind == .osc and b == 0x07) return .{ .unit = i + 1 };
        if (b == 0x18 or b == 0x1a) return .{ .discard = i + 1 };
        if (b == 0x1b) {
            if (i + 1 >= input.len) return .{ .incomplete = kind };
            if (input[i + 1] == '\\') return .{ .unit = i + 2 };
            return .{ .discard = i };
        }
    }
    return .{ .incomplete = kind };
}

/// Frame one escape unit starting at `input[0]` (ESC) by VT500 rules.
fn frameEscape(input: []const u8) Frame {
    std.debug.assert(input.len >= 2 and input[0] == 0x1b);
    return switch (input[1]) {
        '[' => frameCsi(input),
        ']' => frameString(input, .osc),
        'P', 'X', '^', '_' => frameString(input, .string),
        'O' => if (input.len < 3) .wait else switch (input[2]) {
            // Another sequence or a cancel interrupts it, as in CSI.
            0x1b => .{ .discard = 2 },
            0x18, 0x1a => .{ .discard = 3 },
            else => .{ .unit = 3 },
        },
        // Wait to tell Alt-Esc from an alt-prefixed CSI or SS3.
        0x1b => if (input.len == 2) .wait else if (input[2] == '[' or input[2] == 'O')
            switch (frameEscape(input[1..])) {
                .wait => .wait,
                .incomplete => |kind| .{ .incomplete = kind },
                .x10_wait => .x10_wait,
                .discard => |len| .{ .discard = len + 1 },
                .unit => |len| .{ .unit = len + 1 },
            }
        else
            .{ .unit = 2 },
        else => .{ .unit = 2 },
    };
}

/// Turns terminal bytes into Vaxis events while framing escape units,
/// buffering incomplete ones and skipping oversized or malformed ones.
const Decoder = struct {
    parser: vaxis.Parser,
    allocator: std.mem.Allocator,
    bytes: [4096]u8 = undefined,
    pending: usize = 0,
    discard: ?DiscardKind = null,
    /// Cached position in `bytes` of the next ESC after the current ground
    /// key, or null when `bytes[pos + 1..clean_end]` is known ESC-free.
    esc_at: ?usize = null,
    clean_end: usize = 0,
    scan_examined: usize = 0,
    /// Set when `process` stops at a partial X10 mouse report. Its timeout
    /// applies under every keyboard protocol, unlike the Escape wait.
    x10_waiting: bool = false,
    /// Pieces of a paste that Vaxis delivered before its end marker.
    paste_text: std.ArrayList(u8) = .empty,

    fn init(allocator: std.mem.Allocator, cursor_position_requests: ?*vaxis.Parser.CursorPositionRequests) Decoder {
        return .{
            .parser = .{ .cursor_position_requests = cursor_position_requests },
            .allocator = allocator,
        };
    }

    fn deinit(self: *Decoder) void {
        self.parser.deinit();
        self.paste_text.deinit(self.allocator);
    }

    fn resetParser(self: *Decoder) void {
        self.paste_text.clearAndFree(self.allocator);
        const requests = self.parser.cursor_position_requests;
        self.parser.deinit();
        self.parser = .{ .cursor_position_requests = requests };
    }

    /// Vaxis splits a paste longer than its `paste_limit` into pieces. Join
    /// them so the editor applies one paste as one edit. Takes ownership of
    /// `piece`, which the parser allocated with `allocator`. If joining runs
    /// out of memory, the paste is reported as discarded and skipped to its end.
    fn joinPaste(self: *Decoder, sink: anytype, piece: []const u8) !void {
        const more = self.parser.paste != null;
        if (self.paste_text.capacity == 0) {
            if (!more) return sink.emit(.{ .paste = piece });
            // The parser handed over this allocation; reuse it.
            self.paste_text = .fromOwnedSlice(@constCast(piece));
            return;
        }
        joined: {
            defer self.allocator.free(piece);
            self.paste_text.appendSlice(self.allocator, piece) catch break :joined;
            if (more) return;
            const text = self.paste_text.toOwnedSlice(self.allocator) catch break :joined;
            return sink.emit(.{ .paste = text });
        }
        self.paste_text.clearAndFree(self.allocator);
        if (more) {
            self.resetParser();
            self.discard = .paste;
        }
        try sink.discarded();
    }

    /// Report a parser rejection and skip `len` bytes without parsing them.
    fn reject(self: *Decoder, sink: anytype, pos: *usize, len: usize) !void {
        self.resetParser();
        try sink.discarded();
        pos.* += len;
    }

    /// Feed a chunk to `sink`, which must provide `emit(vaxis.Event)` and
    /// `discarded()`. Event text borrows `bytes` only until `emit` returns.
    /// A trailing lone ESC stays pending when `hold_escape` is true or more
    /// of the chunk remains, so the caller can poll for continuation bytes.
    /// Feeding an empty chunk with `hold_escape` false is a poll timeout: a
    /// pending ESC ends a discard and becomes an Esc key press.
    /// Returns whether the next byte or a poll timeout can complete a
    /// pending escape unit.
    fn feed(self: *Decoder, chunk: []const u8, sink: anytype, hold_escape: bool) !bool {
        const timed_out = chunk.len == 0 and !hold_escape;
        var rest = chunk;
        while (true) {
            if (rest.len != 0) {
                const space = self.bytes.len - self.pending;
                if (space == 0) {
                    _ = try self.process(sink, true, timed_out);
                    continue;
                }
                const n = @min(space, rest.len);
                @memcpy(self.bytes[self.pending..][0..n], rest[0..n]);
                self.pending += n;
                rest = rest[n..];
            }
            const awaiting = try self.process(sink, hold_escape or rest.len != 0, timed_out);
            if (rest.len == 0) return awaiting;
        }
    }

    /// Parse pending input, returning whether the next byte or the poll
    /// timeout can complete a pending escape unit.
    fn process(self: *Decoder, sink: anytype, hold_escape: bool, timed_out: bool) !bool {
        self.x10_waiting = false;
        var pos: usize = 0;
        var awaiting = false;
        scan: while (pos < self.pending) {
            if (self.discard != null) {
                const before = pos;
                pos = self.scanDiscard(pos, timed_out);
                if (self.discard != null and pos == before) {
                    awaiting = self.discard.? != .paste and self.pending - pos == 1;
                    break :scan;
                }
                continue;
            }
            const input = self.bytes[pos..self.pending];
            if (self.parser.paste != null) {
                const result = self.parser.parse(input, self.allocator) catch {
                    // A failing paste leaves its body still to come; skip it
                    // to its end rather than type it.
                    self.resetParser();
                    try sink.discarded();
                    self.discard = .paste;
                    continue;
                };
                if (result.n == 0) {
                    awaiting = input.len == 1;
                    break :scan;
                }
                pos += result.n;
                if (result.event) |event| {
                    if (event == .paste) try self.joinPaste(sink, event.paste) else try sink.emit(event);
                }
                continue;
            }
            if (input[0] != 0x1b) {
                const end: usize = blk: {
                    if (self.esc_at) |at| {
                        if (at >= pos + 1) break :blk at - pos + 1;
                        self.esc_at = null;
                    }
                    var i = @max(pos + 1, self.clean_end);
                    var found: ?usize = null;
                    while (i < self.pending) : (i += 1) {
                        if (builtin.is_test) self.scan_examined += 1;
                        if (self.bytes[i] == 0x1b) {
                            found = i;
                            break;
                        }
                    }
                    if (found) |at| {
                        self.esc_at = at;
                        self.clean_end = at;
                        break :blk at - pos + 1;
                    }
                    self.clean_end = self.pending;
                    break :blk input.len;
                };
                const result = self.parser.parse(input[0..end], self.allocator) catch {
                    try self.reject(sink, &pos, 1);
                    continue;
                };
                if (result.n == 0) {
                    if (input.len == self.bytes.len) {
                        try self.reject(sink, &pos, 1);
                        continue;
                    }
                    awaiting = false;
                    break :scan;
                }
                if (result.event) |event| try sink.emit(event);
                pos += result.n;
                continue;
            }
            if (input.len == 1) {
                if (hold_escape) {
                    awaiting = true;
                    break :scan;
                }
                const result = self.parser.parse(input, self.allocator) catch {
                    try self.reject(sink, &pos, 1);
                    continue;
                };
                if (result.event) |event| try sink.emit(event);
                pos += result.n;
                continue;
            }
            if (input[1] >= 0x80) {
                const result = self.parser.parse(input, self.allocator) catch {
                    try self.reject(sink, &pos, 1);
                    continue;
                };
                if (result.n == 0) {
                    awaiting = false;
                    break :scan;
                }
                if (result.event) |event| try sink.emit(event);
                pos += result.n;
                continue;
            }
            const frame: Frame = switch (frameEscape(input)) {
                .wait => frame_wait: {
                    if (!timed_out) {
                        awaiting = true;
                        break :scan;
                    }
                    // After the timeout, ESC and its next byte are an Alt
                    // key. Vaxis would keep waiting for SS3's last byte.
                    if (input[1] == 'O') {
                        try sink.emit(.{ .key_press = .{ .codepoint = 'O', .mods = .{ .alt = true } } });
                        pos += 2;
                        continue;
                    }
                    break :frame_wait .{ .unit = 2 };
                },
                else => |frame| frame,
            };
            switch (frame) {
                .wait => unreachable,
                .incomplete => |kind| {
                    const trailing_esc = (kind == .osc or kind == .string) and input[input.len - 1] == 0x1b;
                    if (input.len != self.bytes.len) {
                        if (!trailing_esc) {
                            awaiting = false;
                            break :scan;
                        }
                        // A trailing ESC could start ST or be a lone Esc key.
                        if (!timed_out) {
                            awaiting = true;
                            break :scan;
                        }
                        // The string was interrupted: discard its bytes and
                        // deliver ESC as its own key.
                        try sink.discarded();
                        pos = self.pending - 1;
                        continue;
                    }
                    self.discard = kind;
                    try sink.discarded();
                    if ((kind == .osc or kind == .string) and input[input.len - 1] == 0x1b) {
                        pos = self.pending - 1;
                    } else {
                        pos = self.pending;
                    }
                    continue;
                },
                .x10_wait => {
                    if (!timed_out) {
                        awaiting = true;
                        self.x10_waiting = true;
                        break :scan;
                    }
                    // A partial X10 report timed out; never type its bytes.
                    try sink.discarded();
                    pos = self.pending;
                    continue;
                },
                .discard => |len| {
                    try sink.discarded();
                    pos += len;
                    continue;
                },
                .unit => |len| {
                    const result = self.parser.parse(input[0..len], self.allocator) catch {
                        try self.reject(sink, &pos, len);
                        continue;
                    };
                    if (result.n != len) {
                        try self.reject(sink, &pos, len);
                        continue;
                    }
                    if (result.event) |event| try sink.emit(restoreReportedKey(input[0..len], event));
                    pos += len;
                    continue;
                },
            }
        }
        const remaining = self.pending - pos;
        if (pos != 0) {
            if (remaining != 0) std.mem.copyForwards(u8, self.bytes[0..remaining], self.bytes[pos..self.pending]);
            self.pending = remaining;
            if (self.esc_at) |at| self.esc_at = if (at >= pos) at - pos else null;
            self.clean_end = if (self.clean_end > pos) self.clean_end - pos else 0;
        }
        return awaiting;
    }

    /// Skip the rest of a discarded sequence from `pos`. A trailing ESC stays
    /// pending so the next chunk can complete an ST; on poll timeout it ends
    /// the discard instead, leaving ESC to be delivered as its own key.
    fn scanDiscard(self: *Decoder, pos: usize, timed_out: bool) usize {
        const kind = self.discard.?;
        var i = pos;
        if (kind == .paste) {
            // Only the end marker ends a paste; its body may hold any byte.
            const end = vaxis.ctlseqs.bp_end;
            while (std.mem.indexOfScalarPos(u8, self.bytes[0..self.pending], i, 0x1b)) |at| {
                const available = self.pending - at;
                if (available < end.len) {
                    if (std.mem.startsWith(u8, end, self.bytes[at..self.pending])) return at;
                } else if (std.mem.eql(u8, self.bytes[at..][0..end.len], end)) {
                    self.discard = null;
                    return at + end.len;
                }
                i = at + 1;
            }
            return self.pending;
        }
        while (i < self.pending) : (i += 1) {
            const b = self.bytes[i];
            if (b == 0x1b) {
                if (i + 1 >= self.pending) {
                    if (timed_out) self.discard = null;
                    return i;
                }
                if (self.bytes[i + 1] == '\\') {
                    self.discard = null;
                    return i + 2;
                }
                self.discard = null;
                return i;
            }
            if (b == 0x18 or b == 0x1a) {
                self.discard = null;
                return i + 1;
            }
            switch (kind) {
                .csi => if (b >= 0x40 and b <= 0x7e) {
                    self.discard = null;
                    return i + 1;
                },
                .osc => if (b == 0x07) {
                    self.discard = null;
                    return i + 1;
                },
                .string => {},
                .paste => unreachable,
            }
        }
        return self.pending;
    }
};

const ReadAction = enum { retry, cancel, disconnect };

fn classifyReadError(err: anyerror) ReadAction {
    return switch (err) {
        error.SystemResources, error.WouldBlock, error.LockViolation => .retry,
        error.Canceled => .cancel,
        else => .disconnect,
    };
}

const InputSink = struct {
    term: *Terminal,

    fn emit(self: *InputSink, event: vaxis.Event) !void {
        const term = self.term;
        if (event == .key_press) {
            // Parser text borrows the decoder buffer. Queue keys by value,
            // copying only text that needs multiple scalars.
            const translated = term.translateOwned(event.key_press) catch {
                try self.discarded();
                return;
            };
            const owned = translated orelse return;
            errdefer if (owned == .text) term.gpa.free(owned.text);
            try term.loop.postEvent(.{ .translated = owned });
        } else try vaxis.loop.handleEventGeneric(&term.loop, &term.vx, &term.loop.cache, Input, event, term.gpa);
    }

    fn discarded(self: *InputSink) !void {
        try self.term.postDiscard();
    }
};

/// The terminal reader only queues input. The caller dispatches events,
/// changes editor state and draws on the application thread.
pub const Terminal = struct {
    gpa: std.mem.Allocator,
    output: [4096]u8,
    tty: vaxis.Tty,
    vx: vaxis.Vaxis,
    loop: vaxis.Loop(Input),
    borrowed: ?[]const u8,
    kitty: std.atomic.Value(bool),
    // Protected by loop.queue.mutex, together with the queue and its wait.
    wake_state: WakeState = .idle,
    wake_after_event: bool = false,
    discard_queued: bool = false,

    /// Keep this object in place until deinit: the reader and resize
    /// handler borrow its fields.
    pub fn init(self: *Terminal, process: std.process.Init) !void {
        self.gpa = process.gpa;
        self.borrowed = null;
        self.kitty = .init(false);
        self.wake_state = .idle;
        self.wake_after_event = false;
        self.discard_queued = false;
        self.tty = try vaxis.Tty.init(process.io, &self.output);
        errdefer self.tty.deinit();
        self.vx = try vaxis.init(process.io, self.gpa, process.environ_map, .{});
        errdefer self.vx.deinit(self.gpa, self.tty.writer());
        self.vx.setPasteAllocator(self.gpa);
        self.loop = .init(process.io, &self.tty, &self.vx);
        if (builtin.os.tag == .windows) {
            try self.loop.start();
        } else {
            // Loop.stop cancels and joins this task just like its stock reader.
            self.loop.thread = try process.io.concurrent(readInput, .{self});
        }
        errdefer self.stopInput();

        const writer = self.tty.writer();
        try self.vx.enterAltScreen(writer);
        try self.vx.queryTerminal(writer, .fromSeconds(1));
        self.kitty.store(self.vx.state.kitty_keyboard, .release);
        try self.vx.setBracketedPaste(writer, true);
        if (!self.vx.state.in_band_resize) try self.loop.installResizeHandler();
    }

    fn readInput(self: *Terminal) void {
        self.readPosix() catch |err| self.loop.queue.close(err);
    }

    fn readPosix(self: *Terminal) !void {
        try self.loop.postEvent(.{ .winsize = try self.tty.getWinsize() });
        var decoder = Decoder.init(self.gpa, &self.vx.cursor_position_requests);
        defer decoder.deinit();
        var sink: InputSink = .{ .term = self };
        while (true) {
            try self.loop.io.checkCancel();
            while (decoder.pending == decoder.bytes.len) {
                _ = try decoder.process(&sink, true, false);
            }
            const n = self.tty.read(decoder.bytes[decoder.pending..]) catch |err| switch (classifyReadError(err)) {
                .retry => {
                    try self.loop.io.sleep(.fromMilliseconds(50), .awake);
                    continue;
                },
                .cancel => return err,
                .disconnect => return error.TerminalDisconnected,
            };
            if (n == 0) return error.TerminalDisconnected;
            decoder.pending += n;
            if (try decoder.process(&sink, true, false)) {
                // In Kitty mode Esc itself is CSI 27 u. A lone ESC must
                // begin a sequence, however late the next byte arrives. A
                // partial mouse report still times out.
                if (decoder.x10_waiting or !self.kitty.load(.acquire)) {
                    var fds = [1]std.posix.pollfd{.{
                        .fd = self.tty.fd.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    }};
                    if (try std.posix.poll(&fds, 25) == 0) _ = try decoder.process(&sink, false, true);
                }
            }
        }
    }

    fn translateOwned(self: *Terminal, key: vaxis.Key) error{OutOfMemory}!?Event {
        const event = translate(key) orelse return null;
        if (event == .text) return .{ .text = try self.gpa.dupe(u8, event.text) };
        return event;
    }

    fn stopInput(self: *Terminal) void {
        self.loop.uninstallResizeHandler();
        self.loop.stop();
        // The stopped queue may still own text the caller never read.
        while (self.loop.tryEvent() catch null) |input| switch (input) {
            .paste => |text| self.gpa.free(text),
            .translated => |event| if (event == .text) self.gpa.free(event.text),
            else => {},
        };
    }

    /// Coalesce worker notifications without waiting for queue capacity.
    /// Shares the queue lock with nextInput so a full-queue wake cannot race
    /// with the consumer draining the queue and deciding to sleep.
    /// Callers must join their workers before deinit.
    pub fn wake(self: *Terminal) void {
        const queue = &self.loop.queue;
        queue.mutex.lockUncancelable(self.loop.io);
        defer queue.mutex.unlock(self.loop.io);
        if (queue.closed != null or self.wake_state != .idle) return;
        self.wake_state = .pending;
        queue.not_empty.signal(self.loop.io);
    }

    /// Keep at most one undelivered discard report queued; later discards
    /// coalesce into it until the consumer takes it.
    fn postDiscard(self: *Terminal) !void {
        const queue = &self.loop.queue;
        const io = self.loop.io;
        try queue.mutex.lock(io);
        if (self.discard_queued) {
            queue.mutex.unlock(io);
            return;
        }
        self.discard_queued = true;
        queue.mutex.unlock(io);
        queue.push(.{ .input_discarded = {} }) catch |err| {
            queue.mutex.lockUncancelable(io);
            self.discard_queued = false;
            queue.mutex.unlock(io);
            return err;
        };
    }

    pub fn deinit(self: *Terminal) void {
        self.stopInput();
        if (self.borrowed) |text| self.gpa.free(text);
        self.vx.deinit(self.gpa, self.tty.writer());
        self.tty.deinit();
        self.* = undefined;
    }

    /// Vaxis owns the bounded queue. Its mutex also protects wake state so
    /// checking a pending wake and waiting for input is one atomic decision.
    fn nextInput(self: *Terminal, timeout: std.Io.Timeout) !Input {
        const queue = &self.loop.queue;
        const io = self.loop.io;
        try queue.mutex.lock(io);
        defer queue.mutex.unlock(io);
        if (self.wake_after_event) {
            self.wake_after_event = false;
            self.wake_state = .idle;
            return .{ .background = {} };
        }
        while (true) {
            if (queue.drain()) |input| {
                if (input == .input_discarded) self.discard_queued = false;
                if (self.wake_state == .pending) self.wake_after_event = true;
                return input;
            }
            if (self.wake_state == .pending) {
                self.wake_state = .idle;
                return .{ .background = {} };
            }
            if (queue.closed) |err| return err;
            try queue.not_empty.waitTimeout(io, &queue.mutex, timeout);
        }
    }

    /// Wait for the next supported event. Text and paste slices are borrowed
    /// until the next call or deinit. A resize replaces the screen before
    /// returning the new dimensions, including the initial terminal size.
    pub fn nextEvent(self: *Terminal, timeout: std.Io.Timeout) !Event {
        if (self.borrowed) |text| self.gpa.free(text);
        self.borrowed = null;
        // Ignored native keys must not restart a relative timeout.
        const deadline = timeout.toDeadline(self.loop.io);
        const event: Event = while (true) {
            switch (try self.nextInput(deadline)) {
                .key_press => |key| {
                    const translated = self.translateOwned(key) catch {
                        break .{ .input_discarded = {} };
                    };
                    if (translated) |input_event| break input_event;
                    // A busy queue can keep nextInput from waiting at all.
                    if (deadline == .deadline and deadline.deadline.untilNow(self.loop.io).raw.nanoseconds >= 0)
                        return error.Timeout;
                },
                .translated => |key| break key,
                .winsize => |size| {
                    try self.vx.resize(self.gpa, self.tty.writer(), size);
                    return .{ .resize = .{ .width = size.cols, .height = size.rows } };
                },
                .paste => |text| break .{ .paste = text },
                .background => break .background,
                .input_discarded => break .{ .input_discarded = {} },
            }
        };
        self.borrowed = switch (event) {
            .paste, .text => |text| text,
            else => null,
        };
        return event;
    }

    /// Borrow the cell grid until the next resize. The renderer supplies
    /// cell positions and widths; Vaxis diffs the frame on present.
    pub fn window(self: *Terminal) vaxis.Window {
        return self.vx.window();
    }

    pub fn present(self: *Terminal) !void {
        try self.vx.render(self.tty.writer());
    }

    pub fn presentDamaged(self: *Terminal, damage: []const vaxis.Vaxis.Damage) !void {
        try self.vx.renderDamaged(self.tty.writer(), damage);
    }
};

/// Vaxis replaces a shift-only ASCII CSI u key's alternate and text with an
/// uppercased codepoint when the sequence omits its text field, even when a
/// leading ESC adds Alt afterward. Keep explicit text and restore the
/// alternate the terminal actually reported, or none.
fn restoreReportedKey(raw: []const u8, event: vaxis.Event) vaxis.Event {
    if (event != .key_press or !event.key_press.mods.shift or raw[raw.len - 1] != 'u') return event;
    var key = event.key_press;
    if (key.text == null or key.codepoint > 0x7e) return event;
    const seq = if (raw[1] == 0x1b) raw[1..] else raw;
    if (seq.len < 2 or seq[1] != '[') return event;
    const semi = std.mem.indexOfScalar(u8, seq, ';') orelse return event;
    // Never override explicit text from the terminal.
    if (std.mem.indexOfScalarPos(u8, seq, semi + 1, ';') != null) return event;
    var params = std.mem.splitScalar(u8, seq[2..semi], ':');
    _ = params.first();
    key.shifted_codepoint = null;
    if (params.next()) |reported| {
        const shifted: ?u21 = std.fmt.parseUnsigned(u21, reported, 10) catch null;
        if (shifted) |cp| {
            if (std.unicode.utf8ValidCodepoint(cp)) key.shifted_codepoint = cp;
        }
    }
    key.text = null;
    return .{ .key_press = key };
}

fn translate(key: vaxis.Key) ?Event {
    const mods = key.mods;
    if (mods.super or mods.hyper or mods.meta) return null;
    // Traditional terminals send a single record-separator byte for Ctrl-^.
    if (key.codepoint == 0x1e) return .{ .key = .{ .code = .{ .char = '^' }, .ctrl = true, .alt = mods.alt } };
    const code: Key.Code = switch (key.codepoint) {
        vaxis.Key.escape => .escape,
        vaxis.Key.enter, vaxis.Key.kp_enter => .enter,
        vaxis.Key.backspace => .backspace,
        vaxis.Key.tab => .tab,
        vaxis.Key.up, vaxis.Key.kp_up => .up,
        vaxis.Key.down, vaxis.Key.kp_down => .down,
        vaxis.Key.left, vaxis.Key.kp_left => .left,
        vaxis.Key.right, vaxis.Key.kp_right => .right,
        vaxis.Key.home, vaxis.Key.kp_home => .home,
        vaxis.Key.end, vaxis.Key.kp_end => .end,
        else => char: {
            // Kitty can report the physical key and its resulting text
            // separately. Shift on a character belongs in the character.
            if (key.text) |text| {
                if (text.len != 0 and std.unicode.utf8ValidateSlice(text)) {
                    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch unreachable;
                    if (len != text.len) return if (mods.ctrl or mods.alt) null else .{ .text = text };
                    break :char .{ .char = std.unicode.utf8Decode(text) catch unreachable };
                }
            }
            // Function keys are encoded in Unicode's private use area.
            if (key.codepoint >= vaxis.Key.insert and key.codepoint <= vaxis.Key.iso_level_5_shift) return null;
            // With Ctrl or Alt, Shift on a non-letter has no safe fallback:
            // the layout may produce a different character than the base key,
            // so an unshifted shortcut must not run.
            if (mods.shift and (mods.ctrl or mods.alt) and key.shifted_codepoint == null and
                !(key.codepoint <= 0x7f and std.ascii.isAlphabetic(@intCast(key.codepoint))))
                return null;
            // Kitty may send Alt-Shift-c as just 'c' and modifiers.
            // Dropping Shift would turn add-cursor into destructive Alt-c.
            const cp = if (mods.shift)
                key.shifted_codepoint orelse if (key.codepoint <= 0x7f) std.ascii.toUpper(@intCast(key.codepoint)) else key.codepoint
            else
                key.codepoint;
            if (cp < 0x20 or !std.unicode.utf8ValidCodepoint(cp)) return null;
            break :char .{ .char = cp };
        },
    };
    return .{ .key = .{
        .code = code,
        .ctrl = mods.ctrl,
        .alt = mods.alt,
        .shift = mods.shift and code != .char,
    } };
}

fn initTestTerminal(self: *Terminal) void {
    self.* = undefined;
    self.gpa = std.testing.allocator;
    self.borrowed = null;
    self.kitty = .init(false);
    self.wake_state = .idle;
    self.wake_after_event = false;
    self.discard_queued = false;
    self.loop = .init(std.testing.io, &self.tty, &self.vx);
}

test "a worker wake reaches nextEvent without terminal input" {
    const Work = struct {
        fn run(term: *Terminal) void {
            term.wake();
        }
    };
    var term: Terminal = undefined;
    initTestTerminal(&term);
    const worker = try std.Thread.spawn(.{}, Work.run, .{&term});
    defer worker.join();
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
    try std.testing.expect((term.loop.tryEvent() catch null) == null);
}

test "repeated notifications coalesce while their wake is pending" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    term.wake();
    term.wake();
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
    try std.testing.expect((term.loop.tryEvent() catch null) == null);
}

test "a full input queue delivers one event before its pending wake" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    const key: Event = .{ .key = .{ .code = .{ .char = 'x' } } };
    for (0..512) |_| try term.loop.postEvent(.{ .translated = key });

    term.wake();
    try std.testing.expectEqual(key, try term.nextEvent(.none));
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
    try std.testing.expectEqual(WakeState.idle, term.wake_state);
    try std.testing.expectEqual(Input{ .translated = key }, (term.loop.tryEvent() catch unreachable).?);
}

test "a full queue draining concurrently with wake always delivers the update" {
    const Work = struct {
        fn run(term: *Terminal) void {
            term.wake();
            term.loop.postEvent(.{ .translated = .{ .key = .{ .code = .end } } }) catch {};
        }
    };
    for (0..16) |_| {
        var term: Terminal = undefined;
        initTestTerminal(&term);
        const key: Event = .{ .key = .char('x') };
        for (0..512) |_| try term.loop.postEvent(.{ .translated = key });
        const worker = try std.Thread.spawn(.{}, Work.run, .{&term});
        defer {
            term.loop.queue.close(error.Closed);
            worker.join();
        }
        var keys: usize = 0;
        var wakes: usize = 0;
        while (true) {
            const event = try term.nextEvent(.none);
            if (event == .background) {
                wakes += 1;
            } else if (event.key.code == .end) {
                break;
            } else {
                try std.testing.expectEqual(key, event);
                keys += 1;
            }
        }
        if (wakes == 0) {
            try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
            wakes += 1;
        }
        try std.testing.expectEqual(512, keys);
        try std.testing.expectEqual(1, wakes);
    }
}

test "an empty queue pending wake cannot acknowledge a later queued wake" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    term.wake_state = .pending;
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
    term.wake();
    term.wake();
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
    try std.testing.expect((try term.loop.tryEvent()) == null);
}

test "an idle input deadline leaves the queue ready for further events" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    try std.testing.expectError(error.Timeout, term.nextEvent(.{ .deadline = deadline }));
    term.wake();
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent(.none));
}

test "ignored native keys cannot extend an expired input timeout" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    try term.loop.postEvent(.{ .key_press = .{ .codepoint = vaxis.Key.f1 } });
    try term.loop.postEvent(.{ .key_press = .{ .codepoint = 'a' } });
    try std.testing.expectError(error.Timeout, term.nextEvent(.{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(0) } }));
    try std.testing.expectEqual(Key.char('a'), (try term.nextEvent(.none)).key);
}

test "a wake after input queue closure is harmless" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    term.loop.queue.close(error.Closed);
    term.wake();
    try std.testing.expectEqual(WakeState.idle, term.wake_state);
    try std.testing.expectError(error.Closed, term.nextEvent(.none));
}

test "terminal input distinguishes shortcuts, produced characters and non-character keys" {
    try std.testing.expectEqual(Key.char('日'), translate(.{ .codepoint = '日' }).?.key);
    try std.testing.expectEqual(Key.char('A'), translate(.{ .codepoint = 'a', .mods = .{ .shift = true }, .text = "A" }).?.key);
    try std.testing.expectEqual(Key.char(':'), translate(.{ .codepoint = ';', .mods = .{ .shift = true }, .shifted_codepoint = ':' }).?.key);
    try std.testing.expectEqual(Key.ctrlChar('s'), translate(.{ .codepoint = 's', .mods = .{ .ctrl = true } }).?.key);
    try std.testing.expectEqual(Key.ctrlChar('^'), translate(.{ .codepoint = 0x1e, .text = "\x1e" }).?.key);
    try std.testing.expectEqual(Key.ctrlChar('6'), translate(.{ .codepoint = '6', .mods = .{ .ctrl = true } }).?.key);
    try std.testing.expectEqual(Key.ctrlChar('^'), translate(.{ .codepoint = '6', .shifted_codepoint = '^', .mods = .{ .ctrl = true, .shift = true } }).?.key);
    try std.testing.expectEqual(Key.altChar('j'), translate(.{ .codepoint = 'j', .mods = .{ .alt = true } }).?.key);
    try std.testing.expectEqual(Key{ .code = .left, .shift = true }, translate(.{ .codepoint = vaxis.Key.left, .mods = .{ .shift = true } }).?.key);
    try std.testing.expectEqualStrings("e\u{301}", translate(.{ .codepoint = vaxis.Key.multicodepoint, .text = "e\u{301}" }).?.text);
    try std.testing.expect(translate(.{ .codepoint = vaxis.Key.f1 }) == null);
    try std.testing.expect(translate(.{ .codepoint = 'q', .mods = .{ .super = true } }) == null);
}

test "modified punctuation without text or alternate is unbound" {
    // Alt-Shift-comma, Ctrl-Shift-comma and Ctrl-Shift-6 must not fall back
    // to their unshifted shortcuts.
    try std.testing.expect(translate(.{ .codepoint = ',', .mods = .{ .shift = true, .alt = true } }) == null);
    try std.testing.expect(translate(.{ .codepoint = ',', .mods = .{ .ctrl = true, .shift = true } }) == null);
    try std.testing.expect(translate(.{ .codepoint = '6', .mods = .{ .ctrl = true, .shift = true } }) == null);
    // Explicit text or a reported alternate still resolves the key.
    try std.testing.expectEqual(Key.altChar('<'), translate(.{ .codepoint = ',', .mods = .{ .alt = true, .shift = true }, .text = "<" }).?.key);
    try std.testing.expectEqual(Key.altChar('<'), translate(.{ .codepoint = ',', .mods = .{ .alt = true, .shift = true }, .shifted_codepoint = '<' }).?.key);
    // ASCII letters keep their shortcut meaning, and plain Shift still types
    // the base key.
    try std.testing.expectEqual(Key.altChar('C'), translate(.{ .codepoint = 'c', .mods = .{ .alt = true, .shift = true } }).?.key);
    try std.testing.expectEqual(Key.ctrlChar('C'), translate(.{ .codepoint = 'c', .mods = .{ .ctrl = true, .shift = true } }).?.key);
    try std.testing.expectEqual(Key.char(','), translate(.{ .codepoint = ',', .mods = .{ .shift = true } }).?.key);
}

test "translation keeps shifted punctuation and non-ASCII characters" {
    try std.testing.expectEqual(Key.char('!'), translate(.{ .codepoint = '1', .mods = .{ .shift = true }, .shifted_codepoint = '!', .text = "!" }).?.key);
    try std.testing.expectEqual(Key.char('!'), translate(.{ .codepoint = '1', .mods = .{ .shift = true }, .shifted_codepoint = '!' }).?.key);
    try std.testing.expectEqual(Key.char(':'), translate(.{ .codepoint = ';', .mods = .{ .shift = true }, .text = ":" }).?.key);
    try std.testing.expectEqual(Key.char('É'), translate(.{ .codepoint = 'é', .mods = .{ .shift = true }, .shifted_codepoint = 'É' }).?.key);
    try std.testing.expectEqual(Key.char('É'), translate(.{ .codepoint = 'é', .mods = .{ .shift = true }, .text = "É" }).?.key);
    // Missing alternate keys and text leave only the base key, never a
    // guessed US-layout shifted character.
    try std.testing.expectEqual(Key.char(';'), translate(.{ .codepoint = ';', .mods = .{ .shift = true } }).?.key);
    try std.testing.expectEqual(Key.char('1'), translate(.{ .codepoint = '1', .mods = .{ .shift = true } }).?.key);
    try std.testing.expectEqual(Key.char('é'), translate(.{ .codepoint = 'é', .mods = .{ .shift = true } }).?.key);
}

const TestSink = struct {
    gpa: std.mem.Allocator,
    keys: std.ArrayList(Key) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// Owned paste texts, allocated with `gpa`.
    pastes: std.ArrayList([]const u8) = .empty,
    discards: usize = 0,

    fn deinit(self: *TestSink) void {
        self.keys.deinit(self.gpa);
        self.text.deinit(self.gpa);
        for (self.pastes.items) |text| self.gpa.free(text);
        self.pastes.deinit(self.gpa);
    }

    fn emit(self: *TestSink, event: vaxis.Event) !void {
        if (event == .paste) {
            errdefer self.gpa.free(event.paste);
            return self.pastes.append(self.gpa, event.paste);
        }
        if (event != .key_press) return;
        const translated = translate(event.key_press) orelse return;
        switch (translated) {
            .key => |key| try self.keys.append(self.gpa, key),
            .text => |value| try self.text.appendSlice(self.gpa, value),
            else => {},
        }
    }

    fn discarded(self: *TestSink) !void {
        self.discards += 1;
    }
};

fn expectKeys(sink: *const TestSink, expected: []const Key) !void {
    try std.testing.expectEqual(expected.len, sink.keys.items.len);
    for (expected, sink.keys.items) |want, got| try std.testing.expect(want.eql(got));
}

test "Kitty Alt-Shift-c without alternate codes adds a cursor instead of changing text" {
    const fie = @import("fie");
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();
    _ = try decoder.feed("\x1b[99;4u", &sink, false);
    try expectKeys(&sink, &.{Key.altChar('C')});
    var editor = fie.editor.Editor.init(gpa, std.testing.io, .cwd(), &fie.keymap.default);
    defer editor.deinit();
    const view = editor.view(try editor.scratch());
    try view.pasteText("a\nb");
    try editor.handle(.char(';'), .{});
    const version = view.buffer.document.version;
    try editor.handle(sink.keys.items[0], .{});
    try std.testing.expectEqual(version, view.buffer.document.version);
    try std.testing.expectEqual(2, view.selectionSet().items.items.len);
}

test "Kitty shifted keys prefer explicit text, then the reported alternate" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    // Shifted punctuation and non-ASCII with the alternate key but no text.
    _ = try decoder.feed("\x1b[59:58;2u", &sink, false);
    _ = try decoder.feed("\x1b[49:33;2u", &sink, false);
    _ = try decoder.feed("\x1b[233:201;2u", &sink, false);
    _ = try decoder.feed("\x1b\x1b[59:58;2u", &sink, false);
    // Missing alternate keys and text report the base key only.
    _ = try decoder.feed("\x1b[59;2u", &sink, false);
    _ = try decoder.feed("\x1b[59:58;2;8364u", &sink, false);
    // Legacy terminals send the produced UTF-8 characters directly.
    _ = try decoder.feed("!\u{e9}", &sink, false);

    try expectKeys(&sink, &.{
        Key.char(':'),
        Key.char('!'),
        Key.char('É'),
        .{ .code = .{ .char = ':' }, .alt = true },
        Key.char(';'),
        Key.char('€'),
        Key.char('!'),
        Key.char('é'),
    });
}

test "ambiguous modified punctuation is ignored and later keys arrive" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    // Neither Alt-Shift-comma nor Ctrl-Shift-comma may become its unshifted
    // shortcut. A leading ESC adds Alt after Vaxis synthesizes shift-only
    // text and alternate codes.
    _ = try decoder.feed("\x1b[44;4u", &sink, false);
    _ = try decoder.feed("\x1b[44;6u", &sink, false);
    _ = try decoder.feed("\x1b\x1b[44;2u", &sink, false);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});

    // Explicit text and alternates, letters, plain Shift and typing survive.
    sink.keys.clearRetainingCapacity();
    _ = try decoder.feed("\x1b[44;4;60u", &sink, false);
    _ = try decoder.feed("\x1b[44:60;4u", &sink, false);
    _ = try decoder.feed("\x1b\x1b[44;2;60u", &sink, false);
    _ = try decoder.feed("\x1b\x1b[44:60;2u", &sink, false);
    _ = try decoder.feed("\x1b\x1b[99;2u", &sink, false);
    _ = try decoder.feed("\x1b[44;2u", &sink, false);
    _ = try decoder.feed("\x1b[59;2u", &sink, false);
    _ = try decoder.feed("x", &sink, false);
    try expectKeys(&sink, &.{
        Key.altChar('<'),
        Key.altChar('<'),
        Key.altChar('<'),
        Key.altChar('<'),
        Key.altChar('C'),
        Key.char(','),
        Key.char(';'),
        Key.char('x'),
    });
}

test "SS3 and the Alt prefix never expose the tail of the next sequence" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    // An SS3 interrupted by a CSI: the arrow arrives and `[A` is not typed.
    _ = try decoder.feed("\x1bO\x1b[A", &sink, false);
    try expectKeys(&sink, &.{.{ .code = .up }});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);

    // ESC ESC split from its CSI is Alt-Up, not Alt-Esc then `[A`.
    sink.keys.clearRetainingCapacity();
    try std.testing.expect(try decoder.feed("\x1b\x1b", &sink, true));
    _ = try decoder.feed("[A", &sink, false);
    try expectKeys(&sink, &.{.{ .code = .up, .alt = true }});

    // With nothing after them, the timeout makes them Alt keys.
    sink.keys.clearRetainingCapacity();
    _ = try decoder.feed("\x1b\x1b", &sink, true);
    _ = try decoder.feed(&.{}, &sink, false);
    try std.testing.expect(try decoder.feed("\x1bO", &sink, true));
    _ = try decoder.feed(&.{}, &sink, false);
    try expectKeys(&sink, &.{ .{ .code = .escape, .alt = true }, .{ .code = .{ .char = 'O' }, .alt = true } });
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "oversized DCS discards across chunks until ST then types keys" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1bP", &sink, false);
    var letters: [512]u8 = undefined;
    @memset(letters[0..], 'a');
    for (0..9) |_| _ = try decoder.feed(letters[0..], &sink, false);
    _ = try decoder.feed("\x1b\\", &sink, false);
    _ = try decoder.feed("ix", &sink, false);

    try expectKeys(&sink, &.{ Key.char('i'), Key.char('x') });
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "oversized CSI parameters discard through final byte and keys resume" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[", &sink, false);
    var params: [500]u8 = undefined;
    for (0..10) |_| {
        for (0..params.len) |i| params[i] = if (i % 2 == 0) ';' else '9';
        _ = try decoder.feed(params[0..], &sink, false);
    }
    _ = try decoder.feed("ix", &sink, false);

    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "discarded strings end at arrow escape and CAN" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    var dcs: [4100]u8 = undefined;
    dcs[0] = 0x1b;
    dcs[1] = 'P';
    @memset(dcs[2..], 'a');
    const up: Key = .{ .code = .up };

    _ = try decoder.feed(dcs[0..], &sink, false);
    _ = try decoder.feed("\x1b[A", &sink, false);
    try expectKeys(&sink, &.{up});

    _ = try decoder.feed(dcs[0..], &sink, false);
    _ = try decoder.feed("\x18x", &sink, false);
    try expectKeys(&sink, &.{ up, Key.char('x') });
    try std.testing.expectEqual(@as(usize, 2), sink.discards);
}

test "ESC split across chunks inside discard completes ST" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    var dcs: [4100]u8 = undefined;
    dcs[0] = 0x1b;
    dcs[1] = 'P';
    @memset(dcs[2..], 'a');
    _ = try decoder.feed(dcs[0..], &sink, false);
    _ = try decoder.feed("\x1b", &sink, false);
    _ = try decoder.feed("\\", &sink, false);
    _ = try decoder.feed("i", &sink, false);

    try expectKeys(&sink, &.{Key.char('i')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "malformed UTF-8 yields replacement key and keeps parsing" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\xff", &sink, false);
    _ = try decoder.feed("x", &sink, false);

    try expectKeys(&sink, &.{ Key.char(0xfffd), Key.char('x') });
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
}

test "alt with malformed UTF-8 reports replacement and keeps the breaker" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b\xc2x", &sink, false);

    try expectKeys(&sink, &.{ Key{ .code = .{ .char = 0xfffd }, .alt = true }, Key.char('x') });
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
}

test "aborted DCS ends at CAN and keys resume immediately" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1bP abc \x18", &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
    _ = try decoder.feed("x", &sink, false);
    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "aborted CSI ends at CAN and keys resume immediately" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[1;\x18", &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
    _ = try decoder.feed("x", &sink, false);
    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "CSI interrupted by ESC resumes at that ESC" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[1;\x1b[A", &sink, false);

    try expectKeys(&sink, &.{.{ .code = .up }});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "CSI ignores bytes outside parameter range through its final byte" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[1\x80;m", &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
    _ = try decoder.feed("x", &sink, false);
    try expectKeys(&sink, &.{Key.char('x')});
}

test "poll timeout delivers Esc from a discarded string before the next key" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    var dcs: [4100]u8 = undefined;
    dcs[0] = 0x1b;
    dcs[1] = 'P';
    @memset(dcs[2..], 'a');
    _ = try decoder.feed(dcs[0..], &sink, false);
    try std.testing.expect(try decoder.feed("\x1b", &sink, false));
    _ = try decoder.feed(&.{}, &sink, false);
    try expectKeys(&sink, &.{.{ .code = .escape }});
    _ = try decoder.feed("j", &sink, false);

    try expectKeys(&sink, &.{ .{ .code = .escape }, Key.char('j') });
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "framed OSC completes when ST is split across chunks" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b]0;title", &sink, false);
    _ = try decoder.feed("\x1b", &sink, false);
    _ = try decoder.feed("\\", &sink, false);
    _ = try decoder.feed("x", &sink, false);

    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
}

test "X10 mouse reports are skipped whole and never typed" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[M !\"", &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});

    sink.keys.clearRetainingCapacity();
    for ("\x1b[M !\"") |byte| _ = try decoder.feed(&.{byte}, &sink, true);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});

    // Alt-prefixed X10 reports behave the same.
    sink.keys.clearRetainingCapacity();
    _ = try decoder.feed("\x1b\x1b[M !\"", &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});

    sink.keys.clearRetainingCapacity();
    for ("\x1b\x1b[M !\"") |byte| _ = try decoder.feed(&.{byte}, &sink, true);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});
}

test "X10 mouse report with a low payload byte is discarded once" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[M\x00 !", &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "CAN ends a malformed X10 mouse report before later keys" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b[M\x00\x18j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "only a partial X10 mouse report asks for its timeout under every protocol" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    try std.testing.expect(try decoder.feed("\x1b[M ", &sink, true));
    try std.testing.expect(decoder.x10_waiting);
    _ = try decoder.feed(&.{}, &sink, false);
    try std.testing.expect(!decoder.x10_waiting);
    try std.testing.expect(try decoder.feed("\x1b", &sink, true));
    try std.testing.expect(!decoder.x10_waiting);
}

test "poll timeout discards a partial X10 mouse report without typing it" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    try std.testing.expect(try decoder.feed("\x1b[M ", &sink, false));
    _ = try decoder.feed(&.{}, &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
    _ = try decoder.feed("j", &sink, false);
    try expectKeys(&sink, &.{Key.char('j')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "Alt with a split UTF-8 character waits without a timeout" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    try std.testing.expect(!try decoder.feed("\x1b\xc3", &sink, false));
    _ = try decoder.feed(&.{}, &sink, false);
    try expectKeys(&sink, &.{});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
    _ = try decoder.feed("\xa9", &sink, false);
    try expectKeys(&sink, &.{Key.altChar('\u{e9}')});
    try std.testing.expectEqual(@as(usize, 0), sink.discards);
}

test "poll timeout ends an unfinished OSC at a trailing ESC" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    try std.testing.expect(try decoder.feed("\x1b]0;title\x1b", &sink, false));
    _ = try decoder.feed(&.{}, &sink, false);
    try expectKeys(&sink, &.{.{ .code = .escape }});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "poll timeout ends an unfinished DCS at a trailing ESC" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    try std.testing.expect(try decoder.feed("\x1bPabc\x1b", &sink, false));
    _ = try decoder.feed(&.{}, &sink, false);
    try expectKeys(&sink, &.{.{ .code = .escape }});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "a framed OSC that fails to allocate is discarded whole and later keys work" {
    const gpa = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var decoder = Decoder.init(failing.allocator(), null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    var encoded: [16]u8 = undefined;
    const payload = std.base64.standard.Encoder.encode(&encoded, ":q!");
    var sequence: [64]u8 = undefined;
    const osc = try std.fmt.bufPrint(&sequence, "\x1b]52;c;{s}\x1b\\", .{payload});
    _ = try decoder.feed(osc, &sink, false);
    _ = try decoder.feed("x", &sink, false);

    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 0), sink.text.items.len);
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "oversized OSC under persistent allocation failure still terminates" {
    const gpa = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var decoder = Decoder.init(failing.allocator(), null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    _ = try decoder.feed("\x1b]", &sink, false);
    var letters: [512]u8 = undefined;
    @memset(&letters, 'a');
    for (0..9) |_| _ = try decoder.feed(&letters, &sink, false);
    _ = try decoder.feed("\x07x", &sink, false);

    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

test "key text allocation failure is reported as discarded input" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    term.gpa = failing.allocator();
    var sink: InputSink = .{ .term = &term };
    try sink.emit(.{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = "e\u{301}" } });

    try std.testing.expectEqual(Event{ .input_discarded = {} }, try term.nextEvent(.none));
    try std.testing.expect((term.loop.tryEvent() catch null) == null);
}

test "parser allocation failure resets state and later keys work" {
    const gpa = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var decoder = Decoder.init(failing.allocator(), null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();

    // The rest of the failed paste, split across reads, never becomes keys.
    _ = try decoder.feed("\x1b[200~", &sink, false);
    _ = try decoder.feed(":q!\r\x1b[A\x1b[2", &sink, false);
    _ = try decoder.feed("01~x", &sink, false);

    try expectKeys(&sink, &.{Key.char('x')});
    try std.testing.expectEqual(@as(usize, 1), sink.discards);
}

/// Feed a paste Vaxis splits into four-byte pieces, one byte per read so a
/// CRLF and a two-byte scalar straddle reads and piece boundaries.
fn feedSplitPaste(decoder: *Decoder, sink: *TestSink) !void {
    decoder.parser.paste_limit = 4;
    _ = try decoder.feed("\x1b[200~", sink, false);
    // Offsets from the paste body start: `é` spans pieces 0|1 at 3|4, and
    // the first CRLF spans pieces 1|2 at 7|8.
    for ("abc\u{e9}xy\r\nz\r\n") |byte| _ = try decoder.feed(&.{byte}, sink, false);
    _ = try decoder.feed("\x1b[201~j", sink, false);
}

test "a paste Vaxis splits into pieces arrives as one paste" {
    const gpa = std.testing.allocator;
    var decoder = Decoder.init(gpa, null);
    defer decoder.deinit();
    var sink: TestSink = .{ .gpa = gpa };
    defer sink.deinit();
    try feedSplitPaste(&decoder, &sink);
    try std.testing.expectEqual(1, sink.pastes.items.len);
    try std.testing.expectEqualStrings("abc\u{e9}xy\r\nz\r\n", sink.pastes.items[0]);
    try expectKeys(&sink, &.{Key.char('j')});
    try std.testing.expectEqual(0, sink.discards);
}

test "running out of memory while joining a paste discards all of it" {
    const gpa = std.testing.allocator;
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = index });
        var decoder = Decoder.init(failing.allocator(), null);
        defer decoder.deinit();
        var sink: TestSink = .{ .gpa = gpa };
        defer sink.deinit();
        try feedSplitPaste(&decoder, &sink);
        try expectKeys(&sink, &.{Key.char('j')});
        if (!failing.has_induced_failure) {
            try std.testing.expectEqual(1, sink.pastes.items.len);
            break;
        }
        // Never a partial paste, and never its tail as keys.
        try std.testing.expectEqual(0, sink.pastes.items.len);
        try std.testing.expectEqual(1, sink.discards);
    }
}

test "ground ESC scan examines each ASCII byte at most once per chunk" {
    const gpa = std.testing.allocator;
    var input: [4096]u8 = undefined;
    @memset(&input, 'a');
    for ([_]usize{ 64, 512, 4096 }) |len| {
        var decoder = Decoder.init(gpa, null);
        defer decoder.deinit();
        var sink: TestSink = .{ .gpa = gpa };
        defer sink.deinit();

        _ = try decoder.feed(input[0..len], &sink, false);
        try std.testing.expect(decoder.scan_examined > 0);
        try std.testing.expect(decoder.scan_examined <= 2 * len);
        try std.testing.expectEqual(len, sink.keys.items.len);
    }
}

test "consecutive discards coalesce until consumed" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    var sink: InputSink = .{ .term = &term };
    try sink.discarded();
    try sink.discarded();
    try sink.discarded();

    try std.testing.expectEqual(Event{ .input_discarded = {} }, try term.nextEvent(.none));
    try std.testing.expect((term.loop.tryEvent() catch null) == null);

    try sink.discarded();
    try std.testing.expectEqual(Event{ .input_discarded = {} }, try term.nextEvent(.none));
    try std.testing.expect((term.loop.tryEvent() catch null) == null);
}

test "read errors distinguish retry, cancellation and disconnect" {
    try std.testing.expectEqual(ReadAction.retry, classifyReadError(error.SystemResources));
    try std.testing.expectEqual(ReadAction.retry, classifyReadError(error.WouldBlock));
    try std.testing.expectEqual(ReadAction.retry, classifyReadError(error.LockViolation));
    try std.testing.expectEqual(ReadAction.cancel, classifyReadError(error.Canceled));
    for ([_]anyerror{
        error.EndOfStream,
        error.InputOutput,
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        error.NotOpenForReading,
        error.Unexpected,
        error.AccessDenied,
    }) |err| try std.testing.expectEqual(ReadAction.disconnect, classifyReadError(err));
}
