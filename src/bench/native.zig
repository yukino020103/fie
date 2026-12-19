const std = @import("std");
const builtin = @import("builtin");
const fie = @import("fie");
const Bench = @import("samples.zig").Bench;
const report = @import("report.zig");
const comparison = @import("compare.zig");

const Summary = struct {
    metric: []const u8,
    size: usize,
    ns_per_op: report.Stats,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var outputs: report.Outputs = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (!try outputs.parse(args, &i)) return error.InvalidArguments;
    }
    const cwd = std.Io.Dir.cwd();
    try outputs.resolve(io, cwd, arena);
    var b: Bench = .{ .io = io, .gpa = init.gpa, .quick = outputs.quick };
    defer b.samples.deinit(b.gpa);
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const path = outputs.save orelse try arena.print("zig-out/bench/native-{s}.json", .{std.fmt.bytesToHex(nonce, .lower)});
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    var closed = false;
    defer if (!closed) file.close(io);
    const machine = try report.host(io, arena);
    const repetitions: usize = if (b.quick) 1 else 3;
    var failure: ?[]const u8 = null;
    for (0..repetitions) |rep| {
        b.repetition = rep;
        measure(&b) catch |err| {
            failure = try arena.print("rep {d} {s}/{d}: {s}", .{ rep, b.metric, b.size, @errorName(err) });
            break;
        };
    }
    var results: std.ArrayList(Summary) = .empty;
    const scratch = try arena.alloc(f64, b.samples.items.len);
    for (b.samples.items) |first| {
        if (first.repetition != 0) break;
        for (results.items) |existing| {
            if (first.size == existing.size and std.mem.eql(u8, first.metric, existing.metric)) break;
        } else {
            var n: usize = 0;
            for (b.samples.items) |s| {
                if (s.size != first.size or !std.mem.eql(u8, first.metric, s.metric)) continue;
                scratch[n] = @as(f64, @floatFromInt(s.ns)) / @as(f64, @floatFromInt(s.operations));
                n += 1;
            }
            const stats = report.Stats.summarize(scratch[0..n]).?;
            try results.append(arena, .{ .metric = first.metric, .size = first.size, .ns_per_op = stats });
            std.debug.print("{s}/{d}: {d:.1} ns/op (n={d})\n", .{ first.metric, first.size, stats.median, n });
        }
    }
    var buf: [8192]u8 = undefined;
    var writer = file.writer(io, &buf);
    try std.json.Stringify.value(.{
        .schema_version = 1,
        .kind = "native",
        .quick = b.quick,
        .revision = report.revision(io, arena),
        .runner_sha256 = try report.runnerHash(io),
        .harness_sha256 = harnessSha256(),
        .zig = builtin.zig_version_string,
        .optimize = @tagName(builtin.mode),
        .cpu = machine.cpu,
        .kernel = machine.kernel,
        .workload = "native-v1",
        .samples = b.samples.items,
        .results = results.items,
        .failure = failure,
    }, .{}, &writer.interface);
    try writer.interface.flush();
    file.close(io);
    closed = true;
    std.debug.print("{s}\n", .{path});
    if (failure) |reason| std.debug.print("{s}\n", .{reason});
    try comparison.finish(io, arena, outputs, path, failure != null);
}

fn fold(h: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), .little);
    h.update(&length);
    h.update(bytes);
}

fn harnessSha256() [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    inline for (.{ "native.zig", "native_layout.zig", "native_edit.zig", "native_syntax.zig", "samples.zig", "report.zig" }) |name| {
        fold(&h, name);
        fold(&h, @embedFile(name));
    }
    fold(&h, "target.cpu.arch");
    fold(&h, @tagName(builtin.cpu.arch));
    fold(&h, "target.cpu.model");
    fold(&h, builtin.cpu.model.name);
    fold(&h, "target.abi");
    fold(&h, @tagName(builtin.target.abi));
    fold(&h, "target.cpu.features");
    const enabled = builtin.cpu.features;
    for (builtin.cpu.arch.allFeaturesList()) |feature| {
        if (!enabled.isEnabled(feature.index)) continue;
        fold(&h, feature.name);
    }
    fold(&h, "zig.highlights");
    fold(&h, fie.language.zig.highlights);
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

fn measure(b: *Bench) !void {
    try @import("native_syntax.zig").run(b);
    try @import("native_layout.zig").run(b);
    try @import("native_edit.zig").run(b);
}
