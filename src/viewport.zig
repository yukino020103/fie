const std = @import("std");
const buffer = @import("buffer.zig");
const Buffer = buffer.Buffer;
const layout = @import("layout.zig");
const View = @import("view.zig").View;

/// A window onto wrapped text. The buffer tracks the top position through
/// edits and must outlive the viewport. Dimensions exclude the gutter and
/// status line; change them before revealing the cursor after a resize.
pub const Viewport = struct {
    buffer: *Buffer,
    anchor: buffer.AnchorId,
    width: usize,
    height: usize,
    scrolloff: usize = 5,

    pub fn init(buf: *Buffer, width: usize, height: usize) std.mem.Allocator.Error!Viewport {
        return .{
            .buffer = buf,
            .anchor = try buf.addAnchor(0),
            .width = width,
            .height = height,
        };
    }

    pub fn deinit(self: *Viewport) void {
        self.buffer.removeAnchor(self.anchor);
        self.* = undefined;
    }

    fn options(self: *const Viewport) layout.Options {
        return .{ .width = self.width, .tab_width = self.buffer.tab_width };
    }

    fn primaryCursor(self: *const Viewport, view: *const View) usize {
        std.debug.assert(view.buffer == self.buffer);
        const set = view.selectionSet();
        return set.items.items[set.primary].cursor(&self.buffer.document);
    }

    /// Move every cursor by half the text height per count. Position the
    /// top from the actual destination, not the requested distance: near
    /// EOF the cursor may have moved fewer rows, or none at all.
    pub fn halfPage(self: *Viewport, view: *const View, direction: layout.Direction, count: usize) error{LayoutUnavailable}!void {
        if (self.width == 0 or self.height == 0) return error.LayoutUnavailable;
        const before = self.primaryCursor(view);
        const distance = @max(1, self.height / 2) *| count;
        self.buffer.select(view.selections, .{ .move = .{
            .motion = switch (direction) {
                .up => .{ .visual_up = distance },
                .down => .{ .visual_down = distance },
            },
            .extend = view.mode == .select,
        } }, self.width);

        const after = self.primaryCursor(view);
        if (before == after) return;
        const row = self.screenRow(before) orelse return self.revealPosition(after);
        const index = if (direction == .down) self.boundedIndex(after, row.index) else row.index;
        self.placeAt(after, index);
    }

    /// Scroll without moving any cursor. The top and bottom keep the scroll
    /// margins, and the document start still clamps the top row.
    pub fn alignCursor(self: *Viewport, view: *const View, alignment: Alignment) error{LayoutUnavailable}!void {
        if (self.width == 0 or self.height == 0) return error.LayoutUnavailable;
        const bottom = self.bottomRow();
        const cursor = self.primaryCursor(view);
        const index = switch (alignment) {
            .center => (self.height - 1) / 2,
            .top => self.height - 1 - bottom,
            .bottom => bottom,
        };
        self.placeAt(cursor, self.boundedIndex(cursor, index));
    }

    const ScreenRow = struct { index: usize, at_start: bool };

    fn screenRow(self: *const Viewport, cursor: usize) ?ScreenRow {
        var rows = self.visibleRows();
        var index: usize = 0;
        var at_start = false;
        while (rows.next()) |row| : (index += 1) {
            const visual = row.visual;
            if (index == 0) at_start = visual.range.start == 0;
            if (cursor < visual.range.start) return null;
            if (cursor < visual.range.end or (visual.last and cursor == visual.range.end))
                return .{ .index = index, .at_start = at_start };
        }
        return null;
    }

    fn placeAt(self: *Viewport, cursor: usize, index: usize) void {
        const top = layout.moveRows(&self.buffer.document, cursor, .up, index, self.options());
        self.buffer.setAnchor(self.anchor, top.visual.range.start);
    }

    /// Keep the primary block cursor within the scroll margins. Blank space
    /// below EOF counts toward the bottom margin. A hidden pane keeps its anchor.
    pub fn revealCursor(self: *Viewport, view: *const View) void {
        self.revealPosition(self.primaryCursor(view));
    }

    fn bottomRow(self: *const Viewport) usize {
        return self.height - 1 - @min(self.scrolloff, (self.height - 1) / 2);
    }

    /// Don't scroll the final visual row above the bottom margin. Each
    /// remaining logical line supplies at least one row, so only count
    /// wraps when the cursor is close enough to EOF.
    fn boundedIndex(self: *const Viewport, cursor: usize, index: usize) usize {
        const bottom = self.bottomRow();
        if (index >= bottom) return index;
        const needed = bottom - index;
        const doc = &self.buffer.document;
        var rows = layout.Rows.init(doc, cursor, self.options());
        if (doc.lineCount() - rows.line > needed) return index;
        _ = rows.next(); // The cursor's own row.
        var below: usize = 0;
        while (below < needed and rows.next() != null) below += 1;
        return bottom - below;
    }

    /// Reveal a code-point boundary without changing the view's selections.
    pub fn revealPosition(self: *Viewport, cursor: usize) void {
        if (self.width == 0 or self.height == 0) return;
        const bottom = self.bottomRow();
        const margin = self.height - 1 - bottom;

        // Reflow can put the cursor before the anchor but on the same row.
        const anchor = self.buffer.anchor(self.anchor);
        if (self.screenRow(cursor)) |row| {
            if (row.index < margin) {
                if (!row.at_start) self.placeAt(cursor, margin);
            } else if (row.index > bottom) self.placeAt(cursor, bottom);
        } else self.placeAt(cursor, if (cursor < anchor) margin else bottom);
    }

    /// Start with the row containing the anchor, without snapping the anchor
    /// to a different byte when the text reflows. An edit invalidates the rows.
    pub fn visibleRows(self: *const Viewport) VisibleRows {
        return .{
            .rows = layout.Rows.init(&self.buffer.document, self.buffer.anchor(self.anchor), self.options()),
            .remaining = self.height,
        };
    }
};

