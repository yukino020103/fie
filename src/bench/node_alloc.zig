const std = @import("std");
const Node = @import("fie").rope.Node;
const Pool = std.heap.MemoryPool(Node);

const backing = std.heap.smp_allocator;
const SampleCount = 10;
const Backend = enum { direct, pooled };

pub fn main(init: std.process.Init) !void {
    const scratch = init.arena.allocator();
    const args = try init.minimal.args.toSlice(scratch);
    const live_nodes = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 16_384;
    const rounds = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 64;
    if (args.len > 3 or live_nodes < 2 or rounds == 0) {
        std.debug.print("usage: zig build bench-node-alloc -- [live-nodes >= 2] [rounds >= 1]\n", .{});
        return error.InvalidArguments;
    }
    const slots = try scratch.alloc(*Node, live_nodes);

    const fresh = try compare(measureFresh, init.io, slots, rounds, live_nodes);
    const reuse = try compare(measureReuse, init.io, slots, rounds, live_nodes / 2);

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.Writer.init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_writer.interface;
    try out.print(
        "Node: {d} bytes; backing: std.heap.smp_allocator; live nodes: {d}; rounds/sample: {d}\n" ++
            "Median of {d} samples, ns per create/destroy pair (lower is better)\n\n",
        .{ @sizeOf(Node), live_nodes, rounds, SampleCount },
    );
    try out.print("{s:<18} {s:>12} {s:>12}\n", .{ "Workload", "Direct", "MemoryPool" });
    try out.print("{s:<18} {d:>12.2} {d:>12.2}\n", .{ "Fresh fill/drain", fresh[0], fresh[1] });
    try out.print("{s:<18} {d:>12.2} {d:>12.2}\n", .{ "Warm replace half", reuse[0], reuse[1] });
    try out.flush();
}

fn compare(
    comptime measure: anytype,
    io: std.Io,
    slots: []*Node,
    rounds: usize,
    pairs_per_round: usize,
) ![2]f64 {
    var direct: [SampleCount]i96 = undefined;
    var pooled: [SampleCount]i96 = undefined;
    for (&direct, &pooled, 0..) |*d, *p, i| {
        if (i % 2 == 0) {
            d.* = try measure(.direct, io, slots, rounds);
            p.* = try measure(.pooled, io, slots, rounds);
        } else {
            p.* = try measure(.pooled, io, slots, rounds);
            d.* = try measure(.direct, io, slots, rounds);
        }
    }
    std.mem.sort(i96, &direct, {}, std.sort.asc(i96));
    std.mem.sort(i96, &pooled, {}, std.sort.asc(i96));
    const pairs = @as(f64, @floatFromInt(rounds)) * @as(f64, @floatFromInt(pairs_per_round));
    return .{
        median(&direct) / pairs,
        median(&pooled) / pairs,
    };
}

fn median(sorted: []const i96) f64 {
    const low = sorted[(sorted.len - 1) / 2];
    const high = sorted[sorted.len / 2];
    return (@as(f64, @floatFromInt(low)) + @as(f64, @floatFromInt(high))) / 2;
}

fn measureFresh(comptime backend: Backend, io: std.Io, slots: []*Node, rounds: usize) !i96 {
    // Each round starts with an empty pool and includes its backing slab teardown.
    const start = std.Io.Clock.awake.now(io);
    for (0..rounds) |_| {
        var pool: Pool = .empty;
        defer if (backend == .pooled) pool.deinit(backing);
        try fill(backend, &pool, slots);
        drain(backend, &pool, slots);
    }
    return start.untilNow(io, .awake).toNanoseconds();
}

fn measureReuse(comptime backend: Backend, io: std.Io, slots: []*Node, rounds: usize) !i96 {
    var pool: Pool = .empty;
    defer if (backend == .pooled) pool.deinit(backing);
    const replaced = slots[0 .. slots.len / 2];
    const retained = slots[replaced.len..];
    try fill(backend, &pool, retained);
    defer drain(backend, &pool, retained);
    try fill(backend, &pool, replaced);

    const start = std.Io.Clock.awake.now(io);
    for (0..rounds) |_| {
        drain(backend, &pool, replaced);
        try fill(backend, &pool, replaced);
    }
    const elapsed = start.untilNow(io, .awake).toNanoseconds();
    drain(backend, &pool, replaced);
    return elapsed;
}

fn fill(comptime backend: Backend, pool: *Pool, slots: []*Node) !void {
    var filled: usize = 0;
    errdefer drain(backend, pool, slots[0..filled]);
    while (filled < slots.len) : (filled += 1) {
        slots[filled] = switch (backend) {
            .direct => try backing.create(Node),
            .pooled => try pool.create(backing),
        };
    }
    // Make the allocated pointers escape without timing any rope/node initialization.
    std.mem.doNotOptimizeAway(slots.ptr);
}

fn drain(comptime backend: Backend, pool: *Pool, slots: []*Node) void {
    for (slots) |node| switch (backend) {
        .direct => backing.destroy(node),
        .pooled => pool.destroy(node),
    };
}
