const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const Change = document.Change;
const Highlight = @import("highlight.zig").Highlight;
const Grammar = @import("syntax.zig").Grammar;
const Syntax = @import("syntax.zig").Syntax;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const search = @import("search.zig");
const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const history = @import("history.zig");
const Transaction = history.Transaction;
const History = history.History;
const Snapshot = history.Snapshot;
const file = @import("file.zig");
const width = @import("width.zig");

/// One selection set in a `Buffer`. Ids are never reused.
pub const SelectionSetId = enum(u32) { _ };

/// One independently tracked position in a buffer. Ids are never reused.
pub const AnchorId = enum(u32) { _ };

/// A selection set and whether its edits join one undo step.
const SelectionSet = struct {
    selections: Selections,
    /// Non-null while a step is open.
    step: ?Step = null,

    const Step = struct {
        /// The history entry the step's edits go into; null until the next
        /// edit makes one, which happens after anything split the step.
        entry: ?usize = null,
    };
};

/// A document and everything that follows its edits: its syntax tree, when
/// it has a language, one selection set per view or agent, and any tracked
/// anchors. Change its text only through `edit`, `erase`, `undo` and `redo`.
pub const Buffer = struct {
    gpa: Allocator,
    /// Read it freely; change it only through `edit`, `undo` and `redo`.
    document: Document,
    /// Null when the buffer has no language.
    syntax: ?Syntax,
    selection_sets: std.array_hash_map.Auto(SelectionSetId, SelectionSet),
    next_id: u32,
    anchors: std.array_hash_map.Auto(AnchorId, ByteOffset) = .empty,
    next_anchor_id: u32 = 0,
    /// The edits being made, kept between edits for their capacity.
    tx: Transaction,
    history: History,
    /// Where `save` writes; null for a buffer made without a file.
    location: ?Location,
    /// The line ending of the file, which `save` writes back.
    line_ending: file.LineEnding,
    /// The columns a tab runs to multiples of, at least 1; moves up and down
    /// measure columns with it.
    tab_width: u8 = width.default_tab_width,

    pub const Location = struct {
        /// Borrowed; it must stay open while the buffer can save.
        dir: std.Io.Dir,
        path: []u8,
    };

    /// Hold `text`, which must be valid UTF-8, with no selection sets and no
    /// file. `grammar`, when given, must outlive the buffer.
    pub fn init(gpa: Allocator, text: []const u8, grammar: ?*const Grammar) !Buffer {
        var doc = try Document.init(text, gpa);
        errdefer doc.deinit();
        return .{
            .gpa = gpa,
            .document = doc,
            .syntax = if (grammar) |language| try Syntax.init(language, &doc) else null,
            .selection_sets = .empty,
            .next_id = 0,
            .tx = .{},
            .history = .{},
            .location = null,
            .line_ending = .lf,
        };
    }

    /// Read `path` in `dir` as the buffer's file; `dir` must stay open while
    /// the buffer can save. A missing file gives an empty buffer that `save`
    /// creates. The file must be valid UTF-8. A file whose every LF follows
    /// a CR is held with LF only and saved with CRLF again.
    pub fn open(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, grammar: ?*const Grammar) !Buffer {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        const bytes = dir.readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try gpa.alloc(u8, 0),
            else => |e| return e,
        };
        defer gpa.free(bytes);
        const ending = file.detect(bytes);
        var buffer = try init(gpa, if (ending == .crlf) file.stripCr(bytes) else bytes, grammar);
        buffer.location = .{ .dir = dir, .path = owned };
        buffer.line_ending = ending;
        return buffer;
    }

    /// Write the text to the buffer's file, with every
    /// LF in the file's line ending. As in Helix, non-empty text that
    /// doesn't end with LF first gets one, as an edit that every selection
    /// set and the syntax tree follow. The text goes to a temporary file
    /// that then replaces the file and keeps its permissions; through a
    /// symlink, the link's target is replaced. If anything fails, the file
    /// is as it was and the buffer stays dirty.
    pub fn save(self: *Buffer, io: std.Io) !void {
        const location = self.location orelse return error.NoFileName;
        var permissions: ?std.Io.File.Permissions = null;
        var resolved: ?[:0]u8 = null;
        defer if (resolved) |path| self.gpa.free(path);
        if (location.dir.statFile(io, location.path, .{ .follow_symlinks = false })) |stat| {
            permissions = stat.permissions;
            if (stat.kind == .sym_link) {
                resolved = try location.dir.realPathFileAlloc(io, location.path, self.gpa);
                permissions = (try location.dir.statFile(io, resolved.?, .{})).permissions;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }

        // Renaming a temporary file needs directory access, not write access
        // to the old file. Check the target before even adding a final LF.
        const target = resolved orelse location.path;
        if (permissions) |mode| {
            if (mode.readOnly()) return error.AccessDenied;
            try location.dir.access(io, target, .{ .write = true });
        }
        var atomic = try location.dir.createFileAtomic(io, target, .{
            .replace = true,
            .permissions = permissions orelse .default_file,
        });
        defer atomic.deinit(io);
        // Creating applies the umask; give the file its old permissions exactly.
        if (permissions) |kept| try atomic.file.setPermissions(io, kept);

        try self.writeText(io, atomic.file);
        try atomic.replace(io);
        self.markSaved();
    }

    /// First write of a scratch buffer. Keep the old buffer and history;
    /// publish the location and grammar only after the file is installed.
    pub fn saveNew(self: *Buffer, io: std.Io, dir: std.Io.Dir, path: []const u8, grammar: ?*const Grammar) !void {
        std.debug.assert(self.location == null and self.syntax == null);
        if (dir.statFile(io, path, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        var atomic = try dir.createFileAtomic(io, path, .{});
        defer atomic.deinit(io);
        try self.writeText(io, atomic.file);
        // Parse the exact text written, including a possible final LF.
        var syntax = if (grammar) |language| try Syntax.init(language, &self.document) else null;
        errdefer if (syntax) |*syn| syn.deinit(self.gpa);
        // Unlike replace, link refuses even a concurrent destination creation.
        try atomic.link(io);
        self.location = .{ .dir = dir, .path = owned };
        self.syntax = syntax;
        self.markSaved();
    }

    fn writeText(self: *Buffer, io: std.Io, target: std.Io.File) !void {
        try self.addFinalLineBreak();
        var write_buffer: [16 * 1024]u8 = undefined;
        var writer = target.writer(io, &write_buffer);
        file.write(&self.document, self.line_ending, &writer.interface) catch return writer.err orelse error.WriteFailed;
        writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    }

    fn markSaved(self: *Buffer) void {
        self.document.markSaved();
        self.history.saved = self.history.position;
        // Growing the entry the text was saved at would make undoing back
        // to it wrong; the next edit starts a new one.
        self.splitSteps();
    }

    pub fn deinit(self: *Buffer) void {
        for (self.selection_sets.values()) |*set| set.selections.deinit(self.gpa);
        self.selection_sets.deinit(self.gpa);
        self.anchors.deinit(self.gpa);
        self.tx.deinit(self.gpa);
        self.history.deinit(self.gpa);
        if (self.syntax) |*syn| syn.deinit(self.gpa);
        if (self.location) |location| self.gpa.free(location.path);
        self.document.deinit();
        self.* = undefined;
    }

    /// Track a code-point boundary through every edit, staying before
    /// text inserted at that position. Anchors are not history snapshots.
    pub fn addAnchor(self: *Buffer, offset: ByteOffset) Allocator.Error!AnchorId {
        if (std.debug.runtime_safety) _ = self.document.nextBoundary(offset) catch unreachable;
        const id: AnchorId = @fromBackingInt(self.next_anchor_id);
        try self.anchors.putNoClobber(self.gpa, id, offset);
        self.next_anchor_id += 1;
        return id;
    }

    pub fn removeAnchor(self: *Buffer, id: AnchorId) void {
        const removed = self.anchors.swapRemove(id);
        std.debug.assert(removed);
    }

    pub fn anchor(self: *const Buffer, id: AnchorId) ByteOffset {
        return self.anchors.get(id).?;
    }

    /// Move a registered anchor to another code-point boundary.
    pub fn setAnchor(self: *Buffer, id: AnchorId, offset: ByteOffset) void {
        if (std.debug.runtime_safety) _ = self.document.nextBoundary(offset) catch unreachable;
        self.anchors.getPtr(id).?.* = offset;
    }

    /// Add a selection set holding `initial`, whose offsets must be
    /// code-point boundaries in the text.
    pub fn addSelectionSet(self: *Buffer, initial: Selection) Allocator.Error!SelectionSetId {
        const id: SelectionSetId = @fromBackingInt(@intCast(self.next_id));
        var set = try Selections.init(self.gpa, &self.document, initial);
        errdefer set.deinit(self.gpa);
        try self.selection_sets.putNoClobber(self.gpa, id, .{ .selections = set });
        self.next_id += 1;
        return id;
    }

    pub fn removeSelectionSet(self: *Buffer, id: SelectionSetId) void {
        var removed = self.selection_sets.fetchSwapRemove(id).?;
        removed.value.selections.deinit(self.gpa);
    }

    pub fn selectionSet(self: *const Buffer, id: SelectionSetId) *const Selections {
        return &self.selection_sets.getPtr(id).?.selections;
    }

    /// Exchange a prepared set for the current one without changing its id
    /// or history. Both sets must be for this document and use its allocator.
    pub fn swapSelections(self: *Buffer, id: SelectionSetId, prepared: *Selections) void {
        std.mem.swap(Selections, &self.selection_sets.getPtr(id).?.selections, prepared);
    }

    /// Add `sel` to the selection set `id` as its primary, as
    /// `Selections.add` does.
    pub fn addSelection(self: *Buffer, id: SelectionSetId, sel: Selection) Allocator.Error!void {
        try self.selection_sets.getPtr(id).?.selections.add(self.gpa, &self.document, sel);
    }

    /// Edits at `id` from now on join one undo step, until `endStep`: each
    /// joins the newest history entry when that entry has the step's earlier
    /// edits and nothing was undone, redone or saved since; otherwise it
    /// starts a new entry, which later edits join. Beginning a step while
    /// one is open starts the next edit in a new entry.
    pub fn beginStep(self: *Buffer, id: SelectionSetId) void {
        self.selection_sets.getPtr(id).?.step = .{};
    }

    /// Edits at `id` from now on are an undo step each.
    pub fn endStep(self: *Buffer, id: SelectionSetId) void {
        self.selection_sets.getPtr(id).?.step = null;
    }

    /// Apply `text_transform` at the selection set `id`, as a new undo
    /// step, or as part of the open one. Its changes then go to every other
    /// selection set and to the syntax tree, also when it fails partway,
    /// and into the history, before its result is returned.
    pub fn edit(self: *Buffer, id: SelectionSetId, text_transform: TextTransform) !void {
        // Keep a document with a syntax tree within Tree-sitter's 32-bit
        // offsets, so the tree can always follow it.
        if (self.syntax != null) {
            const growth = text_transform.growthBound(self.selectionSet(id).items.items.len) orelse return error.DocumentTooLarge;
            const length = std.math.add(usize, self.document.len(), growth) catch return error.DocumentTooLarge;
            if (length > std.math.maxInt(u32)) return error.DocumentTooLarge;
        }
        try self.applyEdit(id, text_transform);
    }

    /// Erase words or line prefixes at all insertion points as one edit.
    pub fn erase(self: *Buffer, id: SelectionSetId, deletion: transform.Erase) !void {
        try self.applyEdit(id, deletion);
    }

    fn applyEdit(self: *Buffer, id: SelectionSetId, text_transform: anytype) !void {
        const set = self.selection_sets.getPtr(id).?;
        const own = &set.selections;

        // Reserve what recording needs before editing, so no edit made can
        // be left out of the history. Text transforms never add selections,
        // so room for as many as there are now is enough for after.
        const joined: ?*history.Entry = if (set.step) |step| joined: {
            const index = step.entry orelse break :joined null;
            if (index + 1 != self.history.position) break :joined null;
            break :joined &self.history.entries.items[index];
        } else null;
        if (joined) |entry| {
            std.debug.assert(entry.author.?.id == id);
            try entry.transactions.ensureUnusedCapacity(self.gpa, 1);
            try entry.author.?.after.ensureCapacity(self.gpa, own.items.items.len);

            self.tx.clear();
            const result = text_transform.apply(self.gpa, &self.document, own, &self.tx);
            self.follow(id);
            if (self.tx.changes.items.len > 0) {
                entry.transactions.appendAssumeCapacity(self.tx);
                self.tx = .{};
                entry.author.?.after.fill(own);
            }
            return result;
        }

        try self.history.reserve(self.gpa);
        var before = try Snapshot.copy(self.gpa, own);
        var after = Snapshot.reserve(self.gpa, own.items.items.len) catch |err| {
            before.deinit(self.gpa);
            return err;
        };

        self.tx.clear();
        const result = text_transform.apply(self.gpa, &self.document, own, &self.tx);
        self.follow(id);
        after.fill(own);
        if (self.record(.{ .id = id, .before = before, .after = after })) {
            if (set.step) |*step| step.entry = self.history.position - 1;
        }
        return result;
    }

    /// Apply `selection_transform` to the selection set `id` alone; the
    /// text, the history and every other set stay as they are. Only visual
    /// motions need a nonzero `text_width`.
    pub fn select(self: *Buffer, id: SelectionSetId, selection_transform: SelectionTransform, text_width: usize) void {
        selection_transform.apply(&self.document, .{
            .width = text_width,
            .tab_width = self.tab_width,
        }, &self.selection_sets.getPtr(id).?.selections);
    }

    /// Select matches in one set without editing text or recording history.
    /// Returns whether the search wrapped.
    pub fn selectMatches(self: *Buffer, id: SelectionSetId, literal: *const search.Literal, direction: search.Direction, count: usize, extend: bool) error{NoMatch}!bool {
        const set = &self.selection_sets.getPtr(id).?.selections;
        return set.selectMatches(&self.document, literal, direction, count, extend);
    }

    /// Replace `out` with the highlights in `range`, as `Syntax.highlights`
    /// gives them. A buffer without a language has none.
    pub fn highlights(self: *Buffer, range: Range, out: *std.ArrayList(Highlight)) !void {
        if (self.syntax) |*syn| return syn.highlights(self.gpa, &self.document, range, out);
        if (range.start > range.end or range.end > self.document.len()) return error.InvalidRange;
        out.clearRetainingCapacity();
    }

    /// Undo the newest entry that can be undone, whichever set made it: its
    /// author's selections go back to how they were before it, and every
    /// other set follows. With nothing to undo, nothing happens.
    pub fn undo(self: *Buffer) !void {
        if (self.history.position == 0) return;
        try self.replay(self.history.position - 1, .undo);
    }

    /// Redo the oldest entry that can be redone, whichever set made it: its
    /// author's selections go back to how they were after it, and every
    /// other set follows. With nothing to redo, nothing happens.
    pub fn redo(self: *Buffer) !void {
        if (self.history.position == self.history.entries.items.len) return;
        try self.replay(self.history.position, .redo);
    }

    fn replay(self: *Buffer, index: usize, direction: enum { undo, redo }) !void {
        self.splitSteps();
        // Reserve before editing: room to record a replay that fails
        // partway, and room to restore the author's selections.
        try self.history.reserve(self.gpa);
        const entry = &self.history.entries.items[index];
        const author = if (entry.author) |*author| author else null;
        const snapshot = if (author) |a| switch (direction) {
            .undo => &a.before,
            .redo => &a.after,
        } else null;
        const author_set = if (author) |a| self.selection_sets.getPtr(a.id) else null;
        if (author_set) |set| try set.selections.items.ensureTotalCapacity(self.gpa, snapshot.?.len);

        self.tx.clear();
        const result = switch (direction) {
            .undo => entry.undo(self.gpa, &self.document, &self.tx),
            .redo => entry.redo(self.gpa, &self.document, &self.tx),
        };
        result catch |err| {
            // What was replayed stays, as for an edit that fails partway:
            // every set follows it, and it becomes an entry of its own.
            self.follow(null);
            _ = self.record(null);
            return err;
        };
        self.follow(if (author_set != null) author.?.id else null);
        if (author_set) |set| snapshot.?.restore(&set.selections);
        switch (direction) {
            .undo => self.history.position -= 1,
            .redo => self.history.position += 1,
        }
        if (self.history.saved == self.history.position) self.document.markSaved();
    }

    /// Make every open step's next edit start a new history entry.
    fn splitSteps(self: *Buffer) void {
        for (self.selection_sets.values()) |*set| {
            if (set.step) |*step| step.entry = null;
        }
    }

    fn addFinalLineBreak(self: *Buffer) !void {
        const doc = &self.document;
        if (doc.len() == 0 or doc.rope.byteAt(doc.len() - 1) == '\n') return;
        if (self.syntax != null and doc.len() + 1 > std.math.maxInt(u32)) return error.DocumentTooLarge;
        try self.history.reserve(self.gpa);
        // The line break is addressed like any edit: by a cursor at the end
        // of the text, in a selection set of its own that no one else sees.
        var at_end = try Selections.init(self.gpa, doc, .point(doc.len()));
        defer at_end.deinit(self.gpa);
        self.tx.clear();
        const result = TextTransform.insert("\n").apply(self.gpa, doc, &at_end, &self.tx);
        self.follow(null);
        _ = self.record(null);
        return result;
    }

    /// All anchors and the syntax tree follow every edit. Only the author's
    /// selections are exempt: the edit placed them itself.
    fn follow(self: *Buffer, author: ?SelectionSetId) void {
        for (self.anchors.values()) |*at| at.* = selection.mapAnchor(at.*, self.tx.changes.items);
        for (self.selection_sets.keys(), self.selection_sets.values()) |id, *set| {
            if (author != null and id == author.?) continue;
            set.selections.map(&self.document, self.tx.changes.items);
        }
        // Every text in the history fit when it was made, and edits keep a
        // document with a syntax tree under 4 GiB.
        if (self.syntax) |*syn| syn.edit(&self.document, self.tx.changes.items) catch unreachable;
    }

    /// Move the edits in `tx` into the history as a new entry with
    /// `author`, after `History.reserve`, and tell whether there were any.
    /// Without edits, there is nothing to record.
    fn record(self: *Buffer, author: ?history.Entry.Author) bool {
        if (self.tx.changes.items.len == 0) {
            if (author) |a| {
                var unused = a;
                unused.before.deinit(self.gpa);
                unused.after.deinit(self.gpa);
            }
            return false;
        }
        self.history.push(self.gpa, self.tx, author);
        self.tx = .{};
        return true;
    }
};

const zig_language = @import("language.zig").zig;
const zig_highlights = zig_language.highlights;

fn expectText(doc: *const Document, expected: []const u8) !void {
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectSelections(selections: *const Selections, expected: []const Selection) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
}

test "Buffer passes an edit's changes to every selection set and the tree" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    // Bytes: "const ab = 1;" at 0-12 with LF at 13, and "const cd = ab;" at
    // 14-27 with its `ab` at 25-26.
    var buffer = try Buffer.init(gpa, "const ab = 1;\nconst cd = ab;\n", &grammar);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 25, .head = 26 });
    const agent = try buffer.addSelectionSet(.{ .anchor = 6, .head = 8 });

    // The agent renames the first `ab` to `AB`.
    try buffer.edit(agent, .delete);
    try buffer.edit(agent, .insert("AB"));
    try expectText(&buffer.document, "const AB = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selectionSet(agent), &.{.{ .anchor = 8, .head = 9 }});
    // The user's cursor stays on the 'a' of the second `ab`.
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 25, .head = 26 }});

    // The tree follows, so `#lua-match?` now makes `AB` a constant.
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 6, .end = 8 }, &spans);
    try std.testing.expectEqualSlices(Highlight, &.{.{ .range = .{ .start = 6, .end = 8 }, .id = .constant }}, spans.items);

    // A removed set's id isn't reused, and edits run without it.
    buffer.removeSelectionSet(user);
    const again = try buffer.addSelectionSet(.point(0));
    try std.testing.expect(again != user and again != agent);
    try buffer.edit(agent, .delete_backward);
    try expectText(&buffer.document, "const A = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selectionSet(again), &.{.{ .anchor = 0, .head = 1 }});
}

