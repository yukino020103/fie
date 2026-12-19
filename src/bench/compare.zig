const std = @import("std");
const Allocator = std.mem.Allocator;
const regression = @import("regression.zig");
const Value = regression.Value;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Row = struct {
    value: Value,
    operations: ?usize = null,
    bytes: ?usize = null,
};
const Index = std.array_hash_map.String(Row);

const max_artifact_bytes = 256 * 1024 * 1024;

const Metadata = struct {
    revision: ?[]const u8 = null,
    runner_sha256: []const u8,
    fie_sha256: ?[]const u8,
    fixture_sha256: ?[]const u8,
    harness_sha256: ?[]const u8 = null,
    kernel: []const u8,
    cpu: []const u8,
    zig: []const u8,
    optimize: []const u8,
    terminal: []const u8,
    workload: []const u8,
    filesystem: ?[]const u8 = null,
};

const Stats = @import("report.zig").Stats;

const Shape = enum { small, full, split };

const Binary = struct {
    editor: []const u8 = "",
    side: []const u8 = "current",
    path: []const u8 = "",
    sha256: []const u8 = "",
    version: ?[]const u8 = null,
    observer: []const u8 = "",
};

const Calibration = struct { shape: Shape, online_ns: u64, drain_ns: u64 };
const Control = struct { shape: Shape, online_ns: Stats, drain_ns: Stats, difference_ns: Stats };
const Range = struct { startup: ?f64 = null, first: ?f64 = null, subsequent: ?f64 = null };
const Ranges = struct { text: Range, zig: Range };

const CalibrationFailure = struct {
    stage: []const u8 = "calibration",
    completed: usize = 0,
    shape: ?Shape = null,
    online: ?bool = null,
    bytes: usize = 0,
    elapsed_ns: u64 = 0,
    exit_status: ?u32 = null,
    failure: ?[]const u8 = null,
};

const AttemptSample = struct {
    metric: []const u8,
    ns: u64,
    rss_kib: ?usize = null,
    hwm_kib: ?usize = null,
    operations: usize = 0,
    bytes: usize = 0,
    operations_per_s: ?f64 = null,
    bytes_per_s: ?f64 = null,
};

const Attempt = struct {
    workload: []const u8 = "",
    size: usize = 0,
    editor: []const u8 = "",
    side: []const u8 = "current",
    stage: []const u8 = "complete",
    failure: ?[]const u8 = null,
    warmup: bool = false,
    repetition: usize = 0,
    elapsed_ns: u64 = 0,
    status: ?u32 = null,
    wait4_peak_kib: ?usize = null,
    fixture_sha256: ?[]const u8 = null,
    samples: []const AttemptSample = &.{},
};

const Artifact = struct {
    schema_version: usize,
    metadata: Metadata,
    failures: usize,
    quick: ?bool = null,
    binaries: []const Binary = &.{},
    calibration_failure: ?CalibrationFailure = null,
    calibration: []const Calibration = &.{},
    controls: ?[]const Control = null,
    run_median_range_ns: ?Ranges = null,
    attempts: []const Attempt = &.{},
    runs: []const struct {
        run: usize = 0,
        profile: []const u8 = "",
        startup_ns: ?Stats = null,
        first_ns: ?Stats = null,
        subsequent_ns: ?Stats = null,
        failures: usize = 0,
        sessions: []const @import("report.zig").Session = &.{},
    } = &.{},
    results: []const struct {
        editor: []const u8,
        side: []const u8,
        workload: []const u8,
        size: usize,
        metric: []const u8,
        n: usize,
        median_ns: f64,
        p95_ns: f64,
        mad_ns: f64,
        peak_kib: ?usize,
    } = &.{},
};

const Raw = struct {
    times: std.ArrayList(f64) = .empty,
    peak: ?usize = null,
    operations: ?usize = null,
    bytes: ?usize = null,

    fn verify(raw: Raw, expected: Value) !void {
        if (raw.times.items.len != expected.stats.n) return error.SampleCountMismatch;
        const stats = Stats.summarize(raw.times.items) orelse return error.InvalidArtifact;
        if (!std.meta.eql(stats, expected.stats) or raw.peak != expected.peak_kib) return error.SummaryMismatch;
    }
};

const Schedule = struct {
    attempts: []const Attempt = &.{},
};

fn pairedHash(binaries: []const Binary, fie_sha: ?[]const u8) !?[]const u8 {
    const Editor = @import("lab.zig").Editor;
    var seen: std.EnumSet(Editor) = .empty;
    var baseline: ?[]const u8 = null;
    for (binaries) |binary| {
        const editor = std.meta.stringToEnum(Editor, binary.editor) orelse return error.InvalidArtifact;
        if (binary.sha256.len == 0) return error.InvalidArtifact;
        if (eql(binary.side, "baseline")) {
            if (editor != .fie or baseline != null) return error.InvalidArtifact;
            baseline = binary.sha256;
            continue;
        }
        if (!eql(binary.side, "current")) return error.InvalidArtifact;
        if (seen.contains(editor)) return error.DuplicateBinary;
        seen.insert(editor);
        if (editor == .fie and !eql(binary.sha256, fie_sha orelse "")) return error.BinaryMismatch;
    }
    if (baseline != null and (!seen.contains(.fie) or binaries.len != 2)) return error.InvalidArtifact;
    return baseline;
}

fn verifyControl(arena: Allocator, a: Artifact, control: Control, shape_index: usize, per_shape: usize) !void {
    if (@backingInt(control.shape) != shape_index) return error.InvalidArtifact;
    const online = try arena.alloc(f64, per_shape);
    const drain = try arena.alloc(f64, per_shape);
    const delta = try arena.alloc(f64, per_shape);
    var count: usize = 0;
    for (a.calibration) |pair| {
        if (@backingInt(pair.shape) != shape_index) continue;
        online[count] = @floatFromInt(pair.online_ns);
        drain[count] = @floatFromInt(pair.drain_ns);
        delta[count] = online[count] - drain[count];
        count += 1;
    }
    if (count != per_shape) return error.MissingCalibration;
    const online_stats = Stats.summarize(online) orelse return error.MissingCalibration;
    const drain_stats = Stats.summarize(drain) orelse return error.MissingCalibration;
    const delta_stats = Stats.summarize(delta) orelse return error.MissingCalibration;
    if (!std.meta.eql(control.online_ns, online_stats) or
        !std.meta.eql(control.drain_ns, drain_stats) or
        !std.meta.eql(control.difference_ns, delta_stats)) return error.SummaryMismatch;
}

