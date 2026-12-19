const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const file = @import("file.zig");
const Key = @import("key.zig").Key;
const Context = @import("action.zig").Context;
const EditorAction = @import("action.zig").EditorAction;
const keymap = @import("keymap.zig");
const Keymap = keymap.Keymap;
const Languages = @import("language.zig").Languages;
const Registers = @import("register.zig").Registers;
const Search = @import("search.zig").Search;
const View = @import("view.zig").View;

/// One view in an `Editor`. Ids are never reused.
pub const ViewId = enum(u32) { _ };

/// One document in an editor, numbered from one in creation order.
/// Saving under a new name doesn't change its id. Closed ids are not reused.
pub const BufferId = enum(u32) { _ };

/// Frontend operations available to a binding. A headless caller may
/// instead supply just a common text width for visual motions.
pub const Dispatch = struct {
    text_width: usize = 0,
    provider: ?struct {
        ptr: *anyopaque,
        get: *const fn (*anyopaque, ViewId) Context,
        pickBuffer: *const fn (*anyopaque) Allocator.Error!void,
        pickFile: *const fn (*anyopaque) anyerror!void,
    } = null,

    fn forView(self: Dispatch, id: ViewId) Context {
        if (self.provider) |p| return p.get(p.ptr, id);
        return .{ .text_width = self.text_width };
    }
};

const OpenView = struct {
    ptr: *View,
    buffer_id: BufferId,
};

