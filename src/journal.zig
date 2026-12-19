const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const Transaction = @import("history.zig").Transaction;

const snapshot_magic: [8]u8 = .{ 'F', 'I', 'E', 'J', 'R', 'N', 'L', '1' };
const batch_magic: [4]u8 = .{ 'F', 'I', 'E', 'B' };
const format_version: u32 = 1;
/// Magic, version, original path length, text length, checksum.
const snapshot_header_size: usize = 28;
/// Batch magic, payload length, payload checksum.
const batch_header_size: usize = 12;
/// Edit start, removed length, inserted length.
const record_header_size: usize = 24;
const max_original_bytes: usize = 64 * 1024;
const max_pending_bytes: usize = 1 << 20;

/// The edits since the last checkpoint snapshot, held in memory until
/// `flush` appends them as a checksummed batch. It never touches the file
/// system while editing.
pub const Journal = struct {
    /// Encoded edit records for the next batch.
    delta: std.ArrayList(u8) = .empty,
    /// Whether the checkpoint file holds a snapshot this journal may append
    /// batches to. Cleared when the buffer becomes clean so a later edit
    /// writes a fresh snapshot instead of extending a retired checkpoint;
    /// `inode` is kept for ownership checks during cleanup and replacement.
    initialized: bool = false,
    /// Set when pending edits could not be kept (memory pressure or a huge
    /// edit); the next flush rewrites the snapshot instead of appending.
    needs_snapshot: bool = false,
    /// Size of the checkpoint file as last written by this journal.
    disk_size: u64 = 0,
    /// Size of the base snapshot currently in the checkpoint file.
    snapshot_size: u64 = 0,
    /// Inode of the checkpoint file this journal installed, or null before
    /// the first snapshot. Writes refuse to follow or replace another file.
    inode: ?std.Io.File.INode = null,
    /// Original path recorded in the base snapshot.
    original: std.ArrayList(u8) = .empty,

    /// Whether a flush has work to do: no snapshot yet, a forced snapshot,
    /// or edits not yet appended.
    pub fn pending(self: *const Journal) bool {
        return !self.initialized or self.needs_snapshot or self.delta.items.len > 0;
    }

    /// Discard pending edits. The next checkpoint starts from a fresh snapshot.
    pub fn reset(self: *Journal, gpa: Allocator) void {
        self.delta.deinit(gpa);
        self.original.deinit(gpa);
        self.* = .{};
    }

    /// Record the edits of `tx` in the order they were applied. The edits
    /// are kept only between the first snapshot and the next flush; before
    /// the first snapshot or after a fallback, the next snapshot already
    /// contains the document's current text. A huge edit or allocation
    /// failure drops the pending batch and forces that snapshot.
    pub fn record(self: *Journal, gpa: Allocator, tx: *const Transaction) void {
        if (!self.initialized or self.needs_snapshot) return;
        var offset: usize = 0;
        for (tx.changes.items) |change| {
            const removed = change.old_end - change.start;
            const len = change.new_end - change.start;
            const space = max_pending_bytes - self.delta.items.len;
            if (space < record_header_size or len > space - record_header_size) return self.fallback(gpa);
            const bytes = self.delta.addManyAsSlice(gpa, record_header_size + len) catch return self.fallback(gpa);
            putU64(bytes[0..8], change.start);
            putU64(bytes[8..16], removed);
            putU64(bytes[16..24], len);
            // Transactions store the old text followed by the new for
            // each change. Only the new bytes are needed for replay.
            offset += removed;
            @memcpy(bytes[record_header_size..], tx.text.items[offset..][0..len]);
            offset += len;
        }
        std.debug.assert(offset == tx.text.items.len);
    }

    fn fallback(self: *Journal, gpa: Allocator) void {
        self.needs_snapshot = true;
        self.delta.clearAndFree(gpa);
    }

    /// Write the pending checkpoint for `doc` to `name` in `dir`. The first
    /// flush installs a self-contained snapshot without replacing an
    /// existing name; a forced fallback and periodic compaction replace the
    /// snapshot this journal installed; otherwise pending edits are appended
    /// as one checksummed batch. `original` is the buffer's absolute path,
    /// or empty for an unnamed buffer. A checkpoint this journal did not
    /// install, or one replaced by another kind of file, fails with
    /// `error.CheckpointReplaced` while leaving pending edits for a retry.
    pub fn flush(
        self: *Journal,
        gpa: Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        name: []const u8,
        doc: *const Document,
        original: []const u8,
    ) !void {
        if (self.initialized and !self.needs_snapshot and std.mem.eql(u8, self.original.items, original)) {
            if (self.delta.items.len == 0) return;
            const appended = self.disk_size - self.snapshot_size;
            const allowance = @max(max_pending_bytes, doc.len());
            if (appended + batch_header_size + self.delta.items.len <= allowance and
                try appendBatch(self, io, dir, name, self.delta.items))
            {
                self.delta.clearRetainingCapacity();
                return;
            }
        }
        try writeSnapshot(self, gpa, io, dir, name, doc, original);
    }
};