fn checkTyping(arena: Allocator, a: Artifact) !void {
    if (a.runs.len != 2 and a.runs.len != 6) return error.IncompleteRun;
    const quick = a.runs.len == 2;
    const expected_pairs: usize = if (quick) 30 else 300;
    if (a.calibration.len != expected_pairs) return error.MissingCalibration;
    const per_shape = expected_pairs / 3;
    for (a.calibration, 0..) |pair, index| {
        if (pair.online_ns == 0 or pair.drain_ns == 0) return error.MissingCalibration;
        if (@backingInt(pair.shape) != index % 3) return error.MissingCalibration;
    }
    const controls = a.controls orelse return error.InvalidArtifact;
    if (controls.len != 3) return error.InvalidArtifact;
    for (controls, 0..) |control, index| try verifyControl(arena, a, control, index, per_shape);

    const warmups: usize = if (quick) 1 else 5;
    const expected_sessions: usize = if (quick) 4 else 105;
    const Extent = struct {
        low: f64 = std.math.inf(f64),
        high: f64 = -std.math.inf(f64),
        count: usize = 0,

        fn add(self: *@This(), value: f64) void {
            self.low = @min(self.low, value);
            self.high = @max(self.high, value);
            self.count += 1;
        }

        fn spread(self: @This()) ?f64 {
            return if (self.count > 1) self.high - self.low else null;
        }
    };
    var text = [_]Extent{ .{}, .{}, .{} };
    var zig = [_]Extent{ .{}, .{}, .{} };
    for (a.runs, 0..) |r, index| {
        const expected_profile = if (index % 2 == 0) "text" else "zig";
        const expected_run = index / 2 + 1;
        if (r.run != expected_run or !eql(r.profile, expected_profile)) return error.InvalidArtifact;
        if (r.failures != 0) return error.FailedArtifact;
        if (r.sessions.len != expected_sessions) return error.IncompleteRun;
        const startup_stats = r.startup_ns orelse return error.IncompleteRun;
        const first_stats = r.first_ns orelse return error.IncompleteRun;
        const later_stats = r.subsequent_ns orelse return error.IncompleteRun;
        var startup: Raw = .{};
        var first: Raw = .{};
        var later: Raw = .{};
        for (r.sessions, 0..) |s, session_index| {
            if (s.warmup != (session_index < warmups)) return error.InvalidArtifact;
            if (s.stage != .complete or s.failure != null) return error.FailedArtifact;
            if (s.exit_status == null or s.exit_status.? != 9) return error.UnexpectedExit;
            if (s.bytes == 0 or s.elapsed_ns == 0) return error.InvalidArtifact;
            const startup_ns = s.startup_ns orelse return error.IncompleteRun;
            const first_ns = s.first_ns orelse return error.IncompleteRun;
            if (startup_ns == 0 or first_ns == 0) return error.InvalidSample;
            for (s.subsequent_ns) |maybe| {
                const value = maybe orelse return error.IncompleteRun;
                if (value == 0) return error.InvalidSample;
            }
            if (s.warmup) {
                if (s.subsequent_median_ns != null) return error.InvalidArtifact;
                continue;
            }
            var session_scratch: [s.subsequent_ns.len]f64 = undefined;
            for (s.subsequent_ns, &session_scratch) |maybe, *slot| slot.* = @floatFromInt(maybe.?);
            const session_stats = Stats.summarize(&session_scratch) orelse return error.InvalidArtifact;
            const session_median = s.subsequent_median_ns orelse return error.InvalidArtifact;
            if (session_median != session_stats.median) return error.SummaryMismatch;
            try startup.times.append(arena, @floatFromInt(startup_ns));
            try first.times.append(arena, @floatFromInt(first_ns));
            for (s.subsequent_ns) |maybe| try later.times.append(arena, @floatFromInt(maybe.?));
        }
        try startup.verify(.{ .stats = startup_stats });
        try first.verify(.{ .stats = first_stats });
        try later.verify(.{ .stats = later_stats });
        if (index % 2 == 0) {
            text[0].add(startup_stats.median);
            text[1].add(first_stats.median);
            text[2].add(later_stats.median);
        } else {
            zig[0].add(startup_stats.median);
            zig[1].add(first_stats.median);
            zig[2].add(later_stats.median);
        }
    }
    const range = a.run_median_range_ns orelse return error.InvalidArtifact;
    inline for (.{ "startup", "first", "subsequent" }, 0..) |field, i| {
        if (@field(range.text, field) != text[i].spread() or
            @field(range.zig, field) != zig[i].spread()) return error.SummaryMismatch;
    }
}

fn checkSuite(arena: Allocator, a: Artifact, rows: *Index) !void {
    const quick = a.quick orelse return error.InvalidArtifact;
    const reps: usize = if (quick) 1 else 6;
    const count = a.binaries.len;
    if (a.attempts.len == 0 or count == 0) return error.IncompleteRun;
    const group_size = count * reps;
    if (a.attempts.len % group_size != 0) return error.IncompleteRun;

    var raw: std.array_hash_map.String(Raw) = .empty;
    var seen: std.array_hash_map.String(void) = .empty;
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    var groups = std.mem.window(Attempt, a.attempts, group_size, group_size);
    var rotation: usize = 0;
    while (groups.next()) |group| {
        const first = group[0];
        const hash = first.fixture_sha256 orelse return error.InvalidArtifact;
        if (hash.len == 0 or first.samples.len == 0) return error.IncompleteRun;
        const key = try arena.print("{s}/{d}", .{ first.workload, first.size });
        const entry = try seen.getOrPut(arena, key);
        if (entry.found_existing) return error.DuplicateTrial;
        for (group, 0..) |trial, i| {
            const rep = i / count;
            const bin = a.binaries[(rotation + rep + i % count) % count];
            if (!eql(trial.workload, first.workload) or trial.size != first.size or
                !eql(trial.editor, bin.editor) or !eql(trial.side, bin.side) or
                trial.repetition != rep or trial.warmup != (!quick and rep == 0)) return error.InvalidSchedule;
            if (trial.failure != null or !eql(trial.stage, "complete")) return error.FailedArtifact;
            if (trial.status != 9) return error.UnexpectedExit;
            if (!eql(trial.fixture_sha256 orelse "", hash)) return error.WorkloadMismatch;
            if (rep == 0 and eql(trial.side, "current")) {
                digest.update(trial.workload);
                digest.update(hash);
            }

            // The workload emits an ordered sequence, not a set: later_edit
            // and cursor intentionally appear many times in each session.
            if (trial.samples.len != first.samples.len) return error.SampleCountMismatch;
            for (trial.samples, first.samples) |sample, expected| {
                if (sample.ns == 0 or sample.operations == 0) return error.InvalidSample;
                if (!eql(sample.metric, expected.metric)) return error.MixedMetrics;
                if (sample.operations != expected.operations) return error.OperationsMismatch;
                if (sample.bytes != expected.bytes) return error.BytesMismatch;
                if (trial.warmup) continue;
                const name = try arena.print("{s} {s} {s} {s}", .{ trial.editor, trial.side, key, sample.metric });
                const bucket = try raw.getOrPut(arena, name);
                if (!bucket.found_existing) {
                    bucket.value_ptr.* = .{ .operations = sample.operations, .bytes = sample.bytes };
                } else {
                    if (bucket.value_ptr.operations != sample.operations) return error.OperationsMismatch;
                    if (bucket.value_ptr.bytes != sample.bytes) return error.BytesMismatch;
                }
                try bucket.value_ptr.times.append(arena, @floatFromInt(sample.ns));
                if (sample.hwm_kib) |peak| bucket.value_ptr.peak = @max(bucket.value_ptr.peak orelse 0, peak);
            }
        }
        rotation += reps;
    }
    if (!eql(&std.fmt.bytesToHex(digest.finalResult(), .lower), a.metadata.fixture_sha256 orelse ""))
        return error.WorkloadMismatch;
    if (raw.count() != rows.count()) return error.MixedMetrics;
    for (raw.keys(), raw.values()) |name, bucket| {
        const row = rows.getPtr(name) orelse return error.MixedMetrics;
        try bucket.verify(row.value);
        row.operations = bucket.operations;
        row.bytes = bucket.bytes;
    }
}