pub const Alignment = enum { center, top, bottom };

pub const VisibleRows = struct {
    rows: layout.Rows,
    remaining: usize,

    pub fn next(self: *VisibleRows) ?layout.DocumentRow {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        return self.rows.next();
    }
};

const keymap = @import("keymap.zig");
const Registers = @import("register.zig").Registers;

/// Check the visible rows by their first source bytes, including end-only rows.
fn expectRows(viewport: *const Viewport, starts: []const usize) !void {
    var rows = viewport.visibleRows();
    for (starts) |start| {
        const row = rows.next() orelse return error.MissingRow;
        try std.testing.expectEqual(start, row.visual.range.start);
    }
    try std.testing.expect(rows.next() == null);
}

test "half pages keep the primary screen row, move all cursors and clamp saturated counts" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "0\n1\n2\n3\n4\n5\n6\n7\n8\n9", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();
    try buf.addSelection(view.selections, .point(2));
    var vp = try Viewport.init(&buf, 8, 5);
    defer vp.deinit();
    vp.scrolloff = 1;
    const context: @import("action.zig").Context = .{ .viewport = &vp };

    try view.handle(.ctrlChar('d'), context);
    vp.revealCursor(&view);
    try expectRows(&vp, &.{ 4, 6, 8, 10, 12 });
    try std.testing.expectEqual(6, vp.primaryCursor(&view));
    try std.testing.expectEqual(4, view.selectionSet().items.items[0].cursor(&buf.document));

    try view.handle(.char('2'), context);
    try view.handle(.ctrlChar('d'), context);
    vp.revealCursor(&view);
    try expectRows(&vp, &.{ 12, 14, 16, 18 });
    try std.testing.expectEqual(14, vp.primaryCursor(&view));
    try view.handle(.ctrlChar('u'), context);
    vp.revealCursor(&view);
    try expectRows(&vp, &.{ 8, 10, 12, 14, 16 });
    try std.testing.expectEqual(10, vp.primaryCursor(&view));

    view.count = std.math.maxInt(usize);
    try view.handle(.ctrlChar('d'), context);
    vp.revealCursor(&view);
    try std.testing.expectEqual(18, vp.primaryCursor(&view));
    try expectRows(&vp, &.{ 12, 14, 16, 18 });
    try view.handle(.ctrlChar('d'), context);
    try expectRows(&vp, &.{ 12, 14, 16, 18 });
    try view.handle(.char('9'), context);
    try view.handle(.ctrlChar('u'), context);
    vp.revealCursor(&view);
    try std.testing.expectEqual(0, vp.primaryCursor(&view));
    try expectRows(&vp, &.{ 0, 2, 4, 6, 8 });
    try std.testing.expectEqual(0, buf.history.entries.items.len);
}

fn expectAlignment(vp: *Viewport, view: *View, key: u21, rows: []const usize) !void {
    const cursor = vp.primaryCursor(view);
    try view.handle(.char('z'), .{ .viewport = vp });
    try view.handle(.char(key), .{ .viewport = vp });
    try expectRows(vp, rows);
    vp.revealCursor(view);
    try expectRows(vp, rows);
    try std.testing.expectEqual(cursor, vp.primaryCursor(view));
}

