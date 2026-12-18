const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const Change = document.Change;
const width = @import("width.zig");
const layout = @import("layout.zig");
const search = @import("search.zig");

/// A column belongs to one kind of movement. Visual columns also depend
/// on the text width at which the document was wrapped.
pub const Goal = union(enum) {
    logical: u32,
    visual: struct { column: u32, width: usize },
};

/// A selection between two byte offsets, each at a code-point boundary of
/// its document. `anchor` stays where the selection started and `head` moves.
/// A cursor is a selection one character wide, drawn as a block on the
/// character `cursor` returns.
pub const Selection = struct {
    anchor: ByteOffset,
    head: ByteOffset,
    /// Consecutive vertical moves keep their goal past short rows. Flipping
    /// and widening keep it; other motions, edits and merges drop it.
    goal: ?Goal = null,

    /// The empty selection at `offset`.
    pub fn point(offset: ByteOffset) Selection {
        return .{ .anchor = offset, .head = offset };
    }

    /// The selected bytes, whichever way the selection points.
    pub fn range(self: Selection) Range {
        return .{ .start = @min(self.anchor, self.head), .end = @max(self.anchor, self.head) };
    }

    pub fn isEmpty(self: Selection) bool {
        return self.anchor == self.head;
    }

    /// The offset of the character the block cursor covers: the one before
    /// `head` when the selection points forward, else the one at `head`.
    pub fn cursor(self: Selection, doc: *const Document) ByteOffset {
        return if (self.head > self.anchor) previousOf(doc, self.head) else self.head;
    }

    /// Put the block cursor on the character at `target`. Without `extend`
    /// the result is empty at `target`, and `Selections` widens it over that
    /// character. With `extend`, the result covers the anchor's character and
    /// the target's: when the head crosses the anchor, the anchor moves to the
    /// other side of its character.
    pub fn putCursor(self: Selection, doc: *const Document, target: ByteOffset, extend: bool) Selection {
        if (!extend) return point(target);
        var anchor = self.anchor;
        if (self.head >= self.anchor and target < self.anchor) {
            anchor = nextOf(doc, anchor);
        } else if (self.head < self.anchor and target >= self.anchor) {
            anchor = previousOf(doc, anchor);
        }
        if (anchor <= target) return .{ .anchor = anchor, .head = nextOf(doc, target) };
        return .{ .anchor = anchor, .head = target };
    }

    /// Move the block cursor by `motion`; see `putCursor` for `extend`. A
    /// word motion without `extend` selects what it moved over; with
    /// `extend`, the block cursor goes to that selection's block cursor.
    /// Only visual motions require a positive text width.
    pub fn move(self: Selection, doc: *const Document, options: layout.Options, motion: Motion, extend: bool) Selection {
        switch (motion) {
            .up => |count| return self.moveVertically(doc, options.tab_width, .up, count, extend),
            .down => |count| return self.moveVertically(doc, options.tab_width, .down, count, extend),
            .visual_up => |count| return self.moveVisually(doc, options, .up, count, extend),
            .visual_down => |count| return self.moveVisually(doc, options, .down, count, extend),
            else => {},
        }
        const word: ?Selection = switch (motion) {
            .next_word_start => |count| wordMove(doc, self, .next_start, false, count),
            .next_word_end => |count| wordMove(doc, self, .next_end, false, count),
            .previous_word_start => |count| wordMove(doc, self, .previous_start, false, count),
            .next_long_word_start => |count| wordMove(doc, self, .next_start, true, count),
            .next_long_word_end => |count| wordMove(doc, self, .next_end, true, count),
            .previous_long_word_start => |count| wordMove(doc, self, .previous_start, true, count),
            else => null,
        };
        if (word) |moved| return if (extend) self.putCursor(doc, moved.cursor(doc), true) else moved;

        // Selections hold valid offsets, so the document lookups can't fail.
        const from = self.cursor(doc);
        const target = switch (motion) {
            .left => |count| target: {
                var offset = from;
                for (0..count) |_| {
                    if (offset == 0) break;
                    offset = previousOf(doc, offset);
                }
                break :target offset;
            },
            .right => |count| target: {
                var offset = from;
                for (0..count) |_| {
                    if (offset == doc.len()) break;
                    offset = nextOf(doc, offset);
                }
                break :target offset;
            },
            .line_start => (doc.lineAt(from) catch unreachable).start,
            .word_back => doc.wordBoundary(from, false),
            .word_forward => doc.wordBoundary(from, true),
            .line_end => target: {
                const line = doc.lineAt(from) catch unreachable;
                // On an empty line, the block covers the line break.
                break :target @max(line.start, previousOf(doc, line.end));
            },
            .first_non_blank => (doc.firstNonBlank(from) catch unreachable) orelse return self,
            .first_non_blank_or_line_start => (doc.firstNonBlank(from) catch unreachable) orelse
                (doc.lineAt(from) catch unreachable).start,
            .line_break => (doc.lineAt(from) catch unreachable).end,
            .line_number => |number| lineStart(doc, @min(number -| 1, lastLine(doc))),
            .last_line => lineStart(doc, lastLine(doc)),
            else => unreachable,
        };
        return self.putCursor(doc, target, extend);
    }

    /// Move the block cursor `count` lines up or down, stopping at the first
    /// and last line, onto the character covering the goal column, or the
    /// block cursor's own column when there is no goal yet; on a shorter
    /// line, onto its line break. The result keeps that goal. As in Helix,
    /// extending onto an empty last line leaves the selection as it is.
    fn moveVertically(self: Selection, doc: *const Document, tab_width: u8, direction: layout.Direction, count: usize, extend: bool) Selection {
        // Selections hold valid offsets, so the document lookups can't fail.
        const from = self.cursor(doc);
        const goal = if (self.goal != null and self.goal.? == .logical)
            self.goal.?.logical
        else
            goalColumn(width.column(doc, from, tab_width) catch unreachable);
        const row = (doc.offsetToPoint(from) catch unreachable).row;
        const target_row = switch (direction) {
            .up => row -| count,
            .down => @min(row +| count, doc.lineCount() - 1),
        };
        const line = doc.lineAt(doc.pointToOffset(.{ .row = target_row, .column = 0 }) catch unreachable) catch unreachable;
        if (extend and line.start == doc.len()) return self;
        var moved = self.putCursor(doc, width.offsetAtColumn(doc, line, goal, tab_width), extend);
        moved.goal = .{ .logical = goal };
        return moved;
    }

    fn moveVisually(self: Selection, doc: *const Document, options: layout.Options, direction: layout.Direction, count: usize, extend: bool) Selection {
        const from = self.cursor(doc);
        const row = layout.moveRows(doc, from, direction, count, options).visual;
        // A clamped move within the same row must not reposition the cursor
        // horizontally or collapse an existing selection.
        if (from >= row.range.start and (from < row.range.end or (row.last and from == row.range.end))) return self;
        if (extend and !row.continuation and row.range.start == doc.len()) return self;

        const goal = if (self.goal != null and self.goal.? == .visual and self.goal.?.visual.width == options.width)
            self.goal.?.visual.column
        else
            goalColumn(layout.position(doc, doc.lineAt(from) catch unreachable, from, options).column);
        const target = layout.offsetAtColumn(doc, row, goal, options);
        var moved = self.putCursor(doc, target, extend);
        moved.goal = .{ .visual = .{ .column = goal, .width = options.width } };
        return moved;
    }

    fn goalColumn(column: usize) u32 {
        return std.math.cast(u32, column) orelse std.math.maxInt(u32);
    }

    /// The whole lines `self` touches, line breaks included, pointing
    /// forward. When `self` already holds exactly those lines, `count` more
    /// follow; otherwise `count - 1` more. Stops at the end of the text.
    pub fn selectLines(self: Selection, doc: *const Document, count: usize) Selection {
        const selected = self.range();
        // The line of the last selected character.
        const last = if (self.isEmpty()) selected.start else previousOf(doc, selected.end);
        const start = (doc.lineAt(selected.start) catch unreachable).start;
        var end = lineEnd(doc, last);
        var more = if (selected.start == start and selected.end == end) count else count -| 1;
        while (more > 0 and end < doc.len()) : (more -= 1) end = lineEnd(doc, end);
        return .{ .anchor = start, .head = end };
    }

    /// The other way round: anchor and head swap. The goal column stays.
    pub fn flip(self: Selection) Selection {
        return .{ .anchor = self.head, .head = self.anchor, .goal = self.goal };
    }

    /// The selection after `change`, an edit it didn't make. An offset in
    /// removed text moves to the start of what replaced it, and one at the
    /// end of removed text to the end of what replaced it. At a pure
    /// insertion point, an empty selection stays before the new text, and a
    /// non-empty one, such as a block cursor, doesn't grow from it, so a
    /// block cursor stays on its character. Direction is kept.
    pub fn map(self: Selection, change: Change) Selection {
        if (self.isEmpty()) return point(mapOffset(self.head, change, .before));
        // The start maps past text inserted at it and the end before it.
        if (self.anchor < self.head) return .{
            .anchor = mapOffset(self.anchor, change, .after),
            .head = mapOffset(self.head, change, .before),
        };
        return .{
            .anchor = mapOffset(self.anchor, change, .before),
            .head = mapOffset(self.head, change, .after),
        };
    }

    /// Widen an empty selection over the character after it, keeping its
    /// goal column. An empty selection at the end of the text has none and
    /// stays empty.
    fn minWidth1(self: Selection, doc: *const Document) Selection {
        if (!self.isEmpty()) return self;
        return .{ .anchor = self.head, .head = nextOf(doc, self.head), .goal = self.goal };
    }
};

