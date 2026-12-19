const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const Change = document.Change;
const Highlight = @import("highlight.zig").Highlight;
const Grammar = @import("syntax.zig").Grammar;
const Syntax = @import("syntax.zig").Syntax;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const search = @import("search.zig");
const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const history = @import("history.zig");
const Transaction = history.Transaction;
const History = history.History;
const Snapshot = history.Snapshot;
const file = @import("file.zig");
const diff = @import("diff.zig");
const Rope = @import("rope.zig").Rope;
const width = @import("width.zig");
const layout = @import("layout.zig");

/// The most line changes `reload` replaces separately; above it, one span
/// from the first to the last change is replaced.
const reload_diff_limit = 10_000;

/// Tree-sitter's offset limit.
const tree_sitter_limit: usize = std.math.maxInt(u32);

/// The longest document a counted paste or replace may produce, in any
/// buffer. Checked before the repeated text is built.
pub const repeat_limit = tree_sitter_limit;

/// One selection set in a `Buffer`. Ids are never reused.
pub const SelectionSetId = enum(u32) { _ };

/// One independently tracked position in a buffer. Ids are never reused.
pub const AnchorId = enum(u32) { _ };

/// The inode, size and modification time of the file fie last read or
/// wrote, which `save` compares to notice a change.
pub const Fingerprint = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,

    pub fn eql(self: Fingerprint, other: Fingerprint) bool {
        return self.inode == other.inode and
            self.size == other.size and
            self.mtime.nanoseconds == other.mtime.nanoseconds;
    }

    fn fromStat(stat: std.Io.File.Stat) Fingerprint {
        return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime };
    }

    /// The file at `path`, following symlinks; null when it is missing.
    /// Fails with `NotRegularFile` when it exists but is not a regular file.
    fn read(dir: std.Io.Dir, io: std.Io, path: []const u8) !?Fingerprint {
        const stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        if (stat.kind != .file) return error.NotRegularFile;
        return fromStat(stat);
    }
};

fn sameFingerprint(a: ?Fingerprint, b: ?Fingerprint) bool {
    if (a) |one| return if (b) |two| one.eql(two) else false;
    return b == null;
}

