const std = @import("std");
const Allocator = std.mem.Allocator;
const Utf8 = std.unicode.Utf8View;

pub const Score = i32;

pub const Options = struct {
    /// By default only ASCII letters fold. Non-ASCII scalars match exactly.
    case_sensitive: bool = false,
    /// Reward matches after the final path separator, including on bare names.
    prefer_basename: bool = false,
};

// The traceback is indexed by source byte offset, with one u16 predecessor
// per cell. Bound both work and storage even for a pasted query.
const budget = 1 << 16;
const consecutive = 12;
const open_gap = 4;
const extend_gap = 1;
const impossible = std.math.minInt(Score);

const Hit = struct {
    score: Score = impossible,
    offset: usize = 0,
};

const Cell = struct {
    /// Best alignment of this query prefix ending at the current character.
    hit: Hit = .{},
    /// Best alignment ending earlier, paying for a gap through this character.
    gap: Hit = .{},
};

/// Compile a query once, then score borrowed candidates. Only positions()
/// needs traceback storage. No candidate bytes are retained between calls.
pub const Matcher = struct {
    gpa: Allocator,
    options: Options,
    query: std.ArrayList(u21) = .empty,
    row: std.ArrayList(Cell) = .empty,
    trace: std.ArrayList(u16) = .empty,

    pub fn init(gpa: Allocator, options: Options) Matcher {
        return .{ .gpa = gpa, .options = options };
    }

    pub fn deinit(self: *Matcher) void {
        self.trace.deinit(self.gpa);
        self.row.deinit(self.gpa);
        self.query.deinit(self.gpa);
        self.* = undefined;
    }

    /// Invalid UTF-8 and allocation failure leave the previous query intact.
    pub fn setQuery(self: *Matcher, text: []const u8) !void {
        const len = std.unicode.utf8CountCodepoints(text) catch return error.InvalidUtf8;
        try self.query.resize(self.gpa, len);
        var it = Utf8.initUnchecked(text).iterator();
        for (self.query.items) |*cp| cp.* = it.nextCodepoint().?;
    }

    /// Number of output positions required, one per query scalar.
    pub fn queryLen(self: *const Matcher) usize {
        return self.query.items.len;
    }

    /// Higher is better; null means the query is not a subsequence.
    pub fn score(self: *Matcher, candidate: []const u8) !?Score {
        return self.match(candidate, null);
    }

    /// On a match write the original UTF-8 byte starts into out[0..queryLen()].
    pub fn positions(self: *Matcher, candidate: []const u8, out: []usize) !?Score {
        if (out.len < self.queryLen()) return error.OutputTooSmall;
        return self.match(candidate, out);
    }

    fn match(self: *Matcher, candidate: []const u8, out: ?[]usize) !?Score {
        const text = try Utf8.init(candidate);
        const query = self.query.items;
        if (query.len == 0) return 0;
        if (query.len > candidate.len) return null;

        // Reject misses before allocating or running the scoring recurrence.
        var check = text.iterator();
        for (query) |wanted| {
            while (check.nextCodepoint()) |cp| {
                if (equal(cp, wanted, self.options)) break;
            } else return null;
        }
        const basename = if (self.options.prefer_basename) basenameStart(candidate) else candidate.len;
        if (query.len > budget / candidate.len) return self.greedy(text, basename, out);

        self.row.clearRetainingCapacity();
        try self.row.resize(self.gpa, query.len);
        @memset(self.row.items, .{});
        if (out != null) {
            self.trace.clearRetainingCapacity();
            try self.trace.ensureTotalCapacityPrecise(self.gpa, (query.len - 1) * candidate.len);
            self.trace.items.len = (query.len - 1) * candidate.len;
        }
        var best: Hit = .{};
        var it = text.iterator();
        var previous: ?u21 = null;
        var reachable: usize = 0;
        while (it.i < candidate.len) {
            const offset = it.i;
            const cp = it.nextCodepoint().?;
            const bonus = reward(previous, cp, offset >= basename);
            previous = cp;

            // Descending updates read the previous column at j-1, so one
            // candidate scalar cannot satisfy two query characters.
            var j = @min(reachable + 1, query.len);
            while (j != 0) {
                j -= 1;
                const cell = &self.row.items[j];
                const gap = better(cell.hit, -open_gap, cell.gap, -extend_gap);
                cell.* = .{ .gap = gap };
                if (!equal(cp, query[j], self.options)) continue;
                var value = bonus + @as(Score, @intFromBool(cp == query[j]));
                if (j != 0) {
                    const prefix = self.row.items[j - 1];
                    const prior = better(prefix.hit, consecutive, prefix.gap, 0);
                    if (prior.score == impossible) continue;
                    value += prior.score;
                    if (out != null) self.trace.items[(j - 1) * candidate.len + offset] = @intCast(prior.offset);
                }
                cell.hit = .{ .score = value, .offset = offset };
                if (j == reachable) reachable += 1;
                // Equal scores keep the earliest ending alignment.
                if (j + 1 == query.len and value > best.score) best = cell.hit;
            }
        }
        if (out) |indices| {
            var index = query.len - 1;
            indices[index] = best.offset;
            while (index > 0) {
                index -= 1;
                indices[index] = self.trace.items[index * candidate.len + indices[index + 1]];
            }
        }
        return best.score;
    }

    /// Beyond the DP budget, score the earliest subsequence in a linear
    /// pass. Saturate for arbitrarily large inputs instead of overflowing.
    fn greedy(self: *const Matcher, text: Utf8, basename: usize, out: ?[]usize) Score {
        var it = text.iterator();
        var previous: ?u21 = null;
        var total: Score = 0;
        for (self.query.items, 0..) |wanted, j| {
            var skipped = false;
            while (true) {
                const offset = it.i;
                const cp = it.nextCodepoint().?;
                if (equal(cp, wanted, self.options)) {
                    if (out) |indices| indices[j] = offset;
                    if (j != 0 and !skipped) total +|= consecutive;
                    total +|= reward(previous, cp, offset >= basename) + @as(Score, @intFromBool(cp == wanted));
                    previous = cp;
                    break;
                }
                if (j != 0) total -|= if (skipped) @as(Score, extend_gap) else open_gap;
                skipped = true;
                previous = cp;
            }
        }
        return total;
    }
};

