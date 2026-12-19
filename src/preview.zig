const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file = @import("file.zig");
const Document = @import("document.zig").Document;
const language = @import("language.zig");
const Syntax = @import("syntax.zig").Syntax;
const Editor = @import("editor.zig").Editor;
const BufferId = @import("editor.zig").BufferId;
const Notify = @import("discovery.zig").Notify;
const Task = @import("task.zig").Task;

const max_bytes = 64 * 1024;
const capacity = 16;

pub const Result = union(enum) {
    pending,
    buffer: BufferId,
    document: struct {
        doc: *const Document,
        truncated: bool,
        syntax: ?*Syntax,
        /// Set when parsing for a known language failed; null otherwise.
        syntax_error: ?anyerror,
    },
    /// A NUL byte appeared within the inspected prefix (at most 64 KiB).
    binary,
    /// The inspected prefix (at most 64 KiB) is not valid UTF-8.
    invalid_utf8,
    unavailable: anyerror,
};

const Stamp = struct {
    mtime: Io.Timestamp,
    size: u64,

    fn fromStat(stat: Io.File.Stat) !Stamp {
        if (stat.kind != .file) return error.NotRegularFile;
        return .{ .mtime = stat.mtime, .size = stat.size };
    }
};

const Snapshot = struct {
    stamp: Stamp,
    doc: Document,
    truncated: bool,

    // Only the owner changes this count: one pin for the cache and one
    // per pending or active parse. The worker only reads the document.
    pins: usize = 1,

    fn release(self: *Snapshot, gpa: Allocator) void {
        self.pins -= 1;
        if (self.pins == 0) {
            self.doc.deinit();
            gpa.destroy(self);
        }
    }
};

const Parsed = struct {
    lang: *const language.Language,
    syntax: Syntax,
};

const Entry = struct {
    identity: []u8,
    snapshot: *Snapshot,
    parsed: ?Parsed = null,
    failed_lang: ?*const language.Language = null,
    parse_error: ?anyerror = null,
    used: u64,

    fn syntaxFor(self: *Entry, lang: ?*const language.Language) ?*Syntax {
        if (self.parsed) |*parsed| {
            if (parsed.lang == lang) return &parsed.syntax;
        }
        return null;
    }

    fn syntaxError(self: *const Entry, lang: ?*const language.Language) ?anyerror {
        const target = lang orelse return null;
        if (self.failed_lang) |failed| {
            if (failed == target) return self.parse_error;
        }
        return null;
    }

    fn deinit(self: *Entry, gpa: Allocator) void {
        if (self.parsed) |*parsed| parsed.syntax.deinit(gpa);
        self.snapshot.release(gpa);
        gpa.free(self.identity);
    }
};

/// Only the application thread touches the cache. Keep documents in place;
/// a linear scan of sixteen slots needs no index or per-hit allocations.
const Cache = struct {
    entries: [capacity]?Entry = @splat(null),
    clock: u64 = 0,

    fn find(self: *const Cache, identity: []const u8) ?usize {
        for (&self.entries, 0..) |*slot, i| {
            if (slot.*) |*entry| {
                if (std.mem.eql(u8, identity, entry.identity)) return i;
            }
        }
        return null;
    }

    fn victim(self: *const Cache) usize {
        var oldest: usize = 0;
        for (&self.entries, 0..) |*slot, i| {
            if (slot.* == null) return i;
            if (slot.*.?.used < self.entries[oldest].?.used) oldest = i;
        }
        return oldest;
    }

    fn remove(self: *Cache, gpa: Allocator, index: usize) void {
        if (self.entries[index]) |*entry| entry.deinit(gpa);
        self.entries[index] = null;
    }

    fn touch(self: *Cache, index: usize) *Entry {
        const entry = &self.entries[index].?;
        self.clock += 1;
        entry.used = self.clock;
        return entry;
    }
};

