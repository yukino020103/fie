const std = @import("std");
const lab = @import("lab.zig");
const Trial = lab.Trial;

const rows = 40;
const cols = 120;
const body_rows: usize = 38;
const status_row = 38;
const prompt_row = 39;
const cursor_fg: u16 = 234;
const cursor_bg: u16 = 153;
const scrolloff: usize = 5;
const tab_width: usize = 4;

const fixture = @import("fixture.zig");
const wrapped_name = "wrapped.txt";
const unicode_name = "unicode.txt";

const normal_stride = 16;
const normal_text_len = 15;
const fixture_size = 64 * 1024;
const plain_text_fg: u16 = 153;
const zig_keyword_fg: u16 = 141;

// U+4E2D, a two-column CJK character encoded as three bytes.
const cjk = "\xe4\xb8\xad";
const unicode_cjk = 50;
const unicode_prefix_len = 6; // "L0000|"
const unicode_suffix_len = 2; // "|Z"
const unicode_line_bytes = unicode_prefix_len + 3 * unicode_cjk + unicode_suffix_len + 1;
const unicode_line_width = unicode_prefix_len + 2 * unicode_cjk + unicode_suffix_len;

const gutterWidth = lab.gutterWidth;

fn expectChars(t: *Trial, y: usize, x: usize, want: []const u8) !void {
    if (y >= rows or x + want.len > cols) return error.WrongViewport;
    if (!std.mem.eql(u8, t.screen.chars[y][x .. x + want.len], want)) return error.WrongText;
}

fn expectSpaces(t: *Trial, y: usize, x0: usize, x1: usize) !void {
    if (y >= rows or x0 > x1 or x1 > cols) return error.WrongViewport;
    for (t.screen.chars[y][x0..x1]) |ch| {
        if (ch != ' ') return error.WrongText;
    }
}

fn expectCursorAt(t: *Trial, y: usize, x: usize) !void {
    if (y >= body_rows or x >= cols) return error.WrongCursor;
    if (t.screen.bg[y][x] != cursor_bg or t.screen.fg[y][x] != cursor_fg)
        return error.WrongCursor;
}

// A wide character under the cursor may carry the cursor style on both of
// its cells; no other cell may look like a cursor.
fn expectWideCursor(t: *Trial, y: usize, x: usize) !void {
    try expectCursorAt(t, y, x);
    for (0..body_rows) |r| {
        for (0..cols) |c| {
            if (r == y and (c == x or c == x + 1)) continue;
            if (t.screen.bg[r][c] == cursor_bg) return error.WrongCursor;
        }
    }
}

fn expectOnlyCursor(t: *Trial, y: usize, x: usize) !void {
    try expectCursorAt(t, y, x);
    for (0..body_rows) |r| {
        for (0..cols) |c| {
            if (r == y and c == x) continue;
            if (t.screen.bg[r][c] == cursor_bg) return error.WrongCursor;
        }
    }
}

fn expectPosition(t: *Trial, mode: []const u8, name: []const u8, line: usize, column: usize, dirty: bool) !void {
    try lab.expectStatus(t, mode, name, dirty, line, column);
    try expectSpaces(t, prompt_row, 0, cols);
}

// The focused line shows its absolute number; the other lines show their
// distance from it (the renderer's default hybrid gutter).
pub fn expectGutter(t: *Trial, y: usize, gutter: usize, label: []const u8) !void {
    if (y >= body_rows or gutter < 2 or label.len + 1 > gutter) return error.WrongViewport;
    const row = t.screen.chars[y][0..];
    if (row[gutter - 1] != ' ') return error.WrongViewport;
    const start = gutter - 1 - label.len;
    for (row[0..start]) |ch| {
        if (ch != ' ') return error.WrongViewport;
    }
    if (!std.mem.eql(u8, row[start .. start + label.len], label)) return error.WrongViewport;
}

fn expectHybridGutter(t: *Trial, y: usize, line: usize, cursor_line: usize, gutter: usize) !void {
    var buf: [24]u8 = undefined;
    const label = if (line == cursor_line)
        try std.fmt.bufPrint(&buf, "{d}", .{line + 1})
    else
        try std.fmt.bufPrint(&buf, "{d}", .{@max(line, cursor_line) - @min(line, cursor_line)});
    try expectGutter(t, y, gutter, label);
}

