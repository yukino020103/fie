const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Editor = @import("editor.zig").Editor;
const Buffer = @import("buffer.zig").Buffer;
const BufferId = @import("editor.zig").BufferId;
const ViewId = @import("editor.zig").ViewId;
const Document = @import("document.zig").Document;
const journal = @import("journal.zig");
const platform_supported = @hasDecl(std.Io.File.Permissions, "fromMode");
/// Remove a checkpoint only if `name` is still a regular file with the inode
/// this session installed. A missing owned file needs no removal; recreated
/// files are written afresh. Never follows a symlink at the name.
fn deleteOwnedFile(io: std.Io, dir: std.Io.Dir, name: []const u8, inode: std.Io.File.INode) !void {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .file or stat.inode != inode) return error.CheckpointReplaced;
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Remove the session directory only while `name` still denotes the directory
/// this session created. Never follows a symlink at the name.
fn deleteOwnedDir(io: std.Io, dir: std.Io.Dir, name: []const u8, inode: std.Io.File.INode) !void {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .directory or stat.inode != inode) return error.CheckpointReplaced;
    dir.deleteDir(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn fileIsOwned(io: std.Io, dir: std.Io.Dir, name: []const u8, inode: std.Io.File.INode) bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file and stat.inode == inode;
}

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
    /// Inode of the `session-*` directory named by `session_path`.
    session_inode: ?std.Io.File.INode = null,
    /// Last checkpoint inode installed for each buffer whose file is still
    /// recorded here. Kept independently of each buffer's journal.
    written: std.AutoArrayHashMapUnmanaged(BufferId, std.Io.File.INode) = .empty,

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

    /// A checkpoint an abnormal exit may advertise: its buffer must still be
    /// open, dirty and have an initialized checkpoint, and the recorded inode
    /// must still be the regular file this session installed.
    fn advertisedCheckpoint(
        self: *const Session,
        editor: *const Editor,
        id: BufferId,
        inode: std.Io.File.INode,
        storage: *[32]u8,
    ) ?[]const u8 {
        const dir = self.session_dir orelse return null;
        const buffer = editor.buffers.get(id) orelse return null;
        if (!buffer.document.dirty or !buffer.journal.initialized) return null;
        const file_name = journalName(id, storage);
        if (!fileIsOwned(self.io, dir, file_name, inode)) return null;
        return file_name;
    }

    /// Reject a session directory that was renamed, removed, replaced or
    /// replaced by a symlink, before touching or advertising its files.
    fn verifySessionDir(self: *const Session) !void {
        const base = self.base_dir orelse return error.CheckpointReplaced;
        const path = self.session_path orelse return error.CheckpointReplaced;
        const expected = self.session_inode orelse return error.CheckpointReplaced;
        const stat = base.statFile(self.io, std.fs.path.basename(path), .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.CheckpointReplaced,
            else => return err,
        };
        if (stat.kind != .directory or stat.inode != expected) return error.CheckpointReplaced;
        const absolute = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.CheckpointReplaced,
            else => return err,
        };
        if (absolute.kind != .directory or absolute.inode != expected) return error.CheckpointReplaced;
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
        try self.verifySessionDir();
        const dir = self.session_dir.?;
        var first_error: ?anyerror = null;
        var storage: [32]u8 = undefined;
        // The editor owns all mutations. Never change its map during IO.
        var i = self.written.count();
        while (i != 0) {
            i -= 1;
            const id = self.written.keys()[i];
            const inode = self.written.values()[i];
            const buffer = editor.buffers.get(id);
            if (buffer) |buf| if (buf.document.dirty) continue;
            deleteOwnedFile(self.io, dir, journalName(id, &storage), inode) catch |err| {
                if (first_error == null) first_error = err;
                continue;
            };
            if (buffer) |buf| buf.journal.reset(buf.gpa);
            self.written.swapRemoveAt(i);
        }
        for (editor.buffers.keys(), editor.buffers.values()) |id, buf| {
            if (!buf.document.dirty or !buf.journal.pending()) continue;
            const entry = self.written.getPtr(id);
            if (entry == null) {
                self.written.ensureUnusedCapacity(self.gpa, 1) catch |err| {
                    if (first_error == null) first_error = err;
                    continue;
                };
            }
            const name = journalName(id, &storage);
            const original = if (buf.location) |file| file.identity else "";
            buf.journal.flush(buf.gpa, self.io, dir, name, &buf.document, original) catch |err| {
                if (first_error == null) first_error = err;
                continue;
            };
            const inode = buf.journal.inode.?;
            if (entry) |stored| {
                stored.* = inode;
            } else {
                self.written.putAssumeCapacityNoClobber(id, inode);
            }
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
        const name = std.fs.path.basename(path);
        const dir_inode = self.session_inode orelse return;
        if (clean_exit) {
            self.verifySessionDir() catch |err| {
                std.debug.print("fie: recovery cleanup failed: {s}\n", .{@errorName(err)});
                return;
            };
            for (self.written.keys(), self.written.values()) |id, inode| {
                var storage: [32]u8 = undefined;
                deleteOwnedFile(self.io, dir, journalName(id, &storage), inode) catch |err| {
                    std.debug.print("fie: recovery cleanup failed: {s}\n", .{@errorName(err)});
                };
            }
            deleteOwnedDir(self.io, base, name, dir_inode) catch |err| {
                std.debug.print("fie: recovery directory cleanup failed: {s}\n", .{@errorName(err)});
            };
            return;
        }
        const dir_valid = if (self.verifySessionDir()) |_| true else |_| false;
        if (dir_valid and !builtin.is_test) {
            for (self.written.keys(), self.written.values()) |id, inode| {
                var storage: [32]u8 = undefined;
                const file_name = self.advertisedCheckpoint(editor, id, inode, &storage) orelse continue;
                std.debug.print("fie: checkpoint: {f}/{s}\n", .{ std.zig.fmtString(path), file_name });
            }
        }
        if (self.written.count() == 0) {
            deleteOwnedDir(self.io, base, name, dir_inode) catch |err| {
                std.debug.print("fie: recovery directory cleanup failed: {s}\n", .{@errorName(err)});
            };
        }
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
        // Record the identity before openDir, which can fail even after
        // successful creation (for example, when out of file descriptors).
        const created = try parent.statFile(self.io, name, .{ .follow_symlinks = false });
        if (created.kind != .directory) return error.CheckpointReplaced;
        errdefer deleteOwnedDir(self.io, parent, name, created.inode) catch {};
        const dir = try parent.openDir(self.io, name, .{ .follow_symlinks = false });
        errdefer dir.close(self.io);
        const stat = try dir.stat(self.io);
        if (stat.inode != created.inode) return error.CheckpointReplaced;
        if ((stat.permissions.toMode() & 0o777) != 0o700) return error.InsecureRecoveryDir;
        self.base_dir = parent;
        self.session_dir = dir;
        self.session_path = path;
        self.session_inode = stat.inode;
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

test "cleanup refuses replaced checkpoints and retries once the owned file returns" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.scratch();
    const buffer_id = editor.bufferId(id);
    try typeText(editor.view(id), "draft\n");

    var session = Session.init(gpa, io, &env);
    defer session.finish(&editor, false);
    try session.flush(&editor);
    const path = try gpa.dupe(u8, session.session_path.?);
    defer gpa.free(path);
    const base = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer base.close(io);
    const sdir = try base.openDir(io, std.fs.path.basename(path), .{ .follow_symlinks = false });
    defer sdir.close(io);
    const installed = session.written.get(buffer_id).?;
    const stat = try sdir.statFile(io, "1.fie", .{ .follow_symlinks = false });
    try testing.expectEqual(stat.inode, installed);

    // Closing the buffer retires its checkpoint on the next flush.
    try editor.close(id, true);

    // Move the owned checkpoint aside and install a different file.
    try sdir.rename("1.fie", sdir, "owned.fie", io);
    try sdir.writeFile(io, .{ .sub_path = "1.fie", .data = "replacement\n" });
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expectEqual(@as(usize, 1), session.written.count());
    const replaced = try sdir.readFileAlloc(io, "1.fie", gpa, .unlimited);
    defer gpa.free(replaced);
    try testing.expectEqualStrings("replacement\n", replaced);

    // A symlink at the checkpoint name is not followed or removed.
    try sdir.deleteFile(io, "1.fie");
    try sdir.symLink(io, "owned.fie", "1.fie", .{});
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expectEqual(
        std.Io.File.Kind.sym_link,
        (try sdir.statFile(io, "1.fie", .{ .follow_symlinks = false })).kind,
    );
    try testing.expect(fileExists(io, sdir, "owned.fie"));

    // Restoring the owned inode lets the retried cleanup finish.
    try sdir.deleteFile(io, "1.fie");
    try sdir.rename("owned.fie", sdir, "1.fie", io);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, "1.fie"));
    try testing.expectEqual(@as(usize, 0), session.written.count());
}

