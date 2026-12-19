const std = @import("std");

pub const rows = 40;
pub const cols = 120;
pub const default_color: u16 = 256;

pub const Event = union(enum) {
    none,
    frame,
    reply: []const u8,
    da1,
    paste_enabled,
};

const State = enum { ground, esc, csi, osc, osc_esc, apc, apc_esc, utf8 };

const Csi = struct {
    prefix: u8 = 0,
    params: []const u8,
    inter: []const u8,
};

const CellWidth = enum(u8) { narrow, lead, cont };

pub const Screen = struct {
    // The one-byte grid normally records width only. A workload can
    // reserve a non-ASCII byte to distinguish a specific wide scalar.
    tracked_wide: ?u21 = null,
    chars: [rows][cols]u8 = @splat(@splat(' ')),
    fg: [rows][cols]u16 = @splat(@splat(default_color)),
    bg: [rows][cols]u16 = @splat(@splat(default_color)),
    widths: [rows][cols]CellWidth = @splat(@splat(.narrow)),
    cursor_row: u8 = 0,
    cursor_col: u8 = 0,

    state: State = .ground,
    reply_buf: [24]u8 = undefined,
    csi_buf: [32]u8 = undefined,
    csi_len: usize = 0,
    osc_buf: [32]u8 = undefined,
    osc_len: usize = 0,
    str_len: usize = 0,
    cur_fg: u16 = default_color,
    cur_bg: u16 = default_color,
    pending_wrap: bool = false,
    sync_open: bool = false,
    scroll_top: u8 = 0,
    scroll_bottom: u8 = rows - 1,
    utf8_buf: [4]u8 = undefined,
    utf8_len: usize = 0,
    cpr_probes: u8 = 0,
    decrqm_mask: u8 = 0,
    da1_seen: bool = false,
    paste_enabled: bool = false,

    const expected_decrqm: u8 = 0b1111;

    pub const Error = error{ Syntax, Unsupported };

    pub fn feed(self: *Screen, byte: u8) Error!Event {
        switch (self.state) {
            .ground => {
                if (byte == 0x1b) {
                    self.state = .esc;
                    return .none;
                }
                if (byte >= 0x20 and byte <= 0x7e) return self.put(byte);
                if (byte >= 0xc2 and byte <= 0xf4) {
                    self.utf8_buf[0] = byte;
                    self.utf8_len = 1;
                    self.state = .utf8;
                    return .none;
                }
                return error.Unsupported;
            },
            .utf8 => {
                if (byte < 0x80 or byte > 0xbf) return error.Unsupported;
                self.utf8_buf[self.utf8_len] = byte;
                self.utf8_len += 1;
                const expected: usize = std.unicode.utf8ByteSequenceLength(self.utf8_buf[0]) catch return error.Unsupported;
                if (self.utf8_len < expected) return .none;
                const cp = std.unicode.utf8Decode(self.utf8_buf[0..self.utf8_len]) catch return error.Unsupported;
                self.state = .ground;
                self.utf8_len = 0;
                return self.putCodePoint(cp);
            },
            .esc => switch (byte) {
                '[' => {
                    self.csi_len = 0;
                    self.state = .csi;
                    return .none;
                },
                ']' => {
                    self.osc_len = 0;
                    self.state = .osc;
                    return .none;
                },
                '_' => {
                    self.str_len = 0;
                    self.state = .apc;
                    return .none;
                },
                else => return error.Syntax,
            },
            .csi => {
                if (byte >= 0x20 and byte <= 0x3f) {
                    if (self.csi_len == self.csi_buf.len) return error.Syntax;
                    self.csi_buf[self.csi_len] = byte;
                    self.csi_len += 1;
                    return .none;
                }
                if (byte >= 0x40 and byte <= 0x7e) {
                    self.state = .ground;
                    return self.dispatchCsi(byte);
                }
                return error.Syntax;
            },
            .osc => {
                if (byte == 0x1b) {
                    self.state = .osc_esc;
                    return .none;
                }
                if (byte < 0x20 or byte > 0x7e) return error.Syntax;
                if (self.osc_len == self.osc_buf.len) return error.Syntax;
                self.osc_buf[self.osc_len] = byte;
                self.osc_len += 1;
                return .none;
            },
            .osc_esc => {
                if (byte != '\\') return error.Syntax;
                self.state = .ground;
                return self.finishOsc();
            },
            .apc => {
                if (byte == 0x1b) {
                    self.state = .apc_esc;
                    return .none;
                }
                if (byte < 0x20 or byte > 0x7e) return error.Syntax;
                if (self.str_len == 0 and byte != 'G') return error.Syntax;
                if (self.str_len == 512) return error.Syntax;
                self.str_len += 1;
                return .none;
            },
            .apc_esc => {
                if (byte != '\\') return error.Syntax;
                self.state = .ground;
                return .none;
            },
        }
    }

    fn finishOsc(self: *Screen) Error!Event {
        const body = self.osc_buf[0..self.osc_len];
        // OSC 66 text sizing probes and the OSC 7501 program-status query
        // are ignored: this decoder never renders either effect.
        if (std.mem.startsWith(u8, body, "66;")) return .none;
        if (std.mem.eql(u8, body, "7501;?")) return .none;
        return error.Syntax;
    }

    fn dispatchCsi(self: *Screen, final: u8) Error!Event {
        const parsed = try splitCsi(self.csi_buf[0..self.csi_len]);
        switch (final) {
            'm' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0) return error.Syntax;
                return self.applySgr(parsed.params);
            },
            'H' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0) return error.Syntax;
                return self.cup(parsed.params);
            },
            'J' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0) return error.Syntax;
                if (parsed.params.len != 0 and !std.mem.eql(u8, parsed.params, "0")) return error.Syntax;
                if (!self.sync_open) return error.Syntax;
                self.eraseBelow();
                return .none;
            },
            'p' => {
                if (parsed.prefix != '?' or !std.mem.eql(u8, parsed.inter, "$")) return error.Syntax;
                return self.decrqm(parsed.params);
            },
            'n' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0 or !std.mem.eql(u8, parsed.params, "6")) return error.Syntax;
                return self.cprProbe();
            },
            'c' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0 or parsed.params.len != 0) return error.Syntax;
                return self.da1Query();
            },
            'u' => {
                // Kitty keyboard capability query.
                if (parsed.prefix != '?' or parsed.inter.len != 0 or parsed.params.len != 0) return error.Syntax;
                return .none;
            },
            'q' => return csiQ(parsed),
            'h', 'l' => return self.modeSet(parsed, final == 'h'),
            'r' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0) return error.Syntax;
                return self.setScrollRegion(parsed.params);
            },
            'S' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0) return error.Syntax;
                return self.scrollCommand(parsed.params, true);
            },
            'T' => {
                if (parsed.prefix != 0 or parsed.inter.len != 0) return error.Syntax;
                return self.scrollCommand(parsed.params, false);
            },
            else => return error.Syntax,
        }
    }

    fn modeSet(self: *Screen, parsed: Csi, on: bool) Error!Event {
        if (parsed.prefix != '?' or parsed.inter.len != 0) return error.Syntax;
        const mode = try parseSingle(parsed.params);
        switch (mode) {
            1049 => return if (on and !self.da1_seen) .none else error.Unsupported,
            25, 2048 => return .none,
            2026 => {
                if (on) {
                    if (self.sync_open) return error.Syntax;
                    self.sync_open = true;
                    return .none;
                }
                if (!self.sync_open) return error.Syntax;
                self.sync_open = false;
                return .frame;
            },
            2004 => {
                self.paste_enabled = on;
                return if (on) .paste_enabled else .none;
            },
            else => return error.Unsupported,
        }
    }

    fn decrqm(self: *Screen, params: []const u8) Error!Event {
        if (self.da1_seen) return error.Syntax;
        const ps = try parseSingle(params);
        const bit: u8 = switch (ps) {
            1016 => 1,
            2027 => 2,
            2031 => 4,
            5522 => 8,
            else => return error.Syntax,
        };
        if (self.decrqm_mask & bit != 0) return error.Syntax;
        self.decrqm_mask |= bit;
        const reply = std.fmt.bufPrint(&self.reply_buf, "\x1b[?{d};0$y", .{ps}) catch return error.Syntax;
        return .{ .reply = reply };
    }

    fn cprProbe(self: *Screen) Error!Event {
        if (self.da1_seen or self.cpr_probes >= 2) return error.Syntax;
        self.cpr_probes += 1;
        return .{ .reply = "\x1b[1;1R" };
    }

    fn da1Query(self: *Screen) Error!Event {
        if (self.da1_seen) return error.Syntax;
        if (self.cpr_probes != 2 or self.decrqm_mask != expected_decrqm) return error.Syntax;
        self.da1_seen = true;
        return .da1;
    }

    fn cup(self: *Screen, params: []const u8) Error!Event {
        var row: u16 = 1;
        var col: u16 = 1;
        if (params.len != 0) {
            var it = std.mem.splitScalar(u8, params, ';');
            const first = it.next().?;
            if (first.len != 0) row = try parseNumber(first);
            if (it.next()) |second| {
                if (second.len != 0) col = try parseNumber(second);
                if (it.next() != null) return error.Syntax;
            }
        }
        if (row == 0) row = 1;
        if (col == 0) col = 1;
        if (row > rows or col > cols) return error.Syntax;
        self.cursor_row = @intCast(row - 1);
        self.cursor_col = @intCast(col - 1);
        self.pending_wrap = false;
        return .none;
    }

    fn applySgr(self: *Screen, params: []const u8) Error!Event {
        if (params.len == 0) {
            self.cur_fg = default_color;
            self.cur_bg = default_color;
            return .none;
        }
        var tokens = std.mem.splitScalar(u8, params, ';');
        while (tokens.next()) |token| {
            if (token.len == 0) {
                self.cur_fg = default_color;
                self.cur_bg = default_color;
                continue;
            }
            var fields = std.mem.splitScalar(u8, token, ':');
            const code = try parseNumber(fields.next().?);
            switch (code) {
                0 => {
                    self.cur_fg = default_color;
                    self.cur_bg = default_color;
                },
                1, 2, 3, 9, 22, 23, 29, 59 => {},
                4 => {
                    if (fields.next()) |style| {
                        const value = try parseNumber(style);
                        if (value > 5) return error.Unsupported;
                    }
                },
                24 => {},
                30...37 => self.cur_fg = code - 30,
                39 => self.cur_fg = default_color,
                40...47 => self.cur_bg = code - 40,
                49 => self.cur_bg = default_color,
                90...97 => self.cur_fg = 8 + (code - 90),
                100...107 => self.cur_bg = 8 + (code - 100),
                38, 48 => {
                    const kind = try parseNumber(fields.next() orelse return error.Syntax);
                    if (kind != 5) return error.Unsupported;
                    const index = try parseNumber(fields.next() orelse return error.Syntax);
                    if (index > 255) return error.Syntax;
                    if (code == 38) self.cur_fg = index else self.cur_bg = index;
                },
                58 => {
                    const kind = try parseNumber(fields.next() orelse return error.Syntax);
                    if (kind != 5) return error.Unsupported;
                    const index = try parseNumber(fields.next() orelse return error.Syntax);
                    if (index > 255) return error.Syntax;
                },
                else => return error.Unsupported,
            }
            if (fields.next() != null) return error.Syntax;
        }
        return .none;
    }

    fn put(self: *Screen, byte: u8) Error!Event {
        if (!self.sync_open) return error.Syntax;
        try self.writeCell(byte);
        return .none;
    }

    fn putCodePoint(self: *Screen, cp: u21) Error!Event {
        if (!self.sync_open) return error.Syntax;
        if (cp == 0x21aa) {
            // The renderer marks wrapped continuations with U+21AA.
            try self.writeCell('>');
            return .none;
        }
        switch (codePointWidth(cp)) {
            0 => {},
            2 => {
                if (self.pending_wrap or @as(usize, self.cursor_col) + 2 > cols) try self.wrapLine();
                try self.writeWide(if (self.tracked_wide == cp) 0x80 else '?');
            },
            else => try self.writeCell('?'),
        }
        return .none;
    }

    fn wrapLine(self: *Screen) Error!void {
        if (self.cursor_row == self.scroll_bottom) {
            self.scroll(1, true);
        } else if (self.cursor_row + 1 < rows) {
            self.cursor_row += 1;
        } else return error.Unsupported;
        self.cursor_col = 0;
        self.pending_wrap = false;
    }

    fn clearPartner(self: *Screen, r: usize, c: usize) void {
        switch (self.widths[r][c]) {
            .lead => if (c + 1 < cols) self.blankCell(r, c + 1),
            .cont => if (c > 0) self.blankCell(r, c - 1),
            .narrow => {},
        }
        self.widths[r][c] = .narrow;
    }

    fn blankCell(self: *Screen, r: usize, c: usize) void {
        self.chars[r][c] = ' ';
        self.fg[r][c] = default_color;
        self.bg[r][c] = default_color;
        self.widths[r][c] = .narrow;
    }

    fn storeCell(self: *Screen, r: usize, c: usize, byte: u8, kind: CellWidth) void {
        self.chars[r][c] = byte;
        self.fg[r][c] = self.cur_fg;
        self.bg[r][c] = self.cur_bg;
        self.widths[r][c] = kind;
    }

    fn writeCell(self: *Screen, byte: u8) Error!void {
        if (self.pending_wrap) try self.wrapLine();
        const r: usize = self.cursor_row;
        const c: usize = self.cursor_col;
        self.clearPartner(r, c);
        self.storeCell(r, c, byte, .narrow);
        if (c + 1 < cols) {
            self.cursor_col = @intCast(c + 1);
        } else {
            self.pending_wrap = true;
        }
    }

    fn writeWide(self: *Screen, marker: u8) Error!void {
        const r: usize = self.cursor_row;
        const c: usize = self.cursor_col;
        self.clearPartner(r, c);
        self.clearPartner(r, c + 1);
        self.storeCell(r, c, marker, .lead);
        self.storeCell(r, c + 1, ' ', .cont);
        if (c + 2 < cols) {
            self.cursor_col = @intCast(c + 2);
        } else {
            self.cursor_col = @intCast(cols - 1);
            self.pending_wrap = true;
        }
    }

    fn setScrollRegion(self: *Screen, params: []const u8) Error!Event {
        if (!self.sync_open) return error.Syntax;
        var top: u16 = 1;
        var bottom: u16 = rows;
        if (params.len != 0) {
            var it = std.mem.splitScalar(u8, params, ';');
            const first = it.next().?;
            if (first.len != 0) {
                top = try parseNumber(first);
                if (top == 0) top = 1;
            }
            if (it.next()) |second| {
                if (second.len != 0) {
                    bottom = try parseNumber(second);
                    if (bottom == 0) bottom = rows;
                }
                if (it.next() != null) return error.Syntax;
            }
        }
        if (top > rows or bottom > rows or top >= bottom) return error.Syntax;
        self.scroll_top = @intCast(top - 1);
        self.scroll_bottom = @intCast(bottom - 1);
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.pending_wrap = false;
        return .none;
    }

    fn scrollCommand(self: *Screen, params: []const u8, up: bool) Error!Event {
        if (!self.sync_open) return error.Syntax;
        var count: u16 = 1;
        if (params.len != 0) {
            count = try parseSingle(params);
            if (count == 0) count = 1;
        }
        self.scroll(@min(@as(usize, count), @as(usize, rows)), up);
        return .none;
    }

    fn scroll(self: *Screen, count: usize, up: bool) void {
        const top: usize = self.scroll_top;
        const bottom: usize = self.scroll_bottom;
        const height = bottom - top + 1;
        if (count >= height) {
            self.blankRows(top, bottom);
            return;
        }
        if (up) {
            var r = top;
            while (r <= bottom - count) : (r += 1) self.copyRow(r, r + count);
            self.blankRows(bottom - count + 1, bottom);
        } else {
            var r = bottom;
            while (true) {
                self.copyRow(r, r - count);
                if (r == top + count) break;
                r -= 1;
            }
            self.blankRows(top, top + count - 1);
        }
    }

    fn copyRow(self: *Screen, dst: usize, src: usize) void {
        self.chars[dst] = self.chars[src];
        self.fg[dst] = self.fg[src];
        self.bg[dst] = self.bg[src];
        self.widths[dst] = self.widths[src];
    }

    fn blankRange(self: *Screen, r: usize, first: usize, last: usize) void {
        if (first >= last) return;
        @memset(self.chars[r][first..last], ' ');
        @memset(self.fg[r][first..last], default_color);
        @memset(self.bg[r][first..last], default_color);
        @memset(self.widths[r][first..last], .narrow);
    }

    fn blankRows(self: *Screen, first: usize, last: usize) void {
        var r = first;
        while (r <= last) : (r += 1) self.blankRange(r, 0, cols);
    }

    fn eraseBelow(self: *Screen) void {
        const start_row: usize = self.cursor_row;
        const start_col: usize = self.cursor_col;
        if (start_col > 0 and self.widths[start_row][start_col] == .cont)
            self.blankCell(start_row, start_col - 1);
        self.blankRange(start_row, start_col, cols);
        if (start_row + 1 < rows) self.blankRows(start_row + 1, rows - 1);
    }
};

