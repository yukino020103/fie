const std = @import("std");
const fie = @import("fie");
const vaxis = @import("vaxis");
const Cell = vaxis.Cell;
const Style = vaxis.Style;
const View = fie.view.View;
const Viewport = fie.viewport.Viewport;
const Allocator = std.mem.Allocator;
const theme = @import("theme.zig");
const Theme = theme.Theme;
const input = @import("prompt.zig");
const Prompt = input.Prompt;

pub const Message = union(enum) { info: []const u8, err: []const u8 };

pub const Overlay = struct {
    prompt: ?*const Prompt = null,
    search: ?*const @import("search.zig").Session = null,

    fn selections(self: Overlay, view: *const View) *const fie.selection.Selections {
        if (self.search) |session| {
            if (session.result == .found) return &session.preview;
        }
        return view.selectionSet();
    }

    fn pattern(self: Overlay, view: *const View) ?*const fie.search.Literal {
        if (self.search) |session| switch (session.result) {
            .found => return &session.candidate.?,
            .missing => return null,
            .empty => {},
        };
        if (view.show_matches) return &view.search_state.literal.?;
        return null;
    }
};

pub const LineNumbers = enum { none, absolute, relative, hybrid };

pub const Renderer = struct {
    numbers: LineNumbers = .hybrid,
    styles: Theme,
    spans: std.ArrayList(fie.highlight.Highlight) = .empty,

    pub fn init(source: *const fie.theme.Theme, depth: theme.Depth) Renderer {
        return .{ .styles = Theme.init(source, depth) };
    }

    /// Buffer.highlights grows the reusable span list with the buffer allocator.
    pub fn deinit(self: *Renderer, gpa: Allocator) void {
        self.spans.deinit(gpa);
    }

    pub fn bufferName(frame: Allocator, editor: *fie.editor.Editor, id: fie.editor.ViewId) ![]const u8 {
        const number = @backingInt(editor.bufferId(id));
        const file = editor.view(id).buffer.location orelse
            return std.fmt.allocPrint(frame, "[scratch {d}]", .{number});
        if (editor.buffers.count() == 1) return file.path;
        return std.fmt.allocPrint(frame, "[{d}] {s}", .{ number, file.path });
    }

    /// The gutter depends on the destination buffer's line count. A switch
    /// can change the available width even without a terminal resize.
    pub const Area = struct {
        width: usize,
        height: usize,
        gutter: bool,

        pub fn fit(self: Area, viewport: *Viewport) void {
            const columns = if (self.gutter) @max(3, std.fmt.count("{d}", .{viewport.buffer.document.lineCount()})) + 1 else 0;
            viewport.width = if (self.width > columns) self.width - columns else self.width;
            viewport.height = self.height;
        }
    };

    pub fn area(self: *const Renderer, screen: *const vaxis.Screen) Area {
        return .{
            .width = screen.width,
            // Keep one text row on tiny screens, otherwise reserve two
            // rows for status and prompts.
            .height = if (screen.height >= 3) screen.height - 2 else @min(1, screen.height),
            .gutter = self.numbers != .none,
        };
    }

    /// Keep frame storage and document bytes alive while reusing these
    /// cells for bottom-row-only updates.
    pub fn draw(self: *Renderer, frame: Allocator, screen: *vaxis.Screen, view: *const View, viewport: *const Viewport, path: []const u8, message: ?Message, overlay: Overlay) !void {
        if (screen.height == 0 or screen.width == 0) return;
        const styles = &self.styles;
        @memset(screen.buf, .{ .style = styles.role(.text) });
        const doc = &view.buffer.document;
        const set = overlay.selections(view);
        const cursor = set.items.items[set.primary].cursor(doc);
        const line = (doc.offsetToPoint(cursor) catch unreachable).row;
        const underline = view.mode != .select and set.items.items.len == 1;
        const gutter = screen.width - viewport.width;
        const options: fie.layout.Options = .{ .width = viewport.width, .tab_width = view.buffer.tab_width };
        // Keep just the visible geometry so one clipped query serves every
        // wrapped row, even when the first row starts inside a capture.
        const storage = try frame.alloc(fie.layout.DocumentRow, viewport.height);
        var iterator = viewport.visibleRows();
        var count: usize = 0;
        while (iterator.next()) |row| : (count += 1) storage[count] = row;
        const rows = storage[0..count];
        self.spans.clearRetainingCapacity();
        if (rows.len > 0 and view.buffer.syntax != null) {
            try view.buffer.highlights(.{
                .start = rows[0].visual.range.start,
                .end = rows[rows.len - 1].visual.range.end,
            }, &self.spans);
        }
        var syntax: SyntaxScan = .{ .styles = styles, .spans = self.spans.items };
        var selections: SelectionScan = .{ .doc = doc, .set = set };
        if (rows.len != 0) {
            if (overlay.pattern(view)) |literal| {
                // An occurrence can start before the first visible byte or
                // end beyond the last. Include a visible LF on a final row.
                const last = rows[rows.len - 1].visual;
                const end = last.range.end + @as(usize, @intFromBool(last.last and last.range.end < doc.len()));
                const extra = literal.text.len - 1;
                selections.matches = literal.matches(doc, .{
                    .start = rows[0].visual.range.start -| extra,
                    .end = @min(doc.len(), end +| extra),
                }, .forward) catch unreachable;
            }
        }
        for (rows, 0..) |row, y| {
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
                const role: fie.theme.Role = if (row.visual.continuation) .wrap_indicator else if (focused) .line_number_active else .line_number;
                label(cells[gutter - 1 - len ..][0..len], mark, styles.role(role));
            }
            try drawRow(frame, cells[gutter..], &selections, &syntax, row.visual, options, focused and underline);
        }

        if (screen.height >= 2) {
            try drawStatus(frame, screenRow(screen, viewport.height), view, path, cursor, line, set.items.items.len, styles);
        }
        self.drawBottom(screen, message, overlay.prompt);
    }

    pub fn drawBottom(self: *const Renderer, screen: *vaxis.Screen, message: ?Message, prompt: ?*const Prompt) void {
        if (screen.width == 0 or screen.height == 0) return;
        if (screen.height < 3 and message == null and prompt == null) return;
        const cells = screenRow(screen, screen.height - 1);
        const styles = &self.styles;
        @memset(cells, .{ .style = styles.role(.command_line) });
        if (prompt) |p| {
            var available = cells.len;
            if (message) |msg| {
                const text = switch (msg) {
                    .info, .err => |text| text,
                };
                // Prefer an editable prompt on narrow screens.
                const short: []const u8 = if (p.prefix == ':') "Name required" else if (msg == .err) "No match" else "Wrapped";
                const feedback = if (text.len + 8 <= available) text else short;
                if (feedback.len + 4 <= available) {
                    available -= feedback.len;
                    label(cells[available..], feedback, styles.role(if (msg == .err) .error_message else .status_line));
                    available -= 1;
                }
            }
            drawPrompt(cells[0..available], p, styles);
        } else if (message) |msg| switch (msg) {
            .info => |text| label(cells, text, styles.role(.status_line)),
            .err => |text| label(cells, text, styles.role(.error_message)),
        };
    }
};

