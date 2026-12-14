const std = @import("std");
const fie = @import("fie");
const Direction = fie.search.Direction;
const Literal = fie.search.Literal;
const Selections = fie.selection.Selections;
const View = fie.view.View;
const Viewport = fie.viewport.Viewport;

/// A preview borrows the original selection set, never edits it. Only the
/// saved viewport anchor needs to follow changes while the prompt is open.
pub const Session = struct {
    view: *View,
    viewport: *Viewport,
    original: fie.buffer.AnchorId,
    direction: Direction,
    count: usize,
    version: u64,
    candidate: ?Literal = null,
    preview: Selections = .{ .items = .empty, .primary = 0 },
    result: enum { empty, missing, found } = .empty,
    wrapped: bool = false,

    pub fn init(view: *View, viewport: *Viewport, direction: Direction, count: usize) !Session {
        const buffer = view.buffer;
        return .{
            .view = view,
            .viewport = viewport,
            .original = try buffer.addAnchor(buffer.anchor(viewport.anchor)),
            .direction = direction,
            .count = count,
            .version = buffer.document.version,
        };
    }

    pub fn deinit(self: *Session) void {
        self.discardCandidate();
        self.preview.deinit(self.view.buffer.gpa);
        self.view.buffer.removeAnchor(self.original);
        self.* = undefined;
    }

    fn discardCandidate(self: *Session) void {
        if (self.candidate) |*literal| literal.deinit(self.view.search_state.gpa);
        self.candidate = null;
    }

    pub fn restore(self: *const Session) void {
        const buffer = self.view.buffer;
        buffer.setAnchor(self.viewport.anchor, buffer.anchor(self.original));
    }

    pub fn stale(self: *const Session) bool {
        return self.version != self.view.buffer.document.version;
    }

    /// Recompute from the committed selections, never the previous preview.
    /// Extending a missing literal cannot introduce a match in unchanged text.
    pub fn update(self: *Session, text: []const u8, appended: bool) !void {
        if (appended and self.result == .missing and self.candidate != null and !self.stale()) return;
        self.restore();
        self.version = self.view.buffer.document.version;
        self.result = .empty;
        self.wrapped = false;
        self.discardCandidate();
        if (text.len == 0) return;
        self.candidate = try Literal.init(self.view.search_state.gpa, text);
        try self.prepare(&self.candidate.?);
    }

    fn prepare(self: *Session, literal: *const Literal) !void {
        const buffer = self.view.buffer;
        try self.preview.copyFrom(buffer.gpa, self.view.selectionSet());
        self.wrapped = self.preview.selectMatches(&buffer.document, literal, self.direction, self.count, self.view.mode == .select) catch {
            self.result = .missing;
            return;
        };
        self.result = .found;
    }

    /// False leaves the prompt open. Empty input reuses a previous literal
    /// in the requested direction, or silently closes if none exists.
    pub fn confirm(self: *Session, text: []const u8) !bool {
        if (self.stale()) try self.update(text, false);
        const state = self.view.search_state;
        if (self.result == .empty) {
            const literal = if (state.literal) |*literal| literal else return true;
            try self.prepare(literal);
        }
        if (self.result == .missing) return false;

        // Both transfers are infallible. deinit releases the old selections.
        if (self.candidate) |literal| {
            state.adopt(literal, self.direction);
            self.candidate = null;
        } else state.direction = self.direction;
        self.view.buffer.swapSelections(self.view.selections, &self.preview);
        self.view.show_matches = true;
        return true;
    }
};

test "preview allocation failure leaves the previous literal, selections and anchor intact" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn preview(gpa: std.mem.Allocator) !void {
            var buffer = try fie.buffer.Buffer.init(gpa, "x foo x foo", null);
            defer buffer.deinit();
            var regs = fie.register.Registers.init(gpa);
            defer regs.deinit();
            var state: fie.search.Search = .{ .gpa = gpa };
            defer state.deinit();
            try state.remember(&buffer.document, .{ .start = 0, .end = 1 }, .backward);
            var view = try View.init(&buffer, .point(0), &fie.keymap.default, &regs, &state);
            defer view.deinit();
            var vp = try Viewport.init(&buffer, 10, 2);
            defer vp.deinit();
            var session = try Session.init(&view, &vp, .forward, 1);
            defer session.deinit();
            const result = session.update("foo", false);
            try std.testing.expectEqualStrings("x", state.literal.?.text);
            try std.testing.expectEqual(Direction.backward, state.direction);
            try std.testing.expectEqual(fie.selection.Selection{ .anchor = 0, .head = 1 }, view.selectionSet().items.items[0]);
            try std.testing.expectEqual(0, buffer.anchor(vp.anchor));
            try result;
            try std.testing.expect(try session.confirm("foo"));
            try std.testing.expectEqualStrings("foo", state.literal.?.text);
        }
    }.preview, .{});
}