fn checkShort(t: *Trial, data: []const u8, profile: fixture.Profile, top: usize, line: usize) !void {
    const gutter = gutterWidth(data.len / normal_stride + 1);
    for (0..body_rows) |y| {
        const offset = (top + y) * normal_stride;
        try expectChars(t, y, gutter, data[offset..][0..normal_text_len]);
        try expectSpaces(t, y, gutter + normal_text_len, cols);
        try expectHybridGutter(t, y, top + y, line, gutter);
    }
    const keyword_fg = if (profile == .zig) zig_keyword_fg else plain_text_fg;
    if (t.screen.fg[0][gutter + 1] != keyword_fg) return error.WrongSyntax;
    try expectOnlyCursor(t, line - top, gutter);
    try expectPosition(t, "NORMAL", profile.name(), line + 1, 1, false);
}

fn short(t: *Trial, profile: fixture.Profile) !void {
    const data = try t.arena.alloc(u8, t.size);
    fixture.generate(data[0..fixture_size]);
    var i: usize = fixture_size;
    while (i < data.len) : (i += fixture_size) @memcpy(data[i..][0..fixture_size], data[0..fixture_size]);
    try t.writeFile(profile.name(), data);
    if (t.editor != .fie) return @import("reference.zig").navigate(t, profile, data);

    t.stage = "open";
    const startup = try t.open(profile.name());
    try checkShort(t, data, profile, 0, 0);
    try t.sample("open", startup);

    // Stay outside both scroll margins. The visible range is unchanged.
    t.stage = "cursor";
    _ = try t.key("6j");
    try checkShort(t, data, profile, 0, 6);
    for (0..8) |step| {
        const down = step % 2 == 0;
        const elapsed = try t.key(if (down) "j" else "k");
        try checkShort(t, data, profile, 0, if (down) 7 else 6);
        try t.sample("cursor", elapsed);
    }

    t.stage = "scroll";
    const scroll = try t.key("\x04");
    try checkShort(t, data, profile, 19, 25);
    try t.sample("scroll", scroll);
}

pub fn normal(t: *Trial) !void {
    try short(t, .text);
}

pub fn highlighted(t: *Trial) !void {
    try short(t, .zig);
}

const WrapRow = struct {
    start: usize,
    len: usize,
    indent: usize,
    width: usize,
};

fn wrapHanging(text_width: usize) usize {
    return @min(tab_width, text_width / 2);
}

fn wrapRowCount(n: usize, text_width: usize) usize {
    if (n < text_width) return 1;
    const cap = text_width - wrapHanging(text_width);
    return 2 + (n - text_width) / cap;
}

pub fn wrapRow(n: usize, text_width: usize, index: usize) WrapRow {
    if (index == 0) {
        const len = @min(n, text_width);
        return .{ .start = 0, .len = len, .indent = 0, .width = len };
    }
    const indent = wrapHanging(text_width);
    const cap = text_width - indent;
    const start = text_width + (index - 1) * cap;
    const len = if (start < n) @min(cap, n - start) else 0;
    return .{ .start = start, .len = len, .indent = indent, .width = indent + len };
}

const Position = struct { row: usize, col: usize };

pub fn wrapPosition(n: usize, text_width: usize, offset: usize) !Position {
    if (offset > n) return error.WrongCursor;
    const total = wrapRowCount(n, text_width);
    for (0..total) |i| {
        const wr = wrapRow(n, text_width, i);
        const end = wr.start + wr.len;
        const last = i + 1 == total;
        const in_row = offset >= wr.start and (if (last) offset <= end else offset < end);
        if (in_row) return .{ .row = i, .col = wr.indent + (offset - wr.start) };
    }
    return error.WrongCursor;
}

fn wrapOffsetAtColumn(n: usize, text_width: usize, row_index: usize, column: usize) !usize {
    const total = wrapRowCount(n, text_width);
    if (row_index >= total) return error.WrongCursor;
    const wr = wrapRow(n, text_width, row_index);
    const last = row_index + 1 == total;
    if (last and column >= wr.width) return wr.start + wr.len;
    if (column >= wr.indent and column < wr.indent + wr.len)
        return wr.start + (column - wr.indent);
    if (wr.len == 0) return if (last) wr.start else @min(wr.start + wr.len, n);
    return wr.start + wr.len - 1;
}