/// The open buffers and their views, shared registers, search and grammars.
/// Keys go to the focused view.
pub const Editor = struct {
    gpa: Allocator,
    io: std.Io,
    /// Borrowed; paths are relative to it, and it must stay open while the
    /// editor can save.
    dir: std.Io.Dir,
    /// Borrowed; it must outlive the editor.
    keymap: *const Keymap,
    languages: Languages,
    registers: Registers,
    search: Search,
    buffers: std.AutoArrayHashMapUnmanaged(BufferId, *Buffer) = .empty,
    /// Borrows identity keys owned by their buffers. Unnamed buffers have
    /// no entry.
    files: std.StringArrayHashMapUnmanaged(BufferId) = .empty,
    views: std.AutoArrayHashMapUnmanaged(ViewId, OpenView) = .empty,
    next_buffer_id: u32 = 1,
    next_view_id: u32 = 0,
    /// The view keys go to; null when no view is open.
    focused: ?ViewId = null,
    previous: ?ViewId = null,
    recovery_due: Buffer.RecoveryDue = .idle,

    /// Keep the editor in place after `init`: its views point into it.
    pub fn init(gpa: Allocator, io: std.Io, dir: std.Io.Dir, map: *const Keymap) Editor {
        return .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .keymap = map,
            .languages = .init(gpa),
            .registers = .init(gpa),
            .search = .{ .gpa = gpa },
        };
    }

    pub fn deinit(self: *Editor) void {
        for (self.views.values()) |entry| {
            entry.ptr.deinit();
            self.gpa.destroy(entry.ptr);
        }
        self.views.deinit(self.gpa);
        self.files.deinit(self.gpa);
        for (self.buffers.values()) |buffer| {
            buffer.deinit();
            self.gpa.destroy(buffer);
        }
        self.buffers.deinit(self.gpa);
        self.registers.deinit();
        self.search.deinit();
        self.languages.deinit();
        self.* = undefined;
    }

    /// Look up an identity returned by `file.identify` without filesystem
    /// access, creating a buffer or changing focus.
    pub fn findFile(self: *const Editor, identity: []const u8) ?BufferId {
        return self.files.get(identity);
    }

    /// The view of the file at `path`, which becomes the focused view. A
    /// file not open yet gets a buffer in its language, as its extension
    /// says, and a view with a cursor at its start; a missing file opens
    /// empty, and saving creates it. When opening fails, nothing is opened.
    pub fn open(self: *Editor, path: []const u8) !ViewId {
        const absolute = try file.identify(self.gpa, self.io, self.dir, path);
        if (self.findFile(absolute)) |buffer_id| {
            self.gpa.free(absolute);
            const id = self.viewOf(buffer_id) orelse unreachable;
            self.focus(id);
            return id;
        }
        errdefer self.gpa.free(absolute);
        try self.files.ensureUnusedCapacity(self.gpa, 1);
        const id = try self.create(path, absolute);
        self.files.putAssumeCapacityNoClobber(self.view(id).buffer.location.?.identity, self.bufferId(id));
        self.gpa.free(absolute);
        return id;
    }

    /// Focus a new, empty, unnamed buffer.
    pub fn scratch(self: *Editor) !ViewId {
        return self.create(null, null);
    }

    fn create(self: *Editor, path: ?[]const u8, identity: ?[]const u8) !ViewId {
        try self.buffers.ensureUnusedCapacity(self.gpa, 1);
        try self.views.ensureUnusedCapacity(self.gpa, 1);
        const buffer = try self.gpa.create(Buffer);
        errdefer self.gpa.destroy(buffer);
        buffer.* = if (path) |name|
            try Buffer.open(self.gpa, self.io, self.dir, name, identity.?, try self.languages.grammarFor(name))
        else
            try Buffer.init(self.gpa, "", null);
        errdefer buffer.deinit();
        const view_ptr = try self.gpa.create(View);
        errdefer self.gpa.destroy(view_ptr);
        view_ptr.* = try View.init(buffer, .point(0), self.keymap, &self.registers, &self.search);

        const buffer_id: BufferId = @fromBackingInt(self.next_buffer_id);
        const id: ViewId = @fromBackingInt(self.next_view_id);
        self.next_buffer_id += 1;
        self.next_view_id += 1;
        buffer.recovery_due = &self.recovery_due;
        self.buffers.putAssumeCapacityNoClobber(buffer_id, buffer);
        self.views.putAssumeCapacityNoClobber(id, .{ .ptr = view_ptr, .buffer_id = buffer_id });
        self.focus(id);
        return id;
    }

    pub fn view(self: *Editor, id: ViewId) *View {
        return self.views.get(id).?.ptr;
    }

    pub fn bufferId(self: *const Editor, id: ViewId) BufferId {
        return self.views.get(id).?.buffer_id;
    }

    pub fn viewOf(self: *const Editor, number: BufferId) ?ViewId {
        for (self.views.keys(), self.views.values()) |id, entry| {
            if (entry.buffer_id == number) return id;
        }
        return null;
    }

    /// Startup opens paths in order but isn't an interactive focus change.
    pub fn focusFirst(self: *Editor) void {
        self.focused = self.views.keys()[0];
        self.previous = null;
    }

    pub fn focus(self: *Editor, id: ViewId) void {
        std.debug.assert(self.views.contains(id));
        if (self.focused == id) return;
        if (self.focused) |old| self.view(old).clearPending();
        self.previous = self.focused;
        self.focused = id;
        self.view(id).wrapped = null;
    }

    /// Jump once in opening order. Intermediate buffers never become
    /// alternate targets, even with a count greater than the buffer count.
    pub fn cycle(self: *Editor, direction: enum { next, previous }, count: usize) void {
        const current = self.focused orelse return;
        const ids = self.buffers.keys();
        const step = count % ids.len;
        if (step == 0) return;
        const index = self.buffers.getIndex(self.bufferId(current)).?;
        const forward = if (direction == .next) step else ids.len - step;
        const until_wrap = ids.len - index;
        const to = if (forward >= until_wrap) forward - until_wrap else index + forward;
        self.focus(self.viewOf(ids[to]).?);
    }

    pub fn perform(self: *Editor, act: EditorAction, count: ?usize) !void {
        switch (act) {
            .next_buffer => self.cycle(.next, count orelse 1),
            .previous_buffer => self.cycle(.previous, count orelse 1),
            .alternate_buffer, .alternate_or_number => {
                const target = if (act == .alternate_or_number and count != null) blk: {
                    const n = std.math.cast(u32, count.?) orelse return error.NoSuchBuffer;
                    break :blk self.viewOf(@fromBackingInt(n)) orelse return error.NoSuchBuffer;
                } else self.previous orelse return error.NoAlternate;
                self.focus(target);
            },
        }
    }

    pub fn dirtyCount(self: *const Editor) usize {
        var count: usize = 0;
        for (self.buffers.values()) |buffer| {
            if (buffer.document.dirty) count += 1;
        }
        return count;
    }

    /// Report the first unnamed dirty buffer before any writes. For an
    /// I/O failure, identify the failed buffer; earlier writes stand.
    pub fn saveAll(self: *Editor, failed: *BufferId) !void {
        for (self.buffers.keys(), self.buffers.values()) |number, buffer| {
            if (buffer.document.dirty and buffer.location == null) {
                failed.* = number;
                return error.NoFileName;
            }
        }
        for (self.buffers.keys(), self.buffers.values()) |number, buffer| {
            if (!buffer.document.dirty) continue;
            buffer.save(self.io, .check) catch |err| {
                failed.* = number;
                return err;
            };
        }
    }

    /// Save the file of view `id`'s buffer; see `Buffer.save`.
    pub fn save(self: *Editor, id: ViewId, mode: Buffer.SaveMode) !void {
        try self.view(id).buffer.save(self.io, mode);
    }

    /// Reload the file of view `id`'s buffer; see `Buffer.reload`.
    pub fn reload(self: *Editor, id: ViewId) !void {
        try self.view(id).buffer.reload(self.io);
    }

    /// Write the buffer of view `id` to `path`, never replacing an existing
    /// path or an open file. A scratch buffer takes the path; a named
    /// buffer moves to it, leaving its old file untouched. After the atomic
    /// write succeeds, registration cannot fail.
    pub fn saveAs(self: *Editor, id: ViewId, path: []const u8) !void {
        const buffer = self.view(id).buffer;
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
        const absolute = try file.identify(self.gpa, self.io, self.dir, path);
        errdefer self.gpa.free(absolute);
        if (self.findFile(absolute) != null) return error.FileAlreadyOpen;
        if (buffer.location == null) try self.files.ensureUnusedCapacity(self.gpa, 1);
        const old = try buffer.saveAs(self.io, self.dir, path, absolute, try self.languages.grammarFor(path));
        if (old) |previous| _ = self.files.swapRemove(previous.identity);
        self.files.putAssumeCapacityNoClobber(buffer.location.?.identity, self.bufferId(id));
        self.gpa.free(absolute);
        if (old) |previous| previous.deinit(self.gpa);
    }

    fn lastView(self: *const Editor, entry: OpenView) bool {
        for (self.views.values()) |other| {
            if (other.ptr != entry.ptr and other.buffer_id == entry.buffer_id) return false;
        }
        return true;
    }

    /// Check before releasing a viewport that borrows this view's buffer.
    pub fn checkClose(self: *const Editor, id: ViewId, force: bool) error{UnsavedChanges}!void {
        const entry = self.views.get(id).?;
        if (!force and entry.ptr.buffer.document.dirty and self.lastView(entry)) return error.UnsavedChanges;
    }

    /// Closing a hidden view never moves focus. Prefer the alternate when
    /// closing the active one, otherwise take its next neighbor, wrapping.
    pub fn close(self: *Editor, id: ViewId, force: bool) error{UnsavedChanges}!void {
        try self.checkClose(id, force);
        const entry = self.views.get(id).?;
        const buffer = entry.ptr.buffer;
        const last = self.lastView(entry);
        if (self.focused == id) {
            const ids = self.views.keys();
            const index = self.views.getIndex(id).?;
            self.focused = self.previous orelse if (ids.len == 1) null else ids[(index + 1) % ids.len];
            self.previous = null;
        } else if (self.previous == id) self.previous = null;

        entry.ptr.deinit();
        self.gpa.destroy(entry.ptr);
        _ = self.views.orderedRemove(id);
        if (last) {
            if (buffer.location != null) {
                const index = std.mem.indexOfScalar(BufferId, self.files.values(), entry.buffer_id).?;
                self.files.swapRemoveAt(index);
            }
            _ = self.buffers.orderedRemove(entry.buffer_id);
            self.recovery_due = .cleanup;
            buffer.deinit();
            self.gpa.destroy(buffer);
        }
    }

    /// Resolve once, but dispatch each action to the then-current view.
    /// A failed action stops the sequence without undoing earlier actions.
    pub fn handle(self: *Editor, key: Key, dispatch: Dispatch) !void {
        const origin = self.view(self.focused orelse return);
        switch (origin.resolve(key) orelse return) {
            .character => |c| try origin.typeCharacter(c),
            .binding => |binding| for (binding.actions) |act| {
                if (act == .editor) {
                    try self.perform(act.editor, binding.count);
                    continue;
                }
                if (act == .buffer_picker) {
                    const frontend = dispatch.provider orelse return error.FrontendUnavailable;
                    try frontend.pickBuffer(frontend.ptr);
                    return;
                }
                if (act == .file_picker) {
                    const frontend = dispatch.provider orelse return error.FrontendUnavailable;
                    try frontend.pickFile(frontend.ptr);
                    return;
                }
                const id = self.focused orelse break;
                const context: Context = switch (act) {
                    .view => |v| if (v == .half_page or v == .align_cursor) dispatch.forView(id) else .{},
                    .selections => |s| if (s == .move and (s.move.motion == .visual_up or s.move.motion == .visual_down)) dispatch.forView(id) else .{},
                    else => .{},
                };
                try self.view(id).perform(act, binding.count, binding.register, context);
            },
        }
    }
};