/// The inode of the directory holding `path`, following symlinks; null when
/// that directory is missing.
fn parentInode(dir: std.Io.Dir, io: std.Io, path: []const u8) !?std.Io.File.INode {
    const parent = std.fs.path.dirname(path) orelse ".";
    const stat = dir.statFile(io, parent, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
    if (stat.kind != .directory) return null;
    return stat.inode;
}

fn sameParent(a: ?std.Io.File.INode, b: ?std.Io.File.INode) bool {
    if (a) |one| return if (b) |two| one == two else false;
    return b == null;
}

/// A selection set and whether its edits join one undo step.
const SelectionSet = struct {
    selections: Selections,
    /// Non-null while a step is open.
    step: ?Step = null,

    const Step = struct {
        /// The history entry the step's edits go into; null until the next
        /// edit makes one, which happens after anything split the step.
        entry: ?usize = null,
    };
};

/// A document and everything that follows its edits: its syntax tree, when
/// it has a language, one selection set per view or agent, and any tracked
/// anchors. Change its text only through `edit`, `erase`, `undo` and `redo`.
pub const Buffer = struct {
    gpa: Allocator,
    /// Read it freely; change it only through `edit`, `undo` and `redo`.
    document: Document,
    /// Null when the buffer has no language.
    syntax: ?Syntax,
    selection_sets: std.array_hash_map.Auto(SelectionSetId, SelectionSet),
    next_id: u32,
    anchors: std.array_hash_map.Auto(AnchorId, ByteOffset) = .empty,
    next_anchor_id: u32 = 0,
    /// The edits being made, kept between edits for their capacity.
    tx: Transaction,
    history: History,
    /// Dormant until the first recovery snapshot. Records applied edits,
    /// including replay, before their transaction is reused or moved.
    journal: @import("journal.zig").Journal = .{},
    /// Editor-owned scheduling flag, shared by all its buffers. No scan
    /// of other buffers is needed on a keystroke or focus change.
    recovery_due: ?*RecoveryDue = null,
    /// Where `save` writes; null for a buffer made without a file.
    location: ?Location,
    /// The line ending of the file, which `save` writes back.
    line_ending: file.LineEnding,
    /// The columns a tab runs to multiples of, at least 1; moves up and down
    /// measure columns with it.
    tab_width: u8 = width.default_tab_width,

    pub const Location = struct {
        /// Borrowed; it must stay open while the buffer can save.
        dir: std.Io.Dir,
        path: []u8,
        /// The absolute path `file.identify` returns for `path` when the file
        /// is opened or named; `save` refuses to write if it changes.
        identity: []u8,
        /// What fie last read from or wrote to the file; null when the path
        /// was missing at open.
        disk: ?Fingerprint,
        /// The inode of the directory holding `path` when the location was
        /// recorded; null when that directory was missing. Only compared
        /// when the file is missing, so sibling changes don't matter.
        parent: ?std.Io.File.INode,

        pub fn deinit(self: Location, gpa: Allocator) void {
            gpa.free(self.path);
            gpa.free(self.identity);
        }
    };

    pub const SaveMode = enum { check, overwrite };
    pub const RecoveryDue = enum { idle, changed, cleanup };

    /// Hold `text`, which must be valid UTF-8, with no selection sets and no
    /// file. `grammar`, when given, must outlive the buffer.
    pub fn init(gpa: Allocator, text: []const u8, grammar: ?*const Grammar) !Buffer {
        var doc = try Document.init(text, gpa);
        errdefer doc.deinit();
        return .{
            .gpa = gpa,
            .document = doc,
            .syntax = if (grammar) |language| try Syntax.init(language, &doc) else null,
            .selection_sets = .empty,
            .next_id = 0,
            .tx = .{},
            .history = .{},
            .location = null,
            .line_ending = .lf,
        };
    }

    /// Read `path` in `dir` as the buffer's file; `dir` must stay open while
    /// the buffer can save. `identity` is the `file.identify` result the
    /// buffer keeps to refuse a redirected save. A missing file gives an
    /// empty buffer that `save` creates. The path must lead to a regular file
    /// (following symlinks), or opening fails with `NotRegularFile`. The file
    /// must be valid UTF-8. A file whose every LF follows a CR is held with LF
    /// only and saved with CRLF again. The file is opened once and its
    /// fingerprint recorded for `save`'s check.
    pub fn open(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, identity: []const u8, grammar: ?*const Grammar) !Buffer {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        const owned_identity = try gpa.dupe(u8, identity);
        errdefer gpa.free(owned_identity);
        var disk: ?Fingerprint = null;
        const bytes = blk: {
            const opened = file.openRegular(io, dir, path) catch |err| switch (err) {
                error.FileNotFound => break :blk try gpa.alloc(u8, 0),
                else => |e| return e,
            };
            defer opened.file.close(io);
            disk = Fingerprint.fromStat(opened.stat);
            var reader = opened.file.reader(io, &.{});
            break :blk reader.interface.allocRemaining(gpa, .unlimited) catch |err| switch (err) {
                error.ReadFailed => return reader.err.?,
                error.OutOfMemory, error.StreamTooLong => |e| return e,
            };
        };
        defer gpa.free(bytes);
        const parent = try parentInode(dir, io, path);
        const ending = file.detect(bytes);
        var buffer = try init(gpa, if (ending == .crlf) file.stripCr(bytes) else bytes, grammar);
        buffer.location = .{ .dir = dir, .path = owned, .identity = owned_identity, .disk = disk, .parent = parent };
        buffer.line_ending = ending;
        return buffer;
    }

    /// Write the text to the buffer's file, with every
    /// LF in the file's line ending. As in Helix, non-empty text that
    /// doesn't end with LF first gets one, as an edit that every selection
    /// set and the syntax tree follow. Fails with `PathRedirected` in
    /// either mode when the path now resolves to a file other than the
    /// buffer's identity, as with a retargeted symlink; a window remains
    /// between this check and installing the file. A missing file also fails
    /// when its parent directory was replaced at the same path. In either
    /// mode, fails with `NotRegularFile`
    /// before any change when the path leads to something other than a
    /// regular file. In `.check` mode, fails with `FileChanged` before any change
    /// when the file's inode, size or modification time differs from what
    /// fie last read or wrote; `.overwrite` skips that check. When the path
    /// was missing, the file is installed without replacement, so one
    /// created meanwhile also fails with `FileChanged` (after any final LF
    /// was added); replacing an existing file leaves an unavoidable window
    /// between the check and the rename. The text goes to a temporary file
    /// that then replaces the file and keeps its permissions; through a
    /// symlink, the link's target is replaced. If anything fails, the file
    /// is as it was and the buffer stays dirty.
    pub fn save(self: *Buffer, io: std.Io, mode: SaveMode) !void {
        const location = try self.checkedLocation(io);
        const current = try Fingerprint.read(location.dir, io, location.path);
        if (mode == .check and !sameFingerprint(current, location.disk)) return error.FileChanged;
        const parent = try parentInode(location.dir, io, location.path);
        // A checked save of a path that was missing must not replace a file
        // created there since.
        const create = mode == .check and location.disk == null;
        var permissions: ?std.Io.File.Permissions = null;
        var resolved: ?[:0]u8 = null;
        defer if (resolved) |path| self.gpa.free(path);
        if (location.dir.statFile(io, location.path, .{ .follow_symlinks = false })) |stat| {
            permissions = stat.permissions;
            if (stat.kind == .sym_link) {
                resolved = try location.dir.realPathFileAlloc(io, location.path, self.gpa);
                permissions = (try location.dir.statFile(io, resolved.?, .{})).permissions;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }

        // Renaming a temporary file needs directory access, not write access
        // to the old file. Check the target before even adding a final LF.
        const target = resolved orelse location.path;
        if (permissions) |old| {
            if (old.readOnly()) return error.AccessDenied;
            try location.dir.access(io, target, .{ .write = true });
            // The replacement belongs to its creator. Never transfer a
            // set-id privilege (or sticky bit) to the new inode.
            if (@hasDecl(std.Io.File.Permissions, "toMode"))
                permissions = .fromMode(old.toMode() & 0o777);
        }
        var atomic = try location.dir.createFileAtomic(io, target, .{
            .replace = !create,
            .permissions = permissions orelse .default_file,
        });
        defer atomic.deinit(io);
        // Undo the umask for ordinary permission bits.
        if (permissions) |kept| try atomic.file.setPermissions(io, kept);

        try self.writeText(io, atomic.file);
        const disk = Fingerprint.fromStat(try atomic.file.stat(io));
        if (create) {
            atomic.link(io) catch |err| return switch (err) {
                error.PathAlreadyExists => error.FileChanged,
                else => |e| e,
            };
        } else try atomic.replace(io);
        location.disk = disk;
        location.parent = parent;
        self.markSaved();
    }

    /// Re-read the buffer's file as one undoable edit, replacing only the
    /// lines that differ or, above 10,000 changed lines, one span from the
    /// first to the last change, so positions on unchanged lines stay. Fails
    /// with `NoFileName` without a file, `PathRedirected` when the path now
    /// leads to another file, `FileNotFound` when it is gone, and
    /// `NotRegularFile` for anything but a regular file. The file must be
    /// valid UTF-8, and text that would grow a buffer with a language past
    /// 4 GiB fails with `DocumentTooLarge`. A CRLF file reloads as LF and
    /// saves as CRLF again. Refusals before the edit leave the buffer as it
    /// was. The reloaded file's fingerprint, parent directory and line
    /// ending are recorded, and the buffer is marked saved.
    pub fn reload(self: *Buffer, io: std.Io) !void {
        const location = try self.checkedLocation(io);
        const parent = try parentInode(location.dir, io, location.path);
        var disk: Fingerprint = undefined;
        const bytes = blk: {
            const opened = try file.openRegular(io, location.dir, location.path);
            defer opened.file.close(io);
            disk = Fingerprint.fromStat(opened.stat);
            var reader = opened.file.reader(io, &.{});
            break :blk reader.interface.allocRemaining(self.gpa, .unlimited) catch |err| switch (err) {
                error.ReadFailed => return reader.err.?,
                error.OutOfMemory, error.StreamTooLong => |e| return e,
            };
        };
        defer self.gpa.free(bytes);
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        const ending = file.detect(bytes);
        const text = if (ending == .crlf) file.stripCr(bytes) else bytes;
        if (self.syntax != null and text.len > tree_sitter_limit) return error.DocumentTooLarge;

        try self.replaceText(text, reload_diff_limit);
        location.disk = disk;
        location.parent = parent;
        self.line_ending = ending;
        self.markSaved();
    }

    /// Replace the buffer's text with `text` as one undo step with no author:
    /// after trimming the common prefix and suffix, replace only the lines
    /// that differ, or above `max_cost` one span from the first to the last
    /// change.
    fn replaceText(self: *Buffer, text: []const u8, max_cost: usize) !void {
        const doc = &self.document;
        const limit = @min(doc.len(), text.len);
        var prefix: usize = 0;
        while (prefix < limit) {
            const chunk = doc.rope.chunkAt(prefix);
            const span = @min(chunk.len, limit - prefix);
            const matched = std.mem.indexOfDiff(u8, chunk[0..span], text[prefix..][0..span]) orelse span;
            prefix += matched;
            if (matched < span) break;
        }
        var suffix: usize = 0;
        const suffix_limit = limit - prefix;
        while (suffix < suffix_limit) {
            const chunk = doc.rope.chunkBefore(doc.len() - suffix);
            const span = @min(chunk.len, suffix_limit - suffix);
            const old_part = chunk[chunk.len - span ..];
            const new_part = text[text.len - suffix - span .. text.len - suffix];
            var same: usize = 0;
            while (same < span and old_part[span - 1 - same] == new_part[span - 1 - same]) : (same += 1) {}
            suffix += same;
            if (same < span) break;
        }
        // Code points in a shared prefix or suffix may have one byte in
        // common, so back each off to a code-point boundary.
        while (prefix > 0 and
            ((prefix < doc.len() and isContinuation(doc.rope.byteAt(prefix))) or
                (prefix < text.len and isContinuation(text[prefix])))) prefix -= 1;
        while (suffix > 0 and
            (isContinuation(doc.rope.byteAt(doc.len() - suffix)) or
                isContinuation(text[text.len - suffix]))) suffix -= 1;

        const old_start = prefix;
        const old_end = doc.len() - suffix;
        const new_start = prefix;
        const new_end = text.len - suffix;
        if (old_start == old_end and new_start == new_end) return;
        if (try self.replaceChangedLines(text, prefix, suffix, max_cost)) return;
        try self.replaceSpan(old_start, old_end, text[new_start..new_end]);
    }

    /// Replace the lines that differ between the buffer and `text` around
    /// `prefix` and `suffix` as one edit. Returns false without editing when
    /// the line diff costs more than `max_cost`.
    fn replaceChangedLines(self: *Buffer, text: []const u8, prefix: usize, suffix: usize, max_cost: usize) !bool {
        const doc = &self.document;
        const line_prefix = lineStartBefore(&doc.rope, prefix);
        const old_end = doc.len() - suffix;
        const new_end = text.len - suffix;
        var line_suffix = suffix;
        if (!(isRopeLineStart(&doc.rope, old_end) and isLineStart(text, new_end))) {
            // Past the first shared byte of the suffix both sides have the
            // same bytes, so the first line break there starts a line in both.
            const shrink = if (firstNewline(&doc.rope, old_end, doc.len())) |at| at - old_end + 1 else suffix;
            line_suffix = suffix - shrink;
        }
        const old_end_line = doc.len() - line_suffix;
        const new_end_line = text.len - line_suffix;
        var old_lines = try indexRopeLines(self.gpa, &doc.rope, line_prefix, old_end_line);
        defer old_lines.deinit(self.gpa);
        var new_lines = try indexTextLines(self.gpa, text, line_prefix, new_end_line);
        defer new_lines.deinit(self.gpa);
        const ctx: ReloadContext = .{ .doc = doc, .text = text, .old = old_lines, .new = new_lines };
        const hunks = (try diff.lines(self.gpa, ctx, old_lines.count(), new_lines.count(), max_cost)) orelse return false;
        defer self.gpa.free(hunks);
        if (hunks.len == 0) return false;
        try self.applyHunks(hunks, old_lines.starts, new_lines.starts, text);
        return true;
    }

    /// Replace `[old_start, old_end)` with `inserted` as one edit.
    fn replaceSpan(self: *Buffer, old_start: usize, old_end: usize, inserted: []const u8) !void {
        try self.history.reserve(self.gpa);
        // Address the changed span through a selection set no view owns.
        var changed: Selections = .{ .items = .empty, .primary = 0 };
        defer changed.deinit(self.gpa);
        try changed.items.append(self.gpa, .{ .anchor = old_start, .head = old_end });
        self.tx.clear();
        const replace: TextTransform = .{
            .address = .selection,
            .text = .{ .one = inserted },
        };
        const result = replace.apply(self.gpa, &self.document, &changed, &self.tx);
        self.follow(null);
        _ = self.record(null);
        try result;
    }

    /// Replace each hunk's old byte range with its new text as one edit.
    fn applyHunks(self: *Buffer, hunks: []const diff.Hunk, old_starts: []const usize, new_starts: []const usize, text: []const u8) !void {
        var values: std.ArrayList([]const u8) = .empty;
        defer values.deinit(self.gpa);
        try values.ensureTotalCapacity(self.gpa, hunks.len);
        // Address the changed spans through a selection set no view owns.
        var changed: Selections = .{ .items = .empty, .primary = 0 };
        defer changed.deinit(self.gpa);
        try changed.items.ensureTotalCapacity(self.gpa, hunks.len);
        for (hunks) |hunk| {
            values.appendAssumeCapacity(text[new_starts[hunk.new_start]..new_starts[hunk.new_end]]);
            changed.items.appendAssumeCapacity(.{
                .anchor = old_starts[hunk.old_start],
                .head = old_starts[hunk.old_end],
            });
        }
        try self.history.reserve(self.gpa);
        self.tx.clear();
        const replace: TextTransform = .{
            .address = .selection,
            .text = .{ .each = values.items },
        };
        const result = replace.apply(self.gpa, &self.document, &changed, &self.tx);
        self.follow(null);
        _ = self.record(null);
        try result;
    }

    fn checkedLocation(self: *Buffer, io: std.Io) !*Location {
        const location = if (self.location) |*location| location else return error.NoFileName;
        const identity = try file.identify(self.gpa, io, location.dir, location.path);
        defer self.gpa.free(identity);
        if (!std.mem.eql(u8, identity, location.identity)) return error.PathRedirected;
        // A missing file's parent can be replaced at the same resolved path;
        // compare its inode, not its mtime, which sibling edits change.
        const missing = if (location.dir.statFile(io, location.path, .{})) |_| false else |err| switch (err) {
            error.FileNotFound, error.NotDir => true,
            else => |e| return e,
        };
        if (missing and !sameParent(try parentInode(location.dir, io, location.path), location.parent)) return error.PathRedirected;
        return location;
    }

    /// Whether the document and every state its undo history can replay
    /// stay within `limit` bytes.
    fn fitsLanguage(self: *const Buffer, limit: usize) bool {
        return @max(self.history.maxLength(), self.document.len()) <= limit;
    }

    /// Write the buffer to a new file without replacing anything there, and
    /// move it to that location: a scratch buffer becomes named, and a named
    /// buffer is saved-as, leaving its old file untouched. Refuses existing
    /// files, directories and symlinks, including dangling ones. With a
    /// `grammar`, fails with `DocumentTooLarge` before writing when the
    /// document or any state its undo history can replay is past
    /// Tree-sitter's 32-bit offsets. Installs the temporary file atomically
    /// only after writing it and building the new syntax, and publishes the
    /// location and grammar only after that. The buffer keeps its text,
    /// selections, anchors, undo history and line ending, and its new file's
    /// fingerprint, parent directory and identity are recorded for later
    /// `save` checks. Returns the previous location, owned by the caller, or
    /// null when the buffer was unnamed; on failure everything stays as it
    /// was, except a final LF already added to the document.
    pub fn saveAs(self: *Buffer, io: std.Io, dir: std.Io.Dir, path: []const u8, identity: []const u8, grammar: ?*const Grammar) !?Location {
        if (grammar != null and !self.fitsLanguage(tree_sitter_limit)) return error.DocumentTooLarge;
        if (dir.statFile(io, path, .{ .follow_symlinks = false })) |_| {
            return error.PathAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        const owned_identity = try self.gpa.dupe(u8, identity);
        errdefer self.gpa.free(owned_identity);
        const parent = try parentInode(dir, io, path);
        var atomic = try dir.createFileAtomic(io, path, .{});
        defer atomic.deinit(io);
        try self.writeText(io, atomic.file);
        const disk = Fingerprint.fromStat(try atomic.file.stat(io));
        // Parse the exact text written, including a possible final LF.
        var syntax = if (grammar) |language| try Syntax.init(language, &self.document) else null;
        errdefer if (syntax) |*syn| syn.deinit(self.gpa);
        // Unlike replace, link refuses even a concurrent destination creation.
        try atomic.link(io);
        if (self.syntax) |*syn| syn.deinit(self.gpa);
        self.syntax = syntax;
        const previous = self.location;
        self.location = .{ .dir = dir, .path = owned, .identity = owned_identity, .disk = disk, .parent = parent };
        self.markSaved();
        return previous;
    }

    fn writeText(self: *Buffer, io: std.Io, target: std.Io.File) !void {
        try self.addFinalLineBreak();
        var write_buffer: [16 * 1024]u8 = undefined;
        var writer = target.writer(io, &write_buffer);
        file.write(&self.document, self.line_ending, &writer.interface) catch return writer.err orelse error.WriteFailed;
        writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    }

    /// Mark the document clean after a save, reload or undo/redo to the
    /// saved state, and retire any checkpoint immediately. Clearing
    /// `initialized` forces edits made before cleanup to write a fresh
    /// snapshot instead of appending to the retired one; `inode` stays so
    /// cleanup and replacement still check ownership.
    fn markClean(self: *Buffer) void {
        self.document.markSaved();
        if (self.recovery_due) |due| due.* = .cleanup;
        self.journal.initialized = false;
    }

    fn markSaved(self: *Buffer) void {
        self.markClean();
        self.history.saved = self.history.position;
        // Growing the entry the text was saved at would make undoing back
        // to it wrong; the next edit starts a new one.
        self.splitSteps();
    }

    pub fn deinit(self: *Buffer) void {
        self.journal.reset(self.gpa);
        for (self.selection_sets.values()) |*set| set.selections.deinit(self.gpa);
        self.selection_sets.deinit(self.gpa);
        self.anchors.deinit(self.gpa);
        self.tx.deinit(self.gpa);
        self.history.deinit(self.gpa);
        if (self.syntax) |*syn| syn.deinit(self.gpa);
        if (self.location) |location| location.deinit(self.gpa);
        self.document.deinit();
        self.* = undefined;
    }

    /// Track a code-point boundary through every edit, staying before
    /// text inserted at that position. Anchors are not history snapshots.
    pub fn addAnchor(self: *Buffer, offset: ByteOffset) Allocator.Error!AnchorId {
        if (std.debug.runtime_safety) _ = self.document.nextBoundary(offset) catch unreachable;
        const id: AnchorId = @fromBackingInt(self.next_anchor_id);
        try self.anchors.putNoClobber(self.gpa, id, offset);
        self.next_anchor_id += 1;
        return id;
    }

    pub fn removeAnchor(self: *Buffer, id: AnchorId) void {
        const removed = self.anchors.swapRemove(id);
        std.debug.assert(removed);
    }

    pub fn anchor(self: *const Buffer, id: AnchorId) ByteOffset {
        return self.anchors.get(id).?;
    }

    /// Move a registered anchor to another code-point boundary.
    pub fn setAnchor(self: *Buffer, id: AnchorId, offset: ByteOffset) void {
        if (std.debug.runtime_safety) _ = self.document.nextBoundary(offset) catch unreachable;
        self.anchors.getPtr(id).?.* = offset;
    }

    /// Add a selection set holding `initial`, whose offsets must be
    /// code-point boundaries in the text.
    pub fn addSelectionSet(self: *Buffer, initial: Selection) Allocator.Error!SelectionSetId {
        const id: SelectionSetId = @fromBackingInt(@intCast(self.next_id));
        var set = try Selections.init(self.gpa, &self.document, initial);
        errdefer set.deinit(self.gpa);
        try self.selection_sets.putNoClobber(self.gpa, id, .{ .selections = set });
        self.next_id += 1;
        return id;
    }

    pub fn removeSelectionSet(self: *Buffer, id: SelectionSetId) void {
        var removed = self.selection_sets.fetchSwapRemove(id).?;
        removed.value.selections.deinit(self.gpa);
    }

    pub fn selectionSet(self: *const Buffer, id: SelectionSetId) *const Selections {
        return &self.selection_sets.getPtr(id).?.selections;
    }

    /// Exchange a prepared set for the current one without changing its id
    /// or history. Both sets must be for this document and use its allocator.
    pub fn swapSelections(self: *Buffer, id: SelectionSetId, prepared: *Selections) void {
        std.mem.swap(Selections, &self.selection_sets.getPtr(id).?.selections, prepared);
    }

    /// Add `sel` to the selection set `id` as its primary, as
    /// `Selections.add` does.
    pub fn addSelection(self: *Buffer, id: SelectionSetId, sel: Selection) Allocator.Error!void {
        try self.selection_sets.getPtr(id).?.selections.add(self.gpa, &self.document, sel);
    }

    /// Add up to `count` cursors one line below or above the primary
    /// selection in set `id`, as Helix's `C` and `Alt-C`; see
    /// `Selections.addCursors`. Text, history and other sets stay as they are.
    pub fn addCursors(self: *Buffer, id: SelectionSetId, direction: layout.Direction, count: usize) Allocator.Error!void {
        const selections = &self.selection_sets.getPtr(id).?.selections;
        try selections.addCursors(self.gpa, &self.document, self.tab_width, direction, count);
    }

    /// Edits at `id` from now on join one undo step, until `endStep`: each
    /// joins the newest history entry when that entry has the step's earlier
    /// edits and nothing was undone, redone or saved since; otherwise it
    /// starts a new entry, which later edits join. Beginning a step while
    /// one is open starts the next edit in a new entry.
    pub fn beginStep(self: *Buffer, id: SelectionSetId) void {
        self.selection_sets.getPtr(id).?.step = .{};
    }

    /// Edits at `id` from now on are an undo step each.
    pub fn endStep(self: *Buffer, id: SelectionSetId) void {
        self.selection_sets.getPtr(id).?.step = null;
    }

    /// Apply `text_transform` at the selection set `id`, as a new undo
    /// step, or as part of the open one. Its changes then go to every other
    /// selection set and to the syntax tree, also when it fails partway,
    /// and into the history, before its result is returned.
    pub fn edit(self: *Buffer, id: SelectionSetId, text_transform: TextTransform) !void {
        // Keep a document with a syntax tree within Tree-sitter's 32-bit
        // offsets, so the tree can always follow it.
        if (self.syntax != null) {
            const growth = text_transform.growthBound(self.selectionSet(id).items.items.len) orelse return error.DocumentTooLarge;
            const length = std.math.add(usize, self.document.len(), growth) catch return error.DocumentTooLarge;
            if (length > tree_sitter_limit) return error.DocumentTooLarge;
        }
        try self.applyEdit(id, text_transform);
    }

    /// Erase words or line prefixes at all insertion points as one edit.
    pub fn erase(self: *Buffer, id: SelectionSetId, deletion: transform.Erase) !void {
        try self.applyEdit(id, deletion);
    }

    fn applyEdit(self: *Buffer, id: SelectionSetId, text_transform: anytype) !void {
        const set = self.selection_sets.getPtr(id).?;
        const own = &set.selections;

        // Reserve what recording needs before editing, so no edit made can
        // be left out of the history. Text transforms never add selections,
        // so room for as many as there are now is enough for after.
        const joined: ?usize = if (set.step) |step| joined: {
            const index = step.entry orelse break :joined null;
            if (index + 1 != self.history.position) break :joined null;
            break :joined index;
        } else null;
        if (joined) |index| {
            const entry = &self.history.entries.items[index];
            std.debug.assert(entry.author.?.id == id);
            try entry.transactions.ensureUnusedCapacity(self.gpa, 1);
            try entry.author.?.after.ensureCapacity(self.gpa, own.items.items.len);

            self.tx.clear();
            const length_before = self.document.len();
            const result = text_transform.apply(self.gpa, &self.document, own, &self.tx);
            self.follow(id);
            if (self.tx.changes.items.len > 0) {
                self.history.extendEntry(index, length_before, self.document.len(), self.tx.changes.items);
                entry.transactions.appendAssumeCapacity(self.tx);
                self.tx = .{};
                entry.author.?.after.fill(own);
            }
            return result;
        }

        try self.history.reserve(self.gpa);
        var before = try Snapshot.copy(self.gpa, own);
        var after = Snapshot.reserve(self.gpa, own.items.items.len) catch |err| {
            before.deinit(self.gpa);
            return err;
        };

        self.tx.clear();
        const result = text_transform.apply(self.gpa, &self.document, own, &self.tx);
        self.follow(id);
        after.fill(own);
        if (self.record(.{ .id = id, .before = before, .after = after })) {
            if (set.step) |*step| step.entry = self.history.position - 1;
        }
        return result;
    }

    /// Apply `selection_transform` to the selection set `id` alone; the
    /// text, the history and every other set stay as they are. Only visual
    /// motions need a nonzero `text_width`.
    pub fn select(self: *Buffer, id: SelectionSetId, selection_transform: SelectionTransform, text_width: usize) void {
        selection_transform.apply(&self.document, .{
            .width = text_width,
            .tab_width = self.tab_width,
        }, &self.selection_sets.getPtr(id).?.selections);
    }

    /// Select matches in one set without editing text or recording history.
    /// Returns whether the search wrapped.
    pub fn selectMatches(self: *Buffer, id: SelectionSetId, literal: *const search.Literal, direction: search.Direction, count: usize, extend: bool) error{NoMatch}!bool {
        const set = &self.selection_sets.getPtr(id).?.selections;
        return set.selectMatches(&self.document, literal, direction, count, extend);
    }

    /// Replace `out` with the highlights in `range`, as `Syntax.highlights`
    /// gives them. A buffer without a language has none.
    pub fn highlights(self: *Buffer, range: Range, out: *std.ArrayList(Highlight)) !void {
        if (self.syntax) |*syn| return syn.highlights(self.gpa, &self.document, range, out);
        if (range.start > range.end or range.end > self.document.len()) return error.InvalidRange;
        out.clearRetainingCapacity();
    }

    /// Undo the newest entry that can be undone, whichever set made it: its
    /// author's selections go back to how they were before it, and every
    /// other set follows. With nothing to undo, nothing happens.
    pub fn undo(self: *Buffer) !void {
        if (self.history.position == 0) return;
        try self.replay(self.history.position - 1, .undo);
    }

    /// Redo the oldest entry that can be redone, whichever set made it: its
    /// author's selections go back to how they were after it, and every
    /// other set follows. With nothing to redo, nothing happens.
    pub fn redo(self: *Buffer) !void {
        if (self.history.position == self.history.entries.items.len) return;
        try self.replay(self.history.position, .redo);
    }

    fn replay(self: *Buffer, index: usize, direction: enum { undo, redo }) !void {
        self.splitSteps();
        // Reserve before editing: room to record a replay that fails
        // partway, and room to restore the author's selections.
        try self.history.reserve(self.gpa);
        const entry = &self.history.entries.items[index];
        const author = if (entry.author) |*author| author else null;
        const snapshot = if (author) |a| switch (direction) {
            .undo => &a.before,
            .redo => &a.after,
        } else null;
        const author_set = if (author) |a| self.selection_sets.getPtr(a.id) else null;
        if (author_set) |set| try set.selections.items.ensureTotalCapacity(self.gpa, snapshot.?.len);

        self.tx.clear();
        const result = switch (direction) {
            .undo => entry.undo(self.gpa, &self.document, &self.tx),
            .redo => entry.redo(self.gpa, &self.document, &self.tx),
        };
        result catch |err| {
            // What was replayed stays, as for an edit that fails partway:
            // every set follows it, and it becomes an entry of its own.
            self.follow(null);
            _ = self.record(null);
            return err;
        };
        self.follow(if (author_set != null) author.?.id else null);
        if (author_set) |set| snapshot.?.restore(&set.selections);
        switch (direction) {
            .undo => self.history.position -= 1,
            .redo => self.history.position += 1,
        }
        if (self.history.saved == self.history.position) self.markClean();
    }

    /// Make every open step's next edit start a new history entry.
    fn splitSteps(self: *Buffer) void {
        for (self.selection_sets.values()) |*set| {
            if (set.step) |*step| step.entry = null;
        }
    }

    fn addFinalLineBreak(self: *Buffer) !void {
        const doc = &self.document;
        if (doc.len() == 0 or doc.rope.byteAt(doc.len() - 1) == '\n') return;
        if (self.syntax != null and doc.len() + 1 > tree_sitter_limit) return error.DocumentTooLarge;
        try self.history.reserve(self.gpa);
        // The line break is addressed like any edit: by a cursor at the end
        // of the text, in a selection set of its own that no one else sees.
        var at_end = try Selections.init(self.gpa, doc, .point(doc.len()));
        defer at_end.deinit(self.gpa);
        self.tx.clear();
        const result = TextTransform.insert("\n").apply(self.gpa, doc, &at_end, &self.tx);
        self.follow(null);
        _ = self.record(null);
        return result;
    }

    /// All anchors and the syntax tree follow every edit. Only the author's
    /// selections are exempt: the edit placed them itself.
    fn follow(self: *Buffer, author: ?SelectionSetId) void {
        self.journal.record(self.gpa, &self.tx);
        if (self.recovery_due) |due| {
            if (due.* == .idle and self.tx.changes.items.len != 0) due.* = .changed;
        }
        for (self.anchors.values()) |*at| at.* = selection.mapAnchor(at.*, self.tx.changes.items);
        for (self.selection_sets.keys(), self.selection_sets.values()) |id, *set| {
            if (author != null and id == author.?) continue;
            set.selections.map(&self.document, self.tx.changes.items);
        }
        // Every text in the history fit when it was made, and edits keep a
        // document with a syntax tree under 4 GiB.
        if (self.syntax) |*syn| syn.edit(&self.document, self.tx.changes.items) catch unreachable;
    }

    /// Move the edits in `tx` into the history as a new entry with
    /// `author`, after `History.reserve`, and tell whether there were any.
    /// Without edits, there is nothing to record.
    fn record(self: *Buffer, author: ?history.Entry.Author) bool {
        if (self.tx.changes.items.len == 0) {
            if (author) |a| {
                var unused = a;
                unused.before.deinit(self.gpa);
                unused.after.deinit(self.gpa);
            }
            return false;
        }
        const after = self.document.len();
        var before: i128 = @intCast(after);
        for (self.tx.changes.items) |change| {
            before += @as(i128, @intCast(change.old_end - change.start)) - @as(i128, @intCast(change.new_end - change.start));
        }
        self.history.push(self.gpa, self.tx, author, @intCast(before), after);
        self.tx = .{};
        return true;
    }
};

/// A range's lines as start offsets, with `starts[count()]` the range end,
/// and one hash per line.
const LineIndex = struct {
    starts: []usize,
    hashes: []u64,

    fn deinit(self: *LineIndex, gpa: Allocator) void {
        gpa.free(self.starts);
        gpa.free(self.hashes);
        self.* = undefined;
    }

    fn count(self: *const LineIndex) usize {
        return self.hashes.len;
    }
};

/// Line equality for `diff.lines`: equal hashes and then equal bytes, read
/// from the rope in place.
const ReloadContext = struct {
    doc: *const Document,
    text: []const u8,
    old: LineIndex,
    new: LineIndex,

    pub fn eql(self: ReloadContext, old_index: usize, new_index: usize) bool {
        if (self.old.hashes[old_index] != self.new.hashes[new_index]) return false;
        const old_start = self.old.starts[old_index];
        const old_end = self.old.starts[old_index + 1];
        const new_start = self.new.starts[new_index];
        const new_end = self.new.starts[new_index + 1];
        if (old_end - old_start != new_end - new_start) return false;
        var at = old_start;
        var to = new_start;
        while (at < old_end) {
            const chunk = self.doc.rope.chunkAt(at);
            const span = @min(chunk.len, old_end - at);
            if (!std.mem.eql(u8, chunk[0..span], self.text[to .. to + span])) return false;
            at += span;
            to += span;
        }
        return true;
    }
};

fn indexRopeLines(gpa: Allocator, rope: *const Rope, start: usize, end: usize) !LineIndex {
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(gpa);
    try starts.append(gpa, start);
    var at = start;
    while (at < end) {
        const chunk = rope.chunkAt(at);
        const span = @min(chunk.len, end - at);
        var from: usize = 0;
        while (from < span) {
            const lf = std.mem.indexOfScalarPos(u8, chunk[0..span], from, '\n') orelse break;
            try starts.append(gpa, at + lf + 1);
            from = lf + 1;
        }
        at += span;
    }
    if (starts.items[starts.items.len - 1] != end) try starts.append(gpa, end);
    const count = starts.items.len - 1;
    const owned_starts = try starts.toOwnedSlice(gpa);
    errdefer gpa.free(owned_starts);
    const hashes = try gpa.alloc(u64, count);
    errdefer gpa.free(hashes);
    for (0..count) |i| hashes[i] = hashRope(rope, owned_starts[i], owned_starts[i + 1]);
    return .{ .starts = owned_starts, .hashes = hashes };
}

fn indexTextLines(gpa: Allocator, text: []const u8, start: usize, end: usize) !LineIndex {
    const middle = text[start..end];
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(gpa);
    try starts.append(gpa, start);
    var at: usize = 0;
    while (at < middle.len) {
        const lf = std.mem.indexOfScalarPos(u8, middle, at, '\n') orelse break;
        try starts.append(gpa, start + lf + 1);
        at = lf + 1;
    }
    if (starts.items[starts.items.len - 1] != end) try starts.append(gpa, end);
    const count = starts.items.len - 1;
    const owned_starts = try starts.toOwnedSlice(gpa);
    errdefer gpa.free(owned_starts);
    const hashes = try gpa.alloc(u64, count);
    errdefer gpa.free(hashes);
    for (0..count) |i| hashes[i] = std.hash.Wyhash.hash(0, text[owned_starts[i]..owned_starts[i + 1]]);
    return .{ .starts = owned_starts, .hashes = hashes };
}

fn hashRope(rope: *const Rope, start: usize, end: usize) u64 {
    var hash = std.hash.Wyhash.init(0);
    var at = start;
    while (at < end) {
        const chunk = rope.chunkAt(at);
        const span = @min(chunk.len, end - at);
        hash.update(chunk[0..span]);
        at += span;
    }
    return hash.final();
}

/// The start of the line holding `offset`.
fn lineStartBefore(rope: *const Rope, offset: usize) usize {
    var end = offset;
    while (end > 0) {
        const chunk = rope.chunkBefore(end);
        const start = end - chunk.len;
        if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |lf| return start + lf + 1;
        end = start;
    }
    return 0;
}

fn isRopeLineStart(rope: *const Rope, offset: usize) bool {
    return offset == 0 or offset == rope.length() or rope.byteAt(offset - 1) == '\n';
}

fn isLineStart(text: []const u8, offset: usize) bool {
    return offset == 0 or offset == text.len or text[offset - 1] == '\n';
}

/// The first line break in `rope`'s `[start, end)`.
fn firstNewline(rope: *const Rope, start: usize, end: usize) ?usize {
    var at = start;
    while (at < end) {
        const chunk = rope.chunkAt(at);
        const span = @min(chunk.len, end - at);
        if (std.mem.indexOfScalar(u8, chunk[0..span], '\n')) |lf| return at + lf;
        at += span;
    }
    return null;
}

fn isContinuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

const zig_language = @import("language.zig").zig;
const zig_highlights = zig_language.highlights;

fn expectText(doc: *const Document, expected: []const u8) !void {
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectSelections(selections: *const Selections, expected: []const Selection) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
}

test "Buffer passes an edit's changes to every selection set and the tree" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    // Bytes: "const ab = 1;" at 0-12 with LF at 13, and "const cd = ab;" at
    // 14-27 with its `ab` at 25-26.
    var buffer = try Buffer.init(gpa, "const ab = 1;\nconst cd = ab;\n", &grammar);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 25, .head = 26 });
    const agent = try buffer.addSelectionSet(.{ .anchor = 6, .head = 8 });

    // The agent renames the first `ab` to `AB`.
    try buffer.edit(agent, .delete);
    try buffer.edit(agent, .insert("AB"));
    try expectText(&buffer.document, "const AB = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selectionSet(agent), &.{.{ .anchor = 8, .head = 9 }});
    // The user's cursor stays on the 'a' of the second `ab`.
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 25, .head = 26 }});

    // The tree follows, so `#lua-match?` now makes `AB` a constant.
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 6, .end = 8 }, &spans);
    try std.testing.expectEqualSlices(Highlight, &.{.{ .range = .{ .start = 6, .end = 8 }, .id = .constant }}, spans.items);

    // A removed set's id isn't reused, and edits run without it.
    buffer.removeSelectionSet(user);
    const again = try buffer.addSelectionSet(.point(0));
    try std.testing.expect(again != user and again != agent);
    try buffer.edit(agent, .delete_backward);
    try expectText(&buffer.document, "const A = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selectionSet(again), &.{.{ .anchor = 0, .head = 1 }});
}

