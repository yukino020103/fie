const std = @import("std");
const fie = @import("fie");
const terminal = @import("terminal.zig");
const Renderer = @import("renderer.zig").Renderer;
const Message = @import("renderer.zig").Message;
const Depth = @import("theme.zig").Depth;
const Key = fie.key.Key;
const Prompt = @import("prompt.zig").Prompt;
const Session = @import("search.zig").Session;
const Overlay = @import("renderer.zig").Overlay;

pub fn run(process: std.process.Init, path: ?[]const u8) !void {
    var editor = fie.editor.Editor.init(process.gpa, process.io, .cwd(), &fie.keymap.default);
    defer editor.deinit();
    const id = if (path) |name| try editor.open(name) else try editor.scratch();
    const view = editor.view(id);
    var label: [std.fmt.count("[scratch {d}]", .{std.math.maxInt(u32)})]u8 = undefined;
    const scratch = if (path == null)
        std.fmt.bufPrint(&label, "[scratch {d}]", .{@backingInt(editor.bufferId(id))}) catch unreachable
    else
        "";
    var app = try App.init(&editor, id);
    defer app.deinit();
    const viewport = &app.viewport;
    var frame = std.heap.ArenaAllocator.init(process.gpa);
    defer frame.deinit();
    var term: terminal.Terminal = undefined;
    try term.init(process);
    defer term.deinit();

    const depth = Depth.detect(&term.vx.caps, process.environ_map.get("TERM") orelse "");
    var renderer = Renderer.init(&fie.theme.night, depth);
    defer renderer.deinit(process.gpa);
    while (true) {
        const event = try term.nextEvent();
        const quit = app.dispatch(event) catch |err| failed: {
            app.message = .{ .err = switch (err) {
                error.UnsavedChanges => "Unsaved changes. Use :w to save or :q! to discard.",
                error.UnknownCommand => "Unknown command. Use :w, :q, :wq or :q!",
                error.AlreadyNamed => "This buffer already has a file. Use :w to save it.",
                error.FileAlreadyOpen => "That file is already open. Choose a new path.",
                error.PathAlreadyExists => "Path already exists. Choose a new path.",
                error.BadPathName => "Invalid file name.",
                error.FileNotFound => "File or parent directory not found.",
                error.AccessDenied, error.PermissionDenied => "Permission denied.",
                error.NoPreviousSearch => "No previous search. Use /, ? or * to search.",
                error.EmptyPattern => "Cannot search for an empty selection.",
                error.NoMatch => "No match in this file.",
                else => @errorName(err),
            } };
            break :failed false;
        };
        // The viewport must release its anchor before the editor frees the buffer.
        if (quit) return;

        const screen = term.window().screen;
        const overlay = app.overlay();
        if (screen.height >= 3 and app.bottom_only) {
            renderer.drawBottom(screen, app.message, overlay.prompt);
        } else {
            _ = frame.reset(.retain_capacity);
            renderer.fit(viewport, screen);
            app.reveal();
            const name = if (view.buffer.location) |file| file.path else scratch;
            try renderer.draw(frame.allocator(), screen, view, viewport, name, app.message, overlay);
        }
        try term.present();
    }
}

