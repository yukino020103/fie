const std = @import("std");
const builtin = @import("builtin");
const walker = @import("zlob").walk;
const Task = @import("task.zig").Task;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// zlob's error callback has no context and can run on any worker.
/// Give overlapping walks separate counters, even under the same root.
/// The walker joins its workers before the owner releases the counter.
const Counter = struct {
    busy: std.atomic.Value(bool) = .init(false),
    skipped: std.atomic.Value(usize) = .init(0),

    var slots: [8]Counter = @splat(.{});

    fn acquire(options: *walker.Options) ?*Counter {
        inline for (0..slots.len) |i| {
            const slot = &slots[i];
            if (!slot.busy.swap(true, .acquire)) {
                options.err_callback = struct {
                    fn report(_: [*:0]const u8, _: c_int) callconv(.c) c_int {
                        _ = slots[i].skipped.fetchAdd(1, .monotonic);
                        return 0;
                    }
                }.report;
                return slot;
            }
        }
        // Never report an incomplete walk as complete.
        options.abort_on_error = true;
        return null;
    }
};

/// Return an owned absolute path to the closest enclosing Git or Jujutsu
/// workspace. A Git worktree can have a .git file instead of a directory.
/// Outside a workspace, stay in the supplied working directory.
pub fn workspaceRoot(gpa: Allocator, io: Io, cwd: Io.Dir) ![]u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const start = buf[0..try cwd.realPathFile(io, ".", &buf)];
    var candidate: [Io.Dir.max_path_bytes]u8 = undefined;
    var path: []const u8 = start;
    while (true) {
        // An ancestor needs search permission, not read permission. Never
        // open it, as a searchable but unreadable directory is common.
        const sep = if (std.fs.path.isSep(path[path.len - 1])) "" else std.fs.path.sep_str;
        for ([_][]const u8{ ".git", ".jj" }) |marker| {
            const marker_path = std.fmt.bufPrint(&candidate, "{s}{s}{s}", .{ path, sep, marker }) catch return error.NameTooLong;
            Io.Dir.accessAbsolute(io, marker_path, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return gpa.dupe(u8, path);
        }
        path = std.fs.path.dirname(path) orelse return gpa.dupe(u8, start);
    }
}

/// Owns the bytes of its relative paths, including after the walk closes.
/// Paths are filesystem bytes, which need not be valid UTF-8.
pub const Batch = struct {
    gpa: Allocator,
    names: [128][]const u8 = undefined,
    len: usize = 0,
    storage: std.heap.ArenaAllocator,

    pub fn paths(self: *const Batch) []const []const u8 {
        return self.names[0..self.len];
    }

    pub fn deinit(self: *Batch) void {
        self.storage.deinit();
        self.gpa.destroy(self);
    }
};

/// A nonblocking wake-up hook. May run concurrently on worker threads.
/// Signal the consumer to drain take() from its own thread. Never wait for
/// the consumer or call cancel() from this callback.
pub const Notify = struct {
    context: *anyopaque,
    wake: *const fn (*anyopaque) void,
};

pub const Result = union(enum) {
    batch: *Batch,
    pending,
    done,
};