/// Where a block cursor goes. `left` and `right` step over a count of
/// characters, across line breaks, and stop at the start and end of the
/// text. `line_end` goes to the line's last character, or to its line break
/// when the line is empty. `first_non_blank` skips spaces and tabs, and
/// leaves the selection alone on a blank line, where
/// `first_non_blank_or_line_start` goes to the line's start. `line_break`
/// goes to the line's line break, or to the end of the text on a last line
/// without one. The word motions repeat a count of times and stop early at
/// either end of the text; see `wordStep`. A long word runs words and
/// punctuation together. `up` and `down` count document lines, `visual_up`
/// and `visual_down` count wrapped rows. `line_number` goes to the start of a
/// line counted from 1, where 0 is the first line too, and `last_line` to
/// the start of the last line. Both stop on the last line that holds
/// something, as Helix does: an empty line after a final line break is never
/// a target.
pub const Motion = union(enum) {
    left: usize,
    right: usize,
    up: usize,
    down: usize,
    visual_up: usize,
    visual_down: usize,
    line_start,
    line_end,
    first_non_blank,
    first_non_blank_or_line_start,
    line_break,
    /// Insertion points on this line, without selecting the intervening word.
    word_back,
    word_forward,
    next_word_start: usize,
    next_word_end: usize,
    previous_word_start: usize,
    next_long_word_start: usize,
    next_long_word_end: usize,
    previous_long_word_start: usize,
    line_number: usize,
    last_line,
};

/// The offset of the start of row `row`, which must exist.
fn lineStart(doc: *const Document, row: usize) ByteOffset {
    return doc.pointToOffset(.{ .row = row, .column = 0 }) catch unreachable;
}

/// The row of the last line that holds something: the last line, or the one
/// before it when the last is empty after a final line break.
fn lastLine(doc: *const Document) usize {
    const last = doc.lineCount() - 1;
    return if (lineStart(doc, last) == doc.len()) last -| 1 else last;
}

/// The offset after the line break of the line holding `offset`, or the end
/// of the text on the last line.
fn lineEnd(doc: *const Document, offset: ByteOffset) ByteOffset {
    const line = doc.lineAt(offset) catch unreachable;
    return if (line.end < doc.len()) line.end + 1 else doc.len();
}

const WordTarget = enum { next_start, next_end, previous_start };

/// A word motion `count` times, as Helix's `word_move`: start from the block
/// cursor's character, pointing the way the motion goes, and step until a
/// step changes nothing.
fn wordMove(doc: *const Document, from: Selection, target: WordTarget, long: bool, count: usize) Selection {
    const backward = target == .previous_start;
    if (if (backward) from.head == 0 else from.head == doc.len()) return from;
    var moved: Selection = if (backward)
        (if (from.anchor < from.head)
            .{ .anchor = from.head, .head = previousOf(doc, from.head) }
        else
            .{ .anchor = nextOf(doc, from.head), .head = from.head })
    else if (from.anchor < from.head)
        .{ .anchor = previousOf(doc, from.head), .head = from.head }
    else
        .{ .anchor = from.head, .head = nextOf(doc, from.head) };
    for (0..count) |_| {
        const next = wordStep(doc, moved, target, long);
        if (std.meta.eql(next, moved)) break;
        moved = next;
    }
    return moved;
}

/// One word step, as Helix's `range_to_target`: move the head over any line
/// breaks, and start the selection after them if it passed one; then move
/// it on to the next place `target` is reached. Reaching it before moving
/// starts the selection there instead.
fn wordStep(doc: *const Document, origin: Selection, target: WordTarget, long: bool) Selection {
    const backward = target == .previous_start;
    var anchor = origin.anchor;
    var head = origin.head;
    // The character the head last moved over, and the one it moves over next.
    var passed = if (backward) charAfter(doc, head) else charBefore(doc, head);
    while (if (backward) charBefore(doc, head) else charAfter(doc, head)) |c| {
        if (c != '\n') break;
        passed = c;
        head = if (backward) previousOf(doc, head) else nextOf(doc, head);
    }
    if (passed) |c| {
        if (c == '\n') anchor = head;
    }
    const head_start = head;
    while (if (backward) charBefore(doc, head) else charAfter(doc, head)) |next| {
        const reached = if (passed) |c| isTarget(target, long, c, next) else true;
        if (reached) {
            if (head != head_start) break;
            anchor = head;
        }
        passed = next;
        head = if (backward) previousOf(doc, head) else nextOf(doc, head);
    }
    return .{ .anchor = anchor, .head = head };
}

/// Whether a word motion stops between `passed` and `next`: where their
/// classes differ, before what isn't whitespace for a next start, and after
/// what isn't for an end or a previous start; a line break always counts.
fn isTarget(target: WordTarget, long: bool, passed: u21, next: u21) bool {
    const a = document.classOf(passed);
    const b = document.classOf(next);
    const boundary = a != b and !(long and isWordOrPunctuation(a) and isWordOrPunctuation(b));
    return boundary and switch (target) {
        .next_start => b == .line_break or !isSpace(b),
        .next_end, .previous_start => !isSpace(a) or b == .line_break,
    };
}

fn isSpace(class: document.CharClass) bool {
    return class == .whitespace or class == .line_break;
}

fn isWordOrPunctuation(class: document.CharClass) bool {
    return class == .word or class == .punctuation;
}

