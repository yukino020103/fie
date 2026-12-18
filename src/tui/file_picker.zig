const std = @import("std");
const fie = @import("fie");
const discovery = fie.discovery;
const fuzzy = fie.fuzzy;
const PickerMotion = fie.keymap.PickerMotion;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path_label = @import("path_label.zig");

/// Streaming workspace file picker state. Discovery runs in `walk`; keep the
/// picker at a stable address from `start` through `deinit`. Raw paths stay
/// as filesystem bytes in `path`, while `label` is a terminal-safe UTF-8
/// rendering of the same path, allocated in the picker arena when escaping
/// is needed.
pub const FilePicker = struct {
    pub const Candidate = struct {
        path: []const u8,
        label: []const u8,
        score: ?fuzzy.Score = 0,

        fn before(empty_query: bool, a: Candidate, b: Candidate) bool {
            if (!empty_query) {
                const a_score = a.score orelse std.math.minInt(fuzzy.Score);
                const b_score = b.score orelse std.math.minInt(fuzzy.Score);
                if (a_score != b_score) return a_score > b_score;
            }
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    };

    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    matcher: fuzzy.Matcher,
    query: std.ArrayList(u8) = .empty,
    root: []u8,
    walk: discovery.Walk = undefined,
    started: bool = false,
    walk_done: bool = false,

    /// Everything discovered so far, in discovery order.
    candidates: std.ArrayList(Candidate) = .empty,
    /// Filtered and ranked candidates for the current query.
    results: std.ArrayList(Candidate) = .empty,
    owned_batches: std.ArrayList(*discovery.Batch) = .empty,

    scanning: bool = false,
    failure: ?anyerror = null,
    /// Directories discovery could not read before the walk ended.
    skipped: usize = 0,
    selected: usize = 0,
    top: usize = 0,
    height: usize = 0,
    manual_navigation: bool = false,

    notify: ?discovery.Notify = null,
    preview: ?fie.preview.Preview = null,
    /// Raw path for which `preview` was last requested or failed. Picker
    /// paths stay alive in `owned_batches` until `deinit`.
    preview_path: ?[]const u8 = null,
    preview_failed: ?anyerror = null,

    pub fn init(gpa: Allocator, io: Io, dir: Io.Dir) !FilePicker {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const root = try discovery.workspaceRoot(gpa, io, dir);
        errdefer gpa.free(root);
        return .{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .matcher = fuzzy.Matcher.init(gpa, .{ .prefer_basename = true }),
            .root = root,
        };
    }

    /// Start discovery. The walker is initialized in place so its address
    /// must already be final; initialization is not retried by `init`.
    pub fn start(self: *FilePicker, notify: ?discovery.Notify) !void {
        std.debug.assert(!self.started);
        try self.walk.start(self.gpa, self.io, self.root, notify);
        self.started = true;
        self.walk_done = false;
        self.scanning = true;
        self.failure = null;
        self.skipped = 0;
        self.notify = notify;
    }

    /// Drain every currently available batch, then rank once for `query`.
    /// Walker errors are recorded in `failure` rather than propagated.
    pub fn poll(self: *FilePicker, query: []const u8) !void {
        var added = false;
        if (self.started and !self.walk_done) {
            while (true) {
                const result = self.walk.take() catch |err| {
                    self.failure = err;
                    self.scanning = false;
                    self.walk_done = true;
                    self.skipped = self.walk.skippedDirectories();
                    break;
                };
                switch (result) {
                    .pending => break,
                    .done => {
                        self.scanning = false;
                        self.walk_done = true;
                        self.skipped = self.walk.skippedDirectories();
                        break;
                    },
                    .batch => |batch| {
                        try self.acceptBatch(batch);
                        added = true;
                    },
                }
            }
        }
        const changed = try self.setQuery(query);
        if (changed) self.resetSelection();
        if (added or changed) try self.refresh();
    }

    /// Apply an edited query and reset navigation to the best match.
    pub fn filter(self: *FilePicker, query: []const u8) !void {
        _ = try self.setQuery(query);
        self.resetSelection();
        try self.refresh();
    }

    /// Best current candidate's raw relative filesystem path.
    pub fn current(self: *const FilePicker) ?[]const u8 {
        if (self.results.items.len == 0) return null;
        return self.results.items[self.selected].path;
    }

    /// Reconcile once after input, discovery or resize. Ranking can change
    /// indices without changing the candidate; only raw path changes matter.
    pub fn syncPreview(self: *FilePicker, editor: *const fie.editor.Editor, show: bool) void {
        const path = if (show) self.current() else null;
        if (path) |selected| {
            if (self.preview_path == null or !std.mem.eql(u8, self.preview_path.?, selected)) {
                self.preview_path = selected;
                self.preview_failed = null;
                if (self.preview == null) {
                    self.preview = @as(fie.preview.Preview, undefined);
                    self.preview.?.start(self.gpa, self.io, .cwd(), self.notify) catch |err| {
                        self.preview = null;
                        self.preview_failed = err;
                        return;
                    };
                }
                // request invalidates earlier work and retains submission
                // errors for the pane rather than closing the picker.
                self.preview.?.request(self.root, selected) catch return;
            }
        } else if (self.preview_path != null) {
            if (self.preview) |*preview| preview.cancel();
            self.preview_path = null;
            self.preview_failed = null;
        }
        // A parse can finish for the cache even while the pane is hidden.
        if (self.preview) |*preview| preview.poll(editor);
    }

    pub fn previewResult(self: *FilePicker) ?fie.preview.Result {
        if (self.preview_failed) |err| return .{ .unavailable = err };
        if (self.preview) |*preview| return preview.current();
        return null;
    }

    pub fn visible(self: *FilePicker, height: usize) []const Candidate {
        self.height = height;
        if (height == 0) return &.{};
        const count = self.results.items.len;
        self.top = @min(self.top, count -| height, self.selected);
        if (self.selected >= self.top + height) self.top = self.selected + 1 - height;
        return self.results.items[self.top..@min(self.top + height, count)];
    }

    pub fn navigate(self: *FilePicker, motion: PickerMotion) void {
        if (self.results.items.len == 0) return;
        const half = @max(1, self.height / 2);
        self.selected = switch (motion) {
            .down => @min(self.selected + 1, self.results.items.len - 1),
            .up => self.selected -| 1,
            .page_down => @min(self.selected + half, self.results.items.len - 1),
            .page_up => self.selected -| half,
        };
        self.manual_navigation = true;
    }

    pub fn deinit(self: *FilePicker) void {
        if (self.preview) |*preview| preview.deinit();
        // Walk.deinit closes its queue before joining, and releases batches
        // not transferred to this picker, including after natural completion.
        if (self.started) self.walk.deinit();
        for (self.owned_batches.items) |batch| batch.deinit();
        self.owned_batches.deinit(self.gpa);
        self.candidates.deinit(self.gpa);
        self.results.deinit(self.gpa);
        self.query.deinit(self.gpa);
        self.matcher.deinit();
        self.arena.deinit();
        self.gpa.free(self.root);
        self.* = undefined;
    }

    fn acceptBatch(self: *FilePicker, batch: *discovery.Batch) !void {
        self.owned_batches.append(self.gpa, batch) catch |err| {
            batch.deinit();
            return err;
        };
        try self.candidates.ensureUnusedCapacity(self.gpa, batch.len);
        for (batch.paths()) |path| try self.addCandidate(path);
    }

    fn addCandidate(self: *FilePicker, path: []const u8) !void {
        const label = try path_label.escaped(self.arena.allocator(), path);
        try self.candidates.append(self.gpa, .{ .path = path, .label = label });
    }

    fn setQuery(self: *FilePicker, query: []const u8) !bool {
        if (std.mem.eql(u8, self.query.items, query)) return false;
        try self.query.ensureTotalCapacity(self.gpa, query.len);
        try self.matcher.setQuery(query);
        self.query.clearRetainingCapacity();
        self.query.appendSliceAssumeCapacity(query);
        return true;
    }

    fn resetSelection(self: *FilePicker) void {
        self.selected = 0;
        self.top = 0;
        self.manual_navigation = false;
    }

    fn refresh(self: *FilePicker) !void {
        const preserve = if (self.manual_navigation and self.selected < self.results.items.len)
            self.results.items[self.selected].path
        else
            null;
        const empty_query = self.query.items.len == 0;
        self.results.clearRetainingCapacity();
        try self.results.ensureTotalCapacity(self.gpa, self.candidates.items.len);
        for (self.candidates.items) |candidate| {
            const score: ?fuzzy.Score = if (empty_query)
                0
            else
                try self.matcher.score(candidate.label);
            if (!empty_query and score == null) continue;
            self.results.appendAssumeCapacity(.{
                .path = candidate.path,
                .label = candidate.label,
                .score = score,
            });
        }
        std.mem.sortUnstable(Candidate, self.results.items, empty_query, Candidate.before);
        if (preserve) |path| {
            var found: ?usize = null;
            for (self.results.items, 0..) |candidate, index| {
                if (std.mem.eql(u8, candidate.path, path)) {
                    found = index;
                    break;
                }
            }
            if (found) |index| {
                self.selected = index;
            } else {
                self.resetSelection();
            }
        } else {
            self.selected = 0;
            self.top = 0;
        }
    }
};

const testing = std.testing;

const TestProgress = struct {
    ready: Io.Event = .unset,
    calls: std.atomic.Value(usize) = .init(0),

    fn wake(ptr: *anyopaque) void {
        const self: *TestProgress = @ptrCast(@alignCast(ptr));
        _ = self.calls.fetchAdd(1, .release);
        self.ready.set(testing.io);
    }

    fn wait(self: *TestProgress) !void {
        try self.ready.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        self.ready.reset();
    }
};

test "cancelling an undrained picker releases discovery backpressure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, ".git", .default_dir);
    for (0..2304) |i| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "entry-{d}", .{i});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    }
    var progress: TestProgress = .{};
    var picker = try FilePicker.init(testing.allocator, testing.io, tmp.dir);
    defer picker.deinit();
    try picker.filter("entry");
    try picker.start(.{ .context = &progress, .wake = TestProgress.wake });
    while (progress.calls.load(.acquire) < picker.walk.buffer.len) try progress.wait();
    // Files are available before traversal can finish, without key input.
    try testing.expect(!picker.walk.task.isDone());
    picker.walk.cancel();
    try testing.expect(try picker.walk.take() == .done);
}