test "Buffer moves one selection set and edits text without a language" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abc", null);
    defer buffer.deinit();
    const mover = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    const watcher = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });

    // Moving changes no text, and only its own set.
    buffer.select(mover, .{ .move = .{ .motion = .{ .right = 1 }, .extend = false } }, 0);
    try std.testing.expectEqual(0, buffer.document.version);
    try std.testing.expectEqual(0, buffer.history.entries.items.len);
    try expectSelections(buffer.selectionSet(mover), &.{.{ .anchor = 1, .head = 2 }});
    try expectSelections(buffer.selectionSet(watcher), &.{.{ .anchor = 2, .head = 3 }});

    try buffer.edit(mover, .delete);
    try expectText(&buffer.document, "ac");
    try expectSelections(buffer.selectionSet(watcher), &.{.{ .anchor = 1, .head = 2 }});

    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 0, .end = 2 }, &spans);
    try std.testing.expectEqual(0, spans.items.len);
    try std.testing.expectError(error.InvalidRange, buffer.highlights(.{ .start = 0, .end = 3 }, &spans));
}

test "anchors follow edits and replay from their current positions, not snapshots" {
    var buffer = try Buffer.init(std.testing.allocator, "abcdef", null);
    defer buffer.deinit();
    const own = try buffer.addSelectionSet(.{ .anchor = 1, .head = 4 });
    const before = try buffer.addAnchor(0);
    const start = try buffer.addAnchor(1);
    const inside = try buffer.addAnchor(2);
    const end = try buffer.addAnchor(4);
    const after = try buffer.addAnchor(5);

    try buffer.edit(own, .insert("日"));
    try std.testing.expectEqual(0, buffer.anchor(before));
    try std.testing.expectEqual(1, buffer.anchor(start));
    try std.testing.expectEqual(5, buffer.anchor(inside));
    try std.testing.expectEqual(7, buffer.anchor(end));
    try std.testing.expectEqual(8, buffer.anchor(after));

    try buffer.edit(own, .delete);
    try std.testing.expectEqual(4, buffer.anchor(inside));
    try std.testing.expectEqual(4, buffer.anchor(end));
    try std.testing.expectEqual(5, buffer.anchor(after));

    // Moving the anchor between edits is not itself an undo step.
    buffer.setAnchor(after, 6);
    try buffer.undo();
    try std.testing.expectEqual(4, buffer.anchor(inside));
    try std.testing.expectEqual(9, buffer.anchor(after));
    try buffer.undo();
    try std.testing.expectEqual(1, buffer.anchor(inside));
    try std.testing.expectEqual(6, buffer.anchor(after));
    try buffer.redo();
    try std.testing.expectEqual(1, buffer.anchor(inside));
    try std.testing.expectEqual(9, buffer.anchor(after));
    try buffer.redo();
    try std.testing.expectEqual(6, buffer.anchor(after));
}

