const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const Motion = selection.Motion;
const Transaction = @import("history.zig").Transaction;
const width = @import("width.zig");
const layout = @import("layout.zig");

// An editing command either transforms selections or transforms the text
// addressed by those selections: a `SelectionTransform` or a
// `TextTransform`.

/// Changes selections; reads the text, never changes it.
pub const SelectionTransform = union(enum) {
    move: struct { motion: Motion, extend: bool },
    /// Select the whole lines each selection touches, with `count` lines
    /// added; see `Selection.selectLines`.
    select_lines: usize,
    /// Each selection becomes a cursor on its block cursor's character.
    collapse,
    /// Each selection swaps its anchor and head.
    flip,
    /// One selection over the whole text.
    select_all,
    /// Keep only the primary selection.
    keep_primary,
    /// Remove the primary selection while another remains.
    remove_primary,
    /// Each selection points backward, so its block cursor is on its first
    /// character, where `i` types.
    face_backward,
    /// Each selection points forward and takes in the character after it,
    /// where the text has one, so its block cursor is just past its text,
    /// where `a` types.
    append,
    /// A forward selection gives back the character `append` took in: its
    /// end moves one character back.
    unappend,

    /// Only visual motions require a positive text width.
    pub fn apply(self: SelectionTransform, doc: *const Document, options: layout.Options, selections: *Selections) void {
        const items = selections.items.items;
        switch (self) {
            .move => |move| return selections.move(doc, options, move.motion, move.extend),
            // Line starts and block cursors keep the order of starts.
            .select_lines => |count| for (items) |*sel| {
                sel.* = sel.selectLines(doc, count);
            },
            .collapse => for (items) |*sel| {
                sel.* = .point(sel.cursor(doc));
            },
            .flip => for (items) |*sel| {
                sel.* = sel.flip();
            },
            .select_all => {
                items[0] = .{ .anchor = 0, .head = doc.len() };
                selections.items.shrinkRetainingCapacity(1);
                selections.primary = 0;
            },
            .keep_primary => {
                items[0] = items[selections.primary];
                selections.items.shrinkRetainingCapacity(1);
                selections.primary = 0;
                return;
            },
            .remove_primary => {
                if (items.len > 1) {
                    _ = selections.items.orderedRemove(selections.primary);
                    if (selections.primary >= selections.items.items.len) selections.primary = selections.items.items.len - 1;
                }
                return;
            },
            // These keep every start; `append` can make neighbours overlap,
            // and they merge.
            .face_backward => for (items) |*sel| {
                const range = sel.range();
                sel.* = .{ .anchor = range.end, .head = range.start };
            },
            .append => for (items) |*sel| {
                const range = sel.range();
                // Selections hold code-point boundaries.
                sel.* = .{ .anchor = range.start, .head = doc.nextBoundary(range.end) catch unreachable };
            },
            .unappend => for (items) |*sel| {
                if (sel.head > sel.anchor) sel.head = doc.previousBoundary(sel.head) catch unreachable;
            },
        }
        selections.widenAndMerge(doc);
    }
};

/// Insert-mode deletions can overlap: two cursors may lie in the same
/// word or on the same line. Merge those cuts before changing their text.
pub const Erase = enum {
    word_back,
    word_forward,
    character_forward,
    line_start,

    fn range(self: Erase, doc: *const Document, cursor: ByteOffset) Range {
        const target = switch (self) {
            .word_back => doc.wordBoundary(cursor, false),
            .word_forward => doc.wordBoundary(cursor, true),
            .character_forward => doc.nextBoundary(cursor) catch unreachable,
            .line_start => (doc.lineAt(cursor) catch unreachable).start,
        };
        return .{ .start = @min(cursor, target), .end = @max(cursor, target) };
    }

    pub fn apply(self: Erase, gpa: Allocator, doc: *Document, selections: *Selections, tx: *Transaction) !void {
        const first = tx.changes.items.len;
        defer selections.map(doc, tx.changes.items[first..]);
        var left = selections.items.items;
        while (left.len > 0) {
            const last = left.len - 1;
            var cut = self.range(doc, left[last].cursor(doc));
            if (cut.start == cut.end) {
                left = left[0..last];
                continue;
            }
            var start = last;
            while (start > 0) {
                const cursor = left[start - 1].cursor(doc);
                if (self != .word_forward and self != .character_forward and cursor < cut.start) break;
                const other = self.range(doc, cursor);
                if (other.end < cut.start or other.end == other.start) break;
                cut.start = other.start;
                start -= 1;
            }
            try tx.replace(gpa, doc, cut, "");
            // Collapse affected cursors at the cut, in original coordinates.
            // The deferred mapping also covers partially successful edits.
            @memset(left[start..], Selection.point(cut.start));
            left = left[0..start];
        }
    }
};

