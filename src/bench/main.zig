const std = @import("std");
const Pty = @import("pty.zig");
const vt = @import("vt.zig");
const fixture = @import("fixture.zig");
const calibration = @import("calibrate.zig");
const report = @import("report.zig");
const Executable = @import("executable.zig").Executable;

const timeout = 5 * std.time.ns_per_s;
const Wire = @import("wire.zig");
const suite = @import("suite.zig");
const comparison = @import("compare.zig");
const Control = enum { normal, withhold, capture };

const Stage = fixture.Stage;

const Expect = struct {
    data: *const [65536]u8,
    profile: fixture.Profile,
    stage: Stage,
    count: usize,

    pub fn check(self: Expect, screen: *const vt.Screen) !void {
        try fixture.verify(screen, self.data, self.profile, self.stage, self.count);
    }
};

const Observer = struct {
    screen: vt.Screen = .{},
    wire: Wire,

    fn frame(
        self: *Observer,
        child: *Pty,
        session: *report.Session,
        start: u64,
        data: *const [65536]u8,
        profile: fixture.Profile,
        stage: Stage,
        count: usize,
    ) !u64 {
        defer session.bytes = self.wire.bytes;
        const expect: Expect = .{ .data = data, .profile = profile, .stage = stage, .count = count };
        return self.wire.expect(child, &self.screen, start, timeout, true, expect);
    }

    fn key(
        self: *Observer,
        child: *Pty,
        session: *report.Session,
        bytes: []const u8,
        data: *const [65536]u8,
        profile: fixture.Profile,
        stage: Stage,
        count: usize,
    ) !u64 {
        const start = Pty.now();
        try child.write(bytes, start + timeout);
        return self.frame(child, session, start, data, profile, stage, count);
    }
};

const Context = struct {
    io: std.Io,
    root: [:0]const u8,
    editor: Executable,
    data: *const [65536]u8,
    launch: usize = 0,

    fn measure(ctx: *Context, profile: fixture.Profile, s: *report.Session, control: Control) !void {
        const io = ctx.io;
        const cwd = std.Io.Dir.cwd();
        var launch_buf: [std.posix.PATH_MAX]u8 = undefined;
        const launch = try std.fmt.bufPrintSentinel(&launch_buf, "{s}/launch-{d}", .{ ctx.root, ctx.launch }, 0);
        ctx.launch += 1;
        try cwd.createDir(io, launch, .fromMode(0o700));

        var child = Pty.open() catch |err| {
            cwd.deleteTree(io, launch) catch |cleanup| std.debug.print(
                "PTY launch cleanup {s}: {s} after {s}\n",
                .{ launch, @errorName(cleanup), @errorName(err) },
            );
            return err;
        };
        var spawned = false;
        var transcript: Wire.Capture = .{};
        defer transcript.deinit();
        defer {
            child.deinit();
            s.exit_status = child.exit_status;
            if (spawned and child.exit_status == null) {
                s.failure = s.failure orelse "UnreapedChild";
                std.debug.print("PTY open {s}: child not reaped at {s}\n", .{ launch, @tagName(s.stage) });
            } else if (s.stage == .complete and !child.cleanup_killed) {
                s.failure = s.failure orelse "UnexpectedExit";
            }
            cwd.deleteTree(io, launch) catch |err| {
                s.failure = s.failure orelse "CleanupFailed";
                std.debug.print("PTY launch cleanup {s}: {s} at {s}\n", .{ launch, @errorName(err), @tagName(s.stage) });
            };
        }

        var file_buf: [std.posix.PATH_MAX]u8 = undefined;
        const file = try std.fmt.bufPrint(&file_buf, "{s}/{s}", .{ launch, profile.name() });
        try cwd.writeFile(io, .{ .sub_path = file, .data = ctx.data });

        var observer: Observer = .{ .wire = .{
            .withhold = control == .withhold,
            .capture = if (control == .capture) &transcript else null,
        } };
        s.stage = .startup;
        const start = Pty.now();
        defer s.elapsed_ns = Pty.now() - start;
        try child.spawn(ctx.editor, profile.name(), launch);
        spawned = true;
        const startup = try observer.frame(&child, s, start, ctx.data, profile, .startup, 0);
        s.startup_ns = startup;
        if (control == .capture) {
            observer.wire.capture = null;
            try replayCapture(&transcript, ctx.data, profile);
            var wrong = observer.screen;
            wrong.bg[0][5] = 256;
            try std.testing.expectError(error.WrongCursor, fixture.verify(&wrong, ctx.data, profile, .startup, 0));
            wrong = observer.screen;
            wrong.chars[20][5] = ' ';
            try std.testing.expectError(error.WrongViewport, fixture.verify(&wrong, ctx.data, profile, .startup, 0));
        }
        s.stage = .moved;
        _ = try observer.key(&child, s, "6l", ctx.data, profile, .moved, 0);
        s.stage = .insert;
        _ = try observer.key(&child, s, "i", ctx.data, profile, .insert, 0);
        s.stage = .edit;
        for (0..fixture.keys.len) |i| {
            const elapsed = try observer.key(&child, s, fixture.keys[i..][0..1], ctx.data, profile, .edit, i + 1);
            if (i == 0) s.first_ns = elapsed else s.subsequent_ns[i - 1] = elapsed;
        }
        s.stage = .complete;
    }
};