test "Buffer keeps every observer in step when an edit fails" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn typeEverywhere(alloc: Allocator, language: *const Grammar) !void {
            // Cursors at four offsets, and another set's on 'a' to 'd' right
            // after them. The long text splits rope leaves as it goes in.
            const at = [_]usize{ 100, 900, 1700, 2500 };
            var text: [3000]u8 = @splat(' ');
            for (at, "abcd") |offset, mark| text[offset + 1] = mark;
            var buffer = try Buffer.init(alloc, &text, language);
            defer buffer.deinit();
            const tracked = try buffer.addAnchor(at[3] + 1);
            const own = try buffer.addSelectionSet(.point(at[0]));
            const other = try buffer.addSelectionSet(.point(at[0] + 1));
            for (at[1..]) |offset| {
                try buffer.addSelection(own, .point(offset));
                try buffer.addSelection(other, .point(offset + 1));
            }

            const typed: [600]u8 = @splat('x');
            const result = buffer.edit(own, .insert(&typed));
            try std.testing.expectEqual('d', buffer.document.rope.byteAt(buffer.anchor(tracked)));
            try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
            try std.testing.expectEqual(at.len, buffer.selectionSet(other).items.items.len);
            for (buffer.selectionSet(other).items.items, "abcd") |theirs, mark| {
                try std.testing.expectEqual(mark, buffer.document.rope.byteAt(theirs.range().start));
            }
            return result;
        }
    }.typeEverywhere, .{&grammar});
}

