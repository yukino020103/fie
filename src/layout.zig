const std = @import("std");
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const columns = @import("width.zig");

pub const Options = struct {
    /// Text columns available after the gutter.
    width: usize,
    tab_width: u8,

    /// Only replace a character if it cannot fit even at column zero.
    /// The replacement occupies one column, not the original character's width.
    pub fn displayChar(self: Options, c: u21) u21 {
        if (self.width >= @max(2, self.tab_width)) return c;
        return if (columns.after(0, c, self.tab_width) > self.width) '\u{fffd}' else c;
    }
};

pub const VisualRow = struct {
    /// Absolute byte offsets in the document, excluding the line break.
    range: Range,
    /// Virtual columns before the first source character.
    indent: usize,
    /// Occupied columns, including the indent.
    width: usize,
    continuation: bool,
    /// Only the last row includes the cursor position at LF or EOF.
    last: bool,
};

pub const VisualPosition = struct {
    /// Zero-based visual row within the document line.
    row: usize,
    /// Display columns before the character, including virtual indentation.
    column: usize,
};

/// Locate a code-point boundary in `line`, including its end. The line must
/// come from `doc.lineAt` and the text area must have positive width.
pub fn position(doc: *const Document, line: Range, offset: ByteOffset, options: Options) VisualPosition {
    std.debug.assert(options.width > 0 and line.start <= offset and offset <= line.end);
    var rows = LineLayout.init(doc, line, options);
    var index: usize = 0;
    while (!rows.done) : (index += 1) {
        switch (rows.scan(offset)) {
            .column => |col| return .{ .row = index, .column = col },
            .row => |row| if (row.last) {
                std.debug.assert(offset == line.end);
                return .{ .row = index, .column = row.width };
            },
        }
    }
    unreachable;
}

/// Resolve a visual column using the same document and options that produced
/// `row`. Virtual indentation belongs to the first character with width.
/// Past the text, stay on this row: its last visible character, or LF/EOF
/// if this is the final row.
pub fn offsetAtColumn(doc: *const Document, row: VisualRow, column: usize, options: Options) ByteOffset {
    if (row.last and column >= row.width) return row.range.end;
    var chars = displayChars(doc, row, options);
    var last = row.range.end;
    while (chars.next()) |ch| {
        if (ch.width == 0) continue;
        if (column < ch.column + ch.width) return ch.offset;
        last = ch.offset;
    }
    return last;
}

pub const DisplayChar = struct {
    offset: ByteOffset,
    codepoint: u21,
    column: usize,
    width: usize,
    /// Borrowed UTF-8 when contiguous; empty for a split or replaced scalar.
    bytes: []const u8,
};

/// Visit the source characters of a visual row at their display columns.
/// The line break or EOF is at `row.width` on the last row only.
pub fn displayChars(doc: *const Document, row: VisualRow, options: Options) DisplayChars {
    return .{
        .chars = .{ .doc = doc, .at = row.range.start },
        .end = row.range.end,
        .column = row.indent,
        .options = options,
    };
}

pub const DisplayChars = struct {
    chars: Characters,
    end: ByteOffset,
    column: usize,
    options: Options,

    pub fn next(self: *DisplayChars) ?DisplayChar {
        if (self.chars.at == self.end) return null;
        const offset = self.chars.at;
        const ch = self.chars.peek();
        const cp = self.options.displayChar(ch.codepoint);
        const bytes = if (cp == ch.codepoint and ch.len <= self.chars.chunk.len)
            self.chars.chunk[0..ch.len]
        else
            "";
        const col = self.column;
        self.column = columns.after(col, cp, self.options.tab_width);
        self.chars.advance(ch);
        return .{ .offset = offset, .codepoint = cp, .column = col, .width = self.column - col, .bytes = bytes };
    }
};

/// Peek before advancing so a character that doesn't fit starts the next row.
const Characters = struct {
    doc: *const Document,
    at: ByteOffset,
    chunk: []const u8 = "",

    const Character = struct { codepoint: u21, len: usize };

    fn peek(self: *Characters) Character {
        if (self.chunk.len == 0) self.chunk = self.doc.rope.chunkAt(self.at);
        const len = std.unicode.utf8ByteSequenceLength(self.chunk[0]) catch unreachable;
        const c = if (len <= self.chunk.len)
            std.unicode.utf8Decode(self.chunk[0..len]) catch unreachable
        else
            // Only a code point split between leaves needs a copy.
            self.doc.charAt(self.at) catch unreachable;
        return .{ .codepoint = c, .len = len };
    }

    fn advance(self: *Characters, ch: Character) void {
        self.at += ch.len;
        self.chunk = self.chunk[@min(ch.len, self.chunk.len)..];
    }
};