/// A checkpoint restored from disk: its document text and, separately, the
/// original file path (empty for a scratch buffer). `truncated` is true
/// when the file ended with an incomplete or invalid batch that was
/// ignored.
pub const Recovered = struct {
    text: []u8,
    original: []u8,
    truncated: bool,

    pub fn deinit(self: Recovered, gpa: Allocator) void {
        gpa.free(self.text);
        gpa.free(self.original);
    }
};

/// Restore the checkpoint `name` in `dir`, replaying every complete valid
/// edit batch on top of its immutable snapshot. A short, torn or corrupt
/// trailing batch stops recovery before it and sets `truncated`; bytes from
/// it are never applied. A missing or invalid snapshot is an error.
pub fn restore(gpa: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !Recovered {
    const opened = try @import("file.zig").openRegular(io, dir, name);
    const file = opened.file;
    defer file.close(io);
    const file_size = opened.stat.size;
    if (file_size < @as(u64, snapshot_header_size)) return error.InvalidJournal;

    var header: [snapshot_header_size]u8 = undefined;
    const header_read = try file.readPositionalAll(io, &header, 0);
    if (header_read != snapshot_header_size) return error.InvalidJournal;
    if (!std.mem.eql(u8, header[0..8], &snapshot_magic)) return error.InvalidJournal;
    if (getU32(header[8..12]) != format_version) return error.InvalidJournal;
    const original_len64: u64 = getU32(header[12..16]);
    const text_len64: u64 = getU64(header[16..24]);
    const checksum = getU32(header[24..28]);
    if (original_len64 > @as(u64, max_original_bytes)) return error.InvalidJournal;
    const original_len: usize = @intCast(original_len64);
    const text_len = std.math.cast(usize, text_len64) orelse return error.InvalidJournal;
    const after_header = std.math.add(u64, @as(u64, snapshot_header_size), original_len64) catch return error.InvalidJournal;
    const base_size = std.math.add(u64, after_header, text_len64) catch return error.InvalidJournal;
    if (base_size > file_size) return error.InvalidJournal;

    const original = try gpa.alloc(u8, original_len);
    errdefer gpa.free(original);
    if (original_len > 0) {
        const read = try file.readPositionalAll(io, original, @as(u64, snapshot_header_size));
        if (read != original_len) return error.InvalidJournal;
    }

    const snapshot_text = try gpa.alloc(u8, text_len);
    var snapshot_owned = true;
    errdefer {
        if (snapshot_owned) gpa.free(snapshot_text);
    }
    if (text_len > 0) {
        const read = try file.readPositionalAll(io, snapshot_text, after_header);
        if (read != text_len) return error.InvalidJournal;
    }
    var crc = std.hash.Crc32.init();
    crc.update(header[0..24]);
    crc.update(original);
    crc.update(snapshot_text);
    if (crc.final() != checksum) return error.InvalidJournal;
    if (!std.unicode.utf8ValidateSlice(snapshot_text)) return error.InvalidJournal;

    if (base_size == file_size) {
        snapshot_owned = false;
        return .{ .text = snapshot_text, .original = original, .truncated = false };
    }

    var doc = try Document.init(snapshot_text, gpa);
    defer doc.deinit();
    gpa.free(snapshot_text);
    snapshot_owned = false;

    var truncated = false;
    var offset = base_size;
    while (offset < file_size) {
        const remaining = file_size - offset;
        if (remaining < @as(u64, batch_header_size)) {
            truncated = true;
            break;
        }
        var batch_header: [batch_header_size]u8 = undefined;
        const read_header = try file.readPositionalAll(io, &batch_header, offset);
        if (read_header != batch_header_size) {
            truncated = true;
            break;
        }
        if (!std.mem.eql(u8, batch_header[0..4], &batch_magic)) {
            truncated = true;
            break;
        }
        const payload_len_u32 = getU32(batch_header[4..8]);
        const payload_len: usize = @intCast(payload_len_u32);
        if (payload_len == 0 or payload_len > max_pending_bytes) {
            truncated = true;
            break;
        }
        const payload_start = offset + @as(u64, batch_header_size);
        if (@as(u64, @intCast(payload_len)) > file_size - payload_start) {
            truncated = true;
            break;
        }
        const applied = blk: {
            const payload = try gpa.alloc(u8, payload_len);
            defer gpa.free(payload);
            const read_payload = try file.readPositionalAll(io, payload, payload_start);
            if (read_payload != payload_len) break :blk false;
            if (std.hash.Crc32.hash(payload) != getU32(batch_header[8..12])) break :blk false;
            try applyBatch(&doc, payload);
            break :blk true;
        };
        if (!applied) {
            truncated = true;
            break;
        }
        offset = payload_start + @as(u64, @intCast(payload_len));
    }

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    return .{ .text = text, .original = original, .truncated = truncated };
}

fn writeSnapshot(self: *Journal, gpa: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, doc: *const Document, original: []const u8) !void {
    if (original.len > max_original_bytes) return error.OriginalPathTooLong;
    const text_len = doc.len();
    const overhead = std.math.add(u64, @as(u64, snapshot_header_size), @as(u64, @intCast(original.len))) catch return error.FileTooLarge;
    const snapshot_size = std.math.add(u64, overhead, @as(u64, @intCast(text_len))) catch return error.FileTooLarge;
    try self.original.ensureTotalCapacity(gpa, original.len);

    // A previously installed checkpoint can be replaced atomically, but
    // only while the path still names that regular file. A missing owned
    // checkpoint may be recreated with a non-clobbering link; anything else
    // at the name is not ours. A normal POSIX window remains between this
    // check and the rename.
    var replace = false;
    if (self.inode) |owned| {
        const existing = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing) |stat| {
            if (stat.kind != .file or stat.inode != owned) return error.CheckpointReplaced;
            replace = true;
        }
    }

    var header: [snapshot_header_size]u8 = undefined;
    @memcpy(header[0..8], &snapshot_magic);
    putU32(header[8..12], format_version);
    putU32(header[12..16], @intCast(original.len));
    putU64(header[16..24], @intCast(text_len));
    var crc = std.hash.Crc32.init();
    crc.update(header[0..24]);
    crc.update(original);
    putU32(header[24..28], 0);

    var atomic = try dir.createFileAtomic(io, name, .{ .permissions = checkpointPermissions(), .replace = replace });
    defer atomic.deinit(io);
    try atomic.file.setPermissions(io, checkpointPermissions());
    var buffer: [16 * 1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    writer.interface.writeAll(&header) catch return writer.err orelse error.WriteFailed;
    writer.interface.writeAll(original) catch return writer.err orelse error.WriteFailed;
    var offset: usize = 0;
    while (offset < text_len) {
        const chunk = doc.rope.chunkAt(offset);
        crc.update(chunk);
        writer.interface.writeAll(chunk) catch return writer.err orelse error.WriteFailed;
        offset += chunk.len;
    }
    try writer.flush();
    putU32(header[24..28], crc.final());
    try atomic.file.writePositionalAll(io, header[24..28], 24);
    const installed_inode = (try atomic.file.stat(io)).inode;
    if (replace) {
        // Writing a large snapshot may have taken a while. Check again
        // immediately before installing it.
        const current = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (current.kind != .file or current.inode != self.inode.?) return error.CheckpointReplaced;
        try atomic.replace(io);
    } else {
        atomic.link(io) catch |err| switch (err) {
            error.PathAlreadyExists => return error.CheckpointReplaced,
            else => |e| return e,
        };
    }

    self.inode = installed_inode;
    self.snapshot_size = snapshot_size;
    self.disk_size = snapshot_size;
    self.initialized = true;
    self.needs_snapshot = false;
    self.delta.clearRetainingCapacity();
    self.original.clearRetainingCapacity();
    self.original.appendSliceAssumeCapacity(original);
}

fn appendBatch(self: *Journal, io: std.Io, dir: std.Io.Dir, name: []const u8, payload: []const u8) !bool {
    const owned = self.inode orelse return error.CheckpointReplaced;
    const path_stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (path_stat.kind != .file or path_stat.inode != owned) return error.CheckpointReplaced;
    if (path_stat.size != self.disk_size) return false;

    const file = dir.openFile(io, name, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.IsDir, error.SymLinkLoop => return error.CheckpointReplaced,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.inode != owned) return error.CheckpointReplaced;
    if (stat.size != self.disk_size) return false;

    var header: [batch_header_size]u8 = undefined;
    @memcpy(header[0..4], &batch_magic);
    putU32(header[4..8], @intCast(payload.len));
    putU32(header[8..12], std.hash.Crc32.hash(payload));
    try file.writePositionalAll(io, &header, self.disk_size);
    try file.writePositionalAll(io, payload, self.disk_size + @as(u64, batch_header_size));
    self.disk_size += @as(u64, batch_header_size) + @as(u64, @intCast(payload.len));
    return true;
}

/// The framing and checksum have already been checked. Invalid edit
/// semantics indicate a bad journal, not a torn write. Fail the restore
/// rather than offering a document with only part of a batch applied.
fn applyBatch(doc: *Document, payload: []const u8) !void {
    var rest = payload;
    while (rest.len > 0) {
        if (rest.len < record_header_size) return error.InvalidJournal;
        const start = std.math.cast(usize, getU64(rest[0..8])) orelse return error.InvalidJournal;
        const removed = std.math.cast(usize, getU64(rest[8..16])) orelse return error.InvalidJournal;
        const len = std.math.cast(usize, getU64(rest[16..24])) orelse return error.InvalidJournal;
        rest = rest[record_header_size..];
        if (len > rest.len or start > doc.len() or removed > doc.len() - start) return error.InvalidJournal;
        _ = doc.replace(.{ .start = start, .end = start + removed }, rest[0..len]) catch |err| switch (err) {
            error.InvalidRange, error.InvalidUtf8 => return error.InvalidJournal,
            else => |e| return e,
        };
        rest = rest[len..];
    }
}

fn checkpointPermissions() std.Io.File.Permissions {
    return if (@hasDecl(std.Io.File.Permissions, "fromMode"))
        std.Io.File.Permissions.fromMode(0o600)
    else
        .default_file;
}

fn putU32(out: []u8, value: u32) void {
    std.mem.writeInt(u32, out[0..4], value, .little);
}

fn putU64(out: []u8, value: u64) void {
    std.mem.writeInt(u64, out[0..8], value, .little);
}

fn getU32(src: []const u8) u32 {
    return std.mem.readInt(u32, src[0..4], .little);
}

fn getU64(src: []const u8) u64 {
    return std.mem.readInt(u64, src[0..8], .little);
}

fn expectRecovered(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    expected_text: []const u8,
    expected_original: []const u8,
    expected_truncated: bool,
) !void {
    const recovered = try restore(gpa, io, dir, name);
    defer recovered.deinit(gpa);
    try std.testing.expectEqualStrings(expected_text, recovered.text);
    try std.testing.expectEqualStrings(expected_original, recovered.original);
    try std.testing.expectEqual(expected_truncated, recovered.truncated);
}

const TestFiles = struct {
    io: std.Io,
    dir: std.Io.Dir,

    fn size(self: TestFiles, name: []const u8) !u64 {
        return (try self.dir.statFile(self.io, name, .{})).size;
    }

    fn truncate(self: TestFiles, name: []const u8, new_len: u64) !void {
        const file = try self.dir.openFile(self.io, name, .{ .mode = .read_write });
        defer file.close(self.io);
        try file.setLength(self.io, new_len);
    }

    fn writeAt(self: TestFiles, name: []const u8, offset: u64, bytes: []const u8) !void {
        const file = try self.dir.openFile(self.io, name, .{ .mode = .read_write });
        defer file.close(self.io);
        try file.writePositionalAll(self.io, bytes, offset);
    }

    fn replace(self: TestFiles, name: []const u8, bytes: []const u8) !void {
        try self.dir.writeFile(self.io, .{ .sub_path = "replacement", .data = bytes });
        try self.dir.rename("replacement", self.dir, name, self.io);
    }
};

test "snapshot restores text without adding a line break and keeps the original path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var doc = try Document.init("one\ntwo", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try std.testing.expect(journal.pending());
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/original.txt");
    try std.testing.expect(!journal.pending());

    try expectRecovered(gpa, io, tmp.dir, "journal", "one\ntwo", "/tmp/original.txt", false);
    if (builtin.os.tag != .windows) {
        const stat = try tmp.dir.statFile(io, "journal", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    // A changed original path is recorded by a fresh snapshot.
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/renamed.txt");
    try expectRecovered(gpa, io, tmp.dir, "journal", "one\ntwo", "/tmp/renamed.txt", false);

    // A scratch buffer has no original path.
    var scratch = try Document.init("", gpa);
    defer scratch.deinit();
    try journal.flush(gpa, io, tmp.dir, "empty", &scratch, "");
    try expectRecovered(gpa, io, tmp.dir, "empty", "", "", false);
}

test "records multiple edits, deletes, undo and redo in order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var doc = try Document.init("hello world", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/a.txt");

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = 6, .end = 11 }, "zig");
    journal.record(gpa, &tx);
    try std.testing.expect(journal.pending());
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = 5, .end = 6 }, "");
    journal.record(gpa, &tx);
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = 0, .end = 0 }, "> ");
    journal.record(gpa, &tx);
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, " é");
    journal.record(gpa, &tx);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/a.txt");
    try std.testing.expect(!journal.pending());
    try expectRecovered(gpa, io, tmp.dir, "journal", "> hellozig é", "/tmp/a.txt", false);

    // One undo step with several edits, then undo and redo it.
    var step: Transaction = .{};
    defer step.deinit(gpa);
    try step.replace(gpa, &doc, .{ .start = 0, .end = 1 }, ">>");
    try step.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, "!");
    journal.record(gpa, &step);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/a.txt");
    try expectRecovered(gpa, io, tmp.dir, "journal", ">> hellozig é!", "/tmp/a.txt", false);

    var inverse: Transaction = .{};
    defer inverse.deinit(gpa);
    try step.undo(gpa, &doc, &inverse);
    journal.record(gpa, &inverse);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/a.txt");
    try expectRecovered(gpa, io, tmp.dir, "journal", "> hellozig é", "/tmp/a.txt", false);

    inverse.clear();
    try step.redo(gpa, &doc, &inverse);
    journal.record(gpa, &inverse);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/a.txt");
    try expectRecovered(gpa, io, tmp.dir, "journal", ">> hellozig é!", "/tmp/a.txt", false);
}