test "incomplete discovery keeps partial candidates and records skipped directories" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, ".git", .default_dir);
    try tmp.dir.createDir(testing.io, "blocked", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "visible.txt", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "blocked/secret.txt", .data = "" });
    try tmp.dir.setFilePermissions(testing.io, "blocked", .fromMode(0o000), .{});
    defer tmp.dir.setFilePermissions(testing.io, "blocked", .default_dir, .{}) catch {};
    var picker = try FilePicker.init(testing.allocator, testing.io, tmp.dir);
    defer picker.deinit();
    var progress: TestProgress = .{};
    try picker.start(.{ .context = &progress, .wake = TestProgress.wake });
    while (picker.scanning) {
        progress.ready.reset();
        try picker.poll("");
        if (picker.scanning) try progress.wait();
    }
    try testing.expect(picker.failure == null);
    try testing.expectEqual(@as(usize, 1), picker.skipped);
    try testing.expectEqualStrings("visible.txt", picker.current().?);
}

test "discovery failure leaves existing ranked candidates available" {
    var picker = try testPicker(&.{"already-found.txt"});
    defer picker.deinit();
    try picker.filter("found");
    // testPicker's temporary root was removed before returning the model.
    var progress: TestProgress = .{};
    try picker.start(.{ .context = &progress, .wake = TestProgress.wake });
    while (picker.scanning) {
        progress.ready.reset();
        try picker.poll("found");
        if (picker.scanning) try progress.wait();
    }
    try testing.expectEqual(error.FileNotFound, picker.failure.?);
    try testing.expectEqualStrings("already-found.txt", picker.current().?);
}