/// A request moves between the two threads, never borrowing the candidate
/// list or a cache entry. After resolution, path owns the absolute identity.
const Work = struct {
    path: []u8,
    stage: union(enum) {
        resolve,
        unresolved: anyerror,
        resolved,
        load: ?Stamp,
        unchanged,
        loaded: Snapshot,
        failed: anyerror,
    },

    fn deinit(self: *Work, gpa: Allocator) void {
        if (self.stage == .loaded) self.stage.loaded.doc.deinit();
        gpa.free(self.path);
    }

    fn perform(self: *Work, gpa: Allocator, io: Io, dir: Io.Dir) !void {
        switch (self.stage) {
            .resolve => {
                const identity = try file.identify(gpa, io, dir, self.path);
                gpa.free(self.path);
                self.path = identity;
                self.stage = .resolved;
            },
            .load => |cached| {
                const stamp = try Stamp.fromStat(try dir.statFile(io, self.path, .{}));
                if (cached) |previous| {
                    if (std.meta.eql(previous, stamp)) {
                        self.stage = .unchanged;
                        return;
                    }
                }
                self.stage = .{ .loaded = try readSnapshot(gpa, io, self.path) };
            },
            else => unreachable,
        }
    }
};

/// Return where a scalar crossing `end` starts, when its lead lies in the last
/// three bytes of the prefix and the lookahead completes a valid scalar. A
/// stray continuation byte after a complete prefix scalar is not a crossing
/// scalar and must not invalidate the prefix.
fn crossingScalarStart(bytes: []const u8, end: usize) ?usize {
    var back: usize = 0;
    while (back < 3 and back < end) : (back += 1) {
        const start = end - 1 - back;
        const len = std.unicode.utf8ByteSequenceLength(bytes[start]) catch continue;
        if (start + len <= end) continue;
        if (start + len > bytes.len) continue;
        _ = std.unicode.utf8Decode(bytes[start..][0..len]) catch continue;
        return start;
    }
    return null;
}

fn readSnapshot(gpa: Allocator, io: Io, identity: []const u8) !Snapshot {
    const opened = try file.openRegular(io, Io.Dir.cwd(), identity);
    defer opened.file.close(io);
    // The file may have been replaced since the path-based cache check.
    const stamp = try Stamp.fromStat(opened.stat);
    // Look ahead only far enough to validate a scalar crossing the limit.
    var bytes: [max_bytes + 3]u8 = undefined;
    const n = try opened.file.readPositionalAll(io, &bytes, 0);
    const prefix_len = @min(n, max_bytes);
    // Check exactly the first min(n, 64 KiB) for a NUL byte before any UTF-8
    // boundary adjustment moves the end of the prefix.
    if (std.mem.indexOfScalar(u8, bytes[0..prefix_len], 0) != null) return error.BinaryFile;
    var end: usize = prefix_len;
    if (n > max_bytes) {
        if (bytes[end - 1] == '\r' and bytes[end] == '\n') {
            end -= 1;
        } else if (bytes[end] & 0xc0 == 0x80) {
            if (crossingScalarStart(bytes[0..n], end)) |start| end = start;
        }
    }
    const prefix = bytes[0..end];
    const text = if (file.detect(prefix) == .crlf) file.stripCr(prefix) else prefix;
    return .{ .stamp = stamp, .doc = try Document.init(text, gpa), .truncated = n > max_bytes };
}

const ParseJob = struct {
    snapshot: *Snapshot,
    lang: *const language.Language,
    deadline: Io.Clock.Timestamp,
};

const ParseOutcome = union(enum) {
    syntax: Syntax,
    failed: anyerror,
};

/// All handoffs use Preview.mutex. An active job retains its pin until
/// the owner consumes its result, including failures and stale completions.
const Highlighter = struct {
    task: Task = .{},
    ready: Io.Condition = .init,
    languages: language.Languages,
    pending: ?ParseJob = null,
    active: ?ParseJob = null,
    done: bool = false,
    result: ?ParseOutcome = null,

    fn run(owner: *Preview) void {
        const self = &owner.highlighter;
        const io = owner.io;
        owner.mutex.lockUncancelable(io);
        defer owner.mutex.unlock(io);
        while (!owner.stopping) {
            if (self.pending == null or self.active != null) {
                self.ready.waitUncancelable(io, &owner.mutex);
                continue;
            }
            const job = self.pending.?;
            if (job.deadline.untilNow(io).raw.nanoseconds < 0) {
                self.ready.waitTimeout(io, &owner.mutex, .{ .deadline = job.deadline }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return,
                };
                // The owner may have replaced or cancelled the job.
                continue;
            }
            self.pending = null;
            self.active = job;
            owner.mutex.unlock(io);

            const outcome: ParseOutcome = if (self.parse(job)) |syntax|
                .{ .syntax = syntax }
            else |err|
                .{ .failed = err };
            owner.mutex.lockUncancelable(io);
            self.result = outcome;
            self.done = true;
            owner.mutex.unlock(io);
            if (owner.notify) |hook| hook.wake(hook.context);
            owner.mutex.lockUncancelable(io);
        }
    }

    fn parse(self: *Highlighter, job: ParseJob) !Syntax {
        const grammar = try self.languages.grammar(job.lang);
        return Syntax.init(grammar, &job.snapshot.doc);
    }
};

