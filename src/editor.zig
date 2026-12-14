const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const Key = @import("key.zig").Key;
const Context = @import("action.zig").Context;
const keymap = @import("keymap.zig");
const Keymap = keymap.Keymap;
const Languages = @import("language.zig").Languages;
const Registers = @import("register.zig").Registers;
const Search = @import("search.zig").Search;
const View = @import("view.zig").View;

/// One view in an `Editor`. Ids are never reused.
pub const ViewId = enum(u32) { _ };

/// The files open in fie: one buffer per file, the views on them, the
/// registers and search the views share and the languages' grammars the buffers
/// borrow. Keys go to the focused view.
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
    /// By the file's absolute path: resolved, with symlinks followed, for a
    /// file that exists, and by its path made absolute for one that doesn't.
    buffers: std.StringArrayHashMapUnmanaged(*Buffer) = .empty,
    views: std.AutoArrayHashMapUnmanaged(ViewId, *View) = .empty,
    next_id: u32 = 0,
    /// The view keys go to; null when no view is open.
    focused: ?ViewId = null,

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
        for (self.views.values()) |view_ptr| {
            view_ptr.deinit();
            self.gpa.destroy(view_ptr);
        }
        self.views.deinit(self.gpa);
        for (self.buffers.keys(), self.buffers.values()) |path, buffer| {
            buffer.deinit();
            self.gpa.destroy(buffer);
            self.gpa.free(path);
        }
        self.buffers.deinit(self.gpa);
        self.registers.deinit();
        self.search.deinit();
        self.languages.deinit();
        self.* = undefined;
    }

    /// The view of the file at `path`, which becomes the focused view. A
    /// file not open yet gets a buffer in its language, as its extension
    /// says, and a view with a cursor at its start; a missing file opens
    /// empty, and saving creates it. When opening fails, nothing is opened.
    pub fn open(self: *Editor, path: []const u8) !ViewId {
        const absolute = try self.identify(path);
        if (self.buffers.get(absolute)) |buffer| {
            self.gpa.free(absolute);
            // A buffer goes with its last view, so it has one.
            const id = for (self.views.keys(), self.views.values()) |id, view_ptr| {
                if (view_ptr.buffer == buffer) break id;
            } else unreachable;
            self.focused = id;
            return id;
        }
        errdefer self.gpa.free(absolute);
        try self.buffers.ensureUnusedCapacity(self.gpa, 1);
        try self.views.ensureUnusedCapacity(self.gpa, 1);

        const grammar = try self.languages.grammarFor(path);
        const buffer = try self.gpa.create(Buffer);
        errdefer self.gpa.destroy(buffer);
        buffer.* = try Buffer.open(self.gpa, self.io, self.dir, path, grammar);
        errdefer buffer.deinit();
        const view_ptr = try self.gpa.create(View);
        errdefer self.gpa.destroy(view_ptr);
        view_ptr.* = try View.init(buffer, .point(0), self.keymap, &self.registers, &self.search);

        const id: ViewId = @fromBackingInt(@intCast(self.next_id));
        self.next_id += 1;
        self.buffers.putAssumeCapacityNoClobber(absolute, buffer);
        self.views.putAssumeCapacityNoClobber(id, view_ptr);
        self.focused = id;
        return id;
    }

    pub fn view(self: *Editor, id: ViewId) *View {
        return self.views.get(id).?;
    }

    /// Save the file of view `id`'s buffer; see `Buffer.save`.
    pub fn save(self: *Editor, id: ViewId) !void {
        try self.view(id).buffer.save(self.io);
    }

    /// Remove view `id`. Its buffer goes with its last view, which fails
    /// with `UnsavedChanges`, removing nothing, while the buffer is dirty,
    /// unless `force`. When the focused view goes, the newest view left is
    /// focused.
    pub fn close(self: *Editor, id: ViewId, force: bool) error{UnsavedChanges}!void {
        const view_ptr = self.view(id);
        const buffer = view_ptr.buffer;
        const last = for (self.views.values()) |other| {
            if (other != view_ptr and other.buffer == buffer) break false;
        } else true;
        if (last and buffer.document.dirty and !force) return error.UnsavedChanges;

        view_ptr.deinit();
        self.gpa.destroy(view_ptr);
        _ = self.views.orderedRemove(id);
        if (last) {
            const index = std.mem.indexOfScalar(*Buffer, self.buffers.values(), buffer).?;
            const path = self.buffers.keys()[index];
            self.buffers.orderedRemoveAt(index);
            buffer.deinit();
            self.gpa.destroy(buffer);
            self.gpa.free(path);
        }
        if (self.focused == id) {
            const ids = self.views.keys();
            self.focused = if (ids.len > 0) ids[ids.len - 1] else null;
        }
    }

    /// Pass `key` to the focused view; with none, nothing happens.
    pub fn handle(self: *Editor, key: Key, context: Context) !void {
        if (self.focused) |id| try self.view(id).handle(key, context);
    }

    /// The absolute path the editor knows the file at `path` by.
    fn identify(self: *Editor, path: []const u8) ![]u8 {
        const real = self.dir.realPathFileAlloc(self.io, path, self.gpa) catch |err| switch (err) {
            error.FileNotFound => {
                const base = try self.dir.realPathFileAlloc(self.io, ".", self.gpa);
                defer self.gpa.free(base);
                return std.fs.path.resolveAlloc(self.gpa, &.{ base, path });
            },
            else => |e| return e,
        };
        defer self.gpa.free(real);
        return self.gpa.dupe(u8, real);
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

test "Editor opens each file once, in its language" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.md", .data = "# notes\n" });
    try tmp.dir.symLink(std.testing.io, "a.zig", "link.zig", .{});
    var editor: Editor = .init(gpa, std.testing.io, tmp.dir, &keymap.default);
    defer editor.deinit();

    const a = try editor.open("a.zig");
    try std.testing.expect(editor.view(a).buffer.syntax != null);
    const notes = try editor.open("notes.md");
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
    try editor.save(id);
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
