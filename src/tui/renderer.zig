const std = @import("std");
const fie = @import("fie");
const vaxis = @import("vaxis");
const Cell = vaxis.Cell;
const Style = vaxis.Style;
const View = fie.view.View;
const Viewport = fie.viewport.Viewport;
const Allocator = std.mem.Allocator;

pub const LineNumbers = enum { none, absolute, relative, hybrid };

pub const Renderer = struct {
    numbers: LineNumbers = .hybrid,
    focused_line: Style.Underline = .single,

    /// The viewport supplies the same text width for drawing and key dispatch.
    pub fn fit(self: Renderer, viewport: *Viewport, screen: *const vaxis.Screen, prompting: bool) void {
        const digits = std.fmt.count("{d}", .{viewport.buffer.document.lineCount()});
        const gutter = @max(3, digits) + 1;
        viewport.width = if (self.numbers != .none and screen.width > gutter) screen.width - gutter else screen.width;
        viewport.height = screen.height -| @as(usize, if (prompting) 2 else 1);
    }

    /// Frame storage and document bytes must remain valid through present().
    pub fn draw(self: Renderer, frame: Allocator, screen: *vaxis.Screen, view: *const View, viewport: *const Viewport, path: []const u8, message: ?[]const u8, prompt: ?[]const u8) !void {
        if (screen.height == 0 or screen.width == 0) return;
        screen.clear();
        const doc = &view.buffer.document;
        const set = view.selectionSet();
        const cursor = set.items.items[set.primary].cursor(doc);
        const line = (doc.offsetToPoint(cursor) catch unreachable).row;
        const underline = view.mode != .select and set.items.items.len == 1;
        const gutter = screen.width - viewport.width;
        const options: fie.layout.Options = .{ .width = viewport.width, .tab_width = view.buffer.tab_width };
        var rows = viewport.visibleRows();
        var selections = SelectionScan.init(view);
        var y: usize = 0;
        while (rows.next()) |row| : (y += 1) {
            const cells = screenRow(screen, y);
            const focused = row.line == line;
            if (gutter > 0) {
                const distance = @max(row.line, line) - @min(row.line, line);
                const number = switch (self.numbers) {
                    .none => unreachable,
                    .absolute => row.line + 1,
                    .relative => distance,
                    .hybrid => if (focused) row.line + 1 else distance,
                };
                const mark = if (row.visual.continuation) "↪" else try std.fmt.allocPrint(frame, "{d}", .{number});
                const len = if (row.visual.continuation) 1 else mark.len;
                label(cells[gutter - 1 - len ..][0..len], mark, .{ .bold = focused, .dim = !focused });
            }
            const base: Style = .{ .ul_style = if (focused and underline) self.focused_line else .off };
            try drawRow(frame, cells[gutter..], &selections, row.visual, options, base);
        }

        const bottom = screen.height - 1;
        if (prompt) |text| drawPrompt(screenRow(screen, bottom), text);
        if (prompt == null or bottom > 0) {
            const cells = screenRow(screen, bottom - @as(usize, @intFromBool(prompt != null)));
            if (message) |text| {
                label(cells, text, .{ .bold = true });
            } else {
                try drawStatus(frame, cells, view, path, cursor, line);
            }
        }
    }
};

fn screenRow(screen: *vaxis.Screen, row: usize) []Cell {
    return screen.buf[row * screen.width ..][0..screen.width];
}

const Highlight = enum {
    plain,
    selected,
    secondary,
    primary,

    fn style(self: Highlight, base: Style) Style {
        var result = base;
        switch (self) {
            .plain => {},
            .selected => {
                result.bg = .{ .index = 4 };
                result.fg = .{ .index = 15 };
            },
            .secondary => {
                result.bg = .{ .index = 6 };
                result.fg = .{ .index = 0 };
            },
            .primary => result.reverse = true,
        }
        return result;
    }
};

/// Seek once on the first visible row, then advance in document order.
const SelectionScan = struct {
    doc: *const fie.document.Document,
    set: *const fie.selection.Selections,
    index: usize = 0,
    cursor: ?usize = null,

    fn init(view: *const View) SelectionScan {
        return .{ .doc = &view.buffer.document, .set = view.selectionSet() };
    }

    fn at(self: *SelectionScan, offset: usize) Highlight {
        const items = self.set.items.items;
        var high = items.len;
        // Find the first selection ending after offset, including an empty EOF cursor.
        if (self.index < high and self.cursor == null) {
            while (self.index < high) {
                const mid = self.index + (high - self.index) / 2;
                const sel = items[mid];
                if (!sel.isEmpty() and sel.range().end <= offset) self.index = mid + 1 else high = mid;
            }
        }
        while (self.index < items.len) {
            const sel = items[self.index];
            if (self.cursor == null) self.cursor = sel.cursor(self.doc);
            if (self.cursor.? == offset) return if (self.index == self.set.primary) .primary else .secondary;
            const range = sel.range();
            if (offset < range.start) return .plain;
            if (offset < range.end) return .selected;
            self.index += 1;
            self.cursor = null;
        }
        return .plain;
    }
};