/// At every selection, replaces the text `address` gives with that
/// selection's text from `text`, then places the selections by `placement`.
pub const TextTransform = struct {
    address: Address,
    text: Text,
    placement: Placement = .keep,
    /// How the replacement text is typed. `bracket` pairs brackets at block
    /// cursors: openers may insert a matching closer and closers may step
    /// over one. `newline` steers a split between an adjacent pair to the
    /// second line break of an expansion. `literal` types the text as it is.
    typing: enum { literal, bracket, newline } = .literal,

    /// The text each selection's address gets: valid UTF-8, where empty
    /// deletes.
    pub const Text = union(enum) {
        /// The same text at every selection.
        one: []const u8,
        /// Selection i, in order, gets value i; selections past the last
        /// value get the last. Holds at least one value.
        each: []const []const u8,

        fn at(self: Text, index: usize) []const u8 {
            return switch (self) {
                .one => |text| text,
                .each => |values| values[@min(index, values.len - 1)],
            };
        }

        fn validate(self: Text) error{ EmptyText, InvalidUtf8 }!void {
            switch (self) {
                .one => |text| if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8,
                .each => |values| {
                    if (values.len == 0) return error.EmptyText;
                    for (values) |value| {
                        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
                    }
                },
            }
        }

        fn longest(self: Text) usize {
            return switch (self) {
                .one => |text| text.len,
                .each => |values| longest: {
                    var max: usize = 0;
                    for (values) |value| max = @max(max, value.len);
                    break :longest max;
                },
            };
        }
    };

    /// The text a selection addresses.
    pub const Address = enum {
        /// The selection's own text.
        selection,
        /// The empty range at the selection's start.
        start,
        /// The character before the selection's start; empty at the start
        /// of the text.
        character_before,
        /// The empty range at the selection's end.
        end,
        /// The empty range at the start of the selection's first line.
        line_start,
        /// The empty range at the start of the line after the selection's
        /// last line. After a last line without a line break, that is the
        /// end of the text, and the first selection there gets a line break
        /// before its text, so what follows starts a line.
        next_line,
        /// The empty range at the selection's block cursor: before its last
        /// character when it points forward, else at its start.
        cursor,
        /// The character before the selection's block cursor; empty at the
        /// start of the text.
        character_before_cursor,

        /// The range for `sel` in `doc`, whose text before `limit` is as it
        /// was when `sel` was valid; `apply` passes the start of the range
        /// it edited last. The range ends at or before `limit`.
        fn of(self: Address, doc: *const Document, sel: Selection, limit: ByteOffset) Range {
            const range = sel.range();
            // Selections hold code-point boundaries.
            const at: ByteOffset = switch (self) {
                .selection => return range,
                .start => range.start,
                .character_before => return .{ .start = doc.previousBoundary(range.start) catch unreachable, .end = range.start },
                .end => range.end,
                // Past `limit`, a selection later on its line edited at the
                // line's start, which is then `limit`.
                .line_start => (doc.lineAt(@min(range.start, limit)) catch unreachable).start,
                // The line break may lie past `limit`, in edited text; the
                // range is then a selection later on the line's, `limit`.
                .next_line => @min(nextLineStart(doc, lastOf(doc, sel)), limit),
                .cursor => cursorBefore(doc, sel, limit),
                .character_before_cursor => {
                    const block = cursorBefore(doc, sel, limit);
                    return .{ .start = doc.previousBoundary(block) catch unreachable, .end = block };
                },
            };
            return .{ .start = at, .end = at };
        }

        /// `sel`'s block cursor, in `doc` whose text before `limit` is as
        /// it was. Past `limit`, the next selection, a block cursor right
        /// after `sel`, edited the character before its own cursor, which
        /// was `sel`'s last character; it then started at `sel`'s cursor,
        /// which is `limit`.
        fn cursorBefore(doc: *const Document, sel: Selection, limit: ByteOffset) ByteOffset {
            if (sel.head > sel.anchor and sel.head > limit) return limit;
            return sel.cursor(doc);
        }
    };

    /// Where each selection goes once the edits are made.
    pub const Placement = enum {
        /// Each selection keeps its own text: offsets at or after the end
        /// of its replaced text shift, other offsets at or before its start
        /// stay, and offsets inside it move to the end of the new text, so
        /// text that replaced part of a selection is in it. Other
        /// selections' edits move it as `Selection.map` does.
        keep,
        /// Each selection becomes its new text, pointing the way it
        /// pointed. Other selections' edits lie at or before that text and
        /// shift it.
        select_inserted,
        /// Each selection becomes the last Unicode scalar of its new text,
        /// pointing the way it pointed, or a point at the insertion when
        /// that text is empty. Other selections' edits lie at or before
        /// that scalar and shift it.
        select_last,
    };

    /// Delete every selection's text.
    pub const delete: TextTransform = .{ .address = .selection, .text = .{ .one = "" } };
    /// Delete the character before every selection's start.
    pub const delete_backward: TextTransform = .{ .address = .character_before, .text = .{ .one = "" } };
    /// Delete the character before every block cursor, as backspace does in
    /// insert mode. Between matching brackets it deletes both.
    pub const backspace: TextTransform = .{ .address = .character_before_cursor, .text = .{ .one = "" }, .typing = .bracket };

    /// Type `text` before every selection.
    pub fn insert(text: []const u8) TextTransform {
        return .{ .address = .start, .text = .{ .one = text } };
    }

    /// Type `text` at every block cursor, as insert mode does.
    pub fn typeAtCursor(text: []const u8) TextTransform {
        return .{ .address = .cursor, .text = .{ .one = text } };
    }

    /// Type bracket `c` at every block cursor: an opener pairs before the
    /// end of the text, whitespace or a closing bracket, and a closer steps
    /// over itself under the cursor. Null for other characters.
    pub fn typeBracket(c: u21) ?TextTransform {
        const candidate = bracketText(c) orelse return null;
        return .{ .address = .cursor, .text = .{ .one = candidate }, .typing = .bracket };
    }

    /// The most bytes applying to `count` selections can add, or null when
    /// that overflows.
    pub fn growthBound(self: TextTransform, count: usize) ?usize {
        // `next_line` may add a line break.
        const each = std.math.add(usize, self.text.longest(), @intFromBool(self.address == .next_line)) catch return null;
        return std.math.mul(usize, each, count) catch null;
    }

    /// Edit at every selection in `selections`, from the last to the first,
    /// through `tx`. An edit only shifts text after it, so each address can
    /// use its selection's offsets as they were; the addresses must not
    /// overlap. Then every selection is placed by `placement`, and
    /// selections widen and merge as `Selections` requires. If an edit
    /// fails, the edits before it stay: `tx` lists them, every selection is
    /// placed for them, and the error is returned.
    pub fn apply(self: TextTransform, gpa: Allocator, doc: *Document, selections: *Selections, tx: *Transaction) !void {
        try self.text.validate();
        const items = selections.items.items;
        const first = tx.changes.items.len;
        const line_break: LineBreak = .of(doc, self.address);

        // Selections from `next` on are placed, less `shift`, the wrapping
        // sum of the length differences of the edits so far. The edits made
        // after a selection's own lie before it and only shift it, so adding
        // the final sum places it. Selections whose addresses are one empty
        // range, as `next_line` gives selections on one line, are the
        // exception: inserts made later there go before their text, but
        // need not move them. They stay as placed while the run lasts and
        // are settled when it ends. The selections before `next` are as they
        // were: every edit so far lies at or after their addresses, which
        // therefore still hold. Time is linear in selections and edits.
        var next = items.len;
        var shift: usize = 0;
        var run: ?Run = null;
        defer {
            if (run) |r| self.settle(r, items, next, shift);
            for (items[next..]) |*sel| sel.* = .{ .anchor = sel.anchor +% shift, .head = sel.head +% shift };
            // A selection the edits didn't reach follows them all, as
            // anyone else's selection would.
            selection.mapSorted(items[0..next], tx.changes.items[first..]);
            // Selections can change order: new text placed at a line's
            // start comes before a selection on that line the edits didn't
            // reach, and a selection whose text a neighbour deleted can end
            // before that neighbour's new text. Sorting takes linear time
            // when they didn't.
            selections.sortByStart();
            selections.widenAndMerge(doc);
        }
        var limit: ByteOffset = std.math.maxInt(ByteOffset);
        var removed_at_limit: ?u8 = null;
        while (next > 0) {
            const index = next - 1;
            const own = items[index];
            var range = self.address.of(doc, own, limit);
            var text = self.text.at(index);
            const target: ?ByteOffset = switch (self.typing) {
                .literal => null,
                .bracket => pairAt(doc, &range, &text, limit, &removed_at_limit),
                // A split starts with LF. A second LF follows the inner indent.
                .newline => if (std.mem.indexOfScalarPos(u8, text, 1, '\n')) |at| range.start + at else null,
            };
            std.debug.assert(range.end <= limit);
            limit = range.start;
            if (run) |r| if (range.start != r.at or range.end != r.at) {
                self.settle(r, items, next, shift);
                run = null;
            };

            const broken = line_break.before(doc, items, index, range);
            var joined: ?[]u8 = null;
            defer if (joined) |bytes| gpa.free(bytes);
            const inserted = if (broken) inserted: {
                const bytes = try gpa.alloc(u8, text.len + 1);
                bytes[0] = '\n';
                @memcpy(bytes[1..], text);
                joined = bytes;
                break :inserted bytes;
            } else text;

            const made = tx.changes.items.len;
            const skipping = target != null and range.start == range.end and inserted.len == 0;
            if (!skipping) {
                tx.replace(gpa, doc, range, inserted) catch |err| switch (err) {
                    error.InvalidUtf8, error.InvalidRange => unreachable,
                    else => |e| return e,
                };
            }
            const placed = switch (self.placement) {
                .keep => placed: {
                    // Of the edits made before, the ones that start in the
                    // selection move it; they are the last ones made.
                    var placed = own;
                    var earlier = made;
                    while (earlier > first and tx.changes.items[earlier - 1].start < own.range().end) earlier -= 1;
                    for (tx.changes.items[earlier..made]) |change| placed = placed.map(change);
                    if (tx.changes.items.len > made) placed = .{
                        .anchor = keep(placed.anchor, range, inserted.len),
                        .head = keep(placed.head, range, inserted.len),
                    };
                    if (target) |at| {
                        // A skip may land on the next append selection's
                        // anchor. Give that character to this cursor without
                        // merging away the other, still distinct, cursor.
                        if (skipping and next < items.len) {
                            const right = &items[next];
                            if (right.anchor +% shift == at and right.head +% shift > at) {
                                const end = doc.nextBoundary(at) catch unreachable;
                                if (right.head +% shift > end) right.anchor = end -% shift;
                            }
                        }
                        // Keep a backward selection's far end or an append
                        // selection's start. Widen a collapsed pair backward
                        // so merging at the cut doesn't flip the cursor.
                        if (own.head < own.anchor and placed.anchor > at) {
                            placed.head = at;
                        } else if (own.head < own.anchor and self.address == .character_before_cursor) {
                            placed = .{ .anchor = doc.nextBoundary(at) catch unreachable, .head = at };
                        } else if (placed.anchor < range.start and at < doc.len()) {
                            placed.head = doc.nextBoundary(at) catch unreachable;
                        } else {
                            placed = .point(at);
                        }
                    }
                    // Outside a run, a placed selection starts at or after
                    // where every later edit ends: `range.start`, or for an
                    // address inside the selection, the selection's start.
                    // It maps past text inserted at its start; an empty one
                    // lies past it unless no text is inserted. So later
                    // edits only shift it, but for a later run's inserts,
                    // which the run settles.
                    std.debug.assert(range.start == range.end or !placed.isEmpty() or placed.head > range.start or inserted.len == 0);
                    break :placed placed;
                },
                .select_inserted => insertedSelection(own, range.start + @intFromBool(broken), text.len),
                .select_last => lastScalarSelection(own, doc, range.start + @intFromBool(broken), text.len),
            };
            const before_edit = shift;
            for (tx.changes.items[made..]) |change| shift +%= change.new_end -% change.old_end;
            // Bracket keys and newline splits steer their cursors, so they
            // never join a run of insertions at a shared line boundary.
            if (self.typing == .literal and range.start == range.end) {
                if (run == null) run = .{ .at = range.start, .high = index, .shift = before_edit };
                if (broken) run.?.broken = index;
                items[index] = placed;
            } else {
                items[index] = .{ .anchor = placed.anchor -% shift, .head = placed.head -% shift };
            }
            next -= 1;
        }
    }

    /// Settle `run`'s selections, `items[low .. run.high + 1]`, placed but
    /// not shifted, now that `shift` sums the edits so far. Each moves past
    /// what the run's earlier selections inserted at its range, as
    /// `placement` says, then is stored less `shift`.
    fn settle(self: TextTransform, run: Run, items: []Selection, low: usize, shift: usize) void {
        // What the run's selections before this one inserted.
        var before: usize = 0;
        for (items[low .. run.high + 1], low..) |*sel, index| {
            const moved: Selection = switch (self.placement) {
                .keep => sel.map(insertion(run.at, before)),
                .select_inserted, .select_last => .{ .anchor = sel.anchor + before, .head = sel.head + before },
            };
            sel.* = .{ .anchor = moved.anchor -% shift, .head = moved.head -% shift };
            before += self.text.at(index).len + @intFromBool(run.broken == index);
        }
        std.debug.assert(before == shift -% run.shift);
        // Selections placed before the run that start at or before its
        // offset move as mapping through its inserts moves them, which a
        // shift doesn't: a `next_line` run can lie inside the selection
        // after it, which starts on the line before the run, and with text
        // per selection, cursors whose text neighbours deleted can end at a
        // `character_before` run at the start of the text. They are the
        // selections right after the run; the next one that starts past
        // the run and every one after it lie past it. New text lies at or
        // past the run, which shifts it.
        if (self.placement == .keep) for (items[run.high + 1 ..]) |*sel| {
            const placed: Selection = .{ .anchor = sel.anchor +% run.shift, .head = sel.head +% run.shift };
            if (placed.range().start > run.at) break;
            const moved = placed.map(insertion(run.at, before));
            sel.* = .{ .anchor = moved.anchor -% shift, .head = moved.head -% shift };
        };
    }
};

