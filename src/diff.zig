const std = @import("std");
const Allocator = std.mem.Allocator;

/// A run of changed lines: old lines [old_start, old_end) became new lines [new_start, new_end).
pub const Hunk = struct {
    old_start: usize,
    old_end: usize,
    new_start: usize,
    new_end: usize,
};

/// Myers diff (linear-space, middle-snake recursion) of `old_len` old lines against
/// `new_len` new lines, where `ctx.eql(i, j)` tells whether old line i equals new line j.
/// Returns hunks in ascending order, non-overlapping, adjacent ones merged, owned by the
/// caller (free with gpa). Returns null when the edit distance D exceeds `max_cost`.
pub fn lines(gpa: Allocator, ctx: anytype, old_len: usize, new_len: usize, max_cost: usize) !?[]Hunk {
    const Solver = solver(@TypeOf(ctx));
    const max_d = (old_len + new_len + 1) / 2;
    const size = 2 * max_d + 2;
    const vf = try gpa.alloc(isize, size);
    defer gpa.free(vf);
    const vb = try gpa.alloc(isize, size);
    defer gpa.free(vb);

    var state = Solver{
        .gpa = gpa,
        .ctx = ctx,
        .old_len = old_len,
        .new_len = new_len,
        .max_cost = max_cost,
        .vf = vf,
        .vb = vb,
    };
    defer state.hunks.deinit(gpa);
    if (!try state.compare(0, old_len, 0, new_len)) return null;

    var count: usize = 0;
    for (state.hunks.items) |hunk| {
        if (count > 0) {
            const last = &state.hunks.items[count - 1];
            if (last.old_end == hunk.old_start and last.new_end == hunk.new_start) {
                last.old_end = hunk.old_end;
                last.new_end = hunk.new_end;
                continue;
            }
        }
        state.hunks.items[count] = hunk;
        count += 1;
    }
    state.hunks.shrinkRetainingCapacity(count);
    return try state.hunks.toOwnedSlice(gpa);
}