fn readBack(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
}

test "Buffer saves a file as it opened it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // LF, CRLF, mixed and empty files come back byte for byte.
    for ([_][]const u8{ "a\nb\n", "a\r\nb\r\n", "a\r\nb\nc\r\n", "" }, 0..) |contents, index| {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "f{d}.txt", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = contents });
        var buffer = try Buffer.open(gpa, io, tmp.dir, name, null);
        defer buffer.deinit();
        try buffer.save(io);
        const saved = try readBack(tmp.dir, name);
        defer gpa.free(saved);
        try std.testing.expectEqualStrings(contents, saved);
    }
}

test "Buffer keeps a CRLF file's line endings through edits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "a\r\nb" });
    var buffer = try Buffer.open(gpa, io, tmp.dir, "crlf.txt", &grammar);
    defer buffer.deinit();
    try expectText(&buffer.document, "a\nb");

    const id = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });
    try buffer.edit(id, .insert("x\n"));
    const version = buffer.document.version;
    const eof = try buffer.addAnchor(buffer.document.len());
    try std.testing.expect(buffer.document.dirty);
    try buffer.save(io);
    try std.testing.expect(!buffer.document.dirty);

    // Saving added the missing final line break as one more edit, which the
    // selections and the tree followed; the cursor stays on 'b'.
    try expectText(&buffer.document, "a\nx\nb\n");
    try std.testing.expectEqual(5, buffer.anchor(eof));
    try std.testing.expectEqual(version + 1, buffer.document.version);
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 4, .head = 5 }});
    const saved = try readBack(tmp.dir, "crlf.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("a\r\nx\r\nb\r\n", saved);

    // Saving again adds nothing.
    try buffer.save(io);
    try std.testing.expectEqual(version + 1, buffer.document.version);
}

