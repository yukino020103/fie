//! ANSI screen observer for the Vim 9.2 and Helix 25.07.1 reference runs.
//! It covers the sequences those editors emit for a fixed startup and edits,
//! and rejects effects it does not model. Frames are only closed on a valid
//! DEC 2026 reset.
const std = @import("std");
const vt = @import("vt.zig");
const width = @import("width");

const rows = vt.rows;
const cols = vt.cols;
const default_color = vt.default_color;

pub const Error = error{ Syntax, Unsupported };
pub const Event = union(enum) { none, frame, reply: []const u8 };

const State = enum { ground, esc, esc_skip, csi, osc, osc_esc, dcs, dcs_esc };

const Saved = struct {
    chars: [rows][cols]u8 = undefined,
    fg: [rows][cols]u16 = undefined,
    bg: [rows][cols]u16 = undefined,
    x: usize = 0,
    y: usize = 0,
    fg_cur: u16 = default_color,
    bg_cur: u16 = default_color,
};

pub const Terminal = struct {
    screen: vt.Screen = .{},
    x: usize = 0,
    y: usize = 0,
    visible: bool = true,
    sync: bool = false,

    state: State = .ground,
    csi_buf: [64]u8 = undefined,
    csi_len: usize = 0,
    osc_buf: [192]u8 = undefined,
    osc_len: usize = 0,
    osc_bad: bool = false,
    dcs_buf: [64]u8 = undefined,
    dcs_len: usize = 0,
    dcs_bad: bool = false,
    reply_buf: [64]u8 = undefined,
    utf8_buf: [4]u8 = undefined,
    utf8_len: u8 = 0,
    utf8_need: u8 = 0,

    cur_fg: u16 = default_color,
    cur_bg: u16 = default_color,
    reverse: bool = false,
    conceal: bool = false,
    wrap: bool = true,
    pending_wrap: bool = false,
    scroll_top: usize = 0,
    scroll_bottom: usize = rows - 1,

    saved_x: usize = 0,
    saved_y: usize = 0,
    saved_fg: u16 = default_color,
    saved_bg: u16 = default_color,
    saved_reverse: bool = false,
    saved_conceal: bool = false,
    main: Saved = .{},
    alt: bool = false,

    app_cursor: bool = false,
    bracketed_paste: bool = false,
    theme_mode: bool = false,
    mok2: bool = false,
    cursor_command: bool = false,

    pub fn feed(self: *Terminal, byte: u8) Error!Event {
        self.cursor_command = false;
        switch (self.state) {
            .ground => return self.ground(byte),
            .esc => return self.escape(byte),
            .esc_skip => {
                if (byte < 0x20 or byte > 0x7e) return error.Syntax;
                self.state = .ground;
                return .none;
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
                if (byte == 0x07) {
                    self.state = .ground;
                    return self.finishOsc();
                }
                if (byte == 0x1b) {
                    self.state = .osc_esc;
                    return .none;
                }
                if (self.osc_len < self.osc_buf.len) {
                    self.osc_buf[self.osc_len] = byte;
                    self.osc_len += 1;
                } else self.osc_bad = true;
                return .none;
            },
            .osc_esc => {
                if (byte != '\\') return error.Syntax;
                self.state = .ground;
                return self.finishOsc();
            },
            .dcs => {
                if (byte == 0x1b) {
                    self.state = .dcs_esc;
                    return .none;
                }
                if (self.dcs_len < self.dcs_buf.len) {
                    self.dcs_buf[self.dcs_len] = byte;
                    self.dcs_len += 1;
                } else self.dcs_bad = true;
                return .none;
            },
            .dcs_esc => {
                if (byte != '\\') return error.Syntax;
                self.state = .ground;
                return self.finishDcs();
            },
        }
    }

    fn ground(self: *Terminal, byte: u8) Error!Event {
        if (self.utf8_need > 0) {
            if (byte < 0x80 or byte > 0xbf) return error.Syntax;
            self.utf8_buf[self.utf8_len] = byte;
            self.utf8_len += 1;
            self.utf8_need -= 1;
            if (self.utf8_need == 0) {
                const cp = std.unicode.utf8Decode(self.utf8_buf[0..self.utf8_len]) catch return error.Syntax;
                try self.putCodepoint(cp);
            }
            return .none;
        }
        switch (byte) {
            0x1b => {
                self.state = .esc;
                return .none;
            },
            0x00, 0x07, 0x0e, 0x0f, 0x7f => return .none,
            0x08 => {
                self.pending_wrap = false;
                if (self.x > 0) self.setCursor(self.x - 1, self.y);
                return .none;
            },
            0x09 => {
                self.pending_wrap = false;
                self.setCursor(@min(cols - 1, (self.x / 8 + 1) * 8), self.y);
                return .none;
            },
            0x0a, 0x0b, 0x0c => {
                self.indexDown();
                return .none;
            },
            0x0d => {
                self.pending_wrap = false;
                self.setCursor(0, self.y);
                return .none;
            },
            0x20...0x7e => {
                self.putCell(byte, 1);
                return .none;
            },
            0xc2...0xdf => {
                self.utf8_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_need = 1;
                return .none;
            },
            0xe0...0xef => {
                self.utf8_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_need = 2;
                return .none;
            },
            0xf0...0xf4 => {
                self.utf8_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_need = 3;
                return .none;
            },
            else => return error.Unsupported,
        }
    }

    fn escape(self: *Terminal, byte: u8) Error!Event {
        self.state = .ground;
        switch (byte) {
            '[' => {
                self.csi_len = 0;
                self.state = .csi;
            },
            ']' => {
                self.osc_len = 0;
                self.osc_bad = false;
                self.state = .osc;
            },
            'P' => {
                self.dcs_len = 0;
                self.dcs_bad = false;
                self.state = .dcs;
            },
            '7' => self.saveCursor(),
            '8' => self.restoreCursor(),
            '=' => {}, // keypad application mode
            '>' => {}, // keypad numeric mode
            'M' => self.reverseIndex(),
            'D' => self.indexDown(),
            'E' => {
                self.pending_wrap = false;
                self.setCursor(0, self.y);
                self.indexDown();
            },
            '(', ')', '*', '+', '%' => self.state = .esc_skip,
            else => return error.Unsupported,
        }
        return .none;
    }

    fn dispatchCsi(self: *Terminal, final: u8) Error!Event {
        const c = try splitCsi(self.csi_buf[0..self.csi_len]);
        // Vim restores cursor visibility *before* returning it to the
        // document. Treat the completed positioning command as a candidate.
        self.cursor_command = switch (final) {
            'H', 'f', 'A'...'G', 'd', 'e', 'a' => true,
            else => false,
        };
        switch (final) {
            'm' => return self.csiSgr(c),
            'H', 'f' => {
                try plain(c);
                try self.parseCup(c.params);
                return .none;
            },
            'A' => {
                try plain(c);
                const n = try countOne(c.params);
                self.move(0, -@as(isize, @intCast(n)));
                return .none;
            },
            'B', 'e' => {
                try plain(c);
                const n = try countOne(c.params);
                self.move(0, @as(isize, @intCast(n)));
                return .none;
            },
            'C', 'a' => {
                try plain(c);
                const n = try countOne(c.params);
                self.move(@as(isize, @intCast(n)), 0);
                return .none;
            },
            'D' => {
                try plain(c);
                const n = try countOne(c.params);
                self.move(-@as(isize, @intCast(n)), 0);
                return .none;
            },
            'E' => {
                try plain(c);
                const n = try countOne(c.params);
                self.pending_wrap = false;
                self.move(0, @as(isize, @intCast(n)));
                self.setCursor(0, self.y);
                return .none;
            },
            'F' => {
                try plain(c);
                const n = try countOne(c.params);
                self.pending_wrap = false;
                self.move(0, -@as(isize, @intCast(n)));
                self.setCursor(0, self.y);
                return .none;
            },
            'G' => {
                try plain(c);
                self.pending_wrap = false;
                const p = if (c.params.len == 0) 1 else try parseSingle(c.params);
                const col: usize = if (p == 0) 0 else @as(usize, p) - 1;
                self.setCursor(col, self.y);
                return .none;
            },
            'd' => {
                try plain(c);
                self.pending_wrap = false;
                const p = if (c.params.len == 0) 1 else try parseSingle(c.params);
                const row: usize = if (p == 0) 0 else @as(usize, p) - 1;
                self.setCursor(self.x, row);
                return .none;
            },
            'I' => {
                try plain(c);
                self.pending_wrap = false;
                var n = try countOne(c.params);
                while (n > 0) : (n -= 1) self.setCursor(@min(cols - 1, (self.x / 8 + 1) * 8), self.y);
                return .none;
            },
            'Z' => {
                try plain(c);
                self.pending_wrap = false;
                var n = try countOne(c.params);
                while (n > 0) : (n -= 1) {
                    if (self.x == 0) break;
                    const back = if (self.x % 8 == 0) 8 else self.x % 8;
                    self.setCursor(self.x - back, self.y);
                }
                return .none;
            },
            'J' => {
                try plain(c);
                const p = if (c.params.len == 0) 0 else try parseSingle(c.params);
                if (p > 3) return error.Syntax;
                self.eraseDisplay(@intCast(p));
                return .none;
            },
            'K' => {
                try plain(c);
                const p = if (c.params.len == 0) 0 else try parseSingle(c.params);
                if (p > 2) return error.Syntax;
                self.eraseLine(@intCast(p));
                return .none;
            },
            'X' => {
                try plain(c);
                self.eraseChars(try countOne(c.params));
                return .none;
            },
            'P' => {
                try plain(c);
                self.deleteChars(try countOne(c.params));
                return .none;
            },
            '@' => {
                try plain(c);
                self.insertChars(try countOne(c.params));
                return .none;
            },
            'L' => {
                try plain(c);
                self.insertLines(try countOne(c.params));
                return .none;
            },
            'M' => {
                try plain(c);
                self.deleteLines(try countOne(c.params));
                return .none;
            },
            'S' => {
                try plain(c);
                const n = try countOne(c.params);
                self.pending_wrap = false;
                self.scrollUp(self.scroll_top, self.scroll_bottom, n);
                return .none;
            },
            'T' => {
                try plain(c);
                const n = try countOne(c.params);
                self.pending_wrap = false;
                self.scrollDown(self.scroll_top, self.scroll_bottom, n);
                return .none;
            },
            'r' => {
                try plain(c);
                try self.setScrollRegion(c.params);
                return .none;
            },
            's' => {
                try plain(c);
                self.saveCursor();
                return .none;
            },
            'u' => return self.csiU(c),
            'n' => return self.csiN(c),
            'c' => return self.csiC(c),
            'p' => {
                if (c.inter.len == 1 and c.inter[0] == '$') return self.csiDecrqm(c);
                return error.Unsupported;
            },
            'q' => return self.csiQ(c),
            'h', 'l' => return self.csiMode(c, final == 'h'),
            't' => {
                try plain(c);
                const end = findSemi(c.params, 0);
                if (end == 0) return error.Unsupported;
                const op = try parseNum(c.params[0..end]);
                return switch (op) {
                    14 => .{ .reply = "\x1b[4;640;960t" },
                    16 => .{ .reply = "\x1b[6;16;8t" },
                    18 => .{ .reply = "\x1b[8;40;120t" },
                    22, 23 => .none,
                    else => error.Unsupported,
                };
            },
            else => return error.Unsupported,
        }
    }

    fn csiSgr(self: *Terminal, c: Csi) Error!Event {
        if (c.inter.len != 0) {
            if (c.inter.len == 1 and c.inter[0] == '%' and c.prefix == 0) return .none;
            return error.Unsupported;
        }
        if (c.prefix == '?') {
            if (!std.mem.eql(u8, c.params, "4")) return error.Unsupported;
            const reply = std.fmt.bufPrint(&self.reply_buf, "\x1b[>4;{d}m", .{@as(u8, if (self.mok2) 2 else 0)}) catch return error.Syntax;
            return .{ .reply = reply };
        }
        if (c.prefix == '>') {
            const end = findSemi(c.params, 0);
            if (end == 0) return error.Unsupported;
            if ((try parseNum(c.params[0..end])) != 4) return error.Unsupported;
            if (end == c.params.len) {
                self.mok2 = false;
            } else {
                const rest = c.params[end + 1 ..];
                if (rest.len == 0) {
                    self.mok2 = false;
                } else {
                    self.mok2 = (try parseNum(rest)) == 2;
                }
            }
            return .none;
        }
        if (c.prefix != 0) return error.Unsupported;
        try self.applySgr(c.params);
        return .none;
    }

    fn csiU(self: *Terminal, c: Csi) Error!Event {
        if (c.inter.len != 0 or c.params.len != 0) return error.Unsupported;
        // Same legacy keyboard profile as fie: do not claim Kitty support.
        if (c.prefix == '?') return .none;
        if (c.prefix != 0) return error.Unsupported;
        self.restoreCursor();
        return .none;
    }

    fn csiN(self: *Terminal, c: Csi) Error!Event {
        if (c.inter.len != 0) return error.Unsupported;
        if (c.prefix == '?') {
            if ((try parseSingle(c.params)) == 996) return .{ .reply = "\x1b[?997;1n" };
            return error.Unsupported;
        }
        if (c.prefix != 0) return error.Unsupported;
        const p = try parseSingle(c.params);
        switch (p) {
            6 => {
                const reply = std.fmt.bufPrint(&self.reply_buf, "\x1b[{d};{d}R", .{ self.y + 1, self.x + 1 }) catch return error.Syntax;
                return .{ .reply = reply };
            },
            5 => return .{ .reply = "\x1b[0n" },
            else => return error.Unsupported,
        }
    }

    fn csiC(_: *Terminal, c: Csi) Error!Event {
        if (c.inter.len != 0) return error.Unsupported;
        if (c.prefix == '>') {
            if (c.params.len != 0 and !std.mem.eql(u8, c.params, "0")) return error.Syntax;
            return .{ .reply = "\x1b[>41;95;0c" };
        }
        if (c.prefix == 0) {
            if (c.params.len != 0) {
                if ((try parseSingle(c.params)) != 0) return error.Syntax;
            }
            return .{ .reply = "\x1b[?62;22c" };
        }
        return error.Unsupported;
    }

    fn csiDecrqm(self: *Terminal, c: Csi) Error!Event {
        if (c.inter.len != 1 or c.inter[0] != '$' or c.params.len == 0) return error.Syntax;
        if (c.prefix != 0 and c.prefix != '?') return error.Unsupported;
        const mode = try parseSingle(c.params);
        const pm: u8 = if (c.prefix == '?') self.decPrivateSetting(mode) else self.decAnsiSetting(mode);
        const reply = if (c.prefix == '?')
            std.fmt.bufPrint(&self.reply_buf, "\x1b[?{d};{d}$y", .{ mode, pm }) catch return error.Syntax
        else
            std.fmt.bufPrint(&self.reply_buf, "\x1b[{d};{d}$y", .{ mode, pm }) catch return error.Syntax;
        return .{ .reply = reply };
    }

    fn csiQ(_: *Terminal, c: Csi) Error!Event {
        if (c.prefix == '>') {
            if (c.inter.len != 0) return error.Unsupported;
            if (c.params.len != 0) {
                if ((try parseSingle(c.params)) != 0) return error.Unsupported;
            }
            return .{ .reply = "\x1bP>|xterm(95)\x1b\\" };
        }
        if (c.prefix == 0 and c.inter.len == 1 and c.inter[0] == ' ') {
            if (c.params.len != 0) {
                if ((try parseSingle(c.params)) > 6) return error.Syntax;
            }
            return .none;
        }
        return error.Unsupported;
    }

    fn csiMode(self: *Terminal, c: Csi, on: bool) Error!Event {
        if (c.inter.len != 0) return error.Syntax;
        if (c.prefix != '?') return error.Unsupported;
        if (c.params.len == 0) return error.Syntax;
        var result: Event = .none;
        var i: usize = 0;
        while (true) {
            const end = findSemi(c.params, i);
            const field = c.params[i..end];
            if (field.len == 0) return error.Syntax;
            const ev = try self.privateMode(try parseNum(field), on);
            switch (ev) {
                .frame => result = .frame,
                else => {},
            }
            if (end == c.params.len) break;
            i = end + 1;
        }
        return result;
    }

    fn privateMode(self: *Terminal, mode: u16, on: bool) Error!Event {
        switch (mode) {
            1 => {
                self.app_cursor = on;
            },
            7 => {
                self.wrap = on;
                if (!on) self.pending_wrap = false;
            },
            12 => {},
            25 => {
                self.visible = on;
                self.cursor_command = true;
            },
            47, 1047, 1049 => {
                if (on) self.enterAlt() else self.leaveAlt();
            },
            1048 => {
                if (on) self.saveCursor() else self.restoreCursor();
            },
            1000, 1002, 1003, 1004, 1005, 1006, 1015, 1016, 1034, 1036, 1039 => {},
            2004 => self.bracketed_paste = on,
            2026 => {
                if (on) {
                    if (self.sync) return error.Syntax;
                    self.sync = true;
                } else {
                    if (!self.sync) return error.Syntax;
                    self.sync = false;
                    return .frame;
                }
            },
            2027 => {},
            2031 => self.theme_mode = on,
            2048 => {},
            else => return error.Unsupported,
        }
        return .none;
    }

    fn decPrivateSetting(self: *const Terminal, mode: u16) u8 {
        return switch (mode) {
            1 => if (self.app_cursor) 1 else 2,
            7 => if (self.wrap) 1 else 2,
            12 => 2,
            25 => if (self.visible) 1 else 2,
            47, 1047, 1049 => if (self.alt) 1 else 2,
            1000, 1002, 1003, 1004, 1005, 1006, 1015, 1016, 1034, 1036, 1039, 2027 => 2,
            2004 => if (self.bracketed_paste) 1 else 2,
            2026 => if (self.sync) 1 else 2,
            2031 => if (self.theme_mode) 1 else 2,
            else => 0,
        };
    }

    fn decAnsiSetting(_: *const Terminal, mode: u16) u8 {
        return switch (mode) {
            4, 12, 20 => 2,
            else => 0,
        };
    }

    fn finishOsc(self: *Terminal) Error!Event {
        if (self.osc_bad) return error.Unsupported;
        const body = self.osc_buf[0..self.osc_len];
        if (std.mem.eql(u8, body, "10;?")) return .{ .reply = "\x1b]10;rgb:ffff/ffff/ffff\x1b\\" };
        if (std.mem.eql(u8, body, "11;?")) return .{ .reply = "\x1b]11;rgb:0000/0000/0000\x1b\\" };
        if (std.mem.eql(u8, body, "12;?")) return .{ .reply = "\x1b]12;rgb:ffff/ffff/ffff\x1b\\" };
        if (std.mem.eql(u8, body, "110") or std.mem.eql(u8, body, "111") or
            std.mem.startsWith(u8, body, "0;") or std.mem.startsWith(u8, body, "1;") or
            std.mem.startsWith(u8, body, "2;") or std.mem.startsWith(u8, body, "10;") or
            std.mem.startsWith(u8, body, "11;") or std.mem.startsWith(u8, body, "12;"))
        {
            return .none;
        }
        return error.Unsupported;
    }

    fn finishDcs(self: *Terminal) Error!Event {
        if (self.dcs_bad) return error.Unsupported;
        const body = self.dcs_buf[0..self.dcs_len];
        if (std.mem.eql(u8, body, "$qm")) return .{ .reply = "\x1bP1$r0m\x1b\\" };
        if (std.mem.eql(u8, body, "$q q")) return .{ .reply = "\x1bP1$r0 q\x1b\\" };
        if (body.len > 0 and (body[0] == '$' or body[0] == 'q')) return error.Unsupported;
        // Unknown DCS is ignored, as xterm ignores it (Vim's xcc probe uses it).
        return .none;
    }

    fn parseCup(self: *Terminal, params: []const u8) Error!void {
        var row: u16 = 1;
        var col: u16 = 1;
        if (params.len != 0) {
            var i: usize = 0;
            var idx: usize = 0;
            while (true) {
                const end = findSemi(params, i);
                const field = params[i..end];
                if (idx == 0) {
                    if (field.len != 0) {
                        row = try parseNum(field);
                        if (row == 0) row = 1;
                    }
                } else if (idx == 1) {
                    if (field.len != 0) {
                        col = try parseNum(field);
                        if (col == 0) col = 1;
                    }
                } else return error.Syntax;
                idx += 1;
                if (end == params.len) break;
                i = end + 1;
            }
        }
        self.pending_wrap = false;
        self.setCursor(@as(usize, col) - 1, @as(usize, row) - 1);
    }

    fn setScrollRegion(self: *Terminal, params: []const u8) Error!void {
        var top: u16 = 1;
        var bottom: u16 = rows;
        if (params.len != 0) {
            var i: usize = 0;
            var idx: usize = 0;
            while (true) {
                const end = findSemi(params, i);
                const field = params[i..end];
                if (idx == 0) {
                    if (field.len != 0) {
                        top = try parseNum(field);
                        if (top == 0) top = 1;
                    }
                } else if (idx == 1) {
                    if (field.len != 0) {
                        bottom = try parseNum(field);
                        if (bottom == 0) bottom = rows;
                    }
                } else return error.Syntax;
                idx += 1;
                if (end == params.len) break;
                i = end + 1;
            }
        }
        if (top >= bottom or bottom > rows) return error.Syntax;
        self.scroll_top = @as(usize, top) - 1;
        self.scroll_bottom = @as(usize, bottom) - 1;
        self.pending_wrap = false;
        self.setCursor(0, 0);
    }

    fn applySgr(self: *Terminal, params: []const u8) Error!void {
        if (params.len == 0) {
            self.resetSgr();
            return;
        }
        var it = ParamIter{ .s = params };
        while (it.next()) |tok| {
            var fields: [8][]const u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (true) {
                const end = findColon(tok, i);
                if (n == fields.len) return error.Syntax;
                fields[n] = tok[i..end];
                n += 1;
                if (end == tok.len) break;
                i = end + 1;
            }
            const code = try sgrNumber(fields[0]);
            if (n > 1) {
                switch (code) {
                    4 => {
                        const style = try sgrNumber(fields[1]);
                        if (style > 5) return error.Unsupported;
                    },
                    38, 48, 58 => {
                        const kind = try sgrNumber(fields[1]);
                        var idx: u16 = 0;
                        if (kind == 5) {
                            if (n < 3) return error.Syntax;
                            idx = try sgrNumber(fields[2]);
                            if (idx > 255) return error.Syntax;
                        } else if (kind == 2 or kind == 6) {
                            var r: u16 = 0;
                            var g: u16 = 0;
                            var b: u16 = 0;
                            if (n == 5) {
                                r = try sgrNumber(fields[2]);
                                g = try sgrNumber(fields[3]);
                                b = try sgrNumber(fields[4]);
                            } else if (n >= 6) {
                                r = try sgrNumber(fields[3]);
                                g = try sgrNumber(fields[4]);
                                b = try sgrNumber(fields[5]);
                            } else return error.Syntax;
                            if (r > 255 or g > 255 or b > 255) return error.Syntax;
                            idx = rgbTo256(r, g, b);
                        } else return error.Unsupported;
                        if (code == 38) self.cur_fg = idx else if (code == 48) self.cur_bg = idx;
                    },
                    else => return error.Unsupported,
                }
                continue;
            }
            switch (code) {
                0 => self.resetSgr(),
                1, 2, 3, 4, 5, 6, 9, 10...19, 21, 22, 23, 24, 25, 29, 53, 55, 59, 73, 74, 75 => {},
                7 => self.reverse = true,
                8 => self.conceal = true,
                27 => self.reverse = false,
                28 => self.conceal = false,
                30...37 => self.cur_fg = code - 30,
                39 => self.cur_fg = default_color,
                40...47 => self.cur_bg = code - 40,
                49 => self.cur_bg = default_color,
                90...97 => self.cur_fg = code - 90 + 8,
                100...107 => self.cur_bg = code - 100 + 8,
                38, 48, 58 => {
                    const kind = try sgrNumber(it.next() orelse return error.Syntax);
                    if (kind == 5) {
                        const idx = try sgrNumber(it.next() orelse return error.Syntax);
                        if (idx > 255) return error.Syntax;
                        if (code == 38) self.cur_fg = idx else if (code == 48) self.cur_bg = idx;
                    } else if (kind == 2) {
                        const r = try sgrNumber(it.next() orelse return error.Syntax);
                        const g = try sgrNumber(it.next() orelse return error.Syntax);
                        const b = try sgrNumber(it.next() orelse return error.Syntax);
                        if (r > 255 or g > 255 or b > 255) return error.Syntax;
                        const idx = rgbTo256(r, g, b);
                        if (code == 38) self.cur_fg = idx else if (code == 48) self.cur_bg = idx;
                    } else return error.Unsupported;
                },
                else => return error.Unsupported,
            }
        }
    }

    fn resetSgr(self: *Terminal) void {
        self.cur_fg = default_color;
        self.cur_bg = default_color;
        self.reverse = false;
        self.conceal = false;
    }

    fn putCodepoint(self: *Terminal, cp: u21) Error!void {
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return error.Unsupported;
        const w = width.codePointWidth(cp);
        if (w == 0) return;
        if (w >= 2) {
            self.putCell('?', 2);
            return;
        }
        const ch: u8 = if (cp == 0x21aa) '>' else if (cp <= 0x7e) @intCast(cp) else '?';
        self.putCell(ch, 1);
    }

    fn putCell(self: *Terminal, ch: u8, w: usize) void {
        if (self.pending_wrap) {
            self.pending_wrap = false;
            if (self.wrap) {
                self.setCursor(0, self.y);
                self.indexDown();
            }
        }
        if (w == 2 and self.x + 2 > cols) {
            if (self.wrap) {
                self.setCursor(0, self.y);
                self.indexDown();
            } else {
                self.writeCell(self.y, cols - 1, '?');
                return;
            }
        }
        if (w == 2) {
            self.writeCell(self.y, self.x, '?');
            self.writeCell(self.y, self.x + 1, ' ');
            if (self.x + 2 >= cols) {
                self.setCursor(cols - 1, self.y);
                self.pending_wrap = true;
            } else self.setCursor(self.x + 2, self.y);
        } else {
            self.writeCell(self.y, self.x, ch);
            if (self.x + 1 >= cols) self.pending_wrap = true else self.setCursor(self.x + 1, self.y);
        }
    }

    fn writeCell(self: *Terminal, r: usize, c: usize, ch: u8) void {
        self.screen.chars[r][c] = if (self.conceal) ' ' else ch;
        self.screen.fg[r][c] = if (self.reverse) self.cur_bg else self.cur_fg;
        self.screen.bg[r][c] = if (self.reverse) self.cur_fg else self.cur_bg;
    }

    fn setCursor(self: *Terminal, x: usize, y: usize) void {
        self.x = @min(x, cols - 1);
        self.y = @min(y, rows - 1);
        self.screen.cursor_row = @intCast(self.y);
        self.screen.cursor_col = @intCast(self.x);
    }

    fn move(self: *Terminal, dx: isize, dy: isize) void {
        self.pending_wrap = false;
        const nx = @as(isize, @intCast(self.x)) + dx;
        const ny = @as(isize, @intCast(self.y)) + dy;
        const ux: usize = if (nx <= 0) 0 else @intCast(nx);
        var uy: usize = if (ny <= 0) 0 else @intCast(ny);
        if (dy < 0) {
            const limit = if (self.y >= self.scroll_top) self.scroll_top else 0;
            if (uy < limit) uy = limit;
        } else if (dy > 0) {
            const limit = if (self.y <= self.scroll_bottom) self.scroll_bottom else rows - 1;
            if (uy > limit) uy = limit;
        }
        self.setCursor(ux, uy);
    }

    fn indexDown(self: *Terminal) void {
        self.pending_wrap = false;
        if (self.y == self.scroll_bottom and self.y >= self.scroll_top) {
            self.scrollUp(self.scroll_top, self.scroll_bottom, 1);
        } else if (self.y + 1 < rows) {
            self.setCursor(self.x, self.y + 1);
        }
    }

    fn reverseIndex(self: *Terminal) void {
        self.pending_wrap = false;
        if (self.y == self.scroll_top and self.scroll_top <= self.scroll_bottom) {
            self.scrollDown(self.scroll_top, self.scroll_bottom, 1);
        } else if (self.y > 0) {
            self.setCursor(self.x, self.y - 1);
        }
    }

    fn saveCursor(self: *Terminal) void {
        self.saved_x = self.x;
        self.saved_y = self.y;
        self.saved_fg = self.cur_fg;
        self.saved_bg = self.cur_bg;
        self.saved_reverse = self.reverse;
        self.saved_conceal = self.conceal;
    }

    fn restoreCursor(self: *Terminal) void {
        self.cur_fg = self.saved_fg;
        self.cur_bg = self.saved_bg;
        self.reverse = self.saved_reverse;
        self.conceal = self.saved_conceal;
        self.pending_wrap = false;
        self.setCursor(self.saved_x, self.saved_y);
    }

    fn enterAlt(self: *Terminal) void {
        if (self.alt) return;
        self.main.chars = self.screen.chars;
        self.main.fg = self.screen.fg;
        self.main.bg = self.screen.bg;
        self.main.x = self.x;
        self.main.y = self.y;
        self.main.fg_cur = self.cur_fg;
        self.main.bg_cur = self.cur_bg;
        self.alt = true;
        self.clearAll();
        self.scroll_top = 0;
        self.scroll_bottom = rows - 1;
        self.pending_wrap = false;
        self.setCursor(0, 0);
    }

    fn leaveAlt(self: *Terminal) void {
        if (!self.alt) return;
        self.screen.chars = self.main.chars;
        self.screen.fg = self.main.fg;
        self.screen.bg = self.main.bg;
        self.cur_fg = self.main.fg_cur;
        self.cur_bg = self.main.bg_cur;
        self.alt = false;
        self.pending_wrap = false;
        self.setCursor(self.main.x, self.main.y);
    }

    fn clearAll(self: *Terminal) void {
        self.blankRows(0, rows);
    }

    fn blankRows(self: *Terminal, r0: usize, r1: usize) void {
        var r = r0;
        while (r < r1 and r < rows) : (r += 1) {
            @memset(self.screen.chars[r][0..], ' ');
            @memset(self.screen.fg[r][0..], default_color);
            @memset(self.screen.bg[r][0..], default_color);
        }
    }

    fn blankCells(self: *Terminal, row: usize, c0: usize, c1: usize) void {
        if (row >= rows or c0 >= c1 or c0 >= cols) return;
        const end = @min(c1, cols);
        @memset(self.screen.chars[row][c0..end], ' ');
        @memset(self.screen.fg[row][c0..end], default_color);
        @memset(self.screen.bg[row][c0..end], default_color);
    }

    fn eraseDisplay(self: *Terminal, mode: u8) void {
        self.pending_wrap = false;
        switch (mode) {
            0 => {
                self.blankCells(self.y, self.x, cols);
                self.blankRows(self.y + 1, rows);
            },
            1 => {
                self.blankRows(0, self.y);
                self.blankCells(self.y, 0, self.x + 1);
            },
            2 => self.blankRows(0, rows),
            3 => {},
            else => unreachable,
        }
    }

    fn eraseLine(self: *Terminal, mode: u8) void {
        self.pending_wrap = false;
        switch (mode) {
            0 => self.blankCells(self.y, self.x, cols),
            1 => self.blankCells(self.y, 0, self.x + 1),
            else => self.blankCells(self.y, 0, cols),
        }
    }

    fn eraseChars(self: *Terminal, n: usize) void {
        self.pending_wrap = false;
        self.blankCells(self.y, self.x, self.x + n);
    }

    fn insertChars(self: *Terminal, n: usize) void {
        self.pending_wrap = false;
        const shift = @min(n, cols - self.x);
        if (shift == 0) return;
        var c: usize = cols;
        while (c > self.x + shift) {
            c -= 1;
            self.screen.chars[self.y][c] = self.screen.chars[self.y][c - shift];
            self.screen.fg[self.y][c] = self.screen.fg[self.y][c - shift];
            self.screen.bg[self.y][c] = self.screen.bg[self.y][c - shift];
        }
        self.blankCells(self.y, self.x, self.x + shift);
    }

    fn deleteChars(self: *Terminal, n: usize) void {
        self.pending_wrap = false;
        const shift = @min(n, cols - self.x);
        if (shift == 0) return;
        var c: usize = self.x;
        while (c + shift < cols) : (c += 1) {
            self.screen.chars[self.y][c] = self.screen.chars[self.y][c + shift];
            self.screen.fg[self.y][c] = self.screen.fg[self.y][c + shift];
            self.screen.bg[self.y][c] = self.screen.bg[self.y][c + shift];
        }
        self.blankCells(self.y, cols - shift, cols);
    }

    fn insertLines(self: *Terminal, n: usize) void {
        self.pending_wrap = false;
        if (self.y < self.scroll_top or self.y > self.scroll_bottom) return;
        self.scrollDown(self.y, self.scroll_bottom, n);
        self.setCursor(0, self.y);
    }

    fn deleteLines(self: *Terminal, n: usize) void {
        self.pending_wrap = false;
        if (self.y < self.scroll_top or self.y > self.scroll_bottom) return;
        self.scrollUp(self.y, self.scroll_bottom, n);
        self.setCursor(0, self.y);
    }

    fn copyRow(self: *Terminal, dst: usize, src: usize) void {
        @memcpy(self.screen.chars[dst][0..], self.screen.chars[src][0..]);
        @memcpy(self.screen.fg[dst][0..], self.screen.fg[src][0..]);
        @memcpy(self.screen.bg[dst][0..], self.screen.bg[src][0..]);
    }

    fn scrollUp(self: *Terminal, top: usize, bottom: usize, count: usize) void {
        if (top > bottom or count == 0) return;
        const height = bottom - top + 1;
        const n = @min(count, height);
        var r = top;
        while (r + n <= bottom) : (r += 1) self.copyRow(r, r + n);
        self.blankRows(bottom + 1 - n, bottom + 1);
    }

    fn scrollDown(self: *Terminal, top: usize, bottom: usize, count: usize) void {
        if (top > bottom or count == 0) return;
        const height = bottom - top + 1;
        const n = @min(count, height);
        var r = bottom + 1;
        while (r > top + n) {
            r -= 1;
            self.copyRow(r, r - n);
        }
        self.blankRows(top, top + n);
    }
};

