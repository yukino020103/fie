const std = @import("std");
const lab = @import("lab.zig");
const fixture = @import("fixture.zig");
const ansi = @import("ansi.zig");
const Pty = @import("pty.zig");
const vt = @import("vt.zig");

const Trial = lab.Trial;
const timeout = 3 * std.time.ns_per_s;
const body_rows = 38;
const status_row = 38;
const message_row = 39;
const cols = 120;

const Stage = enum { startup, moved, insert, edit };

// Vim needs no config or plugins, and writes no swap/undo/backup files.
// Helix uses an explicit config disabling language servers, not the
// availability of zls on the machine, to select its benchmark profile.
const vim_options = [_][:0]const u8{
    "-u",    "NONE",
    "-N",    "-i",
    "NONE",  "--noplugin",
    "--cmd", "set noswapfile nobackup nowritebackup noundofile",
    "--cmd", "set shortmess+=IF",
    "--cmd", "syntax on",
    "--cmd", "set ruler showmode laststatus=2",
};

const Session = struct {
    term: ansi.Terminal = .{},
    buf: [16384]u8 = undefined,
    offset: usize = 0,
    len: usize = 0,
    received: u64 = 0,
    input_bytes: usize = 0,

    fn diagnostic(self: *const Session) void {
        const s = &self.term.screen;
        std.debug.print("cursor {d},{d} visible={} sync={} fg {d}/{d}/{d} bg {d}/{d} bytes {d}\n", .{
            self.term.x, self.term.y,  self.term.visible, self.term.sync, s.fg[0][1],
            s.fg[0][9],  s.fg[1][100], s.bg[0][8],        s.bg[1][100],   self.input_bytes,
        });
        for ([_]usize{ 0, 1, 37, 38, 39 }) |y| std.debug.print("{d} |{s}|\n", .{ y, &s.chars[y] });
        std.debug.print("last output: {f}\n", .{std.zig.fmtString(self.buf[self.offset -| 200..self.offset])});
    }

    fn open(self: *Session, t: *Trial, expected: Expected) !u64 {
        if (t.editor == .helix) {
            // A workspace .helix directory isolates Helix from user and parent
            // configurations while leaving bundled syntax definitions in place.
            try t.dir.createDirPath(t.io, ".helix");
            const config = "[editor.lsp]\nenable = false\n";
            const wrap = "[editor.soft-wrap]\nenable = true\nwrap-indicator = \"\"\nmax-indent-retain = 0\n";
            try t.dir.writeFile(t.io, .{ .sub_path = ".helix/config.toml", .data = if (expected.wrapped) config ++ wrap else config });
        }
        const start = Pty.now();
        try spawnExternal(t, expected.name, expected.wrapped);
        return self.next(t, start, expected);
    }

    fn key(self: *Session, t: *Trial, bytes: []const u8, expected: Expected) !u64 {
        const start = Pty.now();
        try t.pty.write(bytes, start + timeout);
        return self.next(t, start, expected);
    }

    fn next(self: *Session, t: *Trial, start: u64, expected: Expected) !u64 {
        errdefer self.diagnostic();
        const deadline = start + timeout;
        var last_error: ?anyerror = null;
        var saw_boundary = false;
        while (true) {
            if (self.offset == self.len) {
                self.len = t.pty.read(&self.buf, deadline) catch |err| {
                    if (err == error.Timeout) {
                        if (!saw_boundary) return error.MissingCursorVisibility;
                        return last_error orelse error.MissingCursorVisibility;
                    }
                    return err;
                };
                self.received = Pty.now();
                self.offset = 0;
                if (self.received > deadline) {
                    if (!saw_boundary) return error.MissingCursorVisibility;
                    return last_error orelse error.MissingCursorVisibility;
                }
            }
            while (self.offset < self.len) {
                const byte = self.buf[self.offset];
                self.offset += 1;
                self.input_bytes += 1;
                const event = self.term.feed(byte) catch |err| {
                    std.debug.print("reference {s} stage {s}: {s} at input byte {d} (0x{x:0>2}), cursor {d},{d} visible={}\n", .{
                        @tagName(t.editor), t.stage,     @errorName(err),   self.input_bytes, byte,
                        self.term.x,        self.term.y, self.term.visible,
                    });
                    return err;
                };
                if (event == .reply) try t.pty.write(event.reply, deadline);
                if (self.term.sync or self.received < start) continue;
                if (event != .frame and !self.term.cursor_command) continue;
                if (t.editor == .vim and !self.term.visible) continue;
                if (t.editor == .helix and event != .frame and byte != 'l') continue;
                saw_boundary = true;
                expected.verify(t.editor, &self.term) catch |err| {
                    last_error = err;
                    continue;
                };
                return self.received - start;
            }
        }
    }
};