test "Buffer moves one selection set and edits text without a language" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abc", null);
    defer buffer.deinit();
    const mover = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    const watcher = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });

    // Moving changes no text, and only its own set.
    buffer.select(mover, .{ .move = .{ .motion = .{ .right = 1 }, .extend = false } }, 0);
    try std.testing.expectEqual(0, buffer.document.version);
    try std.testing.expectEqual(0, buffer.history.entries.items.len);
    try expectSelections(buffer.selectionSet(mover), &.{.{ .anchor = 1, .head = 2 }});
    try expectSelections(buffer.selectionSet(watcher), &.{.{ .anchor = 2, .head = 3 }});

    try buffer.edit(mover, .delete);
    try expectText(&buffer.document, "ac");
    try expectSelections(buffer.selectionSet(watcher), &.{.{ .anchor = 1, .head = 2 }});

    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 0, .end = 2 }, &spans);
    try std.testing.expectEqual(0, spans.items.len);
    try std.testing.expectError(error.InvalidRange, buffer.highlights(.{ .start = 0, .end = 3 }, &spans));
}

test "anchors follow edits and replay from their current positions, not snapshots" {
    var buffer = try Buffer.init(std.testing.allocator, "abcdef", null);
    defer buffer.deinit();
    const own = try buffer.addSelectionSet(.{ .anchor = 1, .head = 4 });
    const before = try buffer.addAnchor(0);
    const start = try buffer.addAnchor(1);
    const inside = try buffer.addAnchor(2);
    const end = try buffer.addAnchor(4);
    const after = try buffer.addAnchor(5);

    try buffer.edit(own, .insert("日"));
    try std.testing.expectEqual(0, buffer.anchor(before));
    try std.testing.expectEqual(1, buffer.anchor(start));
    try std.testing.expectEqual(5, buffer.anchor(inside));
    try std.testing.expectEqual(7, buffer.anchor(end));
    try std.testing.expectEqual(8, buffer.anchor(after));

    try buffer.edit(own, .delete);
    try std.testing.expectEqual(4, buffer.anchor(inside));
    try std.testing.expectEqual(4, buffer.anchor(end));
    try std.testing.expectEqual(5, buffer.anchor(after));

    // Moving the anchor between edits is not itself an undo step.
    buffer.setAnchor(after, 6);
    try buffer.undo();
    try std.testing.expectEqual(4, buffer.anchor(inside));
    try std.testing.expectEqual(9, buffer.anchor(after));
    try buffer.undo();
    try std.testing.expectEqual(1, buffer.anchor(inside));
    try std.testing.expectEqual(6, buffer.anchor(after));
    try buffer.redo();
    try std.testing.expectEqual(1, buffer.anchor(inside));
    try std.testing.expectEqual(9, buffer.anchor(after));
    try buffer.redo();
    try std.testing.expectEqual(6, buffer.anchor(after));
}