/// One consumer owns this walk. Keep it in place from start through deinit.
/// The allocator, I/O implementation and optional notification context must
/// be thread-safe and live until the worker joins. Each batch taken by the
/// consumer must also be released before its allocator goes away.
pub const Walk = struct {
    gpa: Allocator,
    io: Io,
    root: []const u8,
    notify: ?Notify,
    task: Task = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    queue: Io.Queue(*Batch),
    buffer: [16]*Batch = undefined,
    failure: ?Error = null,
    skipped: std.atomic.Value(usize) = .init(0),

    const Error = walker.WalkError || Io.Dir.OpenError;
    const Worker = struct {
        batch: ?*Batch = null,
        failed: bool = false,
    };
    const Sink = struct {
        walk: *Walk,
        workers: []Worker,
        dir: Io.Dir,

        fn visit(context: ?*anyopaque, entry: *const walker.Entry) walker.VisitAction {
            const self: *Sink = @ptrCast(@alignCast(context.?));
            const walk = self.walk;
            if (walk.stopping.load(.monotonic)) return .stop;
            switch (entry.kind) {
                .file => {},
                .sym_link, .unknown => {
                    const stat = self.dir.statFile(walk.io, entry.relativePath(), .{ .follow_symlinks = true }) catch return .cont;
                    if (stat.kind != .file) return .cont;
                },
                else => return .cont,
            }
            // The visitor's path expires on return. Copy it once into the
            // calling worker's private batch, synchronizing only at handoff.
            const worker = &self.workers[entry.worker_id];
            walk.append(worker, entry.relativePath()) catch |err| {
                worker.failed = err == error.OutOfMemory;
                return .stop;
            };
            return .cont;
        }
    };

    /// Copy the absolute root, so the caller can release workspaceRoot's
    /// result immediately. All directory traversal happens off-thread.
    pub fn start(self: *Walk, gpa: Allocator, io: Io, root: []const u8, notify: ?Notify) !void {
        std.debug.assert(std.fs.path.isAbsolute(root));
        self.* = .{
            .gpa = gpa,
            .io = io,
            .root = try gpa.dupe(u8, root),
            .notify = notify,
            .queue = undefined,
        };
        errdefer gpa.free(self.root);
        self.queue = .init(&self.buffer);
        try self.task.start(self.io, run, .{self});
    }

    /// Never waits for more files. Transfer ownership of one batch, report
    /// that the queue is empty for now, or report completion or failure.
    pub fn take(self: *Walk) Error!Result {
        var out: [1]*Batch = undefined;
        const n = self.queue.getUncancelable(self.io, &out, 0) catch {
            if (self.failure) |err| return err;
            return .done;
        };
        return if (n == 0) .pending else .{ .batch = out[0] };
    }

    /// Directories zlob could not open or scan, not entries excluded by
    /// ignore rules or hidden-file filtering. Stable after take() reports
    /// done or an error.
    pub fn skippedDirectories(self: *const Walk) usize {
        return self.skipped.load(.acquire);
    }

    /// Stop the walk and wait for all callbacks. Closing the queue first
    /// releases producers even when the consumer stopped taking batches.
    pub fn cancel(self: *Walk) void {
        if (!self.task.isActive()) return;
        self.stopping.store(true, .release);
        self.queue.close(self.io);
        self.task.join(self.io);
        while (self.queue.getOneUncancelable(self.io) catch null) |batch| batch.deinit();
    }

    pub fn deinit(self: *Walk) void {
        self.cancel();
        self.gpa.free(self.root);
        self.* = undefined;
    }

    fn run(self: *Walk) void {
        self.collect() catch |err| {
            self.failure = err;
        };
        self.queue.close(self.io);
        self.signal();
    }

    fn collect(self: *Walk) Error!void {
        // Check the root explicitly. zlob skips inaccessible descendants.
        var dir = try Io.Dir.openDirAbsolute(self.io, self.root, .{ .iterate = true });
        defer dir.close(self.io);
        var options: walker.Options = .{
            .include_hidden = false,
            .follow_symlinks = false,
            .gitignore_parents = true,
            // Visit directories too so cancellation works in empty trees.
            .report_dirs = true,
        };
        // Keep the pool size and worker-id slots in sync even if the
        // process's CPU affinity changes between sizing and spawning.
        options.threads = @intCast(walker.effectiveThreads(&options));
        const workers = try self.gpa.alloc(Worker, options.threads);
        defer self.gpa.free(workers);
        @memset(workers, .{});
        defer for (workers) |worker| {
            if (worker.batch) |batch| batch.deinit();
        };
        const counter = Counter.acquire(&options);
        defer if (counter) |slot| {
            self.skipped.store(slot.skipped.swap(0, .monotonic), .release);
            slot.busy.store(false, .release);
        };
        var sink: Sink = .{ .walk = self, .workers = workers, .dir = dir };
        try walker.visit(self.gpa, self.root, options, .{ .context = &sink, .visit = Sink.visit });
        // visit joins all helpers. Only now may we flush their partial batches.
        for (workers) |worker| if (worker.failed) return error.OutOfMemory;
        for (workers) |*worker| if (worker.batch != null) self.publish(worker) catch return;
    }

    fn append(self: *Walk, worker: *Worker, path: []const u8) !void {
        const batch = worker.batch orelse blk: {
            const fresh = try self.gpa.create(Batch);
            fresh.* = .{ .gpa = self.gpa, .storage = .init(self.gpa) };
            worker.batch = fresh;
            break :blk fresh;
        };
        batch.names[batch.len] = try batch.storage.allocator().dupe(u8, path);
        batch.len += 1;
        if (batch.len == batch.names.len) try self.publish(worker);
    }

    fn publish(self: *Walk, worker: *Worker) error{Closed}!void {
        try self.queue.putOneUncancelable(self.io, worker.batch.?);
        worker.batch = null;
        self.signal();
    }

    fn signal(self: *Walk) void {
        if (self.notify) |hook| hook.wake(hook.context);
    }
};

