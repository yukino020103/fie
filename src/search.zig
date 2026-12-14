const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Range = document.Range;

pub const Direction = enum {
    forward,
    backward,

    pub fn reverse(self: Direction) Direction {
        return if (self == .forward) .backward else .forward;
    }
};

/// A pattern shared by the editor's views, independent of their documents.
pub const Search = struct {
    gpa: Allocator,
    literal: ?Literal = null,
    direction: Direction = .forward,

    pub fn deinit(self: *Search) void {
        if (self.literal) |*literal| literal.deinit(self.gpa);
        self.* = undefined;
    }

    /// Replace the old search only after the new pattern has compiled.
    pub fn remember(self: *Search, doc: *const Document, range: Range, direction: Direction) !void {
        const text = try doc.slice(range, self.gpa);
        errdefer self.gpa.free(text);
        self.adopt(try Literal.fromOwned(self.gpa, text), direction);
    }

    /// Take ownership of a pattern compiled with this search's allocator.
    pub fn adopt(self: *Search, literal: Literal, direction: Direction) void {
        if (self.literal) |*old| old.deinit(self.gpa);
        self.literal = literal;
        self.direction = direction;
    }
};

pub const Match = struct {
    range: Range,
    wrapped: bool,
};

/// An owned UTF-8 literal. Keep both prefix tables so reversing a search
/// doesn't require rebuilding the pattern or reversing the source bytes.
pub const Literal = struct {
    text: []const u8,
    prefixes: []const usize,

    pub fn init(gpa: Allocator, text: []const u8) !Literal {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        const owned = try gpa.dupe(u8, text);
        errdefer gpa.free(owned);
        return fromOwned(gpa, owned);
    }

    fn fromOwned(gpa: Allocator, text: []const u8) !Literal {
        if (text.len == 0) return error.EmptyPattern;
        const count = std.math.mul(usize, text.len, 2) catch return error.OutOfMemory;
        const prefixes = try gpa.alloc(usize, count);
        buildTable(.forward, text, prefixes[0..text.len]);
        buildTable(.backward, text, prefixes[text.len..]);
        return .{ .text = text, .prefixes = prefixes };
    }

    pub fn deinit(self: *Literal, gpa: Allocator) void {
        gpa.free(self.text);
        gpa.free(self.prefixes);
        self.* = undefined;
    }

    /// First or last match wholly in `range`. Bounds are bytes; a valid
    /// UTF-8 pattern can only match at code-point boundaries in a Document.
    pub fn find(self: *const Literal, doc: *const Document, range: Range, direction: Direction) error{InvalidRange}!?Range {
        var iter = try self.matches(doc, range, direction);
        return iter.next();
    }

    /// All occurrences wholly inside the range, including overlaps. Borrows
    /// the literal and the document; any edit invalidates the iterator.
    pub fn matches(self: *const Literal, doc: *const Document, range: Range, direction: Direction) error{InvalidRange}!Matches {
        if (range.start > range.end or range.end > doc.len()) return error.InvalidRange;
        const size = range.end - range.start;
        return .{
            .literal = self,
            .doc = doc,
            .direction = direction,
            .at = if (direction == .forward) range.start else range.end,
            .remaining = if (size < self.text.len) 0 else size,
        };
    }

    /// Count starts strictly after (or before) `from`, wrapping once per
    /// cycle. The occurrence at `from` comes last. A match never spans EOF.
    pub fn nth(self: *const Literal, doc: *const Document, from: usize, direction: Direction, count: usize) ?Match {
        std.debug.assert(from <= doc.len() and count != 0);
        const len = self.text.len;
        if (doc.len() < len) return null;

        // Partition possible *starts*, not the bytes being searched. The
        // byte ranges share len-1 bytes so a match crossing the cut counts
        // exactly once, including when occurrences overlap.
        const cut = @min(if (direction == .forward) from +| 1 else from, doc.len() - len + 1);
        const left: Range = .{ .start = 0, .end = cut + (len - 1) };
        const right: Range = .{ .start = cut, .end = doc.len() };
        const first, const second = if (direction == .forward) .{ right, left } else .{ left, right };
        var remaining = count;
        var wrapped = false;
        while (true) {
            for ([_]Range{ first, second }) |part| {
                var iter = self.matches(doc, part, direction) catch unreachable;
                while (iter.next()) |range| {
                    remaining -= 1;
                    if (remaining == 0) return .{ .range = range, .wrapped = wrapped };
                }
                wrapped = true;
            }
            // One complete cycle tells us how many matches exist. Even a
            // saturated key count needs at most one more pass.
            const cycle = count - remaining;
            if (cycle == 0) return null;
            remaining = (remaining - 1) % cycle + 1;
        }
    }
};