test "huge edits drop pending deltas and force a snapshot" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var doc = try Document.init("tiny", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "");

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = 0, .end = 0 }, "small ");
    journal.record(gpa, &tx);
    try std.testing.expect(journal.delta.items.len > 0);

    const big = try gpa.alloc(u8, max_pending_bytes + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, big);
    journal.record(gpa, &tx);
    try std.testing.expect(journal.needs_snapshot);
    try std.testing.expectEqual(@as(usize, 0), journal.delta.items.len);
    try std.testing.expect(journal.pending());

    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "");
    try std.testing.expect(!journal.pending());
    const recovered = try restore(gpa, io, tmp.dir, "journal");
    defer recovered.deinit(gpa);
    try std.testing.expect(!recovered.truncated);
    try std.testing.expectEqual(doc.len(), recovered.text.len);
    try std.testing.expectEqualStrings("small tiny", recovered.text[0..10]);
    try std.testing.expectEqualSlices(u8, big, recovered.text[10..]);
}

test "torn, corrupt and trailing junk batches stop at the last complete batch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files: TestFiles = .{ .io = io, .dir = tmp.dir };

    var doc = try Document.init("base", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/orig");

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, " one");
    journal.record(gpa, &tx);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/orig");
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, " two");
    journal.record(gpa, &tx);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/orig");
    try expectRecovered(gpa, io, tmp.dir, "journal", "base one two", "/tmp/orig", false);

    const full_size = try files.size("journal");
    var last_byte: [1]u8 = undefined;
    {
        const file = try tmp.dir.openFile(io, "journal", .{ .mode = .read_only });
        defer file.close(io);
        try std.testing.expectEqual(@as(usize, 1), try file.readPositionalAll(io, &last_byte, full_size - 1));
    }
    // Drop the last byte of the second batch: it is incomplete and ignored.
    try files.truncate("journal", full_size - 1);
    try expectRecovered(gpa, io, tmp.dir, "journal", "base one", "/tmp/orig", true);

    // A checksum-broken complete second batch is also ignored.
    try files.truncate("journal", full_size);
    try files.writeAt("journal", full_size - 1, &[_]u8{0xff});
    try expectRecovered(gpa, io, tmp.dir, "journal", "base one", "/tmp/orig", true);

    // Trailing garbage after a valid batch is ignored.
    try files.writeAt("journal", full_size - 1, &last_byte);
    try files.writeAt("journal", full_size, "Z");
    try expectRecovered(gpa, io, tmp.dir, "journal", "base one two", "/tmp/orig", true);
}

