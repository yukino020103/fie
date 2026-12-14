const std = @import("std");
const Rope = @import("rope.zig").Rope;
pub const Point = @import("rope.zig").Point;

pub const ByteOffset = usize;

/// The half-open byte range `[start, end)`.
pub const Range = struct {
    start: ByteOffset,
    end: ByteOffset,
};

/// One applied edit: `[start, old_end)` before the edit became
/// `[start, new_end)` after it. An edit may remove text, insert text, or
/// both. The points give the same three offsets as rows and byte columns:
/// `start_point` and `old_end_point` in the text before the edit,
/// `new_end_point` in the text after it. Removed text's `old_end_point`
/// can't be recovered once the text is gone, so the edit records it.
pub const Change = struct {
    start: ByteOffset,
    old_end: ByteOffset,
    new_end: ByteOffset,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,
    /// The document version after the edit.
    version: u64,
};

/// What a character counts as when motions look for words.
pub const CharClass = enum { line_break, whitespace, word, punctuation, other };

/// The class of `c`. LF breaks a line; space, tab, CR, VT and FF are
/// whitespace; ASCII letters, digits and `_` are word characters, and so is
/// every code point outside ASCII for now; the rest of printable ASCII is
/// punctuation; other ASCII control characters are a class of their own.
pub fn classOf(c: u21) CharClass {
    return switch (c) {
        '\n' => .line_break,
        ' ', '\t', '\r', 0x0b, 0x0c => .whitespace,
        'a'...'z', 'A'...'Z', '0'...'9', '_' => .word,
        '!'...'/', ':'...'@', '['...'^', '`', '{'...'~' => .punctuation,
        0x80...0x10ffff => .word,
        else => .other,
    };
}

/// Insertion-point word stepping in either direction, shared by documents
/// and prompts. Take adjacent spaces and then one run, never a line break.
pub const WordRun = struct {
    class: ?CharClass = null,

    pub fn take(self: *WordRun, c: u21) bool {
        const kind = classOf(c);
        if (kind == .line_break) return false;
        if (self.class) |current| return kind == current;
        if (kind != .whitespace) self.class = kind;
        return true;
    }
};