fn bracketText(c: u21) ?[]const u8 {
    return switch (c) {
        '(' => "()",
        '[' => "[]",
        '{' => "{}",
        ')' => ")",
        ']' => "]",
        '}' => "}",
        else => null,
    };
}

/// Whether the bytes immediately before and at `at` are a matching pair,
/// `(` with `)`, `[` with `]`, or `{` with `}`. Reads ASCII bytes only, so
/// it is safe at the start and end of the text and inside UTF-8 sequences.
pub fn betweenPair(doc: *const Document, at: usize) bool {
    if (at == 0 or at >= doc.len()) return false;
    const brackets = bracketText(doc.rope.byteAt(at - 1)) orelse return false;
    return brackets.len == 2 and doc.rope.byteAt(at) == brackets[1];
}

/// Resolve a bracket key against the untouched text before `limit`. Return
/// a cursor position only when ordinary typing placement would be wrong.
fn pairAt(doc: *const Document, range: *Range, text: *[]const u8, limit: ByteOffset, removed_at_limit: *?u8) ?ByteOffset {
    const at = range.end;
    // Keep the first original byte of each replacement for the cursor
    // to the left, even when different cursors type different text.
    const neighbour = removed_at_limit.*;
    const removed = if (range.start < at) doc.rope.byteAt(range.start) else null;
    removed_at_limit.* = removed;
    if (text.*.len == 0) {
        const first = removed orelse return null;
        // The neighbour needs the first byte, but a pair straddles the
        // end of the cut. Reuse the byte for single-byte Backspace.
        const left = if (at - range.start == 1) first else doc.rope.byteAt(at - 1);
        const brackets = bracketText(left) orelse return null;
        if (brackets.len != 2) return null;
        // At `limit` the neighbour already removed our block character.
        // Match the original closer, but don't delete its replacement.
        if (at == limit) return if (neighbour == brackets[1]) range.start else null;
        if (at == doc.len() or doc.rope.byteAt(at) != brackets[1]) return null;
        range.end += 1;
        return range.start;
    }
    if (text.*.len == 1) {
        if (at == doc.len() or doc.rope.byteAt(at) != text.*[0]) return null;
        text.* = "";
        return at + 1;
    }
    if (at == doc.len()) return at + 1;
    const next = doc.rope.byteAt(at);
    if (std.ascii.isWhitespace(next) or next == ')' or next == ']' or next == '}') return at + 1;
    text.* = text.*[0..1];
    return null;
}