test "renamed or replaced session directory blocks flush and cleanup" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.scratch();
    try typeText(editor.view(id), "draft\n");

    var session = Session.init(gpa, io, &env);
    try session.flush(&editor);
    const path = try gpa.dupe(u8, session.session_path.?);
    defer gpa.free(path);
    const session_name = std.fs.path.basename(path);
    const moved_name = "moved-session";
    const base = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer base.close(io);

    // Renaming the session must not redirect new edits into its old handle.
    try base.rename(session_name, base, moved_name, io);
    try typeText(editor.view(id), "more\n");
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expect(!directoryExists(io, path));
    const moved = try base.openDir(io, moved_name, .{ .follow_symlinks = false });
    defer moved.close(io);
    {
        const recovered = try journal.restore(gpa, io, moved, "1.fie");
        defer recovered.deinit(gpa);
        try testing.expectEqualStrings("draft\n", recovered.text);
    }

    // A new directory at the old name is left untouched.
    try base.createDir(io, session_name, .default_dir);
    try typeText(editor.view(id), "later\n");
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    const replacement = try base.openDir(io, session_name, .{ .follow_symlinks = false });
    defer replacement.close(io);
    try testing.expectError(error.FileNotFound, replacement.statFile(io, "1.fie", .{}));

    // Restoring the original name lets the retry write into the real session.
    try base.deleteDir(io, session_name);
    try base.rename(moved_name, base, session_name, io);
    try session.flush(&editor);
    {
        const recovered = try journal.restore(gpa, io, moved, "1.fie");
        defer recovered.deinit(gpa);
        try testing.expectEqualStrings("draft\nmore\nlater\n", recovered.text);
    }

    // A symlink at the session name is not followed either.
    try base.rename(session_name, base, moved_name, io);
    try base.symLink(io, moved_name, session_name, .{ .is_directory = true });
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expectEqual(
        std.Io.File.Kind.sym_link,
        (try base.statFile(io, session_name, .{ .follow_symlinks = false })).kind,
    );
    try base.deleteFile(io, session_name);
    try base.rename(moved_name, base, session_name, io);

    // Clean exit must not delete a replacement directory or the renamed
    // session's checkpoint.
    try base.rename(session_name, base, moved_name, io);
    try base.createDir(io, session_name, .default_dir);
    // Leave it empty so a blind deleteDir would succeed.
    session.finish(&editor, true);
    try testing.expect(fileExists(io, moved, "1.fie"));
    try testing.expect(directoryExists(io, path));
}