fn splitCsi(body: []const u8) Screen.Error!Csi {
    var i: usize = 0;
    var prefix: u8 = 0;
    if (body.len > 0 and std.mem.indexOfScalar(u8, "?<=>", body[0]) != null) {
        prefix = body[0];
        i = 1;
    }
    const params_start = i;
    while (i < body.len and body[i] >= 0x30 and body[i] <= 0x3f) : (i += 1) {
        const c = body[i];
        if (!(std.ascii.isDigit(c) or c == ';' or c == ':')) return error.Syntax;
    }
    const params = body[params_start..i];
    const inter_start = i;
    while (i < body.len and body[i] >= 0x20 and body[i] <= 0x2f) : (i += 1) {}
    if (i != body.len) return error.Syntax;
    return .{ .prefix = prefix, .params = params, .inter = body[inter_start..] };
}

fn csiQ(parsed: Csi) Screen.Error!Event {
    // XTVERSION query: CSI > 0 q.
    if (parsed.prefix == '>' and parsed.inter.len == 0 and std.mem.eql(u8, parsed.params, "0")) return .none;
    // Multi-cursor query: CSI > SP q.
    if (parsed.prefix == '>' and parsed.params.len == 0 and std.mem.eql(u8, parsed.inter, " ")) return .none;
    // Cursor shape: CSI Ps SP q.
    if (parsed.prefix == 0 and std.mem.eql(u8, parsed.inter, " ")) {
        if (parsed.params.len != 0) _ = try parseNumber(parsed.params);
        return .none;
    }
    return error.Unsupported;
}