fn equal(a: u21, b: u21, options: Options) bool {
    return a == b or (!options.case_sensitive and a < 128 and b < 128 and
        std.ascii.toLower(@intCast(a)) == std.ascii.toLower(@intCast(b)));
}

fn basenameStart(path: []const u8) usize {
    return if (std.mem.findLastAny(u8, path, "/\\")) |i| i + 1 else 0;
}

fn reward(previous: ?u21, cp: u21, basename: bool) Score {
    const base: Score = if (basename) 20 else 16;
    const prev = previous orelse return base + 10;
    return switch (prev) {
        '/', '\\' => base + 10,
        '_', '-', '.', ' ', '\t'...'\r' => base + 8,
        'a'...'z' => if (cp >= 'A' and cp <= 'Z') base + 8 else base,
        else => base,
    };
}

/// Prefer adjacency over a gap, and a shorter gap over a longer one on ties.
fn better(a: Hit, change_a: Score, b: Hit, change_b: Score) Hit {
    if (a.score != impossible and (b.score == impossible or a.score + change_a >= b.score + change_b))
        return .{ .score = a.score + change_a, .offset = a.offset };
    if (b.score == impossible) return .{};
    return .{ .score = b.score + change_b, .offset = b.offset };
}

const testing = std.testing;

test "empty query, misses, repeated characters and original UTF-8 offsets" {
    var matcher = Matcher.init(testing.allocator, .{});
    defer matcher.deinit();
    var out: [4]usize = undefined;
    try testing.expectEqual(0, (try matcher.positions("", &.{})).?);
    try testing.expectEqual(0, (try matcher.score("abc")).?);
    try matcher.setQuery("子学");
    try testing.expectEqual(2, matcher.queryLen());
    const path = "量子力学.tex";
    const score = (try matcher.score(path)).?;
    try testing.expectEqual(score, (try matcher.positions(path, &out)).?);
    try testing.expectEqualSlices(usize, &.{ 3, 9 }, out[0..2]);
    try testing.expectError(error.OutputTooSmall, matcher.positions(path, out[0..1]));
    try testing.expect(try matcher.score("") == null);
    try testing.expect(try matcher.score("学子") == null);
    try matcher.setQuery("aa");
    try testing.expect(try matcher.score("ba") == null);
    try testing.expect(try matcher.positions("a日a", &out) != null);
    try testing.expectEqualSlices(usize, &.{ 0, 4 }, out[0..2]);
    try matcher.setQuery("");
    try testing.expectEqual(0, (try matcher.score(path)).?);
}

