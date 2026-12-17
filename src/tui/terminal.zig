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

    /// Keep this object in place until deinit: the reader and resize
    /// handler borrow its fields.
    pub fn init(self: *Terminal, process: std.process.Init) !void {
        self.gpa = process.gpa;
        self.borrowed = null;
        self.kitty = .init(false);
        self.wake_state = .idle;
        self.wake_after_event = false;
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
        var parser: vaxis.Parser = .{ .cursor_position_requests = &self.vx.cursor_position_requests };
        defer parser.deinit();
        var bytes: [4096]u8 = undefined;
        var pending: usize = 0;
        while (true) {
            try self.loop.io.checkCancel();
            if (pending == bytes.len) return error.InputSequenceTooLong;
            const n = try self.tty.read(bytes[pending..]);
            if (n == 0) return error.EndOfStream;
            const end = pending + n;
            var input: []const u8 = bytes[0..end];
            while (input.len != 0) {
                if (input.len == 1 and input[0] == 0x1b) {
                    // In Kitty mode Esc itself is CSI 27 u. A lone ESC must
                    // begin a sequence, however late the next byte arrives.
                    if (self.kitty.load(.acquire)) break;
                    var fds = [1]std.posix.pollfd{.{
                        .fd = self.tty.fd.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    }};
                    if (try std.posix.poll(&fds, 25) != 0) break;
                }
                const result = try parser.parse(input, self.gpa);
                if (result.n == 0) break;
                input = input[result.n..];
                const event = result.event orelse continue;
                if (event == .key_press) {
                    // Parser text borrows the read buffer. Queue keys by
                    // value, copying only text that needs multiple scalars.
                    const translated = try self.translateOwned(event.key_press) orelse continue;
                    errdefer if (translated == .text) self.gpa.free(translated.text);
                    try self.loop.postEvent(.{ .translated = translated });
                } else {
                    try vaxis.loop.handleEventGeneric(&self.loop, &self.vx, &self.loop.cache, Input, event, self.gpa);
                }
            }
            pending = input.len;
            if (pending != 0) std.mem.copyForwards(u8, bytes[0..pending], input);
        }
    }

    fn translateOwned(self: *Terminal, key: vaxis.Key) !?Event {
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

    pub fn deinit(self: *Terminal) void {
        self.stopInput();
        if (self.borrowed) |text| self.gpa.free(text);
        self.vx.deinit(self.gpa, self.tty.writer());
        self.tty.deinit();
        self.* = undefined;
    }

    /// Vaxis owns the bounded queue. Its mutex also protects wake state so
    /// checking a pending wake and waiting for input is one atomic decision.
    fn nextInput(self: *Terminal) !Input {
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
                if (self.wake_state == .pending) self.wake_after_event = true;
                return input;
            }
            if (self.wake_state == .pending) {
                self.wake_state = .idle;
                return .{ .background = {} };
            }
            if (queue.closed) |err| return err;
            try queue.not_empty.wait(io, &queue.mutex);
        }
    }

    /// Wait for the next supported event. Text and paste slices are borrowed
    /// until the next call or deinit. A resize replaces the screen before
    /// returning the new dimensions, including the initial terminal size.
    pub fn nextEvent(self: *Terminal) !Event {
        if (self.borrowed) |text| self.gpa.free(text);
        self.borrowed = null;
        const event: Event = while (true) {
            switch (try self.nextInput()) {
                .key_press => |key| break try self.translateOwned(key) orelse continue,
                .translated => |key| break key,
                .winsize => |size| {
                    try self.vx.resize(self.gpa, self.tty.writer(), size);
                    return .{ .resize = .{ .width = size.cols, .height = size.rows } };
                },
                .paste => |text| break .{ .paste = text },
                .background => break .background,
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
};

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
            const cp = if (mods.shift) key.shifted_codepoint orelse key.codepoint else key.codepoint;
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
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent());
    try std.testing.expect((term.loop.tryEvent() catch null) == null);
}

test "repeated notifications coalesce while their wake is pending" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    term.wake();
    term.wake();
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent());
    try std.testing.expect((term.loop.tryEvent() catch null) == null);
}

test "a full input queue delivers one event before its pending wake" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    const key: Event = .{ .key = .{ .code = .{ .char = 'x' } } };
    for (0..512) |_| try term.loop.postEvent(.{ .translated = key });

    term.wake();
    try std.testing.expectEqual(key, try term.nextEvent());
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent());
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
            const event = try term.nextEvent();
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
            try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent());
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
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent());
    term.wake();
    term.wake();
    try std.testing.expectEqual(Event{ .background = {} }, try term.nextEvent());
    try std.testing.expect((try term.loop.tryEvent()) == null);
}

test "a wake after input queue closure is harmless" {
    var term: Terminal = undefined;
    initTestTerminal(&term);
    term.loop.queue.close(error.Closed);
    term.wake();
    try std.testing.expectEqual(WakeState.idle, term.wake_state);
    try std.testing.expectError(error.Closed, term.nextEvent());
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