fn parseSingle(params: []const u8) Screen.Error!u16 {
    if (params.len == 0) return error.Syntax;
    return parseNumber(params);
}

fn parseNumber(text: []const u8) Screen.Error!u16 {
    if (text.len == 0) return error.Syntax;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.Syntax;
    return std.fmt.parseInt(u16, text, 10) catch error.Syntax;
}

const codePointWidth = @import("width").codePointWidth;

fn expectNone(s: *Screen, bytes: []const u8) !void {
    for (bytes) |b| try std.testing.expect(try s.feed(b) == .none);
}

fn expectOnlyEvent(s: *Screen, bytes: []const u8, want: Event) !void {
    try expectNone(s, bytes[0 .. bytes.len - 1]);
    const result = try s.feed(bytes[bytes.len - 1]);
    try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(result));
    if (want == .reply) try std.testing.expectEqualStrings(want.reply, result.reply);
}

fn feedAll(s: *Screen, bytes: []const u8) Screen.Error!Event {
    var event: Event = .none;
    for (bytes) |b| event = try s.feed(b);
    return event;
}

fn skip(s: *Screen, bytes: []const u8) Screen.Error!void {
    for (bytes) |b| _ = try s.feed(b);
}

fn countFrames(s: *Screen, bytes: []const u8) !usize {
    var frames: usize = 0;
    for (bytes) |b| switch (try s.feed(b)) {
        .frame => frames += 1,
        .none, .reply, .da1, .paste_enabled => {},
    };
    return frames;
}