pub const Document = struct {
    /// Edit through `Document` so the text stays valid UTF-8 and `version`
    /// and `dirty` stay in step with it.
    rope: Rope,
    version: u64,
    dirty: bool,

    /// Start clean at version 0. `initial_text` must be valid UTF-8.
    pub fn init(initial_text: []const u8, allocator: std.mem.Allocator) !Document {
        if (!std.unicode.utf8ValidateSlice(initial_text)) return error.InvalidUtf8;
        return .{
            .rope = try Rope.init(initial_text, allocator),
            .version = 0,
            .dirty = false,
        };
    }

    pub fn deinit(self: *Document) void {
        self.rope.deinit();
    }

    /// Length in bytes.
    pub fn len(self: *const Document) usize {
        return self.rope.length();
    }

    pub fn lineCount(self: *const Document) usize {
        return self.rope.lineCount();
    }

    /// Record that the text now matches what was last saved.
    pub fn markSaved(self: *Document) void {
        self.dirty = false;
    }

    /// Insert valid UTF-8 at a code-point boundary. Empty text changes
    /// nothing and returns `null`.
    pub fn insert(self: *Document, offset: ByteOffset, text: []const u8) !?Change {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (!self.isBoundary(offset)) return error.InvalidOffset;
        return self.replace(.{ .start = offset, .end = offset }, text);
    }

    /// Delete a range whose endpoints are code-point boundaries. An empty
    /// range changes nothing and returns `null`.
    pub fn delete(self: *Document, range: Range) !?Change {
        return self.replace(range, "");
    }

    /// Replace a range whose endpoints are code-point boundaries with valid
    /// UTF-8, as one edit. An empty range and empty text change nothing and
    /// return `null`. When it fails, the document doesn't change.
    pub fn replace(self: *Document, range: Range, text: []const u8) !?Change {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        try self.checkRange(range);
        if (range.start == range.end and text.len == 0) return null;

        const version = std.math.add(u64, self.version, 1) catch return error.VersionOverflow;
        const start_point = self.rope.offsetToPoint(range.start);
        const old_end_point = self.rope.offsetToPoint(range.end);
        // Only the insert can fail, so it goes first, after the text it
        // replaces.
        if (text.len > 0) try self.rope.insert(range.end, text);
        if (range.end > range.start) self.rope.deleteRange(range.start, range.end);
        self.version = version;
        self.dirty = true;
        const new_end = range.start + text.len;
        return .{
            .start = range.start,
            .old_end = range.end,
            .new_end = new_end,
            .start_point = start_point,
            .old_end_point = old_end_point,
            .new_end_point = self.rope.offsetToPoint(new_end),
            .version = version,
        };
    }

    /// Copy a range whose endpoints are code-point boundaries. The caller
    /// frees the copy with `allocator`.
    pub fn slice(self: *const Document, range: Range, allocator: std.mem.Allocator) ![]u8 {
        try self.checkRange(range);
        const bytes = try allocator.alloc(u8, range.end - range.start);
        self.rope.copyRange(range.start, bytes);
        return bytes;
    }

    /// Convert an offset at a code-point boundary to its point.
    pub fn offsetToPoint(self: *const Document, offset: ByteOffset) !Point {
        if (!self.isBoundary(offset)) return error.InvalidOffset;
        return self.rope.offsetToPoint(offset);
    }

    /// Convert a point to its offset. The row must exist, and the column must
    /// be a code-point boundary no further than the row's LF or the end of
    /// the text.
    pub fn pointToOffset(self: *const Document, point: Point) !ByteOffset {
        const line_count = self.lineCount();
        if (point.row >= line_count) return error.InvalidPoint;
        const start = self.rope.pointToOffset(.{ .row = point.row, .column = 0 });
        const end = if (point.row + 1 < line_count)
            self.rope.pointToOffset(.{ .row = point.row + 1, .column = 0 }) - 1
        else
            self.len();
        if (point.column > end - start) return error.InvalidPoint;
        const offset = start + point.column;
        if (!self.isBoundary(offset)) return error.InvalidPoint;
        return offset;
    }

    /// The boundary after the code point at `offset`, or `offset` itself at
    /// the end of the text.
    pub fn nextBoundary(self: *const Document, offset: ByteOffset) error{InvalidOffset}!ByteOffset {
        if (!self.isBoundary(offset)) return error.InvalidOffset;
        if (offset == self.len()) return offset;
        // A boundary below the end starts a code point of valid UTF-8.
        return offset + (std.unicode.utf8ByteSequenceLength(self.rope.byteAt(offset)) catch unreachable);
    }

    /// The boundary before the code point that ends at `offset`, or 0 at the
    /// start of the text.
    pub fn previousBoundary(self: *const Document, offset: ByteOffset) error{InvalidOffset}!ByteOffset {
        if (!self.isBoundary(offset)) return error.InvalidOffset;
        if (offset == 0) return 0;
        var start = offset - 1;
        // UTF-8 continuation bytes have the form 0b10xxxxxx.
        while ((self.rope.byteAt(start) & 0xC0) == 0x80) start -= 1;
        return start;
    }

    /// Walk from one insertion point to the end of the run in the given
    /// direction. Unlike a normal-mode word motion, stop between characters.
    pub fn wordBoundary(self: *const Document, offset: ByteOffset, forward: bool) ByteOffset {
        var at = offset;
        var run: WordRun = .{};
        while (true) {
            const to = if (forward) self.nextBoundary(at) catch unreachable else self.previousBoundary(at) catch unreachable;
            if (at == to) return at;
            if (!run.take(self.charAt(@min(at, to)) catch unreachable)) return at;
            at = to;
        }
    }

    /// The line holding `offset`, without its LF. An offset at the LF lies at
    /// the returned end.
    pub fn lineAt(self: *const Document, offset: ByteOffset) error{InvalidOffset}!Range {
        const row = (try self.offsetToPoint(offset)).row;
        const start = self.rope.pointToOffset(.{ .row = row, .column = 0 });
        if (row + 1 == self.lineCount()) return .{ .start = start, .end = self.len() };
        return .{ .start = start, .end = self.rope.pointToOffset(.{ .row = row + 1, .column = 0 }) - 1 };
    }

    /// The first byte of the line holding `offset` that isn't a space or a
    /// tab, or null when the line has none.
    pub fn firstNonBlank(self: *const Document, offset: ByteOffset) error{InvalidOffset}!?ByteOffset {
        const line = try self.lineAt(offset);
        var at = line.start;
        while (at < line.end) : (at += 1) {
            const byte = self.rope.byteAt(at);
            if (byte != ' ' and byte != '\t') return at;
        }
        return null;
    }

    /// The code point at `offset`, which must be a code-point boundary
    /// before the end of the text.
    pub fn charAt(self: *const Document, offset: ByteOffset) error{InvalidOffset}!u21 {
        if (offset >= self.len() or !self.isBoundary(offset)) return error.InvalidOffset;
        // The text is valid UTF-8, so the sequence is whole and decodes.
        const length = std.unicode.utf8ByteSequenceLength(self.rope.byteAt(offset)) catch unreachable;
        var bytes: [4]u8 = undefined;
        self.rope.copyRange(offset, bytes[0..length]);
        return std.unicode.utf8Decode(bytes[0..length]) catch unreachable;
    }

    fn checkRange(self: *const Document, range: Range) error{InvalidRange}!void {
        if (range.start > range.end or !self.isBoundary(range.start) or !self.isBoundary(range.end)) {
            return error.InvalidRange;
        }
    }

    /// Whether `offset` lies in `[0, len()]` and not inside a UTF-8 sequence.
    fn isBoundary(self: *const Document, offset: ByteOffset) bool {
        const length = self.len();
        if (offset >= length) return offset == length;
        // UTF-8 continuation bytes have the form 0b10xxxxxx.
        return (self.rope.byteAt(offset) & 0xC0) != 0x80;
    }
};