test "Buffer keeps every observer in step when an edit fails" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn typeEverywhere(alloc: Allocator, language: *const Grammar) !void {
            // Cursors at four offsets, and another set's on 'a' to 'd' right
            // after them. The long text splits rope leaves as it goes in.
            const at = [_]usize{ 100, 900, 1700, 2500 };
            var text: [3000]u8 = @splat(' ');
            for (at, "abcd") |offset, mark| text[offset + 1] = mark;
            var buffer = try Buffer.init(alloc, &text, language);
            defer buffer.deinit();
            const tracked = try buffer.addAnchor(at[3] + 1);
            const own = try buffer.addSelectionSet(.point(at[0]));
            const other = try buffer.addSelectionSet(.point(at[0] + 1));
            for (at[1..]) |offset| {
                try buffer.addSelection(own, .point(offset));
                try buffer.addSelection(other, .point(offset + 1));
            }

            const typed: [600]u8 = @splat('x');
            const result = buffer.edit(own, .insert(&typed));
            try std.testing.expectEqual('d', buffer.document.rope.byteAt(buffer.anchor(tracked)));
            try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
            try std.testing.expectEqual(at.len, buffer.selectionSet(other).items.items.len);
            for (buffer.selectionSet(other).items.items, "abcd") |theirs, mark| {
                try std.testing.expectEqual(mark, buffer.document.rope.byteAt(theirs.range().start));
            }
            return result;
        }
    }.typeEverywhere, .{&grammar});
}

fn readBack(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
}

fn openFile(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, grammar: ?*const Grammar) !Buffer {
    const identity = try file.identify(gpa, io, dir, path);
    defer gpa.free(identity);
    return Buffer.open(gpa, io, dir, path, identity, grammar);
}

fn makeFifo(dir: std.Io.Dir, path: [*:0]const u8) !void {
    const rc = std.os.linux.mknodat(dir.handle, path, std.os.linux.S.IFIFO | 0o600, 0);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
}