fn press(editor: *Editor, keys: []const u8) !void {
    var index: usize = 0;
    while (index < keys.len) {
        if (std.mem.startsWith(u8, keys[index..], "<esc>")) {
            try editor.handle(.{ .code = .escape }, .{});
            index += "<esc>".len;
        } else {
            const len = try std.unicode.utf8ByteSequenceLength(keys[index]);
            try editor.handle(.char(try std.unicode.utf8Decode(keys[index .. index + len])), .{});
            index += len;
        }
    }
}

fn expectText(buffer: *const Buffer, expected: []const u8) !void {
    const doc = &buffer.document;
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "search survives closing its source buffer, empty patterns and missing matches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source", .data = "a.b a.b" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "other", .data = "axb a.b" });
    var editor: Editor = .init(std.testing.allocator, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const source = try editor.open("source");
    try press(&editor, "v2l*");
    const selected = editor.view(source).selectionSet().items.items[0];
    try std.testing.expectEqual(4, selected.anchor);
    try std.testing.expectEqual(7, selected.head);
    try editor.close(source, false);

    const empty = editor.view(try editor.open("empty"));
    try std.testing.expectError(error.EmptyPattern, press(&editor, "*"));
    try std.testing.expectError(error.NoMatch, press(&editor, "n"));
    try std.testing.expect(empty.selectionSet().items.items[0].isEmpty());

    const other = editor.view(try editor.open("other"));
    try press(&editor, "n");
    try std.testing.expectEqual(4, other.selectionSet().items.items[0].anchor);
    try std.testing.expectEqual(7, other.selectionSet().items.items[0].head);
    try press(&editor, "cZ<esc>");
    try expectText(other.buffer, "axb Z");
}