pub const Matches = struct {
    literal: *const Literal,
    doc: *const Document,
    direction: Direction,
    at: usize,
    remaining: usize,
    chunk: []const u8 = "",
    matched: usize = 0,

    pub fn next(self: *Matches) ?Range {
        return switch (self.direction) {
            inline else => |dir| self.scan(dir),
        };
    }

    fn scan(self: *Matches, comptime dir: Direction) ?Range {
        const text = self.literal.text;
        const tables = self.literal.prefixes;
        const table = if (dir == .forward) tables[0..text.len] else tables[text.len..];
        while (self.remaining != 0) {
            if (self.chunk.len == 0) self.chunk = if (dir == .forward)
                self.doc.rope.chunkAt(self.at)
            else
                self.doc.rope.chunkBefore(self.at);
            const n = @min(self.remaining, self.chunk.len);
            for (0..n) |i| {
                self.matched = advance(dir, text, table, self.matched, byte(dir, self.chunk, i));
                if (self.matched == text.len) {
                    self.consume(dir, i + 1);
                    self.matched = table[text.len - 1];
                    const start = if (dir == .forward) self.at - text.len else self.at;
                    return .{ .start = start, .end = start + text.len };
                }
            }
            self.consume(dir, n);
        }
        return null;
    }

    fn consume(self: *Matches, comptime dir: Direction, n: usize) void {
        self.remaining -= n;
        if (dir == .forward) {
            self.at += n;
            self.chunk = self.chunk[n..];
        } else {
            self.at -= n;
            self.chunk = self.chunk[0 .. self.chunk.len - n];
        }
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

test "count overlapping starts once per cycle in either direction, even across a leaf" {
    const gpa = std.testing.allocator;
    var text: [1030]u8 = @splat(' ');
    @memcpy(text[1021..], "ababababa");
    var doc = try Document.init(&text, gpa);
    defer doc.deinit();
    var pattern = try Literal.init(gpa, "aba");
    defer pattern.deinit(gpa);

    // Four matches starting at 1021, 1023, 1025 and 1027. The first
    // wrapped match can straddle the boundary between the two scans.
    for ([_]Direction{ .forward, .backward }) |dir| {
        for (0..4) |index| {
            for ([_]usize{ 1, 2, 3, 4, 5, 10, std.math.maxInt(usize) }) |count| {
                const target = switch (dir) {
                    .forward => (index + count % 4) % 4,
                    .backward => (index + 4 - count % 4) % 4,
                };
                const start = 1021 + 2 * target;
                const wrapped = count > (if (dir == .forward) 3 - index else index);
                const result = pattern.nth(&doc, 1021 + 2 * index, dir, count).?;
                try std.testing.expectEqual(Match{ .range = .{ .start = start, .end = start + 3 }, .wrapped = wrapped }, result);
            }
        }
    }
    try std.testing.expectEqual(1023, pattern.nth(&doc, 1024, .backward, 1).?.range.start);
    try std.testing.expectEqual(1025, pattern.nth(&doc, 1024, .forward, 1).?.range.start);
    try std.testing.expectEqual(1027, pattern.nth(&doc, doc.len(), .backward, 1).?.range.start);
    try std.testing.expectEqual(1021, pattern.nth(&doc, doc.len(), .forward, 1).?.range.start);
}

test "a failed pattern replacement leaves the previous compiled search and direction usable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn replace(gpa: Allocator) !void {
            var doc = try Document.init("abc def abc", std.testing.allocator);
            defer doc.deinit();
            var state: Search = .{ .gpa = gpa };
            defer state.deinit();
            try state.remember(&doc, .{ .start = 0, .end = 3 }, .backward);
            state.remember(&doc, .{ .start = 4, .end = 7 }, .forward) catch |err| {
                try std.testing.expectEqual(Direction.backward, state.direction);
                try std.testing.expectEqual(8, state.literal.?.nth(&doc, 0, state.direction, 1).?.range.start);
                return err;
            };
            try std.testing.expectEqual(4, state.literal.?.nth(&doc, 0, state.direction, 1).?.range.start);
        }
    }.replace, .{});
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
