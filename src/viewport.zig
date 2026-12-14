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

    /// Keep the primary block cursor within the scroll margins. Blank space
    /// below EOF counts toward the bottom margin. A hidden pane keeps its anchor.
    pub fn revealCursor(self: *Viewport, view: *const View) void {
        std.debug.assert(view.buffer == self.buffer);
        const set = view.selectionSet();
        self.revealPosition(set.items.items[set.primary].cursor(&self.buffer.document));
    }

    /// Reveal a code-point boundary without changing the view's selections.
    pub fn revealPosition(self: *Viewport, cursor: usize) void {
        if (self.width == 0 or self.height == 0) return;
        const doc = &self.buffer.document;
        const margin = @min(self.scrolloff, (self.height - 1) / 2);
        const bottom = self.height - 1 - margin;

        // Look no further than the bottom margin, even after a distant jump.
        // Reflow can put the cursor before the anchor but on the same row.
        var rows = self.visibleRows();
        const first = rows.next().?.visual;
        var row = first;
        var index: usize = 0;
        const above = while (true) : (index += 1) {
            if (cursor < row.range.start) break margin;
            if (cursor < row.range.end or (row.last and cursor == row.range.end)) {
                if (index >= margin or first.range.start == 0) return;
                break margin;
            }
            if (index == bottom) break bottom;
            row = rows.next().?.visual;
        };
        const top = layout.moveRows(doc, cursor, .up, above, self.options());
        self.buffer.setAnchor(self.anchor, top.visual.range.start);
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