test "scratch ids survive naming, never collide with paths and are not reused after close" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const first = try editor.scratch();
    const second = try editor.scratch();
    try std.testing.expectEqual(1, @backingInt(editor.bufferId(first)));
    try std.testing.expectEqual(2, @backingInt(editor.bufferId(second)));
    try std.testing.expectEqual(0, editor.files.count());
    try std.testing.expectError(error.NoFileName, editor.save(first, .check));
    try editor.close(second, false);
    const named = try editor.open("[scratch 1]");
    try std.testing.expectEqual(3, @backingInt(editor.bufferId(named)));
    try std.testing.expectError(error.FileAlreadyOpen, editor.saveAs(first, "./[scratch 1]"));
    try editor.close(named, false);
    try editor.saveAs(first, "[scratch 1]");
    try std.testing.expectEqual(first, try editor.open("[scratch 1]"));
    try std.testing.expectEqual(1, @backingInt(editor.bufferId(first)));
    try editor.close(first, false);
    const reopened = try editor.open("[scratch 1]");
    try std.testing.expectEqual(4, @backingInt(editor.bufferId(reopened)));
}

test "first write attaches syntax to the same document, selections, anchors and history" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.symLink(io, "src", "alias", .{ .is_directory = true });
    var editor: Editor = .init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.scratch();
    const number = editor.bufferId(id);
    const v = editor.view(id);
    const buf = v.buffer;
    try press(&editor, "iconst x = 1;<esc>gg");
    const anchor = try buf.addAnchor(6);
    defer buf.removeAnchor(anchor);
    const set = v.selections;
    const before = v.selectionSet().items.items[0];
    try std.testing.expect(buf.document.dirty and buf.syntax == null);
    try std.testing.expectError(error.UnsavedChanges, editor.close(id, false));

    try editor.saveAs(id, "alias/name.zig");
    try std.testing.expectEqual(id, try editor.open("src/name.zig"));
    try std.testing.expectEqual(number, editor.bufferId(id));
    try std.testing.expect(v == editor.view(id) and v.buffer == buf);
    try std.testing.expectEqual(set, v.selections);
    try std.testing.expectEqual(before, v.selectionSet().items.items[0]);
    try std.testing.expectEqual(6, buf.anchor(anchor));
    try std.testing.expectEqualStrings("alias/name.zig", buf.location.?.path);
    try std.testing.expectEqual(buf.document.version, buf.syntax.?.version);
    try std.testing.expect(!buf.document.dirty);
    try expectText(buf, "const x = 1;\n");
    // The added LF and the original typing remain separate undo steps.
    try press(&editor, "u");
    try expectText(buf, "const x = 1;");
    try std.testing.expect(buf.document.dirty);
    try press(&editor, "u");
    try expectText(buf, "");
    try press(&editor, "UU");
    try expectText(buf, "const x = 1;\n");
    try std.testing.expect(!buf.document.dirty);
    try press(&editor, "ggi//<esc>");
    try editor.save(id, .check);
    const saved = try tmp.dir.readFileAlloc(io, "src/name.zig", gpa, .unlimited);
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("//const x = 1;\n", saved);
    try std.testing.expectEqual(buf.document.version, buf.syntax.?.version);
}

test "saving an open buffer under a new name moves it and leaves the old file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "c\n" });
    var editor: Editor = .init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const a = try editor.open("a.txt");
    _ = try editor.open("c.txt");
    editor.focus(a);
    try press(&editor, "ix<esc>");
    const number = editor.bufferId(a);
    try editor.saveAs(a, "b.txt");
    try std.testing.expectEqual(number, editor.bufferId(a));
    try std.testing.expectEqual(a, editor.viewOf(number).?);
    try std.testing.expectEqualStrings("b.txt", editor.view(a).buffer.location.?.path);
    try std.testing.expect(!editor.view(a).buffer.document.dirty);
    const old_identity = try file.identify(gpa, io, tmp.dir, "a.txt");
    defer gpa.free(old_identity);
    try std.testing.expectEqual(null, editor.findFile(old_identity));
    const new_identity = try file.identify(gpa, io, tmp.dir, "b.txt");
    defer gpa.free(new_identity);
    try std.testing.expectEqual(number, editor.findFile(new_identity).?);
    const unchanged = try tmp.dir.readFileAlloc(io, "a.txt", gpa, .unlimited);
    defer gpa.free(unchanged);
    try std.testing.expectEqualStrings("a\n", unchanged);
    const moved = try tmp.dir.readFileAlloc(io, "b.txt", gpa, .unlimited);
    defer gpa.free(moved);
    try std.testing.expectEqualStrings("xa\n", moved);
    try std.testing.expectError(error.FileAlreadyOpen, editor.saveAs(a, "c.txt"));
    try std.testing.expectError(error.FileAlreadyOpen, editor.saveAs(a, "b.txt"));
    try std.testing.expectEqual(2, editor.files.count());
    try editor.close(a, false);
    try std.testing.expectEqual(null, editor.findFile(new_identity));
    try std.testing.expectEqual(1, editor.files.count());
}