test "only ASCII letters fold and invalid inputs never replace the query" {
    var matcher = Matcher.init(testing.allocator, .{});
    defer matcher.deinit();
    try matcher.setQuery("αz");
    try testing.expectError(error.InvalidUtf8, matcher.setQuery("ab\xe2\x82"));
    try testing.expectError(error.InvalidUtf8, matcher.score("αz\xff"));
    try testing.expect(try matcher.score("Αz") == null);
    try testing.expect((try matcher.score("αz")).? > (try matcher.score("αZ")).?);
    try matcher.setQuery("é");
    try testing.expect(try matcher.score("e\u{301}") == null);

    var sensitive = Matcher.init(testing.allocator, .{ .case_sensitive = true });
    defer sensitive.deinit();
    try sensitive.setQuery("readme");
    try testing.expect(try sensitive.score("README.md") == null);
    try testing.expect(try sensitive.score("readme.md") != null);
}

test "reward compact matches and component, word and camel-case boundaries" {
    var matcher = Matcher.init(testing.allocator, .{});
    defer matcher.deinit();
    try matcher.setQuery("sel");
    try testing.expect((try matcher.score("src/selection.zig")).? > (try matcher.score("src/some_editing_layer.zig")).?);
    try matcher.setQuery("view");
    try testing.expect((try matcher.score("src/view.zig")).? > (try matcher.score("src/preview.zig")).?);
    try matcher.setQuery("sm");
    for ([_][]const u8{ "selection_model", "selection-model", "selection model", "SelectionModel" }) |candidate| {
        try testing.expect((try matcher.score(candidate)).? > (try matcher.score("selectionxmodel")).?);
    }
    try testing.expect((try matcher.score("sxxm")).? > (try matcher.score("sxxxxm")).?);
}

test "a better later alignment wins; tied alignments end as early as possible" {
    var matcher = Matcher.init(testing.allocator, .{});
    defer matcher.deinit();
    var out: [3]usize = undefined;
    try matcher.setQuery("abc");
    const path = "a___b___c___abc";
    try testing.expectEqual((try matcher.score(path)).?, (try matcher.positions(path, &out)).?);
    try testing.expectEqualSlices(usize, &.{ 12, 13, 14 }, &out);
    _ = try matcher.positions("abc/abc", &out);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, &out);
    try testing.expectEqual(try matcher.score("src/abc.zig"), try matcher.score("src/abc/config.zig"));

    var paths = Matcher.init(testing.allocator, .{ .prefer_basename = true });
    defer paths.deinit();
    try paths.setQuery("abc");
    try testing.expect((try paths.score("src/abc.zig")).? > (try paths.score("src/abc/config.zig")).?);
    for ([_][]const u8{ "abc/abc", "abc\\abc" }) |candidate| {
        _ = try paths.positions(candidate, &out);
        try testing.expectEqualSlices(usize, &.{ 4, 5, 6 }, &out);
    }
}