const Selection = union(enum) {
    pending,
    buffer: BufferId,
    disk: usize,
    binary,
    invalid_utf8,
    unavailable: anyerror,
};

/// One picker owns one Preview at a stable address. Start on first use;
/// keep the directory, thread-safe allocator, I/O and wake context alive
/// until deinit. Only the owner calls the public methods.
pub const Preview = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    notify: ?Notify,
    task: Task = .{},
    cache: Cache = .{},
    selection: ?Selection = null,
    lang: ?*const language.Language = null,
    deadline: Io.Clock.Timestamp = undefined,
    highlighter: Highlighter,

    // Neither worker holds the lock during I/O, parsing or notification.
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    generation: u64 = 0,
    pending: ?Work = null,
    completed: ?Work = null,
    stopping: bool = false,

    pub fn start(self: *Preview, gpa: Allocator, io: Io, dir: Io.Dir, notify: ?Notify) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .notify = notify,
            .highlighter = .{ .languages = .init(gpa) },
        };
        try self.task.start(io, run, .{self});
    }

    /// Submit once per selection change, not per frame. Re-selecting a path
    /// rechecks its identity and metadata. Never wait for a previous read.
    pub fn request(self: *Preview, root: []const u8, path: []const u8) !void {
        self.cancel();
        self.lang = language.forPath(path);
        self.deadline = .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(150) });
        const full = std.fs.path.join(self.gpa, &.{ root, path }) catch |err| {
            self.selection = .{ .unavailable = err };
            return err;
        };
        self.selection = .pending;
        self.replace(.{ .path = full, .stage = .resolve });
    }

    /// Invalidate pending and in-flight reads. A running parser can finish
    /// for the cache but cannot change the selection.
    pub fn cancel(self: *Preview) void {
        self.selection = null;
        self.replace(null);
        const high = &self.highlighter;
        self.mutex.lockUncancelable(self.io);
        const pending = high.pending;
        high.pending = null;
        if (pending != null) high.ready.signal(self.io);
        self.mutex.unlock(self.io);
        if (pending) |job| job.snapshot.release(self.gpa);
    }

    fn replace(self: *Preview, next: ?Work) void {
        self.mutex.lockUncancelable(self.io);
        self.generation +%= 1;
        var pending = self.pending;
        var completed = self.completed;
        self.completed = null;
        self.pending = next;
        if (next != null) self.ready.signal(self.io);
        self.mutex.unlock(self.io);
        if (pending) |*work| work.deinit(self.gpa);
        if (completed) |*work| work.deinit(self.gpa);
    }

    /// Drain both handoffs on a coalesced wake. No completion leaves the
    /// current presentation intact, including on unrelated discovery wakes.
    pub fn poll(self: *Preview, editor: *const Editor) void {
        self.finishParse();
        self.finishRead(editor);
    }

    fn finishRead(self: *Preview, editor: *const Editor) void {
        self.mutex.lockUncancelable(self.io);
        var work = self.completed orelse {
            self.mutex.unlock(self.io);
            return;
        };
        self.completed = null;
        self.mutex.unlock(self.io);

        if (work.stage == .unresolved) {
            self.selection = .{ .unavailable = work.stage.unresolved };
            work.deinit(self.gpa);
            return;
        }
        if (editor.findFile(work.path)) |id| {
            work.deinit(self.gpa);
            self.selection = .{ .buffer = id };
            return;
        }
        const cached = self.cache.find(work.path);
        const index = switch (work.stage) {
            .resolved => {
                work.stage = .{ .load = if (cached) |i| self.cache.entries[i].?.snapshot.stamp else null };
                self.replace(work);
                return;
            },
            .unchanged => blk: {
                work.deinit(self.gpa);
                break :blk cached.?;
            },
            .loaded => |snapshot| blk: {
                const owned = self.gpa.create(Snapshot) catch |err| {
                    work.deinit(self.gpa);
                    self.selection = .{ .unavailable = err };
                    return;
                };
                owned.* = snapshot;
                const i = cached orelse self.cache.victim();
                self.cache.remove(self.gpa, i);
                self.cache.entries[i] = .{ .identity = work.path, .snapshot = owned, .used = 0 };
                break :blk i;
            },
            .failed => |err| {
                if (cached) |i| self.cache.remove(self.gpa, i);
                work.deinit(self.gpa);
                self.selection = switch (err) {
                    error.BinaryFile => .binary,
                    error.InvalidUtf8 => .invalid_utf8,
                    else => .{ .unavailable = err },
                };
                return;
            },
            else => unreachable,
        };
        self.selection = .{ .disk = index };
        const entry = self.cache.touch(index);
        const lang = self.lang orelse return;
        if (entry.syntaxFor(lang) == null) self.schedule(entry.snapshot, lang);
    }

    /// Borrow only for the current frame. A later poll may install syntax
    /// or replace the document. The owner alone may query the syntax.
    pub fn current(self: *Preview) ?Result {
        const selection = self.selection orelse return null;
        return switch (selection) {
            .pending => .pending,
            .buffer => |id| .{ .buffer = id },
            .binary => .binary,
            .invalid_utf8 => .invalid_utf8,
            .unavailable => |err| .{ .unavailable = err },
            .disk => |i| blk: {
                const entry = &self.cache.entries[i].?;
                const syntax = entry.syntaxFor(self.lang);
                break :blk .{ .document = .{
                    .doc = &entry.snapshot.doc,
                    .truncated = entry.snapshot.truncated,
                    .syntax = syntax,
                    .syntax_error = if (syntax == null) entry.syntaxError(self.lang) else null,
                } };
            },
        };
    }

    fn schedule(self: *Preview, snapshot: *Snapshot, lang: *const language.Language) void {
        const high = &self.highlighter;
        if (!high.task.isActive()) high.task.start(self.io, Highlighter.run, .{self}) catch |err| {
            for (&self.cache.entries) |*slot| {
                if (slot.*) |*entry| {
                    if (entry.snapshot != snapshot) continue;
                    entry.failed_lang = lang;
                    entry.parse_error = err;
                    return;
                }
            }
            return;
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (high.active) |active| {
            if (active.snapshot == snapshot and active.lang == lang) return;
        }
        // Each request cancels the previous pending job before submitting.
        std.debug.assert(high.pending == null);
        snapshot.pins += 1;
        high.pending = .{ .snapshot = snapshot, .lang = lang, .deadline = self.deadline };
        high.ready.signal(self.io);
    }

    fn finishParse(self: *Preview) void {
        const high = &self.highlighter;
        self.mutex.lockUncancelable(self.io);
        if (!high.done) {
            self.mutex.unlock(self.io);
            return;
        }
        const job = high.active.?;
        const result = high.result;
        high.result = null;
        high.active = null;
        high.done = false;
        high.ready.signal(self.io);
        self.mutex.unlock(self.io);
        defer job.snapshot.release(self.gpa);

        if (result) |outcome| {
            switch (outcome) {
                .syntax => |syntax| {
                    var tree = syntax;
                    // An address stays unique while pinned, even if a new
                    // snapshot has the same path, timestamp, length and version.
                    for (&self.cache.entries, 0..) |*slot, i| {
                        if (slot.*) |*entry| {
                            if (entry.snapshot != job.snapshot) continue;
                            if (self.selection) |selected| {
                                if (selected == .disk and selected.disk == i and
                                    self.lang != job.lang and entry.syntaxFor(self.lang) != null) break;
                            }
                            if (entry.parsed) |*old| old.syntax.deinit(self.gpa);
                            entry.parsed = .{ .lang = job.lang, .syntax = tree };
                            entry.failed_lang = null;
                            entry.parse_error = null;
                            return;
                        }
                    }
                    tree.deinit(self.gpa);
                },
                .failed => |err| {
                    for (&self.cache.entries, 0..) |*slot, i| {
                        if (slot.*) |*entry| {
                            if (entry.snapshot != job.snapshot) continue;
                            if (self.selection) |selected| {
                                if (selected == .disk and selected.disk == i and
                                    self.lang != job.lang and entry.syntaxFor(self.lang) != null) break;
                            }
                            entry.failed_lang = job.lang;
                            entry.parse_error = err;
                            return;
                        }
                    }
                },
            }
        }
    }

    pub fn deinit(self: *Preview) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.ready.signal(self.io);
        self.highlighter.ready.signal(self.io);
        self.mutex.unlock(self.io);
        self.task.cancelAndJoin(self.io);
        self.highlighter.task.join(self.io);
        self.cancel();
        self.finishParse();
        for (&self.cache.entries) |*slot| {
            if (slot.*) |*entry| entry.deinit(self.gpa);
        }
        self.highlighter.languages.deinit();
        self.* = undefined;
    }

    fn run(self: *Preview) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.pending == null and !self.stopping) self.ready.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            var work = self.pending.?;
            self.pending = null;
            const generation = self.generation;
            self.mutex.unlock(self.io);

            work.perform(self.gpa, self.io, self.dir) catch |err| {
                work.stage = if (work.stage == .resolve) .{ .unresolved = err } else .{ .failed = err };
            };
            self.mutex.lockUncancelable(self.io);
            const publish = self.generation == generation and !self.stopping;
            if (publish) self.completed = work;
            self.mutex.unlock(self.io);
            if (!publish) {
                work.deinit(self.gpa);
            } else if (self.notify) |hook| hook.wake(hook.context);
        }
    }
};