test "restore refuses a checksummed edit inside a UTF-8 scalar" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc = try Document.init("é", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "");
    var record: [record_header_size + 1]u8 = @splat(0);
    putU64(record[0..8], 1);
    putU64(record[16..24], 1);
    record[record_header_size] = 'x';
    try std.testing.expect(try appendBatch(&journal, io, tmp.dir, "journal", &record));
    try std.testing.expectError(error.InvalidJournal, restore(gpa, io, tmp.dir, "journal"));
}

test "restore rejects an invalid or truncated snapshot without trusting lengths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files: TestFiles = .{ .io = io, .dir = tmp.dir };

    var header: [snapshot_header_size]u8 = undefined;
    @memcpy(header[0..8], &snapshot_magic);
    putU32(header[8..12], format_version);
    putU32(header[12..16], 0);
    putU64(header[16..24], std.math.maxInt(u64));
    putU32(header[24..28], 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "huge", .data = &header });
    try std.testing.expectError(error.InvalidJournal, restore(gpa, io, tmp.dir, "huge"));

    putU64(header[16..24], 1);
    const bad_byte = [_]u8{0xff};
    var crc = std.hash.Crc32.init();
    crc.update(header[0..24]);
    crc.update(&bad_byte);
    putU32(header[24..28], crc.final());
    var raw: [snapshot_header_size + 1]u8 = undefined;
    @memcpy(raw[0..snapshot_header_size], &header);
    raw[snapshot_header_size] = 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = "badutf8", .data = &raw });
    try std.testing.expectError(error.InvalidJournal, restore(gpa, io, tmp.dir, "badutf8"));

    var doc = try Document.init("whole", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "trunc", &doc, "");
    // Preserve total length but move a byte of text into the path.
    var sizes: [12]u8 = undefined;
    putU32(sizes[0..4], 1);
    putU64(sizes[4..12], 4);
    try files.writeAt("trunc", 12, &sizes);
    try std.testing.expectError(error.InvalidJournal, restore(gpa, io, tmp.dir, "trunc"));
    try files.truncate("trunc", 10);
    try std.testing.expectError(error.InvalidJournal, restore(gpa, io, tmp.dir, "trunc"));
    try files.truncate("trunc", 0);
    try std.testing.expectError(error.InvalidJournal, restore(gpa, io, tmp.dir, "trunc"));
    try std.testing.expectError(error.FileNotFound, restore(gpa, io, tmp.dir, "missing"));
}