/// A prompt takes input focus without changing the document mode.
const App = struct {
    editor: *fie.editor.Editor,
    id: fie.editor.ViewId,
    viewport: fie.viewport.Viewport,
    focus: union(enum) { document, command, search: Session } = .document,
    prompt: Prompt = .{ .prefix = ':' },
    message: ?Message = null,
    bottom_only: bool = false,

    fn init(editor: *fie.editor.Editor, id: fie.editor.ViewId) !App {
        return .{
            .editor = editor,
            .id = id,
            .viewport = try .init(editor.view(id).buffer, 0, 0),
        };
    }

    fn deinit(self: *App) void {
        if (self.focus == .search) self.focus.search.deinit();
        self.viewport.deinit();
        self.prompt.deinit(self.editor.gpa);
    }

    fn overlay(self: *const App) Overlay {
        return .{
            .prompt = if (self.focus == .document) null else &self.prompt,
            .search = if (self.focus == .search) &self.focus.search else null,
        };
    }

    fn reveal(self: *App) void {
        if (self.focus == .search) {
            const session = &self.focus.search;
            if (session.result == .found) {
                const set = &session.preview;
                self.viewport.revealPosition(set.items.items[set.primary].cursor(&self.viewport.buffer.document));
            }
        } else self.viewport.revealCursor(self.editor.view(self.id));
    }

    fn wrapMessage(direction: fie.search.Direction) Message {
        return .{ .info = switch (direction) {
            .forward => "Search wrapped to beginning",
            .backward => "Search wrapped to end",
        } };
    }

    fn cancel(self: *App) void {
        if (self.focus == .search) {
            self.focus.search.restore();
            self.focus.search.deinit();
        }
        self.focus = .document;
    }

    fn preview(self: *App, appended: bool) !void {
        const session = &self.focus.search;
        try session.update(self.prompt.text.items, appended);
        self.message = if (session.result == .missing) .{ .err = "No matches" } else if (session.wrapped) wrapMessage(session.direction) else null;
    }

    fn promptEvent(self: *App, event: terminal.Event) !bool {
        const old_len = self.prompt.text.items.len;
        const at_end = self.prompt.cursor == old_len;
        self.bottom_only = true;
        switch (event) {
            .resize => unreachable,
            .text, .paste => |text| try self.prompt.insert(self.editor.gpa, text),
            .key => |key| switch (try self.prompt.handle(self.editor.gpa, self.editor.keymap, key)) {
                .editing => {},
                .cancel => {
                    self.bottom_only = self.focus == .command;
                    self.message = null;
                    self.cancel();
                    return false;
                },
                .submit => {
                    self.bottom_only = false;
                    if (self.focus == .command) {
                        self.focus = .document;
                        return self.execute(self.prompt.text.items);
                    }
                    const session = &self.focus.search;
                    if (!try session.confirm(self.prompt.text.items)) {
                        self.message = .{ .err = "No matches" };
                        return false;
                    }
                    self.message = if (session.wrapped) wrapMessage(session.direction) else null;
                    session.deinit();
                    self.focus = .document;
                    return false;
                },
            },
        }
        // All prompt edits insert or remove bytes. Cursor motion alone
        // leaves the candidate and document cells unchanged.
        const len = self.prompt.text.items.len;
        if (self.focus == .search and (len != old_len or self.focus.search.stale())) {
            self.bottom_only = false;
            try self.preview(at_end and len > old_len);
        }
        return false;
    }

    /// True only for a successful quit request.
    fn dispatch(self: *App, event: terminal.Event) !bool {
        self.bottom_only = false;
        errdefer {
            self.bottom_only = false;
            self.cancel();
        }
        if (event == .resize) {
            if (self.focus == .search and self.focus.search.stale()) try self.preview(false);
            return false;
        }
        if (self.focus != .document) return self.promptEvent(event);

        self.message = null;
        const view = self.editor.view(self.id);
        switch (event) {
            .resize => unreachable,
            .key => |key| {
                if (view.mode != .insert and view.prefix == null and !view.awaiting_register and
                    (key.eql(.char(':')) or key.eql(.char('/')) or key.eql(.char('?'))))
                {
                    const count = view.count orelse 1;
                    view.clearPending();
                    self.prompt.reset(@intCast(key.code.char));
                    if (key.code.char == ':') {
                        self.focus = .command;
                        self.bottom_only = true;
                    } else {
                        self.focus = .{ .search = try Session.init(view, &self.viewport, if (key.code.char == '/') .forward else .backward, count) };
                    }
                } else {
                    try self.editor.handle(key, .{ .viewport = &self.viewport });
                    if (view.wrapped) |dir| self.message = wrapMessage(dir);
                }
            },
            .text, .paste => |text| {
                if (event == .paste or view.mode == .insert) {
                    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
                    if (std.mem.indexOf(u8, text, "\r\n") != null) {
                        const copy = try self.editor.gpa.dupe(u8, text);
                        defer self.editor.gpa.free(copy);
                        try view.pasteText(fie.file.stripCr(copy));
                    } else try view.pasteText(text);
                }
            },
        }
        return false;
    }

    fn execute(self: *App, cmd: []const u8) !bool {
        if (cmd.len == 0) return false;
        if (std.mem.eql(u8, cmd, "q!")) return true;
        if (std.mem.eql(u8, cmd, "q")) {
            if (self.editor.view(self.id).buffer.document.dirty) return error.UnsavedChanges;
            return true;
        }
        const split = std.mem.findAny(u8, cmd, " \t") orelse cmd.len;
        const name = cmd[0..split];
        const quit = std.mem.eql(u8, name, "wq");
        if (!quit and !std.mem.eql(u8, name, "w")) return error.UnknownCommand;

        // Only the separator is syntax. Spaces within a path are literal.
        const path = std.mem.trimStart(u8, cmd[split..], " \t");
        if (path.len != 0) {
            if (std.mem.findAny(u8, path, "\r\n") != null) return error.BadPathName;
            try self.editor.saveNew(self.id, path);
        } else if (self.editor.view(self.id).buffer.location == null) {
            self.prompt.reset(':');
            try self.prompt.insert(self.editor.gpa, if (quit) "wq " else "w ");
            self.focus = .command;
            self.bottom_only = true;
            return false;
        } else {
            try self.editor.save(self.id);
        }
        self.message = .{ .info = "Written" };
        return quit;
    }
};