test "Buffer opens a missing file empty and refuses one that isn't UTF-8" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer = try Buffer.open(gpa, io, tmp.dir, "new.txt", null);
    defer buffer.deinit();
    try std.testing.expectEqual(0, buffer.document.len());
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("hi"));
    try buffer.save(io);
    // The cursor at the end now covers the added line break.
    try expectText(&buffer.document, "hi\n");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 2, .head = 3 }});
    const saved = try readBack(tmp.dir, "new.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("hi\n", saved);

    try tmp.dir.writeFile(io, .{ .sub_path = "latin1.txt", .data = "caf\xe9" });
    try std.testing.expectError(error.InvalidUtf8, Buffer.open(gpa, io, tmp.dir, "latin1.txt", null));
}

test "save refuses read-only targets directly and through symlinks before editing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real", .data = "original" });
    try tmp.dir.symLink(io, "real", "link", .{});
    for ([_][]const u8{ "real", "link" }) |path| {
        var buffer = try Buffer.open(gpa, io, tmp.dir, path, null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("draft"));
        try tmp.dir.setFilePermissions(io, "real", std.Io.File.Permissions.default_file.setReadOnly(true), .{});
        const version = buffer.document.version;
        try std.testing.expectError(error.AccessDenied, buffer.save(io));
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
        const saved = try readBack(tmp.dir, path);
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("original", saved);
    }
}