fn screenRow(screen: *vaxis.Screen, row: usize) []Cell {
    return screen.buf[row * screen.width ..][0..screen.width];
}

const Highlight = enum {
    plain,
    search_match,
    selected,
    secondary,
    primary,

    fn style(self: Highlight, base: Style, styles: *const Theme) Style {
        const role: fie.theme.Role = switch (self) {
            .plain => return base,
            .search_match => .search_match,
            .selected => .selection,
            .secondary => .cursor_secondary,
            .primary => .cursor,
        };
        return theme.overlay(base, styles.role(role));
    }
};

/// Both characters and clipped, non-overlapping syntax spans arrive in
/// ascending byte order. Never restart the scan at a soft wrap.
const SyntaxScan = struct {
    styles: *const Theme,
    spans: []const fie.highlight.Highlight,

    fn at(self: *SyntaxScan, offset: usize) Style {
        while (self.spans.len > 0) {
            const span = self.spans[0];
            if (offset < span.range.start) break;
            if (offset < span.range.end) return self.styles.highlights.getPtrConst(span.id).*;
            self.spans = self.spans[1..];
        }
        return self.styles.role(.text);
    }
};

/// Seek once on the first visible row, then advance in document order.
const SelectionScan = struct {
    doc: *const fie.document.Document,
    set: *const fie.selection.Selections,
    index: usize = 0,
    cursor: ?usize = null,

    matches: ?fie.search.Matches = null,
    occurrence: ?fie.document.Range = null,

    fn at(self: *SelectionScan, offset: usize) Highlight {
        const selected = self.selectionAt(offset);
        if (selected != .plain) return selected;
        if (self.matches) |*matches| {
            // The first occurrence ending after this byte determines
            // coverage, even for overlapping occurrences.
            while (self.occurrence == null or self.occurrence.?.end <= offset) {
                self.occurrence = matches.next() orelse {
                    self.matches = null;
                    return .plain;
                };
            }
            if (self.occurrence.?.start <= offset) return .search_match;
        }
        return .plain;
    }

    fn selectionAt(self: *SelectionScan, offset: usize) Highlight {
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

fn drawRow(frame: Allocator, cells: []Cell, scan: *SelectionScan, syntax: *SyntaxScan, row: fie.layout.VisualRow, options: fie.layout.Options, focus: bool) !void {
    const styles = syntax.styles;
    const decoration = styles.role(.focused_line);
    if (focus) @memset(cells, .{ .style = theme.overlay(styles.role(.text), decoration) });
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
        const token = syntax.at(ch.offset);
        const style = highlight.style(if (focus) theme.overlay(token, decoration) else token, styles);
        if (ch.codepoint == '\t') {
            @memset(cells[ch.column..][0..ch.width], .{ .style = style });
            cells[ch.column].char.grapheme = bytes;
        } else {
            cells[ch.column] = .{ .char = .{ .grapheme = bytes, .width = @intCast(@max(1, ch.width)) }, .style = style };
        }
    }
    if (row.last) cells[row.width].style = scan.at(row.range.end).style(cells[row.width].style, styles);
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

fn drawStatus(frame: Allocator, cells: []Cell, view: *const View, path: []const u8, cursor: usize, line: usize, selection_count: usize, styles: *const Theme) !void {
    const style = styles.role(.status_line);
    @memset(cells, .{ .style = style });
    const mode, const mode_style = switch (view.mode) {
        .normal => .{ "NORMAL", styles.role(.mode_normal) },
        .insert => .{ "INSERT", styles.role(.mode_insert) },
        .select => .{ "SELECT", styles.role(.mode_select) },
    };
    const buf = view.buffer;
    const dirty = if (buf.document.dirty) " [+]" else "";
    label(cells, mode, mode_style);
    if (cells.len <= mode.len) return;
    const left = mode.len + 1;
    const column = fie.width.column(&buf.document, cursor, buf.tab_width) catch unreachable;
    const info = try std.fmt.allocPrint(frame, "{d} sel  {d}:{d}  {s}", .{ selection_count, line + 1, column + 1, if (buf.line_ending == .lf) "LF" else "CRLF" });
    var right = cells.len;
    if (left + dirty.len + info.len + 2 <= right) {
        right -= info.len;
        label(cells[right..], info, style);
        right -= 1;
    }
    const path_end = @max(left, right -| dirty.len);
    label(cells[left..path_end], path, style);
    label(cells[path_end..right], dirty, styles.role(.modified));
}

fn drawPrompt(cells: []Cell, prompt: *const Prompt, styles: *const Theme) void {
    const style = styles.role(.command_line);
    cells[0].char.grapheme = (&prompt.prefix)[0..1];
    if (cells.len == 1) return;

    // Leave room for the character under the cursor (or a blank at end).
    const text = prompt.text.items;
    var start = prompt.cursor;
    const cursor_width = if (start == text.len) 1 else @max(1, promptWidth(text, start));
    var room = cells.len -| (1 + @as(usize, cursor_width));
    while (start > 0) {
        const prev = input.previous(text, start);
        const width = promptWidth(text, prev);
        if (width > room) break;
        room -= width;
        start = prev;
    }
    var x: usize = 1;
    var cursor = x;
    while (start < text.len and x < cells.len) {
        const end = input.next(text, start);
        const cp = std.unicode.utf8Decode(text[start..end]) catch unreachable;
        const width = fie.width.codePointWidth(cp);
        if (start <= prompt.cursor) cursor = x;
        if (width > cells.len - x) break;
        if (width == 0) {
            start = end;
            continue;
        }
        var after = end;
        while (after < text.len and promptWidth(text, after) == 0) after = input.next(text, after);
        cells[x].char = .{ .grapheme = if (control(cp)) "?" else text[start..after], .width = width };
        x += width;
        start = after;
    }
    if (prompt.cursor == text.len) cursor = x;
    cells[cursor].style = theme.overlay(style, styles.role(.cursor));
}

fn promptWidth(text: []const u8, start: usize) usize {
    const cp = std.unicode.utf8Decode(text[start..input.next(text, start)]) catch unreachable;
    return fie.width.codePointWidth(cp);
}

test "Zig syntax survives selection, soft wrap, clipping, edits and history" {
    const gpa = std.testing.allocator;
    var languages = fie.language.Languages.init(gpa);
    defer languages.deinit();
    var buf = try fie.buffer.Buffer.init(gpa, "const s = \"abcdefghijk\";\n// example\n", try languages.grammarFor("a.zig"));
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .{ .anchor = 8, .head = 14 }, &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 16, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    defer renderer.deinit(gpa);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a.zig", null, .{});
    const first = screenRow(&screen, 0)[4..];
    const second = screenRow(&screen, 1)[4..];
    const keyword = [3]u8{ 0xbb, 0x9a, 0xf7 };
    const green = [3]u8{ 0x9e, 0xce, 0x6a };
    try std.testing.expectEqual(keyword, first[0].style.fg.rgb);
    try std.testing.expect(first[0].style.bg == .default);
    // The selected string spans two rows. Its 'c' has the block cursor.
    for ([_]Cell{ first[11], second[4] }) |cell| {
        try std.testing.expectEqual(green, cell.style.fg.rgb);
        try std.testing.expectEqual([3]u8{ 0x33, 0x46, 0x7c }, cell.style.bg.rgb);
        try std.testing.expect(cell.style.ul_style == .single);
    }
    try std.testing.expectEqual([3]u8{ 0xc0, 0xca, 0xf5 }, second[5].style.bg.rgb);
    try std.testing.expect(second[6].style.bg == .default);
    try std.testing.expectEqual(green, second[6].style.fg.rgb);
    for (screenRow(&screen, 3)) |cell| try std.testing.expect(cell.style.bg == .default and !cell.style.reverse);
    var prompt: Prompt = .{ .prefix = ':' };
    defer prompt.deinit(gpa);
    try prompt.insert(gpa, "w日q");
    prompt.cursor = 1;
    renderer.drawBottom(&screen, null, &prompt);
    const bottom = screenRow(&screen, 4);
    try std.testing.expectEqualStrings("日", bottom[2].char.grapheme);
    try std.testing.expectEqual(2, bottom[2].char.width);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, bottom[2].style.bg);
    try std.testing.expectEqualStrings("q", bottom[4].char.grapheme);
    try std.testing.expectEqualStrings("N", screenRow(&screen, 3)[0].char.grapheme);
    try std.testing.expectEqual(green, second[6].style.fg.rgb);
    renderer.drawBottom(&screen, null, null);
    try std.testing.expectEqualStrings(" ", bottom[0].char.grapheme);

    buf.setAnchor(vp.anchor, 14);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a.zig", null, .{});
    try std.testing.expectEqualStrings("b", first[4].char.grapheme);
    try std.testing.expectEqual(green, first[4].style.fg.rgb);
    try std.testing.expect(screenRow(&screen, 2)[4].style.italic);

    buf.setAnchor(vp.anchor, 0);
    const agent = try buf.addSelectionSet(.point(0));
    try buf.edit(agent, .insert("//"));
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a.zig", null, .{});
    try std.testing.expect(first[2].style.italic);
    try buf.undo();
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a.zig", null, .{});
    try std.testing.expectEqual(keyword, first[0].style.fg.rgb);
    try std.testing.expect(!first[0].style.italic);
    try buf.redo();
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a.zig", null, .{});
    try std.testing.expect(first[2].style.italic);
}

test "plain text, empty space, gutter and status share the chosen background" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "const", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    inline for (.{ false, true }) |solid| {
        const source = comptime fie.theme.tokyoNight(solid);
        var renderer = Renderer.init(&source, .rgb);
        defer renderer.deinit(gpa);
        renderer.area(&screen).fit(&vp);
        try renderer.draw(frame.allocator(), &screen, &view, &vp, "notes", null, .{});
        const expected: vaxis.Color = if (solid) .{ .rgb = .{ 0x1a, 0x1b, 0x26 } } else .default;
        for (screen.buf, 0..) |cell, i| {
            if (i != 4) try std.testing.expectEqual(expected, cell.style.bg);
        }
        try std.testing.expectEqual([3]u8{ 0xc0, 0xca, 0xf5 }, screenRow(&screen, 0)[5].style.fg.rgb);
        try std.testing.expectEqual([3]u8{ 0x7a, 0xa2, 0xf7 }, screenRow(&screen, 2)[0].style.fg.rgb);
    }
}