test "Buffer saves a file as it opened it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // LF, CRLF, mixed and empty files come back byte for byte.
    for ([_][]const u8{ "a\nb\n", "a\r\nb\r\n", "a\r\nb\nc\r\n", "" }, 0..) |contents, index| {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "f{d}.txt", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = contents });
        var buffer = try openFile(gpa, io, tmp.dir, name, null);
        defer buffer.deinit();
        try buffer.save(io, .check);
        const saved = try readBack(tmp.dir, name);
        defer gpa.free(saved);
        try std.testing.expectEqualStrings(contents, saved);
    }
}

test "Buffer keeps a CRLF file's line endings through edits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "a\r\nb" });
    var buffer = try openFile(gpa, io, tmp.dir, "crlf.txt", &grammar);
    defer buffer.deinit();
    try expectText(&buffer.document, "a\nb");

    const id = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });
    try buffer.edit(id, .insert("x\n"));
    const version = buffer.document.version;
    const eof = try buffer.addAnchor(buffer.document.len());
    try std.testing.expect(buffer.document.dirty);
    try buffer.save(io, .check);
    try std.testing.expect(!buffer.document.dirty);

    // Saving added the missing final line break as one more edit, which the
    // selections and the tree followed; the cursor stays on 'b'.
    try expectText(&buffer.document, "a\nx\nb\n");
    try std.testing.expectEqual(5, buffer.anchor(eof));
    try std.testing.expectEqual(version + 1, buffer.document.version);
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 4, .head = 5 }});
    const saved = try readBack(tmp.dir, "crlf.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("a\r\nx\r\nb\r\n", saved);

    // Saving again adds nothing.
    try buffer.save(io, .check);
    try std.testing.expectEqual(version + 1, buffer.document.version);
}

test "Buffer opens a missing file empty and refuses one that isn't UTF-8" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer = try openFile(gpa, io, tmp.dir, "new.txt", null);
    defer buffer.deinit();
    try std.testing.expectEqual(0, buffer.document.len());
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("hi"));
    try buffer.save(io, .check);
    // The cursor at the end now covers the added line break.
    try expectText(&buffer.document, "hi\n");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 2, .head = 3 }});
    const saved = try readBack(tmp.dir, "new.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("hi\n", saved);

    try tmp.dir.writeFile(io, .{ .sub_path = "latin1.txt", .data = "caf\xe9" });
    try std.testing.expectError(error.InvalidUtf8, openFile(gpa, io, tmp.dir, "latin1.txt", null));
}

test "open rejects non-regular files without blocking" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A FIFO with no writer: a blocking open would hang here.
    try makeFifo(tmp.dir, "fifo");
    try std.testing.expectError(error.NotRegularFile, openFile(gpa, io, tmp.dir, "fifo", null));

    // A symlink to a character device.
    try tmp.dir.symLink(io, "/dev/null", "null-link", .{});
    try std.testing.expectError(error.NotRegularFile, openFile(gpa, io, tmp.dir, "null-link", null));

    // A directory.
    try tmp.dir.createDir(io, "dir", .default_dir);
    try std.testing.expectError(error.NotRegularFile, openFile(gpa, io, tmp.dir, "dir", null));

    // A unix domain socket.
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const socket_path = try std.fs.path.join(gpa, &.{ dir_path, "sock" });
    defer gpa.free(socket_path);
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    try std.testing.expectError(error.NotRegularFile, openFile(gpa, io, tmp.dir, "sock", null));
}

test "overwrite save refuses a path replaced by a FIFO and keeps the buffer dirty" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "original" });
    var buffer = try openFile(gpa, io, tmp.dir, "file.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("local"));
    const version = buffer.document.version;
    try tmp.dir.deleteFile(io, "file.txt");
    try makeFifo(tmp.dir, "file.txt");

    try std.testing.expectError(error.NotRegularFile, buffer.save(io, .overwrite));
    const stat = try tmp.dir.statFile(io, "file.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.named_pipe, stat.kind);
    try expectText(&buffer.document, "localoriginal");
    try std.testing.expect(buffer.document.dirty);
    try std.testing.expectEqual(version, buffer.document.version);
}

test "checked save refuses a FIFO created at a missing path and keeps the buffer dirty" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer = try openFile(gpa, io, tmp.dir, "file.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("local"));
    const version = buffer.document.version;
    try makeFifo(tmp.dir, "file.txt");

    try std.testing.expectError(error.NotRegularFile, buffer.save(io, .check));
    const stat = try tmp.dir.statFile(io, "file.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.named_pipe, stat.kind);
    try expectText(&buffer.document, "local");
    try std.testing.expect(buffer.document.dirty);
    try std.testing.expectEqual(version, buffer.document.version);
}

test "save refuses read-only targets directly and through symlinks before editing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real", .data = "original" });
    try tmp.dir.symLink(io, "real", "link", .{});
    for ([_][]const u8{ "real", "link" }) |path| {
        var buffer = try openFile(gpa, io, tmp.dir, path, null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("draft"));
        try tmp.dir.setFilePermissions(io, "real", std.Io.File.Permissions.default_file.setReadOnly(true), .{});
        const version = buffer.document.version;
        try std.testing.expectError(error.AccessDenied, buffer.save(io, .check));
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
        const saved = try readBack(tmp.dir, path);
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("original", saved);
    }
}

test "Buffer saving keeps permissions and symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 0o666 is wider than the usual umask lets a new file be.
    const permissions: std.Io.File.Permissions = @fromBackingInt(0o666);
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "a\n" });
    try tmp.dir.setFilePermissions(io, "real.txt", permissions, .{});
    try tmp.dir.symLink(io, "real.txt", "link.txt", .{});

    var buffer = try openFile(gpa, io, tmp.dir, "link.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("b"));
    try buffer.save(io, .check);

    const link = try tmp.dir.statFile(io, "link.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, link.kind);
    const real = try tmp.dir.statFile(io, "real.txt", .{});
    try std.testing.expectEqual(@as(u32, 0o666), @backingInt(real.permissions) & 0o777);
    const saved = try readBack(tmp.dir, "real.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("ba\n", saved);
}

test "replacement preserves executable access but drops special mode bits" {
    if (!@hasDecl(std.Io.File.Permissions, "toMode")) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real", .data = "old\n" });
    try tmp.dir.symLink(io, "real", "alias", .{});
    for ([_][]const u8{ "real", "alias" }) |path| {
        try tmp.dir.setFilePermissions(io, "real", .fromMode(0o7751), .{});
        var buf = try openFile(std.testing.allocator, io, tmp.dir, path, null);
        defer buf.deinit();
        try buf.save(io, .check);
        const stat = try tmp.dir.statFile(io, "real", .{});
        try std.testing.expectEqual(0o751, stat.permissions.toMode() & 0o7777);
    }
}

test "save refuses a retargeted symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta\n" });
    try tmp.dir.symLink(io, "a.txt", "link.txt", .{});

    var buffer = try openFile(gpa, io, tmp.dir, "link.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("local"));
    const version = buffer.document.version;

    try tmp.dir.deleteFile(io, "link.txt");
    try tmp.dir.symLink(io, "b.txt", "link.txt", .{});

    try std.testing.expectError(error.PathRedirected, buffer.save(io, .check));
    try std.testing.expectError(error.PathRedirected, buffer.save(io, .overwrite));
    for ([_][]const u8{ "a.txt", "b.txt" }) |path| {
        const saved = try readBack(tmp.dir, path);
        defer gpa.free(saved);
        try std.testing.expectEqualStrings(if (path[0] == 'a') "alpha\n" else "beta\n", saved);
    }
    try expectText(&buffer.document, "localalpha\n");
    try std.testing.expect(buffer.document.dirty);
    try std.testing.expectEqual(version, buffer.document.version);
}

test "save refuses a file reached through a retargeted parent symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "one", .default_dir);
    try tmp.dir.createDir(io, "two", .default_dir);
    try tmp.dir.symLink(io, "one", "sub", .{ .is_directory = true });

    var buffer = try openFile(gpa, io, tmp.dir, "sub/new.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("draft"));

    try tmp.dir.deleteFile(io, "sub");
    try tmp.dir.symLink(io, "two", "sub", .{ .is_directory = true });

    try std.testing.expectError(error.PathRedirected, buffer.save(io, .check));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "one/new.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "two/new.txt", .{}));
    try expectText(&buffer.document, "draft");
    try std.testing.expect(buffer.document.dirty);
}

test "save refuses a missing file whose parent directory was replaced at the same path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "sub", .default_dir);
    var buffer = try openFile(gpa, io, tmp.dir, "sub/new.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("draft"));
    const version = buffer.document.version;

    try tmp.dir.rename("sub", tmp.dir, "old", io);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try std.testing.expectError(error.PathRedirected, buffer.save(io, .check));
    try std.testing.expectError(error.PathRedirected, buffer.save(io, .overwrite));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "sub/new.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "old/new.txt", .{}));
    try expectText(&buffer.document, "draft");
    try std.testing.expect(buffer.document.dirty);
    try std.testing.expectEqual(version, buffer.document.version);

    // Creating a sibling changes the parent's mtime, not its inode.
    try tmp.dir.createDir(io, "other", .default_dir);
    var sibling = try openFile(gpa, io, tmp.dir, "other/new.txt", null);
    defer sibling.deinit();
    const sid = try sibling.addSelectionSet(.point(0));
    try sibling.edit(sid, .insert("ok"));
    try tmp.dir.writeFile(io, .{ .sub_path = "other/neighbor.txt", .data = "x" });
    try sibling.save(io, .check);
    const saved = try readBack(tmp.dir, "other/new.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("ok\n", saved);
}

test "save refuses a file changed on disk and keeps the buffer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Rewritten in place, keeping the inode but changing size.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "inplace.txt", .data = "original" });
        var buffer = try openFile(gpa, io, tmp.dir, "inplace.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("local"));
        const version = buffer.document.version;
        try tmp.dir.writeFile(io, .{ .sub_path = "inplace.txt", .data = "external change" });
        try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
        const saved = try readBack(tmp.dir, "inplace.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("external change", saved);
        try expectText(&buffer.document, "localoriginal");
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
    }

    // Replaced by renaming a new file over it.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "replaced.txt", .data = "old" });
        var buffer = try openFile(gpa, io, tmp.dir, "replaced.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("local"));
        // Same size, so only the inode and time tell it apart.
        try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "new" });
        try tmp.dir.rename("other.txt", tmp.dir, "replaced.txt", io);
        try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
        const saved = try readBack(tmp.dir, "replaced.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("new", saved);
        try expectText(&buffer.document, "localold");
        try std.testing.expect(buffer.document.dirty);
    }

    // Deleted.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "deleted.txt", .data = "old" });
        var buffer = try openFile(gpa, io, tmp.dir, "deleted.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("local"));
        try tmp.dir.deleteFile(io, "deleted.txt");
        try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "deleted.txt", .{}));
        try expectText(&buffer.document, "localold");
        try std.testing.expect(buffer.document.dirty);
    }

    // Created at a path that was missing when opened.
    {
        var buffer = try openFile(gpa, io, tmp.dir, "created.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("local"));
        try tmp.dir.writeFile(io, .{ .sub_path = "created.txt", .data = "external" });
        try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
        const saved = try readBack(tmp.dir, "created.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("external", saved);
        try expectText(&buffer.document, "local");
        try std.testing.expect(buffer.document.dirty);
    }

    // A clean buffer saved explicitly also refuses.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "clean.txt", .data = "original" });
        var buffer = try openFile(gpa, io, tmp.dir, "clean.txt", null);
        defer buffer.deinit();
        try std.testing.expect(!buffer.document.dirty);
        try tmp.dir.writeFile(io, .{ .sub_path = "clean.txt", .data = "external change" });
        try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
        const saved = try readBack(tmp.dir, "clean.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("external change", saved);
        try expectText(&buffer.document, "original");
        try std.testing.expect(!buffer.document.dirty);
    }
}

test "save records the file it wrote and overwrite skips the check" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "original" });
    var buffer = try openFile(gpa, io, tmp.dir, "file.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("local"));

    // A successful save records the new file, so a second check save succeeds.
    try buffer.save(io, .check);
    try buffer.save(io, .check);
    const saved = try readBack(tmp.dir, "file.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("localoriginal\n", saved);

    // Overwrite writes despite an external change, then records what it wrote.
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "external change" });
    try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
    try buffer.save(io, .overwrite);
    try std.testing.expect(!buffer.document.dirty);
    try expectText(&buffer.document, "localoriginal\n");
    const overwritten = try readBack(tmp.dir, "file.txt");
    defer gpa.free(overwritten);
    try std.testing.expectEqualStrings("localoriginal\n", overwritten);
    try buffer.save(io, .check);
}