/// Inserting `len` bytes at `at`, for mapping, which reads only a change's
/// offsets.
fn insertion(at: ByteOffset, len: usize) document.Change {
    return .{
        .start = at,
        .old_end = at,
        .new_end = at + len,
        .start_point = .{ .row = 0, .column = 0 },
        .old_end_point = .{ .row = 0, .column = 0 },
        .new_end_point = .{ .row = 0, .column = 0 },
        .version = 0,
    };
}

/// Selections whose addresses are the same empty range, `at`, from index
/// `high` down to the one being edited: placed in the order of their edits,
/// from `high` down, after edits summing to `shift`.
const Run = struct {
    at: ByteOffset,
    high: usize,
    shift: usize,
    /// The selection that got a line break before its text.
    broken: ?usize = null,
};

/// Whether a transform adds a line break before the text of the first
/// selection whose `next_line` is the end of a text without a final line
/// break, and where that text's last line starts.
const LineBreak = union(enum) {
    none,
    /// The text's end, and its last line's start.
    at: struct { end: ByteOffset, last_line: ByteOffset },

    fn of(doc: *const Document, address: TextTransform.Address) LineBreak {
        const end = doc.len();
        if (address != .next_line or end == 0 or doc.rope.byteAt(end - 1) == '\n') return .none;
        return .{ .at = .{ .end = end, .last_line = (doc.lineAt(end) catch unreachable).start } };
    }

    /// Whether selection `index` of `items` gets the line break: its range
    /// is at the text's end and no selection before it is on the last line.
    /// The text before `range.start` must be as it was.
    fn before(self: LineBreak, doc: *const Document, items: []const Selection, index: usize, range: Range) bool {
        const at = switch (self) {
            .none => return false,
            .at => |at| at,
        };
        return range.start == at.end and (index == 0 or lastOf(doc, items[index - 1]) < at.last_line);
    }
};

/// Where `offset` goes when `range` of its own selection's text was
/// replaced by `len` bytes.
fn keep(offset: ByteOffset, range: Range, len: usize) ByteOffset {
    if (offset >= range.end) return offset - range.end + range.start + len;
    if (offset <= range.start) return offset;
    return range.start + len;
}

/// The `len` bytes at `start`, pointing the way `own` pointed.
fn insertedSelection(own: Selection, start: ByteOffset, len: usize) Selection {
    if (own.head < own.anchor) return .{ .anchor = start + len, .head = start };
    return .{ .anchor = start, .head = start + len };
}

/// The last Unicode scalar of the `len` bytes at `start`, pointing the way
/// `own` pointed; a point at `start` when there are none.
fn lastScalarSelection(own: Selection, doc: *const Document, start: ByteOffset, len: usize) Selection {
    if (len == 0) return .point(start);
    const end = start + len;
    const last = doc.previousBoundary(end) catch unreachable;
    return insertedSelection(own, last, end - last);
}

/// The offset of the selection's last character, or of its start when it
/// is empty.
fn lastOf(doc: *const Document, sel: Selection) ByteOffset {
    const range = sel.range();
    if (range.start == range.end) return range.start;
    return doc.previousBoundary(range.end) catch unreachable;
}

/// The start of the line after the one holding `offset`, or the end of the
/// text on the last line.
fn nextLineStart(doc: *const Document, offset: ByteOffset) ByteOffset {
    const line = doc.lineAt(offset) catch unreachable;
    return if (line.end < doc.len()) line.end + 1 else doc.len();
}

fn expectText(doc: *const Document, expected: []const u8) !void {
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectSelections(selections: Selections, expected: []const Selection, primary: usize) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
    try std.testing.expectEqual(primary, selections.primary);
}

test "delete removes every selection's text" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 7, .head = 5 });
    try own.add(gpa, &doc, .point(10));
    // Another user's cursors on '2', '4' and '8'.
    var other = try Selections.init(gpa, &doc, .{ .anchor = 2, .head = 3 });
    defer other.deinit(gpa);
    try other.add(gpa, &doc, .{ .anchor = 4, .head = 5 });
    try other.add(gpa, &doc, .{ .anchor = 8, .head = 9 });

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try TextTransform.delete.apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);

    try expectText(&doc, "034789");
    // Back to front; the empty selection at the end deletes nothing.
    try std.testing.expectEqual(2, tx.changes.items.len);
    try std.testing.expectEqual(Range{ .start = 5, .end = 7 }, Range{ .start = tx.changes.items[0].start, .end = tx.changes.items[0].old_end });
    try std.testing.expectEqual(Range{ .start = 1, .end = 3 }, Range{ .start = tx.changes.items[1].start, .end = tx.changes.items[1].old_end });
    try std.testing.expectEqualStrings("5612", tx.text.items);
    // Each selection is a cursor on the character after its text.
    try expectSelections(own, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 3, .head = 4 }, .point(6) }, 2);
    // The other cursors stay on '4' and '8'; the one on deleted '2' moves to
    // the next character, '3'.
    try expectSelections(other, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 2, .head = 3 }, .{ .anchor = 4, .head = 5 } }, 2);
}

test "insert types before every selection" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 6, .head = 4 });
    try own.add(gpa, &doc, .point(10));
    // Another user's cursor on '3', right before where 'x' goes in.
    var other = try Selections.init(gpa, &doc, .{ .anchor = 3, .head = 4 });
    defer other.deinit(gpa);

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try TextTransform.insert("x").apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);
    try expectText(&doc, "0x123x456789x");
    try expectSelections(own, &.{ .{ .anchor = 2, .head = 4 }, .{ .anchor = 8, .head = 6 }, .point(13) }, 2);
    try expectSelections(other, &.{.{ .anchor = 4, .head = 5 }}, 0);

    // The next keystroke lands after the last, at the end of the text too.
    tx.clear();
    try TextTransform.insert("y").apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "0xy123xy456789xy");
    try expectSelections(own, &.{ .{ .anchor = 3, .head = 5 }, .{ .anchor = 10, .head = 8 }, .point(16) }, 2);

    // Invalid or empty text changes nothing.
    tx.clear();
    try std.testing.expectError(error.InvalidUtf8, TextTransform.insert("\xff").apply(gpa, &doc, &own, &tx));
    try std.testing.expectError(error.InvalidUtf8, (TextTransform{ .address = .start, .text = .{ .each = &.{ "a", "\xff" } } }).apply(gpa, &doc, &own, &tx));
    try std.testing.expectError(error.EmptyText, (TextTransform{ .address = .start, .text = .{ .each = &.{} } }).apply(gpa, &doc, &own, &tx));
    try TextTransform.insert("").apply(gpa, &doc, &own, &tx);
    try std.testing.expectEqual(0, tx.changes.items.len);
    try std.testing.expectEqual(6, doc.version);
}