test "Document edits report byte spans and advance the version" {
    var doc = try Document.init("héllo", std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual(@as(u64, 0), doc.version);
    try std.testing.expect(!doc.dirty);

    try std.testing.expectEqual(@as(?Change, .{
        .start = 6,
        .old_end = 6,
        .new_end = 13,
        .start_point = .{ .row = 0, .column = 6 },
        .old_end_point = .{ .row = 0, .column = 6 },
        .new_end_point = .{ .row = 0, .column = 13 },
        .version = 1,
    }), try doc.insert(6, " wörld"));
    try std.testing.expectEqual(@as(?Change, .{
        .start = 1,
        .old_end = 3,
        .new_end = 1,
        .start_point = .{ .row = 0, .column = 1 },
        .old_end_point = .{ .row = 0, .column = 3 },
        .new_end_point = .{ .row = 0, .column = 1 },
        .version = 2,
    }), try doc.delete(.{ .start = 1, .end = 3 }));
    // "llo" becomes "ey\n": one edit, one version.
    try std.testing.expectEqual(@as(?Change, .{
        .start = 1,
        .old_end = 4,
        .new_end = 4,
        .start_point = .{ .row = 0, .column = 1 },
        .old_end_point = .{ .row = 0, .column = 4 },
        .new_end_point = .{ .row = 1, .column = 0 },
        .version = 3,
    }), try doc.replace(.{ .start = 1, .end = 4 }, "ey\n"));
    try std.testing.expectEqual(@as(u64, 3), doc.version);
    try std.testing.expect(doc.dirty);

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("hey\n wörld", text);
}

test "Document reports the points of each edit" {
    var doc = try Document.init("ab\ncd", std.testing.allocator);
    defer doc.deinit();

    // Offset 3 starts row 1 before the delete and is (0, 3) after it.
    const deleted = (try doc.delete(.{ .start = 2, .end = 3 })).?;
    try std.testing.expectEqual(Point{ .row = 0, .column = 2 }, deleted.start_point);
    try std.testing.expectEqual(Point{ .row = 1, .column = 0 }, deleted.old_end_point);
    try std.testing.expectEqual(Point{ .row = 0, .column = 2 }, deleted.new_end_point);

    // "abcd" becomes "ax\nybcd".
    const inserted = (try doc.insert(1, "x\ny")).?;
    try std.testing.expectEqual(Point{ .row = 0, .column = 1 }, inserted.start_point);
    try std.testing.expectEqual(Point{ .row = 0, .column = 1 }, inserted.old_end_point);
    try std.testing.expectEqual(Point{ .row = 1, .column = 1 }, inserted.new_end_point);
}

test "Document rejects invalid edits and ignores empty ones" {
    try std.testing.expectError(error.InvalidUtf8, Document.init("\xff", std.testing.allocator));

    var doc = try Document.init("aé", std.testing.allocator);
    defer doc.deinit();

    // Offset 2 falls inside "é", and offset 4 is past the end.
    try std.testing.expectError(error.InvalidUtf8, doc.insert(1, "\xc3"));
    try std.testing.expectError(error.InvalidOffset, doc.insert(2, "x"));
    try std.testing.expectError(error.InvalidOffset, doc.insert(4, "x"));
    try std.testing.expectError(error.InvalidOffset, doc.insert(2, ""));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 0, .end = 2 }));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 2, .end = 2 }));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 3, .end = 1 }));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 0, .end = 4 }));
    try std.testing.expectError(error.InvalidRange, doc.slice(.{ .start = 2, .end = 3 }, std.testing.allocator));
    try std.testing.expectError(error.InvalidUtf8, doc.replace(.{ .start = 0, .end = 1 }, "\xc3"));
    try std.testing.expectError(error.InvalidRange, doc.replace(.{ .start = 0, .end = 2 }, "x"));

    try std.testing.expectEqual(@as(?Change, null), try doc.insert(3, ""));
    try std.testing.expectEqual(@as(?Change, null), try doc.delete(.{ .start = 1, .end = 1 }));
    try std.testing.expectEqual(@as(?Change, null), try doc.replace(.{ .start = 1, .end = 1 }, ""));
    try std.testing.expectEqual(@as(u64, 0), doc.version);

    doc.version = std.math.maxInt(u64);
    try std.testing.expectError(error.VersionOverflow, doc.insert(0, "x"));
    try std.testing.expectError(error.VersionOverflow, doc.delete(.{ .start = 0, .end = 1 }));
    try std.testing.expectError(error.VersionOverflow, doc.replace(.{ .start = 0, .end = 1 }, "x"));
    try std.testing.expectEqual(std.math.maxInt(u64), doc.version);
    try std.testing.expect(!doc.dirty);

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("aé", text);
}

