const std = @import("std");
const Executable = @import("executable.zig");
const lab = @import("lab.zig");
const report = @import("report.zig");
const Pty = @import("pty.zig");
const edit = @import("editing.zig");
const nav = @import("navigation.zig");
const stress = @import("stress.zig");
const picker = @import("picker.zig");
const reference = @import("reference.zig");
const comparison = @import("compare.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const eql = std.mem.eql;
const KiB = 1024;
const MiB = 1024 * KiB;
const Case = struct {
    name: []const u8,
    sizes: []const usize,
    measure: *const fn (*lab.Trial) anyerror!void,
    external: bool = false,
};
const cases = [_]Case{
    .{ .name = "save", .sizes = &.{ 64 * KiB, MiB }, .measure = edit.save },
    .{ .name = "scratch", .sizes = &.{17}, .measure = edit.scratch },
    .{ .name = "session", .sizes = &.{ 256, 4096, 16384 }, .measure = edit.session },
    .{ .name = "navigation", .sizes = &.{ 64 * KiB, MiB, 8 * MiB }, .measure = nav.normal, .external = true },
    .{ .name = "highlighted", .sizes = &.{64 * KiB}, .measure = nav.highlighted, .external = true },
    .{ .name = "wrapped", .sizes = &.{ 8 * KiB, 64 * KiB }, .measure = nav.wrapped, .external = true },
    .{ .name = "unicode", .sizes = &.{ 1024, 8192 }, .measure = nav.unicode },
    .{ .name = "search", .sizes = &.{ 64, 4096 }, .measure = stress.search },
    .{ .name = "paste", .sizes = &.{ 64 * KiB, MiB }, .measure = stress.paste },
    .{ .name = "deletion", .sizes = &.{ 64 * KiB, MiB }, .measure = stress.deletion },
    .{ .name = "picker", .sizes = &.{ 128, 4096 }, .measure = picker.picker },
    .{ .name = "plain", .sizes = &.{64 * KiB}, .measure = reference.plain, .external = true },
    .{ .name = "syntax", .sizes = &.{64 * KiB}, .measure = reference.syntax, .external = true },
};
const Side = enum { current, baseline };
const Binary = struct {
    editor: lab.Editor,
    side: Side = .current,
    exe: Executable,
    version: ?[]const u8 = null,
    observer: []const u8 = "fie: sync reset, CPR 1;1, DA1 ?62;22, no Kitty",

    pub fn jsonStringify(self: Binary, jw: anytype) !void {
        try jw.write(.{
            .editor = self.editor,
            .side = self.side,
            .path = self.exe.path,
            .sha256 = self.exe.sha256,
            .version = self.version,
            .observer = self.observer,
        });
    }
};
const Attempt = struct {
    workload: []const u8,
    size: usize,
    editor: lab.Editor,
    side: Side,
    repetition: usize,
    warmup: bool,
    stage: []const u8 = "launch",
    failure: ?[]const u8 = null,
    elapsed_ns: u64 = 0,
    status: ?u32 = null,
    wait4_peak_kib: ?usize = null,
    fixture_sha256: ?[64]u8 = null,
    samples: []const lab.Sample = &.{},
};
const Result = struct {
    editor: lab.Editor,
    side: Side,
    workload: []const u8,
    size: usize,
    metric: []const u8,
    n: usize,
    median_ns: f64,
    p95_ns: f64,
    mad_ns: f64,
    peak_kib: ?usize,
};

const Suite = struct {
    io: std.Io,
    arena: Allocator,
    cwd: [:0]const u8,
    quick: bool,
    attempts: std.ArrayList(Attempt) = .empty,
    results: std.ArrayList(Result) = .empty,
    failures: usize = 0,

    fn attempt(self: *Suite, a: *Attempt, case: Case, exe: Executable) !void {
        var storage = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer storage.deinit();
        const io = self.io;
        const cwd = Dir.cwd();
        try cwd.createDir(io, self.cwd, .fromMode(0o700));
        defer cwd.deleteTree(io, self.cwd) catch |err| {
            if (a.failure == null) {
                a.failure = @errorName(err);
                a.stage = "cleanup";
            }
        };
        const dir = try cwd.openDir(io, self.cwd, .{});
        defer dir.close(io);
        var t: lab.Trial = .{
            .io = io,
            .arena = storage.allocator(),
            .cwd = self.cwd,
            .dir = dir,
            .quick = self.quick,
            .size = a.size,
            .editor = a.editor,
            .exe = exe,
            .pty = try Pty.open(),
        };
        const begin = Pty.now();
        case.measure(&t) catch |err| {
            a.failure = @errorName(err);
            if (t.editor == .fie and self.quick) {
                for ([_]usize{ 0, 1, 3, 5, 32, 37, 38, 39 }) |y| std.debug.print("{d} |{s}|\n", .{ y, &t.screen.chars[y] });
                const wire = &t.wire;
                std.debug.print("last output: {f}\n", .{std.zig.fmtString(wire.buf[wire.offset -| 100..wire.offset])});
            }
        };
        a.elapsed_ns = Pty.now() - begin;
        t.pty.deinit();
        a.status = t.pty.exit_status;
        a.wait4_peak_kib = t.pty.peak_kib;
        if (a.failure == null and !t.pty.cleanup_killed) a.failure = "UnexpectedExit";
        if (a.failure == null and t.samples.items.len == 0) a.failure = "NoVerifiedSamples";
        a.fixture_sha256 = std.fmt.bytesToHex(t.fixture_hash.finalResult(), .lower);
        const saved = try self.arena.dupe(lab.Sample, t.samples.items);
        for (saved) |*sample| sample.metric = try self.arena.dupe(u8, sample.metric);
        a.samples = saved;
        a.stage = if (a.failure == null) "complete" else try self.arena.dupe(u8, t.stage);
    }

    fn group(self: *Suite, case: Case, size: usize, binaries: []const Binary) !void {
        const from = self.attempts.items.len;
        const count: usize = if (self.quick) 1 else 6;
        // Continue alternating across size boundaries, including one-pair quick runs.
        const rotation = from / binaries.len;
        for (0..count) |rep| {
            for (0..binaries.len) |i| {
                const bin = binaries[(i + rep + rotation) % binaries.len];
                var a: Attempt = .{
                    .workload = case.name,
                    .size = size,
                    .editor = bin.editor,
                    .side = bin.side,
                    .repetition = rep,
                    .warmup = !self.quick and rep == 0,
                };
                self.attempt(&a, case, bin.exe) catch |err| {
                    a.failure = @errorName(err);
                };
                if (a.failure) |reason| {
                    self.failures += 1;
                    std.debug.print("{s} {s} {d} trial {d} {s}: {s} (status {?d})\n", .{ @tagName(bin.editor), case.name, size, rep, a.stage, reason, a.status });
                }
                try self.attempts.append(self.arena, a);
            }
        }
        const batch = self.attempts.items[from..];
        for (binaries) |bin| {
            const Bucket = struct { times: std.ArrayList(f64) = .empty, peak: usize = 0 };
            var metrics: std.array_hash_map.String(Bucket) = .empty;
            for (batch) |a| {
                if (a.editor != bin.editor or a.side != bin.side or a.warmup or a.failure != null) continue;
                for (a.samples) |sample| {
                    const entry = try metrics.getOrPut(self.arena, sample.metric);
                    if (!entry.found_existing) entry.value_ptr.* = .{};
                    const b = entry.value_ptr;
                    try b.times.append(self.arena, @floatFromInt(sample.ns));
                    b.peak = @max(b.peak, sample.hwm_kib orelse 0);
                }
            }
            for (metrics.keys(), metrics.values()) |name, b| {
                const stats = report.Stats.summarize(b.times.items).?;
                try self.results.append(self.arena, .{
                    .editor = bin.editor,
                    .side = bin.side,
                    .workload = case.name,
                    .size = size,
                    .metric = name,
                    .n = stats.n,
                    .median_ns = stats.median,
                    .p95_ns = stats.p95,
                    .mad_ns = stats.mad,
                    .peak_kib = if (b.peak == 0) null else b.peak,
                });
                std.debug.print("{s} {s} {s}/{d} {s} n={d} median={d} ns p95={d} ns MAD={d} ns", .{
                    @tagName(bin.editor), @tagName(bin.side), case.name, size, name, stats.n, stats.median, stats.p95, stats.mad,
                });
                if (b.peak != 0) std.debug.print(" HWM={d} KiB", .{b.peak});
                std.debug.print("\n", .{});
            }
        }
    }
};

fn contains(csv: []const u8, key: []const u8) bool {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |item| if (eql(u8, item, key)) return true;
    return false;
}

fn retain(arena: Allocator, opened: *std.ArrayList(Executable), exe: Executable, io: std.Io) !void {
    opened.append(arena, exe) catch |err| {
        exe.close(io);
        return err;
    };
}

fn resolve(io: std.Io, arena: Allocator, opened: *std.ArrayList(Executable), env: *const std.process.Environ.Map, editor: lab.Editor) !Binary {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "/usr/bin", ':');
    const names: []const []const u8 = if (editor == .vim) &.{"vim"} else &.{ "helix", "hx" };
    const cwd = Dir.cwd();
    while (dirs.next()) |dir| {
        for (names) |name| {
            const path = try std.fs.path.join(arena, &.{ dir, name });
            const absolute = cwd.realPathFileAlloc(io, path, arena) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const stat = cwd.statFile(io, absolute, .{}) catch continue;
            if (stat.kind != .file) continue;
            cwd.access(io, absolute, .{ .execute = true }) catch continue;
            const exe = try Executable.open(io, absolute, arena);
            try retain(arena, opened, exe, io);
            const result = try std.process.run(arena, io, .{
                .argv = &.{ exe.fd_path, "--version" },
                .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } },
            });
            if (!result.term.success()) return error.VersionQueryFailed;
            return .{
                .editor = editor,
                .exe = exe,
                .version = std.mem.sliceTo(result.stdout, '\n'),
                .observer = "ANSI: sync reset or cursor visibility, CPR actual, DA1 ?62;22, no Kitty",
            };
        }
    }
    return error.MissingReferenceEditor;
}