test "zz, zt and zb align the primary cursor's row within the margins without moving cursors" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(2), &keymap.default, &registers, &state);
    defer view.deinit();
    try buf.addSelection(view.selections, .point(20));
    const before = try gpa.dupe(@import("selection.zig").Selection, view.selectionSet().items.items);
    defer gpa.free(before);
    var vp = try Viewport.init(&buf, 8, 5);
    defer vp.deinit();
    vp.scrolloff = 1;
    const context: @import("action.zig").Context = .{ .viewport = &vp };
    try expectAlignment(&vp, &view, 'z', &.{ 16, 18, 20, 23, 26 });
    try expectAlignment(&vp, &view, 't', &.{ 18, 20, 23, 26, 29 });
    try expectAlignment(&vp, &view, 'b', &.{ 14, 16, 18, 20, 23 });
    try std.testing.expectEqualSlices(@import("selection.zig").Selection, before, view.selectionSet().items.items);

    // Near BOF the first row clamps the top; near EOF blank rows stop at the margin.
    buf.select(view.selections, .{ .move = .{ .motion = .{ .line_number = 2 }, .extend = false } }, 8);
    try expectAlignment(&vp, &view, 'b', &.{ 0, 2, 4, 6, 8 });
    buf.select(view.selections, .{ .move = .{ .motion = .last_line, .extend = false } }, 8);
    for ("ztb") |key| try expectAlignment(&vp, &view, key, &.{ 38, 41, 44, 47 });

    // A few rows below the cursor in a tall viewport: zt and zz stop with
    // one scroll margin of blank rows; zb keeps the cursor at the bottom row.
    vp.height = 11;
    vp.scrolloff = 2;
    buf.select(view.selections, .{ .move = .{ .motion = .{ .line_number = 18 }, .extend = false } }, 8);
    for ("zt") |key| try expectAlignment(&vp, &view, key, &.{ 23, 26, 29, 32, 35, 38, 41, 44, 47 });
    try expectAlignment(&vp, &view, 'b', &.{ 18, 20, 23, 26, 29, 32, 35, 38, 41, 44, 47 });

    vp.height = 0;
    try view.handle(.char('z'), context);
    try std.testing.expectError(error.LayoutUnavailable, view.handle(.char('z'), context));
}

test "zz, zt and zb align a wrapped line by the cursor's visual row" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "abcdefghijklmnopqrst\nend", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    // Width 8 wraps the first line into rows at 0, 8, 12, 16 and 20.
    var view = try View.init(&buf, .point(13), &keymap.default, &registers, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 8, 3);
    defer vp.deinit();
    vp.scrolloff = 0;
    try expectAlignment(&vp, &view, 'z', &.{ 8, 12, 16 });
    try expectAlignment(&vp, &view, 't', &.{ 12, 16, 20 });
    try expectAlignment(&vp, &view, 'b', &.{ 0, 8, 12 });

    // With scrolloff zero near EOF, the wrapped line's final rows leave no
    // blank rows below the text.
    buf.select(view.selections, .{ .move = .{ .motion = .line_break, .extend = false } }, 8);
    for ("zt") |key| try expectAlignment(&vp, &view, key, &.{ 16, 20, 21 });
    try expectAlignment(&vp, &view, 'b', &.{ 12, 16, 20 });
}

test "half pages extend by wrapped rows, including a one-row viewport" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "abcdefghijklmnopqrst\nend", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(4), &keymap.default, &registers, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 8, 4);
    defer vp.deinit();
    const context: @import("action.zig").Context = .{ .viewport = &vp };
    try view.handle(.char('v'), context);
    try view.handle(.ctrlChar('d'), context);
    vp.revealCursor(&view);
    // Cursor moves two rows. The top margin takes precedence near BOF.
    try expectRows(&vp, &.{ 8, 12, 16, 20 });
    const extended = view.selectionSet().items.items[0];
    try std.testing.expectEqual(4, extended.anchor);
    try std.testing.expectEqual(13, extended.head);

    vp.height = 1;
    vp.revealCursor(&view);
    try view.handle(.ctrlChar('d'), context);
    try expectRows(&vp, &.{16});
    try view.handle(.ctrlChar('u'), context);
    try expectRows(&vp, &.{12});
    try std.testing.expectEqual(extended, view.selectionSet().items.items[0]);
    vp.height = 0;
    try std.testing.expectError(error.LayoutUnavailable, view.handle(.ctrlChar('u'), context));
    vp.height = 1;
    vp.width = 0;
    try std.testing.expectError(error.LayoutUnavailable, view.handle(.ctrlChar('d'), context));
    try std.testing.expectError(error.LayoutUnavailable, view.handle(.ctrlChar('d'), .{ .text_width = 8 }));
    try std.testing.expectEqual(extended, view.selectionSet().items.items[0]);

    // The last row reaches the bottom margin before the cursor reaches EOF.
    vp.width = 8;
    vp.height = 4;
    vp.revealCursor(&view);
    try view.handle(.ctrlChar('d'), context);
    vp.revealCursor(&view);
    try expectRows(&vp, &.{ 16, 20, 21 });
    try view.handle(.ctrlChar('d'), context);
    vp.revealCursor(&view);
    try expectRows(&vp, &.{ 16, 20, 21 });
}