test "Document keeps its state when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn paste(alloc: std.mem.Allocator) !void {
            const original = "prefix\nsuffix";
            const pasted: [6000]u8 = @splat('x');
            var doc = try Document.init(original, alloc);
            defer doc.deinit();

            // Replacing "prefix" keeps it when the new text can't be added.
            _ = doc.replace(.{ .start = 0, .end = "prefix".len }, &pasted) catch |err| {
                try std.testing.expectEqual(@as(u64, 0), doc.version);
                try std.testing.expect(!doc.dirty);
                const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
                defer std.testing.allocator.free(text);
                try std.testing.expectEqualStrings(original, text);
                return err;
            };
        }
    }.paste, .{});
}

test "Document finds code-point boundaries across rope leaves" {
    // Rope.init stores these 2048 bytes in two 1024-byte leaves, so "é"
    // starts at the end of the first leaf and ends in the second.
    var text: [2048]u8 = @splat('a');
    @memcpy(text[1023..1025], "é");
    var doc = try Document.init(&text, std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1024), doc.rope.root.internal.left_summary.bytes);

    try std.testing.expectError(error.InvalidOffset, doc.insert(1024, "x"));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 1023, .end = 1024 }));

    const copy = try doc.slice(.{ .start = 1023, .end = 1025 }, std.testing.allocator);
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings("é", copy);
}

test "Document converts offsets and points at code-point boundaries" {
    // Bytes: 'a' at 0, "é" at 1-2, LF at 3, 'b' at 4, and EOF at 5.
    var doc = try Document.init("aé\nb", std.testing.allocator);
    defer doc.deinit();

    try std.testing.expectEqual(Point{ .row = 0, .column = 3 }, try doc.offsetToPoint(3));
    try std.testing.expectEqual(Point{ .row = 1, .column = 1 }, try doc.offsetToPoint(5));
    try std.testing.expectEqual(@as(ByteOffset, 3), try doc.pointToOffset(.{ .row = 0, .column = 3 }));
    try std.testing.expectEqual(@as(ByteOffset, 5), try doc.pointToOffset(.{ .row = 1, .column = 1 }));

    try std.testing.expectError(error.InvalidOffset, doc.offsetToPoint(2));
    try std.testing.expectError(error.InvalidOffset, doc.offsetToPoint(6));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 0, .column = 2 }));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 0, .column = 4 }));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 1, .column = 2 }));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 2, .column = 0 }));
}