fn expectSameScreen(a: *const Screen, b: *const Screen) !void {
    for (0..rows) |r| {
        try std.testing.expectEqualSlices(u8, a.chars[r][0..], b.chars[r][0..]);
        try std.testing.expectEqualSlices(u16, a.fg[r][0..], b.fg[r][0..]);
        try std.testing.expectEqualSlices(u16, a.bg[r][0..], b.bg[r][0..]);
    }
    try std.testing.expectEqual(a.cursor_row, b.cursor_row);
    try std.testing.expectEqual(a.cursor_col, b.cursor_col);
}

test "frames update text and indexed colors and repeat" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m");
    try expectNone(&s, "\x1b[1;1H\x1b[1m\x1b[38:5:244m\x1b[48:5:17mA\x1b[39m\x1b[49m B");
    try expectNone(&s, "\x1b[2;3H\x1b[4:2m\x1b[38:5:196mZ\x1b[24m");
    try expectOnlyEvent(&s, "\x1b[?2026l", .frame);

    try std.testing.expectEqual(@as(u8, 'A'), s.chars[0][0]);
    try std.testing.expectEqual(@as(u16, 244), s.fg[0][0]);
    try std.testing.expectEqual(@as(u16, 17), s.bg[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[0][1]);
    try std.testing.expectEqual(default_color, s.fg[0][1]);
    try std.testing.expectEqual(default_color, s.bg[0][1]);
    try std.testing.expectEqual(@as(u8, 'B'), s.chars[0][2]);
    try std.testing.expectEqual(@as(u8, 'Z'), s.chars[1][2]);
    try std.testing.expectEqual(@as(u16, 196), s.fg[1][2]);
    try std.testing.expectEqual(default_color, s.bg[1][2]);
    try std.testing.expectEqual(@as(u8, 1), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 3), s.cursor_col);

    try expectNone(&s, "\x1b[?2026h\x1b[2;3H\x1b[38:5:33mQ");
    try expectOnlyEvent(&s, "\x1b[?2026l", .frame);
    try std.testing.expectEqual(@as(u8, 'A'), s.chars[0][0]);
    try std.testing.expectEqual(@as(u8, 'Q'), s.chars[1][2]);
    try std.testing.expectEqual(@as(u16, 33), s.fg[1][2]);
    try std.testing.expectEqual(default_color, s.bg[1][2]);
}