const testing = std.testing;

const Progress = struct {
    ready: Io.Event = .unset,
    calls: std.atomic.Value(usize) = .init(0),

    fn notify(self: *Progress) Notify {
        return .{ .context = self, .wake = wake };
    }

    fn wake(ptr: *anyopaque) void {
        const self: *Progress = @ptrCast(@alignCast(ptr));
        _ = self.calls.fetchAdd(1, .monotonic);
        self.ready.set(testing.io);
    }

    fn wait(self: *Progress) !void {
        try self.ready.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        self.ready.reset();
    }
};

fn expectFiles(dir: Io.Dir, sub: []const u8, expected: []const []const u8) !void {
    var progress: Progress = .{};
    var walk: Walk = undefined;
    {
        const path = try dir.realPathFileAlloc(testing.io, sub, testing.allocator);
        defer testing.allocator.free(path);
        try walk.start(testing.allocator, testing.io, path, progress.notify());
    }
    defer walk.deinit();
    const found = try testing.allocator.alloc(bool, expected.len);
    defer testing.allocator.free(found);
    @memset(found, false);
    while (true) switch (try walk.take()) {
        .pending => try progress.wait(),
        .done => break,
        .batch => |batch| {
            defer batch.deinit();
            for (batch.paths()) |name| {
                for (expected, 0..) |want, i| {
                    if (!std.mem.eql(u8, want, name)) continue;
                    if (found[i]) return error.DuplicatePath;
                    found[i] = true;
                    break;
                } else {
                    std.debug.print("unexpected path {s}\n", .{name});
                    return error.UnexpectedPath;
                }
            }
        },
    };
    for (expected, found) |name, present| if (!present) {
        std.debug.print("missing path {s}\n", .{name});
        return error.MissingPath;
    };
}

test "workspace root prefers the nearest marker including a Git worktree file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outer/.git");
    try tmp.dir.createDirPath(io, "outer/nested/src");
    var src = try tmp.dir.openDir(io, "outer/nested/src", .{});
    defer src.close(io);
    const outer = try tmp.dir.realPathFileAlloc(io, "outer", testing.allocator);
    defer testing.allocator.free(outer);
    const git = try workspaceRoot(testing.allocator, io, src);
    defer testing.allocator.free(git);
    try testing.expectEqualStrings(outer, git);
    try tmp.dir.createDirPath(io, "outer/nested/.jj");
    const nested = try tmp.dir.realPathFileAlloc(io, "outer/nested", testing.allocator);
    defer testing.allocator.free(nested);
    const jj = try workspaceRoot(testing.allocator, io, src);
    defer testing.allocator.free(jj);
    try testing.expectEqualStrings(nested, jj);
    try src.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: elsewhere\n" });
    const local = try src.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(local);
    const worktree = try workspaceRoot(testing.allocator, io, src);
    defer testing.allocator.free(worktree);
    try testing.expectEqualStrings(local, worktree);
}

test "workspace root climbs through searchable but unreadable directories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/private/src");
    var src = try tmp.dir.openDir(io, "repo/private/src", .{});
    defer src.close(io);
    try tmp.dir.setFilePermissions(io, "repo/private", .fromMode(0o311), .{});
    defer tmp.dir.setFilePermissions(io, "repo/private", .default_dir, .{}) catch {};
    const repo = try tmp.dir.realPathFileAlloc(io, "repo", testing.allocator);
    defer testing.allocator.free(repo);
    const found = try workspaceRoot(testing.allocator, io, src);
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(repo, found);
}