test "first checkpoint write refuses to clobber an existing name and retries once removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "journal", .data = "stranger" });
    var doc = try Document.init("owned", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);

    try std.testing.expect(journal.inode == null);
    try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/first.txt"));
    try std.testing.expect(journal.pending());
    try std.testing.expect(journal.inode == null);
    try std.testing.expect(!journal.initialized);
    const untouched = try tmp.dir.readFileAlloc(io, "journal", gpa, .unlimited);
    defer gpa.free(untouched);
    try std.testing.expectEqualStrings("stranger", untouched);

    try tmp.dir.deleteFile(io, "journal");
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/first.txt");
    try std.testing.expect(!journal.pending());
    const stat = try tmp.dir.statFile(io, "journal", .{ .follow_symlinks = false });
    try std.testing.expectEqual(stat.inode, journal.inode.?);
    try expectRecovered(gpa, io, tmp.dir, "journal", "owned", "/tmp/first.txt", false);
}

test "same-size replacement fails append and keeps pending edits for retry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files: TestFiles = .{ .io = io, .dir = tmp.dir };

    var doc = try Document.init("base", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/retry.txt");
    const first_inode = journal.inode.?;

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, " more");
    journal.record(gpa, &tx);
    const delta_len = journal.delta.items.len;
    try std.testing.expect(delta_len > 0);

    const checkpoint_size = (try tmp.dir.statFile(io, "journal", .{ .follow_symlinks = false })).size;
    const replacement = try gpa.alloc(u8, @intCast(checkpoint_size));
    defer gpa.free(replacement);
    @memset(replacement, 'x');
    try files.replace("journal", replacement);

    try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/retry.txt"));
    try std.testing.expect(journal.pending());
    try std.testing.expectEqual(delta_len, journal.delta.items.len);
    try std.testing.expectEqual(first_inode, journal.inode.?);
    const conflict = try tmp.dir.readFileAlloc(io, "journal", gpa, .unlimited);
    defer gpa.free(conflict);
    try std.testing.expectEqualSlices(u8, replacement, conflict);

    // Removing the replacement lets the pending edit be retried and the
    // missing owned checkpoint recreated.
    try tmp.dir.deleteFile(io, "journal");
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/retry.txt");
    try std.testing.expect(!journal.pending());
    const recreated = try tmp.dir.statFile(io, "journal", .{ .follow_symlinks = false });
    try std.testing.expectEqual(recreated.inode, journal.inode.?);
    try expectRecovered(gpa, io, tmp.dir, "journal", "base more", "/tmp/retry.txt", false);

    // A missing owned checkpoint with pending edits is recreated safely too.
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, "!");
    journal.record(gpa, &tx);
    try tmp.dir.deleteFile(io, "journal");
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/retry.txt");
    try std.testing.expect(!journal.pending());
    try expectRecovered(gpa, io, tmp.dir, "journal", "base more!", "/tmp/retry.txt", false);
}