test "search paints overlapping matches crossing both viewport edges without covering selections" {
    const gpa = std.testing.allocator;
    // With eight text columns row two is [8,12). 'aba' starts at
    // 6, 8 and 10, so both outside edges overlap the visible row.
    var buf = try fie.buffer.Buffer.init(gpa, "xxxxxxabababa!", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .{ .anchor = 6, .head = 9 }, &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 12, .rows = 3, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    defer renderer.deinit(gpa);
    renderer.area(&screen).fit(&vp);
    buf.setAnchor(vp.anchor, 8);
    try view.handle(.char('*'), .{});
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    const row = screenRow(&screen, 0)[8..];
    try std.testing.expectEqual(renderer.styles.role(.selection).bg, row[0].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, row[2].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, row[3].style.bg);
    try view.handle(.char('g'), .{});
    try view.handle(.char('g'), .{});
    // A longer pattern starts outside the screen and includes the first
    // two visible characters, with no complete occurrence on screen.
    try state.remember(&buf.document, .{ .start = 5, .end = 10 }, .forward);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, row[0].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, row[1].style.bg);
    try std.testing.expect(row[2].style.bg == .default);
    try view.handle(.{ .code = .escape }, .{});
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    try std.testing.expect(row[0].style.bg == .default);
    try view.handle(.char('n'), .{});
    try std.testing.expect(view.show_matches);
}