fn charAfter(doc: *const Document, offset: ByteOffset) ?u21 {
    return if (offset < doc.len()) doc.charAt(offset) catch unreachable else null;
}

fn charBefore(doc: *const Document, offset: ByteOffset) ?u21 {
    return if (offset > 0) doc.charAt(previousOf(doc, offset)) catch unreachable else null;
}

/// By start, then by end, so that which selection a cursor merges into
/// doesn't depend on the order selections had.
fn startsBefore(_: void, a: Selection, b: Selection) bool {
    const x = a.range();
    const y = b.range();
    return x.start < y.start or (x.start == y.start and x.end < y.end);
}

/// Whether `candidate` overlaps or touches an existing selection the way
/// `normalize` merges them. `items` must be sorted and non-overlapping.
fn collides(items: []const Selection, candidate: Selection) bool {
    const target = candidate.range();
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].range().start < target.start) lo = mid + 1 else hi = mid;
    }
    if (lo < items.len and merges(items[lo].range(), target)) return true;
    if (lo > 0 and merges(items[lo - 1].range(), target)) return true;
    return false;
}

fn merges(a: Range, b: Range) bool {
    const first, const second = if (a.start <= b.start) .{ a, b } else .{ b, a };
    return second.start < first.end or
        (second.start == first.end and (second.start == second.end or first.start == first.end));
}

fn nextOf(doc: *const Document, offset: ByteOffset) ByteOffset {
    return doc.nextBoundary(offset) catch unreachable;
}

fn previousOf(doc: *const Document, offset: ByteOffset) ByteOffset {
    return doc.previousBoundary(offset) catch unreachable;
}

/// Where an offset at an insertion point goes: before or after the text.
const Bias = enum { before, after };

/// Map `offset` through `change`. An offset before the change stays, and so
/// does one at the start of text it removes; one inside removed text moves
/// to the change's start, and one at or after its end shifts by the length
/// difference. At a pure insertion point, `bias` decides.
fn mapOffset(offset: ByteOffset, change: Change, bias: Bias) ByteOffset {
    if (offset < change.start) return offset;
    if (change.old_end == change.start and offset == change.start) return switch (bias) {
        .before => change.start,
        .after => change.new_end,
    };
    if (offset < change.old_end) return change.start;
    return offset - change.old_end + change.new_end;
}

/// Track a position without widening it into a selection. Text inserted
/// exactly at the position stays after it.
pub fn mapAnchor(offset: ByteOffset, changes: []const Change) ByteOffset {
    var at = offset;
    for (changes) |change| at = mapOffset(at, change, .before);
    return at;
}

/// One or more selections over one document, sorted by start, none
/// overlapping. Each is at least one character wide, except an empty
/// selection at the end of the text. Selections that overlap merge, and so do
/// selections that touch when one of them is empty; two non-empty selections
/// that touch stay apart. `add`, `map` and `move` widen empty selections
/// before merging, so this holds; a text transform that places its own
/// selections writes `items` directly, then calls `widenAndMerge`.
pub const Selections = struct {
    items: std.ArrayList(Selection),
    /// The index of the selection a view follows.
    primary: usize,

    pub fn init(gpa: Allocator, doc: *const Document, selection: Selection) Allocator.Error!Selections {
        var items: std.ArrayList(Selection) = .empty;
        try items.append(gpa, selection.minWidth1(doc));
        return .{ .items = items, .primary = 0 };
    }

    pub fn deinit(self: *Selections, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.* = undefined;
    }

    /// Reuse storage for an independent copy of the current selections.
    pub fn copyFrom(self: *Selections, gpa: Allocator, source: *const Selections) Allocator.Error!void {
        try self.items.ensureTotalCapacity(gpa, source.items.items.len);
        self.items.clearRetainingCapacity();
        self.items.appendSliceAssumeCapacity(source.items.items);
        self.primary = source.primary;
    }

    /// Add `selection` as the primary, merged with any selection it overlaps
    /// or touches by the rules above.
    pub fn add(self: *Selections, gpa: Allocator, doc: *const Document, selection: Selection) Allocator.Error!void {
        const widened = selection.minWidth1(doc);
        const start = widened.range().start;
        const at = for (self.items.items, 0..) |existing, index| {
            if (existing.range().start > start) break index;
        } else self.items.items.len;
        try self.items.insert(gpa, at, widened);
        self.primary = at;
        self.normalize();
    }

    /// Map every selection through `changes`, edits none of them made, in
    /// the order they were made, then widen and merge once. `doc` must be
    /// the edited document; no changes leave the selections as they are.
    pub fn map(self: *Selections, doc: *const Document, changes: []const Change) void {
        if (changes.len == 0) return;
        for (changes[0 .. changes.len - 1], changes[1..]) |a, b| std.debug.assert(b.version == a.version + 1);
        std.debug.assert(doc.version == changes[changes.len - 1].version);
        mapSorted(self.items.items, changes);
        self.widenAndMerge(doc);
    }

    /// Move every selection by `motion` and merge the ones that meet.
    pub fn move(self: *Selections, doc: *const Document, options: layout.Options, motion: Motion, extend: bool) void {
        for (self.items.items) |*selection| selection.* = selection.move(doc, options, motion, extend);
        // Left, right and line motions keep starts in order. A word motion
        // leaves a selection whose head is already at the end of the text,
        // or for a backward motion at its start, where it is, and can move
        // another selection past it; a move up or down stops selections from
        // different lines on the first or last line, each at its own goal
        // column. So sort.
        self.sortByStart();
        self.widenAndMerge(doc);
    }

    /// Search from each block cursor, or from the start of an already
    /// selected match so overlapping occurrences remain reachable. Since
    /// every search wraps over the same document, either the first lookup
    /// fails before any mutation, or every lookup succeeds.
    pub fn selectMatches(self: *Selections, doc: *const Document, literal: *const search.Literal, direction: search.Direction, count: usize, extend: bool) error{NoMatch}!bool {
        var wrapped = false;
        for (self.items.items) |*sel| {
            const range = sel.range();
            const exact = range.end - range.start == literal.text.len and
                (literal.find(doc, range, .forward) catch unreachable) != null;
            const from = if (exact) range.start else sel.cursor(doc);
            const result = literal.nth(doc, from, direction, count) orelse return error.NoMatch;
            wrapped = wrapped or result.wrapped;
            const match = result.range;
            if (exact and match.start == range.start) {
                sel.goal = null;
            } else if (extend) {
                // Include the far edge of the match even after wrapping
                // across the anchor, just as when moving the block cursor.
                const anchor = if (sel.head < sel.anchor) previousOf(doc, sel.anchor) else sel.anchor;
                const target = if (match.start < anchor) match.start else previousOf(doc, match.end);
                sel.* = sel.putCursor(doc, target, true);
            } else {
                sel.* = if (direction == .forward)
                    .{ .anchor = match.start, .head = match.end }
                else
                    .{ .anchor = match.end, .head = match.start };
            }
        }
        self.sortByStart();
        self.normalize();
        return wrapped;
    }

    /// Sort `items` by start, keeping the primary. A selection equal to the
    /// primary may stand in for it; equal selections merge anyway. Takes
    /// time linear in selections already sorted.
    pub fn sortByStart(self: *Selections) void {
        const items = self.items.items;
        const primary = items[self.primary];
        std.sort.pdq(Selection, items, {}, startsBefore);
        self.primary = for (items, 0..) |selection, index| {
            if (std.meta.eql(selection, primary)) break index;
        } else unreachable;
    }

    /// Widen empty selections, then merge, so the rules above hold again
    /// after `items` was written directly. `items` must be sorted by start;
    /// widening doesn't move starts.
    pub fn widenAndMerge(self: *Selections, doc: *const Document) void {
        for (self.items.items) |*selection| selection.* = selection.minWidth1(doc);
        self.normalize();
    }

    /// Add up to `count` cursors one line below or above the primary
    /// selection, as Helix's `C` and `Alt-C`. Each copies the primary's
    /// logical column and goal and becomes the primary for the next copy, so
    /// repeated commands keep advancing. Stops at the first and last lines
    /// and when a destination would meet an existing selection. Keeps the
    /// existing selections. On allocation failure, discard the unsorted
    /// additions before returning to the caller.
    pub fn addCursors(self: *Selections, gpa: Allocator, doc: *const Document, tab_width: u8, direction: layout.Direction, count: usize) Allocator.Error!void {
        const original_len = self.items.items.len;
        errdefer self.items.shrinkRetainingCapacity(original_len);
        var source = self.items.items[self.primary];
        const row = (doc.offsetToPoint(source.cursor(doc)) catch unreachable).row;
        const available = if (direction == .up) row else doc.lineCount() - 1 - row;
        for (0..@min(count, available)) |_| {
            const moved = source.moveVertically(doc, tab_width, direction, 1, false).minWidth1(doc);
            if (collides(self.items.items[0..original_len], moved) or merges(source.range(), moved.range())) break;
            try self.items.append(gpa, moved);
            source = moved;
        }
        if (self.items.items.len == original_len) return;
        self.primary = self.items.items.len - 1;
        self.sortByStart();
    }

    /// Merge runs of selections that overlap or touch. `items` must be sorted
    /// by start.
    fn normalize(self: *Selections) void {
        const items = self.items.items;
        if (std.debug.runtime_safety) {
            for (items[0 .. items.len - 1], items[1..]) |a, b| std.debug.assert(a.range().start <= b.range().start);
        }
        var out: usize = 0;
        var primary: usize = undefined;
        var first: usize = 0;
        while (first < items.len) {
            const start = items[first].range().start;
            var end = items[first].range().end;
            var next = first + 1;
            while (next < items.len) : (next += 1) {
                const r = items[next].range();
                if (!merges(.{ .start = start, .end = end }, r)) break;
                end = @max(end, r.end);
            }

            // As in Helix, a merged run points backward only when every
            // selection in it does; an empty selection counts as forward.
            const backward = for (items[first..next]) |selection| {
                if (selection.head >= selection.anchor) break false;
            } else true;
            if (self.primary >= first and self.primary < next) primary = out;
            items[out] = if (next == first + 1)
                // Alone, a selection stays as it is, its goal column too.
                items[first]
            else if (backward)
                .{ .anchor = end, .head = start }
            else
                .{ .anchor = start, .head = end };
            out += 1;
            first = next;
        }
        self.items.shrinkRetainingCapacity(out);
        self.primary = primary;
    }
};