fn testPicker(paths: []const []const u8) !FilePicker {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, ".git", .default_dir);
    var picker = try FilePicker.init(testing.allocator, testing.io, tmp.dir);
    errdefer picker.deinit();
    for (paths) |path| {
        try picker.addCandidate(path);
    }
    return picker;
}

test "ranking filters by score and orders empty queries lexicographically" {
    var picker = try testPicker(&.{ "src/view.zig", "src/selection.zig", "src/preview.zig", "doc/view.md" });
    defer picker.deinit();
    try picker.filter("");
    try testing.expectEqualStrings("doc/view.md", picker.results.items[0].path);
    try testing.expectEqualStrings("src/preview.zig", picker.results.items[1].path);
    try testing.expectEqualStrings("src/selection.zig", picker.results.items[2].path);
    try testing.expectEqualStrings("src/view.zig", picker.results.items[3].path);

    try picker.filter("view");
    try testing.expectEqual(3, picker.results.items.len);
    // Equal scores fall back to raw path order; lower scores come after.
    try testing.expectEqualStrings("doc/view.md", picker.results.items[0].path);
    try testing.expectEqualStrings("src/view.zig", picker.results.items[1].path);
    try testing.expectEqual(picker.results.items[0].score.?, picker.results.items[1].score.?);
    try testing.expect(picker.results.items[1].score.? > picker.results.items[2].score.?);
    try testing.expectEqualStrings("src/preview.zig", picker.results.items[2].path);
    for (picker.results.items) |candidate| try testing.expect(candidate.score != null);

    try picker.filter("missing");
    try testing.expectEqual(0, picker.results.items.len);
    try testing.expectEqual(null, picker.current());
}

