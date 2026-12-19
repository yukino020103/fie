const std = @import("std");

pub const Sample = struct {
    metric: []const u8,
    size: usize,
    repetition: usize,
    ns: u64,
    operations: usize,
    retained_text_bytes: ?usize,
    overhead_bytes: ?usize,
};

pub const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    quick: bool,
    repetition: usize = 0,
    metric: []const u8 = "",
    size: usize = 0,
    samples: std.ArrayList(Sample) = .empty,

    pub fn now(b: *Bench) u64 {
        return @intCast(std.Io.Clock.awake.now(b.io).nanoseconds);
    }

    pub fn record(b: *Bench, name: []const u8, size: usize, ns: u64, operations: usize, text: ?usize, overhead: ?usize) !void {
        if (operations == 0 or ns == 0) return error.InvalidSample;
        try b.samples.append(b.gpa, .{
            .metric = name,
            .size = size,
            .repetition = b.repetition,
            .ns = ns,
            .operations = operations,
            .retained_text_bytes = text,
            .overhead_bytes = overhead,
        });
    }
};