test "delete_backward removes the character before every selection" {
    const gpa = std.testing.allocator;
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    // The cursor at the start deletes nothing. The cursor on 'd' deletes
    // 'c', which the cursor on 'c' was on, so the two merge on 'd'.
    var doc = try Document.init("abcdef", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 2, .head = 3 });
    try own.add(gpa, &doc, .{ .anchor = 3, .head = 4 });
    try TextTransform.delete_backward.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "adef");
    try std.testing.expectEqual(2, tx.changes.items.len);
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 1, .head = 2 } }, 1);

    // The cursor on 'd' deletes the last character of "bc", which keeps
    // the rest, 'b'; deleting 'a' before it then moves both left.
    tx.clear();
    var word = try Document.init("abcdef", gpa);
    defer word.deinit();
    var neighbours = try Selections.init(gpa, &word, .{ .anchor = 1, .head = 3 });
    defer neighbours.deinit(gpa);
    try neighbours.add(gpa, &word, .{ .anchor = 3, .head = 4 });
    try TextTransform.delete_backward.apply(gpa, &word, &neighbours, &tx);
    try expectText(&word, "bdef");
    try expectSelections(neighbours, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 1, .head = 2 } }, 1);

    // When only the last edit could be made, the selection it didn't reach
    // still loses the character it deleted.
    tx.clear();
    var full = try Document.init("abcdef", gpa);
    defer full.deinit();
    full.version = std.math.maxInt(u64) - 1;
    var cut_short = try Selections.init(gpa, &full, .{ .anchor = 1, .head = 3 });
    defer cut_short.deinit(gpa);
    try cut_short.add(gpa, &full, .{ .anchor = 3, .head = 4 });
    try std.testing.expectError(error.VersionOverflow, TextTransform.delete_backward.apply(gpa, &full, &cut_short, &tx));
    try expectText(&full, "abdef");
    try std.testing.expectEqual(1, tx.changes.items.len);
    try expectSelections(cut_short, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 2, .head = 3 } }, 1);

    // At the end of the text the empty selection stays at the end.
    tx.clear();
    var tail = try Document.init("ab", gpa);
    defer tail.deinit();
    var at_end = try Selections.init(gpa, &tail, .point(2));
    defer at_end.deinit(gpa);
    try TextTransform.delete_backward.apply(gpa, &tail, &at_end, &tx);
    try expectText(&tail, "a");
    try expectSelections(at_end, &.{.point(1)}, 0);

    // An empty document has nothing to delete.
    tx.clear();
    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var none = try Selections.init(gpa, &empty, .point(0));
    defer none.deinit(gpa);
    try TextTransform.delete_backward.apply(gpa, &empty, &none, &tx);
    try std.testing.expectEqual(0, tx.changes.items.len);
    try std.testing.expectEqual(0, empty.version);
}

test "typing and backspace act at every block cursor" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abcdef", gpa);
    defer doc.deinit();
    // "bc" forward, its cursor on 'c'; 'e' backward, its cursor on 'e'; and
    // the end of the text.
    var own = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 5, .head = 4 });
    try own.add(gpa, &doc, .point(6));
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    // The forward selection takes in what goes in before its cursor.
    try TextTransform.typeAtCursor("x").apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "abxcdxefx");
    try expectSelections(own, &.{ .{ .anchor = 1, .head = 4 }, .{ .anchor = 7, .head = 6 }, .point(9) }, 2);
    try TextTransform.backspace.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "abcdef");
    try expectSelections(own, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 5, .head = 4 }, .point(6) }, 2);

    // The cursor on 'c' deletes "é", the last character of "aé" before it,
    // which then deletes the 'a' before its cursor, now on the deleted "é".
    var word = try Document.init("aéc", gpa);
    defer word.deinit();
    var neighbours = try Selections.init(gpa, &word, .{ .anchor = 0, .head = 3 });
    defer neighbours.deinit(gpa);
    try neighbours.add(gpa, &word, .{ .anchor = 3, .head = 4 });
    tx.clear();
    try TextTransform.backspace.apply(gpa, &word, &neighbours, &tx);
    try expectText(&word, "c");
    try expectSelections(neighbours, &.{.{ .anchor = 0, .head = 1 }}, 0);
}

const headless: layout.Options = .{ .width = 0, .tab_width = width.default_tab_width };

test "selections face backward, take in the next character and give it back" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab cd", gpa);
    defer doc.deinit();
    var sels = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 2 });
    defer sels.deinit(gpa);
    try sels.add(gpa, &doc, .{ .anchor = 4, .head = 3 });

    (SelectionTransform{ .face_backward = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 2, .head = 0 }, .{ .anchor = 4, .head = 3 } }, 1);
    // Forward, one character on: touching selections stay apart, and
    // overlapping ones merge.
    (SelectionTransform{ .append = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 1);
    (SelectionTransform{ .append = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 5 }}, 0);
    // At the end of the text there is no character to take in.
    (SelectionTransform{ .append = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 5 }}, 0);
    (SelectionTransform{ .unappend = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 4 }}, 0);
    // A backward selection gives nothing back.
    (SelectionTransform{ .face_backward = {} }).apply(&doc, headless, &sels);
    (SelectionTransform{ .unappend = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{.{ .anchor = 4, .head = 0 }}, 0);
}

test "replacing a selection's text selects the new text" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("one two three", gpa);
    defer doc.deinit();
    // "one" forward, and "two " backward touching a cursor on the 't' of
    // "three".
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 8, .head = 9 });
    try own.add(gpa, &doc, .{ .anchor = 8, .head = 4 });
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 8, .head = 4 }, .{ .anchor = 8, .head = 9 } }, 1);
    // Another user's cursors on the 'o' of "one", the 'w' and the 'h'.
    var other = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer other.deinit(gpa);
    try other.add(gpa, &doc, .{ .anchor = 5, .head = 6 });
    try other.add(gpa, &doc, .{ .anchor = 9, .head = 10 });
    // Another user's selections that were "one" and that ended where "two "
    // ended.
    var ending = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer ending.deinit(gpa);
    try ending.add(gpa, &doc, .{ .anchor = 6, .head = 8 });

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try (TextTransform{ .address = .selection, .text = .{ .one = "12345" } }).apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);
    ending.map(&doc, tx.changes.items);
    try expectText(&doc, "12345 1234512345hree");

    // Each covers its new text, keeps its direction, and stays apart from
    // the one it touches.
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 5 }, .{ .anchor = 11, .head = 6 }, .{ .anchor = 11, .head = 16 } }, 1);
    // The cursors on replaced characters move to the start of what replaced
    // them; the one on 'h' stays on it.
    try expectSelections(other, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 6, .head = 7 }, .{ .anchor = 16, .head = 17 } }, 2);
    // An end at the end of replaced text goes to the end of what replaced
    // it, so both now end after the new text.
    try expectSelections(ending, &.{ .{ .anchor = 0, .head = 5 }, .{ .anchor = 6, .head = 11 } }, 1);
}