fn drawRow(frame: Allocator, cells: []Cell, scan: *SelectionScan, row: fie.layout.VisualRow, options: fie.layout.Options, base: Style) !void {
    if (base.ul_style != .off) @memset(cells, .{ .style = base });
    var chars = fie.layout.displayChars(scan.doc, row, options);
    var current = chars.next();
    while (current) |ch| {
        var highlight = scan.at(ch.offset);
        current = chars.next();
        var bytes = if (ch.codepoint == '\t' or ch.width == 0) " " else try glyph(frame, ch);
        // A mark has no cell of its own. Paint its selection or cursor on
        // the base glyph and join the bytes once, even across rope leaves.
        if (current != null and current.?.width == 0) {
            const start = current.?.offset;
            while (current) |mark| {
                if (mark.width != 0) break;
                const h = scan.at(mark.offset);
                if (@backingInt(h) > @backingInt(highlight)) highlight = h;
                current = chars.next();
            }
            const end = if (current) |next| next.offset else row.range.end;
            const joined = try frame.alloc(u8, bytes.len + end - start);
            @memcpy(joined[0..bytes.len], bytes);
            scan.doc.rope.copyRange(start, joined[bytes.len..]);
            bytes = joined;
        }
        const style = highlight.style(base);
        if (ch.codepoint == '\t') {
            @memset(cells[ch.column..][0..ch.width], .{ .style = style });
            cells[ch.column].char.grapheme = bytes;
        } else {
            cells[ch.column] = .{ .char = .{ .grapheme = bytes, .width = @intCast(@max(1, ch.width)) }, .style = style };
        }
    }
    if (row.last) cells[row.width].style = scan.at(row.range.end).style(base);
}

fn control(cp: u21) bool {
    return cp < 32 or (cp >= 127 and cp <= 159);
}

fn glyph(frame: Allocator, ch: fie.layout.DisplayChar) ![]const u8 {
    if (control(ch.codepoint)) return "?";
    if (ch.bytes.len != 0) return ch.bytes;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(ch.codepoint, &buf) catch unreachable;
    return frame.dupe(u8, buf[0..len]);
}

/// Clip UI text on cell boundaries. Paths can contain invalid UTF-8 or
/// escape bytes; neither may be forwarded to the terminal as instructions.
fn label(cells: []Cell, text: []const u8, style: Style) void {
    var start: usize = 0;
    var x: usize = 0;
    while (start < text.len and x < cells.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[start]) catch 0;
        const bytes = text[start..][0..@min(len, text.len - start)];
        const cp = if (len != 0 and bytes.len == len) std.unicode.utf8Decode(bytes) catch 0 else 0;
        start += if (cp == 0) 1 else bytes.len;
        const w = fie.width.codePointWidth(cp);
        if (w == 0) continue;
        if (x + w > cells.len) break;
        cells[x] = .{ .char = .{ .grapheme = if (control(cp)) "?" else bytes, .width = w }, .style = style };
        x += w;
    }
}

fn drawStatus(frame: Allocator, cells: []Cell, view: *const View, path: []const u8, cursor: usize, line: usize) !void {
    const style: Style = .{ .reverse = true };
    @memset(cells, .{ .style = style });
    const mode = switch (view.mode) {
        .normal => "NORMAL",
        .insert => "INSERT",
        .select => "SELECT",
    };
    const buf = view.buffer;
    const dirty = if (buf.document.dirty) " [+]" else "";
    label(cells, mode, style);
    if (cells.len <= mode.len) return;
    const left = mode.len + 1;
    const column = fie.width.column(&buf.document, cursor, buf.tab_width) catch unreachable;
    const info = try std.fmt.allocPrint(frame, "{d} sel  {d}:{d}  {s}", .{ view.selectionSet().items.items.len, line + 1, column + 1, if (buf.line_ending == .lf) "LF" else "CRLF" });
    var right = cells.len;
    if (left + dirty.len + info.len + 2 <= right) {
        right -= info.len;
        label(cells[right..], info, style);
        right -= 1;
    }
    const path_end = @max(left, right -| dirty.len);
    label(cells[left..path_end], path, style);
    label(cells[path_end..right], dirty, style);
}