test "first write refuses files, symlinks, directories, open names and missing parents" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "existing", .data = "original" });
    try tmp.dir.symLink(io, "existing", "link", .{});
    try tmp.dir.symLink(io, "absent", "dangling", .{});
    try tmp.dir.createDir(io, "folder", .default_dir);
    var editor: Editor = .init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    _ = try editor.open("folder/missing");
    const id = try editor.scratch();
    try press(&editor, "idraft<esc>");
    try std.testing.expectError(error.FileAlreadyOpen, editor.saveAs(id, "folder/./missing"));
    for ([_][]const u8{ "existing", "link", "dangling", "folder" }) |path| {
        try std.testing.expectError(error.PathAlreadyExists, editor.saveAs(id, path));
    }
    try std.testing.expectError(error.FileNotFound, editor.saveAs(id, "missing/file.zig"));
    const buf = editor.view(id).buffer;
    try std.testing.expect(buf.document.dirty and buf.location == null and buf.syntax == null);
    try std.testing.expectEqual(1, editor.files.count());
    try expectText(buf, "draft");
    const original = try tmp.dir.readFileAlloc(io, "existing", gpa, .unlimited);
    defer gpa.free(original);
    try std.testing.expectEqualStrings("original", original);
    var link: [32]u8 = undefined;
    try std.testing.expectEqualStrings("existing", link[0..try tmp.dir.readLink(io, "link", &link)]);
    try std.testing.expectEqualStrings("absent", link[0..try tmp.dir.readLink(io, "dangling", &link)]);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "folder/missing", .{}));
    try editor.close(id, true);
}

test "allocation failure never publishes a partial scratch buffer or file association" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn firstWrite(gpa: Allocator) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
            defer editor.deinit();
            const id = editor.scratch() catch |err| {
                try std.testing.expectEqual(0, editor.buffers.count());
                try std.testing.expectEqual(0, editor.views.count());
                try std.testing.expect(editor.focused == null);
                return err;
            };
            const v = editor.view(id);
            try v.buffer.edit(v.selections, .insert("draft"));
            editor.saveAs(id, "out.txt") catch |err| {
                try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "out.txt", .{}));
                try std.testing.expect(editor.view(id) == v);
                try std.testing.expect(v.buffer.location == null and v.buffer.document.dirty);
                try std.testing.expectEqual(0, editor.files.count());
                return err;
            };
            try std.testing.expect(!v.buffer.document.dirty);
            try std.testing.expectEqual(1, editor.files.count());
        }
    }.firstWrite, .{});
}

test "gn and gp count open buffers, make one jump, and preserve the alternate over full cycles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(std.testing.allocator, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const a = try editor.scratch();
    try press(&editor, "gngp");
    try std.testing.expectError(error.NoAlternate, press(&editor, "ga"));
    const b = try editor.scratch();
    const c = try editor.scratch();
    const d = try editor.scratch();
    try editor.close(b, false);
    editor.focusFirst();

    try press(&editor, "2gn");
    try std.testing.expectEqual(d, editor.focused.?);
    try std.testing.expectEqual(a, editor.previous.?);
    try press(&editor, "3gpga");
    try std.testing.expectEqual(a, editor.focused.?);
    try std.testing.expectEqual(d, editor.previous.?);
    try press(&editor, "5gp");
    try std.testing.expectEqual(c, editor.focused.?);
    try std.testing.expectEqual(a, editor.previous.?);
    try press(&editor, "99999999999999999999999999999999999gn");
    // Saturated usize is divisible by three on both 32- and 64-bit targets.
    try std.testing.expectEqual(c, editor.focused.?);
    try std.testing.expectEqual(a, editor.previous.?);
    try press(&editor, "2g<esc>gn");
    try std.testing.expectEqual(d, editor.focused.?);
    try press(&editor, "gzgp");
    try std.testing.expectEqual(c, editor.focused.?);
    for (editor.buffers.values()) |buf| {
        try std.testing.expect(!buf.document.dirty);
        try std.testing.expectEqual(0, buf.history.entries.items.len);
    }
}

test "counted Ctrl-6 and Ctrl-^ use stable ids rather than opening order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(std.testing.allocator, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const first = try editor.scratch();
    const closed = try editor.scratch();
    const third = try editor.scratch();
    try editor.close(closed, false);
    editor.focusFirst();
    try std.testing.expectError(error.NoAlternate, editor.handle(.ctrlChar('6'), .{}));
    try press(&editor, "3");
    try editor.handle(.ctrlChar('^'), .{});
    try std.testing.expectEqual(third, editor.focused.?);
    try press(&editor, "2");
    try std.testing.expectError(error.NoSuchBuffer, editor.handle(.ctrlChar('6'), .{}));
    try std.testing.expectEqual(third, editor.focused.?);
    try std.testing.expectEqual(first, editor.previous.?);
    try editor.handle(.ctrlChar('6'), .{});
    try std.testing.expectEqual(first, editor.focused.?);
    try editor.handle(.ctrlChar('^'), .{});
    try std.testing.expectEqual(third, editor.focused.?);
    try press(&editor, "1");
    try editor.handle(.ctrlChar('6'), .{});
    try std.testing.expectEqual(first, editor.focused.?);
}