test "a checked save never replaces a file created at a missing path meanwhile" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const Racing = struct {
        fn createFileAtomic(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            path: []const u8,
            options: std.Io.Dir.CreateFileAtomicOptions,
        ) std.Io.Dir.CreateFileAtomicError!std.Io.File.Atomic {
            var atomic = try std.testing.io.vtable.dirCreateFileAtomic(userdata, dir, path, options);
            dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "external" }) catch {
                atomic.deinit(std.testing.io);
                return error.Unexpected;
            };
            return atomic;
        }
    };
    // The hook simulates another process creating the file after the
    // check, once fie has its temporary file.
    var vtable = std.testing.io.vtable.*;
    vtable.dirCreateFileAtomic = &Racing.createFileAtomic;
    const racing: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var buffer = try openFile(gpa, std.testing.io, tmp.dir, "new.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("local"));

    try std.testing.expectError(error.FileChanged, buffer.save(racing, .check));
    const saved = try readBack(tmp.dir, "new.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("external", saved);
    try std.testing.expect(buffer.document.dirty);
}

test "saveAs moves a named buffer to a new file and keeps its history" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    var buffer = try openFile(gpa, io, tmp.dir, "a.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(1));
    try buffer.edit(id, .insert("X"));
    try expectText(&buffer.document, "oXne");
    const expected = try gpa.dupe(Selection, buffer.selectionSet(id).items.items);
    defer gpa.free(expected);
    const identity = try file.identify(gpa, io, tmp.dir, "b.txt");
    defer gpa.free(identity);

    const old = try buffer.saveAs(io, tmp.dir, "b.txt", identity, null);
    try std.testing.expect(old != null);
    try std.testing.expectEqualStrings("a.txt", old.?.path);
    try std.testing.expect(old.?.identity.len > 0);
    old.?.deinit(gpa);

    const original = try readBack(tmp.dir, "a.txt");
    defer gpa.free(original);
    try std.testing.expectEqualStrings("one", original);
    const saved = try readBack(tmp.dir, "b.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("oXne\n", saved);
    try std.testing.expect(!buffer.document.dirty);
    try std.testing.expectEqualStrings("b.txt", buffer.location.?.path);
    try expectSelections(buffer.selectionSet(id), expected);

    // The undo history still reaches back past the move, and the added final
    // LF is its own undo step.
    try buffer.undo();
    try expectText(&buffer.document, "oXne");
    try std.testing.expect(buffer.document.dirty);
    try buffer.undo();
    try expectText(&buffer.document, "one");
    try buffer.redo();
    try buffer.redo();
    try expectText(&buffer.document, "oXne\n");
    try std.testing.expect(!buffer.document.dirty);

    // A later checked save writes the new file, not the old one.
    try buffer.edit(id, .insert("Y"));
    try buffer.save(io, .check);
    const updated = try readBack(tmp.dir, "b.txt");
    defer gpa.free(updated);
    try std.testing.expectEqualStrings("oXYne\n", updated);
    const untouched = try readBack(tmp.dir, "a.txt");
    defer gpa.free(untouched);
    try std.testing.expectEqualStrings("one", untouched);
}

test "saveAs keeps a CRLF line ending and replaces the syntax from the new grammar" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "a\r\nb" });
    var crlf = try openFile(gpa, io, tmp.dir, "crlf.txt", null);
    defer crlf.deinit();
    const crlf_identity = try file.identify(gpa, io, tmp.dir, "crlf2.txt");
    defer gpa.free(crlf_identity);
    const old_crlf = try crlf.saveAs(io, tmp.dir, "crlf2.txt", crlf_identity, null);
    try std.testing.expect(old_crlf != null);
    old_crlf.?.deinit(gpa);
    const saved_crlf = try readBack(tmp.dir, "crlf2.txt");
    defer gpa.free(saved_crlf);
    try std.testing.expectEqualStrings("a\r\nb\r\n", saved_crlf);
    const original_crlf = try readBack(tmp.dir, "crlf.txt");
    defer gpa.free(original_crlf);
    try std.testing.expectEqualStrings("a\r\nb", original_crlf);

    // A text buffer saved as .zig gains a Zig syntax; saving it as .txt with
    // no grammar drops the syntax.
    try tmp.dir.writeFile(io, .{ .sub_path = "code.txt", .data = "const x = 1;" });
    var code = try openFile(gpa, io, tmp.dir, "code.txt", null);
    defer code.deinit();
    try std.testing.expect(code.syntax == null);
    const zig_identity = try file.identify(gpa, io, tmp.dir, "x.zig");
    defer gpa.free(zig_identity);
    const old_txt = try code.saveAs(io, tmp.dir, "x.zig", zig_identity, &grammar);
    try std.testing.expect(old_txt != null);
    try std.testing.expectEqualStrings("code.txt", old_txt.?.path);
    old_txt.?.deinit(gpa);
    try std.testing.expect(code.syntax != null);
    try std.testing.expectEqual(code.document.version, code.syntax.?.version);
    const saved_zig = try readBack(tmp.dir, "x.zig");
    defer gpa.free(saved_zig);
    try std.testing.expectEqualStrings("const x = 1;\n", saved_zig);

    const txt_identity = try file.identify(gpa, io, tmp.dir, "y.txt");
    defer gpa.free(txt_identity);
    const old_zig = try code.saveAs(io, tmp.dir, "y.txt", txt_identity, null);
    try std.testing.expect(old_zig != null);
    try std.testing.expectEqualStrings("x.zig", old_zig.?.path);
    old_zig.?.deinit(gpa);
    try std.testing.expect(code.syntax == null);
    try std.testing.expectEqualStrings("y.txt", code.location.?.path);
    const saved_txt = try readBack(tmp.dir, "y.txt");
    defer gpa.free(saved_txt);
    try std.testing.expectEqualStrings("const x = 1;\n", saved_txt);
}

test "saveAs recovers a conflicted buffer, a dangling symlink and a missing parent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Conflict: the file changed on disk after it was opened.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "original" });
        var buffer = try openFile(gpa, io, tmp.dir, "conflict.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("local"));
        try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "external change" });
        try std.testing.expectError(error.FileChanged, buffer.save(io, .check));
        const identity = try file.identify(gpa, io, tmp.dir, "copy.txt");
        defer gpa.free(identity);
        const old = try buffer.saveAs(io, tmp.dir, "copy.txt", identity, null);
        try std.testing.expect(old != null);
        try std.testing.expectEqualStrings("conflict.txt", old.?.path);
        old.?.deinit(gpa);
        const saved = try readBack(tmp.dir, "copy.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("localoriginal\n", saved);
        const on_disk = try readBack(tmp.dir, "conflict.txt");
        defer gpa.free(on_disk);
        try std.testing.expectEqualStrings("external change", on_disk);
        try std.testing.expect(!buffer.document.dirty);
        try buffer.save(io, .check);
    }

    // Opened through a dangling symlink: plain save fails, save-as works.
    {
        try tmp.dir.symLink(io, "absent", "dangling", .{});
        var buffer = try openFile(gpa, io, tmp.dir, "dangling", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("recovered"));
        try std.testing.expectError(error.FileNotFound, buffer.save(io, .check));
        const identity = try file.identify(gpa, io, tmp.dir, "recovered.txt");
        defer gpa.free(identity);
        const old = try buffer.saveAs(io, tmp.dir, "recovered.txt", identity, null);
        try std.testing.expect(old != null);
        try std.testing.expectEqualStrings("dangling", old.?.path);
        old.?.deinit(gpa);
        const saved = try readBack(tmp.dir, "recovered.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("recovered\n", saved);
        const link = try tmp.dir.statFile(io, "dangling", .{ .follow_symlinks = false });
        try std.testing.expectEqual(std.Io.File.Kind.sym_link, link.kind);
        try std.testing.expect(!buffer.document.dirty);
        try buffer.save(io, .check);
    }

    // Opened at a missing file under a missing parent: plain save fails.
    {
        var buffer = try openFile(gpa, io, tmp.dir, "missing/new.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(0));
        try buffer.edit(id, .insert("recovered"));
        try std.testing.expectError(error.FileNotFound, buffer.save(io, .check));
        const identity = try file.identify(gpa, io, tmp.dir, "recovered2.txt");
        defer gpa.free(identity);
        const old = try buffer.saveAs(io, tmp.dir, "recovered2.txt", identity, null);
        try std.testing.expect(old != null);
        try std.testing.expectEqualStrings("missing/new.txt", old.?.path);
        old.?.deinit(gpa);
        const saved = try readBack(tmp.dir, "recovered2.txt");
        defer gpa.free(saved);
        try std.testing.expectEqualStrings("recovered\n", saved);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "missing", .{}));
        try std.testing.expect(!buffer.document.dirty);
        try buffer.save(io, .check);
    }
}

test "saveAs refusals leave the buffer's location, syntax and dirty state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    try tmp.dir.writeFile(io, .{ .sub_path = "source.txt", .data = "one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "existing", .data = "keep" });
    try tmp.dir.symLink(io, "absent", "dangling", .{});
    try tmp.dir.createDir(io, "folder", .default_dir);

    var buffer = try openFile(gpa, io, tmp.dir, "source.txt", &grammar);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.edit(id, .insert("draft"));
    const old_identity = try gpa.dupe(u8, buffer.location.?.identity);
    defer gpa.free(old_identity);
    try std.testing.expect(buffer.document.dirty and buffer.syntax != null);

    for ([_][]const u8{ "existing", "dangling", "folder" }) |path| {
        const identity = try file.identify(gpa, io, tmp.dir, path);
        defer gpa.free(identity);
        try std.testing.expectError(error.PathAlreadyExists, buffer.saveAs(io, tmp.dir, path, identity, null));
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expect(buffer.syntax != null);
        try std.testing.expectEqualStrings("source.txt", buffer.location.?.path);
        try std.testing.expectEqualStrings(old_identity, buffer.location.?.identity);
        try expectText(&buffer.document, "draftone\n");
    }
    const missing_identity = try file.identify(gpa, io, tmp.dir, "missing/out.txt");
    defer gpa.free(missing_identity);
    try std.testing.expectError(error.FileNotFound, buffer.saveAs(io, tmp.dir, "missing/out.txt", missing_identity, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "missing", .{}));
    try std.testing.expect(buffer.document.dirty);
    try std.testing.expect(buffer.syntax != null);
    try std.testing.expectEqualStrings("source.txt", buffer.location.?.path);
    try std.testing.expectEqualStrings(old_identity, buffer.location.?.identity);
    try expectText(&buffer.document, "draftone\n");

    const existing = try readBack(tmp.dir, "existing");
    defer gpa.free(existing);
    try std.testing.expectEqualStrings("keep", existing);
    var link: [32]u8 = undefined;
    try std.testing.expectEqualStrings("absent", link[0..try tmp.dir.readLink(io, "dangling", &link)]);
    const folder = try tmp.dir.statFile(io, "folder", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.directory, folder.kind);
}