test "insert keeps what it typed when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn typeEverywhere(alloc: Allocator) !void {
            // Cursors on 'A' to 'D', and another user's on 'a' to 'd' right
            // after them. The long text splits rope leaves as it goes in.
            const at = [_]usize{ 100, 900, 1700, 2500 };
            var text: [3000]u8 = @splat('.');
            for (at, "ABCD", "abcd") |offset, own_mark, other_mark| {
                text[offset] = own_mark;
                text[offset + 1] = other_mark;
            }
            var doc = try Document.init(&text, alloc);
            defer doc.deinit();
            var own = try Selections.init(alloc, &doc, .point(at[0]));
            defer own.deinit(alloc);
            var other = try Selections.init(alloc, &doc, .point(at[0] + 1));
            defer other.deinit(alloc);
            for (at[1..]) |offset| {
                try own.add(alloc, &doc, .point(offset));
                try other.add(alloc, &doc, .point(offset + 1));
            }
            var tx: Transaction = .{};
            defer tx.deinit(alloc);

            const typed: [600]u8 = @splat('x');
            const result = TextTransform.insert(&typed).apply(alloc, &doc, &own, &tx);
            other.map(&doc, tx.changes.items);

            // `tx` lists every edit made, and they went in before the
            // last selections. Both sets stay on their characters.
            try std.testing.expectEqual(@as(u64, tx.changes.items.len), doc.version);
            try std.testing.expectEqual(text.len + tx.changes.items.len * typed.len, doc.len());
            try std.testing.expectEqual(at.len, own.items.items.len);
            try std.testing.expectEqual(at.len, other.items.items.len);
            for (own.items.items, other.items.items, "ABCD", "abcd", 0..) |mine, theirs, own_mark, other_mark, index| {
                try std.testing.expectEqual(own_mark, doc.rope.byteAt(mine.range().start));
                try std.testing.expectEqual(other_mark, doc.rope.byteAt(theirs.range().start));
                const typed_here = index >= at.len - tx.changes.items.len;
                try std.testing.expectEqual(typed_here, doc.rope.byteAt(mine.range().start - 1) == 'x');
            }
            return result;
        }
    }.typeEverywhere, .{});
}

/// `apply` as first written, which maps every placed selection through
/// every later edit and so takes time quadratic in selections. Tests check
/// `apply` against it.
fn applyReference(self: TextTransform, gpa: Allocator, doc: *Document, selections: *Selections, tx: *Transaction) !void {
    try self.text.validate();
    const items = selections.items.items;
    const first = tx.changes.items.len;
    // Every address from the text as it was. Not from `gpa`, whose
    // allocations must match `apply`'s.
    const ranges = try std.testing.allocator.alloc(Range, items.len);
    defer std.testing.allocator.free(ranges);
    for (items, ranges) |sel, *range| range.* = self.address.of(doc, sel, std.math.maxInt(ByteOffset));
    // The first selection at the end of a text without a final line break.
    const end = doc.len();
    const broken_index: ?usize = if (self.address == .next_line and end > 0 and doc.rope.byteAt(end - 1) != '\n')
        for (ranges, 0..) |range, index| {
            if (range.start == end) break index;
        } else null
    else
        null;

    var next = items.len;
    defer {
        for (items[0..next]) |*sel| {
            for (tx.changes.items[first..]) |change| sel.* = sel.map(change);
        }
        selections.sortByStart();
        selections.widenAndMerge(doc);
    }
    while (next > 0) {
        const index = next - 1;
        const own = items[index];
        const range = ranges[index];
        const text = self.text.at(index);
        const broken = broken_index == index;
        const inserted = if (broken) try std.mem.concat(gpa, u8, &.{ "\n", text }) else text;
        defer if (broken) gpa.free(inserted);

        const made = tx.changes.items.len;
        tx.replace(gpa, doc, range, inserted) catch |err| switch (err) {
            error.InvalidUtf8, error.InvalidRange => unreachable,
            else => |e| return e,
        };
        const placed = switch (self.placement) {
            .keep => placed: {
                var placed = own;
                for (tx.changes.items[first..made]) |change| placed = placed.map(change);
                if (tx.changes.items.len > made) placed = .{
                    .anchor = keep(placed.anchor, range, inserted.len),
                    .head = keep(placed.head, range, inserted.len),
                };
                break :placed placed;
            },
            .select_inserted => insertedSelection(own, range.start + @intFromBool(broken), text.len),
            .select_last => lastScalarSelection(own, doc, range.start + @intFromBool(broken), text.len),
        };
        for (items[next..]) |*sel| {
            for (tx.changes.items[made..]) |change| sel.* = switch (self.placement) {
                .keep => sel.map(change),
                // New text lies at or after every later edit's end.
                .select_inserted, .select_last => sel: {
                    std.debug.assert(@min(sel.anchor, sel.head) >= change.old_end);
                    break :sel .{
                        .anchor = sel.anchor - change.old_end + change.new_end,
                        .head = sel.head - change.old_end + change.new_end,
                    };
                },
            };
        }
        items[index] = placed;
        next -= 1;
    }
}

/// Mapping every selection through every change, which `mapSorted` must
/// agree with.
fn mapReference(items: []Selection, changes: []const document.Change) void {
    for (items) |*sel| {
        for (changes) |change| sel.* = sel.map(change);
    }
}

/// Code-point boundaries of `doc`'s text, its end included.
fn boundaries(gpa: Allocator, doc: *const Document) !std.ArrayList(ByteOffset) {
    var list: std.ArrayList(ByteOffset) = .empty;
    errdefer list.deinit(gpa);
    var offset: ByteOffset = 0;
    try list.append(gpa, 0);
    while (offset < doc.len()) {
        offset = try doc.nextBoundary(offset);
        try list.append(gpa, offset);
    }
    return list;
}

/// Random selections over a document whose code-point boundaries are
/// `bounds`: some anywhere, some a run of touching one-character
/// selections, in either direction.
fn randomSelections(gpa: Allocator, random: std.Random, doc: *const Document, bounds: []const ByteOffset) !Selections {
    const pick = struct {
        fn of(r: std.Random, b: []const ByteOffset) ByteOffset {
            return b[r.uintLessThan(usize, b.len)];
        }
    }.of;
    var sels = try Selections.init(gpa, doc, .{ .anchor = pick(random, bounds), .head = pick(random, bounds) });
    errdefer sels.deinit(gpa);
    for (0..random.uintLessThan(usize, 4)) |_| {
        try sels.add(gpa, doc, .{ .anchor = pick(random, bounds), .head = pick(random, bounds) });
    }
    if (bounds.len > 1 and random.boolean()) {
        const from = random.uintLessThan(usize, bounds.len - 1);
        const to = from + 1 + random.uintLessThan(usize, bounds.len - 1 - from);
        const backward = random.boolean();
        for (from..to) |index| {
            const a = bounds[index];
            const b = bounds[index + 1];
            try sels.add(gpa, doc, if (backward) .{ .anchor = b, .head = a } else .{ .anchor = a, .head = b });
        }
    }
    return sels;
}