test "a binding keeps its register across a focus change and stops on the first error" {
    const map: Keymap = .{
        .normal = &.{
            .{ .key = .char('"'), .then = .{ .actions = &.{.{ .view = .await_register }} } },
            .{ .key = .char('t'), .then = .{ .actions = &.{
                .{ .registers = .yank },
                .{ .editor = .next_buffer },
                .{ .registers = .{ .paste = .after } },
                .{ .view = .{ .half_page = .down } },
                .{ .editor = .previous_buffer },
            } } },
        },
        .select = &.{},
        .insert = &.{},
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "first", .data = "日" });
    var editor: Editor = .init(std.testing.allocator, std.testing.io, tmp.dir, &map);
    defer editor.deinit();
    const first = try editor.open("first");
    const second = try editor.scratch();
    editor.focusFirst();
    try std.testing.expectError(error.LayoutUnavailable, press(&editor, "\"zt"));
    try std.testing.expectEqual(second, editor.focused.?);
    try std.testing.expectEqualStrings("日", editor.registers.get('z')[0]);
    try expectText(editor.view(second).buffer, "日");
    try std.testing.expect(!editor.view(first).buffer.document.dirty);
    try std.testing.expect(editor.view(first).register == null);
    try std.testing.expect(editor.view(second).register == null);
}

test "cycle in opening order through gaps, prefer alternate on close, otherwise next neighbor" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(std.testing.allocator, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const a = try editor.open("one");
    const b = try editor.open("two");
    const c = try editor.open("three");
    const d = try editor.scratch();
    editor.focusFirst();
    try std.testing.expectEqual(a, editor.focused.?);
    try std.testing.expect(editor.previous == null);
    try editor.close(a, false);
    try std.testing.expectEqual(b, editor.focused.?);
    editor.cycle(.previous, 1);
    try std.testing.expectEqual(d, editor.focused.?);
    try editor.saveAs(d, "named");
    editor.cycle(.next, 1);
    try std.testing.expectEqual(b, editor.focused.?);
    try editor.close(c, false);
    try std.testing.expectEqual(d, editor.previous.?);
    try editor.close(b, false);
    try std.testing.expectEqual(d, editor.focused.?);
    try std.testing.expect(editor.previous == null);
    editor.cycle(.next, 1);
    try std.testing.expectEqual(d, editor.focused.?);
    try std.testing.expect(editor.previous == null);
}

test "save all stops at the failed write, keeping the saved prefix and dirty remainder" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const first = try editor.open("first");
    const bad = try editor.open("missing/file");
    const last = try editor.open("last");
    for ([_]ViewId{ first, bad, last }) |id| try editor.view(id).pasteText("x");
    var failed: BufferId = undefined;
    try std.testing.expectError(error.FileNotFound, editor.saveAll(&failed));
    try std.testing.expectEqual(editor.bufferId(bad), failed);
    try std.testing.expect(!editor.view(first).buffer.document.dirty);
    try std.testing.expect(editor.view(bad).buffer.document.dirty);
    try std.testing.expect(editor.view(last).buffer.document.dirty);
    try std.testing.expectEqual(last, editor.focused.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "last", .{}));
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, "first", gpa, .unlimited);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("x\n", bytes);
}

test "saving refuses a path that now leads to a different file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
    try tmp.dir.symLink(io, "a.txt", "link.txt", .{});
    var editor: Editor = .init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const first = try editor.open("link.txt");
    const second = try editor.open("b.txt");
    try tmp.dir.deleteFile(io, "link.txt");
    try tmp.dir.symLink(io, "b.txt", "link.txt", .{});
    try editor.view(first).pasteText("x");

    try std.testing.expectError(error.PathRedirected, editor.save(first, .overwrite));
    var failed: BufferId = undefined;
    try std.testing.expectError(error.PathRedirected, editor.saveAll(&failed));
    try std.testing.expectEqual(editor.bufferId(first), failed);
    try std.testing.expect(editor.view(first).buffer.document.dirty);
    for ([_]struct { path: []const u8, expected: []const u8 }{
        .{ .path = "a.txt", .expected = "a\n" },
        .{ .path = "b.txt", .expected = "b\n" },
    }) |entry| {
        const bytes = try tmp.dir.readFileAlloc(io, entry.path, gpa, .unlimited);
        defer gpa.free(bytes);
        try std.testing.expectEqualStrings(entry.expected, bytes);
    }

    const b_identity = try file.identify(gpa, io, tmp.dir, "b.txt");
    defer gpa.free(b_identity);
    try std.testing.expectEqual(editor.bufferId(second), editor.findFile(b_identity).?);
    const a_identity = try file.identify(gpa, io, tmp.dir, "a.txt");
    defer gpa.free(a_identity);
    try std.testing.expectEqual(editor.bufferId(first), editor.findFile(a_identity).?);
}

test "save all reports a file changed on disk without overwriting it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "original" });
    var editor: Editor = .init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const id = try editor.open("notes.txt");
    try editor.view(id).pasteText("local");
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "external change" });

    var failed: BufferId = undefined;
    try std.testing.expectError(error.FileChanged, editor.saveAll(&failed));
    try std.testing.expectEqual(editor.bufferId(id), failed);
    const buffer = editor.view(id).buffer;
    try std.testing.expect(buffer.document.dirty);
    try expectText(buffer, "olocalriginal");
    const bytes = try tmp.dir.readFileAlloc(io, "notes.txt", gpa, .unlimited);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("external change", bytes);
}