test "scroll only at the margins and leave space below EOF" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "0\n1\n2\n3\n4\n5\n6\n7\n8\n9", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(6), &keymap.default, &registers, &state);
    defer view.deinit();
    var viewport = try Viewport.init(&buf, 8, 5);
    defer viewport.deinit();
    viewport.scrolloff = 1;

    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 0, 2, 4, 6, 8 });
    try view.handle(.char('j'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 2, 4, 6, 8, 10 });
    try view.handle(.char('2'), .{});
    try view.handle(.char('k'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 2, 4, 6, 8, 10 });
    try view.handle(.char('k'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 0, 2, 4, 6, 8 });

    try view.handle(.char('g'), .{});
    try view.handle(.char('e'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 12, 14, 16, 18 });
    try view.handle(.char('g'), .{});
    try view.handle(.char('g'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 0, 2, 4, 6, 8 });
}

test "a distant jump to the empty final line and resizing to tiny or hidden areas" {
    const gpa = std.testing.allocator;
    const text: [4096]u8 = @splat('\n');
    var buf = try Buffer.init(gpa, &text, null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(text.len), &keymap.default, &registers, &state);
    defer view.deinit();
    var viewport = try Viewport.init(&buf, 12, 13);
    defer viewport.deinit();
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 4089, 4090, 4091, 4092, 4093, 4094, 4095, 4096 });
    viewport.height = 3;
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 4095, 4096 });
    viewport.height = 1;
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{4096});

    try view.handle(.char('g'), .{});
    try view.handle(.char('g'), .{});
    viewport.height = 0;
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{});
    try std.testing.expectEqual(4096, buf.anchor(viewport.anchor));
    viewport.width = 0;
    viewport.height = 2;
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{});
    try std.testing.expectEqual(4096, buf.anchor(viewport.anchor));
    viewport.width = 12;
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 0, 1 });
}

test "reflow preserves the anchor within a wrapped row until the cursor needs to scroll" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "abcdefghijklmnopqrst\nend", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(12), &keymap.default, &registers, &state);
    defer view.deinit();
    var viewport = try Viewport.init(&buf, 8, 1);
    defer viewport.deinit();
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{12});
    viewport.width = 10;
    try view.handle(.char('h'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{10});
    try std.testing.expectEqual(12, buf.anchor(viewport.anchor));
    try view.handle(.char('l'), .{});
    viewport.width = 8;
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{12});

    // At width 8 the LF gets a row of its own. Keep one row either side.
    viewport.height = 3;
    try view.handle(.char('A'), .{});
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 16, 20, 21 });
    try view.handle(.{ .code = .up }, .{ .text_width = 8 });
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{ 12, 16, 20 });
}

test "independent viewports follow the primary cursor and track agent edits above it" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "a\nb\nc\nd\ne\nf", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();
    try buf.addSelection(view.selections, .point(8));
    var tall = try Viewport.init(&buf, 8, 4);
    defer tall.deinit();
    tall.scrolloff = 0;
    {
        var short = try Viewport.init(&buf, 8, 2);
        defer short.deinit();
        short.revealCursor(&view);
        tall.revealCursor(&view);
        try expectRows(&short, &.{ 6, 8 });
        try expectRows(&tall, &.{ 2, 4, 6, 8 });
        const selections = view.selectionSet();
        try std.testing.expectEqual(2, selections.items.items.len);
        try std.testing.expectEqual(0, selections.items.items[0].cursor(&buf.document));
        try std.testing.expectEqual(8, selections.items.items[selections.primary].cursor(&buf.document));
        try std.testing.expectEqual(0, buf.document.version);
        try std.testing.expectEqual(0, buf.history.entries.items.len);

        const agent = try buf.addSelectionSet(.point(0));
        try buf.edit(agent, .insert("x\n"));
        try expectRows(&short, &.{ 8, 10 });
        try expectRows(&tall, &.{ 4, 6, 8, 10 });
    }
    try std.testing.expectEqual(1, buf.anchors.count());
    try buf.undo();
    try expectRows(&tall, &.{ 2, 4, 6, 8 });
    try buf.redo();
    try expectRows(&tall, &.{ 4, 6, 8, 10 });
}

test "an empty document exposes its one cursor row" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, "", null);
    defer buf.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: @import("search.zig").Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();
    var viewport = try Viewport.init(&buf, 1, 7);
    defer viewport.deinit();
    viewport.revealCursor(&view);
    try expectRows(&viewport, &.{0});
}