// Replay the captured startup through the wire's own decisions. Inserting a
// boundary inside any captured read, or feeding single bytes, must accept the
// same frame offset and count. The stream must also reject a truncated reset.
fn replayCapture(capture: *const Wire.Capture, data: *const [65536]u8, profile: fixture.Profile) !void {
    const alloc = std.heap.page_allocator;
    const reads = try capture.views(alloc);
    defer alloc.free(reads);
    const total = capture.bytes.items.len;
    if (total == 0) return error.MissingExpectedFrame;
    const expect: Expect = .{ .data = data, .profile = profile, .stage = .startup, .count = 0 };

    var base_wire: Wire = .{};
    var base_screen: vt.Screen = .{};
    const base = try base_wire.replay(&base_screen, reads, 100, true, expect);
    if (base.frame_end != total) return error.TrailingAfterFinalFrame;

    var chunks: std.ArrayList([]const u8) = .empty;
    defer chunks.deinit(alloc);
    for (reads, 0..) |read, r| {
        if (read.len < 2) continue;
        for (1..read.len) |cut| {
            chunks.clearRetainingCapacity();
            try chunks.appendSlice(alloc, reads[0..r]);
            try chunks.append(alloc, read[0..cut]);
            try chunks.append(alloc, read[cut..]);
            try chunks.appendSlice(alloc, reads[r + 1 ..]);
            var wire: Wire = .{};
            var screen: vt.Screen = .{};
            const decision = try wire.replay(&screen, chunks.items, 100, true, expect);
            if (decision.frame_end != base.frame_end or decision.frames != base.frames) return error.WrongFrameDecision;
        }
    }

    chunks.clearRetainingCapacity();
    for (0..total) |i| try chunks.append(alloc, capture.bytes.items[i .. i + 1]);
    var byte_wire: Wire = .{};
    var byte_screen: vt.Screen = .{};
    const byte_decision = try byte_wire.replay(&byte_screen, chunks.items, 100, true, expect);
    if (byte_decision.frame_end != base.frame_end or byte_decision.frames != base.frames) return error.WrongFrameDecision;

    chunks.clearRetainingCapacity();
    var remaining = total - 1;
    for (reads) |read| {
        if (remaining == 0) break;
        const take = @min(remaining, read.len);
        try chunks.append(alloc, read[0..take]);
        remaining -= take;
    }
    var cut_wire: Wire = .{};
    var cut_screen: vt.Screen = .{};
    try std.testing.expectError(error.IncompleteFrame, cut_wire.replay(&cut_screen, chunks.items, 100, true, expect));
}