/// Map `items`, sorted by start with none overlapping, through `changes` in
/// the order they were made, as mapping each selection through each change
/// would. Takes time linear in `items` and `changes` for every run of
/// changes made back to front, as a text transform makes them, or front to
/// back, as undoing one replays them; a change that starts a new run costs a
/// pass over `items`. Mapping keeps starts in order.
pub fn mapSorted(items: []Selection, changes: []const Change) void {
    var start: usize = 0;
    while (start < changes.len) {
        var end = start + 1;
        const backward = end == changes.len or isBackToFront(changes[start], changes[end]);
        while (end < changes.len and (if (backward)
            isBackToFront(changes[end - 1], changes[end])
        else
            isFrontToBack(changes[end - 1], changes[end]))) end += 1;
        if (backward) mapBackToFront(items, changes[start..end]) else mapFrontToBack(items, changes[start..end]);
        start = end;
    }
}

/// Whether `b`, made after `a`, lies at or before `a`'s start, so both are in
/// the same coordinates.
fn isBackToFront(a: Change, b: Change) bool {
    return b.old_end <= a.start;
}

/// Whether `b`, made after `a`, lies at or after the end of what `a` made.
fn isFrontToBack(a: Change, b: Change) bool {
    return b.start >= a.new_end;
}

fn lengthDifference(change: Change) usize {
    // Wrapping: offsets plus the sum of these differences are offsets again.
    return change.new_end -% change.old_end;
}

fn shifted(selection: Selection, by: usize) Selection {
    return .{ .anchor = selection.anchor +% by, .head = selection.head +% by };
}

/// Map through `run`, made back to front: every change is in the original
/// coordinates, and lies at or before the start of the one made before it.
/// For each selection, changes after it don't move it, and changes that
/// overlap it are mapped one by one; every change before it shifts it by its
/// length difference, except that an empty selection at the end of the
/// change just before it stays before text a pure insertion puts there, and
/// then moves on through the changes touching it from the front.
fn mapBackToFront(items: []Selection, run: []const Change) void {
    // `before` changes, from the front, lie at or before the current
    // selection's start; `shift` sums their length differences.
    var before: usize = 0;
    var shift: usize = 0;
    // Where an empty selection at the end of the last of them ends up.
    var at_end: ByteOffset = 0;
    for (items) |*selection| {
        const range = selection.range();
        while (before < run.len) : (before += 1) {
            const change = run[run.len - 1 - before];
            if (change.old_end > range.start) break;
            // Text that replaced removed text puts it after the new text,
            // past every change before. A pure insertion keeps it at the
            // start and a pure deletion moves it there, where a change
            // ending at that start takes it on.
            at_end = if (change.old_end > change.start and change.new_end > change.start)
                change.new_end +% shift
            else if (before > 0 and run[run.len - before].old_end == change.start)
                at_end
            else
                change.start +% shift;
            shift +%= lengthDifference(change);
        }
        var overlapping = before;
        while (overlapping < run.len and run[run.len - 1 - overlapping].start < range.end) overlapping += 1;
        var mapped = selection.*;
        for (run[run.len - overlapping .. run.len - before]) |change| mapped = mapped.map(change);
        selection.* = if (mapped.isEmpty() and before > 0 and run[run.len - before].old_end == mapped.head)
            .point(at_end)
        else
            shifted(mapped, shift);
    }
}

/// Map through `run`, made front to back: every change lies at or after the
/// end of what the one before it made, in the coordinates it left.
/// Changes that end before a selection shift it, changes that overlap it are
/// mapped one by one, and changes after it don't move it.
fn mapFrontToBack(items: []Selection, run: []const Change) void {
    // Changes before `next` end before the current selection; `shift` sums
    // their length differences.
    var next: usize = 0;
    var shift: usize = 0;
    for (items) |*selection| {
        var mapped = shifted(selection.*, shift);
        while (next < run.len and run[next].old_end < mapped.range().start) : (next += 1) {
            const by = lengthDifference(run[next]);
            shift +%= by;
            mapped = shifted(mapped, by);
        }
        for (run[next..]) |change| {
            if (change.start >= mapped.range().end) break;
            mapped = mapped.map(change);
        }
        selection.* = mapped;
    }
}

fn expectSelections(selections: Selections, expected: []const Selection, primary: usize) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
    try std.testing.expectEqual(primary, selections.primary);
}

const headless: layout.Options = .{ .width = 0, .tab_width = width.default_tab_width };