test "hybrid gutter counts document lines in insert mode, even on a continuation" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "one\ntwo\nabcdefghijk\nlast", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(18), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    try view.handle(.char('i'), .{});
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 12, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    defer renderer.deinit(gpa);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    for ([_][]const u8{ "2", "1", "3", "↪", "1" }, 0..) |number, row| {
        try std.testing.expectEqualStrings(number, screenRow(&screen, row)[2].char.grapheme);
    }
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&screen, 3)[10].style.bg);
    try std.testing.expectEqualStrings("k", screenRow(&screen, 3)[10].char.grapheme);
    try std.testing.expect(screenRow(&screen, 2)[4].style.ul_style == .single);
    try std.testing.expect(screenRow(&screen, 3)[11].style.ul_style == .single);
    try std.testing.expect(screenRow(&screen, 4)[4].style.ul_style == .off);

    renderer.numbers = .absolute;
    renderer.styles.ui.getPtr(.focused_line).ul_style = .off;
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("4", screenRow(&screen, 4)[2].char.grapheme);
    try std.testing.expect(screenRow(&screen, 2)[4].style.ul_style == .off);
    renderer.numbers = .relative;
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("0", screenRow(&screen, 2)[2].char.grapheme);
    renderer.numbers = .none;
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("o", screenRow(&screen, 0)[0].char.grapheme);
}