fn spawnExternal(t: *Trial, name: [:0]const u8, wrap: bool) !void {
    switch (t.editor) {
        .vim => {
            // Without smoothscroll Ctrl-u jumps to the logical line start.
            const opts = vim_options ++ [_][:0]const u8{ "--cmd", "set smoothscroll" };
            var args = opts ++ [_][:0]const u8{name};
            const n = if (wrap) opts.len else vim_options.len;
            args[n] = name;
            try t.pty.spawnArgs(t.exe, args[0 .. n + 1], t.cwd);
        },
        .helix => {
            const args = [_][:0]const u8{ "--config", ".helix/config.toml", name };
            try t.pty.spawnArgs(t.exe, args[0..], t.cwd);
        },
        .fie => unreachable,
    }
}

const Expected = struct {
    name: [:0]const u8,
    data: []const u8,
    profile: fixture.Profile = .text,
    stage: Stage = .startup,
    wrapped: bool = false,
    // All positions are zero-based. The top is a visual row; line and
    // column are logical coordinates also checked against the ruler.
    top: usize = 0,
    line: usize = 0,
    column: usize = 0,

    fn verify(self: Expected, editor: lab.Editor, term: *const ansi.Terminal) !void {
        const helix = editor == .helix;
        const gutter = if (!helix) 0 else if (self.wrapped) @as(usize, 7) else 4 + @max(4, std.fmt.count("{d}", .{self.data.len / 16 + 1}));
        const width = cols - gutter;
        const x = gutter + self.column % width;
        const visual = self.line + self.column / width;
        if (visual < self.top or visual - self.top >= body_rows or term.x != x or term.y != visual - self.top)
            return error.WrongCursor;
        if (term.visible == helix) return error.WrongCursorVisibility;
        if (helix) try expectDistinctBlock(&term.screen, term.y, x);

        for (0..body_rows) |y| {
            const row = &term.screen.chars[y];
            var buf: [64]u8 = undefined;
            if (helix) {
                const label = if (!self.wrapped or y == 0)
                    try std.fmt.bufPrint(&buf, "{d}", .{if (self.wrapped) 1 else self.top + y + 1})
                else
                    "";
                const start = gutter - 2 - label.len;
                try expectBlank(row, 0, start);
                try expectTextAt(row, start, label);
                try expectBlank(row, gutter - 2, gutter);
            }
            if (self.wrapped) {
                const start = @min((self.top + y) * width, self.data.len);
                const end = @min(start + width, self.data.len);
                // Vim replaces the first three cells with a continuation marker.
                const marker: usize = if (!helix and y == 0 and self.top > 0) 3 else 0;
                if (marker != 0) try expectTextAt(row, 0, "<<<");
                try expectLine(row, gutter + marker, self.data[start + marker .. end]);
            } else if (y == 0 and self.stage == .edit) {
                const first = try std.fmt.bufPrint(&buf, "const {s}item = 0;", .{fixture.keys[0 .. self.column - 6]});
                try expectLine(row, gutter, first);
            } else {
                try expectLine(row, gutter, self.data[16 * (self.top + y) ..][0..15]);
            }
        }
        if (!self.wrapped) try expectSyntax(&term.screen, gutter + 1, self.profile);
        if (helix) try self.helixStatus(&term.screen) else try self.vimStatus(&term.screen);
    }

    fn vimStatus(self: Expected, screen: *const vt.Screen) !void {
        const status = &screen.chars[status_row];
        try expectTextAt(status, 0, self.name);
        var pos = self.name.len;
        if (self.stage == .edit) {
            try expectTextAt(status, pos, " [+]");
            pos += 4;
        }
        try expectBlank(status, pos, 102);
        var buf: [32]u8 = undefined;
        const ruler = try std.fmt.bufPrint(&buf, "{d},{d}", .{ self.line + 1, self.column + 1 });
        try expectTextAt(status, 102, ruler);
        try expectBlank(status, 102 + ruler.len, 117);
        try expectTextAt(status, 117, if (self.wrapped) "All" else if (self.top == 0) "Top" else " 0%");
        try expectLine(&screen.chars[message_row], 0, if (self.stage == .insert or self.stage == .edit) "-- INSERT --" else "");
    }

    fn helixStatus(self: Expected, screen: *const vt.Screen) !void {
        const status = &screen.chars[status_row];
        const mode = if (self.stage == .insert or self.stage == .edit) " INS " else " NOR ";
        const marker = if (self.stage == .edit) "[+]" else "   ";
        var buf: [64]u8 = undefined;
        const left = try std.fmt.bufPrint(&buf, "{s}  {s} {s}", .{ mode, self.name, marker });
        try expectTextAt(status, 0, left);
        const right = try std.fmt.bufPrint(&buf, " 1 sel  {d}:{d} ", .{ self.line + 1, self.column + 1 });
        try expectBlank(status, left.len, cols - right.len);
        try expectTextAt(status, cols - right.len, right);
        try expectLine(&screen.chars[message_row], 0, if (self.stage == .startup) "Loaded 1 file." else "");
    }
};