test "Document steps over one character at a time" {
    // Bytes: 'a' at 0, "é" at 1-2, "😀" at 3-6, '\r' at 7, '\n' at 8,
    // 'b' at 9, and EOF at 10. '\r' is an ordinary character.
    var doc = try Document.init("aé😀\r\nb", std.testing.allocator);
    defer doc.deinit();

    const boundaries = [_]ByteOffset{ 0, 1, 3, 7, 8, 9, 10 };
    for (boundaries[0 .. boundaries.len - 1], boundaries[1..]) |before, after| {
        try std.testing.expectEqual(after, try doc.nextBoundary(before));
        try std.testing.expectEqual(before, try doc.previousBoundary(after));
    }
    try std.testing.expectEqual(@as(ByteOffset, 10), try doc.nextBoundary(10));
    try std.testing.expectEqual(@as(ByteOffset, 0), try doc.previousBoundary(0));

    try std.testing.expectError(error.InvalidOffset, doc.nextBoundary(2));
    try std.testing.expectError(error.InvalidOffset, doc.previousBoundary(11));
}

test "Document finds the line around an offset" {
    // Rows: "ab" at 0-1 with LF at 2, an empty row with LF at 3, "cd\r" at
    // 4-6 with LF at 7, and "  " at 8-9 without a line break.
    var doc = try Document.init("ab\n\ncd\r\n  ", std.testing.allocator);
    defer doc.deinit();

    try std.testing.expectEqual(Range{ .start = 0, .end = 2 }, try doc.lineAt(0));
    try std.testing.expectEqual(Range{ .start = 0, .end = 2 }, try doc.lineAt(2));
    try std.testing.expectEqual(Range{ .start = 3, .end = 3 }, try doc.lineAt(3));
    try std.testing.expectEqual(Range{ .start = 4, .end = 7 }, try doc.lineAt(7));
    try std.testing.expectEqual(Range{ .start = 8, .end = 10 }, try doc.lineAt(10));
    try std.testing.expectError(error.InvalidOffset, doc.lineAt(11));

    try std.testing.expectEqual(@as(?ByteOffset, 0), try doc.firstNonBlank(1));
    try std.testing.expectEqual(@as(?ByteOffset, null), try doc.firstNonBlank(3));
    try std.testing.expectEqual(@as(?ByteOffset, null), try doc.firstNonBlank(9));

    var empty = try Document.init("", std.testing.allocator);
    defer empty.deinit();
    try std.testing.expectEqual(Range{ .start = 0, .end = 0 }, try empty.lineAt(0));
}

test "Document reads code points and classes" {
    var doc = try Document.init("aé日", std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual('a', try doc.charAt(0));
    try std.testing.expectEqual('é', try doc.charAt(1));
    try std.testing.expectEqual('日', try doc.charAt(3));
    // Inside "é", and the end of the text.
    try std.testing.expectError(error.InvalidOffset, doc.charAt(2));
    try std.testing.expectError(error.InvalidOffset, doc.charAt(6));

    try std.testing.expectEqual(CharClass.line_break, classOf('\n'));
    for ([_]u21{ ' ', '\t', '\r', 0x0b, 0x0c }) |c| try std.testing.expectEqual(CharClass.whitespace, classOf(c));
    for ([_]u21{ 'a', 'Z', '0', '9', '_', 'é', '日' }) |c| try std.testing.expectEqual(CharClass.word, classOf(c));
    for ([_]u21{ '!', '/', ':', '@', '[', '^', '`', '{', '~', '$', '+' }) |c| try std.testing.expectEqual(CharClass.punctuation, classOf(c));
    for ([_]u21{ 0x00, 0x1f, 0x7f }) |c| try std.testing.expectEqual(CharClass.other, classOf(c));
}