test "saveAs refuses to attach a language when history can pass the offset limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    var buffer = try Buffer.init(gpa, "abc", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(3));
    try buffer.edit(id, .insert("de"));
    try buffer.undo();
    try std.testing.expectEqual(@as(usize, 3), buffer.document.len());
    try std.testing.expectEqual(@as(usize, 5), buffer.history.maxLength());

    // Undo can replay 5 bytes although the document now holds 3.
    try std.testing.expect(!buffer.fitsLanguage(4));
    try std.testing.expect(buffer.fitsLanguage(5));

    // A buffer without a language has no such limit.
    const txt_identity = try file.identify(gpa, io, tmp.dir, "out.txt");
    defer gpa.free(txt_identity);
    _ = try buffer.saveAs(io, tmp.dir, "out.txt", txt_identity, null);
    try std.testing.expect(buffer.syntax == null);
    const saved = try readBack(tmp.dir, "out.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("abc\n", saved);
}

test "saveAs names a scratch buffer and returns no previous location" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var buffer = try Buffer.init(gpa, "const x = 1;", null);
    defer buffer.deinit();
    try std.testing.expect(buffer.location == null and buffer.syntax == null);
    const identity = try file.identify(gpa, io, tmp.dir, "new.zig");
    defer gpa.free(identity);
    const old = try buffer.saveAs(io, tmp.dir, "new.zig", identity, &grammar);
    try std.testing.expect(old == null);
    try std.testing.expectEqualStrings("new.zig", buffer.location.?.path);
    try std.testing.expect(buffer.syntax != null);
    try std.testing.expect(!buffer.document.dirty);
    const saved = try readBack(tmp.dir, "new.zig");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("const x = 1;\n", saved);
    try buffer.save(io, .check);
}

test "Buffer undoes and redoes edits" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);
    var buffer = try Buffer.init(gpa, "abc", &grammar);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 1, .head = 2 });
    const other = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });

    try buffer.edit(user, .insert("x"));
    try buffer.edit(user, .insert("y"));
    try buffer.edit(user, .delete);
    try expectText(&buffer.document, "axyc");

    // Each undo gives the user back its cursor from before the edit and
    // maps the other set, which stays on 'c'; the tree follows.
    try buffer.undo();
    try expectText(&buffer.document, "axybc");
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 3, .head = 4 }});
    try expectSelections(buffer.selectionSet(other), &.{.{ .anchor = 4, .head = 5 }});
    try buffer.undo();
    try buffer.undo();
    try expectText(&buffer.document, "abc");
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 1, .head = 2 }});
    try expectSelections(buffer.selectionSet(other), &.{.{ .anchor = 2, .head = 3 }});
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);

    // Nothing is left to undo.
    const version = buffer.document.version;
    try buffer.undo();
    try std.testing.expectEqual(version, buffer.document.version);

    // Redo gives the user its cursor from after each edit.
    for (0..3) |_| try buffer.redo();
    try expectText(&buffer.document, "axyc");
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 3, .head = 4 }});
    try expectSelections(buffer.selectionSet(other), &.{.{ .anchor = 3, .head = 4 }});
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);

    // A new edit after an undo discards what could be redone.
    try buffer.undo();
    try buffer.edit(user, .insert("z"));
    try buffer.redo();
    try expectText(&buffer.document, "axyzbc");
}

test "Buffer undo brings back the text deleted at every selection" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "one two three", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 3 });
    try buffer.addSelection(id, .{ .anchor = 8, .head = 13 });
    try buffer.addSelection(id, .{ .anchor = 7, .head = 4 });

    try buffer.edit(id, .delete);
    try expectText(&buffer.document, "  ");
    try buffer.undo();
    try expectText(&buffer.document, "one two three");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 7, .head = 4 }, .{ .anchor = 8, .head = 13 } });
    try std.testing.expectEqual(1, buffer.selectionSet(id).primary);
}

test "Buffer knows when undo and redo bring back the saved text" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    var buffer = try openFile(gpa, io, tmp.dir, "a.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    try buffer.edit(id, .insert("b"));
    try buffer.save(io, .check);
    try buffer.edit(id, .insert("c"));
    try std.testing.expect(buffer.document.dirty);

    try buffer.undo();
    try std.testing.expect(!buffer.document.dirty);
    try buffer.redo();
    try std.testing.expect(buffer.document.dirty);
    try buffer.undo();
    try buffer.undo();
    try std.testing.expect(buffer.document.dirty);
    try buffer.redo();
    try std.testing.expect(!buffer.document.dirty);

    // An edit after undoing past the save discards the saved text for good.
    try buffer.undo();
    try buffer.edit(id, .insert("d"));
    try buffer.undo();
    try expectText(&buffer.document, "a\n");
    try std.testing.expect(buffer.document.dirty);
    try buffer.redo();
    try std.testing.expect(buffer.document.dirty);

    // The line break saving adds is an undo step of its own.
    try tmp.dir.writeFile(io, .{ .sub_path = "x.txt", .data = "x" });
    var unterminated = try openFile(gpa, io, tmp.dir, "x.txt", null);
    defer unterminated.deinit();
    _ = try unterminated.addSelectionSet(.{ .anchor = 0, .head = 1 });
    try unterminated.save(io, .check);
    try unterminated.undo();
    try expectText(&unterminated.document, "x");
    try std.testing.expect(unterminated.document.dirty);
    try unterminated.redo();
    try expectText(&unterminated.document, "x\n");
    try std.testing.expect(!unterminated.document.dirty);
}

test "Buffer undo takes back exactly what a failed edit or undo did" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    // Cursors at four offsets, and another set's on 'a' to 'd' right after
    // them. The long text splits rope leaves as it goes in and comes out.
    const at = [_]usize{ 100, 900, 1700, 2500 };
    var text: [3000]u8 = @splat(' ');
    for (at, "abcd") |offset, mark| text[offset + 1] = mark;
    const typed: [600]u8 = @splat('x');

    // Fail each allocation in turn of typing at every cursor, then of
    // undoing it. Once memory is back, undoing everything gives the
    // original text, selections and tree.
    for ([_]bool{ false, true }) |fail_undo| {
        var fail_after: usize = 0;
        while (true) : (fail_after += 1) {
            var failing = std.testing.FailingAllocator.init(gpa, .{});
            var buffer = try Buffer.init(failing.allocator(), &text, &grammar);
            defer buffer.deinit();
            const own = try buffer.addSelectionSet(.point(at[0]));
            const other = try buffer.addSelectionSet(.point(at[0] + 1));
            for (at[1..]) |offset| {
                try buffer.addSelection(own, .point(offset));
                try buffer.addSelection(other, .point(offset + 1));
            }
            if (fail_undo) try buffer.edit(own, .insert(&typed));

            failing.fail_index = failing.alloc_index + fail_after;
            const result = if (fail_undo) buffer.undo() else buffer.edit(own, .insert(&typed));
            const failed = failing.has_induced_failure;
            failing.fail_index = std.math.maxInt(usize);
            if (failed) try std.testing.expectError(error.OutOfMemory, result) else try result;

            while (buffer.history.position > 0) try buffer.undo();
            try expectText(&buffer.document, &text);
            try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
            try expectSelections(buffer.selectionSet(own), &.{
                .{ .anchor = 100, .head = 101 },   .{ .anchor = 900, .head = 901 },
                .{ .anchor = 1700, .head = 1701 }, .{ .anchor = 2500, .head = 2501 },
            });
            for (buffer.selectionSet(other).items.items, "abcd") |theirs, mark| {
                try std.testing.expectEqual(mark, buffer.document.rope.byteAt(theirs.range().start));
            }
            if (!failed) break;
        }
    }
}

test "Buffer replaces selections' text as one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "one two", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 3 });
    try buffer.addSelection(id, .{ .anchor = 7, .head = 4 });

    try buffer.edit(id, .{ .address = .selection, .text = .{ .one = "1" } });
    try expectText(&buffer.document, "1 1");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 3, .head = 2 } });

    try buffer.undo();
    try expectText(&buffer.document, "one two");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 7, .head = 4 } });
    try buffer.redo();
    try expectText(&buffer.document, "1 1");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 3, .head = 2 } });
}

test "Buffer keeps other cursors where replaced text was" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcd", null);
    defer buffer.deinit();
    // One set selects every character; another has a cursor on 'c' and one
    // at the end.
    const each = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    for (1..4) |index| try buffer.addSelection(each, .{ .anchor = index, .head = index + 1 });
    const other = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });
    try buffer.addSelection(other, .point(4));

    try buffer.edit(each, .{ .address = .selection, .text = .{ .one = "X" } });
    try expectText(&buffer.document, "XXXX");
    try expectSelections(buffer.selectionSet(other), &.{ .{ .anchor = 2, .head = 3 }, .point(4) });
    try buffer.undo();
    try expectText(&buffer.document, "abcd");
    try expectSelections(buffer.selectionSet(other), &.{ .{ .anchor = 2, .head = 3 }, .point(4) });
    try buffer.redo();
    try expectSelections(buffer.selectionSet(other), &.{ .{ .anchor = 2, .head = 3 }, .point(4) });
}

test "Buffer groups a step's edits into one undo" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "xy", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 1, .head = 2 });

    buffer.beginStep(id);
    for ([_][]const u8{ "a", "b", "c" }) |key| try buffer.edit(id, .insert(key));
    buffer.endStep(id);
    try expectText(&buffer.document, "xabcy");
    try std.testing.expectEqual(1, buffer.history.entries.items.len);

    // One undo takes back the whole step, cursor included; one redo brings
    // it all back.
    try buffer.undo();
    try expectText(&buffer.document, "xy");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 1, .head = 2 }});
    try buffer.redo();
    try expectText(&buffer.document, "xabcy");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 4, .head = 5 }});

    // After the step ends, each edit is its own undo step again.
    try buffer.edit(id, .insert("d"));
    try buffer.edit(id, .insert("e"));
    try buffer.undo();
    try expectText(&buffer.document, "xabcdy");
}

test "Buffer splits a step where another set edits" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "-", null);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    const agent = try buffer.addSelectionSet(.point(1));

    buffer.beginStep(user);
    try buffer.edit(user, .insert("a"));
    try buffer.edit(user, .insert("b"));
    try buffer.edit(agent, .insert("X"));
    try buffer.edit(user, .insert("c"));
    try expectText(&buffer.document, "abc-X");
    try std.testing.expectEqual(3, buffer.history.entries.items.len);

    try buffer.undo();
    try expectText(&buffer.document, "ab-X");
    try buffer.undo();
    try expectText(&buffer.document, "ab-");
    try buffer.undo();
    try expectText(&buffer.document, "-");
}

test "Buffer splits a step at an undo or redo" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "-", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });

    buffer.beginStep(id);
    try buffer.edit(id, .insert("a"));
    try buffer.edit(id, .insert("b"));
    try buffer.undo();
    try expectText(&buffer.document, "-");

    // Typing on starts a new entry and discards what could be redone.
    try buffer.edit(id, .insert("c"));
    try buffer.edit(id, .insert("d"));
    try std.testing.expectEqual(1, buffer.history.entries.items.len);
    try buffer.redo();
    try expectText(&buffer.document, "cd-");
    try buffer.undo();
    try expectText(&buffer.document, "-");

    // A redo splits too: typing after it starts a new entry.
    try buffer.redo();
    try buffer.edit(id, .insert("e"));
    try std.testing.expectEqual(2, buffer.history.entries.items.len);
    try buffer.undo();
    try expectText(&buffer.document, "cd-");
}

test "Buffer splits a step at a save" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "-\n" });
    var buffer = try openFile(gpa, io, tmp.dir, "a.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });

    buffer.beginStep(id);
    try buffer.edit(id, .insert("a"));
    try buffer.save(io, .check);
    try buffer.edit(id, .insert("b"));
    try expectText(&buffer.document, "ab-\n");
    try std.testing.expect(buffer.document.dirty);

    // One undo lands on the saved text.
    try buffer.undo();
    try expectText(&buffer.document, "a-\n");
    try std.testing.expect(!buffer.document.dirty);
    try buffer.undo();
    try expectText(&buffer.document, "-\n");
    try std.testing.expect(buffer.document.dirty);
}