const testing = std.testing;
const keymap = @import("keymap.zig");

const Progress = struct {
    ready: Io.Event = .unset,

    fn notify(self: *Progress) Notify {
        return .{ .context = self, .wake = wake };
    }

    fn wake(ptr: *anyopaque) void {
        const self: *Progress = @ptrCast(@alignCast(ptr));
        self.ready.set(testing.io);
    }

    fn wait(self: *Progress) !void {
        try self.ready.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        self.ready.reset();
    }

    fn finish(self: *Progress, preview: *Preview, editor: *Editor) !Result {
        while (true) {
            try self.wait();
            preview.poll(editor);
            if (preview.current()) |result| {
                if (result != .pending) return result;
            }
        }
    }

    fn select(self: *Progress, preview: *Preview, editor: *Editor, path: []const u8) !Result {
        try preview.request(".", path);
        return self.finish(preview, editor);
    }
};

fn expectText(result: Result, expected: []const u8) !void {
    try testing.expect(result == .document);
    const doc = result.document.doc;
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

fn writeAt(dir: Io.Dir, data: []const u8, seconds: i96) !void {
    try dir.writeFile(testing.io, .{ .sub_path = "foo", .data = data });
    const stamp = Io.Timestamp.fromNanoseconds(seconds * std.time.ns_per_s);
    try dir.setTimestamps(testing.io, "foo", .{ .modify_timestamp = .{ .new = stamp } });
}

test "revalidate on backward mtime, changed size and disappearance at the same stamp" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "old", 200);
    try expectText(try progress.select(&preview, &editor, "foo"), "old");
    try writeAt(tmp.dir, "new", 100);
    try expectText(try progress.select(&preview, &editor, "./foo"), "new");
    try writeAt(tmp.dir, "newer", 100);
    try expectText(try progress.select(&preview, &editor, "foo"), "newer");
    try tmp.dir.deleteFile(testing.io, "foo");
    const missing = try progress.select(&preview, &editor, "foo");
    try testing.expectEqual(error.FileNotFound, missing.unavailable);
    try writeAt(tmp.dir, "again", 100);
    try expectText(try progress.select(&preview, &editor, "foo"), "again");
}