const Csi = struct { prefix: u8 = 0, params: []const u8, inter: []const u8 };

fn splitCsi(body: []const u8) Error!Csi {
    var i: usize = 0;
    var prefix: u8 = 0;
    if (body.len > 0 and (body[0] == '?' or body[0] == '>' or body[0] == '<' or body[0] == '=' or body[0] == '!')) {
        prefix = body[0];
        i = 1;
    }
    const ps = i;
    while (i < body.len and body[i] >= 0x30 and body[i] <= 0x3f) : (i += 1) {
        const c = body[i];
        if (!(std.ascii.isDigit(c) or c == ';' or c == ':')) return error.Syntax;
    }
    const params = body[ps..i];
    const is = i;
    while (i < body.len and body[i] >= 0x20 and body[i] <= 0x2f) : (i += 1) {}
    if (i != body.len) return error.Syntax;
    return .{ .prefix = prefix, .params = params, .inter = body[is..] };
}

fn plain(c: Csi) Error!void {
    if (c.prefix != 0 or c.inter.len != 0) return error.Unsupported;
}

fn findSemi(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        if (s[i] == ';') return i;
    }
    return s.len;
}

fn findColon(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        if (s[i] == ':') return i;
    }
    return s.len;
}

fn parseNum(text: []const u8) Error!u16 {
    if (text.len == 0) return error.Syntax;
    var v: u32 = 0;
    for (text) |ch| {
        if (!std.ascii.isDigit(ch)) return error.Syntax;
        v = v * 10 + @as(u32, ch - '0');
        if (v > 65535) return error.Syntax;
    }
    return @intCast(v);
}