fn expectTextAt(row: []const u8, x: usize, expected: []const u8) !void {
    if (x + expected.len > row.len) return error.WrongViewport;
    if (!std.mem.eql(u8, row[x .. x + expected.len], expected)) return error.WrongText;
}

fn expectBlank(row: []const u8, from: usize, to: usize) !void {
    if (from > to or to > row.len) return error.WrongViewport;
    for (row[from..to]) |cell| if (cell != ' ') return error.WrongText;
}

fn expectLine(row: []const u8, x: usize, line: []const u8) !void {
    try expectTextAt(row, x, line);
    try expectBlank(row, x + line.len, cols);
}

fn expectSyntax(screen: *const vt.Screen, keyword_x: usize, profile: fixture.Profile) !void {
    const keyword_fg = screen.fg[1][keyword_x];
    // Compare two printed glyphs on a non-cursor row. Blank cells may
    // retain terminal defaults rather than the buffer's text style.
    const baseline_fg = screen.fg[1][keyword_x + 5];
    if (ansi.sameColor(keyword_fg, baseline_fg, true) == (profile == .zig))
        return error.WrongSyntax;
}

fn expectDistinctBlock(screen: *const vt.Screen, y: usize, x: usize) !void {
    if (x >= cols or y >= body_rows) return error.WrongCursor;
    const block_bg = screen.bg[y][x];
    const left = if (x > 0) x - 1 else x + 1;
    const right = if (x + 1 < cols) x + 1 else x - 1;
    if (ansi.sameColor(block_bg, screen.bg[y][left], false) or
        ansi.sameColor(block_bg, screen.bg[y][right], false))
        return error.WrongCursor;
}

pub fn navigate(t: *Trial, profile: fixture.Profile, data: []const u8) !void {
    var session: Session = .{};
    var want: Expected = .{ .name = profile.name(), .profile = profile, .data = data };
    t.stage = "open";
    try t.sample("open", try session.open(t, want));

    t.stage = "cursor";
    want.stage = .moved;
    want.line = 6;
    _ = try session.key(t, "6j", want);
    for (0..8) |i| {
        const down = i % 2 == 0;
        want.line = if (down) 7 else 6;
        try t.sample("cursor", try session.key(t, if (down) "j" else "k", want));
    }

    t.stage = "scroll";
    want.top = body_rows / 2;
    want.line += want.top;
    try t.sample("scroll", try session.key(t, "\x04", want));
}

pub fn wrapped(t: *Trial, name: [:0]const u8, data: []u8) !void {
    const vim = t.editor == .vim;
    const width: usize = if (vim) cols else cols - 7;
    const bottom: usize = if (vim) body_rows - 1 else body_rows - 1 - 5;
    const end = t.size - 1;
    var want: Expected = .{ .name = name, .wrapped = true, .data = data[0..t.size] };
    var session: Session = .{};
    t.stage = "wrapped open";
    try t.sample("open", try session.open(t, want));
    t.stage = "wrapped seek line end";
    want.stage = .moved;
    want.column = end;
    want.top = end / width - bottom;
    _ = try session.key(t, if (vim) "$" else "gl", want);

    // Vim's $ keeps the goal at the last character of each visual row.
    t.stage = "wrapped move";
    want.column = if (vim) end / width * width - 1 else end - width;
    try t.sample("move", try session.key(t, if (vim) "gk" else "k", want));
    t.stage = "wrapped restore line end";
    want.column = end;
    _ = try session.key(t, if (vim) "gj" else "j", want);

    t.stage = "wrapped scroll";
    want.top -= body_rows / 2;
    want.column = end - (body_rows / 2) * width;
    if (vim) want.column -= want.column % width;
    try t.sample("scroll", try session.key(t, "\x15", want));

    t.stage = "wrapped insert mode";
    want.stage = .insert;
    want.column = t.size;
    want.top = end / width - bottom;
    _ = try session.key(t, "A", want);
    t.stage = "wrapped type";
    data[t.size] = 'x';
    want.data = data;
    want.column += 1;
    want.stage = .edit;
    try t.sample("type", try session.key(t, "x", want));
}