/// Soft wrap one line, borrowing the document until the next edit.
pub const LineLayout = struct {
    chars: Characters,
    options: Options,
    end: ByteOffset,
    hanging: usize,
    continuation: bool = false,
    done: bool,

    /// `line` is a range from `doc.lineAt`. A zero-width area has no rows.
    pub fn init(doc: *const Document, line: Range, options: Options) LineLayout {
        std.debug.assert(options.tab_width > 0);
        return .{
            .chars = .{ .doc = doc, .at = line.start },
            .options = options,
            .end = line.end,
            .hanging = @min(options.tab_width, options.width / 2),
            .done = options.width == 0,
        };
    }

    /// A full last row leaves the line break or EOF for an empty continuation.
    pub fn next(self: *LineLayout) ?VisualRow {
        if (self.done) return null;
        return self.scan(null).row;
    }

    const Scan = union(enum) { row: VisualRow, column: usize };

    /// A position lookup can stop as soon as the target fits, without
    /// scanning the rest of the row or measuring the prefix a second time.
    fn scan(self: *LineLayout, target: ?ByteOffset) Scan {
        const start = self.chars.at;
        const limit = self.options.width;
        const tab = self.options.tab_width;
        var indent = if (self.continuation) self.hanging else 0;
        var col = indent;
        // If leading whitespace itself wraps, we have already reached the cap.
        var leading = !self.continuation;
        while (self.chars.at < self.end) {
            const ch = self.chars.peek();
            var after = columns.after(col, self.options.displayChar(ch.codepoint), tab);
            if (after > limit) {
                if (col > indent) break;
                // Give a wide character room before consuming any text columns.
                indent -= after - limit;
                col = indent;
                after = limit;
            }
            // Test only after wrapping: the next row owns a boundary character.
            if (target == self.chars.at) return .{ .column = col };
            col = after;
            if (leading) {
                leading = ch.codepoint == ' ' or ch.codepoint == '\t';
                if (leading) self.hanging = @min(col + tab, limit / 2);
            }
            self.chars.advance(ch);
        }
        self.done = self.chars.at == self.end and col < limit;
        const row: VisualRow = .{
            .range = .{ .start = start, .end = self.chars.at },
            .indent = indent,
            .width = col,
            .continuation = self.continuation,
            .last = self.done,
        };
        self.continuation = true;
        return .{ .row = row };
    }
};

/// One visual row and the zero-based document line it belongs to.
pub const DocumentRow = struct {
    line: usize,
    visual: VisualRow,
};

/// Only the far boundary of an adjacent line needs a rope lookup: the
/// near one is across the LF from the line we just visited.
fn lineStart(doc: *const Document, number: usize) ByteOffset {
    return doc.rope.pointToOffset(.{ .row = number, .column = 0 });
}

fn lineEnd(doc: *const Document, number: usize) ByteOffset {
    return if (number + 1 == doc.lineCount()) doc.len() else lineStart(doc, number + 1) - 1;
}

/// Iterate from the visual row containing `anchor` through the end of the
/// document. As with LineLayout, an edit invalidates the iterator.
pub const Rows = struct {
    anchor: ByteOffset,
    line: usize,
    layout: LineLayout,

    /// `anchor` must be a code-point boundary, possibly EOF.
    pub fn init(doc: *const Document, anchor: ByteOffset, options: Options) Rows {
        const point = doc.offsetToPoint(anchor) catch unreachable;
        return .{
            .anchor = anchor,
            .line = point.row,
            .layout = LineLayout.init(doc, .{
                .start = anchor - point.column,
                .end = lineEnd(doc, point.row),
            }, options),
        };
    }

    pub fn next(self: *Rows) ?DocumentRow {
        const options = self.layout.options;
        if (options.width == 0) return null;
        while (true) {
            while (self.layout.next()) |row| {
                // Only a final row owns the position at its end.
                if (self.anchor < row.range.end or row.last)
                    return .{ .line = self.line, .visual = row };
            }
            const doc = self.layout.chars.doc;
            if (self.layout.end == doc.len()) return null;
            // The character scan stopped at the LF. Reuse the rest of
            // its leaf for the next line, but never scan a second leaf
            // looking for the far boundary of a long line.
            const start = self.layout.end + 1;
            const rest = self.layout.chars.chunk;
            const chunk = if (rest.len > 1) rest[1..] else doc.rope.chunkAt(start);
            self.line += 1;
            const end = if (std.mem.findScalar(u8, chunk, '\n')) |i| start + i else lineEnd(doc, self.line);
            self.layout = LineLayout.init(doc, .{ .start = start, .end = end }, options);
            self.layout.chars.chunk = chunk;
        }
    }
};