test {
    _ = terminal;
    _ = Renderer;
}

fn press(app: *App, key: Key) !void {
    try std.testing.expect(!try app.dispatch(.{ .key = key }));
}

test "empty search closes silently, reuses a saved pattern, and keeps a failed pattern editable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "abc abc abc" });
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.open("a"));
    defer app.deinit();
    const view = editor.view(app.id);
    const enter: Key = .{ .code = .enter };
    const Selection = fie.selection.Selection;
    for ("/?") |prefix| {
        try press(&app, .char(prefix));
        try press(&app, enter);
        try std.testing.expect(app.focus == .document and app.message == null);
        try std.testing.expectEqual(Selection{ .anchor = 0, .head = 1 }, view.selectionSet().items.items[0]);
        try std.testing.expect(editor.search.literal == null);
    }

    try press(&app, .char('2'));
    try press(&app, .char('/'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "abc" }));
    const preview = &app.focus.search.preview;
    const destination: Selection = .{ .anchor = 8, .head = 11 };
    try std.testing.expectEqual(destination, preview.items.items[0]);
    try std.testing.expectEqual(0, view.selectionSet().items.items[0].anchor);
    try press(&app, .ctrlChar('b'));
    try std.testing.expect(app.bottom_only);
    try press(&app, .ctrlChar('e'));
    try press(&app, enter);
    try std.testing.expectEqual(destination, view.selectionSet().items.items[0]);
    try press(&app, .char('?'));
    try press(&app, enter);
    try std.testing.expectEqual(Selection{ .anchor = 7, .head = 4 }, view.selectionSet().items.items[0]);
    try press(&app, .char('n'));
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 0 }, view.selectionSet().items.items[0]);

    try press(&app, .char('/'));
    try press(&app, .char('x'));
    try press(&app, .char('y'));
    try press(&app, enter);
    try std.testing.expect(app.focus == .search and app.focus.search.result == .missing);
    try std.testing.expectEqualStrings("No matches", app.message.?.err);
    try std.testing.expectEqualStrings("abc", editor.search.literal.?.text);
    try std.testing.expectEqual(fie.search.Direction.backward, editor.search.direction);
    try press(&app, .ctrlChar('u'));
    try press(&app, .char('b'));
    try press(&app, enter);
    try std.testing.expectEqual(Selection{ .anchor = 1, .head = 2 }, view.selectionSet().items.items[0]);
    try std.testing.expectEqualStrings("b", editor.search.literal.?.text);
    try std.testing.expectEqual(0, view.buffer.history.entries.items.len);
    try std.testing.expect(!view.buffer.document.dirty);
}

test "preview refinement and cancellation restore committed selections, highlights and scroll anchor" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "x\nx\ncat\n1\n2\n3\n4\ncar" });
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.open("a"));
    defer app.deinit();
    const view = editor.view(app.id);
    const vp = &app.viewport;
    vp.width = 10;
    vp.height = 3;
    try press(&app, .char('*'));
    app.reveal();
    const original = view.selectionSet().items.items[0];
    const top = view.buffer.anchor(vp.anchor);
    try press(&app, .char('/'));
    try press(&app, .char('c'));
    try press(&app, .char('a'));
    try std.testing.expectEqual(4, app.focus.search.preview.items.items[0].anchor);
    try press(&app, .char('r'));
    app.reveal();
    try std.testing.expect(view.buffer.anchor(vp.anchor) > top);
    try press(&app, .char('z'));
    app.reveal();
    try std.testing.expectEqual(top, view.buffer.anchor(vp.anchor));
    try press(&app, .{ .code = .backspace });
    try press(&app, .{ .code = .backspace });
    try std.testing.expectEqual(4, app.focus.search.preview.items.items[0].anchor);
    try press(&app, .char('r'));
    app.reveal();
    try press(&app, .ctrlChar('['));
    try std.testing.expectEqual(top, view.buffer.anchor(vp.anchor));
    try std.testing.expectEqual(original, view.selectionSet().items.items[0]);
    try std.testing.expect(view.show_matches);
    try std.testing.expectEqualStrings("x", editor.search.literal.?.text);
    try std.testing.expectEqual(1, view.buffer.anchors.count());
}

