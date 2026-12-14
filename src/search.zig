const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Range = document.Range;

pub const Direction = enum { forward, backward };

/// An owned UTF-8 literal. Keep both prefix tables so reversing a search
/// doesn't require rebuilding the pattern or reversing the source bytes.
pub const Literal = struct {
    text: []const u8,
    prefixes: []const usize,

    pub fn init(gpa: Allocator, text: []const u8) !Literal {
        if (text.len == 0) return error.EmptyPattern;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        const count = std.math.mul(usize, text.len, 2) catch return error.OutOfMemory;
        const prefixes = try gpa.alloc(usize, count);
        errdefer gpa.free(prefixes);
        const owned = try gpa.dupe(u8, text);
        buildTable(.forward, owned, prefixes[0..text.len]);
        buildTable(.backward, owned, prefixes[text.len..]);
        return .{ .text = owned, .prefixes = prefixes };
    }

    pub fn deinit(self: *Literal, gpa: Allocator) void {
        gpa.free(self.text);
        gpa.free(self.prefixes);
        self.* = undefined;
    }

    /// First or last match wholly in `range`. Bounds are bytes; a valid
    /// UTF-8 pattern can only match at code-point boundaries in a Document.
    pub fn find(self: *const Literal, doc: *const Document, range: Range, direction: Direction) error{InvalidRange}!?Range {
        if (range.start > range.end or range.end > doc.len()) return error.InvalidRange;
        if (range.end - range.start < self.text.len) return null;
        return switch (direction) {
            inline else => |dir| self.scan(doc, range, dir),
        };
    }

    fn scan(self: *const Literal, doc: *const Document, range: Range, comptime dir: Direction) ?Range {
        const len = self.text.len;
        const table = if (dir == .forward) self.prefixes[0..len] else self.prefixes[len..];
        var at = if (dir == .forward) range.start else range.end;
        var remaining = range.end - range.start;
        var matched: usize = 0;
        while (remaining > 0) {
            const chunk = if (dir == .forward) doc.rope.chunkAt(at) else doc.rope.chunkBefore(at);
            const n = @min(chunk.len, remaining);
            for (0..n) |i| {
                matched = advance(dir, self.text, table, matched, byte(dir, chunk, i));
                if (matched == len) {
                    const start = if (dir == .forward) at + i + 1 - len else at - i - 1;
                    return .{ .start = start, .end = start + len };
                }
            }
            remaining -= n;
            at = if (dir == .forward) at + n else at - n;
        }
        return null;
    }
};

fn byte(comptime dir: Direction, text: []const u8, i: usize) u8 {
    return text[if (dir == .forward) i else text.len - 1 - i];
}

/// KMP: on mismatch retain the longest proper prefix that is also a
/// suffix of the bytes already matched. Never rewind the document.
fn advance(comptime dir: Direction, text: []const u8, table: []const usize, matched: usize, b: u8) usize {
    var n = matched;
    while (byte(dir, text, n) != b) {
        if (n == 0) return 0;
        n = table[n - 1];
    }
    return n + 1;
}

fn buildTable(comptime dir: Direction, text: []const u8, table: []usize) void {
    table[0] = 0;
    for (1..text.len) |i| table[i] = advance(dir, text, table, table[i - 1], byte(dir, text, i));
}

test "bounded search agrees with contiguous search for overlapping, multiline and UTF-8 matches" {
    const gpa = std.testing.allocator;
    const text = "ababaB\n日é日\nabababa";
    var doc = try Document.init(text, gpa);
    defer doc.deinit();
    for ([_][]const u8{ "aba", "B", "b", "AB", "日", "é日\na", "ababa", "\\frac{a}{b}" }) |needle| {
        var literal = try Literal.init(gpa, needle);
        defer literal.deinit(gpa);
        for (0..text.len + 1) |start| {
            for (start..text.len + 1) |end| {
                const range: Range = .{ .start = start, .end = end };
                const part = text[start..end];
                for ([_]Direction{ .forward, .backward }) |dir| {
                    const index = if (dir == .forward) std.mem.indexOf(u8, part, needle) else std.mem.lastIndexOf(u8, part, needle);
                    const expected: ?Range = if (index) |i| .{ .start = start + i, .end = start + i + needle.len } else null;
                    try std.testing.expectEqual(expected, try literal.find(&doc, range, dir));
                }
            }
        }
    }
}

test "split Unicode and repeated prefixes across multiple leaves in both directions" {
    const gpa = std.testing.allocator;
    var source: [6000]u8 = @splat('a');
    @memcpy(source[1023..1026], "日");
    source[3000] = 'b';
    var doc = try Document.init(&source, gpa);
    defer doc.deinit();
    const whole: Range = .{ .start = 0, .end = doc.len() };
    for ([_]Range{ .{ .start = 1023, .end = 1026 }, .{ .start = 1500, .end = 4501 } }) |match| {
        var literal = try Literal.init(gpa, source[match.start..match.end]);
        defer literal.deinit(gpa);
        for ([_]Direction{ .forward, .backward }) |dir| {
            try std.testing.expectEqual(@as(?Range, match), try literal.find(&doc, whole, dir));
        }
    }
}

test "invalid patterns and ranges" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.EmptyPattern, Literal.init(gpa, ""));
    try std.testing.expectError(error.InvalidUtf8, Literal.init(gpa, "\xff"));
    var doc = try Document.init("", gpa);
    defer doc.deinit();
    var literal = try Literal.init(gpa, "x");
    defer literal.deinit(gpa);
    try std.testing.expectEqual(@as(?Range, null), try literal.find(&doc, .{ .start = 0, .end = 0 }, .backward));
    try std.testing.expectError(error.InvalidRange, literal.find(&doc, .{ .start = 1, .end = 0 }, .forward));
    try std.testing.expectError(error.InvalidRange, literal.find(&doc, .{ .start = 0, .end = 1 }, .backward));
}