pub const Direction = enum { up, down };

/// Move from the row containing `anchor`, stopping at the first or last
/// visual row. Requires a positive text width and a code-point boundary.
pub fn moveRows(doc: *const Document, anchor: ByteOffset, direction: Direction, count: usize, options: Options) DocumentRow {
    std.debug.assert(options.width > 0);
    var rows = Rows.init(doc, anchor, options);
    if (direction == .down or count == 0) {
        var result = rows.next().?;
        for (0..count) |_| result = rows.next() orelse break;
        return result;
    }

    // Count rows before the anchor. Moving past the start of a line costs
    // one more step and lands on the preceding line's final visual row.
    var remaining = count;
    var number = rows.line;
    var line: Range = .{ .start = rows.layout.chars.at, .end = rows.layout.end };
    var index = position(doc, line, anchor, options).row;
    while (remaining > index and number > 0) {
        remaining -= index + 1;
        number -= 1;
        line.end = line.start - 1;
        line.start = lineStart(doc, number);
        var previous = LineLayout.init(doc, line, options);
        index = 0;
        while (previous.next()) |row| : (index += 1) {
            if (row.last) {
                if (remaining == 0) return .{ .line = number, .visual = row };
                break;
            }
        }
    }

    // Only the destination line needs a second pass, regardless of count.
    var target = LineLayout.init(doc, line, options);
    for (0..index -| remaining) |_| _ = target.next();
    return .{ .line = number, .visual = target.next().? };
}

const ExpectedRow = struct {
    end: ByteOffset,
    indent: usize = 0,
    width: usize,
};

fn expectRows(doc: *const Document, offset: ByteOffset, options: Options, expected: []const ExpectedRow) !void {
    const line = try doc.lineAt(offset);
    var rows = LineLayout.init(doc, line, options);
    var start = line.start;
    for (expected, 0..) |want, i| {
        const row = rows.next() orelse return error.MissingRow;
        try std.testing.expectEqual(VisualRow{
            .range = .{ .start = start, .end = want.end },
            .indent = want.indent,
            .width = want.width,
            .continuation = i != 0,
            .last = i + 1 == expected.len,
        }, row);
        start = want.end;
    }
    try std.testing.expect(rows.next() == null);
    if (options.width != 0) try std.testing.expectEqual(line.end, start);
}

test "line ranges exclude LF, including empty lines and the empty last line" {
    var doc = try Document.init("\nabc\n", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 8, .tab_width = 4 };
    try expectRows(&doc, 0, options, &.{.{ .end = 0, .width = 0 }});
    try expectRows(&doc, 2, options, &.{.{ .end = 4, .width = 3 }});
    try expectRows(&doc, 5, options, &.{.{ .end = 5, .width = 0 }});
    try expectRows(&doc, 1, .{ .width = 0, .tab_width = 4 }, &.{});
}

test "a full row keeps its combining mark and leaves a position for LF or EOF" {
    var doc = try Document.init("abe\u{0301}\nabcde", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 3, .tab_width = 4 };
    try expectRows(&doc, 0, options, &.{
        .{ .end = 5, .width = 3 },
        .{ .end = 5, .indent = 1, .width = 1 },
    });
    try expectRows(&doc, 6, options, &.{
        .{ .end = 9, .width = 3 },
        .{ .end = 11, .indent = 1, .width = 3 },
        .{ .end = 11, .indent = 1, .width = 1 },
    });
}