fn check(ctx: *Context, runner: Executable) !void {
    for ([_]fixture.Profile{ .text, .zig }) |profile| {
        var s: report.Session = .{ .warmup = false };
        ctx.measure(profile, &s, .capture) catch |err| {
            if (s.failure == null) s.failure = @errorName(err);
        };
        if (s.failure) |reason| {
            std.debug.print("PTY check {s}: {s} at {s} (status {?d})\n", .{
                @tagName(profile), reason, @tagName(s.stage), s.exit_status,
            });
            return error.UnexpectedExit;
        }
    }
    var s: report.Session = .{ .warmup = false };
    try std.testing.expectError(error.HandshakeTimeout, ctx.measure(.text, &s, .withhold));
    var early = try Pty.open();
    defer early.deinit();
    try early.spawn(runner, "--exit", ctx.root);
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.ChildExited, early.read(&buf, Pty.now() + timeout));
    var controls: [6]calibration.Pair = undefined;
    var progress: calibration.Progress = .{};
    try calibration.run(runner, ctx.root, &controls, &progress);
    if (progress.failure != null) return error.UnexpectedExit;
    std.debug.print("PTY: both profiles, startup replay, 17 edits each, withheld DA1, early exit and calibration passed\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const eql = std.mem.eql;
    if (args.len == 2 and eql(u8, args[1], "--child")) return calibration.child(io);
    if (args.len == 2 and eql(u8, args[1], "--exit")) return;
    if (args.len < 2) return error.MissingEditor;
    if (args.len >= 3 and eql(u8, args[2], "--compare")) {
        if (args.len != 5 and args.len != 7) return error.ExpectedTwoArtifacts;
        if (args.len == 7 and (!eql(u8, args[5], "--report") or std.mem.startsWith(u8, args[6], "--")))
            return error.InvalidArguments;
        return comparison.compare(io, arena, args[3], args[4], if (args.len == 7) args[6] else null);
    }
    if (args.len >= 3 and eql(u8, args[2], "--suite")) return suite.run(init, args[1], args[3..]);
    const testing = args.len == 3 and eql(u8, args[2], "--check");
    const cwd = std.Io.Dir.cwd();
    var outputs: report.Outputs = .{};
    var i: usize = 2;
    while (!testing and i < args.len) : (i += 1) {
        if (!try outputs.parse(args, &i)) return error.InvalidArguments;
    }
    if (!testing) try outputs.resolve(io, cwd, arena);
    const runner_path: [:0]const u8 = "/proc/self/exe";
    const runner = try Executable.open(io, runner_path, arena);
    defer runner.close(io);
    const editor_path = try cwd.realPathFileAlloc(io, args[1], arena);
    const editor = try Executable.open(io, editor_path, arena);
    defer editor.close(io);
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const dir = try arena.printSentinel("/tmp/fie-bench-{s}", .{std.fmt.bytesToHex(nonce, .lower)}, 0);
    try cwd.createDir(io, dir, .fromMode(0o700));
    defer cwd.deleteTree(io, dir) catch |err| std.debug.print("PTY cleanup {s}: {s}\n", .{ dir, @errorName(err) });
    var data: [65536]u8 = undefined;
    fixture.generate(&data);
    var ctx: Context = .{
        .io = io,
        .root = dir,
        .editor = editor,
        .data = &data,
    };
    if (testing) return check(&ctx, runner);
    var metadata = try report.Metadata.init(io, arena, runner.sha256, editor.sha256, &data);
    const root = try cwd.openDir(io, dir, .{});
    defer root.close(io);
    metadata.filesystem = try report.filesystem(arena, root);
    const pairs = try arena.alloc(calibration.Pair, if (outputs.quick) 30 else 300);
    var progress: calibration.Progress = .{};
    calibration.run(runner, ctx.root, pairs, &progress) catch |err| {
        if (progress.failure == null) progress.failure = @errorName(err);
    };
    const repeats: usize = if (outputs.quick) 1 else 3;
    const warmups: usize = if (outputs.quick) 1 else 5;
    const profiles = [_]fixture.Profile{ .text, .zig };
    const runs = try arena.alloc(report.Run, repeats * profiles.len);
    for (runs, 0..) |*run, index| {
        const profile = profiles[index % profiles.len];
        run.* = .{
            .profile = profile,
            .run = index / profiles.len + 1,
            .sessions = try arena.alloc(report.Session, warmups + @as(usize, if (outputs.quick) 3 else 100)),
        };
        for (run.sessions, 0..) |*s, id| {
            s.* = .{ .warmup = id < warmups };
            ctx.measure(profile, s, .normal) catch |err| {
                if (s.failure == null) s.failure = @errorName(err);
            };
            if (s.failure) |reason| std.debug.print("{s} session {d}: {s} at {s} (status {?d})\n", .{
                @tagName(profile), id, reason, @tagName(s.stage), s.exit_status,
            });
        }
        try run.summarize(arena);
    }
    const output = outputs.save orelse try arena.print("zig-out/bench/{s}.json", .{std.fmt.bytesToHex(nonce, .lower)});
    report.save(io, arena, output, metadata, runs, pairs[0..progress.completed], progress) catch |err| {
        if (err != error.InvalidMeasurement) return err;
        return comparison.finish(io, arena, outputs, output, true);
    };
    try comparison.finish(io, arena, outputs, output, false);
}

test {
    _ = vt;
    _ = fixture;
    _ = report;
    _ = calibration;
    _ = Pty;
    _ = Wire;
    _ = suite;
    _ = comparison;
}
