const std = @import("std");
const builtin = @import("builtin");
const fixture = @import("fixture.zig");
const calibration = @import("calibrate.zig");

pub const Session = struct {
    warmup: bool,
    startup_ns: ?u64 = null,
    first_ns: ?u64 = null,
    subsequent_ns: [fixture.keys.len - 1]?u64 = @splat(null),
    subsequent_median_ns: ?f64 = null,
    stage: enum { open, startup, moved, insert, edit, complete } = .open,
    bytes: usize = 0,
    elapsed_ns: u64 = 0,
    exit_status: ?u32 = null,
    failure: ?[]const u8 = null,
};

pub const Stats = struct {
    n: usize,
    median: f64,
    p95: f64,
    mad: f64,

    fn middle(sorted: []const f64) f64 {
        return (sorted[(sorted.len - 1) / 2] + sorted[sorted.len / 2]) / 2;
    }

    // Scratch samples only. Keep the raw chronological observations intact.
    pub fn summarize(values: []f64) ?Stats {
        if (values.len == 0) return null;
        std.mem.sort(f64, values, {}, std.sort.asc(f64));
        const median = middle(values);
        const p95 = values[values.len - 1 - values.len / 20];
        for (values) |*v| v.* = @abs(v.* - median);
        std.mem.sort(f64, values, {}, std.sort.asc(f64));
        return .{ .n = values.len, .median = median, .p95 = p95, .mad = middle(values) };
    }
};

pub const Run = struct {
    run: usize,
    profile: fixture.Profile,
    sessions: []Session,
    startup_ns: ?Stats = null,
    first_ns: ?Stats = null,
    subsequent_ns: ?Stats = null,
    failures: usize = 0,

    pub fn summarize(self: *Run, arena: std.mem.Allocator) !void {
        const startup = try arena.alloc(f64, self.sessions.len);
        const first = try arena.alloc(f64, self.sessions.len);
        const subsequent = try arena.alloc(f64, self.sessions.len * (fixture.keys.len - 1));
        var n: usize = 0;
        var m: usize = 0;
        for (self.sessions) |*s| {
            if (s.failure != null) {
                self.failures += 1;
                continue;
            }
            if (s.warmup) continue;
            startup[n] = @floatFromInt(s.startup_ns.?);
            first[n] = @floatFromInt(s.first_ns.?);
            n += 1;
            var times: [fixture.keys.len - 1]f64 = undefined;
            for (s.subsequent_ns, &times) |sample, *t| {
                t.* = @floatFromInt(sample.?);
                subsequent[m] = t.*;
                m += 1;
            }
            s.subsequent_median_ns = Stats.summarize(&times).?.median;
        }
        self.startup_ns = Stats.summarize(startup[0..n]);
        self.first_ns = Stats.summarize(first[0..n]);
        self.subsequent_ns = Stats.summarize(subsequent[0..m]);
        std.debug.print("run {d} {s}: {d} failures\n", .{ self.run, @tagName(self.profile), self.failures });
        inline for (.{ "startup_ns", "first_ns", "subsequent_ns" }) |key| {
            if (@field(self, key)) |s| std.debug.print("  {s}: n={d} median={d} p95={d} MAD={d}\n", .{ key, s.n, s.median, s.p95, s.mad });
        }
    }
};

const Control = struct { shape: []const u8, online_ns: Stats, drain_ns: Stats, difference_ns: Stats };