fn verifyWrapScreen(
    t: *Trial,
    data: []const u8,
    gutter: usize,
    top: usize,
    cursor_offset: usize,
    mode: []const u8,
    dirty: bool,
) !void {
    const n = data.len;
    const text_width = cols - gutter;
    const total = wrapRowCount(n, text_width);
    if (top >= total) return error.WrongViewport;
    for (0..body_rows) |y| {
        const index = top + y;
        if (index >= total) {
            try expectSpaces(t, y, 0, cols);
            continue;
        }
        const wr = wrapRow(n, text_width, index);
        try expectGutter(t, y, gutter, if (index == 0) "1" else ">");
        try expectSpaces(t, y, gutter, gutter + wr.indent);
        if (wr.len != 0) try expectChars(t, y, gutter + wr.indent, data[wr.start .. wr.start + wr.len]);
        try expectSpaces(t, y, gutter + wr.indent + wr.len, cols);
    }
    const pos = try wrapPosition(n, text_width, cursor_offset);
    if (pos.row < top or pos.row >= top + body_rows) return error.WrongCursor;
    try expectOnlyCursor(t, pos.row - top, gutter + pos.col);
    try expectPosition(t, mode, wrapped_name, 1, cursor_offset + 1, dirty);
}

pub fn wrapped(t: *Trial) !void {
    t.stage = "wrapped prepare";
    const size = t.size;
    if (size == 0) return error.SizeTooSmall;
    const data = try t.arena.alloc(u8, size + 1);
    // Distinct visual rows even when the wrap width is a power-of-two multiple.
    var prng = std.Random.DefaultPrng.init(27);
    for (data[0..size]) |*c| c.* = 'a' + prng.random().uintLessThan(u8, 26);

    const gutter = gutterWidth(1);
    const text_width = cols - gutter;
    const total = wrapRowCount(size, text_width);
    const last = total - 1;
    const half = @max(1, body_rows / 2);
    const bottom = body_rows - 1 - @min(scrolloff, (body_rows - 1) / 2);
    if (last < bottom + half or last < 1) return error.SizeTooSmall;
    try t.writeFile(wrapped_name, data[0..size]);
    if (t.editor != .fie) return @import("reference.zig").wrapped(t, wrapped_name, data);

    t.stage = "wrapped open";
    const open_ns = try t.open(wrapped_name);
    t.stage = "wrapped verify open";
    try verifyWrapScreen(t, data[0..size], gutter, 0, 0, "NORMAL", false);
    try t.sample("open", open_ns);

    // Jump to the last character, which brings the final wrapped row to the
    // bottom scroll margin.
    t.stage = "wrapped seek line end";
    _ = try t.key("gl");
    t.stage = "wrapped verify line end";
    const end_top = last - bottom;
    try verifyWrapScreen(t, data[0..size], gutter, end_top, size - 1, "NORMAL", false);
    const goal_col = (try wrapPosition(size, text_width, size - 1)).col;

    // One visual row up near the end keeps the goal column.
    t.stage = "wrapped move";
    const move_ns = try t.key("\x1b[A");
    t.stage = "wrapped verify move";
    const up_offset = try wrapOffsetAtColumn(size, text_width, last - 1, goal_col);
    try verifyWrapScreen(t, data[0..size], gutter, end_top, up_offset, "NORMAL", false);
    try t.sample("move", move_ns);

    t.stage = "wrapped restore line end";
    _ = try t.key("\x1b[B");
    t.stage = "wrapped verify restore line end";
    try verifyWrapScreen(t, data[0..size], gutter, end_top, size - 1, "NORMAL", false);

    // Half a page up from the end scrolls the wrapped line by 19 rows.
    t.stage = "wrapped scroll";
    const scroll_ns = try t.key("\x15");
    t.stage = "wrapped verify scroll";
    const scroll_row = last - half;
    const scroll_offset = try wrapOffsetAtColumn(size, text_width, scroll_row, goal_col);
    const scroll_top = scroll_row - bottom;
    try verifyWrapScreen(t, data[0..size], gutter, scroll_top, scroll_offset, "NORMAL", false);
    try t.sample("scroll", scroll_ns);

    t.stage = "wrapped seek end";
    _ = try t.key("gl");
    t.stage = "wrapped verify seek end";
    try verifyWrapScreen(t, data[0..size], gutter, end_top, size - 1, "NORMAL", false);

    // Step onto end of text and type one character there.
    t.stage = "wrapped to eof";
    _ = try t.key("l");
    t.stage = "wrapped verify eof";
    try verifyWrapScreen(t, data[0..size], gutter, end_top, size, "NORMAL", false);

    t.stage = "wrapped insert mode";
    _ = try t.key("i");
    t.stage = "wrapped verify insert mode";
    try verifyWrapScreen(t, data[0..size], gutter, end_top, size, "INSERT", false);

    t.stage = "wrapped type";
    const type_ns = try t.key("x");
    data[size] = 'x';
    t.stage = "wrapped verify type";
    try verifyWrapScreen(t, data[0 .. size + 1], gutter, end_top, size + 1, "INSERT", true);
    try t.sample("type", type_ns);
}