test "findFile finds unsaved edits through a symlink without opening or focusing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "abc" });
    try tmp.dir.symLink(io, "notes.txt", "alias.txt", .{});
    var editor: Editor = .init(gpa, io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const notes = try editor.open("notes.txt");
    try press(&editor, "d");
    const current = try editor.scratch();

    const alias = try file.identify(gpa, io, tmp.dir, "./alias.txt");
    defer gpa.free(alias);
    const found = editor.findFile(alias).?;
    try std.testing.expectEqual(editor.bufferId(notes), found);
    try expectText(editor.buffers.get(found).?, "bc");
    const unknown = try file.identify(gpa, io, tmp.dir, "other.txt");
    defer gpa.free(unknown);
    try std.testing.expectEqual(null, editor.findFile(unknown));
    try std.testing.expectEqual(2, editor.buffers.count());
    try std.testing.expectEqual(2, editor.views.count());
    try std.testing.expectEqual(current, editor.focused.?);
    try std.testing.expectEqual(notes, editor.previous.?);

    try editor.close(notes, true);
    try std.testing.expectEqual(null, editor.findFile(alias));
}

test "Editor opens each file once, in its language" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "# notes\n" });
    try tmp.dir.symLink(std.testing.io, "a.zig", "link.zig", .{});
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();

    const a = try editor.open("a.zig");
    try std.testing.expect(editor.view(a).buffer.syntax != null);
    const notes = try editor.open("notes.txt");
    try std.testing.expect(editor.view(notes).buffer.syntax == null);
    try std.testing.expectEqual(notes, editor.focused.?);
    // The same file by another path is the same view, which gets focus.
    try std.testing.expectEqual(a, try editor.open("./a.zig"));
    try std.testing.expectEqual(a, try editor.open("link.zig"));
    try std.testing.expectEqual(a, editor.focused.?);
    try std.testing.expectEqual(2, editor.buffers.count());

    // Two files in one language share its grammar.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.zig", .data = "" });
    const b = try editor.open("b.zig");
    try std.testing.expectEqual(editor.view(a).buffer.syntax.?.grammar, editor.view(b).buffer.syntax.?.grammar);
}

test "language highlights follow edits and undo in opened files" {
    const highlight = @import("highlight.zig");
    const theme = @import("theme.zig").night;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var spans: std.ArrayList(highlight.Highlight) = .empty;
    defer spans.deinit(gpa);

    const Case = struct { []const u8, []const u8, []const u8, highlight.HighlightId };
    for ([_]Case{
        .{ "readme.md", "# Title\n", "Title", .@"markup.heading.1" },
        .{ "app.yml", "port: 8080\n", "port", .property },
        .{ "app.json", "{\"key\": \"value\"}\n", "key", .property },
        .{ "paper.tex", "\\section{Title}\n", "Title", .@"markup.heading.3" },
        .{ "app.toml", "[app]\nport = 8080\n", "port", .property },
        .{ "main.c", "int main(void) { return 0; }\n", "main", .function },
        .{ "main.py", "def greet(name):\n    return name\n", "greet", .function },
        .{ "main.jl", "function square(x)\n    return x * x\nend\n", "function", .@"keyword.function" },
        .{ "config.fish", "if test -n \"$x\"\n    echo hi\nend\n", "if", .@"keyword.conditional" },
        .{ "build.sh", "echo \"hello\"\n", "echo", .@"function.builtin" },
        .{ "paper.typ", "= Title\n", "Title", .@"markup.heading.1" },
    }) |case| {
        const path, const source, const token, const id = case;
        errdefer std.debug.print("highlighting {s} in {s}\n", .{ token, path });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = source });
        const view = editor.view(try editor.open(path));
        const buf = view.buffer;
        const start = std.mem.indexOf(u8, source, token).?;
        for ([_]usize{ 0, 1, 0 }, 0..) |shift, step| {
            if (step == 1) {
                try press(&editor, "i");
                try view.pasteText("\n");
                try press(&editor, "<esc>");
            } else if (step == 2) try press(&editor, "u");
            const range = @import("document.zig").Range{ .start = start + shift, .end = start + shift + token.len };
            try buf.syntax.?.highlights(gpa, &buf.document, range, &spans);
            try std.testing.expectEqualSlices(highlight.Highlight, &.{.{ .range = range, .id = id }}, spans.items);
            try std.testing.expect(!std.meta.eql(theme.ui.get(.text).fg, theme.highlights.get(id).fg));
        }
    }
}