/// Start one selection at `start` in `doc`, apply `motion`, and compare.
fn expectMove(doc: *const Document, start: Selection, motion: Motion, extend: bool, expected: Selection) !void {
    var selections = try Selections.init(std.testing.allocator, doc, start);
    defer selections.deinit(std.testing.allocator);
    selections.move(doc, headless, motion, extend);
    try expectSelections(selections, &.{expected}, 0);
}

test "Selection maps offsets through deletions" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();
    const change = (try doc.delete(.{ .start = 3, .end = 6 })).?;

    // Before, inside, at the end of, and after the deleted bytes.
    try std.testing.expectEqual(Selection.point(2), Selection.point(2).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(4).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(6).map(change));
    try std.testing.expectEqual(Selection.point(5), Selection.point(8).map(change));
    // A selection the deletion covers becomes empty at its start.
    try std.testing.expectEqual(Selection.point(3), (Selection{ .anchor = 4, .head = 5 }).map(change));
}

test "Selection keeps text inserted at its edges outside" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();

    // "ab" at 4: an empty selection there stays before it; a selection
    // starting there shifts with it, keeping its direction.
    const at_start = (try doc.insert(4, "ab")).?;
    try std.testing.expectEqual(Selection.point(4), Selection.point(4).map(at_start));
    try std.testing.expectEqual(Selection.point(7), Selection.point(5).map(at_start));
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 9 }, (Selection{ .anchor = 4, .head = 7 }).map(at_start));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 6 }, (Selection{ .anchor = 7, .head = 4 }).map(at_start));

    // "cd" at 9, the end of [6, 9).
    const at_end = (try doc.insert(9, "cd")).?;
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 9 }, (Selection{ .anchor = 6, .head = 9 }).map(at_end));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 6 }, (Selection{ .anchor = 9, .head = 6 }).map(at_end));
}

test "Selection maps offsets through a replacement" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();
    // "345" becomes "abcde".
    const change = (try doc.replace(.{ .start = 3, .end = 6 }, "abcde")).?;

    // Before, at the start of, inside, at the end of, and after the
    // replaced bytes.
    try std.testing.expectEqual(Selection.point(2), Selection.point(2).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(3).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(4).map(change));
    try std.testing.expectEqual(Selection.point(8), Selection.point(6).map(change));
    try std.testing.expectEqual(Selection.point(10), Selection.point(8).map(change));
    // Selections ending where it starts, or starting where it ends, stay
    // outside the new text, in either direction.
    try std.testing.expectEqual(Selection{ .anchor = 1, .head = 3 }, (Selection{ .anchor = 1, .head = 3 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 1 }, (Selection{ .anchor = 3, .head = 1 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 8, .head = 11 }, (Selection{ .anchor = 6, .head = 9 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 11, .head = 8 }, (Selection{ .anchor = 9, .head = 6 }).map(change));
    // The replaced selection covers the new text.
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 8 }, (Selection{ .anchor = 3, .head = 6 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 8, .head = 3 }, (Selection{ .anchor = 6, .head = 3 }).map(change));
}

test "Selection extends keeping the anchor's character selected" {
    var doc = try Document.init("abcdef", std.testing.allocator);
    defer doc.deinit();
    const on_e: Selection = .{ .anchor = 4, .head = 5 };

    // Crossing the anchor moves it over `e`, so `de` is selected backward.
    try std.testing.expectEqual(Selection{ .anchor = 5, .head = 3 }, on_e.putCursor(&doc, 3, true));
    try std.testing.expectEqual(Selection{ .anchor = 4, .head = 6 }, on_e.putCursor(&doc, 5, true));
    // Crossing back moves the anchor back, so `ef` is selected forward.
    try std.testing.expectEqual(Selection{ .anchor = 4, .head = 6 }, (Selection{ .anchor = 5, .head = 3 }).putCursor(&doc, 5, true));
    // Without extending, the cursor leaves the anchor behind.
    try std.testing.expectEqual(Selection.point(3), on_e.putCursor(&doc, 3, false));
}

test "Selections move by characters across line breaks" {
    // Bytes: 'a' at 0, 'b' at 1, LF at 2, 'c' at 3, 'd' at 4, EOF at 5.
    var doc = try Document.init("ab\ncd", std.testing.allocator);
    defer doc.deinit();
    const on_b: Selection = .{ .anchor = 1, .head = 2 };

    // The LF is one character to step over.
    try expectMove(&doc, on_b, .{ .right = 1 }, false, .{ .anchor = 2, .head = 3 });
    try expectMove(&doc, on_b, .{ .right = 2 }, false, .{ .anchor = 3, .head = 4 });
    try expectMove(&doc, .{ .anchor = 3, .head = 4 }, .{ .left = 2 }, false, on_b);
    // Counts stop at the start, and at the end, where no character is left
    // to cover.
    try expectMove(&doc, on_b, .{ .left = 9 }, false, .{ .anchor = 0, .head = 1 });
    try expectMove(&doc, on_b, .{ .right = 9 }, false, .point(5));
    try expectMove(&doc, .point(5), .{ .left = 1 }, false, .{ .anchor = 4, .head = 5 });
    // Extending from `b` over two characters covers "b\nc".
    try expectMove(&doc, on_b, .{ .right = 2 }, true, .{ .anchor = 1, .head = 4 });
}

test "Selections move within a line" {
    // Rows: "  ab" at 0-3 with LF at 4, an empty row with LF at 5, "\tcd" at
    // 6-8 with "\r\n" at 9-10, and "   " at 11-13 without a line break.
    var doc = try Document.init("  ab\n\n\tcd\r\n   ", std.testing.allocator);
    defer doc.deinit();

    const on_b: Selection = .{ .anchor = 3, .head = 4 };
    try expectMove(&doc, on_b, .line_start, false, .{ .anchor = 0, .head = 1 });
    try expectMove(&doc, on_b, .first_non_blank, false, .{ .anchor = 2, .head = 3 });
    try expectMove(&doc, .{ .anchor = 2, .head = 3 }, .line_end, false, on_b);
    try expectMove(&doc, .{ .anchor = 2, .head = 3 }, .line_end, true, .{ .anchor = 2, .head = 4 });

    // On an empty line every motion lands on its line break.
    const on_empty: Selection = .{ .anchor = 5, .head = 6 };
    try expectMove(&doc, on_empty, .line_start, false, on_empty);
    try expectMove(&doc, on_empty, .line_end, false, on_empty);
    try expectMove(&doc, on_empty, .first_non_blank, false, on_empty);

    // `line_end` lands on the '\r', an ordinary character, and
    // `first_non_blank` skips the tab.
    const on_c: Selection = .{ .anchor = 7, .head = 8 };
    try expectMove(&doc, on_c, .line_end, false, .{ .anchor = 9, .head = 10 });
    try expectMove(&doc, on_c, .first_non_blank, false, on_c);
    try expectMove(&doc, on_c, .line_start, false, .{ .anchor = 6, .head = 7 });

    // A blank line keeps its selection on `first_non_blank`.
    try expectMove(&doc, .{ .anchor = 12, .head = 13 }, .first_non_blank, false, .{ .anchor = 12, .head = 13 });
    try expectMove(&doc, .{ .anchor = 12, .head = 13 }, .line_end, false, .{ .anchor = 13, .head = 14 });
}

test "Selections merge what a motion brings together" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abc\ndef", gpa);
    defer doc.deinit();

    // Block cursors on neighbouring characters stay apart until a motion
    // puts them on the same one.
    var cursors = try Selections.init(gpa, &doc, .point(1));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(2));
    try cursors.add(gpa, &doc, .point(5));
    try expectSelections(cursors, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 2, .head = 3 }, .{ .anchor = 5, .head = 6 } }, 2);
    cursors.move(&doc, headless, .line_start, false);
    try expectSelections(cursors, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 4, .head = 5 } }, 1);
}