fn generateUnicode(data: []u8, lines: usize) !void {
    if (data.len != lines * unicode_line_bytes) return error.BadFixture;
    var pos: usize = 0;
    for (0..lines) |i| {
        var head: [unicode_prefix_len]u8 = undefined;
        const tag = std.fmt.bufPrint(&head, "L{d:0>4}|", .{i}) catch return error.BadFixture;
        if (tag.len != unicode_prefix_len) return error.BadFixture;
        @memcpy(data[pos .. pos + unicode_prefix_len], tag);
        pos += unicode_prefix_len;
        for (0..unicode_cjk) |_| {
            @memcpy(data[pos .. pos + 3], cjk);
            pos += 3;
        }
        @memcpy(data[pos .. pos + 3], "|Z\n");
        pos += 3;
    }
    if (pos != data.len) return error.BadFixture;
}

fn expectUnicodeRow(t: *Trial, y: usize, line: usize, gutter: usize, inserted: bool) !void {
    var tag_buf: [8]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, "L{d:0>4}|", .{line}) catch return error.BadFixture;
    if (tag.len != unicode_prefix_len) return error.BadFixture;
    var x: usize = gutter;
    if (inserted) {
        try expectChars(t, y, x, "\x80 ");
        x += 2;
    }
    try expectChars(t, y, x, tag);
    x += tag.len;
    for (0..unicode_cjk) |_| {
        try expectChars(t, y, x, "\x80 ");
        x += 2;
    }
    try expectChars(t, y, x, "|Z");
    x += unicode_suffix_len;
    try expectSpaces(t, y, x, cols);
}

fn verifyUnicodeScreen(
    t: *Trial,
    gutter: usize,
    cursor_col: usize,
    mode: []const u8,
    dirty: bool,
    inserted: bool,
    wide_cursor: bool,
) !void {
    for (0..body_rows) |y| {
        try expectUnicodeRow(t, y, y, gutter, inserted and y == 0);
        try expectHybridGutter(t, y, y, 0, gutter);
    }
    const x = gutter + cursor_col;
    if (wide_cursor) try expectWideCursor(t, 0, x) else try expectOnlyCursor(t, 0, x);
    try expectPosition(t, mode, unicode_name, 1, cursor_col + 1, dirty);
}

pub fn unicode(t: *Trial) !void {
    t.stage = "unicode prepare";
    const lines = t.size;
    if (lines < body_rows) return error.SizeTooSmall;
    const total_bytes = std.math.mul(usize, lines, unicode_line_bytes) catch return error.SizeTooLarge;
    const data = try t.arena.alloc(u8, total_bytes);
    try generateUnicode(data, lines);
    const gutter = gutterWidth(lines + 1);
    if (gutter + unicode_line_width > cols) return error.BadFixture;
    try t.writeFile(unicode_name, data);

    t.stage = "unicode open";
    t.screen.tracked_wide = '中';
    const open_ns = try t.open(unicode_name);
    t.stage = "unicode verify open";
    try verifyUnicodeScreen(t, gutter, 0, "NORMAL", false, false, false);
    try t.sample("open", open_ns);

    // Move onto the first CJK character, then one wide character further.
    t.stage = "unicode cursor setup";
    _ = try t.key("6l");
    t.stage = "unicode verify cursor setup";
    try verifyUnicodeScreen(t, gutter, 6, "NORMAL", false, false, true);

    t.stage = "unicode move";
    const move_ns = try t.key("l");
    t.stage = "unicode verify move";
    try verifyUnicodeScreen(t, gutter, 8, "NORMAL", false, false, true);
    try t.sample("move", move_ns);

    t.stage = "unicode line start";
    _ = try t.key("gh");
    t.stage = "unicode verify line start";
    try verifyUnicodeScreen(t, gutter, 0, "NORMAL", false, false, false);

    // Type one CJK character before the leading ASCII sentinel.
    t.stage = "unicode insert mode";
    _ = try t.key("i");
    t.stage = "unicode verify insert mode";
    try verifyUnicodeScreen(t, gutter, 0, "INSERT", false, false, false);

    t.stage = "unicode type";
    const type_ns = try t.key(cjk);
    t.stage = "unicode verify type";
    try verifyUnicodeScreen(t, gutter, 2, "INSERT", true, true, false);
    try t.sample("type", type_ns);
}