const Native = struct {
    schema_version: usize,
    quick: bool,
    kernel: []const u8,
    cpu: []const u8,
    zig: []const u8,
    optimize: []const u8,
    revision: ?[]const u8,
    workload: []const u8,
    harness_sha256: []const u8,
    runner_sha256: []const u8,
    failure: ?[]const u8,
    samples: []const @import("samples.zig").Sample,
    results: []const struct { metric: []const u8, size: usize, ns_per_op: Stats },
};

const Source = struct {
    kind: enum { typing, suite, native },
    metadata: Metadata,
    quick: ?bool,
    failures: usize,
    failed: []const []const u8,
    raw_error: ?[]const u8 = null,
    paired_sha256: ?[]const u8 = null,
};

const Comparison = struct {
    baseline: ?Source = null,
    candidate: ?Source = null,
    baseline_schedule: Schedule = .{},
    candidate_schedule: Schedule = .{},
    missing: std.ArrayList([]const u8) = .empty,
    added: std.ArrayList([]const u8) = .empty,
    changes: []regression.Change = &.{},
};

fn insert(arena: Allocator, out: *Index, name: []const u8, row: Row) !void {
    const s = row.value.stats;
    if (s.n == 0 or s.median <= 0 or s.p95 < s.median or s.mad < 0 or
        !std.math.isFinite(s.median) or !std.math.isFinite(s.p95) or !std.math.isFinite(s.mad))
        return error.InvalidArtifact;
    const entry = try out.getOrPut(arena, name);
    if (entry.found_existing) return error.DuplicateResult;
    entry.value_ptr.* = row;
}

fn attemptDetail(arena: Allocator, attempt: Attempt) ![]const u8 {
    const reason = attempt.failure orelse (if (!eql(attempt.stage, "complete")) "Incomplete" else "UnexpectedExit");
    const base = try arena.print("{s} {s}/{d} {s}: {s}", .{
        attempt.editor, attempt.workload, attempt.size, attempt.stage, reason,
    });
    var extra: ?[]const u8 = null;
    if (attempt.status) |status| extra = try arena.print("status {d}", .{status});
    if (attempt.elapsed_ns != 0) {
        if (extra) |text| {
            extra = try arena.print("{s}, elapsed {d} ns", .{ text, attempt.elapsed_ns });
        } else {
            extra = try arena.print("elapsed {d} ns", .{attempt.elapsed_ns});
        }
    }
    if (attempt.wait4_peak_kib) |peak| {
        if (extra) |text| {
            extra = try arena.print("{s}, peak {d} KiB", .{ text, peak });
        } else {
            extra = try arena.print("peak {d} KiB", .{peak});
        }
    }
    return if (extra) |text| try arena.print("{s} [{s}]", .{ base, text }) else base;
}

fn sessionDetail(arena: Allocator, profile: []const u8, run: usize, index: usize, session: @import("report.zig").Session) ![]const u8 {
    const reason = session.failure orelse (if (session.stage != .complete) "Incomplete" else "UnexpectedExit");
    return arena.print("{s} run {d} session {d}{s} {s}: {s} [status {?d}, elapsed {d} ns, {d} bytes]", .{
        profile,
        run,
        index,
        if (session.warmup) " warmup" else "",
        @tagName(session.stage),
        reason,
        session.exit_status,
        session.elapsed_ns,
        session.bytes,
    });
}

fn calibrationDetail(arena: Allocator, failure: CalibrationFailure) ![]const u8 {
    const reason = failure.failure orelse "Failed";
    const shape = if (failure.shape) |value| @tagName(value) else "none";
    const mode = if (failure.online) |online| (if (online) "online" else "drain") else "unknown";
    return arena.print("calibration pair {d} shape {s} mode {s}: {s} [status {?d}, elapsed {d} ns, {d} bytes, stage {s}]", .{
        failure.completed,
        shape,
        mode,
        reason,
        failure.exit_status,
        failure.elapsed_ns,
        failure.bytes,
        failure.stage,
    });
}

fn collectNative(arena: Allocator, out: *Index, native: Native) !Source {
    if (native.schema_version != 1) return error.UnsupportedSchemaVersion;
    const repetitions: usize = if (native.quick) 1 else 3;
    var samples: usize = 0;
    for (native.results) |r| {
        var row: Row = .{ .value = .{ .stats = r.ns_per_op } };
        var raw: Raw = .{};
        var seen_repetitions: u8 = 0;
        var operations: ?usize = null;
        var row_samples: usize = 0;
        for (native.samples) |s| {
            if (s.size != r.size or !eql(s.metric, r.metric)) continue;
            if (s.operations == 0 or s.ns == 0) return error.InvalidSample;
            if (native.failure == null) {
                if (s.repetition >= repetitions) return error.InvalidSample;
                const bit = @as(u8, 1) << @intCast(s.repetition);
                if (seen_repetitions & bit != 0) return error.DuplicateRepetition;
                seen_repetitions |= bit;
                if (operations) |expected_operations| {
                    if (expected_operations != s.operations) return error.OperationsMismatch;
                } else operations = s.operations;
            }
            try raw.times.append(arena, @as(f64, @floatFromInt(s.ns)) / @as(f64, @floatFromInt(s.operations)));
            samples += 1;
            row_samples += 1;
            if (s.retained_text_bytes) |text| row.value.retained_text_bytes = @max(row.value.retained_text_bytes orelse 0, text);
            if (s.overhead_bytes) |overhead| row.value.overhead_bytes = @max(row.value.overhead_bytes orelse 0, overhead);
        }
        if (native.failure == null) {
            if (row.value.stats.n != repetitions or row_samples != repetitions) return error.IncompleteRun;
            if (seen_repetitions != (@as(u8, 1) << @intCast(repetitions)) - 1) return error.IncompleteRun;
            row.operations = operations;
            try raw.verify(row.value);
        }
        try insert(arena, out, try arena.print("{s}/{d}", .{ r.metric, r.size }), row);
    }
    var failed: std.ArrayList([]const u8) = .empty;
    if (native.failure == null and samples != native.samples.len) return error.MixedMetrics;
    if (native.failure) |reason| try failed.append(arena, try arena.print("native: {s}", .{reason}));
    return .{
        .kind = .native,
        .quick = native.quick,
        .failures = failed.items.len,
        .failed = failed.items,
        // The native binary links the editor library. Match the harness
        // sources, not the linked executable that we intend to compare.
        .metadata = .{
            .revision = native.revision,
            .kernel = native.kernel,
            .cpu = native.cpu,
            .zig = native.zig,
            .optimize = native.optimize,
            .terminal = "none",
            .runner_sha256 = native.runner_sha256,
            .harness_sha256 = native.harness_sha256,
            .fie_sha256 = null,
            .fixture_sha256 = null,
            .workload = native.workload,
        },
    };
}

