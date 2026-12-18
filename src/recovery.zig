const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Editor = @import("editor.zig").Editor;
const Buffer = @import("buffer.zig").Buffer;
const BufferId = @import("editor.zig").BufferId;
const Document = @import("document.zig").Document;
const journal = @import("journal.zig");
const platform_supported = @hasDecl(std.Io.File.Permissions, "fromMode");

/// Recovery checkpoints for one editing session. Creating the private
/// session directory and its files is lazy: `flush` is the only place that
/// scans the editor or touches the file system. No worker thread is needed;
/// the application loop decides when to call `flush`.
pub const Session = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    base_dir: ?std.Io.Dir = null,
    session_dir: ?std.Io.Dir = null,
    session_path: ?[]u8 = null,
    written: std.AutoArrayHashMapUnmanaged(BufferId, void) = .empty,

    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) Session {
        return .{ .gpa = gpa, .io = io, .env = env };
    }

    fn resolveBase(self: *const Session) ![]u8 {
        if (self.env.get("FIE_RECOVERY_DIR")) |dir| {
            if (!std.fs.path.isAbsolute(dir)) return error.InvalidRecoveryDirectory;
            return self.gpa.dupe(u8, dir);
        }
        if (self.env.get("XDG_STATE_HOME")) |xdg| {
            if (std.fs.path.isAbsolute(xdg)) return std.fs.path.join(self.gpa, &.{ xdg, "fie", "recovery" });
        }
        const home = self.env.get("HOME") orelse return error.NoRecoveryDirectory;
        if (!std.fs.path.isAbsolute(home)) return error.NoRecoveryDirectory;
        return std.fs.path.join(self.gpa, &.{ home, ".local", "state", "fie", "recovery" });
    }

    fn journalName(id: BufferId, buffer: *[32]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{d}.fie", .{@backingInt(id)}) catch unreachable;
    }

    /// Write or append checkpoints for every dirty buffer that needs one,
    /// and remove checkpoints for buffers that are now clean, discarded or
    /// closed. A failure for one buffer does not skip the others; the first
    /// error is returned after all have been attempted.
    pub fn flush(self: *Session, editor: *Editor) !void {
        if (!platform_supported) return;
        if (self.env.get("FIE_RECOVERY_DIR")) |path| if (path.len == 0) return;
        if (self.session_dir == null) {
            if (editor.dirtyCount() == 0) return;
            try self.createSessionDir();
        }
        const dir = self.session_dir.?;
        var first_error: ?anyerror = null;
        var storage: [32]u8 = undefined;
        // The editor owns all mutations. Never change its map during IO.
        var i = self.written.count();
        while (i != 0) {
            i -= 1;
            const id = self.written.keys()[i];
            if (editor.buffers.get(id)) |buf| {
                if (buf.document.dirty) continue;
                buf.journal.reset(buf.gpa);
            }
            dir.deleteFile(self.io, journalName(id, &storage)) catch |err| switch (err) {
                error.FileNotFound => {},
                else => {
                    first_error = err;
                    continue;
                },
            };
            self.written.swapRemoveAt(i);
        }
        for (editor.buffers.keys(), editor.buffers.values()) |id, buf| {
            if (!buf.document.dirty or !buf.journal.pending()) continue;
            self.written.ensureUnusedCapacity(self.gpa, 1) catch |err| {
                first_error = err;
                continue;
            };
            const original = if (buf.location) |file| file.identity else "";
            buf.journal.flush(buf.gpa, self.io, dir, journalName(id, &storage), &buf.document, original) catch |err| {
                if (first_error == null) first_error = err;
                continue;
            };
            self.written.putAssumeCapacity(id, {});
        }
        if (first_error) |err| return err;
    }

    /// Never recursively remove a directory by path. Unlink only the files
    /// we wrote, relative to our private directory handle.
    pub fn finish(self: *Session, editor: *Editor, clean_exit: bool) void {
        defer self.written.deinit(self.gpa);
        if (!clean_exit) self.flush(editor) catch |err| {
            std.debug.print("fie: recovery incomplete: {s}\n", .{@errorName(err)});
        };
        const dir = self.session_dir orelse return;
        defer dir.close(self.io);
        const path = self.session_path.?;
        defer self.gpa.free(path);
        const base = self.base_dir.?;
        defer base.close(self.io);
        for (self.written.keys()) |id| {
            var storage: [32]u8 = undefined;
            const name = journalName(id, &storage);
            if (clean_exit) {
                dir.deleteFile(self.io, name) catch |err| {
                    std.debug.print("fie: recovery cleanup failed: {s}\n", .{@errorName(err)});
                };
            } else if (!builtin.is_test) std.debug.print("fie: checkpoint: {f}/{s}\n", .{ std.zig.fmtString(path), name });
        }
        if (clean_exit or self.written.count() == 0)
            base.deleteDir(self.io, std.fs.path.basename(path)) catch |err| {
                std.debug.print("fie: recovery directory cleanup failed: {s}\n", .{@errorName(err)});
            };
    }

    fn createSessionDir(self: *Session) !void {
        const base = try self.resolveBase();
        defer self.gpa.free(base);
        const mode = std.Io.File.Permissions.fromMode(0o700);
        _ = try std.Io.Dir.cwd().createDirPathStatus(self.io, base, mode);
        const parent = try std.Io.Dir.openDirAbsolute(self.io, base, .{ .follow_symlinks = false });
        errdefer parent.close(self.io);
        var random: [16]u8 = undefined;
        self.io.random(&random);
        const name = "session-" ++ std.fmt.bytesToHex(random, .lower);
        const path = try std.fs.path.join(self.gpa, &.{ base, name });
        errdefer self.gpa.free(path);
        try parent.createDir(self.io, name, mode);
        errdefer parent.deleteDir(self.io, name) catch {};
        const dir = try parent.openDir(self.io, name, .{ .follow_symlinks = false });
        errdefer dir.close(self.io);
        const stat = try dir.stat(self.io);
        if ((stat.permissions.toMode() & 0o777) != 0o700) return error.InsecureRecoveryDir;
        self.base_dir = parent;
        self.session_dir = dir;
        self.session_path = path;
    }
};