fn controls(arena: std.mem.Allocator, pairs: []const calibration.Pair) ![]const Control {
    const result = try arena.alloc(Control, 3);
    const online = try arena.alloc(f64, pairs.len);
    const drain = try arena.alloc(f64, pairs.len);
    const delta = try arena.alloc(f64, pairs.len);
    for (result, [_][]const u8{ "small", "full", "split" }) |*c, name| {
        var n: usize = 0;
        for (pairs) |pair| {
            if (!std.mem.eql(u8, @tagName(pair.shape), name)) continue;
            online[n] = @floatFromInt(pair.online_ns);
            drain[n] = @floatFromInt(pair.drain_ns);
            delta[n] = online[n] - drain[n];
            n += 1;
        }
        c.* = .{
            .shape = name,
            .online_ns = Stats.summarize(online[0..n]) orelse return error.MissingCalibration,
            .drain_ns = Stats.summarize(drain[0..n]).?,
            .difference_ns = Stats.summarize(delta[0..n]).?,
        };
        std.debug.print("{s} calibration (ns): online {d}, drain {d}, paired median difference {d}\n", .{ name, c.online_ns.median, c.drain_ns.median, c.difference_ns.median });
    }
    return result;
}

pub const Host = struct { cpu: []const u8, kernel: []const u8 };

fn cpuField(info: []const u8, wanted: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, info, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t\r");
        if (!std.mem.eql(u8, key, wanted)) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (value.len != 0) return value;
    }
    return null;
}

fn cpuModel(info: []const u8) ?[]const u8 {
    inline for (.{ "model name", "Hardware", "CPU model", "Model", "Processor" }) |key| {
        if (cpuField(info, key)) |value| return value;
    }
    return null;
}

pub fn host(io: std.Io, arena: std.mem.Allocator) !Host {
    var uts: std.os.linux.utsname = undefined;
    if (std.os.linux.uname(&uts) != 0) return error.UnameFailed;
    const hostname = std.mem.sliceTo(&uts.nodename, 0);
    const machine = std.mem.sliceTo(&uts.machine, 0);
    var buf: [64 * 1024]u8 = undefined;
    var n: usize = 0;
    read_cpuinfo: {
        const info = std.Io.Dir.openFileAbsolute(io, "/proc/cpuinfo", .{}) catch break :read_cpuinfo;
        defer info.close(io);
        while (n < buf.len) {
            const parts = [_][]u8{buf[n..]};
            const got = info.readStreaming(io, &parts) catch break;
            if (got == 0) break;
            n += got;
        }
    }
    var model: []const u8 = machine;
    if (cpuModel(buf[0..n])) |name| {
        model = name;
    } else if (cpuField(buf[0..n], "CPU implementer")) |implementer| {
        if (cpuField(buf[0..n], "CPU part")) |part| {
            model = try arena.print("{s}:{s}", .{ implementer, part });
        }
    }
    return .{
        .cpu = try arena.print("{s} ({s}) host={s}", .{ model, machine, hostname }),
        .kernel = try arena.dupe(u8, std.mem.sliceTo(&uts.release, 0)),
    };
}

const Statfs = extern struct {
    magic: usize,
    bsize: usize,
    blocks: usize,
    bfree: usize,
    bavail: usize,
    files: usize,
    ffree: usize,
    fsid: [2]i32,
    namelen: usize,
    frsize: usize,
    flags: usize,
    spare: [4]usize,
};

fn filesystemType(kind: usize) []const u8 {
    return switch (kind) {
        0xef53 => "ext4",
        0x9123683e => "btrfs",
        0x58465342 => "xfs",
        0x01021994 => "tmpfs",
        0x794c7630 => "overlayfs",
        0x6969 => "nfs",
        0x65735546 => "fuse",
        0x2fc12fc1 => "zfs",
        0x4d44 => "msdos",
        0xca451a4e => "bcachefs",
        0xf2f52010 => "f2fs",
        0x7366746e => "ntfs",
        else => "unknown",
    };
}