fn collect(arena: Allocator, out: *Index, bytes: []const u8, schedule: *Schedule) !Source {
    schedule.* = .{};
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const header = try std.json.parseFromSliceLeaky(struct { kind: ?[]const u8 = null }, arena, bytes, options);
    if (header.kind) |kind| {
        if (!eql(kind, "native")) return error.IncompatibleArtifactTypes;
        return collectNative(arena, out, try std.json.parseFromSliceLeaky(Native, arena, bytes, options));
    }
    const artifact = try std.json.parseFromSliceLeaky(Artifact, arena, bytes, options);
    var failed: std.ArrayList([]const u8) = .empty;
    if (artifact.calibration_failure) |failure| try failed.append(arena, try calibrationDetail(arena, failure));
    switch (artifact.schema_version) {
        1 => {
            if (artifact.results.len != 0) return error.MixedMetrics;
            for (artifact.runs) |r| {
                var details: usize = 0;
                for (r.sessions, 0..) |session, index| {
                    if (session.failure != null or session.stage != .complete) {
                        try failed.append(arena, try sessionDetail(arena, r.profile, r.run, index, session));
                        details += 1;
                    }
                }
                if (r.failures != 0 and details == 0) {
                    try failed.append(arena, try arena.print("{s} run {d}: {d} failures", .{ r.profile, r.run, r.failures }));
                }
                inline for (.{ "startup_ns", "first_ns", "subsequent_ns" }) |field| {
                    if (@field(r, field)) |stats| {
                        const key = try arena.print("{s} run {d} {s}", .{ r.profile, r.run, field });
                        try insert(arena, out, key, .{ .value = .{ .stats = stats } });
                    } else if (r.failures == 0) return error.InvalidArtifact;
                }
            }
        },
        2 => {
            if (artifact.quick == null or artifact.metadata.filesystem == null or artifact.runs.len != 0)
                return error.InvalidArtifact;
            schedule.attempts = artifact.attempts;
            for (artifact.attempts) |attempt| {
                if (attempt.failure == null and eql(attempt.stage, "complete")) continue;
                try failed.append(arena, try attemptDetail(arena, attempt));
            }
            for (artifact.results) |r| {
                const key = try arena.print("{s} {s} {s}/{d} {s}", .{ r.editor, r.side, r.workload, r.size, r.metric });
                try insert(arena, out, key, .{
                    .value = .{
                        .stats = .{ .n = r.n, .median = r.median_ns, .p95 = r.p95_ns, .mad = r.mad_ns },
                        .peak_kib = r.peak_kib,
                        .informational = !eql(r.editor, "fie"),
                    },
                });
            }
        },
        else => return error.UnsupportedSchemaVersion,
    }
    if (artifact.failures != 0 and failed.items.len == 0) {
        try failed.append(arena, try arena.print("measurement reported {d} failures", .{artifact.failures}));
    }
    var raw_error: ?[]const u8 = null;
    if (artifact.failures == 0 and failed.items.len == 0) {
        const validation = if (artifact.schema_version == 1) checkTyping(arena, artifact) else checkSuite(arena, artifact, out);
        validation catch |err| {
            raw_error = @errorName(err);
        };
    }
    return .{
        .raw_error = raw_error,
        .paired_sha256 = try pairedHash(artifact.binaries, artifact.metadata.fie_sha256),
        .kind = if (artifact.schema_version == 1) .typing else .suite,
        .metadata = artifact.metadata,
        .quick = artifact.quick,
        .failures = @max(artifact.failures, failed.items.len),
        .failed = failed.items,
    };
}

fn build(arena: Allocator, result: *Comparison, left_data: []const u8, right_data: []const u8) !void {
    var before: Index = .empty;
    var after: Index = .empty;
    result.baseline = try collect(arena, &before, left_data, &result.baseline_schedule);
    result.candidate = try collect(arena, &after, right_data, &result.candidate_schedule);
    const left = result.baseline.?;
    const right = result.candidate.?;
    if (left.kind != right.kind) return error.IncompatibleArtifactTypes;
    for (before.keys()) |key| if (!after.contains(key)) try result.missing.append(arena, key);
    for (after.keys()) |key| if (!before.contains(key)) try result.added.append(arena, key);
    if (left.failures != 0 or right.failures != 0) return error.FailedArtifact;
    if (left.quick != right.quick) return error.QuickMismatch;
    const a = left.metadata;
    const b = right.metadata;
    if (left.kind == .native) {
        if (!eql(a.harness_sha256.?, b.harness_sha256.?)) return error.RunnerMismatch;
    } else {
        if (!eql(a.runner_sha256, b.runner_sha256)) return error.RunnerMismatch;
        if (a.fixture_sha256 == null or b.fixture_sha256 == null or a.fie_sha256 == null or b.fie_sha256 == null)
            return error.InvalidArtifact;
    }
    if (!eql(a.kernel, b.kernel) or !eql(a.cpu, b.cpu) or !eql(a.zig, b.zig) or
        !eql(a.optimize, b.optimize) or !eql(a.terminal, b.terminal)) return error.HostMismatch;
    if (!eql(a.filesystem orelse "", b.filesystem orelse "")) return error.FilesystemMismatch;
    if (result.missing.items.len != 0 or result.added.items.len != 0) return error.MixedMetrics;
    if (!eql(a.workload, b.workload) or !eql(a.fixture_sha256 orelse "", b.fixture_sha256 orelse ""))
        return error.WorkloadMismatch;
    if (left.kind == .suite) {
        if (!eql(left.paired_sha256 orelse "", right.paired_sha256 orelse "")) return error.BinaryMismatch;
        const old_schedule = result.baseline_schedule.attempts;
        const new_schedule = result.candidate_schedule.attempts;
        if (old_schedule.len != new_schedule.len) return error.ScheduleMismatch;
        for (old_schedule, new_schedule) |old, new| {
            if (!eql(old.editor, new.editor) or !eql(old.side, new.side) or
                !eql(old.workload, new.workload) or old.size != new.size) return error.ScheduleMismatch;
        }
    }
    if (before.count() == 0) return error.InvalidArtifact;
    const changes = try arena.alloc(regression.Change, before.count());
    for (before.keys(), before.values(), changes) |name, old, *new_changes| {
        const new = after.get(name).?;
        if (new.value.stats.n != old.value.stats.n) return error.SampleCountMismatch;
        inline for (.{ "peak_kib", "retained_text_bytes", "overhead_bytes" }) |field| {
            if ((@field(old.value, field) == null) != (@field(new.value, field) == null)) return error.MixedMetrics;
        }
        new_changes.* = try regression.change(name, old.value, new.value);
    }
    if (left.raw_error != null or right.raw_error != null) return error.InvalidRawMeasurements;
    for (before.keys(), before.values()) |name, old| {
        const new = after.get(name).?;
        if (old.operations != new.operations) return error.OperationsMismatch;
        if (old.bytes != new.bytes) return error.BytesMismatch;
    }
    regression.rank(changes);
    result.changes = changes;
}

fn compareBytes(arena: Allocator, left: []const u8, right: []const u8) !void {
    var result: Comparison = .{};
    try build(arena, &result, left, right);
}

// Only called after the raw artifact is closed. Even failed measurements
// produce a diagnostic report; they must never yield a valid ranking.
pub fn finish(io: std.Io, arena: Allocator, outputs: @import("report.zig").Outputs, path: []const u8, failed: bool) !void {
    if (outputs.baseline) |baseline| {
        const output = outputs.report orelse try arena.print("{s}.report.json", .{path});
        try compare(io, arena, baseline, path, output);
    }
    if (failed) return error.InvalidMeasurement;
}

fn checkArtifactPath(io: std.Io, cwd: std.Io.Dir, path: []const u8) !void {
    const stat = cwd.statFile(io, path, .{}) catch |err| {
        std.debug.print("Comparison invalid: {s}: {s}\n", .{ @errorName(err), path });
        return err;
    };
    if (stat.kind != .file) {
        std.debug.print("Comparison invalid: NotRegularFile: {s}\n", .{path});
        return error.NotRegularFile;
    }
}

fn readArtifact(io: std.Io, cwd: std.Io.Dir, arena: Allocator, path: []const u8) ![]const u8 {
    return cwd.readFileAlloc(io, path, arena, .limited(max_artifact_bytes)) catch |err| {
        std.debug.print("Comparison invalid: {s}: {s}\n", .{ @errorName(err), path });
        return err;
    };
}