test "a live buffer takes precedence over the cached symlink target without changing focus" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "target", .data = "disk" });
    try tmp.dir.symLink(testing.io, "target", "alias", .{});
    try expectText(try progress.select(&preview, &editor, "alias"), "disk");
    const target = try editor.open("target");
    const view = editor.view(target);
    try view.buffer.edit(view.selections, .insert("draft"));
    const scratch = try editor.scratch();
    const result = try progress.select(&preview, &editor, "alias");
    try testing.expectEqual(editor.bufferId(target), result.buffer);
    try testing.expect(view.buffer.document.dirty);
    try testing.expectEqual(scratch, editor.focused.?);
    try testing.expectEqual(target, editor.previous.?);
}

test "revisiting an unchanged identity promotes it over the least recently used preview" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try tmp.dir.symLink(testing.io, "0", "alias", .{});
    for (0..capacity) |i| {
        var name: [16]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "{d}", .{i});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = path });
        try expectText(try progress.select(&preview, &editor, path), path);
    }
    try expectText(try progress.select(&preview, &editor, "alias"), "0");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "extra", .data = "extra" });
    try expectText(try progress.select(&preview, &editor, "extra"), "extra");
    const first = try file.identify(testing.allocator, testing.io, tmp.dir, "0");
    defer testing.allocator.free(first);
    const second = try file.identify(testing.allocator, testing.io, tmp.dir, "1");
    defer testing.allocator.free(second);
    try testing.expect(preview.cache.find(first) != null);
    try testing.expect(preview.cache.find(second) == null);
}