fn parseSingle(params: []const u8) Error!u16 {
    if (params.len == 0) return error.Syntax;
    if (findSemi(params, 0) != params.len) return error.Syntax;
    return parseNum(params);
}

fn countOne(params: []const u8) Error!usize {
    if (params.len == 0) return 1;
    const n = try parseSingle(params);
    return if (n == 0) 1 else @as(usize, n);
}

fn sgrNumber(text: []const u8) Error!u16 {
    if (text.len == 0) return 0;
    return parseNum(text);
}

pub fn sameColor(a: u16, b: u16, foreground: bool) bool {
    if (a == b) return true;
    if (a == default_color) return isDefaultEquivalent(b, foreground);
    if (b == default_color) return isDefaultEquivalent(a, foreground);
    return false;
}

fn isDefaultEquivalent(index: u16, foreground: bool) bool {
    if (foreground) return index == 15 or index == 231;
    return index == 0 or index == 16;
}

fn rgbTo256(r: u16, g: u16, b: u16) u16 {
    if (r == g and g == b) {
        if (r < 8) return 16;
        if (r >= 248) return 231;
        return 232 + (r - 8) / 10;
    }
    const qr = (r * 5 + 127) / 255;
    const qg = (g * 5 + 127) / 255;
    const qb = (b * 5 + 127) / 255;
    return 16 + 36 * qr + 6 * qg + qb;
}