test "wide and tab cursors, marks, selection styling and control bytes" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "\t日e\u{301}\x1b\nx", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    try buf.addSelection(view.selections, .point(1));
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    defer renderer.deinit(gpa);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "\x1b[2J", null, .{});
    const cells = screenRow(&screen, 0)[4..];
    for (cells[0..4]) |cell| try std.testing.expect(cell.style.bg != .default);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, cells[4].style.bg);
    try std.testing.expectEqual(2, cells[4].char.width);
    try std.testing.expectEqualStrings("e\u{301}", cells[6].char.grapheme);
    try std.testing.expectEqualStrings("?", cells[7].char.grapheme);
    try std.testing.expect(cells[7].style.ul_style == .off);
    try std.testing.expectEqualStrings("?", screenRow(&screen, 2)[7].char.grapheme);
    try view.handle(.char('v'), .{});
    try view.handle(.char('l'), .{});
    try renderer.draw(frame.allocator(), &screen, &view, &vp, "file", null, .{});
    try std.testing.expect(cells[4].style.bg != .default);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, cells[6].style.bg);
    try std.testing.expect(cells[6].style.ul_style == .off);
}

test "small screens prioritize a text row and the active prompt over status" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "ab\n", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(2), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    defer renderer.deinit(gpa);
    for (0..5) |size| {
        var screen = try vaxis.Screen.init(gpa, .{ .cols = @intCast(size), .rows = @intCast(size), .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(gpa);
        renderer.area(&screen).fit(&vp);
        vp.revealCursor(&view);
        try renderer.draw(frame.allocator(), &screen, &view, &vp, "file", null, .{});
        try std.testing.expectEqual(size, vp.width);
        if (size >= 3) try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&screen, 0)[2].style.bg);
        var prompt: Prompt = .{ .prefix = ':' };
        defer prompt.deinit(gpa);
        try prompt.insert(gpa, "long日q");
        try renderer.draw(frame.allocator(), &screen, &view, &vp, "file", null, .{ .prompt = &prompt });
        if (size > 0) try std.testing.expectEqualStrings(":", screenRow(&screen, size - 1)[0].char.grapheme);
        if (size >= 2) {
            const bottom = screenRow(&screen, size - 1);
            // Neither three nor four cells can fit ':', '日', 'q' and the cursor.
            if (size >= 3) try std.testing.expectEqualStrings("q", bottom[1].char.grapheme);
            try std.testing.expectEqual(renderer.styles.role(.cursor).bg, bottom[if (size == 2) 1 else 2].style.bg);
            // At width 2, "ab" exactly fills the preceding row and the
            // document cursor is on its own continuation at column 1.
            const lf_column: usize = if (size == 2) 1 else 2;
            try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&screen, 0)[lf_column].style.bg);
        }
    }
}