/// Restore to a new scratch buffer. The original name is informational
/// only, never a save target, even for an empty recovered document.
pub fn recover(editor: *Editor, path: []const u8) !void {
    const gpa = editor.gpa;
    const recovered = try journal.restore(gpa, editor.io, editor.dir, path);
    defer recovered.deinit(gpa);

    var doc = try Document.init(recovered.text, gpa);
    errdefer doc.deinit();
    const id = try editor.scratch();
    const buffer = editor.view(id).buffer;
    buffer.document.deinit();
    buffer.document = doc;
    buffer.select(editor.view(id).selections, .collapse, 0);
    buffer.document.dirty = true;
    buffer.history.saved = null;
    editor.recovery_due = .changed;
    if (!builtin.is_test) {
        if (recovered.original.len > 0) std.debug.print("fie: recovered as scratch from {f}\n", .{std.zig.fmtString(recovered.original)});
        if (recovered.truncated) std.debug.print("fie: ignored incomplete or damaged recovery data after the last valid checkpoint\n", .{});
    }
}

const testing = std.testing;
const keymap = @import("keymap.zig");
const transform = @import("transform.zig");
const View = @import("view.zig").View;

fn typeText(view: *View, text: []const u8) !void {
    try view.buffer.edit(view.selections, transform.TextTransform.typeAtCursor(text));
}

fn documentText(buffer: *const Buffer, gpa: Allocator) ![]u8 {
    const doc = &buffer.document;
    return doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
}

fn makeEnv(gpa: Allocator, recovery_root: []const u8) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    try env.put("FIE_RECOVERY_DIR", recovery_root);
    return env;
}