pub fn compare(io: std.Io, arena: Allocator, left: []const u8, right: []const u8, output: ?[]const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try checkArtifactPath(io, cwd, left);
    try checkArtifactPath(io, cwd, right);
    const left_data = try readArtifact(io, cwd, arena, left);
    const right_data = try readArtifact(io, cwd, arena, right);
    var result: Comparison = .{};
    var failure: ?anyerror = null;
    build(arena, &result, left_data, right_data) catch |err| {
        failure = err;
    };
    if (failure) |err| {
        std.debug.print("Comparison invalid: {s}\n", .{@errorName(err)});
        std.debug.print("  baseline path: {s}\n", .{left});
        std.debug.print("  candidate path: {s}\n", .{right});
        for (result.missing.items) |key| std.debug.print("  missing: {s}\n", .{key});
        for (result.added.items) |key| std.debug.print("  added: {s}\n", .{key});
        for ([_]?Source{ result.baseline, result.candidate }, [_][]const u8{ "baseline", "candidate" }) |maybe, label| {
            const source = maybe orelse continue;
            if (source.raw_error) |reason| std.debug.print("  {s}: {s}\n", .{ label, reason });
            if (source.failures != 0) std.debug.print("  {s}: {d} failures\n", .{ label, source.failures });
            for (source.failed) |detail| std.debug.print("    {s}\n", .{detail});
            const metadata = source.metadata;
            std.debug.print("    metadata: runner={s} harness={s} fie={s} fixture={s} workload={s} filesystem={s}\n", .{
                metadata.runner_sha256,
                metadata.harness_sha256 orelse "-",
                metadata.fie_sha256 orelse "-",
                metadata.fixture_sha256 orelse "-",
                metadata.workload,
                metadata.filesystem orelse "-",
            });
            std.debug.print("    host: cpu={s} kernel={s} zig={s} optimize={s} terminal={s}\n", .{
                metadata.cpu,
                metadata.kernel,
                metadata.zig,
                metadata.optimize,
                metadata.terminal,
            });
        }
    } else {
        std.debug.print("Candidate - baseline ({s}), largest median increase first\n", .{
            if (result.baseline.?.kind == .native) "ns/op" else "ns",
        });
        regression.print(result.changes);
    }

    if (output) |path| {
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
        const file = try cwd.createFile(io, path, .{ .exclusive = true });
        defer file.close(io);
        var buf: [16384]u8 = undefined;
        var writer = file.writer(io, &buf);
        try std.json.Stringify.value(.{
            .schema_version = 1,
            .kind = "regression",
            .baseline_path = left,
            .candidate_path = right,
            .baseline = result.baseline,
            .candidate = result.candidate,
            .valid = failure == null,
            .reason = if (failure) |err| @errorName(err) else null,
            .missing = result.missing.items,
            .added = result.added.items,
            .changes = result.changes,
        }, .{}, &writer.interface);
        try writer.interface.flush();
        std.debug.print("Regression report: {s}\n", .{path});
    }
    if (failure) |err| return err;
}

const suite_fixture =
    \\{
    \\  "schema_version": 2,
    \\  "metadata": {
    \\    "revision": "abc",
    \\    "runner_sha256": "runner",
    \\    "fie_sha256": "fie-left",
    \\    "fixture_sha256": "fixture",
    \\    "kernel": "kernel-a",
    \\    "cpu": "cpu-a",
    \\    "zig": "0.17.1",
    \\    "optimize": "ReleaseFast",
    \\    "terminal": "term-a",
    \\    "workload": "suite-v1",
    \\    "filesystem": "ext4"
    \\  },
    \\  "quick": false,
    \\  "failures": 0,
    \\  "results": [
    \\    {
    \\      "editor": "fie",
    \\      "side": "current",
    \\      "workload": "save",
    \\      "size": 65536,
    \\      "metric": "save",
    \\      "n": 5,
    \\      "median_ns": 100.0,
    \\      "p95_ns": 120.0,
    \\      "mad_ns": 5.0,
    \\      "peak_kib": 2048
    \\    }
    \\  ]
    \\}
;

const report_fixture =
    \\{
    \\  "schema_version": 1,
    \\  "metadata": {
    \\    "revision": "abc",
    \\    "runner_sha256": "runner",
    \\    "fie_sha256": "fie-left",
    \\    "fixture_sha256": "fixture",
    \\    "kernel": "kernel-a",
    \\    "cpu": "cpu-a",
    \\    "zig": "0.17.1",
    \\    "optimize": "ReleaseFast",
    \\    "terminal": "term-a",
    \\    "workload": "fie-typing-v1",
    \\    "filesystem": "ext4"
    \\  },
    \\  "failures": 0,
    \\  "runs": [
    \\    {
    \\      "run": 1,
    \\      "profile": "text",
    \\      "failures": 0,
    \\      "startup_ns": {"n": 5, "median": 10.0, "p95": 12.0, "mad": 1.0},
    \\      "first_ns": {"n": 5, "median": 20.0, "p95": 22.0, "mad": 2.0},
    \\      "subsequent_ns": {"n": 80, "median": 30.0, "p95": 35.0, "mad": 3.0}
    \\    }
    \\  ],
    \\  "calibration_failure": null
    \\}
;

test "failed and missing measurements leave diagnostics, never a partial ranking" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const changed = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"metric\": \"save\"", "\"metric\": \"scroll\"");
    var result: Comparison = .{};
    try std.testing.expectError(error.MixedMetrics, build(arena, &result, suite_fixture, changed));
    try std.testing.expectEqualStrings("fie current save/65536 save", result.missing.items[0]);
    try std.testing.expectEqualStrings("fie current save/65536 scroll", result.added.items[0]);
    try std.testing.expectEqual(@as(usize, 0), result.changes.len);

    const failed = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"failures\": 0",
        \\"failures": 1, "attempts": [{"workload":"save","size":65536,"editor":"fie","side":"current","stage":"enter","failure":"Timeout","warmup":false,"repetition":0,"fixture_sha256":null,"samples":[]}]
    );
    result = .{};
    try std.testing.expectError(error.FailedArtifact, build(arena, &result, suite_fixture, failed));
    try std.testing.expectEqualStrings("fie save/65536 enter: Timeout", result.candidate.?.failed[0]);
    try std.testing.expectEqual(@as(usize, 0), result.changes.len);
}

test "summaries without raw trials or sessions cannot be ranked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const suite_right = try std.mem.replaceOwned(u8, arena, suite_fixture, "fie-left", "fie-right");
    try std.testing.expectError(error.InvalidRawMeasurements, compareBytes(arena, suite_fixture, suite_right));

    const report_right = try std.mem.replaceOwned(u8, arena, report_fixture, "fie-left", "fie-right");
    try std.testing.expectError(error.InvalidRawMeasurements, compareBytes(arena, report_fixture, report_right));
}