test "checkpoint writes refuse symlinks and directories without following them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "safe" });
    var doc = try Document.init("base", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);

    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "target", "journal", .{});
        try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, ""));
        try std.testing.expect(journal.pending());
        try std.testing.expect(journal.inode == null);
        const target = try tmp.dir.readFileAlloc(io, "target", gpa, .unlimited);
        defer gpa.free(target);
        try std.testing.expectEqualStrings("safe", target);
        try tmp.dir.deleteFile(io, "journal");
    }

    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "");
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, "!");
    journal.record(gpa, &tx);
    try tmp.dir.deleteFile(io, "journal");
    try tmp.dir.createDir(io, "journal", .default_dir);
    try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, ""));
    try std.testing.expect(journal.pending());
    try tmp.dir.deleteDir(io, "journal");
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "");
    try expectRecovered(gpa, io, tmp.dir, "journal", "base!", "", false);

    if (builtin.os.tag != .windows) {
        tx.clear();
        try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, "?");
        journal.record(gpa, &tx);
        try tmp.dir.deleteFile(io, "journal");
        try tmp.dir.symLink(io, "target", "journal", .{});
        try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, ""));
        try std.testing.expect(journal.pending());
        const target = try tmp.dir.readFileAlloc(io, "target", gpa, .unlimited);
        defer gpa.free(target);
        try std.testing.expectEqualStrings("safe", target);
        try tmp.dir.deleteFile(io, "journal");
        try journal.flush(gpa, io, tmp.dir, "journal", &doc, "");
        try expectRecovered(gpa, io, tmp.dir, "journal", "base!?", "", false);
    }
}