test "confirmation recomputes after edits and merges only the preview until Enter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "ab 日 end 日" });
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.open("a"));
    defer app.deinit();
    const view = editor.view(app.id);
    try view.buffer.addSelection(view.selections, .point(1));
    try press(&app, .char('/'));
    try press(&app, .char('日'));
    try std.testing.expectEqual(2, view.selectionSet().items.items.len);
    try std.testing.expectEqual(1, app.focus.search.preview.items.items.len);
    const agent = try view.buffer.addSelectionSet(.point(0));
    try view.buffer.edit(agent, .insert("xxx"));
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqual(1, view.selectionSet().items.items.len);
    try std.testing.expectEqual(fie.selection.Selection{ .anchor = 6, .head = 9 }, view.selectionSet().items.items[0]);
    try press(&app, .char('v'));
    try press(&app, .char('/'));
    try press(&app, .char('日'));
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqual(fie.view.Mode.select, view.mode);
    try std.testing.expectEqual(fie.selection.Selection{ .anchor = 6, .head = 17 }, view.selectionSet().items.items[0]);
    try std.testing.expectEqual(1, view.buffer.history.entries.items.len);
}

test "scratch writes prompt for a literal path and respect quit only after success" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.scratch());
    defer app.deinit();
    const enter: terminal.Event = .{ .key = .{ .code = .enter } };
    try press(&app, .char('i'));
    try press(&app, .char('x'));
    try press(&app, .{ .code = .escape });
    try std.testing.expectError(error.UnsavedChanges, app.execute("q"));
    try press(&app, .char(':'));
    try press(&app, .char('w'));
    try std.testing.expect(!try app.dispatch(enter));
    try std.testing.expectEqualStrings("w ", app.prompt.text.items);
    try press(&app, .{ .code = .escape });
    try std.testing.expect(app.focus == .document);
    try std.testing.expect(!try app.execute("wq"));
    try std.testing.expectEqualStrings("wq ", app.prompt.text.items);
    try std.testing.expect(!try app.dispatch(.{ .paste = "missing/file" }));
    try std.testing.expectError(error.FileNotFound, app.dispatch(enter));
    try std.testing.expect(app.focus == .document);
    try std.testing.expectError(error.UnsavedChanges, app.execute("q"));
    try std.testing.expect(!try app.execute("wq"));
    try std.testing.expect(!try app.dispatch(.{ .paste = "日 notes.txt" }));
    try std.testing.expect(try app.dispatch(enter));
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "日 notes.txt", gpa, .unlimited);
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("x\n", saved);
    try std.testing.expectError(error.AlreadyNamed, app.execute("w other"));
    try std.testing.expectError(error.AlreadyNamed, app.execute("wq other"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "other", .{}));
}

test "commands only execute on Enter, and a failed write or dirty quit stays open" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.open("missing/file"));
    defer app.deinit();
    const enter: terminal.Event = .{ .key = .{ .code = .enter } };
    try press(&app, .char('i'));
    try press(&app, .char(':'));
    try press(&app, .{ .code = .escape });
    try press(&app, .char(':'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "q!\n" }));
    try std.testing.expectError(error.UnknownCommand, app.dispatch(enter));
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try press(&app, .char('日'));
    try press(&app, .{ .code = .backspace });
    try std.testing.expectError(error.UnsavedChanges, app.dispatch(enter));
    try press(&app, .char(':'));
    try press(&app, .char('w'));
    try press(&app, .char('q'));
    try std.testing.expectError(error.FileNotFound, app.dispatch(enter));
    try std.testing.expect(editor.view(app.id).buffer.document.dirty);
    try press(&app, .char(':'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "q!" }));
    try press(&app, .{ .code = .escape });
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try press(&app, .char('!'));
    try std.testing.expect(try app.dispatch(enter));
}

test "editing a command does not change the document; Ctrl-[ cancels without running it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.open("note"));
    defer app.deinit();
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try press(&app, .ctrlChar('['));
    try press(&app, .char('i'));
    try press(&app, .char('x'));
    try press(&app, .ctrlChar('['));
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try press(&app, .ctrlChar('a'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "w" }));
    try std.testing.expect(try app.dispatch(.{ .key = .{ .code = .enter } }));
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "note", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("x\n", saved);
}

test "terminal paste respects mode, preserves registers, and writes normalized literal content" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "ab\n" });
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app = try App.init(&editor, try editor.open("note"));
    defer app.deinit();
    try press(&app, .char('y'));
    try std.testing.expect(!try app.dispatch(.{ .paste = ":q!\r\n" }));
    const view = editor.view(app.id);
    const doc = &view.buffer.document;
    const pasted = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(pasted);
    try std.testing.expectEqualStrings("a:q!\nb\n", pasted);
    try press(&app, .char('v'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "x" }));
    try std.testing.expectEqual(fie.view.Mode.normal, view.mode);
    try press(&app, .char('i'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "y\r\n" }));
    try press(&app, .{ .code = .escape });
    try std.testing.expectEqualStrings("a", editor.registers.get('"')[0]);
    try press(&app, .char(':'));
    try press(&app, .char('w'));
    try press(&app, .{ .code = .enter });
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "note", gpa, .unlimited);
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("ay\nxb\n", saved);
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try std.testing.expect(try app.dispatch(.{ .key = .{ .code = .enter } }));
}