test "Vaxis probes reply in order and DA1 completes the exchange" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?1049h");
    try expectOnlyEvent(&s, "\x1b[?1016$p", .{ .reply = "\x1b[?1016;0$y" });
    try expectOnlyEvent(&s, "\x1b[?2027$p", .{ .reply = "\x1b[?2027;0$y" });
    try expectOnlyEvent(&s, "\x1b[?2031$p", .{ .reply = "\x1b[?2031;0$y" });
    try expectOnlyEvent(&s, "\x1b[?5522$p", .{ .reply = "\x1b[?5522;0$y" });
    try expectNone(&s, "\x1b[?2048h\x1b[H\x1b]66;w=1; \x1b\\");
    try expectOnlyEvent(&s, "\x1b[6n", .{ .reply = "\x1b[1;1R" });
    try expectNone(&s, "\x1b[H\x1b]66;s=2; \x1b\\\x1b[> q");
    try expectOnlyEvent(&s, "\x1b[6n", .{ .reply = "\x1b[1;1R" });
    try expectNone(&s, "\x1b[>0q\x1b[?u\x1b_Gi=4294967295,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\");
    try expectNone(&s, "\x1b_Ga=t,i=4294967294,s=1,v=1,f=24,q=2;AAAA\x1b\\\x1b]7501;?\x1b\\");
    try expectOnlyEvent(&s, "\x1b[c", .da1);
    try expectOnlyEvent(&s, "\x1b[?2004h", .paste_enabled);
    try expectNone(&s, "\x1b[?2004l\x1b[?25h\x1b[0 q");
}