test "compare rejects incompatible artifacts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.IncompatibleArtifactTypes, compareBytes(arena, suite_fixture, report_fixture));

    const host = try std.mem.replaceOwned(u8, arena, suite_fixture, "cpu-a", "cpu-b");
    try std.testing.expectError(error.HostMismatch, compareBytes(arena, suite_fixture, host));

    const runner = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"runner\"", "\"other-runner\"");
    try std.testing.expectError(error.RunnerMismatch, compareBytes(arena, suite_fixture, runner));

    const workload = try std.mem.replaceOwned(u8, arena, suite_fixture, "suite-v1", "suite-v2");
    try std.testing.expectError(error.WorkloadMismatch, compareBytes(arena, suite_fixture, workload));

    const data = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"fixture\"", "\"changed\"");
    try std.testing.expectError(error.WorkloadMismatch, compareBytes(arena, suite_fixture, data));

    const sample_count = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"n\": 5", "\"n\": 2");
    try std.testing.expectError(error.SampleCountMismatch, compareBytes(arena, suite_fixture, sample_count));

    const failed = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"failures\": 0", "\"failures\": 1");
    try std.testing.expectError(error.FailedArtifact, compareBytes(arena, suite_fixture, failed));

    const metric = try std.mem.replaceOwned(u8, arena, suite_fixture, "\"metric\": \"save\"", "\"metric\": \"other\"");
    try std.testing.expectError(error.MixedMetrics, compareBytes(arena, suite_fixture, metric));
}

const TestResult = struct {
    editor: []const u8,
    side: []const u8 = "current",
    workload: []const u8,
    size: usize,
    metric: []const u8,
    n: usize,
    median_ns: f64,
    p95_ns: f64,
    mad_ns: f64,
    peak_kib: ?usize = null,
};

const TestSuite = struct {
    schema_version: usize = 2,
    metadata: Metadata,
    quick: bool = true,
    binaries: []const Binary = &.{},
    attempts: []const Attempt = &.{},
    results: []const TestResult = &.{},
    failures: usize = 0,
};

const ReportSession = @import("report.zig").Session;

const TestRun = struct {
    run: usize,
    profile: []const u8,
    startup_ns: ?Stats = null,
    first_ns: ?Stats = null,
    subsequent_ns: ?Stats = null,
    failures: usize = 0,
    sessions: []const ReportSession = &.{},
};

const TestReport = struct {
    schema_version: usize = 1,
    metadata: Metadata,
    failures: usize = 0,
    runs: []const TestRun,
    calibration: []const Calibration = &.{},
    controls: ?[]const Control = null,
    calibration_failure: ?CalibrationFailure = null,
    run_median_range_ns: Ranges,
};

const TestNativeSummary = struct { metric: []const u8, size: usize, ns_per_op: Stats };
const TestNative = struct {
    schema_version: usize = 1,
    kind: []const u8 = "native",
    quick: bool = true,
    revision: ?[]const u8 = null,
    runner_sha256: []const u8 = "runner",
    harness_sha256: []const u8 = "harness",
    zig: []const u8 = "0.17.1",
    optimize: []const u8 = "ReleaseFast",
    cpu: []const u8 = "cpu-a",
    kernel: []const u8 = "kernel-a",
    workload: []const u8 = "native-v1",
    failure: ?[]const u8 = null,
    samples: []const @import("samples.zig").Sample,
    results: []const TestNativeSummary,
};

fn encode(arena: Allocator, value: anytype) ![]const u8 {
    var storage: std.Io.Writer.Allocating = .init(arena);
    defer storage.deinit();
    try std.json.Stringify.value(value, .{}, &storage.writer);
    return try arena.dupe(u8, storage.writer.buffered());
}

fn fixtureDigest(arena: Allocator, workload: []const u8, hash: []const u8) ![]const u8 {
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    digest.update(workload);
    digest.update(hash);
    const hex = std.fmt.bytesToHex(digest.finalResult(), .lower);
    return arena.dupe(u8, hex[0..]);
}

fn suiteMetadata(arena: Allocator, fie_sha: []const u8, workload: []const u8, hash: []const u8) !Metadata {
    return .{
        .revision = "abc",
        .runner_sha256 = "runner",
        .fie_sha256 = fie_sha,
        .fixture_sha256 = try fixtureDigest(arena, workload, hash),
        .kernel = "kernel-a",
        .cpu = "cpu-a",
        .zig = "0.17.1",
        .optimize = "ReleaseFast",
        .terminal = "term-a",
        .workload = "suite-v1",
        .filesystem = "ext4",
    };
}

fn testMetadata() Metadata {
    return .{
        .revision = "abc",
        .runner_sha256 = "runner",
        .fie_sha256 = "fie-left",
        .fixture_sha256 = "fixture",
        .kernel = "kernel-a",
        .cpu = "cpu-a",
        .zig = "0.17.1",
        .optimize = "ReleaseFast",
        .terminal = "term-a",
        .workload = "fie-typing-v1",
        .filesystem = "ext4",
    };
}

fn testSample(metric: []const u8, ns: u64, operations: usize, bytes: usize, hwm: ?usize) AttemptSample {
    return .{
        .metric = metric,
        .ns = ns,
        .hwm_kib = hwm,
        .operations = operations,
        .bytes = bytes,
    };
}

fn testAttempt(workload: []const u8, size: usize, editor: []const u8, side: []const u8, repetition: usize, warmup: bool, fixture_hash: []const u8, samples: []const AttemptSample) Attempt {
    return .{
        .workload = workload,
        .size = size,
        .editor = editor,
        .side = side,
        .stage = "complete",
        .failure = null,
        .warmup = warmup,
        .repetition = repetition,
        .elapsed_ns = 100,
        .status = 9,
        .wait4_peak_kib = null,
        .fixture_sha256 = fixture_hash,
        .samples = samples,
    };
}

fn rawError(arena: Allocator, bytes: []const u8) !?[]const u8 {
    var out: Index = .empty;
    var schedule: Schedule = .{};
    const source = try collect(arena, &out, bytes, &schedule);
    return source.raw_error;
}

fn testRuns(sessions: []const ReportSession) [2]TestRun {
    const startup: Stats = .{ .n = 3, .median = 10, .p95 = 10, .mad = 0 };
    const first: Stats = .{ .n = 3, .median = 20, .p95 = 20, .mad = 0 };
    const later: Stats = .{ .n = 48, .median = 30, .p95 = 30, .mad = 0 };
    return .{
        .{ .run = 1, .profile = "text", .startup_ns = startup, .first_ns = first, .subsequent_ns = later, .sessions = sessions },
        .{ .run = 1, .profile = "zig", .startup_ns = startup, .first_ns = first, .subsequent_ns = later, .sessions = sessions },
    };
}