pub fn run(init: std.process.Init, fie: []const u8, args: []const [:0]const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd = Dir.cwd();
    var outputs: report.Outputs = .{};
    var against: ?[]const u8 = null;
    var filter: ?[]const u8 = null;
    var editors: []const u8 = "fie";
    var editor_set = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        if (try outputs.parse(args, &index)) continue;
        const flag = args[index];
        if (!eql(u8, flag, "--against") and !eql(u8, flag, "--workload") and !eql(u8, flag, "--editor")) return error.InvalidArguments;
        if (index + 1 >= args.len) return error.MissingOptionValue;
        index += 1;
        const value = args[index];
        if (eql(u8, flag, "--against")) {
            if (against != null) return error.InvalidArguments;
            against = value;
        } else if (eql(u8, flag, "--workload")) {
            if (filter != null) return error.InvalidArguments;
            filter = value;
        } else {
            if (editor_set) return error.InvalidArguments;
            editor_set = true;
            editors = value;
        }
    }
    if (against != null and outputs.baseline != null) return error.InvalidArguments;
    try outputs.resolve(io, cwd, arena);
    var opened: std.ArrayList(Executable) = .empty;
    defer for (opened.items) |exe| exe.close(io);
    var binary: std.ArrayList(Binary) = .empty;
    const editor = try cwd.realPathFileAlloc(io, fie, arena);
    const fie_exe = try Executable.open(io, editor, arena);
    try retain(arena, &opened, fie_exe, io);
    var metadata = try report.Metadata.init(io, arena, try report.runnerHash(io), fie_exe.sha256, "");
    metadata.workload = "suite-v1";
    metadata.terminal = "120x40 xterm-256color, C.UTF-8; see binaries[].observer";
    try cwd.createDirPath(io, "zig-out/bench");
    const root = try cwd.openDir(io, "zig-out/bench", .{});
    defer root.close(io);
    metadata.filesystem = try report.filesystem(arena, root);
    // Keep an executable, not just a revision label: older revisions need
    // not contain the current harness. Never overwrite a previous snapshot.
    if (!outputs.quick and contains(editors, "fie")) {
        const saved = try arena.print("zig-out/bench/fie-{s}", .{fie_exe.sha256});
        cwd.copyFile(fie_exe.fd_path, cwd, saved, io, .{ .replace = false }) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const snapshot = try cwd.realPathFileAlloc(io, saved, arena);
        cwd.access(io, snapshot, .{ .execute = true }) catch return error.SnapshotNotExecutable;
        const check = try Executable.open(io, snapshot, arena);
        defer check.close(io);
        if (!eql(u8, &check.sha256, &fie_exe.sha256)) return error.SnapshotMismatch;
    }
    var names = std.mem.splitScalar(u8, editors, ',');
    while (names.next()) |name| {
        const kind = std.meta.stringToEnum(lab.Editor, name) orelse return error.UnknownEditor;
        for (binary.items) |b| if (b.editor == kind) return error.DuplicateEditor;
        if (kind == .fie) {
            try binary.append(arena, .{ .editor = .fie, .exe = fie_exe });
        } else {
            try binary.append(arena, try resolve(io, arena, &opened, init.environ_map, kind));
        }
    }
    const external = !eql(u8, editors, "fie");
    if (against) |path| {
        if (external) return error.PairedRevisionsRequireFie;
        const exe_path = try cwd.realPathFileAlloc(io, path, arena);
        const exe = try Executable.open(io, exe_path, arena);
        try retain(arena, &opened, exe, io);
        try binary.append(arena, .{ .editor = .fie, .side = .baseline, .exe = exe });
    }
    if (filter) |csv| {
        var workloads = std.mem.splitScalar(u8, csv, ',');
        while (workloads.next()) |workload| {
            for (cases) |case| {
                if (!eql(u8, case.name, workload)) continue;
                if (external and !case.external) return error.UnsupportedComparison;
                break;
            } else return error.UnknownWorkload;
        }
    }
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const id = std.fmt.bytesToHex(nonce, .lower);
    const path = outputs.save orelse try arena.print("zig-out/bench/suite-{s}.json", .{id});
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    var closed = false;
    defer if (!closed) file.close(io);
    const temp = try arena.printSentinel("{s}/trial-{s}", .{ try cwd.realPathFileAlloc(io, "zig-out/bench", arena), id }, 0);
    var suite: Suite = .{ .io = io, .arena = arena, .cwd = temp, .quick = outputs.quick };
    for (cases) |case| {
        if (external and !case.external) continue;
        if (filter) |csv| if (!contains(csv, case.name)) continue;
        for (case.sizes) |size| try suite.group(case, size, binary.items);
    }
    // Compare the inputs actually generated, not the M1 seed alone.
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    for (suite.attempts.items) |a| {
        if (a.repetition != 0 or a.side != .current) continue;
        digest.update(a.workload);
        if (a.fixture_sha256) |hash| digest.update(&hash);
    }
    metadata.fixture_sha256 = std.fmt.bytesToHex(digest.finalResult(), .lower);
    if (against != null and suite.failures == 0) {
        for (suite.results.items) |r| {
            if (r.side != .current) continue;
            for (suite.results.items) |base| {
                if (base.side != .baseline or base.size != r.size or
                    !eql(u8, base.workload, r.workload) or !eql(u8, base.metric, r.metric)) continue;
                const change = r.median_ns - base.median_ns;
                std.debug.print("{s}/{d} {s} current - baseline: {d} ns ({d:.2}%)\n", .{
                    r.workload, r.size, r.metric, change, 100 * change / base.median_ns,
                });
                break;
            } else return error.MissingBaselineMetric;
        }
    }
    var buf: [16384]u8 = undefined;
    var writer = file.writer(io, &buf);
    try std.json.Stringify.value(.{
        .schema_version = 2,
        .metadata = metadata,
        .quick = outputs.quick,
        .binaries = binary.items,
        .attempts = suite.attempts.items,
        .results = suite.results.items,
        .failures = suite.failures,
    }, .{}, &writer.interface);
    try writer.interface.flush();
    file.close(io);
    closed = true;
    std.debug.print("{s}: {d} failed trials\n", .{ path, suite.failures });
    try comparison.finish(io, arena, outputs, path, suite.failures != 0);
}

test {
    _ = reference;
    _ = @import("ansi.zig");
    _ = nav;
    _ = edit;
    _ = stress;
    _ = picker;
}