test "Selections keep every selection a character wide" {
    const gpa = std.testing.allocator;

    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var at_end = try Selections.init(gpa, &empty, .point(0));
    defer at_end.deinit(gpa);
    try expectSelections(at_end, &.{.point(0)}, 0);

    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();
    var set = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer set.deinit(gpa);
    try set.add(gpa, &doc, .point(5));
    try expectSelections(set, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 5, .head = 6 } }, 1);

    // The deletion collapses the cursor onto the selection's end. It widens
    // over the next character before merging, so it stays a cursor.
    set.map(&doc, &.{(try doc.delete(.{ .start = 3, .end = 6 })).?});
    try expectSelections(set, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 4 } }, 1);

    // Deleting all the text leaves one empty selection at its end.
    set.map(&doc, &.{(try doc.delete(.{ .start = 0, .end = doc.len() })).?});
    try expectSelections(set, &.{.point(0)}, 0);
}

test "Selections merge what an edit brings together" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789abc", gpa);
    defer doc.deinit();

    // Deleting across two cursors leaves one.
    var cursors = try Selections.init(gpa, &doc, .point(2));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(5));
    cursors.map(&doc, &.{(try doc.delete(.{ .start = 1, .end = 6 })).?});
    try expectSelections(cursors, &.{.{ .anchor = 1, .head = 2 }}, 0);

    // Text inserted between selections, or where two non-empty selections
    // touch, separates them.
    var touching = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer touching.deinit(gpa);
    try touching.add(gpa, &doc, .{ .anchor = 3, .head = 5 });
    try expectSelections(touching, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 1);
    touching.map(&doc, &.{(try doc.insert(3, "xy")).?});
    try expectSelections(touching, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 5, .head = 7 } }, 1);

    // A deletion collapses a cursor onto the start of a backward selection.
    // The widened cursor points forward, so the two merge forward, and the
    // primary after them shifts down an index.
    var other = try Document.init("0123456789abc", gpa);
    defer other.deinit();
    var set = try Selections.init(gpa, &other, .point(5));
    defer set.deinit(gpa);
    try set.add(gpa, &other, .{ .anchor = 9, .head = 6 });
    try set.add(gpa, &other, .point(12));
    try expectSelections(set, &.{ .{ .anchor = 5, .head = 6 }, .{ .anchor = 9, .head = 6 }, .{ .anchor = 12, .head = 13 } }, 2);
    set.map(&other, &.{(try other.delete(.{ .start = 3, .end = 6 })).?});
    try expectSelections(set, &.{ .{ .anchor = 3, .head = 6 }, .{ .anchor = 9, .head = 10 } }, 1);
}

test "Selections merge overlapping selections when added" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();

    var overlapping = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 4 });
    defer overlapping.deinit(gpa);
    try overlapping.add(gpa, &doc, .{ .anchor = 3, .head = 6 });
    try expectSelections(overlapping, &.{.{ .anchor = 1, .head = 6 }}, 0);
    // A backward selection merging into a forward one points forward.
    try overlapping.add(gpa, &doc, .{ .anchor = 7, .head = 5 });
    try expectSelections(overlapping, &.{.{ .anchor = 1, .head = 7 }}, 0);

    // Backward selections merge backward, but a cursor added inside one
    // makes it forward.
    var backward = try Selections.init(gpa, &doc, .{ .anchor = 4, .head = 1 });
    defer backward.deinit(gpa);
    try backward.add(gpa, &doc, .{ .anchor = 6, .head = 3 });
    try expectSelections(backward, &.{.{ .anchor = 6, .head = 1 }}, 0);
    try backward.add(gpa, &doc, .point(2));
    try expectSelections(backward, &.{.{ .anchor = 1, .head = 6 }}, 0);

    // Two cursors on one character merge.
    var cursors = try Selections.init(gpa, &doc, .point(3));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(3));
    try expectSelections(cursors, &.{.{ .anchor = 3, .head = 4 }}, 0);

    // Non-empty selections that only touch stay apart, in order.
    var touching = try Selections.init(gpa, &doc, .{ .anchor = 3, .head = 5 });
    defer touching.deinit(gpa);
    try touching.add(gpa, &doc, .{ .anchor = 0, .head = 3 });
    try expectSelections(touching, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 0);
}

fn expectMoves(doc: *const Document, from: Selection, motion: Motion, expected: []const Selection) !void {
    var at = from;
    for (expected) |next| {
        at = at.move(doc, headless, motion, false);
        try std.testing.expectEqual(next, at);
    }
}

test "Selection moves by words" {
    // 'f' 0, '.' 3, 'b' 4, spaces at 7 and 8, 'b' 9, LF at 12, 'q' 13, end 16.
    var doc = try Document.init("foo.bar  baz\nqux", std.testing.allocator);
    defer doc.deinit();
    const on_f: Selection = .{ .anchor = 0, .head = 1 };

    // `w` selects up to the next word's start; a run of punctuation is a
    // word of its own, and the selection starts after a line break it
    // passes. At the end of the text it stops.
    try expectMoves(&doc, on_f, .{ .next_word_start = 1 }, &.{
        .{ .anchor = 0, .head = 3 },  .{ .anchor = 3, .head = 4 },   .{ .anchor = 4, .head = 9 },
        .{ .anchor = 9, .head = 12 }, .{ .anchor = 13, .head = 16 }, .{ .anchor = 13, .head = 16 },
    });
    // A count takes that many steps.
    try std.testing.expectEqual(Selection{ .anchor = 4, .head = 9 }, on_f.move(&doc, headless, .{ .next_word_start = 3 }, false));
    // `e` selects to a word's end, taking any whitespace before the word.
    try expectMoves(&doc, on_f, .{ .next_word_end = 1 }, &.{
        .{ .anchor = 0, .head = 3 },  .{ .anchor = 3, .head = 4 },   .{ .anchor = 4, .head = 7 },
        .{ .anchor = 7, .head = 12 }, .{ .anchor = 13, .head = 16 },
    });
    // `b` selects back to a word's start, backward, across a line break.
    try expectMoves(&doc, .{ .anchor = 13, .head = 14 }, .{ .previous_word_start = 1 }, &.{
        .{ .anchor = 12, .head = 9 }, .{ .anchor = 9, .head = 4 },
    });
    // Long words run words and punctuation together.
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 9 }, on_f.move(&doc, headless, .{ .next_long_word_start = 1 }, false));
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 7 }, on_f.move(&doc, headless, .{ .next_long_word_end = 1 }, false));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 0 }, (Selection{ .anchor = 12, .head = 9 }).move(&doc, headless, .{ .previous_long_word_start = 1 }, false));
}