const ParamIter = struct {
    s: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(it: *ParamIter) ?[]const u8 {
        if (it.done) return null;
        const start = it.pos;
        const end = findSemi(it.s, start);
        if (end == it.s.len) it.done = true else it.pos = end + 1;
        return it.s[start..end];
    }
};

fn expectNone(t: *Terminal, bytes: []const u8) !void {
    for (bytes) |b| try std.testing.expect(try t.feed(b) == .none);
}

fn expectEvent(t: *Terminal, bytes: []const u8, want: Event) !void {
    if (bytes.len == 0) return error.EmptyInput;
    try expectNone(t, bytes[0 .. bytes.len - 1]);
    const got = try t.feed(bytes[bytes.len - 1]);
    try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    if (want == .reply) try std.testing.expectEqualStrings(want.reply, got.reply);
}

fn expectSame(a: *const Terminal, b: *const Terminal) !void {
    for (0..rows) |r| {
        try std.testing.expectEqualSlices(u8, a.screen.chars[r][0..], b.screen.chars[r][0..]);
        try std.testing.expectEqualSlices(u16, a.screen.fg[r][0..], b.screen.fg[r][0..]);
        try std.testing.expectEqualSlices(u16, a.screen.bg[r][0..], b.screen.bg[r][0..]);
    }
    try std.testing.expectEqual(a.x, b.x);
    try std.testing.expectEqual(a.y, b.y);
    try std.testing.expectEqual(a.visible, b.visible);
    try std.testing.expectEqual(a.sync, b.sync);
}

