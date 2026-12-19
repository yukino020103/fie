const std = @import("std");
const Stats = @import("report.zig").Stats;

pub const Value = struct {
    stats: Stats,
    peak_kib: ?usize = null,
    retained_text_bytes: ?usize = null,
    overhead_bytes: ?usize = null,
    informational: bool = false,
};

pub const Direction = enum { faster, equal, slower };

pub const Change = struct {
    name: []const u8,
    before: Value,
    after: Value,
    median_delta_ns: f64,
    median_delta_percent: ?f64,
    p95_delta_ns: f64,
    p95_delta_percent: ?f64,
    mad_delta_ns: f64,
    mad_delta_percent: ?f64,
    peak_kib_delta: ?i64 = null,
    retained_text_bytes_delta: ?i64 = null,
    overhead_bytes_delta: ?i64 = null,
    direction: Direction,
    /// Median ± MAD bands overlap. Descriptive only; never a significance test.
    mad_overlap: bool,
};

pub const DeltaError = error{DeltaOverflow};

fn percent(before: f64, delta: f64) ?f64 {
    if (before == 0) return null;
    const value = 100 * delta / before;
    return if (std.math.isFinite(value)) value else null;
}

fn difference(before: f64, after: f64) DeltaError!f64 {
    const delta = after - before;
    if (!std.math.isFinite(delta)) return error.DeltaOverflow;
    return delta;
}

fn signed(before: ?usize, after: ?usize) DeltaError!?i64 {
    const old = before orelse return null;
    const new = after orelse return null;
    const magnitude = if (new >= old) new - old else old - new;
    if (magnitude > std.math.maxInt(i64)) return error.DeltaOverflow;
    const value: i64 = @intCast(magnitude);
    return if (new >= old) value else -value;
}

pub fn change(name: []const u8, before: Value, after: Value) DeltaError!Change {
    const median = try difference(before.stats.median, after.stats.median);
    const p95 = try difference(before.stats.p95, after.stats.p95);
    const mad = try difference(before.stats.mad, after.stats.mad);
    return .{
        .name = name,
        .before = before,
        .after = after,
        .median_delta_ns = median,
        .median_delta_percent = percent(before.stats.median, median),
        .p95_delta_ns = p95,
        .p95_delta_percent = percent(before.stats.p95, p95),
        .mad_delta_ns = mad,
        .mad_delta_percent = percent(before.stats.mad, mad),
        .peak_kib_delta = try signed(before.peak_kib, after.peak_kib),
        .retained_text_bytes_delta = try signed(before.retained_text_bytes, after.retained_text_bytes),
        .overhead_bytes_delta = try signed(before.overhead_bytes, after.overhead_bytes),
        .direction = if (median < 0) .faster else if (median > 0) .slower else .equal,
        .mad_overlap = @abs(median) <= before.stats.mad + after.stats.mad,
    };
}

fn informational(c: Change) bool {
    return c.before.informational or c.after.informational;
}