test "ignore rules apply to visible files including when starting below the workspace root" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/info");
    try tmp.dir.createDirPath(io, "src/.cache");
    try tmp.dir.createDirPath(io, "src/out");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "local.dat\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.tmp\n/src/out/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ignore", .data = "*.bak\n!src/visible.tmp\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "!keep.tmp\n*.bak\n!keep.bak\n" });
    for ([_][]const u8{
        ".env",            "file",            "src/.cache/secret", "src/.hidden",
        "src/visible.tmp", "src/local.dat",   "src/drop.tmp",      "src/keep.bak",
        "src/keep.tmp",
        "src/日 notes",
        "src/out/ignored", "src/bad\xffname",
    }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    try expectFiles(tmp.dir, ".", &.{ "file", "src/visible.tmp", "src/keep.tmp", "src/日 notes", "src/bad\xffname" });
    try expectFiles(tmp.dir, "src", &.{ "visible.tmp", "keep.tmp", "日 notes", "bad\xffname" });
}

test "regular-file links keep their own paths without descending directory links or loops" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main", .data = "" });
    try tmp.dir.symLink(io, "src/main", "alias", .{});
    try tmp.dir.symLink(io, "src", "mirror", .{ .is_directory = true });
    try tmp.dir.symLink(io, "..", "src/loop", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing", "broken", .{});
    try tmp.dir.symLink(io, "alias", ".hidden", .{});
    try expectFiles(tmp.dir, ".", &.{ "src/main", "alias" });
}

test "completion wakes the consumer even for empty and failed walks" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectFiles(tmp.dir, ".", &.{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const missing = try std.fs.path.join(testing.allocator, &.{ root, "missing" });
    defer testing.allocator.free(missing);
    var progress: Progress = .{};
    var walk: Walk = undefined;
    try walk.start(testing.allocator, io, missing, progress.notify());
    defer walk.deinit();
    try progress.wait();
    try testing.expectError(error.FileNotFound, walk.take());
}

test "unreadable directories are counted as skipped without stopping discovery" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "blocked");
    try tmp.dir.writeFile(io, .{ .sub_path = "visible.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocked/secret.txt", .data = "" });
    try tmp.dir.setFilePermissions(io, "blocked", .fromMode(0o000), .{});
    defer tmp.dir.setFilePermissions(io, "blocked", .default_dir, .{}) catch {};

    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var progress: Progress = .{};
    var walk: Walk = undefined;
    try walk.start(testing.allocator, io, root, progress.notify());
    defer walk.deinit();
    var found_visible = false;
    while (true) switch (try walk.take()) {
        .pending => try progress.wait(),
        .done => break,
        .batch => |batch| {
            defer batch.deinit();
            for (batch.paths()) |name| {
                if (std.mem.eql(u8, name, "visible.txt")) found_visible = true;
                if (std.mem.eql(u8, name, "blocked/secret.txt")) return error.UnexpectedPath;
            }
        },
    };
    try testing.expect(found_visible);
    try testing.expectEqual(@as(usize, 1), walk.skippedDirectories());
}

test "cancel releases a full queue and preserves batches already taken" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var walk: Walk = undefined;
    const capacity = walk.buffer.len;
    const batch_size = @as(Batch, undefined).names.len;
    for (0..(capacity + 2) * batch_size) |i| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "entry-{d}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var progress: Progress = .{};
    try walk.start(testing.allocator, io, root, progress.notify());
    defer walk.deinit();
    while (progress.calls.load(.acquire) < capacity) try progress.wait();
    const batch = (try walk.take()).batch;
    defer batch.deinit();
    while (progress.calls.load(.acquire) == capacity) try progress.wait();
    walk.cancel();
    try testing.expect(try walk.take() == .done);
    try testing.expectEqual(batch_size, batch.paths().len);
    for (batch.paths()) |name| try testing.expect(std.mem.startsWith(u8, name, "entry-"));
}