test "fallback snapshot refuses a replaced checkpoint and retries once removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files: TestFiles = .{ .io = io, .dir = tmp.dir };

    var doc = try Document.init("tiny", gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/fallback.txt");
    const first_inode = journal.inode.?;

    const big = try gpa.alloc(u8, max_pending_bytes + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = doc.len(), .end = doc.len() }, big);
    journal.record(gpa, &tx);
    try std.testing.expect(journal.needs_snapshot);
    try std.testing.expectEqual(@as(usize, 0), journal.delta.items.len);

    try files.replace("journal", "replaced");
    try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/fallback.txt"));
    try std.testing.expect(journal.pending());
    try std.testing.expect(journal.needs_snapshot);
    try std.testing.expectEqual(first_inode, journal.inode.?);
    const conflict = try tmp.dir.readFileAlloc(io, "journal", gpa, .unlimited);
    defer gpa.free(conflict);
    try std.testing.expectEqualStrings("replaced", conflict);

    try tmp.dir.deleteFile(io, "journal");
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/fallback.txt");
    try std.testing.expect(!journal.pending());
    try std.testing.expect(!journal.needs_snapshot);
    const stat = try tmp.dir.statFile(io, "journal", .{ .follow_symlinks = false });
    try std.testing.expectEqual(stat.inode, journal.inode.?);
    const recovered = try restore(gpa, io, tmp.dir, "journal");
    defer recovered.deinit(gpa);
    try std.testing.expect(!recovered.truncated);
    try std.testing.expectEqualStrings("/tmp/fallback.txt", recovered.original);
    try std.testing.expectEqual(doc.len(), recovered.text.len);
    try std.testing.expectEqualStrings("tiny", recovered.text[0..4]);
    try std.testing.expectEqualSlices(u8, big, recovered.text[4..]);
}