fn fileExists(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn directoryExists(io: std.Io, path: []const u8) bool {
    const dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

test "untitled, named and empty dirty buffers restore after fatal exit without overwriting disk" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.txt", .data = "disk original\n" });

    var session_path: []u8 = undefined;
    {
        var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
        defer editor.deinit();
        const named_id = try editor.open("doc.txt");
        try typeText(editor.view(named_id), "local ");
        const scratch_id = try editor.scratch();
        try typeText(editor.view(scratch_id), "scratch text\n");

        const empty_id = try editor.scratch();
        const empty_buffer = editor.view(empty_id).buffer;
        try typeText(editor.view(empty_id), "x");
        try empty_buffer.edit(editor.view(empty_id).selections, .backspace);
        try testing.expect(empty_buffer.document.dirty);
        try testing.expectEqual(@as(usize, 0), empty_buffer.document.len());

        var session = Session.init(gpa, io, &env);
        defer session.finish(&editor, false);
        try session.flush(&editor);
        session_path = try gpa.dupe(u8, session.session_path.?);
    }
    defer gpa.free(session_path);
    const dir = try std.Io.Dir.openDirAbsolute(io, session_path, .{});
    defer dir.close(io);
    const stat = try dir.stat(io);
    try testing.expectEqual(0o700, stat.permissions.toMode() & 0o777);
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.txt", .data = "newer disk content\n" });

    var restored = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer restored.deinit();
    for ([_][]const u8{ "1.fie", "2.fie", "3.fie" }, [_][]const u8{ "local disk original\n", "scratch text\n", "" }) |name, expected| {
        const path = try std.fs.path.join(gpa, &.{ session_path, name });
        defer gpa.free(path);
        try recover(&restored, path);
        const buffer = restored.view(restored.focused.?).buffer;
        try testing.expect(buffer.document.dirty and buffer.history.saved == null);
        const text = try documentText(buffer, gpa);
        defer gpa.free(text);
        try testing.expectEqualStrings(expected, text);
        try testing.expectError(error.NoFileName, buffer.save(io, .check));
        try testing.expect(fileExists(io, dir, name));
    }
    try testing.expectEqual(3, restored.dirtyCount());
    const disk = try tmp.dir.readFileAlloc(io, "doc.txt", gpa, .unlimited);
    defer gpa.free(disk);
    try testing.expectEqualStrings("newer disk content\n", disk);
}

test "flush cleans saved, discarded and closed checkpoints and finish removes only its session" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "named.txt", .data = "base\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "sibling\n" });

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();

    const named_id = try editor.open("named.txt");
    try typeText(editor.view(named_id), "edit ");
    const original = try gpa.dupe(u8, editor.view(named_id).buffer.location.?.identity);
    defer gpa.free(original);

    const scratch_id = try editor.scratch();
    try typeText(editor.view(scratch_id), "scratch\n");

    var session = Session.init(gpa, io, &env);
    try session.flush(&editor);
    const session_path = try gpa.dupe(u8, session.session_path.?);
    defer gpa.free(session_path);

    const sdir = try std.Io.Dir.openDirAbsolute(io, session_path, .{});
    defer sdir.close(io);
    try testing.expect(fileExists(io, sdir, "1.fie"));
    try testing.expect(fileExists(io, sdir, "2.fie"));

    // Saving a buffer removes its checkpoint on the next flush.
    try editor.save(named_id, .check);
    try testing.expect(!editor.view(named_id).buffer.document.dirty);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, "1.fie"));
    try testing.expect(fileExists(io, sdir, "2.fie"));

    // Editing the saved buffer again writes a fresh snapshot despite the
    // previous checkpoint having been removed.
    try typeText(editor.view(named_id), "again ");
    const after_edit = try documentText(editor.view(named_id).buffer, gpa);
    defer gpa.free(after_edit);
    try session.flush(&editor);
    try testing.expect(fileExists(io, sdir, "1.fie"));
    {
        const recovered = try journal.restore(gpa, io, sdir, "1.fie");
        defer recovered.deinit(gpa);
        try testing.expectEqualStrings(after_edit, recovered.text);
        try testing.expectEqualStrings(original, recovered.original);
        try testing.expect(!recovered.truncated);
    }

    // Saving the named buffer and closing the scratch buffer retire both.
    try editor.save(named_id, .check);
    try editor.close(scratch_id, true);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, "1.fie"));
    try testing.expect(!fileExists(io, sdir, "2.fie"));
    try testing.expectEqual(0, session.written.count());

    // A clean exit deletes only this session's directory, leaving siblings.
    session.finish(&editor, true);
    try testing.expect(!directoryExists(io, session_path));
    try testing.expect(fileExists(io, tmp.dir, "keep.txt"));
}

test "empty recovery directory opts out without creating files" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("FIE_RECOVERY_DIR", "");

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.scratch();
    try typeText(editor.view(id), "unsaved");
    var session = Session.init(gpa, io, &env);
    try session.flush(&editor);
    try testing.expect(session.session_path == null);
    try testing.expect(session.session_dir == null);
    session.finish(&editor, false);
}
