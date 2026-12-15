const std = @import("std");
const fie = @import("fie");
const Editor = fie.editor.Editor;
const BufferId = fie.editor.BufferId;
const Allocator = std.mem.Allocator;

/// Modal snapshot of open buffer names. File paths remain valid while the
/// picker owns input; neither views nor pointers into the editor maps are held.
pub const Picker = struct {
    pub const Item = struct {
        id: BufferId,
        name: []const u8,
        score: ?fie.fuzzy.Score = 0,

        fn before(alternate: ?BufferId, a: Item, b: Item) bool {
            if (a.score != b.score) {
                if (a.score == null) return false;
                if (b.score == null) return true;
                return a.score.? > b.score.?;
            }
            if (a.id != b.id and (a.id == alternate or b.id == alternate)) return a.id == alternate;
            // Stable ids are assigned in opening order, including after closes.
            return @backingInt(a.id) < @backingInt(b.id);
        }
    };

    arena: std.heap.ArenaAllocator,
    matcher: fie.fuzzy.Matcher,
    items: []Item,
    alternate: ?BufferId,
    count: usize,
    selected: usize = 0,
    top: usize = 0,
    height: usize = 0,

    pub fn init(editor: *const Editor) Allocator.Error!Picker {
        var arena = std.heap.ArenaAllocator.init(editor.gpa);
        errdefer arena.deinit();
        const gpa = arena.allocator();
        const items = try gpa.alloc(Item, editor.buffers.count());
        const alternate = if (editor.previous) |id| editor.bufferId(id) else null;
        var next: usize = @intFromBool(alternate != null);
        for (editor.buffers.keys(), editor.buffers.values()) |id, buffer| {
            const name = if (buffer.location) |file| blk: {
                // A filesystem path need not be UTF-8. Use a searchable
                // escaped label for such paths instead of rejecting the list.
                if (std.unicode.utf8ValidateSlice(file.path)) break :blk file.path;
                break :blk try std.fmt.allocPrint(gpa, "{f}", .{std.zig.fmtString(file.path)});
            } else try std.fmt.allocPrint(gpa, "[scratch {d}]", .{@backingInt(id)});
            items[if (id == alternate) 0 else next] = .{ .id = id, .name = name };
            if (id != alternate) next += 1;
        }
        return .{
            .arena = arena,
            .matcher = .init(editor.gpa, .{ .prefer_basename = true }),
            .items = items,
            .alternate = alternate,
            .count = items.len,
        };
    }

    pub fn deinit(self: *Picker) void {
        self.matcher.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn filter(self: *Picker, query: []const u8) !void {
        try self.matcher.setQuery(query);
        self.count = 0;
        for (self.items) |*item| {
            item.score = if (query.len == 0) 0 else try self.matcher.score(item.name);
            if (item.score != null) self.count += 1;
        }
        std.mem.sortUnstable(Item, self.items, self.alternate, Item.before);
        self.selected = 0;
        self.top = 0;
    }

    pub fn current(self: *const Picker) ?BufferId {
        return if (self.count == 0) null else self.items[self.selected].id;
    }

    pub fn navigate(self: *Picker, motion: fie.keymap.PickerMotion) void {
        if (self.count == 0) return;
        const half = @max(1, self.height / 2);
        self.selected = switch (motion) {
            .down => @min(self.selected + 1, self.count - 1),
            .up => self.selected -| 1,
            .page_down => @min(self.selected + half, self.count - 1),
            .page_up => self.selected -| half,
        };
    }

    /// Reconcile scrolling on both navigation and resize. Only these
    /// candidates need traceback and display cells.
    pub fn visible(self: *Picker, height: usize) []const Item {
        self.height = height;
        if (height == 0) return &.{};
        self.top = @min(self.top, self.count -| height, self.selected);
        if (self.selected >= self.top + height) self.top = self.selected + 1 - height;
        return self.items[self.top..@min(self.top + height, self.count)];
    }
};

test "ties use the alternate then opening order; resetting a filter restores the order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const a = try editor.open("src/editor.zig");
    _ = try editor.open("doc/editor.zig");
    const c = try editor.open("alt/editor.zig");
    const scratch = try editor.scratch();
    var picker = try Picker.init(&editor);
    defer picker.deinit();
    try std.testing.expectEqual(editor.bufferId(c), picker.current().?);
    try picker.filter("EDZ");
    const items = picker.visible(2);
    try std.testing.expectEqual(editor.bufferId(c), items[0].id);
    try std.testing.expectEqual(editor.bufferId(a), items[1].id);
    try std.testing.expectEqual(3, picker.count);
    try picker.filter("scratch");
    try std.testing.expectEqual(editor.bufferId(scratch), picker.current().?);
    try picker.filter("missing");
    picker.navigate(.down);
    try std.testing.expectEqual(null, picker.current());
    try picker.filter("");
    try std.testing.expectEqual(editor.bufferId(c), picker.current().?);
    try std.testing.expectEqual(4, picker.count);
}

test "picker half pages count visible results, clamp at edges and stay visible after resize" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    for (0..12) |_| _ = try editor.scratch();
    editor.focusFirst();
    var picker = try Picker.init(&editor);
    defer picker.deinit();
    _ = picker.visible(6);
    picker.navigate(.page_down);
    try std.testing.expectEqual(editor.buffers.keys()[3], picker.current().?);
    picker.navigate(.page_down);
    try std.testing.expectEqual(editor.buffers.keys()[6], picker.visible(6)[5].id);
    try std.testing.expectEqual(editor.buffers.keys()[6], picker.visible(1)[0].id);
    picker.navigate(.page_up);
    try std.testing.expectEqual(editor.buffers.keys()[5], picker.visible(1)[0].id);
    for (0..20) |_| picker.navigate(.down);
    try std.testing.expectEqual(editor.buffers.keys()[11], picker.visible(4)[3].id);
    for (0..20) |_| picker.navigate(.page_up);
    try std.testing.expectEqual(editor.buffers.keys()[0], picker.visible(4)[0].id);
}