test "Buffer saving keeps permissions and symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 0o666 is wider than the usual umask lets a new file be.
    const permissions: std.Io.File.Permissions = @fromBackingInt(0o666);
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "a\n" });
    try tmp.dir.setFilePermissions(io, "real.txt", permissions, .{});
    try tmp.dir.symLink(io, "real.txt", "link.txt", .{});

    var buffer = try Buffer.open(gpa, io, tmp.dir, "link.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("b"));
    try buffer.save(io);

    const link = try tmp.dir.statFile(io, "link.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, link.kind);
    const real = try tmp.dir.statFile(io, "real.txt", .{});
    try std.testing.expectEqual(@as(u32, 0o666), @backingInt(real.permissions) & 0o777);
    const saved = try readBack(tmp.dir, "real.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("ba\n", saved);
}

test "Buffer undoes and redoes edits" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var buffer = try Buffer.init(gpa, "abc", &grammar);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 1, .head = 2 });
    const other = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });

    try buffer.edit(user, .insert("x"));
    try buffer.edit(user, .insert("y"));
    try buffer.edit(user, .delete);
    try expectText(&buffer.document, "axyc");

    // Each undo gives the user back its cursor from before the edit and
    // maps the other set, which stays on 'c'; the tree follows.
    try buffer.undo();
    try expectText(&buffer.document, "axybc");
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 3, .head = 4 }});
    try expectSelections(buffer.selectionSet(other), &.{.{ .anchor = 4, .head = 5 }});
    try buffer.undo();
    try buffer.undo();
    try expectText(&buffer.document, "abc");
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 1, .head = 2 }});
    try expectSelections(buffer.selectionSet(other), &.{.{ .anchor = 2, .head = 3 }});
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);

    // Nothing is left to undo.
    const version = buffer.document.version;
    try buffer.undo();
    try std.testing.expectEqual(version, buffer.document.version);

    // Redo gives the user its cursor from after each edit.
    for (0..3) |_| try buffer.redo();
    try expectText(&buffer.document, "axyc");
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 3, .head = 4 }});
    try expectSelections(buffer.selectionSet(other), &.{.{ .anchor = 3, .head = 4 }});
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);

    // A new edit after an undo discards what could be redone.
    try buffer.undo();
    try buffer.edit(user, .insert("z"));
    try buffer.redo();
    try expectText(&buffer.document, "axyzbc");
}

test "Buffer undo brings back the text deleted at every selection" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "one two three", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 3 });
    try buffer.addSelection(id, .{ .anchor = 8, .head = 13 });
    try buffer.addSelection(id, .{ .anchor = 7, .head = 4 });

    try buffer.edit(id, .delete);
    try expectText(&buffer.document, "  ");
    try buffer.undo();
    try expectText(&buffer.document, "one two three");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 7, .head = 4 }, .{ .anchor = 8, .head = 13 } });
    try std.testing.expectEqual(1, buffer.selectionSet(id).primary);
}