/// The filesystem type and device identity of an open directory. Benchmarks
/// are only comparable on the same filesystem instance.
pub fn filesystem(arena: std.mem.Allocator, directory: std.Io.Dir) ![]const u8 {
    if (builtin.os.tag != .linux) return error.UnsupportedFilesystemProbe;
    var fs: Statfs = undefined;
    const rc = std.os.linux.syscall2(.fstatfs, @as(u32, @bitCast(directory.handle)), @intFromPtr(&fs));
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .BADF => return error.InvalidDirectory,
        else => return error.FilesystemProbeFailed,
    }
    var stx: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
    const status = std.os.linux.statx(
        directory.handle,
        "",
        std.os.linux.AT.EMPTY_PATH | std.os.linux.AT.STATX_SYNC_AS_STAT,
        std.os.linux.STATX.BASIC_STATS,
        &stx,
    );
    if (std.os.linux.errno(status) == .SUCCESS) {
        return arena.print("{s} (0x{x}) dev {d}:{d}", .{
            filesystemType(fs.magic), fs.magic, stx.dev_major, stx.dev_minor,
        });
    }
    const fsid: u64 = @bitCast(fs.fsid);
    return arena.print("{s} (0x{x}) dev fsid 0x{x:0>16}", .{ filesystemType(fs.magic), fs.magic, fsid });
}

pub const Outputs = struct {
    quick: bool = false,
    save: ?[]const u8 = null,
    baseline: ?[]const u8 = null,
    report: ?[]const u8 = null,

    pub fn parse(self: *Outputs, args: []const [:0]const u8, index: *usize) !bool {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--quick")) {
            if (self.quick) return error.InvalidArguments;
            self.quick = true;
            return true;
        }
        const field: *?[]const u8 = if (std.mem.eql(u8, flag, "--save"))
            &self.save
        else if (std.mem.eql(u8, flag, "--baseline"))
            &self.baseline
        else if (std.mem.eql(u8, flag, "--report"))
            &self.report
        else
            return false;
        if (field.* != null) return error.InvalidArguments;
        if (index.* + 1 >= args.len) return error.MissingOptionValue;
        index.* += 1;
        if (args[index.*].len == 0 or std.mem.startsWith(u8, args[index.*], "--")) return error.MissingOptionValue;
        field.* = args[index.*];
        return true;
    }

    pub fn resolve(self: *Outputs, io: std.Io, cwd: std.Io.Dir, arena: std.mem.Allocator) !void {
        if (self.report != null and self.baseline == null) return error.InvalidArguments;
        if (self.baseline) |path| {
            if ((try cwd.statFile(io, path, .{})).kind != .file) return error.InvalidBaseline;
            self.baseline = try cwd.realPathFileAlloc(io, path, arena);
        }
    }
};

const Sha = std.crypto.hash.sha2.Sha256;
pub fn runnerHash(io: std.Io) ![64]u8 {
    const file = try std.Io.Dir.openFileAbsolute(io, "/proc/self/exe", .{});
    defer file.close(io);
    return @import("executable.zig").hash(io, file);
}

pub fn revision(io: std.Io, arena: std.mem.Allocator) ?[]const u8 {
    const git = std.process.run(arena, io, .{
        .argv = &.{ "git", "describe", "--always", "--dirty", "--no-abbrev" },
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } },
    }) catch return null;
    if (git.term != .exited or git.term.exited != 0) return null;
    return std.mem.trimEnd(u8, git.stdout, "\r\n");
}

pub const Metadata = struct {
    revision: ?[]const u8,
    runner_sha256: [64]u8,
    fie_sha256: [64]u8,
    fixture_sha256: [64]u8,
    kernel: []const u8,
    cpu: []const u8,
    zig: []const u8 = builtin.zig_version_string,
    optimize: []const u8 = @tagName(builtin.mode),
    terminal: []const u8 = "120x40 xterm-256color, C.UTF-8, CPR 1;1, DA1 ?62;22, no Kitty/OSC66",
    workload: []const u8 = "fie-typing-v1",
    filesystem: ?[]const u8 = null,

    pub fn init(io: std.Io, arena: std.mem.Allocator, runner: [64]u8, editor: [64]u8, data: []const u8) !Metadata {
        const machine = try host(io, arena);
        var digest: [32]u8 = undefined;
        Sha.hash(data, &digest, .{});
        return .{
            .revision = revision(io, arena),
            .runner_sha256 = runner,
            .fie_sha256 = editor,
            .fixture_sha256 = std.fmt.bytesToHex(digest, .lower),
            .kernel = machine.kernel,
            .cpu = machine.cpu,
        };
    }
};