test "tab stops follow the visual row, including its hanging indent" {
    var doc = try Document.init("abcdefghijk\tX", std.testing.allocator);
    defer doc.deinit();
    // The tab advances from 5 to 8, not from logical column 11 to 12.
    try expectRows(&doc, 0, .{ .width = 10, .tab_width = 4 }, &.{
        .{ .end = 10, .width = 10 },
        .{ .end = 13, .indent = 4, .width = 9 },
    });
    try expectRows(&doc, 0, .{ .width = 16, .tab_width = 4 }, &.{.{ .end = 13, .width = 13 }});
    try std.testing.expectEqual(0, doc.version);
}

test "hanging indent measures leading tabs and spaces and stops at half the width" {
    var doc = try Document.init("\t abcdefghijklmnop", std.testing.allocator);
    defer doc.deinit();
    try expectRows(&doc, 0, .{ .width = 20, .tab_width = 4 }, &.{
        .{ .end = 17, .width = 20 },
        .{ .end = 18, .indent = 9, .width = 10 },
    });
    try expectRows(&doc, 0, .{ .width = 10, .tab_width = 4 }, &.{
        .{ .end = 7, .width = 10 },
        .{ .end = 12, .indent = 5, .width = 10 },
        .{ .end = 17, .indent = 5, .width = 10 },
        .{ .end = 18, .indent = 5, .width = 6 },
    });
}

test "wrap before a wide character and reduce the indent only where needed" {
    var doc = try Document.init("a日b", std.testing.allocator);
    defer doc.deinit();
    try expectRows(&doc, 0, .{ .width = 2, .tab_width = 4 }, &.{
        .{ .end = 1, .width = 1 },
        .{ .end = 4, .width = 2 },
        .{ .end = 5, .indent = 1, .width = 2 },
        .{ .end = 5, .indent = 1, .width = 1 },
    });
}

test "oversized characters take one marker column but keep all source bytes" {
    var doc = try Document.init("日\tx", std.testing.allocator);
    defer doc.deinit();
    const narrow: Options = .{ .width = 1, .tab_width = 4 };
    try std.testing.expectEqual(@as(u21, '�'), narrow.displayChar('日'));
    try expectRows(&doc, 0, narrow, &.{
        .{ .end = 3, .width = 1 },
        .{ .end = 4, .width = 1 },
        .{ .end = 5, .width = 1 },
        .{ .end = 5, .width = 0 },
    });
    const wider: Options = .{ .width = 3, .tab_width = 4 };
    try std.testing.expectEqual(@as(u21, '日'), wider.displayChar('日'));
    try std.testing.expectEqual(@as(u21, '�'), wider.displayChar('\t'));
    try expectRows(&doc, 0, wider, &.{
        .{ .end = 4, .width = 3 },
        .{ .end = 5, .indent = 1, .width = 2 },
    });
}