test "unchanged cache hit needs no document allocation after resolving the path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(failing.allocator(), testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "same\r\n", 100);
    try expectText(try progress.select(&preview, &editor, "foo"), "same\n");
    try preview.request(".", "./foo");
    try progress.wait();
    failing.fail_index = failing.alloc_index;
    preview.poll(&editor);
    try testing.expect(preview.current().? == .pending);
    try expectText(try progress.finish(&preview, &editor), "same\n");
}

test "preview handles empty, binary, invalid UTF-8, mixed line endings and non-regular files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "", 100);
    try expectText(try progress.select(&preview, &editor, "foo"), "");
    try writeAt(tmp.dir, "a\x00b", 100);
    const binary = try progress.select(&preview, &editor, "foo");
    try testing.expect(binary == .binary);
    for ([_][]const u8{ "\xff", "incomplete\xe2\x82" }) |bytes| {
        try writeAt(tmp.dir, bytes, 100);
        const invalid = try progress.select(&preview, &editor, "foo");
        try testing.expect(invalid == .invalid_utf8);
    }
    try writeAt(tmp.dir, "a\r\nb\n", 100);
    try expectText(try progress.select(&preview, &editor, "foo"), "a\r\nb\n");
    const directory = try progress.select(&preview, &editor, ".");
    try testing.expectEqual(error.NotRegularFile, directory.unavailable);
}

test "preview checks for a NUL byte only inside the first 64 KiB" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    var bytes: [max_bytes + 1]u8 = @splat('x');
    bytes[max_bytes] = 0;
    try writeAt(tmp.dir, &bytes, 100);
    const tail = try progress.select(&preview, &editor, "foo");
    try testing.expect(tail == .document);
    try testing.expect(tail.document.truncated);
    try expectText(tail, bytes[0..max_bytes]);

    bytes[max_bytes] = 'x';
    bytes[max_bytes - 1] = 0;
    try writeAt(tmp.dir, &bytes, 110);
    const prefix = try progress.select(&preview, &editor, "foo");
    try testing.expect(prefix == .binary);
}

test "preview accepts a scalar ending at the 64 KiB boundary before a stray continuation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    var bytes: [max_bytes + 1]u8 = @splat('x');
    @memcpy(bytes[max_bytes - 4 .. max_bytes], "𝄞");
    bytes[max_bytes] = 0x80;
    try writeAt(tmp.dir, &bytes, 100);
    const valid = try progress.select(&preview, &editor, "foo");
    try testing.expect(valid == .document);
    try testing.expect(valid.document.truncated);
    try expectText(valid, bytes[0..max_bytes]);

    bytes[max_bytes - 5] = 0;
    try writeAt(tmp.dir, &bytes, 110);
    const binary = try progress.select(&preview, &editor, "foo");
    try testing.expect(binary == .binary);
}

test "preview truncates at a whole UTF-8 character, not an exact fit or a partial CRLF" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    var bytes: [max_bytes + 4]u8 = @splat('x');
    try writeAt(tmp.dir, bytes[0..max_bytes], 100);
    const exact = try progress.select(&preview, &editor, "foo");
    try testing.expect(!exact.document.truncated);
    try expectText(exact, bytes[0..max_bytes]);
    for ([_][]const u8{ "xy", "\r\n", "日", "𝄞" }, 0..) |suffix, i| {
        @memset(bytes[max_bytes - 4 ..], 'x');
        const start = max_bytes + 1 - suffix.len;
        @memcpy(bytes[start..][0..suffix.len], suffix);
        try writeAt(tmp.dir, &bytes, @intCast(200 + i * 10));
        const prefix = try progress.select(&preview, &editor, "foo");
        try testing.expect(prefix.document.truncated);
        try expectText(prefix, bytes[0..if (i == 0) max_bytes else start]);
    }
}