fn precedes(_: void, a: Change, b: Change) bool {
    const ai = informational(a);
    const bi = informational(b);
    if (ai != bi) return !ai;
    if (a.median_delta_ns != b.median_delta_ns) return a.median_delta_ns > b.median_delta_ns;
    if (a.p95_delta_ns != b.p95_delta_ns) return a.p95_delta_ns > b.p95_delta_ns;
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn rank(changes: []Change) void {
    std.mem.sort(Change, changes, {}, precedes);
}

fn printPercent(value: ?f64) void {
    if (value) |v| std.debug.print("{d:.2}%", .{v}) else std.debug.print("n/a", .{});
}

pub fn print(changes: []const Change) void {
    for (changes) |c| {
        std.debug.print("{s}{s} n={d} {s}: median {d:.2} -> {d:.2} ({d:.2}, ", .{
            c.name,                if (informational(c)) " [informational]" else "", c.before.stats.n,
            @tagName(c.direction), c.before.stats.median,                            c.after.stats.median,
            c.median_delta_ns,
        });
        printPercent(c.median_delta_percent);
        std.debug.print(") p95 {d:.2} -> {d:.2} MAD {d:.2} -> {d:.2}", .{
            c.before.stats.p95, c.after.stats.p95, c.before.stats.mad, c.after.stats.mad,
        });
        if (c.direction != .equal and c.mad_overlap) std.debug.print(" [MAD overlap]", .{});
        if (c.peak_kib_delta) |d| std.debug.print(" peak delta {d} KiB", .{d});
        if (c.retained_text_bytes_delta) |d| std.debug.print(" retained delta {d} B", .{d});
        if (c.overhead_bytes_delta) |d| std.debug.print(" overhead delta {d} B", .{d});
        std.debug.print("\n", .{});
    }
}

test "equal measurements give zero deltas and equal direction" {
    const value: Value = .{ .stats = .{ .n = 5, .median = 100, .p95 = 120, .mad = 5 } };
    const c = try change("fie", value, value);
    try std.testing.expectEqual(@as(f64, 0), c.median_delta_ns);
    try std.testing.expectEqual(@as(f64, 0), c.median_delta_percent.?);
    try std.testing.expectEqual(@as(f64, 0), c.p95_delta_ns);
    try std.testing.expectEqual(@as(f64, 0), c.p95_delta_percent.?);
    try std.testing.expectEqual(@as(f64, 0), c.mad_delta_ns);
    try std.testing.expectEqual(@as(f64, 0), c.mad_delta_percent.?);
    try std.testing.expectEqual(Direction.equal, c.direction);
}

test "slower and faster deltas have signs, percentages and direction" {
    const slower = try change("save", .{ .stats = .{ .n = 5, .median = 100, .p95 = 120, .mad = 5 } }, .{
        .stats = .{ .n = 5, .median = 110, .p95 = 150, .mad = 8 },
    });
    try std.testing.expectEqual(@as(f64, 10), slower.median_delta_ns);
    try std.testing.expectEqual(@as(f64, 10), slower.median_delta_percent.?);
    try std.testing.expectEqual(@as(f64, 30), slower.p95_delta_ns);
    try std.testing.expectEqual(@as(f64, 25), slower.p95_delta_percent.?);
    try std.testing.expectEqual(@as(f64, 3), slower.mad_delta_ns);
    try std.testing.expectEqual(@as(f64, 60), slower.mad_delta_percent.?);
    try std.testing.expectEqual(Direction.slower, slower.direction);

    const faster = try change("save", .{ .stats = .{ .n = 5, .median = 100, .p95 = 100, .mad = 10 } }, .{
        .stats = .{ .n = 5, .median = 90, .p95 = 90, .mad = 5 },
    });
    try std.testing.expectEqual(@as(f64, -10), faster.median_delta_ns);
    try std.testing.expectEqual(@as(f64, -10), faster.median_delta_percent.?);
    try std.testing.expectEqual(@as(f64, -10), faster.p95_delta_ns);
    try std.testing.expectEqual(@as(f64, -10), faster.p95_delta_percent.?);
    try std.testing.expectEqual(@as(f64, -5), faster.mad_delta_ns);
    try std.testing.expectEqual(@as(f64, -50), faster.mad_delta_percent.?);
    try std.testing.expectEqual(Direction.faster, faster.direction);
}

test "overlapping median ± MAD bands are flagged noisy without hiding direction" {
    const touching = try change("row", .{ .stats = .{ .n = 5, .median = 100, .p95 = 120, .mad = 10 } }, .{
        .stats = .{ .n = 5, .median = 120, .p95 = 140, .mad = 10 },
    });
    try std.testing.expect(touching.mad_overlap);
    try std.testing.expectEqual(Direction.slower, touching.direction);

    const separated = try change("row", .{ .stats = .{ .n = 5, .median = 100, .p95 = 120, .mad = 10 } }, .{
        .stats = .{ .n = 5, .median = 121, .p95 = 140, .mad = 10 },
    });
    try std.testing.expect(!separated.mad_overlap);
}

test "zero denominators leave percentages unavailable" {
    const c = try change("zero", .{ .stats = .{ .n = 1, .median = 0, .p95 = 0, .mad = 0 } }, .{
        .stats = .{ .n = 1, .median = 10, .p95 = 12, .mad = 1 },
    });
    try std.testing.expectEqual(@as(f64, 10), c.median_delta_ns);
    try std.testing.expectEqual(@as(?f64, null), c.median_delta_percent);
    try std.testing.expectEqual(@as(?f64, null), c.p95_delta_percent);
    try std.testing.expectEqual(@as(?f64, null), c.mad_delta_percent);
}

test "memory deltas are signed after minus before and absent when either side lacks a value" {
    const c = try change("native", .{
        .stats = .{ .n = 3, .median = 10, .p95 = 12, .mad = 1 },
        .peak_kib = 100,
        .retained_text_bytes = 1000,
        .overhead_bytes = 50,
    }, .{
        .stats = .{ .n = 3, .median = 10, .p95 = 12, .mad = 1 },
        .peak_kib = 150,
        .retained_text_bytes = 900,
        .overhead_bytes = null,
    });
    try std.testing.expectEqual(@as(?i64, 50), c.peak_kib_delta);
    try std.testing.expectEqual(@as(?i64, -100), c.retained_text_bytes_delta);
    try std.testing.expectEqual(@as(?i64, null), c.overhead_bytes_delta);

    const only_after = try change("native", .{ .stats = .{ .n = 1, .median = 1, .p95 = 1, .mad = 0 }, .retained_text_bytes = null }, .{
        .stats = .{ .n = 1, .median = 1, .p95 = 1, .mad = 0 },
        .retained_text_bytes = 20,
    });
    try std.testing.expectEqual(@as(?i64, null), only_after.retained_text_bytes_delta);
}

test "rank orders non-informational rows before informational by median, p95 and name" {
    const before: Value = .{ .stats = .{ .n = 1, .median = 100, .p95 = 100, .mad = 0 } };
    const first: Value = .{ .stats = .{ .n = 1, .median = 110, .p95 = 120, .mad = 0 } };
    const slower = try change("slower", before, .{ .stats = .{ .n = 1, .median = 110, .p95 = 120, .mad = 0 } });
    const faster = try change("faster", before, .{ .stats = .{ .n = 1, .median = 95, .p95 = 100, .mad = 0 } });
    const p95_hi = try change("b-p95", before, .{ .stats = .{ .n = 1, .median = 110, .p95 = 130, .mad = 0 } });
    const name_tie = try change("c-tie", before, first);
    const reference = try change("reference", before, .{
        .stats = .{ .n = 2, .median = 200, .p95 = 200, .mad = 0 },
        .informational = true,
    });
    var rows = [_]Change{ reference, slower, faster, p95_hi, name_tie };
    rank(&rows);
    const expected = [_][]const u8{ "b-p95", "c-tie", "slower", "faster", "reference" };
    for (rows, expected) |row, name| try std.testing.expectEqualStrings(name, row.name);
}

test "extreme signed deltas fail without overflowing" {
    const base: Value = .{ .stats = .{ .n = 1, .median = 1, .p95 = 1, .mad = 0 } };
    const zero_memory: Value = .{ .stats = base.stats, .peak_kib = 0 };
    const huge_after: Value = .{
        .stats = base.stats,
        .peak_kib = std.math.maxInt(i64) + 2,
    };
    try std.testing.expectError(error.DeltaOverflow, change("memory", zero_memory, huge_after));
    try std.testing.expectError(error.DeltaOverflow, change("memory", huge_after, zero_memory));

    const huge_before: Value = .{ .stats = .{ .n = 1, .median = 1e308, .p95 = 1, .mad = 0 } };
    const huge_end: Value = .{ .stats = .{ .n = 1, .median = -1e308, .p95 = 1, .mad = 0 } };
    try std.testing.expectError(error.DeltaOverflow, change("time", huge_end, huge_before));
}