fn solver(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        const Split = struct { x: usize, y: usize };

        gpa: Allocator,
        ctx: Ctx,
        old_len: usize,
        new_len: usize,
        max_cost: usize,
        cost: usize = 0,
        vf: []isize,
        vb: []isize,
        hunks: std.ArrayList(Hunk) = .empty,

        fn compare(self: *Self, old_lo_in: usize, old_hi_in: usize, new_lo_in: usize, new_hi_in: usize) !bool {
            var old_lo = old_lo_in;
            var old_hi = old_hi_in;
            var new_lo = new_lo_in;
            var new_hi = new_hi_in;

            while (old_lo < old_hi and new_lo < new_hi and self.ctx.eql(old_lo, new_lo)) {
                old_lo += 1;
                new_lo += 1;
            }
            while (old_lo < old_hi and new_lo < new_hi and self.ctx.eql(old_hi - 1, new_hi - 1)) {
                old_hi -= 1;
                new_hi -= 1;
            }

            const old_rem = old_hi - old_lo;
            const new_rem = new_hi - new_lo;
            if (old_rem == 0 or new_rem == 0) {
                if (old_rem == 0 and new_rem == 0) return true;
                if (old_rem + new_rem > self.max_cost - self.cost) return false;
                self.cost += old_rem + new_rem;
                try self.hunks.append(self.gpa, .{
                    .old_start = old_lo,
                    .old_end = old_hi,
                    .new_start = new_lo,
                    .new_end = new_hi,
                });
                return true;
            }

            const split = self.bisect(old_lo, old_hi, new_lo, new_hi) orelse return false;
            const old_mid = old_lo + split.x;
            const new_mid = new_lo + split.y;
            if (!try self.compare(old_lo, old_mid, new_lo, new_mid)) return false;
            return self.compare(old_mid, old_hi, new_mid, new_hi);
        }

        fn bisect(self: *Self, old_lo: usize, old_hi: usize, new_lo: usize, new_hi: usize) ?Split {
            const n = old_hi - old_lo;
            const m = new_hi - new_lo;
            const ni: isize = @intCast(n);
            const mi: isize = @intCast(m);
            const delta = ni - mi;
            const max_d = (n + m + 1) / 2;
            const remaining = self.max_cost - self.cost;
            const search_max = @min(max_d, remaining / 2 + remaining % 2);
            const off: isize = @intCast(max_d);

            self.vf[@intCast(off + 1)] = 0;
            self.vb[@intCast(off + 1)] = 0;

            var d: usize = 0;
            while (d <= search_max) : (d += 1) {
                const dd: isize = @intCast(d);
                const odd = delta & 1 != 0;

                var k: isize = -dd;
                while (k <= dd) : (k += 2) {
                    var x: isize = undefined;
                    if (k == -dd) {
                        const src = self.vf[@intCast(off + k + 1)];
                        x = if (src >= 0) src else -1;
                    } else if (k == dd) {
                        const src = self.vf[@intCast(off + k - 1)];
                        x = if (src >= 0) src + 1 else -1;
                    } else {
                        const a = self.vf[@intCast(off + k - 1)];
                        const b = self.vf[@intCast(off + k + 1)];
                        if (a < 0 and b < 0) {
                            x = -1;
                        } else if (a < 0) {
                            x = b;
                        } else if (b < 0) {
                            x = a + 1;
                        } else if (a < b) {
                            x = b;
                        } else {
                            x = a + 1;
                        }
                    }
                    const idx: usize = @intCast(off + k);
                    if (x < 0 or x > ni) {
                        self.vf[idx] = -1;
                        continue;
                    }
                    const y = x - k;
                    if (y < 0 or y > mi) {
                        self.vf[idx] = -1;
                        continue;
                    }
                    var ux: usize = @intCast(x);
                    var uy: usize = @intCast(y);
                    while (ux < n and uy < m and self.ctx.eql(old_lo + ux, new_lo + uy)) {
                        ux += 1;
                        uy += 1;
                    }
                    const xf: isize = @intCast(ux);
                    self.vf[idx] = xf;
                    if (odd and d > 0) {
                        const kp = delta - k;
                        const abs_kp = if (kp < 0) -kp else kp;
                        if (abs_kp <= dd - 1) {
                            const bval = self.vb[@intCast(off + kp)];
                            if (bval >= 0 and xf + bval >= ni) return .{ .x = ux, .y = uy };
                        }
                    }
                }

                var sk: isize = -dd;
                while (sk <= dd) : (sk += 2) {
                    var x: isize = undefined;
                    if (sk == -dd) {
                        const src = self.vb[@intCast(off + sk + 1)];
                        x = if (src >= 0) src else -1;
                    } else if (sk == dd) {
                        const src = self.vb[@intCast(off + sk - 1)];
                        x = if (src >= 0) src + 1 else -1;
                    } else {
                        const a = self.vb[@intCast(off + sk - 1)];
                        const b = self.vb[@intCast(off + sk + 1)];
                        if (a < 0 and b < 0) {
                            x = -1;
                        } else if (a < 0) {
                            x = b;
                        } else if (b < 0) {
                            x = a + 1;
                        } else if (a < b) {
                            x = b;
                        } else {
                            x = a + 1;
                        }
                    }
                    const idx: usize = @intCast(off + sk);
                    if (x < 0 or x > ni) {
                        self.vb[idx] = -1;
                        continue;
                    }
                    const y = x - sk;
                    if (y < 0 or y > mi) {
                        self.vb[idx] = -1;
                        continue;
                    }
                    var ux: usize = @intCast(x);
                    var uy: usize = @intCast(y);
                    while (ux < n and uy < m and self.ctx.eql(old_hi - 1 - ux, new_hi - 1 - uy)) {
                        ux += 1;
                        uy += 1;
                    }
                    const xb: isize = @intCast(ux);
                    self.vb[idx] = xb;
                    if (!odd) {
                        const kf = delta - sk;
                        const abs_kf = if (kf < 0) -kf else kf;
                        if (abs_kf <= dd) {
                            const fval = self.vf[@intCast(off + kf)];
                            if (fval >= 0 and fval + xb >= ni) {
                                const yf = fval - kf;
                                return .{ .x = @intCast(fval), .y = @intCast(yf) };
                            }
                        }
                    }
                }
            }
            return null;
        }
    };
}