test "superseding or cancelling a request drops even an unclaimed document" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "first", 100);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "last", .data = "final" });
    try preview.request(".", "foo");
    try progress.wait();
    preview.poll(&editor);
    try testing.expect(preview.current().? == .pending);
    try progress.wait();
    preview.cancel();
    preview.poll(&editor);
    try testing.expect(preview.current() == null);

    try preview.request(".", "foo");
    try progress.wait();
    preview.poll(&editor);
    try testing.expect(preview.current().? == .pending);
    try preview.request(".", "missing");
    try preview.request(".", "foo");
    var name = "last".*;
    try preview.request(".", &name);
    @memset(&name, 'x');
    try expectText(try progress.finish(&preview, &editor), "final");

    try preview.request(".", "foo");
    preview.cancel();
    preview.poll(&editor);
    try testing.expect(preview.current() == null);
    try preview.request(".", "last");
    // Close with work still outstanding, without draining any more results.
}

test "show text immediately, wake for syntax while idle, and match the selected alias language" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "const answer = 42;\n", 100);
    try tmp.dir.symLink(testing.io, "foo", "alias.zig", .{});
    const plain = try progress.select(&preview, &editor, "alias.zig");
    try expectText(plain, "const answer = 42;\n");
    try testing.expect(plain.document.syntax == null);
    try progress.wait();
    try testing.expect(preview.deadline.untilNow(testing.io).raw.nanoseconds >= 0);
    preview.poll(&editor);
    const colored = preview.current().?.document;
    try testing.expect(colored.syntax != null);
    var spans: std.ArrayList(@import("highlight.zig").Highlight) = .empty;
    defer spans.deinit(testing.allocator);
    try colored.syntax.?.highlights(testing.allocator, colored.doc, .{ .start = 0, .end = 5 }, &spans);
    try testing.expectEqual(1, spans.items.len);
    try testing.expectEqual(.keyword, spans.items[0].id);

    // An unrelated discovery wake doesn't reset the displayed result.
    preview.poll(&editor);
    try testing.expect(preview.current().?.document.syntax != null);
    const untyped = try progress.select(&preview, &editor, "foo");
    try testing.expect(untyped.document.syntax == null);
    try testing.expect(untyped.document.syntax_error == null);
    const revisited = try progress.select(&preview, &editor, "alias.zig");
    try testing.expect(revisited.document.syntax != null);
    try testing.expect(revisited.document.syntax_error == null);
    try testing.expectEqual(0, editor.buffers.count());
}

test "a failed syntax parse is reported and cleared by a later parse" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(failing.allocator(), testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "const answer = 42;\n", 100);
    try tmp.dir.symLink(testing.io, "foo", "plain.txt", .{});
    try tmp.dir.symLink(testing.io, "foo", "code.zig", .{});
    // Cache the document under a language-less alias first.
    const plain = try progress.select(&preview, &editor, "plain.txt");
    try expectText(plain, "const answer = 42;\n");
    try testing.expect(plain.document.syntax == null);
    try testing.expect(plain.document.syntax_error == null);

    // Stage the same identity under a known language, then fail the parse.
    try preview.request(".", "code.zig");
    preview.deadline = .now(testing.io, .awake);
    try progress.wait();
    preview.finishRead(&editor);
    try progress.wait();
    failing.fail_index = failing.alloc_index;
    preview.finishRead(&editor);
    try progress.wait();
    preview.poll(&editor);
    const failed = preview.current().?.document;
    try testing.expect(failed.syntax == null);
    try testing.expectEqual(error.OutOfMemory, failed.syntax_error.?);

    failing.fail_index = std.math.maxInt(usize);
    _ = try progress.select(&preview, &editor, "code.zig");
    try progress.wait();
    preview.poll(&editor);
    const colored = preview.current().?.document;
    try testing.expect(colored.syntax != null);
    try testing.expect(colored.syntax_error == null);
}