test "Buffer knows when undo and redo bring back the saved text" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    var buffer = try Buffer.open(gpa, io, tmp.dir, "a.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    try buffer.edit(id, .insert("b"));
    try buffer.save(io);
    try buffer.edit(id, .insert("c"));
    try std.testing.expect(buffer.document.dirty);

    try buffer.undo();
    try std.testing.expect(!buffer.document.dirty);
    try buffer.redo();
    try std.testing.expect(buffer.document.dirty);
    try buffer.undo();
    try buffer.undo();
    try std.testing.expect(buffer.document.dirty);
    try buffer.redo();
    try std.testing.expect(!buffer.document.dirty);

    // An edit after undoing past the save discards the saved text for good.
    try buffer.undo();
    try buffer.edit(id, .insert("d"));
    try buffer.undo();
    try expectText(&buffer.document, "a\n");
    try std.testing.expect(buffer.document.dirty);
    try buffer.redo();
    try std.testing.expect(buffer.document.dirty);

    // The line break saving adds is an undo step of its own.
    try tmp.dir.writeFile(io, .{ .sub_path = "x.txt", .data = "x" });
    var unterminated = try Buffer.open(gpa, io, tmp.dir, "x.txt", null);
    defer unterminated.deinit();
    _ = try unterminated.addSelectionSet(.{ .anchor = 0, .head = 1 });
    try unterminated.save(io);
    try unterminated.undo();
    try expectText(&unterminated.document, "x");
    try std.testing.expect(unterminated.document.dirty);
    try unterminated.redo();
    try expectText(&unterminated.document, "x\n");
    try std.testing.expect(!unterminated.document.dirty);
}

test "Buffer undo takes back exactly what a failed edit or undo did" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    // Cursors at four offsets, and another set's on 'a' to 'd' right after
    // them. The long text splits rope leaves as it goes in and comes out.
    const at = [_]usize{ 100, 900, 1700, 2500 };
    var text: [3000]u8 = @splat(' ');
    for (at, "abcd") |offset, mark| text[offset + 1] = mark;
    const typed: [600]u8 = @splat('x');

    // Fail each allocation in turn of typing at every cursor, then of
    // undoing it. Once memory is back, undoing everything gives the
    // original text, selections and tree.
    for ([_]bool{ false, true }) |fail_undo| {
        var fail_after: usize = 0;
        while (true) : (fail_after += 1) {
            var failing = std.testing.FailingAllocator.init(gpa, .{});
            var buffer = try Buffer.init(failing.allocator(), &text, &grammar);
            defer buffer.deinit();
            const own = try buffer.addSelectionSet(.point(at[0]));
            const other = try buffer.addSelectionSet(.point(at[0] + 1));
            for (at[1..]) |offset| {
                try buffer.addSelection(own, .point(offset));
                try buffer.addSelection(other, .point(offset + 1));
            }
            if (fail_undo) try buffer.edit(own, .insert(&typed));

            failing.fail_index = failing.alloc_index + fail_after;
            const result = if (fail_undo) buffer.undo() else buffer.edit(own, .insert(&typed));
            const failed = failing.has_induced_failure;
            failing.fail_index = std.math.maxInt(usize);
            if (failed) try std.testing.expectError(error.OutOfMemory, result) else try result;

            while (buffer.history.position > 0) try buffer.undo();
            try expectText(&buffer.document, &text);
            try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
            try expectSelections(buffer.selectionSet(own), &.{
                .{ .anchor = 100, .head = 101 },   .{ .anchor = 900, .head = 901 },
                .{ .anchor = 1700, .head = 1701 }, .{ .anchor = 2500, .head = 2501 },
            });
            for (buffer.selectionSet(other).items.items, "abcd") |theirs, mark| {
                try std.testing.expectEqual(mark, buffer.document.rope.byteAt(theirs.range().start));
            }
            if (!failed) break;
        }
    }
}

test "Buffer replaces selections' text as one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "one two", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 3 });
    try buffer.addSelection(id, .{ .anchor = 7, .head = 4 });

    try buffer.edit(id, .{ .address = .selection, .text = .{ .one = "1" } });
    try expectText(&buffer.document, "1 1");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 3, .head = 2 } });

    try buffer.undo();
    try expectText(&buffer.document, "one two");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 7, .head = 4 } });
    try buffer.redo();
    try expectText(&buffer.document, "1 1");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 3, .head = 2 } });
}

test "Buffer keeps other cursors where replaced text was" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcd", null);
    defer buffer.deinit();
    // One set selects every character; another has a cursor on 'c' and one
    // at the end.
    const each = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    for (1..4) |index| try buffer.addSelection(each, .{ .anchor = index, .head = index + 1 });
    const other = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });
    try buffer.addSelection(other, .point(4));

    try buffer.edit(each, .{ .address = .selection, .text = .{ .one = "X" } });
    try expectText(&buffer.document, "XXXX");
    try expectSelections(buffer.selectionSet(other), &.{ .{ .anchor = 2, .head = 3 }, .point(4) });
    try buffer.undo();
    try expectText(&buffer.document, "abcd");
    try expectSelections(buffer.selectionSet(other), &.{ .{ .anchor = 2, .head = 3 }, .point(4) });
    try buffer.redo();
    try expectSelections(buffer.selectionSet(other), &.{ .{ .anchor = 2, .head = 3 }, .point(4) });
}