fn cloneSelections(gpa: Allocator, sels: *const Selections) !Selections {
    return .{ .items = try sels.items.clone(gpa), .primary = sels.primary };
}

/// Map copies of `sels` through `changes` with `mapSorted` and with the
/// reference, and fail unless both agree, before and after merging.
fn expectMapsAlike(gpa: Allocator, doc: *const Document, sels: *Selections, changes: []const document.Change) !void {
    var reference = try cloneSelections(gpa, sels);
    defer reference.deinit(gpa);
    selection.mapSorted(sels.items.items, changes);
    mapReference(reference.items.items, changes);
    try std.testing.expectEqualSlices(Selection, reference.items.items, sels.items.items);
    sels.widenAndMerge(doc);
}

fn expectSameText(a: *const Document, b: *const Document) !void {
    const gpa = std.testing.allocator;
    const left = try a.slice(.{ .start = 0, .end = a.len() }, gpa);
    defer gpa.free(left);
    const right = try b.slice(.{ .start = 0, .end = b.len() }, gpa);
    defer gpa.free(right);
    try std.testing.expectEqualStrings(right, left);
}

/// Apply `text_transform` to `text` at `sels`, which must be sorted and
/// apart, with `apply` and with the reference, failing both at allocation
/// `fail_index` when given, and fail unless both agree.
fn expectApplyAgrees(text: []const u8, sels: []const Selection, primary: usize, text_transform: TextTransform, fail_index: ?usize) !void {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
    var ref_failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
    var doc = try Document.init(text, failing.allocator());
    defer doc.deinit();
    var ref_doc = try Document.init(text, ref_failing.allocator());
    defer ref_doc.deinit();
    var own: Selections = .{ .items = .empty, .primary = primary };
    defer own.deinit(gpa);
    try own.items.appendSlice(gpa, sels);
    var ref_own = try cloneSelections(gpa, &own);
    defer ref_own.deinit(gpa);

    if (fail_index) |index| {
        failing.fail_index = failing.alloc_index + index;
        ref_failing.fail_index = ref_failing.alloc_index + index;
    }
    var tx: Transaction = .{};
    defer tx.deinit(failing.allocator());
    var ref_tx: Transaction = .{};
    defer ref_tx.deinit(ref_failing.allocator());
    const result = text_transform.apply(failing.allocator(), &doc, &own, &tx);
    const ref_result = applyReference(text_transform, ref_failing.allocator(), &ref_doc, &ref_own, &ref_tx);
    try std.testing.expectEqual(ref_result, result);
    try expectSameText(&doc, &ref_doc);
    try std.testing.expectEqualSlices(document.Change, ref_tx.changes.items, tx.changes.items);
    try std.testing.expectEqualSlices(Selection, ref_own.items.items, own.items.items);
    try std.testing.expectEqual(ref_own.primary, own.primary);
}

test "apply agrees with the reference where selections share an address" {
    // Cursors on one line, whose next line is a run of inserts after them.
    try expectApplyAgrees("babb😀a", &.{
        .{ .anchor = 2, .head = 3 },
        .{ .anchor = 3, .head = 4 },
        .{ .anchor = 4, .head = 8 },
        .{ .anchor = 8, .head = 9 },
    }, 0, .{ .address = .next_line, .text = .{ .one = "L\n" } }, null);
    // A selection starting on the line before such a run holds the run.
    try expectApplyAgrees("aéab😀ab😀\na\n", &.{
        .{ .anchor = 3, .head = 0 },
        .{ .anchor = 4, .head = 3 },
        .{ .anchor = 5, .head = 17 },
    }, 0, .{ .address = .next_line, .text = .{ .one = "YZ" } }, null);
    // Cursors whose characters neighbours deleted end at an insert at the
    // start of the text, and stay before it.
    try expectApplyAgrees("\n\nb😀😀é😀b\n", &.{
        .{ .anchor = 0, .head = 1 },
        .{ .anchor = 1, .head = 2 },
        .{ .anchor = 2, .head = 3 },
        .{ .anchor = 3, .head = 7 },
        .{ .anchor = 7, .head = 19 },
    }, 3, .{ .address = .character_before, .text = .{ .each = &.{ "é", "" } } }, null);
    // New text at a line's start comes before a selection the edits didn't
    // reach on that line.
    try expectApplyAgrees("é😀\naab\na", &.{
        .{ .anchor = 2, .head = 6 },
        .{ .anchor = 6, .head = 7 },
        .{ .anchor = 7, .head = 12 },
    }, 0, .{ .address = .line_start, .text = .{ .one = "L\n" }, .placement = .select_inserted }, 2);
    // A cursor's text replaces the last character of the selection before
    // it, whose own cursor was on that character.
    try expectApplyAgrees("aé😀c", &.{
        .{ .anchor = 0, .head = 7 },
        .{ .anchor = 7, .head = 8 },
    }, 1, .{ .address = .character_before_cursor, .text = .{ .each = &.{ "XY", "Z" } } }, null);
}