test "a delayed parse result cannot attach after eviction and reload of the same identity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(testing.allocator, testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try tmp.dir.symLink(testing.io, "foo", "alias.zig", .{});
    try writeAt(tmp.dir, "const old = 0;", 100);
    try preview.request(".", "alias.zig");
    preview.deadline = .now(testing.io, .awake);
    _ = try progress.finish(&preview, &editor);
    try progress.wait();

    // Hold the completed parse unclaimed while consuming file results.
    // This also covers eviction while the parser still owns its pin.
    try writeAt(tmp.dir, "// replacement\n", 200);
    try preview.request(".", "alias.zig");
    preview.deadline = .fromNow(testing.io, .{ .clock = .awake, .raw = .fromSeconds(60) });
    for (0..2) |_| {
        try progress.wait();
        preview.finishRead(&editor);
    }
    preview.poll(&editor);
    const replacement = preview.current().?;
    try expectText(replacement, "// replacement\n");
    try testing.expect(replacement.document.syntax == null);
    preview.cancel();
    try testing.expect(preview.current() == null);
    try expectText(try progress.select(&preview, &editor, "foo"), "// replacement\n");
}

test "failed submission supersedes an unclaimed read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var progress: Progress = .{};
    var preview: Preview = undefined;
    try preview.start(failing.allocator(), testing.io, tmp.dir, progress.notify());
    defer preview.deinit();

    try writeAt(tmp.dir, "first", 100);
    try preview.request(".", "foo");
    try progress.wait();
    preview.poll(&editor);
    try progress.wait();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, preview.request(".", "second"));
    preview.poll(&editor);
    try testing.expectEqual(error.OutOfMemory, preview.current().?.unavailable);
}

test "failed allocations release preview requests, identities and partial documents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAt(tmp.dir, "text", 100);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn load(gpa: Allocator, dir: Io.Dir) !void {
            var editor: Editor = .init(testing.allocator, testing.io, dir, &keymap.default);
            defer editor.deinit();
            var progress: Progress = .{};
            var preview: Preview = undefined;
            try preview.start(gpa, testing.io, dir, progress.notify());
            defer preview.deinit();
            const result = try progress.select(&preview, &editor, "foo");
            if (result == .unavailable) return result.unavailable;
            try expectText(result, "text");
        }
    }.load, .{tmp.dir});
}

const Racing = struct {
    var vtable: Io.VTable = undefined;
    var swapped: bool = false;
    var swap_error: ?anyerror = null;

    fn statFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        const stat = try testing.io.vtable.dirStatFile(userdata, dir, sub_path, options);
        if (!swapped and std.mem.endsWith(u8, sub_path, "/foo")) {
            if (builtin.os.tag == .linux) {
                swap(dir, sub_path) catch |err| {
                    swap_error = err;
                };
            }
        }
        return stat;
    }

    fn swap(dir: Io.Dir, path: []const u8) !void {
        const path_z = try std.posix.toPosixPath(path);
        try dir.deleteFile(testing.io, path);
        const rc = std.os.linux.mknodat(dir.handle, &path_z, std.os.linux.S.IFIFO | 0o600, 0);
        if (std.posix.errno(rc) != .SUCCESS) return error.FifoNotCreated;
        swapped = true;
    }
};

// Verifies a candidate replaced by a FIFO after the path check neither blocks
// the worker nor shutdown.
test "a candidate replaced by a FIFO after the path check neither blocks the worker nor shutdown" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(testing.allocator, testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var progress: Progress = .{};

    try writeAt(tmp.dir, "text", 100);
    Racing.vtable = testing.io.vtable.*;
    Racing.vtable.dirStatFile = Racing.statFile;
    Racing.swapped = false;
    Racing.swap_error = null;
    const racing: Io = .{ .userdata = testing.io.userdata, .vtable = &Racing.vtable };
    var preview: Preview = undefined;
    try preview.start(testing.allocator, racing, tmp.dir, progress.notify());
    defer preview.deinit();

    const result = try progress.select(&preview, &editor, "foo");
    try testing.expect(Racing.swapped);
    try testing.expect(Racing.swap_error == null);
    try testing.expect(result == .unavailable);
    try testing.expectEqual(error.NotRegularFile, result.unavailable);
}