test "Buffer groups a step's edits into one undo" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "xy", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 1, .head = 2 });

    buffer.beginStep(id);
    for ([_][]const u8{ "a", "b", "c" }) |key| try buffer.edit(id, .insert(key));
    buffer.endStep(id);
    try expectText(&buffer.document, "xabcy");
    try std.testing.expectEqual(1, buffer.history.entries.items.len);

    // One undo takes back the whole step, cursor included; one redo brings
    // it all back.
    try buffer.undo();
    try expectText(&buffer.document, "xy");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 1, .head = 2 }});
    try buffer.redo();
    try expectText(&buffer.document, "xabcy");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 4, .head = 5 }});

    // After the step ends, each edit is its own undo step again.
    try buffer.edit(id, .insert("d"));
    try buffer.edit(id, .insert("e"));
    try buffer.undo();
    try expectText(&buffer.document, "xabcdy");
}

test "Buffer splits a step where another set edits" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "-", null);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    const agent = try buffer.addSelectionSet(.point(1));

    buffer.beginStep(user);
    try buffer.edit(user, .insert("a"));
    try buffer.edit(user, .insert("b"));
    try buffer.edit(agent, .insert("X"));
    try buffer.edit(user, .insert("c"));
    try expectText(&buffer.document, "abc-X");
    try std.testing.expectEqual(3, buffer.history.entries.items.len);

    try buffer.undo();
    try expectText(&buffer.document, "ab-X");
    try buffer.undo();
    try expectText(&buffer.document, "ab-");
    try buffer.undo();
    try expectText(&buffer.document, "-");
}

test "Buffer splits a step at an undo or redo" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "-", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });

    buffer.beginStep(id);
    try buffer.edit(id, .insert("a"));
    try buffer.edit(id, .insert("b"));
    try buffer.undo();
    try expectText(&buffer.document, "-");

    // Typing on starts a new entry and discards what could be redone.
    try buffer.edit(id, .insert("c"));
    try buffer.edit(id, .insert("d"));
    try std.testing.expectEqual(1, buffer.history.entries.items.len);
    try buffer.redo();
    try expectText(&buffer.document, "cd-");
    try buffer.undo();
    try expectText(&buffer.document, "-");

    // A redo splits too: typing after it starts a new entry.
    try buffer.redo();
    try buffer.edit(id, .insert("e"));
    try std.testing.expectEqual(2, buffer.history.entries.items.len);
    try buffer.undo();
    try expectText(&buffer.document, "cd-");
}

test "Buffer splits a step at a save" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "-\n" });
    var buffer = try Buffer.open(gpa, io, tmp.dir, "a.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });

    buffer.beginStep(id);
    try buffer.edit(id, .insert("a"));
    try buffer.save(io);
    try buffer.edit(id, .insert("b"));
    try expectText(&buffer.document, "ab-\n");
    try std.testing.expect(buffer.document.dirty);

    // One undo lands on the saved text.
    try buffer.undo();
    try expectText(&buffer.document, "a-\n");
    try std.testing.expect(!buffer.document.dirty);
    try buffer.undo();
    try expectText(&buffer.document, "-\n");
    try std.testing.expect(buffer.document.dirty);
}

test "Buffer keeps selections added during a step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "12", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });

    buffer.beginStep(id);
    try buffer.edit(id, .insert("a"));
    try buffer.addSelection(id, .{ .anchor = 2, .head = 3 });
    try buffer.edit(id, .insert("b"));
    try expectText(&buffer.document, "ab1b2");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 4, .head = 5 } });

    try buffer.undo();
    try expectText(&buffer.document, "12");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 0, .head = 1 }});
    try buffer.redo();
    try expectText(&buffer.document, "ab1b2");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 4, .head = 5 } });
    try std.testing.expectEqual(1, buffer.selectionSet(id).primary);
}

test "Buffer undo takes back a step whose last edit failed" {
    const gpa = std.testing.allocator;

    // Cursors at four offsets; the long text splits rope leaves as it goes
    // in. Fail each allocation in turn of the step's second edit, then undo
    // the step with memory back.
    const at = [_]usize{ 100, 900, 1700, 2500 };
    const text: [3000]u8 = @splat(' ');
    const typed: [600]u8 = @splat('x');
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{});
        var buffer = try Buffer.init(failing.allocator(), &text, null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(at[0]));
        for (at[1..]) |offset| try buffer.addSelection(id, .point(offset));
        buffer.beginStep(id);
        try buffer.edit(id, .insert("a"));

        failing.fail_index = failing.alloc_index + fail_after;
        const result = buffer.edit(id, .insert(&typed));
        const failed = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (failed) try std.testing.expectError(error.OutOfMemory, result) else try result;

        try std.testing.expectEqual(1, buffer.history.entries.items.len);
        try buffer.undo();
        try expectText(&buffer.document, &text);
        try expectSelections(buffer.selectionSet(id), &.{
            .{ .anchor = 100, .head = 101 },   .{ .anchor = 900, .head = 901 },
            .{ .anchor = 1700, .head = 1701 }, .{ .anchor = 2500, .head = 2501 },
        });
        if (!failed) break;
    }
}