test "compaction refuses a replaced checkpoint and retries once removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files: TestFiles = .{ .io = io, .dir = tmp.dir };

    const region_len: usize = 16 * 1024;
    const initial = try gpa.alloc(u8, region_len);
    defer gpa.free(initial);
    @memset(initial, 'a');
    var doc = try Document.init(initial, gpa);
    defer doc.deinit();
    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/compact.txt");
    const first_inode = journal.inode.?;
    const initial_size = try files.size("journal");

    const replacement = try gpa.alloc(u8, region_len);
    defer gpa.free(replacement);
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    for (0..4) |round| {
        @memset(replacement, @as(u8, 'a') + @as(u8, @intCast(round + 1)));
        for (0..16) |_| {
            tx.clear();
            try tx.replace(gpa, &doc, .{ .start = 0, .end = region_len }, replacement);
            journal.record(gpa, &tx);
        }
        if (round == 3) {
            const conflict = try gpa.alloc(u8, @intCast(initial_size));
            defer gpa.free(conflict);
            @memset(conflict, 'z');
            try files.replace("journal", conflict);
            try std.testing.expect(journal.delta.items.len > 0);
            try std.testing.expectError(error.CheckpointReplaced, journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/compact.txt"));
            try std.testing.expect(journal.pending());
            try std.testing.expect(journal.delta.items.len > 0);
            try std.testing.expectEqual(first_inode, journal.inode.?);
            const kept = try tmp.dir.readFileAlloc(io, "journal", gpa, .unlimited);
            defer gpa.free(kept);
            try std.testing.expectEqualSlices(u8, conflict, kept);
            try tmp.dir.deleteFile(io, "journal");
        }
        try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/compact.txt");
    }

    const compacted = try tmp.dir.statFile(io, "journal", .{ .follow_symlinks = false });
    try std.testing.expect(compacted.size < 64 * 1024);
    try std.testing.expectEqual(compacted.inode, journal.inode.?);
    const expected = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(expected);
    try expectRecovered(gpa, io, tmp.dir, "journal", expected, "/tmp/compact.txt", false);

    // Appending keeps the inode installed by the compacting snapshot.
    @memset(replacement, 'z');
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = 0, .end = 16 }, replacement[0..16]);
    journal.record(gpa, &tx);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/compact.txt");
    const appended = try tmp.dir.statFile(io, "journal", .{ .follow_symlinks = false });
    try std.testing.expect(appended.size > compacted.size);
    try std.testing.expectEqual(compacted.inode, journal.inode.?);
    const after = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(after);
    try expectRecovered(gpa, io, tmp.dir, "journal", after, "/tmp/compact.txt", false);
}

test "compaction atomically rewrites the checkpoint and restore continues" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files: TestFiles = .{ .io = io, .dir = tmp.dir };

    const region_len: usize = 16 * 1024;
    const initial = try gpa.alloc(u8, region_len);
    defer gpa.free(initial);
    @memset(initial, 'a');
    var doc = try Document.init(initial, gpa);
    defer doc.deinit();

    var journal: Journal = .{};
    defer journal.reset(gpa);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/large.txt");

    const replacement = try gpa.alloc(u8, region_len);
    defer gpa.free(replacement);
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    for (0..4) |round| {
        @memset(replacement, @as(u8, 'a') + @as(u8, @intCast(round + 1)));
        for (0..16) |_| {
            tx.clear();
            try tx.replace(gpa, &doc, .{ .start = 0, .end = region_len }, replacement);
            journal.record(gpa, &tx);
        }
        try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/large.txt");
    }
    // The last flush compacted instead of growing past the snapshot plus a
    // max(1MiB, document) allowance.
    const compacted_size = try files.size("journal");
    try std.testing.expect(compacted_size < 64 * 1024);
    const expected = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(expected);
    try expectRecovered(gpa, io, tmp.dir, "journal", expected, "/tmp/large.txt", false);

    // Appending works again after compaction.
    @memset(replacement, 'z');
    tx.clear();
    try tx.replace(gpa, &doc, .{ .start = 0, .end = 16 }, replacement[0..16]);
    journal.record(gpa, &tx);
    try journal.flush(gpa, io, tmp.dir, "journal", &doc, "/tmp/large.txt");
    try std.testing.expect(try files.size("journal") > compacted_size);
    const after = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(after);
    try expectRecovered(gpa, io, tmp.dir, "journal", after, "/tmp/large.txt", false);
}