test "apply and mapping agree with mapping through every edit" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xf1e);
    const random = prng.random();
    const pieces = [_][]const u8{ "a", "b", "é", "\n", "😀" };
    const texts = [_][]const u8{ "", "X", "YZ", "é", "L\n" };
    for (0..4000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..random.uintLessThan(usize, 12)) |_| try text.appendSlice(gpa, pieces[random.uintLessThan(usize, pieces.len)]);

        // Both documents fail at the same allocation, if any; resizing in
        // place always fails, so both allocate alike.
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        var ref_failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        var doc = try Document.init(text.items, failing.allocator());
        defer doc.deinit();
        var ref_doc = try Document.init(text.items, ref_failing.allocator());
        defer ref_doc.deinit();
        var bounds = try boundaries(gpa, &doc);
        defer bounds.deinit(gpa);

        var own = try randomSelections(gpa, random, &doc, bounds.items);
        defer own.deinit(gpa);
        var ref_own = try cloneSelections(gpa, &own);
        defer ref_own.deinit(gpa);
        var other = try randomSelections(gpa, random, &doc, bounds.items);
        defer other.deinit(gpa);

        var tx: Transaction = .{};
        defer tx.deinit(failing.allocator());
        var ref_tx: Transaction = .{};
        defer ref_tx.deinit(ref_failing.allocator());
        // Mapped through both transforms' edits in one call.
        var both = try cloneSelections(gpa, &other);
        defer both.deinit(gpa);

        // Two text transforms, the first sometimes failing partway.
        for (0..2) |round| {
            var values: [3][]const u8 = undefined;
            for (&values) |*value| value.* = texts[random.uintLessThan(usize, texts.len)];
            const text_transform: TextTransform = .{
                .address = random.enumValue(TextTransform.Address),
                .text = if (random.boolean()) .{ .one = values[0] } else .{ .each = values[0 .. 1 + random.uintLessThan(usize, values.len)] },
                .placement = random.enumValue(TextTransform.Placement),
            };
            if (round == 0 and random.uintLessThan(usize, 4) == 0) {
                const fail_after = random.uintLessThan(usize, 6);
                failing.fail_index = failing.alloc_index + fail_after;
                ref_failing.fail_index = ref_failing.alloc_index + fail_after;
            }
            const made = tx.changes.items.len;
            const result = text_transform.apply(failing.allocator(), &doc, &own, &tx);
            const ref_result = applyReference(text_transform, ref_failing.allocator(), &ref_doc, &ref_own, &ref_tx);
            failing.fail_index = std.math.maxInt(usize);
            ref_failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(ref_result, result);
            try expectSameText(&doc, &ref_doc);
            try std.testing.expectEqualSlices(document.Change, ref_tx.changes.items, tx.changes.items);
            try std.testing.expectEqualSlices(Selection, ref_own.items.items, own.items.items);
            try std.testing.expectEqual(ref_own.primary, own.primary);

            try expectMapsAlike(gpa, &doc, &other, tx.changes.items[made..]);
        }
        try expectMapsAlike(gpa, &doc, &both, tx.changes.items);

        // Undo the edits, newest first, then redo them, then undo them
        // again: runs made front to back and back to front, one call each
        // and all in one call.
        var history = try cloneSelections(gpa, &other);
        defer history.deinit(gpa);
        var replayed: Transaction = .{};
        defer replayed.deinit(gpa);
        try tx.undo(gpa, &doc, &replayed);
        try expectMapsAlike(gpa, &doc, &other, replayed.changes.items);
        const undone = replayed.changes.items.len;
        try tx.redo(gpa, &doc, &replayed);
        try expectMapsAlike(gpa, &doc, &other, replayed.changes.items[undone..]);
        const redone = replayed.changes.items.len;
        try tx.undo(gpa, &doc, &replayed);
        try expectMapsAlike(gpa, &doc, &other, replayed.changes.items[redone..]);
        try expectMapsAlike(gpa, &doc, &history, replayed.changes.items);
    }
}

test "selection transforms collapse, flip and select lines" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab\ncd\nef", gpa);
    defer doc.deinit();
    var sels = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 2 });
    defer sels.deinit(gpa);
    try sels.add(gpa, &doc, .{ .anchor = 7, .head = 4 });

    // Each becomes a cursor on its block cursor's character.
    (SelectionTransform{ .collapse = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 4, .head = 5 } }, 1);
    (SelectionTransform{ .flip = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 2, .head = 1 }, .{ .anchor = 5, .head = 4 } }, 1);
    // Whole lines, forward; touching lines stay apart until they overlap.
    (SelectionTransform{ .select_lines = 1 }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 6 } }, 1);
    (SelectionTransform{ .select_lines = 1 }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 8 }}, 0);
}

test "selecting everything leaves one selection" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab\ncd", gpa);
    defer doc.deinit();
    var sels = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 2 });
    defer sels.deinit(gpa);
    try sels.add(gpa, &doc, .{ .anchor = 4, .head = 3 });
    (SelectionTransform{ .select_all = {} }).apply(&doc, headless, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 5 }}, 0);

    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var at_end = try Selections.init(gpa, &empty, .point(0));
    defer at_end.deinit(gpa);
    (SelectionTransform{ .select_all = {} }).apply(&empty, headless, &at_end);
    try expectSelections(at_end, &.{.point(0)}, 0);
}

test "select_last selects the last scalar of inserted text" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("aé😀b", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 7, .head = 1 });
    defer own.deinit(gpa);
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    const change: TextTransform = .{ .address = .selection, .text = .{ .one = "x😀" }, .placement = .select_last };
    try change.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "ax😀b");
    try expectSelections(own, &.{.{ .anchor = 6, .head = 2 }}, 0);
}

test "an empty bracket value at EOF leaves that cursor after the other edits" {
    const gpa = std.testing.allocator;
    var doc = try Document.init(" a", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .point(0));
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .point(doc.len()));
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    var edit = TextTransform.typeBracket('(').?;
    edit.text = .{ .each = &.{ "()", "" } };
    try edit.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "() a");
    try expectSelections(own, &.{ .{ .anchor = 1, .head = 2 }, .point(4) }, 1);
}

test "a bracket deletion checks the last byte of a selection, not its first" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("(x)", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 2 });
    defer own.deinit(gpa);
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    var edit = TextTransform.backspace;
    edit.address = .selection;
    try edit.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, ")");
}

test "backspace matches a closer replaced by the next cursor" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("a() ", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 4, .head = 3 });
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    var edit = TextTransform.backspace;
    edit.text = .{ .each = &.{ "", "()" } };
    try edit.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "a() ");
    try std.testing.expectEqual(2, own.items.items.len);
    try std.testing.expectEqual(1, own.items.items[0].cursor(&doc));
}

test "backspace at adjacent cursors does not double-delete a pair" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("())", gpa);
    defer doc.deinit();
    // Cursors on the two closing brackets; the right one deletes the first
    // ')'. The left one's closer was already deleted, so it must delete only
    // the '(' it sees before itself.
    var sels = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 2 });
    defer sels.deinit(gpa);
    try sels.add(gpa, &doc, .{ .anchor = 2, .head = 3 });
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try TextTransform.backspace.apply(gpa, &doc, &sels, &tx);
    try expectText(&doc, ")");
    try std.testing.expectEqual(2, tx.changes.items.len);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 1 }}, 0);
}

test "backspace keeps a backward selection backward after deleting a pair" {
    const gpa = std.testing.allocator;
    // The cursor on 'a' deletes either 'x' or the closer itself.
    for ([_][]const u8{ "()xabc", "()abc" }) |text| {
        var doc = try Document.init(text, gpa);
        defer doc.deinit();
        var own = try Selections.init(gpa, &doc, .{ .anchor = 2, .head = 1 });
        defer own.deinit(gpa);
        try own.add(gpa, &doc, .{ .anchor = text.len, .head = text.len - 3 });
        var tx: Transaction = .{};
        defer tx.deinit(gpa);

        try TextTransform.backspace.apply(gpa, &doc, &own, &tx);
        try expectText(&doc, "abc");
        try expectSelections(own, &.{.{ .anchor = 3, .head = 0 }}, 0);
        tx.clear();
        try TextTransform.typeAtCursor("X").apply(gpa, &doc, &own, &tx);
        try expectText(&doc, "Xabc");
    }
}

test "backspace does not steer a cursor over a non-pair deleted by its neighbour" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abcde", gpa);
    defer doc.deinit();
    // "abc" forward, its cursor on 'c', and "de" backward, its cursor on
    // 'd': the right selection deletes 'c', the left deletes 'b'.
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 5, .head = 3 });
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    try TextTransform.backspace.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "ade");
    // 'c' did not complete a pair with 'b', so the left selection keeps its
    // cursor on 'a' and stays apart from the backward selection on "de".
    try expectSelections(own, &.{
        .{ .anchor = 0, .head = 1 },
        .{ .anchor = 3, .head = 1 },
    }, 1);
}