test "Selection classes characters outside ASCII as word characters" {
    var cjk = try Document.init("日本語 ok", std.testing.allocator);
    defer cjk.deinit();
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 10 }, (Selection{ .anchor = 0, .head = 3 }).move(&cjk, headless, .{ .next_word_start = 1 }, false));
    // "é" is a word and "-" punctuation, so they meet at a boundary.
    var accent = try Document.init("é-x", std.testing.allocator);
    defer accent.deinit();
    try std.testing.expectEqual(Selection{ .anchor = 2, .head = 3 }, (Selection{ .anchor = 0, .head = 2 }).move(&accent, headless, .{ .next_word_start = 1 }, false));
    // CR is whitespace before the line break, not part of it.
    var crlf = try Document.init("a\r\nb", std.testing.allocator);
    defer crlf.deinit();
    try expectMoves(&crlf, .{ .anchor = 0, .head = 1 }, .{ .next_word_start = 1 }, &.{
        .{ .anchor = 0, .head = 2 }, .{ .anchor = 3, .head = 4 },
    });
}

test "Selection extends by words keeping the anchor's character" {
    var doc = try Document.init("foo.bar  baz", std.testing.allocator);
    defer doc.deinit();
    const once = (Selection{ .anchor = 0, .head = 1 }).move(&doc, headless, .{ .next_word_start = 1 }, true);
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 3 }, once);
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 4 }, once.move(&doc, headless, .{ .next_word_start = 1 }, true));
    // Extending back from "b" over "." crosses the anchor and keeps "b".
    try std.testing.expectEqual(Selection{ .anchor = 5, .head = 3 }, (Selection{ .anchor = 4, .head = 5 }).move(&doc, headless, .{ .previous_word_start = 1 }, true));
}

test "Selection selects whole lines" {
    // LFs at 2 and 5; the last line has none.
    var doc = try Document.init("ab\ncd\nef", std.testing.allocator);
    defer doc.deinit();
    const line = (Selection{ .anchor = 4, .head = 5 }).selectLines(&doc, 1);
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 6 }, line);
    // Whole lines already selected: the next line joins, until the end.
    const two = line.selectLines(&doc, 1);
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 8 }, two);
    try std.testing.expectEqual(two, two.selectLines(&doc, 1));
    // A count adds lines; a backward selection becomes forward lines.
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 6 }, (Selection{ .anchor = 0, .head = 1 }).selectLines(&doc, 2));
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 6 }, (Selection{ .anchor = 4, .head = 1 }).selectLines(&doc, 1));

    // After a final LF, the empty selection at the end stays put.
    var ending = try Document.init("a\n", std.testing.allocator);
    defer ending.deinit();
    try std.testing.expectEqual(Selection.point(2), Selection.point(2).selectLines(&ending, 1));
    var empty = try Document.init("", std.testing.allocator);
    defer empty.deinit();
    try std.testing.expectEqual(Selection.point(0), Selection.point(0).selectLines(&empty, 1));
}

test "Selections merge cursors a word motion brings together" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("foo bar", gpa);
    defer doc.deinit();
    var selections = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer selections.deinit(gpa);
    try selections.add(gpa, &doc, .{ .anchor = 1, .head = 2 });
    selections.move(&doc, headless, .{ .next_word_start = 1 }, false);
    try expectSelections(selections, &.{.{ .anchor = 0, .head = 4 }}, 0);
}

test "Selections sort what a word motion moves past a selection at the end" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("a b c", gpa);
    defer doc.deinit();
    // "a", and " b c" up to the end of the text, which a forward motion
    // leaves alone; `2w` from "a" selects "b ", past its start.
    var selections = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer selections.deinit(gpa);
    try selections.add(gpa, &doc, .{ .anchor = 1, .head = 5 });
    selections.move(&doc, headless, .{ .next_word_start = 2 }, false);
    try expectSelections(selections, &.{.{ .anchor = 1, .head = 5 }}, 0);
}

test "Selections sort by start, then by end" {
    const gpa = std.testing.allocator;
    var selections: Selections = .{ .items = .empty, .primary = 2 };
    defer selections.deinit(gpa);
    try selections.items.appendSlice(gpa, &.{ .{ .anchor = 2, .head = 14 }, .{ .anchor = 0, .head = 2 }, .point(2) });
    selections.sortByStart();
    // The cursor comes first among those starting at 2, so it merges into
    // the selection it touches the end of, whatever order they had.
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 0, .head = 2 }, .point(2), .{ .anchor = 2, .head = 14 } }, selections.items.items);
    try std.testing.expectEqual(1, selections.primary);
}

test "Selections move up and down, keeping the goal column" {
    const gpa = std.testing.allocator;
    // A tab from column 2 to 4, three wide characters, a short line, and
    // a last line without a line break: 'd' at 4, 語 at 12, the line break
    // after "hi" at 19, and '5' at 25.
    var doc = try Document.init("ab\tcd\n日本語x\nhi\n0123456789", gpa);
    defer doc.deinit();

    // From 'd', at column 5: onto 語, which covers columns 4 and 5, the
    // short line's line break, and '5'; then back the same way.
    const on_d: Selection = .{ .anchor = 4, .head = 5 };
    try expectMove(&doc, on_d, .{ .down = 1 }, false, .{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } });
    const on_break: Selection = .{ .anchor = 19, .head = 20, .goal = .{ .logical = 5 } };
    try expectMove(&doc, .{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } }, .{ .down = 1 }, false, on_break);
    try expectMove(&doc, on_break, .{ .down = 1 }, false, .{ .anchor = 25, .head = 26, .goal = .{ .logical = 5 } });
    try expectMove(&doc, .{ .anchor = 25, .head = 26, .goal = .{ .logical = 5 } }, .{ .up = 1 }, false, on_break);
    try expectMove(&doc, on_break, .{ .up = 1 }, false, .{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } });
    try expectMove(&doc, .{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } }, .{ .up = 1 }, false, .{ .anchor = 4, .head = 5, .goal = .{ .logical = 5 } });
    // A count moves that many lines, and stops at the first and last line.
    try expectMove(&doc, on_d, .{ .down = 2 }, false, on_break);
    try expectMove(&doc, on_d, .{ .down = 9 }, false, .{ .anchor = 25, .head = 26, .goal = .{ .logical = 5 } });
    try expectMove(&doc, on_d, .{ .up = 1 }, false, .{ .anchor = 4, .head = 5, .goal = .{ .logical = 5 } });

    // Another motion drops the goal: from 'i', at column 1, `j` lands on
    // '1', not on '5'.
    const on_i = on_break.move(&doc, headless, .{ .left = 1 }, false);
    try std.testing.expectEqual(Selection.point(18), on_i);
    try expectMove(&doc, .{ .anchor = 18, .head = 19 }, .{ .down = 1 }, false, .{ .anchor = 21, .head = 22, .goal = .{ .logical = 1 } });
    // Flipping keeps it.
    try std.testing.expectEqual(on_break.goal, on_break.flip().goal);
}

test "visual movement keeps independent goals across indentation, a tab and a wide character until cursors merge" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abcdefghijk\t日x\nend", gpa);
    defer doc.deinit();
    const options: layout.Options = .{ .width = 11, .tab_width = 4 };
    var cursors = try Selections.init(gpa, &doc, .point(2));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(9));

    // On the continuation the tab covers 4..8 and 日 covers 8..10.
    // Goal 2 is inside the virtual indentation; 9 is inside 日.
    cursors.move(&doc, options, .{ .visual_down = 1 }, false);
    const items = cursors.items.items;
    try std.testing.expectEqual(Selection{ .anchor = 11, .head = 12, .goal = .{ .visual = .{ .column = 2, .width = 11 } } }, items[0]);
    try std.testing.expectEqual(Selection{ .anchor = 12, .head = 15, .goal = .{ .visual = .{ .column = 9, .width = 11 } } }, items[1]);
    cursors.move(&doc, options, .{ .visual_up = 1 }, false);
    try std.testing.expectEqual(2, items[0].cursor(&doc));
    try std.testing.expectEqual(9, items[1].cursor(&doc));

    // The continuation fills the row exactly. Both land on the LF alone.
    cursors.move(&doc, options, .{ .visual_down = 2 }, false);
    try expectSelections(cursors, &.{.{ .anchor = 16, .head = 17 }}, 0);
}