test "Vim shows the cursor before placing it on the document" {
    var term: Terminal = .{};
    try expectNone(&term, "\x1b[39;1H\x1b[?25h");
    try std.testing.expect(term.cursor_command and term.visible and term.y == 38);
    try expectNone(&term, "\x1b[1;7");
    try std.testing.expect(!term.cursor_command);
    try expectNone(&term, "H");
    try std.testing.expect(term.cursor_command and term.x == 6 and term.y == 0);
}

test "Vim startup queries and probes get ordered replies" {
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[?1049h\x1b[22;0;0t\x1b[?1h\x1b=\x1b[?2004h\x1b[?25h\x1b[>4;2m");
    try expectNone(&t, "\x1b]2;bench.txt - VIM\x07\x1b[22;2t\x1b(B");
    try expectEvent(&t, "\x1b[?4m", .{ .reply = "\x1b[>4;2m" });
    try expectEvent(&t, "\x1b[>c", .{ .reply = "\x1b[>41;95;0c" });

    // Ambiguous width probe: cursor moves to row 2 col 1, prints one cell.
    try expectNone(&t, "\x1b[2;1H\xe2\x96\xbd");
    try std.testing.expectEqual(@as(usize, 1), t.y);
    try std.testing.expectEqual(@as(usize, 1), t.x);
    try expectEvent(&t, "\x1b[6n", .{ .reply = "\x1b[2;2R" });

    // xterm compatibility probe: DCS and unknown intermediate CSI are ignored.
    try expectNone(&t, "\x1b[3;1H\x1bPzz\x1b\\\x1b[0%m");
    try std.testing.expectEqual(@as(usize, 0), t.x);
    try std.testing.expectEqual(@as(usize, 2), t.y);
    try expectEvent(&t, "\x1b[6n", .{ .reply = "\x1b[3;1R" });

    try expectEvent(&t, "\x1b[?2026$p", .{ .reply = "\x1b[?2026;2$y" });
    try expectEvent(&t, "\x1b[?2048$p", .{ .reply = "\x1b[?2048;0$y" });
    try expectEvent(&t, "\x1b[?12$p", .{ .reply = "\x1b[?12;2$y" });
    try expectEvent(&t, "\x1b[?12$p", .{ .reply = "\x1b[?12;2$y" });

    try expectEvent(&t, "\x1b]11;?\x07", .{ .reply = "\x1b]11;rgb:0000/0000/0000\x1b\\" });
    try expectEvent(&t, "\x1b]10;?\x07", .{ .reply = "\x1b]10;rgb:ffff/ffff/ffff\x1b\\" });

    // Undercurl capability probe.
    try expectNone(&t, "\x1b[0m\x1b[4:3m");
    try expectEvent(&t, "\x1bP$qm\x1b\\", .{ .reply = "\x1bP1$r0m\x1b\\" });
    try expectNone(&t, "\x1b[0m");

    try expectNone(&t, "\x1b[?12l\x1b[?25l");
    try std.testing.expect(!t.visible);
    try expectNone(&t, "\x1b[?25h\x1b[3 q");
    try std.testing.expect(t.visible);
}

test "Helix capability queries, sync frames and drawing" {
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[?u");
    try expectEvent(&t, "\x1b[?2026$p", .{ .reply = "\x1b[?2026;2$y" });
    try expectEvent(&t, "\x1b[?996n", .{ .reply = "\x1b[?997;1n" });
    try expectNone(&t, "\x1b[48;2;59;34;76m\x1b[58:2::59:34:76m");
    try expectEvent(&t, "\x1bP$qm\x1b\\", .{ .reply = "\x1bP1$r0m\x1b\\" });
    try expectNone(&t, "\x1b[m");
    try expectEvent(&t, "\x1b]11;?\x1b\\", .{ .reply = "\x1b]11;rgb:0000/0000/0000\x1b\\" });
    try expectEvent(&t, "\x1b[c", .{ .reply = "\x1b[?62;22c" });

    try expectNone(&t, "\x1b[?1049h\x1b[?2004h\x1b[?1004h\x1b[2J\x1b[?1000h\x1b[?1006h\x1b[?2031h");
    try expectEvent(&t, "\x1b[?25l\x1b[?2026h\x1b[1;1H\x1b[38;5;244mconst \xe2\x86\xaa\x1b[?2026l", .frame);
    try std.testing.expectEqual(@as(u8, 'c'), t.screen.chars[0][0]);
    try std.testing.expectEqual(@as(u8, '>'), t.screen.chars[0][6]);
    try std.testing.expectEqual(@as(u16, 244), t.screen.fg[0][0]);
    try std.testing.expect(!t.sync);

    try expectEvent(&t, "\x1b[?2026h\x1b[2;1H\xc3\xa9\x1b[?2026l", .frame);
    try std.testing.expectEqual(@as(u8, '?'), t.screen.chars[1][0]);
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[1][1]);
    try std.testing.expectEqual(@as(usize, 1), t.x);

    try expectEvent(&t, "\x1b[?2026h\x1b[3;1H\xe4\xb8\xadZ\x1b[?2026l", .frame);
    try std.testing.expectEqual(@as(u8, '?'), t.screen.chars[2][0]);
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[2][1]);
    try std.testing.expectEqual(@as(u8, 'Z'), t.screen.chars[2][2]);

    try expectEvent(&t, "\x1b[?2026h\x1b[4;1H\xe2\x86\xaa\xcc\x81\x1b[?2026l", .frame);
    try std.testing.expectEqual(@as(u8, '>'), t.screen.chars[3][0]);
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[3][1]);
}

fn collect(events: anytype, out: *[128]u8, out_len: *usize, frames: *usize, replies: *usize) !void {
    switch (events) {
        .none => {},
        .frame => frames.* += 1,
        .reply => |s| {
            if (out_len.* + s.len > out.*.len) return error.Overflow;
            @memcpy(out.*[out_len.*..][0..s.len], s);
            out_len.* += s.len;
            replies.* += 1;
        },
    }
}

test "split streams preserve frames, replies and screen" {
    const payload = "\x1b[?1049h\x1b[?2004h\x1b]11;?\x07\x1b[?2026$p\x1b[?u\x1bP$qm\x1b\\" ++
        "\x1b[?2026h\x1b[1;1H\x1b[38;5;200mAB\x1b[2;1H\xe2\x96\xbd\xcc\x81\x1b[?25h\x1b[?2026l" ++
        "\x1b[?2026h\x1b[6n\x1b[1;2H\x1b[48;5;17m\x1b[K\x1b[?2026l" ++
        "\x1b[?996n\x1b[?2026h\x1b[3;1H\xe4\xb8\xad\x1b[?2026l";

    var reference: Terminal = .{};
    var ref_bytes: [128]u8 = undefined;
    var ref_len: usize = 0;
    var frames: usize = 0;
    var replies: usize = 0;
    for (payload) |b| try collect(try reference.feed(b), &ref_bytes, &ref_len, &frames, &replies);
    try std.testing.expectEqual(@as(usize, 3), frames);
    try std.testing.expectEqual(@as(usize, 5), replies);
    try std.testing.expectEqual(@as(usize, 2), reference.y);
    try std.testing.expectEqual(@as(usize, 2), reference.x);

    var cut: usize = 0;
    while (cut <= payload.len) : (cut += 1) {
        var t: Terminal = .{};
        var bytes: [128]u8 = undefined;
        var len: usize = 0;
        var f: usize = 0;
        var r: usize = 0;
        for ([_][]const u8{ payload[0..cut], payload[cut..] }) |part| {
            for (part) |b| try collect(try t.feed(b), &bytes, &len, &f, &r);
        }
        try std.testing.expectEqual(frames, f);
        try std.testing.expectEqual(replies, r);
        try std.testing.expectEqualSlices(u8, ref_bytes[0..ref_len], bytes[0..len]);
        try expectSame(&t, &reference);
    }

    var bytewise: Terminal = .{};
    var bytes: [128]u8 = undefined;
    var len: usize = 0;
    var fw: usize = 0;
    var rw: usize = 0;
    for (payload) |b| try collect(try bytewise.feed(b), &bytes, &len, &fw, &rw);
    try std.testing.expectEqual(frames, fw);
    try std.testing.expectEqual(replies, rw);
    try std.testing.expectEqualSlices(u8, ref_bytes[0..ref_len], bytes[0..len]);
    try expectSame(&bytewise, &reference);
}

test "editing, scrolling, erase and attributes" {
    var t: Terminal = .{};
    try expectEvent(&t, "\x1b[1;1Habcdef\x1b[?2026h\x1b[?2026l", .frame);

    // DCH at col3 removes c: abdef. ICH at col2 inserts a blank: a bdef.
    try expectNone(&t, "\x1b[1;3H\x1b[P\x1b[1;2H\x1b[@");
    try std.testing.expectEqualSlices(u8, "a bdef", t.screen.chars[0][0..6]);
    try expectNone(&t, "\x1b[1;1H\x1b[2X");
    try std.testing.expectEqualSlices(u8, "  bdef", t.screen.chars[0][0..6]);
    try expectNone(&t, "\x1b[1;6H\x1b[K");
    try std.testing.expectEqualSlices(u8, "  bde ", t.screen.chars[0][0..6]);

    // CR returns to column 1; LF moves down preserving the column.
    try expectNone(&t, "\x1b[2;1Hxyz\r\nq");
    try std.testing.expectEqualSlices(u8, "xyz", t.screen.chars[1][0..3]);
    try std.testing.expectEqualSlices(u8, "q   ", t.screen.chars[2][0..4]);
    try std.testing.expectEqual(@as(usize, 1), t.x);
    try std.testing.expectEqual(@as(usize, 2), t.y);

    // Scroll region rows 2..3: IL at row 2 pushes xyz down, DL pulls it back.
    try expectNone(&t, "\x1b[2;3r\x1b[2;1H\x1b[L");
    try std.testing.expectEqualSlices(u8, "   ", t.screen.chars[1][0..3]);
    try std.testing.expectEqualSlices(u8, "xyz", t.screen.chars[2][0..3]);
    try expectNone(&t, "\x1b[2;1H\x1b[M");
    try std.testing.expectEqualSlices(u8, "xyz", t.screen.chars[1][0..3]);
    try std.testing.expectEqualSlices(u8, "    ", t.screen.chars[2][0..4]);

    // Erase below cursor on row 1 clears the rest of the screen.
    try expectNone(&t, "\x1b[r\x1b[1;1Hfoo\x1b[2;1Hbar\x1b[1;2H\x1b[J");
    try std.testing.expectEqualSlices(u8, "f  ", t.screen.chars[0][0..3]);
    try std.testing.expectEqualSlices(u8, "   ", t.screen.chars[1][0..3]);

    // 256-color SGR and reverse video.
    try expectNone(&t, "\x1b[1;1H\x1b[38;5;196;48;5;17mA\x1b[7mB\x1b[27mC\x1b[mD");
    try std.testing.expectEqual(@as(u16, 196), t.screen.fg[0][0]);
    try std.testing.expectEqual(@as(u16, 17), t.screen.bg[0][0]);
    try std.testing.expectEqual(@as(u16, 17), t.screen.fg[0][1]);
    try std.testing.expectEqual(@as(u16, 196), t.screen.bg[0][1]);
    try std.testing.expectEqual(@as(u16, 196), t.screen.fg[0][2]);
    try std.testing.expectEqual(default_color, t.screen.fg[0][3]);
    try std.testing.expectEqual(default_color, t.screen.bg[0][3]);

    // Alternate screen restores the main screen and cursor.
    try expectNone(&t, "\x1b[1;1Hmain\x1b7\x1b[?47h\x1b[1;1Halt\x1b[?47l\x1b8");
    try std.testing.expectEqualSlices(u8, "main", t.screen.chars[0][0..4]);
    try std.testing.expectEqual(@as(usize, 4), t.x);
    try std.testing.expectEqual(@as(usize, 0), t.y);
}

test "scrollUp handles a region starting at the top" {
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[1;1Hfoo\x1b[2;1Hbar\x1b[3;1Hbaz");
    try expectNone(&t, "\x1b[1;3r\x1b[3S");
    try std.testing.expectEqualSlices(u8, "   ", t.screen.chars[0][0..3]);
    try std.testing.expectEqualSlices(u8, "   ", t.screen.chars[1][0..3]);
    try std.testing.expectEqualSlices(u8, "   ", t.screen.chars[2][0..3]);
    try expectNone(&t, "\x1b[1;1HQ\x1b[r\x1b[40S");
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[39][0]);
}

test "ED3 clears saved lines without erasing the visible screen" {
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[1;1Hfoo\x1b[2;1Hbar\x1b[3J");
    try std.testing.expectEqualSlices(u8, "foo", t.screen.chars[0][0..3]);
    try std.testing.expectEqualSlices(u8, "bar", t.screen.chars[1][0..3]);
    try expectNone(&t, "\x1b[2J");
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[0][0]);
    try std.testing.expectEqual(@as(u8, ' '), t.screen.chars[1][0]);
}

test "concealed text occupies cells without printing glyphs" {
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[1;1H\x1b[38;5;196m\x1b[8mAB\x1b[28mC\x1b[0mD");
    try std.testing.expectEqualSlices(u8, "  CD", t.screen.chars[0][0..4]);
    try std.testing.expectEqual(@as(u16, 196), t.screen.fg[0][0]);
    try std.testing.expectEqual(@as(u16, 196), t.screen.fg[0][1]);
    try std.testing.expectEqual(@as(u16, 196), t.screen.fg[0][2]);
    try std.testing.expectEqual(default_color, t.screen.fg[0][3]);
}

test "vertical motion stays inside the scroll region" {
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[2;4r\x1b[3;1H\x1b[3A");
    try std.testing.expectEqual(@as(usize, 1), t.y);
    try expectNone(&t, "\x1b[5B");
    try std.testing.expectEqual(@as(usize, 3), t.y);
    try expectNone(&t, "\x1b[3;1H\x1b[E");
    try std.testing.expectEqual(@as(usize, 3), t.y);
    try std.testing.expectEqual(@as(usize, 0), t.x);
    try expectNone(&t, "\x1b[F");
    try std.testing.expectEqual(@as(usize, 2), t.y);
    try std.testing.expectEqual(@as(usize, 0), t.x);
}

test "gray 248 maps to the white cube instead of index 256" {
    try std.testing.expectEqual(@as(u16, 231), rgbTo256(248, 248, 248));
    try std.testing.expectEqual(@as(u16, 231), rgbTo256(255, 255, 255));
    try std.testing.expectEqual(@as(u16, 16), rgbTo256(0, 0, 0));
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[1;1H\x1b[38;2;248;248;248mA");
    try std.testing.expectEqual(@as(u16, 231), t.screen.fg[0][0]);
}

test "sameColor equates default black and white with explicit equivalents" {
    try std.testing.expect(sameColor(default_color, default_color, true));
    try std.testing.expect(sameColor(default_color, 15, true));
    try std.testing.expect(sameColor(231, default_color, true));
    try std.testing.expect(!sameColor(default_color, 0, true));
    try std.testing.expect(!sameColor(default_color, 7, true));
    try std.testing.expect(!sameColor(15, 231, true));
    try std.testing.expect(sameColor(default_color, 0, false));
    try std.testing.expect(sameColor(16, default_color, false));
    try std.testing.expect(!sameColor(default_color, 15, false));
    try std.testing.expect(!sameColor(15, default_color, false));
}

test "unsupported effects and malformed frames are rejected" {
    const bad = [_]struct { bytes: []const u8, err: Error }{
        .{ .bytes = "\x1b[?2026l", .err = error.Syntax },
        .{ .bytes = "\x1b[2J\x1b[?5h", .err = error.Unsupported },
        .{ .bytes = "\x1b]4;0;?\x07", .err = error.Unsupported },
        .{ .bytes = "\x1bPq#0;2;0;0;0\x1b\\", .err = error.Unsupported },
        .{ .bytes = "\x1b[999m", .err = error.Unsupported },
        .{ .bytes = "\x1b[1;2z", .err = error.Unsupported },
        .{ .bytes = "\xf0\x28\x8c\xbc", .err = error.Syntax },
        .{ .bytes = "\x1b[6x", .err = error.Unsupported },
    };
    for (bad) |case| {
        var t: Terminal = .{};
        try std.testing.expectError(case.err, expectNone(&t, case.bytes));
    }
    var t: Terminal = .{};
    try expectNone(&t, "\x1b[?2026h");
    try std.testing.expectError(error.Syntax, expectNone(&t, "\x1b[?2026h"));
}