const StrCtx = struct {
    old: []const []const u8,
    new: []const []const u8,

    fn eql(self: @This(), i: usize, j: usize) bool {
        return std.mem.eql(u8, self.old[i], self.new[j]);
    }
};

fn diffLines(gpa: Allocator, old: []const []const u8, new: []const []const u8, max_cost: usize) !?[]Hunk {
    return lines(gpa, StrCtx{ .old = old, .new = new }, old.len, new.len, max_cost);
}

fn optimalDistance(gpa: Allocator, old: []const []const u8, new: []const []const u8) !usize {
    var prev = try gpa.alloc(usize, new.len + 1);
    defer gpa.free(prev);
    var cur = try gpa.alloc(usize, new.len + 1);
    defer gpa.free(cur);
    @memset(prev, 0);
    for (old) |o| {
        cur[0] = 0;
        for (new, 0..) |n, j| {
            cur[j + 1] = if (std.mem.eql(u8, o, n)) prev[j] + 1 else @max(prev[j + 1], cur[j]);
        }
        const tmp = prev;
        prev = cur;
        cur = tmp;
    }
    return old.len + new.len - 2 * prev[new.len];
}

test "identical lines produce no hunks" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "b", "c" };
    const got = (try diffLines(gpa, &old, &old, 0)).?;
    defer gpa.free(got);
    try std.testing.expectEqual(@as(usize, 0), got.len);
}

test "all different lines become one hunk" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "b" };
    const new = [_][]const u8{ "x", "y", "z" };
    const got = (try diffLines(gpa, &old, &new, 5)).?;
    defer gpa.free(got);
    try std.testing.expectEqualSlices(Hunk, &.{.{ .old_start = 0, .old_end = 2, .new_start = 0, .new_end = 3 }}, got);
}

test "insertions" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "c" };
    const new = [_][]const u8{ "a", "b", "c" };
    const got = (try diffLines(gpa, &old, &new, 1)).?;
    defer gpa.free(got);
    try std.testing.expectEqualSlices(Hunk, &.{.{ .old_start = 1, .old_end = 1, .new_start = 1, .new_end = 2 }}, got);
}

test "deletions" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "b", "c" };
    const new = [_][]const u8{ "a", "c" };
    const got = (try diffLines(gpa, &old, &new, 1)).?;
    defer gpa.free(got);
    try std.testing.expectEqualSlices(Hunk, &.{.{ .old_start = 1, .old_end = 2, .new_start = 1, .new_end = 1 }}, got);
}

test "changes at both ends keep the middle untouched" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "b", "c", "d", "e" };
    const new = [_][]const u8{ "A", "b", "c", "d", "E" };
    const got = (try diffLines(gpa, &old, &new, 4)).?;
    defer gpa.free(got);
    try std.testing.expectEqualSlices(Hunk, &.{
        .{ .old_start = 0, .old_end = 1, .new_start = 0, .new_end = 1 },
        .{ .old_start = 4, .old_end = 5, .new_start = 4, .new_end = 5 },
    }, got);
}

test "interleaved changes" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g" };
    const new = [_][]const u8{ "a", "B", "c", "D", "e", "F", "g" };
    const got = (try diffLines(gpa, &old, &new, 6)).?;
    defer gpa.free(got);
    try std.testing.expectEqualSlices(Hunk, &.{
        .{ .old_start = 1, .old_end = 2, .new_start = 1, .new_end = 2 },
        .{ .old_start = 3, .old_end = 4, .new_start = 3, .new_end = 4 },
        .{ .old_start = 5, .old_end = 6, .new_start = 5, .new_end = 6 },
    }, got);
}

