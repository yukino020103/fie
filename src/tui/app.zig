const std = @import("std");
const fie = @import("fie");
const terminal = @import("terminal.zig");
const Renderer = @import("renderer.zig").Renderer;
const Message = @import("renderer.zig").Message;
const Depth = @import("theme.zig").Depth;
const Key = fie.key.Key;
const Prompt = @import("prompt.zig").Prompt;

pub fn run(process: std.process.Init, path: []const u8) !void {
    var editor = fie.editor.Editor.init(process.gpa, process.io, .cwd(), &fie.keymap.default);
    defer editor.deinit();
    const id = try editor.open(path);
    const view = editor.view(id);
    var viewport = try fie.viewport.Viewport.init(view.buffer, 0, 0);
    defer viewport.deinit();
    var app: App = .{ .editor = &editor, .id = id };
    defer app.deinit();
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
        const cancel = app.prompting and event == .key and editor.keymap.promptAction(event.key) == .cancel;
        const quit = app.dispatch(event, viewport.width) catch |err| failed: {
            app.message = .{ .err = switch (err) {
                error.UnsavedChanges => "Unsaved changes. Use :w to save or :q! to discard.",
                error.UnknownCommand => "Unknown command. Use :w, :q, :wq or :q!",
                error.NoPreviousSearch => "No previous search. Use * to search for the selection.",
                error.EmptyPattern => "Cannot search for an empty selection.",
                error.NoMatch => "No match in this file.",
                else => @errorName(err),
            } };
            break :failed false;
        };
        // The viewport must release its anchor before the editor frees the buffer.
        if (quit) return;

        const screen = term.window().screen;
        const prompt = if (app.prompting) &app.prompt else null;
        if (screen.height >= 3 and event != .resize and (app.prompting or cancel)) {
            // Keep the document cells (and their borrowed frame storage)
            // intact while editing the prompt. No layout or syntax query.
            renderer.drawBottom(screen, app.message, prompt);
        } else {
            _ = frame.reset(.retain_capacity);
            renderer.fit(&viewport, screen);
            viewport.revealCursor(view);
            try renderer.draw(frame.allocator(), screen, view, &viewport, path, app.message, prompt);
        }
        try term.present();
    }
}

/// The command prompt takes input focus without changing the document mode.
const App = struct {
    editor: *fie.editor.Editor,
    id: fie.editor.ViewId,
    prompting: bool = false,
    prompt: Prompt = .{ .prefix = ':' },
    message: ?Message = null,

    fn deinit(self: *App) void {
        self.prompt.deinit(self.editor.gpa);
    }

    /// True only for a successful quit request. A resize is already applied
    /// to the terminal screen and must not dismiss a message or prompt.
    fn dispatch(self: *App, event: terminal.Event, width: usize) !bool {
        if (event == .resize) return false;
        self.message = null;
        const view = self.editor.view(self.id);
        switch (event) {
            .resize => unreachable,
            .key => |key| {
                if (self.prompting) {
                    switch (try self.prompt.handle(self.editor.gpa, self.editor.keymap, key)) {
                        .editing => return false,
                        .cancel => self.prompting = false,
                        .submit => {
                            self.prompting = false;
                            return self.execute(self.prompt.text.items);
                        },
                    }
                    return false;
                }
                if (key.eql(.char(':')) and view.mode != .insert and view.prefix == null and !view.awaiting_register) {
                    view.clearPending();
                    self.prompting = true;
                    self.prompt.reset(':');
                } else {
                    try self.editor.handle(key, .{ .text_width = width });
                    if (view.wrapped) |dir| self.message = .{ .info = switch (dir) {
                        .forward => "Search wrapped to beginning",
                        .backward => "Search wrapped to end",
                    } };
                }
            },
            .text, .paste => |text| {
                if (self.prompting) {
                    try self.prompt.insert(self.editor.gpa, text);
                } else if (event == .paste or view.mode == .insert) {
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
        if (std.mem.eql(u8, cmd, "w") or std.mem.eql(u8, cmd, "wq")) {
            try self.editor.save(self.id);
            self.message = .{ .info = "Written" };
            return cmd.len == 2;
        }
        return error.UnknownCommand;
    }
};

test {
    _ = terminal;
    _ = Renderer;
}

fn press(app: *App, key: Key) !void {
    try std.testing.expect(!try app.dispatch(.{ .key = key }, 40));
}

test "commands only execute on Enter, and a failed write or dirty quit stays open" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app: App = .{ .editor = &editor, .id = try editor.open("missing/file") };
    defer app.deinit();
    const enter: terminal.Event = .{ .key = .{ .code = .enter } };
    try press(&app, .char('i'));
    try press(&app, .char(':'));
    try press(&app, .{ .code = .escape });
    try press(&app, .char(':'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "q!\n" }, 40));
    try std.testing.expectError(error.UnknownCommand, app.dispatch(enter, 40));
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try press(&app, .char('日'));
    try press(&app, .{ .code = .backspace });
    try std.testing.expectError(error.UnsavedChanges, app.dispatch(enter, 40));
    try press(&app, .char(':'));
    try press(&app, .char('w'));
    try press(&app, .char('q'));
    try std.testing.expectError(error.FileNotFound, app.dispatch(enter, 40));
    try std.testing.expect(editor.view(app.id).buffer.document.dirty);
    try press(&app, .char(':'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "q!" }, 40));
    try press(&app, .{ .code = .escape });
    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try press(&app, .char('!'));
    try std.testing.expect(try app.dispatch(enter, 40));
}

test "editing a command does not change the document; Ctrl-[ cancels without running it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var app: App = .{ .editor = &editor, .id = try editor.open("note") };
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
    try std.testing.expect(!try app.dispatch(.{ .paste = "w" }, 12));
    try std.testing.expect(try app.dispatch(.{ .key = .{ .code = .enter } }, 12));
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
    var app: App = .{ .editor = &editor, .id = try editor.open("note") };
    defer app.deinit();
    try press(&app, .char('y'));
    try std.testing.expect(!try app.dispatch(.{ .paste = ":q!\r\n" }, 40));
    const view = editor.view(app.id);
    const doc = &view.buffer.document;
    const pasted = try doc.slice(.{ .start = 0, .end = doc.len() }, gpa);
    defer gpa.free(pasted);
    try std.testing.expectEqualStrings("a:q!\nb\n", pasted);
    try press(&app, .char('v'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "x" }, 40));
    try std.testing.expectEqual(fie.view.Mode.normal, view.mode);
    try press(&app, .char('i'));
    try std.testing.expect(!try app.dispatch(.{ .paste = "y\r\n" }, 40));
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
    try std.testing.expect(try app.dispatch(.{ .key = .{ .code = .enter } }, 40));
}