test "clean finish leaves a replaced checkpoint and its session directory" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.scratch();
    try typeText(editor.view(id), "draft\n");

    var session = Session.init(gpa, io, &env);
    try session.flush(&editor);
    const path = try gpa.dupe(u8, session.session_path.?);
    defer gpa.free(path);
    const base = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer base.close(io);
    const sdir = try base.openDir(io, std.fs.path.basename(path), .{ .follow_symlinks = false });
    defer sdir.close(io);
    try sdir.rename("1.fie", sdir, "owned.fie", io);
    try sdir.writeFile(io, .{ .sub_path = "1.fie", .data = "replacement\n" });

    session.finish(&editor, true);
    try testing.expect(fileExists(io, sdir, "1.fie"));
    try testing.expect(fileExists(io, sdir, "owned.fie"));
    try testing.expect(directoryExists(io, path));
    const replaced = try sdir.readFileAlloc(io, "1.fie", gpa, .unlimited);
    defer gpa.free(replaced);
    try testing.expectEqualStrings("replacement\n", replaced);
}

test "a missing owned checkpoint is recreated only when its name stays free" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.scratch();
    const buffer_id = editor.bufferId(id);
    try typeText(editor.view(id), "draft\n");

    var session = Session.init(gpa, io, &env);
    defer session.finish(&editor, false);
    try session.flush(&editor);
    const path = try gpa.dupe(u8, session.session_path.?);
    defer gpa.free(path);
    const base = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer base.close(io);
    const sdir = try base.openDir(io, std.fs.path.basename(path), .{ .follow_symlinks = false });
    defer sdir.close(io);
    const first_inode = session.written.get(buffer_id).?;

    // Keep the original inode allocated so the filesystem cannot reuse it.
    try sdir.rename("1.fie", sdir, "owned.fie", io);
    try sdir.writeFile(io, .{ .sub_path = "1.fie", .data = "new file\n" });
    try typeText(editor.view(id), "more\n");
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expectEqual(first_inode, session.written.get(buffer_id).?);
    const decoy = try sdir.readFileAlloc(io, "1.fie", gpa, .unlimited);
    defer gpa.free(decoy);
    try testing.expectEqualStrings("new file\n", decoy);

    // Once the name is free again, the next flush recreates the checkpoint
    // with a new inode and resumes normal cleanup.
    try sdir.deleteFile(io, "1.fie");
    try session.flush(&editor);
    const second_inode = session.written.get(buffer_id).?;
    const stat = try sdir.statFile(io, "1.fie", .{ .follow_symlinks = false });
    try testing.expectEqual(stat.inode, second_inode);
    try testing.expect(second_inode != first_inode);
    try editor.close(id, true);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, "1.fie"));
    try testing.expectEqual(@as(usize, 0), session.written.count());
}