test "empty old or new" {
    const gpa = std.testing.allocator;
    const some = [_][]const u8{ "a", "b" };
    const none: []const []const u8 = &.{};

    const inserted = (try diffLines(gpa, none, &some, 2)).?;
    defer gpa.free(inserted);
    try std.testing.expectEqualSlices(Hunk, &.{.{ .old_start = 0, .old_end = 0, .new_start = 0, .new_end = 2 }}, inserted);

    const deleted = (try diffLines(gpa, &some, none, 2)).?;
    defer gpa.free(deleted);
    try std.testing.expectEqualSlices(Hunk, &.{.{ .old_start = 0, .old_end = 2, .new_start = 0, .new_end = 0 }}, deleted);

    const both = (try diffLines(gpa, none, none, 0)).?;
    defer gpa.free(both);
    try std.testing.expectEqual(@as(usize, 0), both.len);
}

test "max_cost caps the edit distance" {
    const gpa = std.testing.allocator;
    const old = [_][]const u8{ "a", "b", "c" };
    const new = [_][]const u8{ "x", "y", "z" };
    try std.testing.expect((try diffLines(gpa, &old, &new, 5)) == null);
    const got = (try diffLines(gpa, &old, &new, 6)).?;
    defer gpa.free(got);
    try std.testing.expectEqualSlices(Hunk, &.{.{ .old_start = 0, .old_end = 3, .new_start = 0, .new_end = 3 }}, got);
}

test "randomized hunks match a full edit script and the optimal distance" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xd1ff);
    const random = prng.random();
    const alphabet = [_][]const u8{ "a", "b", "c" };
    var old: [8][]const u8 = undefined;
    var new: [8][]const u8 = undefined;
    for (0..200) |_| {
        const old_len = random.uintLessThan(usize, 8);
        const new_len = random.uintLessThan(usize, 8);
        for (old[0..old_len]) |*line| line.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        for (new[0..new_len]) |*line| line.* = alphabet[random.uintLessThan(usize, alphabet.len)];

        const hunks = (try diffLines(gpa, old[0..old_len], new[0..new_len], old_len + new_len)) orelse return error.UnexpectedNull;
        defer gpa.free(hunks);
        const expected_d = try optimalDistance(gpa, old[0..old_len], new[0..new_len]);
        try std.testing.expect(hunks.len <= @max(old_len, new_len) + 1);

        var changed: usize = 0;
        var cursor_old: usize = 0;
        var result: std.ArrayList([]const u8) = .empty;
        defer result.deinit(gpa);
        for (hunks, 0..) |hunk, index| {
            try std.testing.expect(hunk.old_start <= hunk.old_end);
            try std.testing.expect(hunk.old_end <= old_len);
            try std.testing.expect(hunk.new_start <= hunk.new_end);
            try std.testing.expect(hunk.new_end <= new_len);
            try std.testing.expect(hunk.old_end > hunk.old_start or hunk.new_end > hunk.new_start);
            if (index > 0) {
                const prev = hunks[index - 1];
                try std.testing.expect(prev.old_end <= hunk.old_start);
                try std.testing.expect(prev.new_end <= hunk.new_start);
                try std.testing.expect(!(prev.old_end == hunk.old_start and prev.new_end == hunk.new_start));
            }
            try result.appendSlice(gpa, old[cursor_old..hunk.old_start]);
            try result.appendSlice(gpa, new[hunk.new_start..hunk.new_end]);
            cursor_old = hunk.old_end;
            changed += (hunk.old_end - hunk.old_start) + (hunk.new_end - hunk.new_start);
        }
        try result.appendSlice(gpa, old[cursor_old..old_len]);
        try std.testing.expectEqual(new_len, result.items.len);
        for (result.items, new[0..new_len]) |got_line, want_line| try std.testing.expectEqualStrings(want_line, got_line);
        try std.testing.expectEqual(expected_d, changed);
    }
}