test "visual movement clamps counts and leaves selections alone at document boundaries" {
    var doc = try Document.init("abc\n", std.testing.allocator);
    defer doc.deinit();
    const options: layout.Options = .{ .width = 3, .tab_width = 4 };
    const first: Selection = .{ .anchor = 0, .head = 2 };
    try std.testing.expectEqual(first, first.move(&doc, options, .{ .visual_up = 1 }, false));

    const line_break = first.move(&doc, options, .{ .visual_down = 1 }, true);
    try std.testing.expectEqual(Range{ .start = 0, .end = 4 }, line_break.range());
    try std.testing.expectEqual(line_break, line_break.move(&doc, options, .{ .visual_down = 1 }, true));
    const end = first.move(&doc, options, .{ .visual_down = std.math.maxInt(usize) }, false);
    try std.testing.expectEqual(doc.len(), end.cursor(&doc));
    try std.testing.expectEqual(end, end.move(&doc, options, .{ .visual_down = 1 }, false));
    const back = end.move(&doc, options, .{ .visual_up = 10 }, false);
    try std.testing.expectEqual(1, back.cursor(&doc));
}

test "Selections extend up and down" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abc\ndef", gpa);
    defer doc.deinit();
    // From 'e' up onto 'b': the head crosses the anchor, which moves past
    // 'e' to keep it selected. Back down, the selection is 'e' again.
    const up = (Selection{ .anchor = 5, .head = 6 }).move(&doc, headless, .{ .up = 1 }, true);
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 1, .goal = .{ .logical = 1 } }, up);
    try expectMove(&doc, up, .{ .down = 1 }, true, .{ .anchor = 6, .head = 5, .goal = .{ .logical = 1 } });

    // As in Helix, extending onto an empty last line leaves the selection
    // as it is; moving onto it puts the cursor at the end of the text.
    var ends = try Document.init("ab\n", gpa);
    defer ends.deinit();
    try expectMove(&ends, .{ .anchor = 0, .head = 1 }, .{ .down = 1 }, true, .{ .anchor = 0, .head = 1 });
    try expectMove(&ends, .{ .anchor = 0, .head = 1 }, .{ .down = 1 }, false, .{ .anchor = 3, .head = 3, .goal = .{ .logical = 0 } });
}

test "Selections forget the goal column on merging and on edits" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abcdef\nhi\nabcdef", gpa);
    defer doc.deinit();
    // Cursors on 'e' and 'f' both land on the line break after "hi" and
    // merge; the merged cursor has no goal, so `k` takes its column, 2.
    var merging = try Selections.init(gpa, &doc, .{ .anchor = 4, .head = 5 });
    defer merging.deinit(gpa);
    try merging.add(gpa, &doc, .{ .anchor = 5, .head = 6 });
    merging.move(&doc, headless, .{ .down = 1 }, false);
    try expectSelections(merging, &.{.{ .anchor = 9, .head = 10 }}, 0);
    merging.move(&doc, headless, .{ .up = 1 }, false);
    try expectSelections(merging, &.{.{ .anchor = 2, .head = 3, .goal = .{ .logical = 2 } }}, 0);

    // An edit drops the goal too: after "X" goes in at the start, `j` from
    // the line break takes its column, 2, and lands on 'c', not on 'f'.
    var editing = try Selections.init(gpa, &doc, .{ .anchor = 5, .head = 6 });
    defer editing.deinit(gpa);
    editing.move(&doc, headless, .{ .down = 1 }, false);
    try expectSelections(editing, &.{.{ .anchor = 9, .head = 10, .goal = .{ .logical = 5 } }}, 0);
    const change = (try doc.insert(0, "X")).?;
    editing.map(&doc, &.{change});
    try expectSelections(editing, &.{.{ .anchor = 10, .head = 11 }}, 0);
    editing.move(&doc, headless, .{ .down = 1 }, false);
    try expectSelections(editing, &.{.{ .anchor = 13, .head = 14, .goal = .{ .logical = 2 } }}, 0);
}

test "Selections go to a line's start by number, or to the last line" {
    const gpa = std.testing.allocator;
    // Lines start at 0, 17, 34 and 45, and an empty line follows the final
    // line break; 'x' on the third line is at 42.
    var doc = try Document.init("fn main() void {\n    const x = 1;\n    _ = x;\n}\n", gpa);
    defer doc.deinit();
    const on_x: Selection = .{ .anchor = 42, .head = 43, .goal = .{ .logical = 5 } };

    // At the line's start, not its first non-blank; the goal goes.
    try expectMove(&doc, on_x, .{ .line_number = 1 }, false, .{ .anchor = 0, .head = 1 });
    try expectMove(&doc, on_x, .{ .line_number = 3 }, false, .{ .anchor = 34, .head = 35 });
    try expectMove(&doc, on_x, .{ .line_number = 0 }, false, .{ .anchor = 0, .head = 1 });
    // Past the end, and the last line: "}", not the empty line after it.
    try expectMove(&doc, on_x, .{ .line_number = 9 }, false, .{ .anchor = 45, .head = 46 });
    try expectMove(&doc, on_x, .last_line, false, .{ .anchor = 45, .head = 46 });
    // Extending back to the first line keeps 'x' selected.
    try expectMove(&doc, on_x, .{ .line_number = 1 }, true, .{ .anchor = 43, .head = 0 });

    // Cursors on the second and third line land on the same place and merge.
    var cursors = try Selections.init(gpa, &doc, .{ .anchor = 21, .head = 22 });
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, on_x);
    cursors.move(&doc, headless, .{ .line_number = 1 }, false);
    try expectSelections(cursors, &.{.{ .anchor = 0, .head = 1 }}, 0);

    // Without a final line break the last line is a target; in an empty
    // document the cursor stays at the end of the text.
    var unterminated = try Document.init("ab\ncd", gpa);
    defer unterminated.deinit();
    try expectMove(&unterminated, .{ .anchor = 0, .head = 1 }, .last_line, false, .{ .anchor = 3, .head = 4 });
    var empty = try Document.init("", gpa);
    defer empty.deinit();
    try expectMove(&empty, .point(0), .last_line, false, .point(0));
    try expectMove(&empty, .point(0), .{ .line_number = 2 }, false, .point(0));
}

test "adding cursors restores the selection set when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn addCursors(gpa: Allocator) !void {
            var doc = try Document.init("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk", gpa);
            defer doc.deinit();
            var selections = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
            defer selections.deinit(gpa);
            const kept: Selection = .{ .anchor = 20, .head = 21 };
            try selections.add(gpa, &doc, kept);
            selections.primary = 0;
            selections.addCursors(gpa, &doc, headless.tab_width, .down, 20) catch |err| {
                try expectSelections(selections, &.{ .{ .anchor = 0, .head = 1 }, kept }, 0);
                return err;
            };
            try std.testing.expectEqual(@as(usize, 11), selections.items.items.len);
            try std.testing.expectEqual(@as(usize, 9), selections.primary);
            try std.testing.expectEqual(kept, selections.items.items[10]);
        }
    }.addCursors, .{});
}