test "invalid bytes and terminal controls stay separate from raw paths" {
    var picker = try testPicker(&.{
        "bad/\xff\x1b[31m\nname.zig",
        "clean/λ.zig",
    });
    defer picker.deinit();
    const raw = picker.candidates.items[0].path;
    const label = picker.candidates.items[0].label;
    try testing.expectEqualStrings("bad/\xff\x1b[31m\nname.zig", raw);
    try testing.expect(std.unicode.utf8ValidateSlice(label));
    for (label) |byte| try testing.expect(byte >= 0x20 and byte != 0x7f);
    try testing.expect(std.mem.indexOf(u8, label, "\\xff") != null);
    try testing.expect(std.mem.indexOf(u8, label, "\\x1b") != null);
    try testing.expect(std.mem.indexOf(u8, label, "\\n") == null);
    try testing.expect(std.mem.indexOf(u8, label, "\\x0a") != null);

    try picker.filter("ff1b");
    try testing.expectEqualStrings(raw, picker.current().?);
    try testing.expect(picker.results.items.len == 1);

    const c1 = try path_label.escaped(picker.arena.allocator(), "a\xc2\x9b" ++ "31mb");
    try testing.expectEqualStrings("a\\u{9b}31mb", c1);
    const unicode = try path_label.escaped(picker.arena.allocator(), "x\xe2\x80\xa8y");
    try testing.expectEqualStrings("x\\u{2028}y", unicode);
}

test "literal escape-looking names stay distinguishable from escaped bytes" {
    var picker = try testPicker(&.{ "newline\nname", "literal\\x0aname", "back\\slash" });
    defer picker.deinit();
    const newline = picker.candidates.items[0];
    const literal = picker.candidates.items[1];
    const backslash = picker.candidates.items[2];
    try testing.expectEqualStrings("newline\nname", newline.path);
    try testing.expectEqualStrings("literal\\x0aname", literal.path);
    try testing.expectEqualStrings("back\\slash", backslash.path);
    try testing.expectEqualStrings("newline\\x0aname", newline.label);
    try testing.expectEqualStrings("literal\\\\x0aname", literal.label);
    try testing.expectEqualStrings("back\\\\slash", backslash.label);
    try testing.expect(!std.mem.eql(u8, newline.label, literal.label));
    try picker.filter("x0a");
    try testing.expectEqual(2, picker.results.items.len);
    try picker.filter("literal");
    try testing.expectEqualStrings("literal\\x0aname", picker.current().?);
}