test "handshake rejects missing probes, missing DECRQM and duplicates" {
    {
        var s: Screen = .{};
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[c"));
    }
    {
        var s: Screen = .{};
        try skip(&s, "\x1b[?1016$p\x1b[?2027$p\x1b[?2031$p\x1b[?5522$p\x1b[6n");
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[c"));
    }
    {
        var s: Screen = .{};
        try skip(&s, "\x1b[6n\x1b[6n");
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[c"));
    }
    {
        var s: Screen = .{};
        try skip(&s, "\x1b[6n\x1b[6n");
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[6n"));
    }
    {
        var s: Screen = .{};
        try skip(&s, "\x1b[?1016$p");
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[?1016$p"));
    }
    {
        var s: Screen = .{};
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[?999$p"));
    }
    {
        var s: Screen = .{};
        try skip(&s, "\x1b[?1016$p\x1b[?2027$p\x1b[?2031$p\x1b[?5522$p\x1b[6n\x1b[6n\x1b[c");
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[c"));
    }
}

test "unsupported effects and unknown display sequences fail" {
    const cases = [_]struct { bytes: []const u8, expected: Screen.Error }{
        .{ .bytes = "\x1b[2J", .expected = error.Syntax },
        .{ .bytes = "\x1b[5;5r", .expected = error.Syntax },
        .{ .bytes = "\x1b[?1002h", .expected = error.Unsupported },
        .{ .bytes = "\x1b[38:2:1:2:3m", .expected = error.Unsupported },
        .{ .bytes = "\x1b[38;5;200m", .expected = error.Syntax },
        .{ .bytes = "\x1b[6m", .expected = error.Unsupported },
        .{ .bytes = "\x1b]2;title\x1b\\", .expected = error.Syntax },
        .{ .bytes = "\x1b_Ppayload\x1b\\", .expected = error.Syntax },
        .{ .bytes = "\n", .expected = error.Unsupported },
        .{ .bytes = "\x80", .expected = error.Unsupported },
        .{ .bytes = "\xc3\x28", .expected = error.Unsupported },
        .{ .bytes = "\x1b[41;1H", .expected = error.Syntax },
        .{ .bytes = "\x1b[1;xH", .expected = error.Syntax },
        .{ .bytes = "\x1b[?2026l", .expected = error.Syntax },
        .{ .bytes = "\x1b[X", .expected = error.Syntax },
    };
    for (cases) |case| {
        var s: Screen = .{};
        try std.testing.expectError(case.expected, feedAll(&s, case.bytes));
    }
    {
        var s: Screen = .{};
        try expectNone(&s, "\x1b[?2026h");
        try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[?2026h"));
    }
}

test "CUP bounds, deferred wrap and erase below cursor" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[3;4H");
    try std.testing.expectEqual(@as(u8, 2), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 3), s.cursor_col);
    try expectNone(&s, "\x1b[H");
    try std.testing.expectEqual(@as(u8, 0), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 0), s.cursor_col);
    try expectNone(&s, "\x1b[40;120H");
    try std.testing.expectEqual(@as(u8, 39), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 119), s.cursor_col);
    try expectNone(&s, "A");
    try std.testing.expectEqual(@as(u8, 'A'), s.chars[39][119]);
    try expectNone(&s, "B");
    try std.testing.expectEqual(@as(u8, 'A'), s.chars[38][119]);
    try std.testing.expectEqual(@as(u8, 'B'), s.chars[39][0]);
    try std.testing.expectEqual(@as(u8, 39), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 1), s.cursor_col);

    var e: Screen = .{};
    try expectNone(&e, "\x1b[?2026h\x1b[1;1HAB\x1b[2;1H\x1b[38:5:100mCD\x1b[1;2H\x1b[J");
    try std.testing.expectEqual(@as(u8, 'A'), e.chars[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), e.chars[0][1]);
    try std.testing.expectEqual(@as(u8, ' '), e.chars[1][0]);
    try std.testing.expectEqual(default_color, e.fg[1][0]);
    try std.testing.expectEqual(@as(u8, 0), e.cursor_row);
    try std.testing.expectEqual(@as(u8, 1), e.cursor_col);
}

test "a later empty update cannot validate an unsynchronized edit" {
    var s: Screen = .{};
    try std.testing.expectError(error.Syntax, feedAll(&s, "x\x1b[?2026h\x1b[?2026l"));
    try std.testing.expectError(error.Syntax, feedAll(&s, "\x1b[J"));
}

test "streaming splits at every byte boundary keep frame decisions" {
    const payload = "\x1b[?2026h\x1b[1;1Hhello\x1b[3;5H\x1b[38:5:200mworld\x1b[?2026l" ++
        "\x1b[?2026h\x1b[1;2HX\x1b[?2026l";
    var reference: Screen = .{};
    try std.testing.expectEqual(@as(usize, 2), try countFrames(&reference, payload));

    var cut: usize = 0;
    while (cut <= payload.len) : (cut += 1) {
        var s: Screen = .{};
        var frames: usize = 0;
        frames += try countFrames(&s, payload[0..cut]);
        frames += try countFrames(&s, payload[cut..]);
        try std.testing.expectEqual(@as(usize, 2), frames);
        try expectSameScreen(&s, &reference);
    }

    var truncated: Screen = .{};
    try std.testing.expectEqual(@as(usize, 1), try countFrames(&truncated, payload[0 .. payload.len - 1]));
}

test "streaming partial queries and sync resets emit only on completion" {
    const query = "\x1b[?1016$p";
    var cut: usize = 0;
    while (cut < query.len) : (cut += 1) {
        var s: Screen = .{};
        try expectNone(&s, query[0..cut]);
        try expectOnlyEvent(&s, query[cut..], .{ .reply = "\x1b[?1016;0$y" });
    }

    const reset = "\x1b[?2026l";
    cut = 0;
    while (cut < reset.len) : (cut += 1) {
        var s: Screen = .{};
        try expectNone(&s, "\x1b[?2026h");
        try expectNone(&s, reset[0..cut]);
        try expectOnlyEvent(&s, reset[cut..], .frame);
    }
}

test "DECSTBM homes the cursor and SU scrolls only the region" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m");
    try expectNone(&s, "\x1b[1;1H\x1b[38:5:10mAA\x1b[2;1H\x1b[38:5:20mBB" ++
        "\x1b[3;1H\x1b[38:5:30mCC\x1b[4;1H\x1b[38:5:40mDD\x1b[5;1H\x1b[38:5:50mEE");
    try expectNone(&s, "\x1b[2;4r");
    try std.testing.expectEqual(@as(u8, 0), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 0), s.cursor_col);
    try expectNone(&s, "\x1b[1S\x1b[r");
    try std.testing.expectEqual(@as(u8, 'A'), s.chars[0][0]);
    try std.testing.expectEqual(@as(u16, 10), s.fg[0][0]);
    try std.testing.expectEqual(@as(u8, 'C'), s.chars[1][0]);
    try std.testing.expectEqual(@as(u16, 30), s.fg[1][0]);
    try std.testing.expectEqual(@as(u8, 'D'), s.chars[2][0]);
    try std.testing.expectEqual(@as(u16, 40), s.fg[2][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[3][0]);
    try std.testing.expectEqual(default_color, s.fg[3][0]);
    try std.testing.expectEqual(@as(u8, 'E'), s.chars[4][0]);
    try std.testing.expectEqual(@as(u16, 50), s.fg[4][0]);
    try expectOnlyEvent(&s, "\x1b[?2026l", .frame);
}

test "SD scrolls down and clipping blanks only the region" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[1;1HA\x1b[2;1HB\x1b[3;1HC\x1b[4;1HD\x1b[5;1HE");
    try expectNone(&s, "\x1b[2;4r\x1b[2T");
    try std.testing.expectEqual(@as(u8, 'A'), s.chars[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[1][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[2][0]);
    try std.testing.expectEqual(@as(u8, 'B'), s.chars[3][0]);
    try std.testing.expectEqual(@as(u8, 'E'), s.chars[4][0]);
    // SD leaves the cursor at the home position DECSTBM chose.
    try expectNone(&s, "Z");
    try std.testing.expectEqual(@as(u8, 'Z'), s.chars[0][0]);
    // A count at least as tall as the region blanks every region row.
    try expectNone(&s, "\x1b[2;4r\x1b[9S");
    try std.testing.expectEqual(@as(u8, 'Z'), s.chars[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[1][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[2][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[3][0]);
    try std.testing.expectEqual(@as(u8, 'E'), s.chars[4][0]);
    // Reset restores full-screen scrolling.
    try expectNone(&s, "\x1b[1;1HA\x1b[2;1HB\x1b[r\x1b[1S");
    try std.testing.expectEqual(@as(u8, 'B'), s.chars[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[39][0]);
    try expectOnlyEvent(&s, "\x1b[?2026l", .frame);
}

test "a Vaxis scroll update split at every byte keeps the region" {
    const head = "\x1b[?2026h\x1b[1;1HAA\x1b[2;1HBB\x1b[3;1HCC\x1b[4;1HDD";
    const scroll = "\x1b[2;4r\x1b[1S\x1b[r\x1b[?2026l";
    var reference: Screen = .{};
    try std.testing.expectEqual(@as(usize, 1), try countFrames(&reference, head ++ scroll));
    try std.testing.expectEqual(@as(u8, 'C'), reference.chars[1][0]);
    var cut: usize = 0;
    while (cut <= scroll.len) : (cut += 1) {
        var s: Screen = .{};
        try skip(&s, head);
        var frames: usize = 0;
        frames += try countFrames(&s, scroll[0..cut]);
        frames += try countFrames(&s, scroll[cut..]);
        try std.testing.expectEqual(@as(usize, 1), frames);
        try expectSameScreen(&s, &reference);
    }
}

test "scrolling rejects invalid regions and unsynchronized updates" {
    const bad = [_][]const u8{
        "\x1b[5;5r",
        "\x1b[2;1r",
        "\x1b[0;1r",
        "\x1b[1;41r",
        "\x1b[41;41r",
        "\x1b[1;2;3r",
        "\x1b[?2;5r",
        "\x1b[2;5$r",
        "\x1b[1;2S",
        "\x1b[1;2T",
        "\x1b[?1S",
        "\x1b[1$T",
    };
    for (bad) |bytes| {
        var s: Screen = .{};
        try expectNone(&s, "\x1b[?2026h");
        try std.testing.expectError(error.Syntax, feedAll(&s, bytes));
    }
    for ([_][]const u8{ "\x1b[2;5r", "\x1b[r", "\x1b[1S", "\x1b[1T" }) |bytes| {
        var s: Screen = .{};
        try std.testing.expectError(error.Syntax, feedAll(&s, bytes));
    }
}

test "UTF-8 maps wrap marker, borders, wide CJK and drops combining marks" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[38:5:17m");
    try expectNone(&s, "\xe2\x86\xaa\xe2\x95\xad\xe2\x80\xba\xe2\x80\xa6");
    try std.testing.expectEqualSlices(u8, ">???", s.chars[0][0..4]);
    for (0..4) |c| try std.testing.expectEqual(@as(u16, 17), s.fg[0][c]);
    try std.testing.expectEqual(@as(u8, 4), s.cursor_col);
    try expectNone(&s, "\x1b[48:5:200m\xe4\xb8\xad");
    try std.testing.expectEqual(@as(u8, '?'), s.chars[0][4]);
    try std.testing.expectEqual(@as(u8, ' '), s.chars[0][5]);
    try std.testing.expectEqual(@as(u16, 200), s.bg[0][4]);
    try std.testing.expectEqual(@as(u16, 200), s.bg[0][5]);
    try std.testing.expectEqual(@as(u8, 6), s.cursor_col);
    try expectNone(&s, "\xcc\x81\xe2\x80\x8d");
    try std.testing.expectEqual(@as(u8, ' '), s.chars[0][6]);
    try std.testing.expectEqual(@as(u8, 6), s.cursor_col);
    try expectNone(&s, "\xf0\x9f\x98\x80");
    try std.testing.expectEqualSlices(u8, "? ", s.chars[0][6..8]);
    try std.testing.expectEqual(@as(u16, 200), s.bg[0][7]);
    try std.testing.expectEqual(@as(u8, 8), s.cursor_col);
    try expectOnlyEvent(&s, "\x1b[?2026l", .frame);
}

test "a different wide character cannot satisfy a tracked glyph" {
    var s: Screen = .{ .tracked_wide = '中' };
    try expectNone(&s, "\x1b[?2026h中文");
    try std.testing.expectEqualStrings("\x80 ? ", s.chars[0][0..4]);
}

test "combining marks keep pending wrap and wide cells wrap at the last column" {
    var w: Screen = .{};
    try expectNone(&w, "\x1b[?2026h\x1b[1;120Hx\xcc\x81");
    try std.testing.expectEqual(@as(u8, 'x'), w.chars[0][119]);
    try std.testing.expectEqual(@as(u8, 0), w.cursor_row);
    try expectNone(&w, "y");
    try std.testing.expectEqual(@as(u8, 'y'), w.chars[1][0]);
    try expectOnlyEvent(&w, "\x1b[?2026l", .frame);

    var v: Screen = .{};
    try expectNone(&v, "\x1b[?2026h\x1b[1;120H\xe4\xb8\xad");
    try std.testing.expectEqual(@as(u8, ' '), v.chars[0][119]);
    try std.testing.expectEqualSlices(u8, "? ", v.chars[1][0..2]);
    try std.testing.expectEqual(@as(u8, 2), v.cursor_col);
    try std.testing.expectEqual(@as(u8, 1), v.cursor_row);
    try expectOnlyEvent(&v, "\x1b[?2026l", .frame);

    var bottom: Screen = .{};
    try expectNone(&bottom, "\x1b[?2026h\x1b[40;120H");
    try expectNone(&bottom, "\xe4\xb8\xad");
    try std.testing.expectEqualSlices(u8, "? ", bottom.chars[39][0..2]);
    try std.testing.expectEqual(@as(u8, 39), bottom.cursor_row);
    try std.testing.expectEqual(@as(u8, 2), bottom.cursor_col);
}

test "malformed UTF-8 fails and valid UTF-8 needs an open frame" {
    const cases = [_][]const u8{
        "\x80",
        "\xc0\x80",
        "\xc3\x28",
        "\xed\xa0\x80",
        "\xf4\x90\x80\x80",
        "\xf5\x80\x80\x80",
        "\x1b[?2026h\x1b[1;1H\xe4\xb8\x1b[?2026l",
    };
    for (cases) |bytes| {
        var s: Screen = .{};
        try std.testing.expectError(error.Unsupported, feedAll(&s, bytes));
    }
    {
        var s: Screen = .{};
        try std.testing.expectError(error.Syntax, feedAll(&s, "\xe4\xb8\xad"));
    }
}

test "UTF-8 split across feed calls decodes the same screen and frame" {
    const payload = "\x1b[?2026h\x1b[1;1H\xe2\x86\xaa\xe2\x95\xad\xe4\xb8\xad\xcc\x81\xe2\x80\xa6\xf0\x9f\x98\x80\x1b[?2026l";
    var reference: Screen = .{};
    try std.testing.expectEqual(@as(usize, 1), try countFrames(&reference, payload));
    try std.testing.expectEqualSlices(u8, ">?? ?? ", reference.chars[0][0..7]);
    try std.testing.expectEqual(@as(u8, 7), reference.cursor_col);
    var cut: usize = 0;
    while (cut <= payload.len) : (cut += 1) {
        var s: Screen = .{};
        var frames: usize = 0;
        frames += try countFrames(&s, payload[0..cut]);
        frames += try countFrames(&s, payload[cut..]);
        try std.testing.expectEqual(@as(usize, 1), frames);
        try expectSameScreen(&s, &reference);
    }
    var pending: Screen = .{};
    try expectNone(&pending, "\x1b[?2026h\xe4\xb8");
    try std.testing.expectEqual(@as(u8, 0), pending.cursor_col);
    try expectNone(&pending, "\xad");
    try std.testing.expectEqualSlices(u8, "? ", pending.chars[0][0..2]);
}

test "mode 2004 updates paste state and preserves events" {
    var s: Screen = .{};
    try std.testing.expect(!s.paste_enabled);
    try expectOnlyEvent(&s, "\x1b[?2004h", .paste_enabled);
    try std.testing.expect(s.paste_enabled);
    try expectNone(&s, "\x1b[?2004l");
    try std.testing.expect(!s.paste_enabled);
}

test "overwriting one half of a wide glyph clears the other half" {
    var s: Screen = .{ .tracked_wide = '中' };
    try expectNone(&s, "\x1b[?2026h中");
    try std.testing.expectEqualStrings("\x80 ", s.chars[0][0..2]);
    try expectNone(&s, "\x1b[1;2HA");
    try std.testing.expectEqualStrings(" A", s.chars[0][0..2]);

    var t: Screen = .{ .tracked_wide = '中' };
    try expectNone(&t, "\x1b[?2026h中中");
    try std.testing.expectEqualStrings("\x80 \x80 ", t.chars[0][0..4]);
    try expectNone(&t, "\x1b[1;2H中");
    try std.testing.expectEqualStrings(" \x80  ", t.chars[0][0..4]);
    try expectNone(&t, "\x1b[1;1HX");
    try std.testing.expectEqualStrings("X\x80  ", t.chars[0][0..4]);
}

test "wrap inside a scroll region scrolls that region" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[1;1H\x1b[38:5:10mAA\x1b[2;1H\x1b[38:5:20mBB" ++
        "\x1b[3;1H\x1b[38:5:30mCC\x1b[4;1H\x1b[38:5:40mDD\x1b[5;1H\x1b[38:5:50mEE");
    try expectNone(&s, "\x1b[2;4r\x1b[4;120HXY");
    try std.testing.expectEqualSlices(u8, "AA", s.chars[0][0..2]);
    try std.testing.expectEqual(@as(u8, 'C'), s.chars[1][0]);
    try std.testing.expectEqual(@as(u16, 30), s.fg[1][0]);
    try std.testing.expectEqual(@as(u8, 'D'), s.chars[2][0]);
    try std.testing.expectEqual(@as(u16, 40), s.fg[2][0]);
    try std.testing.expectEqual(@as(u8, 'X'), s.chars[2][119]);
    try std.testing.expectEqual(@as(u8, 'Y'), s.chars[3][0]);
    try std.testing.expectEqual(@as(u8, 'E'), s.chars[4][0]);
    try std.testing.expectEqual(@as(u16, 50), s.fg[4][0]);
    try std.testing.expectEqual(@as(u8, 3), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 1), s.cursor_col);

    var wide: Screen = .{};
    try expectNone(&wide, "\x1b[?2026h\x1b[1;1HA\x1b[2;1HB\x1b[3;1HC\x1b[4;1HD\x1b[5;1HE");
    try expectNone(&wide, "\x1b[2;4r\x1b[4;120H中");
    try std.testing.expectEqual(@as(u8, 'A'), wide.chars[0][0]);
    try std.testing.expectEqual(@as(u8, 'C'), wide.chars[1][0]);
    try std.testing.expectEqual(@as(u8, 'D'), wide.chars[2][0]);
    try std.testing.expectEqualStrings("? ", wide.chars[3][0..2]);
    try std.testing.expectEqual(@as(u8, 'E'), wide.chars[4][0]);
    try std.testing.expectEqual(@as(u8, 3), wide.cursor_row);
    try std.testing.expectEqual(@as(u8, 2), wide.cursor_col);
}

test "popup borders and underlined cells decode around UTF-8" {
    var s: Screen = .{};
    try expectNone(&s, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m");
    try expectNone(&s, "\x1b[1;1H\x1b[38:5:153m\xe2\x95\xad\xe2\x94\x80\xe2\x94\x80\xe2\x95\xae");
    try expectNone(&s, "\x1b[2;1H\x1b[38:5:153m\xe2\x94\x82\x1b[4m\x1b[38:5:141m\xe2\x80\xbaA\x1b[24m\xe2\x94\x82");
    try expectNone(&s, "\x1b[3;1H\x1b[4:2m\x1b[38:5:153m\xe2\x95\xb0\xe2\x94\x80\xe2\x94\x80\xe2\x95\xaf\x1b[24m");
    try expectOnlyEvent(&s, "\x1b[?2026l", .frame);
    try std.testing.expectEqualSlices(u8, "????", s.chars[0][0..4]);
    try std.testing.expectEqualSlices(u8, "??A?", s.chars[1][0..4]);
    try std.testing.expectEqualSlices(u8, "????", s.chars[2][0..4]);
    try std.testing.expectEqual(@as(u16, 153), s.fg[0][0]);
    try std.testing.expectEqual(@as(u16, 153), s.fg[1][0]);
    try std.testing.expectEqual(@as(u16, 141), s.fg[1][1]);
    try std.testing.expectEqual(@as(u16, 141), s.fg[1][2]);
    try std.testing.expectEqual(@as(u16, 141), s.fg[1][3]);
    try std.testing.expectEqual(@as(u16, 153), s.fg[2][0]);
    try std.testing.expectEqual(default_color, s.bg[2][0]);
    try std.testing.expectEqual(@as(u8, 2), s.cursor_row);
    try std.testing.expectEqual(@as(u8, 4), s.cursor_col);
}