test "abnormal finish advertises only owned checkpoints of dirty open buffers" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.txt", .data = "disk\n" });

    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const named = try editor.open("doc.txt");
    try typeText(editor.view(named), "local ");
    const scratch = try editor.scratch();
    try typeText(editor.view(scratch), "scratch\n");

    var session = Session.init(gpa, io, &env);
    defer session.finish(&editor, false);
    try session.flush(&editor);
    const named_id = editor.bufferId(named);
    const scratch_id = editor.bufferId(scratch);
    const named_inode = session.written.get(named_id).?;
    const scratch_inode = session.written.get(scratch_id).?;
    const sdir = session.session_dir.?;
    var storage: [32]u8 = undefined;
    // finish omits the stderr advertisement in tests; check the same
    // ownership and buffer-state decision on real files.
    try testing.expectEqualStrings("1.fie", session.advertisedCheckpoint(&editor, named_id, named_inode, &storage).?);
    try testing.expectEqualStrings("2.fie", session.advertisedCheckpoint(&editor, scratch_id, scratch_inode, &storage).?);

    // A missing or replaced checkpoint is not owned.
    try sdir.rename("1.fie", sdir, "owned.fie", io);
    try testing.expect(session.advertisedCheckpoint(&editor, named_id, named_inode, &storage) == null);
    try sdir.writeFile(io, .{ .sub_path = "1.fie", .data = "decoy\n" });
    try testing.expect(session.advertisedCheckpoint(&editor, named_id, named_inode, &storage) == null);
    try sdir.deleteFile(io, "1.fie");
    try sdir.rename("owned.fie", sdir, "1.fie", io);

    // Saving retires the checkpoint, so a failed cleanup must not advertise
    // it even while the owned file remains.
    try editor.save(named, .check);
    try testing.expect(session.advertisedCheckpoint(&editor, named_id, named_inode, &storage) == null);
    try testing.expect(fileExists(io, sdir, "1.fie"));
    try session.flush(&editor);
    try testing.expect(session.written.get(named_id) == null);

    // Undoing back to the saved state retires the checkpoint immediately too.
    try typeText(editor.view(named), "more ");
    try session.flush(&editor);
    const undone_inode = session.written.get(named_id).?;
    try testing.expectEqualStrings("1.fie", session.advertisedCheckpoint(&editor, named_id, undone_inode, &storage).?);
    try editor.view(named).buffer.undo();
    try testing.expect(!editor.view(named).buffer.document.dirty);
    try testing.expect(session.advertisedCheckpoint(&editor, named_id, undone_inode, &storage) == null);

    // A failed cleanup leaves the owned file under another name. A fresh
    // edit before cleanup succeeds must not append to the stale checkpoint.
    try sdir.rename("1.fie", sdir, "owned.fie", io);
    try sdir.writeFile(io, .{ .sub_path = "1.fie", .data = "decoy\n" });
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try typeText(editor.view(named), "fresh ");
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expectEqual(undone_inode, session.written.get(named_id).?);
    try sdir.deleteFile(io, "1.fie");
    try sdir.rename("owned.fie", sdir, "1.fie", io);
    // The stale snapshot still owns the name but is not initialized for
    // the new edit, so it must not be advertised before the retry.
    try testing.expect(session.advertisedCheckpoint(&editor, named_id, undone_inode, &storage) == null);
    try session.flush(&editor);
    const fresh_text = try documentText(editor.view(named).buffer, gpa);
    defer gpa.free(fresh_text);
    {
        const recovered = try journal.restore(gpa, io, sdir, "1.fie");
        defer recovered.deinit(gpa);
        try testing.expectEqualStrings(fresh_text, recovered.text);
    }
    const fresh_inode = session.written.get(named_id).?;
    try testing.expectEqualStrings("1.fie", session.advertisedCheckpoint(&editor, named_id, fresh_inode, &storage).?);
    try editor.close(named, true);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, "1.fie"));
    try testing.expect(session.written.get(named_id) == null);

    // A discarded closed buffer is not advertised either, and a failed
    // cleanup keeps its entry for a retry.
    try editor.close(scratch, true);
    try testing.expect(session.advertisedCheckpoint(&editor, scratch_id, scratch_inode, &storage) == null);
    try sdir.rename("2.fie", sdir, "owned.fie", io);
    try sdir.writeFile(io, .{ .sub_path = "2.fie", .data = "decoy\n" });
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expectEqual(scratch_inode, session.written.get(scratch_id).?);
    try testing.expect(session.advertisedCheckpoint(&editor, scratch_id, scratch_inode, &storage) == null);
    try sdir.deleteFile(io, "2.fie");
    try sdir.rename("owned.fie", sdir, "2.fie", io);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, "2.fie"));
    try testing.expectEqual(@as(usize, 0), session.written.count());
}