test "suite validation enforces ordered schedule, status, fixtures, multiplicity and counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixture_hash = "fixture-save";
    const samples = [_]AttemptSample{testSample("save", 100, 1, 0, 2048)};
    const binaries = [_]Binary{.{ .editor = "fie", .side = "current", .path = "/fie", .sha256 = "fie-a" }};
    const attempts = [_]Attempt{testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &samples)};
    const results = [_]TestResult{.{
        .editor = "fie",
        .side = "current",
        .workload = "save",
        .size = 65536,
        .metric = "save",
        .n = 1,
        .median_ns = 100,
        .p95_ns = 100,
        .mad_ns = 0,
        .peak_kib = 2048,
    }};
    const meta = try suiteMetadata(arena, "fie-a", "save", fixture_hash);
    const valid = try encode(arena, TestSuite{ .metadata = meta, .binaries = &binaries, .attempts = &attempts, .results = &results });
    try compareBytes(arena, valid, valid);

    var bad_status = [_]Attempt{attempts[0]};
    bad_status[0].status = 8;
    const bad_status_bytes = try encode(arena, TestSuite{ .metadata = meta, .binaries = &binaries, .attempts = &bad_status, .results = &results });
    try std.testing.expectEqualStrings("UnexpectedExit", (try rawError(arena, bad_status_bytes)).?);

    const duplicated = [_]AttemptSample{ testSample("save", 100, 1, 0, 2048), testSample("save", 101, 1, 0, 2048) };
    const duplicate_attempts = [_]Attempt{testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &duplicated)};
    const duplicate_bytes = try encode(arena, TestSuite{ .metadata = meta, .binaries = &binaries, .attempts = &duplicate_attempts, .results = &results });
    try std.testing.expectEqualStrings("SampleCountMismatch", (try rawError(arena, duplicate_bytes)).?);

    var diagnostic_attempts = [_]Attempt{testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &samples)};
    diagnostic_attempts[0].stage = "enter";
    diagnostic_attempts[0].failure = "Timeout";
    diagnostic_attempts[0].elapsed_ns = 123;
    diagnostic_attempts[0].wait4_peak_kib = 77;
    const diagnostic_bytes = try encode(arena, TestSuite{
        .metadata = meta,
        .binaries = &binaries,
        .attempts = &diagnostic_attempts,
        .results = &results,
        .failures = 1,
    });
    var diagnostic_rows: Index = .empty;
    var diagnostic_schedule: Schedule = .{};
    const diagnostic_source = try collect(arena, &diagnostic_rows, diagnostic_bytes, &diagnostic_schedule);
    try std.testing.expectEqualStrings(
        "fie save/65536 enter: Timeout [status 9, elapsed 123 ns, peak 77 KiB]",
        diagnostic_source.failed[0],
    );

    const two_binaries = [_]Binary{
        .{ .editor = "fie", .side = "current", .path = "/fie", .sha256 = "fie-a" },
        .{ .editor = "fie", .side = "baseline", .path = "/old", .sha256 = "base-a" },
    };
    const current_samples = [_]AttemptSample{testSample("save", 100, 1, 0, 2048)};
    const baseline_samples = [_]AttemptSample{testSample("save", 110, 1, 0, 2048)};
    const ordered_attempts = [_]Attempt{
        testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &current_samples),
        testAttempt("save", 65536, "fie", "baseline", 0, false, fixture_hash, &baseline_samples),
    };
    const two_results = [_]TestResult{
        .{ .editor = "fie", .side = "current", .workload = "save", .size = 65536, .metric = "save", .n = 1, .median_ns = 100, .p95_ns = 100, .mad_ns = 0, .peak_kib = 2048 },
        .{ .editor = "fie", .side = "baseline", .workload = "save", .size = 65536, .metric = "save", .n = 1, .median_ns = 110, .p95_ns = 110, .mad_ns = 0, .peak_kib = 2048 },
    };
    const against_meta = try suiteMetadata(arena, "fie-a", "save", fixture_hash);
    const against_valid = try encode(arena, TestSuite{ .metadata = against_meta, .binaries = &two_binaries, .attempts = &ordered_attempts, .results = &two_results });
    try compareBytes(arena, against_valid, against_valid);

    const swapped_attempts = [_]Attempt{ ordered_attempts[1], ordered_attempts[0] };
    const swapped_bytes = try encode(arena, TestSuite{ .metadata = against_meta, .binaries = &two_binaries, .attempts = &swapped_attempts, .results = &two_results });
    try std.testing.expectEqualStrings("InvalidSchedule", (try rawError(arena, swapped_bytes)).?);

    const reversed_binaries = [_]Binary{ two_binaries[1], .{ .editor = "fie", .side = "current", .path = "/fie", .sha256 = "fie-b" } };
    const reversed_meta = try suiteMetadata(arena, "fie-b", "save", fixture_hash);
    const reversed_bytes = try encode(arena, TestSuite{ .metadata = reversed_meta, .binaries = &reversed_binaries, .attempts = &swapped_attempts, .results = &two_results });
    try std.testing.expectError(error.ScheduleMismatch, compareBytes(arena, against_valid, reversed_bytes));

    const different_baseline = [_]Binary{
        .{ .editor = "fie", .side = "current", .path = "/fie", .sha256 = "fie-b" },
        .{ .editor = "fie", .side = "baseline", .path = "/other", .sha256 = "base-b" },
    };
    const different_meta = try suiteMetadata(arena, "fie-b", "save", fixture_hash);
    const different_bytes = try encode(arena, TestSuite{ .metadata = different_meta, .binaries = &different_baseline, .attempts = &ordered_attempts, .results = &two_results });
    try std.testing.expectError(error.BinaryMismatch, compareBytes(arena, against_valid, different_bytes));

    const fixture_mismatch_attempts = [_]Attempt{
        testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &current_samples),
        testAttempt("save", 65536, "fie", "baseline", 0, false, "fixture-other", &baseline_samples),
    };
    const fixture_mismatch_bytes = try encode(arena, TestSuite{ .metadata = against_meta, .binaries = &two_binaries, .attempts = &fixture_mismatch_attempts, .results = &two_results });
    try std.testing.expectEqualStrings("WorkloadMismatch", (try rawError(arena, fixture_mismatch_bytes)).?);

    const operations_samples = [_]AttemptSample{testSample("save", 110, 2, 0, 2048)};
    const operations_attempts = [_]Attempt{
        testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &current_samples),
        testAttempt("save", 65536, "fie", "baseline", 0, false, fixture_hash, &operations_samples),
    };
    const operations_bytes = try encode(arena, TestSuite{ .metadata = against_meta, .binaries = &two_binaries, .attempts = &operations_attempts, .results = &two_results });
    try std.testing.expectEqualStrings("OperationsMismatch", (try rawError(arena, operations_bytes)).?);

    const bytes_samples = [_]AttemptSample{testSample("save", 110, 1, 4, 2048)};
    const bytes_attempts = [_]Attempt{
        testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &current_samples),
        testAttempt("save", 65536, "fie", "baseline", 0, false, fixture_hash, &bytes_samples),
    };
    const bytes_bytes = try encode(arena, TestSuite{ .metadata = against_meta, .binaries = &two_binaries, .attempts = &bytes_attempts, .results = &two_results });
    try std.testing.expectEqualStrings("BytesMismatch", (try rawError(arena, bytes_bytes)).?);

    const other_samples = [_]AttemptSample{testSample("other", 110, 1, 0, 2048)};
    const metric_attempts = [_]Attempt{
        testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &current_samples),
        testAttempt("save", 65536, "fie", "baseline", 0, false, fixture_hash, &other_samples),
    };
    const metric_bytes = try encode(arena, TestSuite{ .metadata = against_meta, .binaries = &two_binaries, .attempts = &metric_attempts, .results = &two_results });
    try std.testing.expectEqualStrings("MixedMetrics", (try rawError(arena, metric_bytes)).?);

    const other_meta = try suiteMetadata(arena, "fie-a", "save", fixture_hash);
    const operations_single_attempts = [_]Attempt{testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &current_samples)};
    const operations_single_samples = [_]AttemptSample{testSample("save", 100, 2, 0, 2048)};
    const operations_single = [_]Attempt{testAttempt("save", 65536, "fie", "current", 0, false, fixture_hash, &operations_single_samples)};
    const single_bytes_a = try encode(arena, TestSuite{ .metadata = meta, .binaries = &binaries, .attempts = &operations_single_attempts, .results = &results });
    const single_results_ops = [_]TestResult{.{
        .editor = "fie",
        .side = "current",
        .workload = "save",
        .size = 65536,
        .metric = "save",
        .n = 1,
        .median_ns = 100,
        .p95_ns = 100,
        .mad_ns = 0,
        .peak_kib = 2048,
    }};
    const single_bytes_b = try encode(arena, TestSuite{ .metadata = other_meta, .binaries = &binaries, .attempts = &operations_single, .results = &single_results_ops });
    try std.testing.expectError(error.OperationsMismatch, compareBytes(arena, single_bytes_a, single_bytes_b));
}