// Enumerate alignments independently of the DP. For short ASCII inputs a
// byte index is also a scalar index; score gaps directly from their lengths.
fn alignmentScore(text: []const u8, positions: []const usize) Score {
    var total: Score = 0;
    for (positions, 0..) |at, i| {
        total += reward(if (at == 0) null else text[at - 1], text[at], false) + 1;
        if (i > 0) {
            const gap = at - positions[i - 1] - 1;
            if (gap == 0) {
                total += consecutive;
            } else {
                total -= open_gap + @as(Score, @intCast(gap - 1)) * extend_gap;
            }
        }
    }
    return total;
}

fn exhaustive(text: []const u8, query: []const u8, picked: []usize, depth: usize) ?Score {
    if (depth == query.len) return alignmentScore(text, picked);
    const start = if (depth == 0) 0 else picked[depth - 1] + 1;
    var best: ?Score = null;
    for (start..text.len) |at| {
        if (text[at] != query[depth]) continue;
        picked[depth] = at;
        const value = exhaustive(text, query, picked, depth + 1) orelse continue;
        if (best == null or value > best.?) best = value;
    }
    return best;
}

test "rolling scores and recovered alignments agree with exhaustive search on short inputs" {
    var matcher = Matcher.init(testing.allocator, .{});
    defer matcher.deinit();
    var text: [6]u8 = undefined;
    var out: [3]usize = undefined;
    for ([_][]const u8{ "a", "ab", "aa", "aba", "bab", "aaa", "a_b" }) |query| {
        try matcher.setQuery(query);
        for (0..729) |number| {
            var digits = number;
            for (&text) |*c| {
                c.* = "ab_"[digits % 3];
                digits /= 3;
            }
            var picked: [3]usize = undefined;
            const expected = exhaustive(&text, query, picked[0..query.len], 0);
            try testing.expectEqual(expected, try matcher.score(&text));
            try testing.expectEqual(expected, try matcher.positions(&text, &out));
            if (expected) |value| {
                for (query, 0..) |c, i| {
                    try testing.expect(out[i] < text.len);
                    try testing.expectEqual(c, text[out[i]]);
                    if (i > 0) try testing.expect(out[i - 1] < out[i]);
                }
                try testing.expectEqual(value, alignmentScore(&text, out[0..query.len]));
            }
        }
    }
}

test "oversized alignments use a linear fallback without allocating a score or traceback table" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var matcher = Matcher.init(failing.allocator(), .{});
    defer matcher.deinit();
    const query: [257]u8 = @splat('a');
    try matcher.setQuery(&query);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var candidate: [600]u8 = @splat('a');
    @memcpy(candidate[1..4], "日");
    var out: [query.len]usize = undefined;
    const score = (try matcher.score(&candidate)).?;
    try testing.expectEqual(score, (try matcher.positions(&candidate, &out)).?);
    try testing.expectEqual(0, out[0]);
    for (out[1..], 1..) |offset, i| try testing.expectEqual(i + 3, offset);
    try testing.expect(try matcher.score(candidate[0..257]) == null);
}

test "reuse scratch storage and keep the previous query after allocation failure" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var matcher = Matcher.init(failing.allocator(), .{});
    defer matcher.deinit();
    var query = [_]u8{ 'e', 'd' };
    try matcher.setQuery(&query);
    query[0] = 'x';
    var out: [2]usize = undefined;
    const candidate = "src/editor.zig";
    const score = (try matcher.positions(candidate, &out)).?;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectEqual(score, (try matcher.score(candidate)).?);
    try testing.expectEqual(score, (try matcher.positions(candidate, &out)).?);
    const large: [1024]u8 = @splat('a');
    try testing.expectError(error.OutOfMemory, matcher.setQuery(&large));
    try testing.expectEqual(score, (try matcher.positions(candidate, &out)).?);
    try testing.expectEqualSlices(usize, &.{ 4, 5 }, &out);
}