fn drawPrompt(cells: []Cell, text: []const u8) void {
    label(cells, ":", .{ .bold = true });
    if (cells.len == 1) return;
    var start = text.len;
    var x: usize = 1;
    while (start > 0) {
        var prev = start - 1;
        while (text[prev] & 0xc0 == 0x80) prev -= 1;
        const cp = std.unicode.utf8Decode(text[prev..start]) catch unreachable;
        const w = fie.width.codePointWidth(cp);
        if (x + w >= cells.len) break;
        start = prev;
        x += w;
    }
    label(cells[1..x], text[start..], .{});
    cells[x].style.reverse = true;
}

test "hybrid gutter counts document lines in insert mode, even on a continuation" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "one\ntwo\nabcdefghijk\nlast", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var view = try View.init(&buf, .point(18), &fie.keymap.default, &regs);
    defer view.deinit();
    try view.handle(.char('i'), .{});
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 12, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer: Renderer = .{};
    renderer.fit(&vp, &screen, false);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, null);
    for ([_][]const u8{ "2", "1", "3", "↪", "1" }, 0..) |number, row| {
        try std.testing.expectEqualStrings(number, screenRow(&screen, row)[2].char.grapheme);
    }
    try std.testing.expect(screenRow(&screen, 3)[10].style.reverse);
    try std.testing.expectEqualStrings("k", screenRow(&screen, 3)[10].char.grapheme);
    try std.testing.expect(screenRow(&screen, 2)[4].style.ul_style == .single);
    try std.testing.expect(screenRow(&screen, 3)[11].style.ul_style == .single);
    try std.testing.expect(screenRow(&screen, 4)[4].style.ul_style == .off);

    renderer.numbers = .absolute;
    renderer.focused_line = .off;
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, null);
    try std.testing.expectEqualStrings("4", screenRow(&screen, 4)[2].char.grapheme);
    try std.testing.expect(screenRow(&screen, 2)[4].style.ul_style == .off);
    renderer.numbers = .relative;
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, null);
    try std.testing.expectEqualStrings("0", screenRow(&screen, 2)[2].char.grapheme);
    renderer.numbers = .none;
    renderer.fit(&vp, &screen, false);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, null);
    try std.testing.expectEqualStrings("o", screenRow(&screen, 0)[0].char.grapheme);
}

test "wide and tab cursors, marks, selection styling and control bytes" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "\t日e\u{301}\x1b\nx", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs);
    defer view.deinit();
    try buf.addSelection(view.selections, .point(1));
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const renderer: Renderer = .{};
    renderer.fit(&vp, &screen, false);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "\x1b[2J", null, null);
    const cells = screenRow(&screen, 0)[4..];
    for (cells[0..4]) |cell| try std.testing.expect(cell.style.bg != .default);
    try std.testing.expect(cells[4].style.reverse);
    try std.testing.expectEqual(2, cells[4].char.width);
    try std.testing.expectEqualStrings("e\u{301}", cells[6].char.grapheme);
    try std.testing.expectEqualStrings("?", cells[7].char.grapheme);
    try std.testing.expect(cells[7].style.ul_style == .off);
    try std.testing.expectEqualStrings("?", screenRow(&screen, 3)[7].char.grapheme);
    try view.handle(.char('v'), .{});
    try view.handle(.char('l'), .{});
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "file", null, null);
    try std.testing.expect(cells[4].style.bg != .default);
    try std.testing.expect(cells[6].style.reverse);
    try std.testing.expect(cells[6].style.ul_style == .off);
}

test "small screens preserve the last text column and allow a zero-height viewport" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "ab\n", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var view = try View.init(&buf, .point(2), &fie.keymap.default, &regs);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const renderer: Renderer = .{};
    for (0..5) |size| {
        var screen = try vaxis.Screen.init(gpa, .{ .cols = @intCast(size), .rows = @intCast(size), .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(gpa);
        renderer.fit(&vp, &screen, false);
        vp.revealCursor(&view);
        try renderer.draw(frame.allocator(), &screen, &view, &vp, "file", null, null);
        try std.testing.expectEqual(size, vp.width);
        if (size >= 3) try std.testing.expect(screenRow(&screen, 0)[2].style.reverse);
        renderer.fit(&vp, &screen, true);
        try renderer.draw(frame.allocator(), &screen, &view, &vp, "file", null, "wq");
        if (size > 0) try std.testing.expectEqualStrings(":", screenRow(&screen, size - 1)[0].char.grapheme);
    }
}