fn spread(runs: []const Run, profile: fixture.Profile, comptime field: []const u8) ?f64 {
    var low = std.math.inf(f64);
    var high: f64 = 0;
    var n: usize = 0;
    for (runs) |r| {
        if (r.profile != profile or r.failures != 0) continue;
        const median = @field(r, field).?.median;
        low = @min(low, median);
        high = @max(high, median);
        n += 1;
    }
    return if (n > 1) high - low else null;
}

pub fn save(io: std.Io, arena: std.mem.Allocator, path: []const u8, metadata: Metadata, runs: []const Run, pairs: []const calibration.Pair, progress: calibration.Progress) !void {
    var failures: usize = @intFromBool(progress.failure != null);
    for (runs) |r| failures += r.failures;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    var buf: [16384]u8 = undefined;
    var writer = file.writer(io, &buf);
    try std.json.Stringify.value(.{
        .schema_version = 1,
        .metadata = metadata,
        .failures = failures,
        .runs = runs,
        .calibration = pairs,
        .controls = if (progress.failure == null) try controls(arena, pairs) else null,
        .calibration_failure = if (progress.failure != null) progress else null,
        .run_median_range_ns = .{
            .text = .{ .startup = spread(runs, .text, "startup_ns"), .first = spread(runs, .text, "first_ns"), .subsequent = spread(runs, .text, "subsequent_ns") },
            .zig = .{ .startup = spread(runs, .zig, "startup_ns"), .first = spread(runs, .zig, "first_ns"), .subsequent = spread(runs, .zig, "subsequent_ns") },
        },
    }, .{}, &writer.interface);
    try writer.interface.flush();
    std.debug.print("{s}: {d} failures\n", .{ path, failures });
    if (failures != 0) return error.InvalidMeasurement;
}

test "nearest-rank p95 excludes the highest of 20; MAD uses both middle values" {
    var data: [20]f64 = undefined;
    for (&data, 1..) |*v, i| v.* = @floatFromInt(i);
    data[19] = 500;
    const stats = Stats.summarize(&data).?;
    try std.testing.expectEqual(@as(f64, 10.5), stats.median);
    try std.testing.expectEqual(@as(f64, 19), stats.p95);
    try std.testing.expectEqual(@as(f64, 5), stats.mad);
}

test "cpu model parsing falls back across keys and to the machine" {
    try std.testing.expectEqualStrings("Intel(R) Test", cpuModel("processor\t: 0\nmodel name\t: Intel(R) Test\n").?);
    try std.testing.expectEqualStrings("BCM2711", cpuModel("processor\t: 0\nHardware\t: BCM2711\n").?);
    try std.testing.expectEqualStrings("generic", cpuModel("processor\t: 0\nProcessor\t: generic\n").?);
    try std.testing.expect(cpuModel("processor\t: 0\n") == null);
}

test "host identity is part of the CPU string" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var uts: std.os.linux.utsname = undefined;
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.uname(&uts));
    const h = try host(std.testing.io, arena);
    try std.testing.expect(std.mem.indexOf(u8, h.cpu, std.mem.sliceTo(&uts.nodename, 0)) != null);
    try std.testing.expect(std.mem.indexOf(u8, h.cpu, std.mem.sliceTo(&uts.machine, 0)) != null);
}

test "filesystem probe returns a stable type and device identity" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try filesystem(arena, tmp.dir);
    const second = try filesystem(arena, tmp.dir);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, " (0x") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, " dev ") != null);
}