test "a code point split across rope leaves wraps whole" {
    var source: [1028]u8 = @splat('x');
    @memcpy(source[1023..], "日yz");
    var doc = try Document.init(&source, std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual(1024, doc.rope.chunkAt(0).len);
    const options: Options = .{ .width = 1024, .tab_width = 4 };
    try expectRows(&doc, 0, options, &.{
        .{ .end = 1023, .width = 1023 },
        .{ .end = 1028, .indent = 4, .width = 8 },
    });
    try expectPosition(&doc, options, 1023, 1, 4);
    try expectPosition(&doc, options, 1026, 1, 6);
    const wider: Options = .{ .width = 1030, .tab_width = 4 };
    var rows = LineLayout.init(&doc, try doc.lineAt(0), wider);
    const row = rows.next().?;
    try std.testing.expectEqual(1023, offsetAtColumn(&doc, row, 1024, wider));
    try std.testing.expectEqual(1026, offsetAtColumn(&doc, row, 1025, wider));
}

fn expectPosition(doc: *const Document, options: Options, offset: ByteOffset, row: usize, column: usize) !void {
    const line = try doc.lineAt(offset);
    const expected: VisualPosition = .{ .row = row, .column = column };
    try std.testing.expectEqual(expected, position(doc, line, offset, options));
}

test "a wrap boundary belongs to the new row and tabs use its visual columns" {
    var doc = try Document.init("abc\nabcdefghijk\tX\nxyz", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 10, .tab_width = 4 };
    try expectPosition(&doc, options, 13, 0, 9);
    try expectPosition(&doc, options, 14, 1, 4);
    try expectPosition(&doc, options, 15, 1, 5);
    try expectPosition(&doc, options, 16, 1, 8);
    try expectPosition(&doc, options, 17, 1, 9);

    var rows = LineLayout.init(&doc, try doc.lineAt(4), options);
    _ = rows.next();
    const row = rows.next().?;
    // Indentation and k, then three tab columns, X, LF and past the edge.
    for ([_]ByteOffset{ 14, 14, 14, 14, 14, 15, 15, 15, 16, 17, 17 }, 0..) |offset, col| {
        try std.testing.expectEqual(offset, offsetAtColumn(&doc, row, col, options));
    }
    try expectPosition(&doc, .{ .width = 16, .tab_width = 4 }, 16, 0, 12);
}

test "unused columns before a wrap stay on the last visible character, not its combining mark" {
    var doc = try Document.init("ab\u{0301}日x", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 3, .tab_width = 4 };
    try expectPosition(&doc, options, 2, 0, 2);
    try expectPosition(&doc, options, 4, 1, 1);
    var rows = LineLayout.init(&doc, try doc.lineAt(0), options);
    const first = rows.next().?;
    try std.testing.expectEqual(1, offsetAtColumn(&doc, first, 2, options));
    try std.testing.expectEqual(1, offsetAtColumn(&doc, first, 20, options));
    const wide = rows.next().?;
    for (0..4) |col| try std.testing.expectEqual(4, offsetAtColumn(&doc, wide, col, options));
    const last = rows.next().?;
    try std.testing.expectEqual(8, offsetAtColumn(&doc, last, 20, options));
}

test "empty lines and end-only rows locate LF and EOF even inside virtual indentation" {
    var doc = try Document.init("\nabc\nabc", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 3, .tab_width = 4 };
    try expectPosition(&doc, options, 0, 0, 0);
    var empty = LineLayout.init(&doc, try doc.lineAt(0), options);
    try std.testing.expectEqual(0, offsetAtColumn(&doc, empty.next().?, 7, options));
    for ([_]ByteOffset{ 4, 8 }) |end| {
        try expectPosition(&doc, options, end, 1, 1);
        var rows = LineLayout.init(&doc, try doc.lineAt(end), options);
        try std.testing.expectEqual(end - 1, offsetAtColumn(&doc, rows.next().?, 3, options));
        const last = rows.next().?;
        try std.testing.expectEqual(end, offsetAtColumn(&doc, last, 0, options));
        try std.testing.expectEqual(end, offsetAtColumn(&doc, last, 1, options));
    }
}

test "visible characters round trip across reflow, reduced indentation and replacements" {
    var doc = try Document.init("a日b\tc\u{0301}d", std.testing.allocator);
    defer doc.deinit();
    const line = try doc.lineAt(0);
    for (1..12) |width| {
        const options: Options = .{ .width = width, .tab_width = 4 };
        var rows = LineLayout.init(&doc, line, options);
        var row = rows.next().?;
        var index: usize = 0;
        // Skip the zero-width mark at byte 7. It has no column of its own.
        for ([_]ByteOffset{ 0, 1, 4, 5, 6, 9, 10 }) |offset| {
            const pos = position(&doc, line, offset, options);
            while (index < pos.row) : (index += 1) row = rows.next().?;
            try std.testing.expect(pos.column < width);
            try std.testing.expectEqual(offset, offsetAtColumn(&doc, row, pos.column, options));
        }
    }
}

test "adjacent rows cross leaf boundaries at LF and inside a character" {
    var text: [3075]u8 = @splat('x');
    // Empty line between two leaves, then a split scalar just before
    // its LF, and a line whose LF is in another leaf.
    @memcpy(text[2047..2050], "日");
    const ends = [_]usize{ 5, 1023, 1024, 2050, 3072, 3074 };
    for (ends) |end| text[end] = '\n';
    var doc = try Document.init(&text, std.testing.allocator);
    defer doc.deinit();
    var rows = Rows.init(&doc, 0, .{ .width = 2048, .tab_width = 4 });
    var start: usize = 0;
    for (ends ++ [_]usize{text.len}, 0..) |end, line| {
        const row = rows.next() orelse return error.MissingRow;
        try std.testing.expectEqual(line, row.line);
        try std.testing.expectEqual(Range{ .start = start, .end = end }, row.visual.range);
        start = end + 1;
    }
    try std.testing.expect(rows.next() == null);
}

test "counted movement agrees with forward traversal across wraps, empty lines and LF" {
    var doc = try Document.init("ab\nabcdefghijk\t日\n\n\n0123456789abcdefg\n", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 10, .tab_width = 4 };
    // The tab advances from 5 to 8 and 日 fills the continuation exactly.
    // Its LF therefore has a row of its own before the two empty lines.
    const expected = [_]struct { line: usize, start: ByteOffset, end: ByteOffset }{
        .{ .line = 0, .start = 0, .end = 2 },
        .{ .line = 1, .start = 3, .end = 13 },
        .{ .line = 1, .start = 13, .end = 18 },
        .{ .line = 1, .start = 18, .end = 18 },
        .{ .line = 2, .start = 19, .end = 19 },
        .{ .line = 3, .start = 20, .end = 20 },
        .{ .line = 4, .start = 21, .end = 31 },
        .{ .line = 4, .start = 31, .end = 37 },
        .{ .line = 4, .start = 37, .end = 38 },
        .{ .line = 5, .start = 39, .end = 39 },
    };
    var rows = Rows.init(&doc, 0, options);
    var sequence: [expected.len]DocumentRow = undefined;
    for (expected, &sequence) |want, *row| {
        row.* = rows.next() orelse return error.MissingRow;
        try std.testing.expectEqual(want.line, row.line);
        try std.testing.expectEqual(Range{ .start = want.start, .end = want.end }, row.visual.range);
    }
    try std.testing.expect(rows.next() == null);

    for (sequence, 0..) |from, i| {
        const anchor = from.visual.range.start;
        for (sequence, 0..) |to, j| {
            const moved = if (j < i)
                moveRows(&doc, anchor, .up, i - j, options)
            else
                moveRows(&doc, anchor, .down, j - i, options);
            try std.testing.expectEqual(to, moved);
        }
    }
    const far = std.math.maxInt(usize);
    try std.testing.expectEqual(sequence[0], moveRows(&doc, 35, .up, far, options));
    try std.testing.expectEqual(sequence[9], moveRows(&doc, 14, .down, far, options));
}

test "the same anchor starts at its containing row after reflow" {
    var doc = try Document.init("abc\nabcdefghijk\tX\nz", std.testing.allocator);
    defer doc.deinit();
    const narrow: Options = .{ .width = 10, .tab_width = 4 };
    const wide: Options = .{ .width = 16, .tab_width = 4 };
    // X is at byte 16. The continuation starts at k, byte 14.
    var rows = Rows.init(&doc, 16, narrow);
    const wrapped = rows.next().?;
    try std.testing.expectEqual(14, wrapped.visual.range.start);
    try std.testing.expectEqual(wrapped, moveRows(&doc, 14, .up, 0, narrow));
    try std.testing.expectEqual(wrapped, moveRows(&doc, 17, .down, 0, narrow));
    try std.testing.expectEqual(4, moveRows(&doc, 16, .up, 1, narrow).visual.range.start);
    const following = rows.next().?;
    try std.testing.expectEqual(18, following.visual.range.start);
    try std.testing.expect(rows.next() == null);

    var reflowed = Rows.init(&doc, 16, wide);
    try std.testing.expectEqual(4, reflowed.next().?.visual.range.start);
    try std.testing.expectEqual(following, reflowed.next().?);
    try std.testing.expectEqual(0, moveRows(&doc, 16, .up, 1, wide).visual.range.start);

    var hidden = Rows.init(&doc, 16, .{ .width = 0, .tab_width = 4 });
    try std.testing.expect(hidden.next() == null);
}

test "an empty document has just the EOF row in both directions" {
    var doc = try Document.init("", std.testing.allocator);
    defer doc.deinit();
    const options: Options = .{ .width = 1, .tab_width = 4 };
    var rows = Rows.init(&doc, 0, options);
    const only = rows.next().?;
    try std.testing.expectEqual(Range{ .start = 0, .end = 0 }, only.visual.range);
    try std.testing.expect(only.visual.last and !only.visual.continuation);
    try std.testing.expect(rows.next() == null);
    try std.testing.expectEqual(only, moveRows(&doc, 0, .up, 1, options));
    try std.testing.expectEqual(only, moveRows(&doc, 0, .down, 1, options));
}