fn pumpPreview(picker: *FilePicker, editor: *const fie.editor.Editor, progress: *TestProgress) !void {
    while (true) {
        picker.syncPreview(editor, true);
        const result = picker.previewResult() orelse return;
        if (result != .pending) return;
        try progress.wait();
    }
}

fn expectPreviewText(picker: *FilePicker, expected: []const u8) !void {
    const result = picker.previewResult() orelse return error.NoPreview;
    try testing.expect(result == .document);
    const doc = result.document.doc;
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "reranking keeps the current preview until the selected path changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "bravo" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var progress: TestProgress = .{};
    var picker = try FilePicker.init(gpa, io, tmp.dir);
    defer picker.deinit();
    picker.notify = .{ .context = &progress, .wake = TestProgress.wake };
    try picker.addCandidate("a.txt");
    try picker.addCandidate("b.txt");
    try picker.filter("");
    picker.navigate(.down);
    try pumpPreview(&picker, &editor, &progress);
    try expectPreviewText(&picker, "bravo");

    // Manual navigation keeps B selected when a better candidate arrives;
    // an unchanged path is not requested again even if the file changed.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "bravo-changed" });
    try tmp.dir.writeFile(io, .{ .sub_path = "0.txt", .data = "zero" });
    try picker.addCandidate("0.txt");
    try picker.refresh();
    try testing.expectEqualStrings("b.txt", picker.current().?);
    picker.syncPreview(&editor, true);
    try expectPreviewText(&picker, "bravo");
    try picker.filter("");
    try pumpPreview(&picker, &editor, &progress);
    try expectPreviewText(&picker, "zero");
}

test "picker preview keeps missing-file failures local and recovers on reselection" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "present.txt", .data = "here" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.scratch();
    var picker = try FilePicker.init(gpa, io, tmp.dir);
    defer picker.deinit();
    try picker.addCandidate("missing.txt");
    try picker.addCandidate("present.txt");
    var progress: TestProgress = .{};
    picker.notify = .{ .context = &progress, .wake = TestProgress.wake };
    try picker.filter("missing");
    try pumpPreview(&picker, &editor, &progress);
    const result = picker.previewResult().?;
    try testing.expectEqual(error.FileNotFound, result.unavailable);

    try picker.filter("present");
    try pumpPreview(&picker, &editor, &progress);
    try expectPreviewText(&picker, "here");
}

test "selection follows best until navigation, then preserves path across rerank" {
    var picker = try testPicker(&.{ "src/alpha.zig", "src/view.zig" });
    defer picker.deinit();
    try picker.filter("");
    try testing.expectEqualStrings("src/alpha.zig", picker.current().?);
    _ = picker.visible(4);
    picker.navigate(.down);
    try testing.expectEqualStrings("src/view.zig", picker.current().?);

    // A new batch with a better match must not steal a navigated selection.
    try picker.addCandidate("src/viewer.zig");
    try picker.refresh();
    try testing.expectEqualStrings("src/view.zig", picker.current().?);
    try testing.expectEqual(1, picker.selected);

    // Query edits reset navigation and the top row.
    try picker.filter("alpha");
    try testing.expectEqual(0, picker.selected);
    try testing.expectEqual(0, picker.top);
    try testing.expect(!picker.manual_navigation);
    try testing.expectEqualStrings("src/alpha.zig", picker.current().?);

    // Without navigation a new better match becomes selected.
    try picker.filter("");
    try picker.addCandidate("aaa.zig");
    try picker.refresh();
    try testing.expectEqualStrings("aaa.zig", picker.current().?);
    try testing.expectEqual(0, picker.selected);

    // Losing the selected path falls back to row zero.
    _ = picker.visible(4);
    picker.navigate(.page_down);
    const selected_path = picker.current().?;
    picker.candidates.clearRetainingCapacity();
    for ([_][]const u8{ "aaa.zig", "bbb.zig" }) |path| try picker.addCandidate(path);
    try picker.refresh();
    try testing.expect(!std.mem.eql(u8, selected_path, picker.current().?));
    try testing.expectEqual(0, picker.selected);
    try testing.expectEqualStrings("aaa.zig", picker.current().?);
    try testing.expect(!picker.manual_navigation);
}