test "compare rejects nonregular paths before reading" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.testing.expectError(error.NotRegularFile, compare(io, arena, directory, directory, null));
}

test "native validation enforces unique repetitions and matching operations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Sample = @import("samples.zig").Sample;
    const sample_one = [_]Sample{.{
        .metric = "layout_width",
        .size = 10,
        .repetition = 0,
        .ns = 100,
        .operations = 2,
        .retained_text_bytes = null,
        .overhead_bytes = null,
    }};
    const result_one = [_]TestNativeSummary{.{
        .metric = "layout_width",
        .size = 10,
        .ns_per_op = .{ .n = 1, .median = 50, .p95 = 50, .mad = 0 },
    }};
    const native_a = try encode(arena, TestNative{ .samples = &sample_one, .results = &result_one });
    try compareBytes(arena, native_a, native_a);

    const duplicate_samples = [_]Sample{ sample_one[0], sample_one[0] };
    const duplicate = try encode(arena, TestNative{ .samples = &duplicate_samples, .results = &result_one });
    try std.testing.expectError(error.DuplicateRepetition, compareBytes(arena, duplicate, duplicate));

    const sample_large_ops = [_]Sample{.{
        .metric = "layout_width",
        .size = 10,
        .repetition = 0,
        .ns = 200,
        .operations = 4,
        .retained_text_bytes = null,
        .overhead_bytes = null,
    }};
    const native_b = try encode(arena, TestNative{ .samples = &sample_large_ops, .results = &result_one });
    try std.testing.expectError(error.OperationsMismatch, compareBytes(arena, native_a, native_b));

    const mixed_ops = [_]Sample{
        .{ .metric = "layout_width", .size = 10, .repetition = 0, .ns = 100, .operations = 2, .retained_text_bytes = null, .overhead_bytes = null },
        .{ .metric = "layout_width", .size = 10, .repetition = 1, .ns = 200, .operations = 4, .retained_text_bytes = null, .overhead_bytes = null },
        .{ .metric = "layout_width", .size = 10, .repetition = 2, .ns = 300, .operations = 2, .retained_text_bytes = null, .overhead_bytes = null },
    };
    const result_three = [_]TestNativeSummary{.{
        .metric = "layout_width",
        .size = 10,
        .ns_per_op = .{ .n = 3, .median = 100, .p95 = 100, .mad = 0 },
    }};
    const mixed = try encode(arena, TestNative{ .quick = false, .samples = &mixed_ops, .results = &result_three });
    try std.testing.expectError(error.OperationsMismatch, compareBytes(arena, mixed, mixed));
}

test "M1 validation checks controls, ranges, status, medians and failure details" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta = testMetadata();

    var pairs: [30]Calibration = undefined;
    const shapes = [_]Shape{ .small, .full, .split };
    for (&pairs, 0..) |*pair, index| {
        pair.* = .{ .shape = shapes[index % 3], .online_ns = @intCast(100 + index), .drain_ns = @intCast(50 + index) };
    }
    var controls: [3]Control = undefined;
    for (&controls, 0..) |*control, shape_index| {
        var online: [10]f64 = undefined;
        var drain: [10]f64 = undefined;
        var delta: [10]f64 = undefined;
        var count: usize = 0;
        for (pairs) |pair| {
            if (@backingInt(pair.shape) != shape_index) continue;
            online[count] = @floatFromInt(pair.online_ns);
            drain[count] = @floatFromInt(pair.drain_ns);
            delta[count] = online[count] - drain[count];
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 10), count);
        control.* = .{
            .shape = shapes[shape_index],
            .online_ns = Stats.summarize(&online).?,
            .drain_ns = Stats.summarize(&drain).?,
            .difference_ns = Stats.summarize(&delta).?,
        };
    }
    const control_slice: []const Control = controls[0..];

    var sessions: [4]ReportSession = undefined;
    for (&sessions, 0..) |*session, index| {
        session.* = .{
            .warmup = index == 0,
            .stage = .complete,
            .bytes = 10,
            .elapsed_ns = 100,
            .exit_status = 9,
            .failure = null,
        };
        const value: u64 = if (index == 0) 7 else 30;
        for (&session.subsequent_ns) |*slot| slot.* = value;
        if (index == 0) {
            session.startup_ns = 5;
            session.first_ns = 6;
            session.subsequent_median_ns = null;
        } else {
            session.startup_ns = 10;
            session.first_ns = 20;
            session.subsequent_median_ns = 30.0;
        }
    }
    const runs = testRuns(sessions[0..]);
    const ranges: Ranges = .{ .text = .{}, .zig = .{} };
    const report = try encode(arena, TestReport{
        .metadata = meta,
        .runs = &runs,
        .calibration = &pairs,
        .controls = control_slice,
        .run_median_range_ns = ranges,
    });
    var rows: Index = .empty;
    var schedule: Schedule = .{};
    const source = try collect(arena, &rows, report, &schedule);
    try std.testing.expect(source.raw_error == null);

    const bad_exit = try std.mem.replaceOwned(u8, arena, report, "\"exit_status\":9", "\"exit_status\":8");
    try std.testing.expectEqualStrings("UnexpectedExit", (try rawError(arena, bad_exit)).?);

    const missing_controls = try encode(arena, TestReport{
        .metadata = meta,
        .runs = &runs,
        .calibration = &pairs,
        .controls = null,
        .run_median_range_ns = ranges,
    });
    try std.testing.expectEqualStrings("InvalidArtifact", (try rawError(arena, missing_controls)).?);

    var bad_median_sessions = sessions;
    bad_median_sessions[1].subsequent_median_ns = 31.0;
    const bad_median_runs = testRuns(bad_median_sessions[0..]);
    const bad_median = try encode(arena, TestReport{
        .metadata = meta,
        .runs = &bad_median_runs,
        .calibration = &pairs,
        .controls = control_slice,
        .run_median_range_ns = ranges,
    });
    try std.testing.expectEqualStrings("SummaryMismatch", (try rawError(arena, bad_median)).?);

    var bad_pairs = pairs;
    std.mem.swap(Calibration, &bad_pairs[0], &bad_pairs[1]);
    const bad_calibration = try encode(arena, TestReport{
        .metadata = meta,
        .runs = &runs,
        .calibration = &bad_pairs,
        .controls = control_slice,
        .run_median_range_ns = ranges,
    });
    try std.testing.expectEqualStrings("MissingCalibration", (try rawError(arena, bad_calibration)).?);

    var failed_sessions = sessions;
    failed_sessions[1].failure = "Timeout";
    failed_sessions[1].stage = .edit;
    const failed_runs = testRuns(failed_sessions[0..]);
    const failed_report = try encode(arena, TestReport{
        .metadata = meta,
        .failures = 1,
        .runs = &failed_runs,
        .calibration = &pairs,
        .controls = control_slice,
        .run_median_range_ns = ranges,
    });
    var failed_rows: Index = .empty;
    var failed_schedule: Schedule = .{};
    const failed_source = try collect(arena, &failed_rows, failed_report, &failed_schedule);
    try std.testing.expect(std.mem.indexOf(u8, failed_source.failed[0], "text run 1 session 1 edit: Timeout") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed_source.failed[0], "10 bytes") != null);
}