fn runFie(t: *Trial, profile: fixture.Profile, data: *const [65536]u8) !void {
    t.stage = "reference.startup";
    const startup = try t.open(profile.name());
    t.stage = "reference.verify_startup";
    try fixture.verify(&t.screen, data, profile, .startup, 0);
    t.stage = "reference.sample_startup";
    try t.sample("startup", startup);

    t.stage = "reference.move";
    _ = try t.key("6l");
    t.stage = "reference.verify_move";
    try fixture.verify(&t.screen, data, profile, .moved, 0);

    t.stage = "reference.insert";
    _ = try t.key("i");
    t.stage = "reference.verify_insert";
    try fixture.verify(&t.screen, data, profile, .insert, 0);

    for (0..fixture.keys.len) |i| {
        t.stage = "reference.edit";
        const ns = try t.key(fixture.keys[i..][0..1]);
        t.stage = "reference.verify_edit";
        try fixture.verify(&t.screen, data, profile, .edit, i + 1);
        t.stage = "reference.sample_edit";
        try t.sample(if (i == 0) "first_edit" else "later_edit", ns);
    }
}

fn runExternal(t: *Trial, profile: fixture.Profile, data: *const [65536]u8) !void {
    var session: Session = .{};
    var expected: Expected = .{ .name = profile.name(), .profile = profile, .data = data };

    t.stage = "reference.startup";
    const startup = try session.open(t, expected);
    t.stage = "reference.sample_startup";
    try t.sample("startup", startup);

    t.stage = "reference.move";
    expected.stage = .moved;
    expected.column = 6;
    _ = try session.key(t, "6l", expected);

    t.stage = "reference.insert";
    expected.stage = .insert;
    _ = try session.key(t, "i", expected);

    for (0..fixture.keys.len) |i| {
        t.stage = "reference.edit";
        expected.stage = .edit;
        expected.column += 1;
        const ns = try session.key(t, fixture.keys[i..][0..1], expected);
        t.stage = "reference.sample_edit";
        try t.sample(if (i == 0) "first_edit" else "later_edit", ns);
    }
}

fn run(t: *Trial, profile: fixture.Profile) !void {
    const data = try t.arena.create([65536]u8);
    fixture.generate(data);
    if (t.size != 65536) return error.InvalidSize;
    t.stage = "reference.fixture";
    try t.writeFile(profile.name(), data[0..]);
    if (t.editor == .fie) return runFie(t, profile, data);
    return runExternal(t, profile, data);
}

pub fn plain(t: *Trial) !void {
    try run(t, .text);
}

pub fn syntax(t: *Trial) !void {
    try run(t, .zig);
}

test "wrapped Vim frame needs the scrolled text, not just the right ruler and cursor" {
    var data: [8192]u8 = undefined;
    for (&data, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    var term: ansi.Terminal = .{ .x = 0, .y = 37 };
    const want: Expected = .{ .data = &data, .name = "wrapped.txt", .wrapped = true, .stage = .moved, .top = 12, .column = 5880 };
    for (0..38) |y| @memcpy(&term.screen.chars[y], data[(12 + y) * 120 ..][0..120]);
    @memcpy(term.screen.chars[0][0..3], "<<<");
    @memcpy(term.screen.chars[38][0..11], "wrapped.txt");
    @memcpy(term.screen.chars[38][102..108], "1,5881");
    @memcpy(term.screen.chars[38][117..], "All");
    try want.verify(.vim, &term);
    term.screen.chars[1][0] = '!';
    try std.testing.expectError(error.WrongText, want.verify(.vim, &term));
}

test "uniformly colored text on default padding is not evidence of syntax" {
    var screen: vt.Screen = .{};
    @memset(screen.fg[1][0..15], 153);
    try expectSyntax(&screen, 1, .text);
    try std.testing.expectError(error.WrongSyntax, expectSyntax(&screen, 1, .zig));
    @memset(screen.fg[1][0..5], 141);
    try expectSyntax(&screen, 1, .zig);
    try std.testing.expectError(error.WrongSyntax, expectSyntax(&screen, 1, .text));

    // Default white and explicit white have the same visible contrast.
    var white: vt.Screen = .{};
    white.fg[1][1] = 231;
    try std.testing.expectError(error.WrongSyntax, expectSyntax(&white, 1, .zig));
    try expectSyntax(&white, 1, .text);
}

test "cursor block contrast uses local cells and default color equivalence" {
    var screen: vt.Screen = .{};
    screen.bg[0][10] = 15;
    try expectDistinctBlock(&screen, 0, 10);

    screen.bg[0][11] = 15;
    try std.testing.expectError(error.WrongCursor, expectDistinctBlock(&screen, 0, 10));
    screen.bg[0][11] = vt.default_color;
    try expectDistinctBlock(&screen, 0, 10);

    // Explicit black and the terminal's default black are the same block.
    screen.bg[0][10] = 0;
    try std.testing.expectError(error.WrongCursor, expectDistinctBlock(&screen, 0, 10));
}