test "flush reuses written entries without allocating and keeps the first error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "state", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "state", gpa);
    defer gpa.free(root);
    var env = try makeEnv(gpa, root);
    defer env.deinit();

    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var editor = Editor.init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var session = Session.init(failing.allocator(), io, &env);
    defer {
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        session.finish(&editor, false);
    }

    const first = try editor.scratch();
    try typeText(editor.view(first), "draft\n");
    try session.flush(&editor);
    while (session.written.count() < session.written.capacity()) {
        const id = try editor.scratch();
        try typeText(editor.view(id), "draft\n");
        try session.flush(&editor);
    }

    // Updating an existing checkpoint needs no room in the written map.
    const edited = editor.bufferId(first);
    const sdir = session.session_dir.?;
    try typeText(editor.view(first), "more\n");
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try session.flush(&editor);
    {
        const recovered = try journal.restore(gpa, io, sdir, "1.fie");
        defer recovered.deinit(gpa);
        try testing.expectEqualStrings("draft\nmore\n", recovered.text);
        const stat = try sdir.statFile(io, "1.fie", .{ .follow_symlinks = false });
        try testing.expectEqual(stat.inode, session.written.get(edited).?);
    }

    // A retired checkpoint whose cleanup fails stays recorded for retry and
    // its error is not replaced by a later allocation failure.
    const retired = edited;
    const retired_file = "1.fie";
    try editor.close(first, true);
    try sdir.rename(retired_file, sdir, "owned.fie", io);
    try sdir.writeFile(io, .{ .sub_path = retired_file, .data = "decoy\n" });

    const fresh_view = try editor.scratch();
    const fresh = editor.bufferId(fresh_view);
    try typeText(editor.view(fresh_view), "fresh\n");
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.CheckpointReplaced, session.flush(&editor));
    try testing.expect(session.written.get(retired) != null);
    try testing.expect(session.written.get(fresh) == null);

    try sdir.deleteFile(io, retired_file);
    try sdir.rename("owned.fie", sdir, retired_file, io);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try session.flush(&editor);
    try testing.expect(!fileExists(io, sdir, retired_file));
    try testing.expect(session.written.get(retired) == null);
    try testing.expect(session.written.get(fresh) != null);
    var fresh_storage: [32]u8 = undefined;
    const fresh_file = Session.journalName(fresh, &fresh_storage);
    const recovered = try journal.restore(gpa, io, sdir, fresh_file);
    defer recovered.deinit(gpa);
    try testing.expectEqualStrings("fresh\n", recovered.text);
}