test "Buffer keeps selections added during a step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "12", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });

    buffer.beginStep(id);
    try buffer.edit(id, .insert("a"));
    try buffer.addSelection(id, .{ .anchor = 2, .head = 3 });
    try buffer.edit(id, .insert("b"));
    try expectText(&buffer.document, "ab1b2");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 4, .head = 5 } });

    try buffer.undo();
    try expectText(&buffer.document, "12");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 0, .head = 1 }});
    try buffer.redo();
    try expectText(&buffer.document, "ab1b2");
    try expectSelections(buffer.selectionSet(id), &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 4, .head = 5 } });
    try std.testing.expectEqual(1, buffer.selectionSet(id).primary);
}

test "Buffer undo takes back a step whose last edit failed" {
    const gpa = std.testing.allocator;

    // Cursors at four offsets; the long text splits rope leaves as it goes
    // in. Fail each allocation in turn of the step's second edit, then undo
    // the step with memory back.
    const at = [_]usize{ 100, 900, 1700, 2500 };
    const text: [3000]u8 = @splat(' ');
    const typed: [600]u8 = @splat('x');
    var fail_after: usize = 0;
    while (true) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{});
        var buffer = try Buffer.init(failing.allocator(), &text, null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.point(at[0]));
        for (at[1..]) |offset| try buffer.addSelection(id, .point(offset));
        buffer.beginStep(id);
        try buffer.edit(id, .insert("a"));

        failing.fail_index = failing.alloc_index + fail_after;
        const result = buffer.edit(id, .insert(&typed));
        const failed = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        if (failed) try std.testing.expectError(error.OutOfMemory, result) else try result;

        try std.testing.expectEqual(1, buffer.history.entries.items.len);
        try buffer.undo();
        try expectText(&buffer.document, &text);
        try expectSelections(buffer.selectionSet(id), &.{
            .{ .anchor = 100, .head = 101 },   .{ .anchor = 900, .head = 901 },
            .{ .anchor = 1700, .head = 1701 }, .{ .anchor = 2500, .head = 2501 },
        });
        if (!failed) break;
    }
}

test "reload replaces a changed file as one undo step" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, zig_language.tree_sitter(), zig_highlights);
    defer grammar.deinit(gpa);

    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "a\nb\nc\n" });
    var buffer = try openFile(gpa, io, tmp.dir, "reload.txt", &grammar);
    defer buffer.deinit();
    const cursor = try buffer.addSelectionSet(.point(0));
    const editor = try buffer.addSelectionSet(.point(2));
    const anchor = try buffer.addAnchor(4);
    try buffer.edit(editor, .insert("x"));
    try expectText(&buffer.document, "a\nxb\nc\n");
    try std.testing.expect(buffer.document.dirty);

    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "a\nB\nc\n" });
    try buffer.reload(io);
    try expectText(&buffer.document, "a\nB\nc\n");
    try std.testing.expect(!buffer.document.dirty);
    // The cursor in the unchanged prefix stays and the anchor after the
    // change shifts with it.
    try expectSelections(buffer.selectionSet(cursor), &.{.{ .anchor = 0, .head = 1 }});
    try std.testing.expectEqual(4, buffer.anchor(anchor));
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    try std.testing.expectEqual(2, buffer.history.entries.items.len);
    try buffer.save(io, .check);

    try buffer.undo();
    try expectText(&buffer.document, "a\nxb\nc\n");
    try std.testing.expect(buffer.document.dirty);
    try buffer.redo();
    try expectText(&buffer.document, "a\nB\nc\n");
    try std.testing.expect(!buffer.document.dirty);
}

test "reload follows a renamed replacement and a CRLF line ending" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Replaced by renaming a new file over it.
    try tmp.dir.writeFile(io, .{ .sub_path = "replace.txt", .data = "old\n" });
    var replaced = try openFile(gpa, io, tmp.dir, "replace.txt", null);
    defer replaced.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "new\n" });
    try tmp.dir.rename("other.txt", tmp.dir, "replace.txt", io);
    try replaced.reload(io);
    try expectText(&replaced.document, "new\n");
    try std.testing.expect(!replaced.document.dirty);
    try replaced.save(io, .check);
    const replaced_after = try readBack(tmp.dir, "replace.txt");
    defer gpa.free(replaced_after);
    try std.testing.expectEqualStrings("new\n", replaced_after);

    // The disk file now ends its lines with CRLF.
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "a\nb\n" });
    var crlf = try openFile(gpa, io, tmp.dir, "crlf.txt", null);
    defer crlf.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "x\r\ny\r\n" });
    try crlf.reload(io);
    try expectText(&crlf.document, "x\ny\n");
    try std.testing.expect(!crlf.document.dirty);
    try crlf.save(io, .check);
    const crlf_after = try readBack(tmp.dir, "crlf.txt");
    defer gpa.free(crlf_after);
    try std.testing.expectEqualStrings("x\r\ny\r\n", crlf_after);
}

test "reload keeps code-point boundaries when UTF-8 bytes match" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // "é" and "è" share their first byte.
    try tmp.dir.writeFile(io, .{ .sub_path = "acute.txt", .data = "é" });
    var prefix = try openFile(gpa, io, tmp.dir, "acute.txt", null);
    defer prefix.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "acute.txt", .data = "è" });
    try prefix.reload(io);
    try expectText(&prefix.document, "è");

    // "é" and "©" share their last byte.
    try tmp.dir.writeFile(io, .{ .sub_path = "shared.txt", .data = "é" });
    var suffix = try openFile(gpa, io, tmp.dir, "shared.txt", null);
    defer suffix.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "shared.txt", .data = "©" });
    try suffix.reload(io);
    try expectText(&suffix.document, "©");
}

test "reload replaces only changed lines and keeps positions on unchanged ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = "one\ntwo\nthree\nfour\nfive\n" });
    var buffer = try openFile(gpa, io, tmp.dir, "lines.txt", null);
    defer buffer.deinit();
    const sel = try buffer.addSelectionSet(.{ .anchor = 4, .head = 7 });
    const anchor = try buffer.addAnchor(15);

    try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = "ONE!\ntwo\nthree\nfour\nFIVE!!\n" });
    try buffer.reload(io);
    try expectText(&buffer.document, "ONE!\ntwo\nthree\nfour\nFIVE!!\n");
    try expectSelections(buffer.selectionSet(sel), &.{.{ .anchor = 5, .head = 8 }});
    try std.testing.expectEqual(16, buffer.anchor(anchor));
    try std.testing.expectEqual(1, buffer.history.entries.items.len);
    try std.testing.expect(!buffer.document.dirty);

    try buffer.undo();
    try expectText(&buffer.document, "one\ntwo\nthree\nfour\nfive\n");
    try expectSelections(buffer.selectionSet(sel), &.{.{ .anchor = 4, .head = 7 }});
    try std.testing.expectEqual(15, buffer.anchor(anchor));
    try std.testing.expect(buffer.document.dirty);
    try buffer.redo();
    try expectText(&buffer.document, "ONE!\ntwo\nthree\nfour\nFIVE!!\n");
    try std.testing.expect(!buffer.document.dirty);
}

test "reload falls back to one span above its line diff limit" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "a\nb\nc\nd\n", null);
    defer buffer.deinit();
    const sel = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });
    const anchor = try buffer.addAnchor(4);

    // A limit below the diff cost forces the single-span fallback.
    try buffer.replaceText("A\nb\nc\nD\n", 0);
    try expectText(&buffer.document, "A\nb\nc\nD\n");
    // The replaced span covered the unchanged middle, so positions there
    // moved to its start instead of staying on their lines.
    try expectSelections(buffer.selectionSet(sel), &.{.{ .anchor = 0, .head = 1 }});
    try std.testing.expectEqual(0, buffer.anchor(anchor));
    try std.testing.expectEqual(1, buffer.history.entries.items.len);
    try buffer.undo();
    try expectText(&buffer.document, "a\nb\nc\nd\n");
}

test "reload refusals leave the buffer untouched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Deleted file.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "deleted.txt", .data = "old\n" });
        var buffer = try openFile(gpa, io, tmp.dir, "deleted.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
        try buffer.edit(id, .insert("local"));
        const version = buffer.document.version;
        try tmp.dir.deleteFile(io, "deleted.txt");
        try std.testing.expectError(error.FileNotFound, buffer.reload(io));
        try expectText(&buffer.document, "localold\n");
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
    }

    // Retargeted leaf symlink.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "beta\n" });
        try tmp.dir.symLink(io, "a.txt", "link.txt", .{});
        var buffer = try openFile(gpa, io, tmp.dir, "link.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
        try buffer.edit(id, .insert("local"));
        const version = buffer.document.version;
        try tmp.dir.deleteFile(io, "link.txt");
        try tmp.dir.symLink(io, "b.txt", "link.txt", .{});
        try std.testing.expectError(error.PathRedirected, buffer.reload(io));
        try expectText(&buffer.document, "localalpha\n");
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
    }

    // Disk text that is not UTF-8.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "invalid.txt", .data = "cafe\n" });
        var buffer = try openFile(gpa, io, tmp.dir, "invalid.txt", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
        try buffer.edit(id, .insert("local"));
        const version = buffer.document.version;
        const position = buffer.history.position;
        try tmp.dir.writeFile(io, .{ .sub_path = "invalid.txt", .data = "caf\xe9" });
        try std.testing.expectError(error.InvalidUtf8, buffer.reload(io));
        try expectText(&buffer.document, "localcafe\n");
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
        try std.testing.expectEqual(position, buffer.history.position);
    }

    // A buffer without a file.
    {
        var buffer = try Buffer.init(gpa, "draft\n", null);
        defer buffer.deinit();
        const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
        try buffer.edit(id, .insert("local"));
        const version = buffer.document.version;
        try std.testing.expectError(error.NoFileName, buffer.reload(io));
        try expectText(&buffer.document, "localdraft\n");
        try std.testing.expect(buffer.document.dirty);
        try std.testing.expectEqual(version, buffer.document.version);
    }
}

test "reload refuses a path replaced by a FIFO" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "old\n" });
    var buffer = try openFile(gpa, io, tmp.dir, "file.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    try buffer.edit(id, .insert("local"));
    const version = buffer.document.version;
    try tmp.dir.deleteFile(io, "file.txt");
    try makeFifo(tmp.dir, "file.txt");
    try std.testing.expectError(error.NotRegularFile, buffer.reload(io));
    try expectText(&buffer.document, "localold\n");
    try std.testing.expect(buffer.document.dirty);
    try std.testing.expectEqual(version, buffer.document.version);
}

test "reload of text matching the disk records no history entry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "same.txt", .data = "a\nb\n" });
    var buffer = try openFile(gpa, io, tmp.dir, "same.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    try buffer.edit(id, .insert("x"));
    try expectText(&buffer.document, "xa\nb\n");
    try std.testing.expect(buffer.document.dirty);
    const version = buffer.document.version;
    const position = buffer.history.position;

    // The disk now holds exactly what the buffer does.
    try tmp.dir.writeFile(io, .{ .sub_path = "same.txt", .data = "xa\nb\n" });
    try buffer.reload(io);
    try expectText(&buffer.document, "xa\nb\n");
    try std.testing.expect(!buffer.document.dirty);
    try std.testing.expectEqual(version, buffer.document.version);
    try std.testing.expectEqual(position, buffer.history.position);
    try std.testing.expectEqual(1, buffer.history.entries.items.len);
    try buffer.save(io, .check);
}