test "language queries capture parameters, keywords, docs and commands at their boundaries" {
    const highlight = @import("highlight.zig");
    const Range = @import("document.zig").Range;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    var spans: std.ArrayList(highlight.Highlight) = .empty;
    defer spans.deinit(gpa);

    const python =
        \\from __future__ import annotations
        \\from pkg import name
        \\def gen():
        \\    yield from items
        \\    raise ValueError() from cause
        \\
    ;
    const julia =
        \\("tuple text", function (x) x end)
        \\"real docs"
        \\function g() end
        \\module M
        \\"inner docs"
        \\function f() end
        \\end
        \\function h(x)
        \\    "local identifier text"
        \\    x
        \\    "local call text"
        \\    g()
        \\end
        \\
    ;

    // Search in order so repeated tokens can have different captures.
    const Token = struct { []const u8, highlight.HighlightId };
    const Case = struct { []const u8, []const u8, []const Token };
    for ([_]Case{
        .{ "params.c", "void run(char **argv, int size, int values[size], int (*matrix)[4]);", &.{
            .{ "argv", .@"variable.parameter" },
            .{ "size", .@"variable.parameter" },
            .{ "values", .@"variable.parameter" },
            .{ "size", .variable },
            .{ "matrix", .@"variable.parameter" },
        } },
        .{ "keywords.py", python, &.{
            .{ "from", .@"keyword.import" },
            .{ "from", .@"keyword.import" },
            .{ "from", .keyword },
            .{ "from", .@"keyword.exception" },
        } },
        .{ "docs.jl", julia, &.{
            .{ "tuple text", .string },
            .{ "real docs", .@"string.documentation" },
            .{ "inner docs", .@"string.documentation" },
            .{ "local identifier text", .string },
            .{ "local call text", .string },
        } },
        .{ "commands.tex", "\\section{}\n\\if ab\\else\\fi\n", &.{
            .{ "\\section", .module },
            .{ "\\if", .@"keyword.conditional" },
        } },
        .{ "closure.typ", "#let identity = x => x\n", &.{
            .{ "x", .@"variable.parameter" },
            .{ "x", .variable },
        } },
    }) |case| {
        const path, const source, const expected = case;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = source });
        const buf = editor.view(try editor.open(path)).buffer;
        var offset: usize = 0;
        for (expected) |item| {
            const token, const id = item;
            errdefer std.debug.print("highlighting {s} in {s} at {d}\n", .{ token, path, offset });
            const start = std.mem.indexOfPos(u8, source, offset, token).?;
            const range = Range{ .start = start, .end = start + token.len };
            try buf.highlights(range, &spans);
            try std.testing.expectEqualSlices(highlight.Highlight, &.{.{ .range = range, .id = id }}, spans.items);
            offset = range.end;
        }
    }
}

test "headless visual keys fail without falling back or leaking the count to the next motion" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "text", .data = "abcdefghij\nxyz\nend" });
    var editor: Editor = .init(std.testing.allocator, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();
    const view_ptr = editor.view(try editor.open("text"));
    const doc = &view_ptr.buffer.document;

    try editor.handle(.char('2'), .{});
    try std.testing.expectError(error.LayoutUnavailable, editor.handle(.altChar('j'), .{}));
    try std.testing.expectEqual(0, view_ptr.selectionSet().items.items[0].cursor(doc));
    try editor.handle(.char('j'), .{});
    try std.testing.expectEqual(11, view_ptr.selectionSet().items.items[0].cursor(doc));
    try std.testing.expectError(error.LayoutUnavailable, editor.handle(.{ .code = .up }, .{}));
    try editor.handle(.{ .code = .up }, .{ .text_width = 8 });
    try std.testing.expectEqual(8, view_ptr.selectionSet().items.items[0].cursor(doc));
}

test "Editor sends keys to the focused view and saves its file" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();

    // A missing file opens empty, and saving creates it; `new.zig` and
    // `./new.zig` are one file before it exists too.
    const id = try editor.open("new.zig");
    try std.testing.expectEqual(id, try editor.open("./new.zig"));
    try press(&editor, "ihi<esc>");
    try expectText(editor.view(id).buffer, "hi");
    try editor.save(id, .check);
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "new.zig", gpa, .unlimited);
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("hi\n", saved);
}

test "Editor refuses to close a file's last view with unsaved changes" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "abc\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "xyz\n" });
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();

    const a = try editor.open("a.txt");
    const b = try editor.open("b.txt");
    try press(&editor, "d");
    try std.testing.expectError(error.UnsavedChanges, editor.close(b, false));
    try std.testing.expectEqual(2, editor.views.count());
    // Forced, it goes with its buffer, and the view left is focused.
    try editor.close(b, true);
    try std.testing.expectEqual(1, editor.buffers.count());
    try std.testing.expectEqual(a, editor.focused.?);
    // Opening it again reads the file, without the deletion.
    const again = try editor.open("b.txt");
    try std.testing.expect(again != b);
    try expectText(editor.view(again).buffer, "xyz\n");
    // A saved buffer closes without force; with no view left, none is
    // focused and keys do nothing.
    try editor.close(a, false);
    try editor.close(again, false);
    try std.testing.expectEqual(null, editor.focused);
    try press(&editor, "d");
}

test "Editor opens nothing when opening fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn open(gpa: Allocator, dir: std.Io.Dir) !void {
            var editor: Editor = .init(gpa, std.testing.io, dir, &keymap.default);
            defer editor.deinit();
            _ = editor.open("a.zig") catch |err| {
                try std.testing.expectEqual(0, editor.buffers.count());
                try std.testing.expectEqual(0, editor.views.count());
                try std.testing.expectEqual(null, editor.focused);
                return err;
            };
        }
    }.open, .{tmp.dir});
}
