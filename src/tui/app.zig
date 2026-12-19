const std = @import("std");
const fie = @import("fie");
const terminal = @import("terminal.zig");
const Renderer = @import("renderer.zig").Renderer;
const Message = @import("renderer.zig").Message;
const Depth = @import("theme.zig").Depth;
const Key = fie.key.Key;
const Prompt = @import("prompt.zig").Prompt;
const Picker = @import("picker.zig").Picker;
const FilePicker = @import("file_picker.zig").FilePicker;
const Session = @import("search.zig").Session;
const Overlay = @import("renderer.zig").Overlay;
const path_label = @import("path_label.zig");

const discard_notice = "Ignored a malformed terminal sequence.";
const invalid_paste_notice = "Ignored pasted text that is not valid UTF-8.";

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsavedChanges => "Unsaved changes. Use :wa to save or :q! to discard all.",
        error.UnknownCommand => "Unknown command.",
        error.MissingFilename => "Use :e <path> to open a file.",
        error.InvalidBufferNumber, error.MissingBufferNumber => "Expected a positive buffer number or #.",
        error.NoSuchBuffer => "No such buffer.",
        error.NoAlternate => "No previous buffer.",
        error.UnexpectedArgument => "Unexpected argument.",
        error.FileAlreadyOpen => "That file is already open. Choose a new path.",
        error.PathAlreadyExists => "Path already exists. Choose a new path.",
        error.BadPathName => "Invalid file name.",
        error.FileNotFound => "File or parent directory not found.",
        error.NoFileName => "This buffer has no file.",
        error.FileChanged => "File changed on disk. Use :reload to load it, :w! to overwrite, or :bc! to discard.",
        error.PathRedirected => "The path now leads to a different file. Not written.",
        error.NotRegularFile => "Not a regular file.",
        error.AccessDenied, error.PermissionDenied => "Permission denied.",
        error.NoPreviousSearch => "No previous search. Use /, ? or * to search.",
        error.EmptyPattern => "Cannot search for an empty selection.",
        error.NoMatch => "No match in this file.",
        error.DocumentTooLarge => "The document would be too large.",
        else => @errorName(err),
    };
}

const ViewId = fie.editor.ViewId;
const BufferId = fie.editor.BufferId;
const Viewport = fie.viewport.Viewport;

fn wakeTerminal(ptr: *anyopaque) void {
    const term: *terminal.Terminal = @ptrCast(@alignCast(ptr));
    term.wake();
}

const handle_hangup = @import("builtin").os.tag != .windows and std.posix.Sigaction != void;
var hangup_requested = std.atomic.Value(bool).init(false);

// A signal can interrupt a thread holding the input queue lock. Leave
// shutdown and the final checkpoint to the application loop.
fn onHangup(_: std.posix.SIG) callconv(.c) void {
    hangup_requested.store(true, .monotonic);
}

const vaxis = @import("vaxis");
const Damage = vaxis.Vaxis.Damage;

// A value-only description: nothing borrowed from the previous frame arena.
const CursorFrame = struct {
    id: fie.editor.ViewId,
    version: u64,
    cursor: usize,
    anchor: usize,
    width: u16,
    height: u16,
    gutter: u16,
    tab_width: u8,
    line: Damage,

    fn capture(editor: *fie.editor.Editor, viewport: *const Viewport, renderer: *const Renderer, width: u16) ?CursorFrame {
        const band = renderer.focused_rows orelse return null;
        const id = editor.focused.?;
        const view = editor.view(id);
        const buf = view.buffer;
        const set = view.selectionSet().items.items;
        if (view.mode != .normal or view.show_matches or set.len != 1) return null;
        const range = set[0].range();
        if (range.end != (buf.document.nextBoundary(range.start) catch unreachable)) return null;
        return .{
            .id = id,
            .version = buf.document.version,
            .cursor = range.start,
            .anchor = buf.anchor(viewport.anchor),
            .width = width,
            .height = @intCast(viewport.height),
            .gutter = @intCast(width - viewport.width),
            .tab_width = buf.tab_width,
            .line = .{ .x = 0, .y = band.first, .width = width, .height = band.last - band.first + 1 },
        };
    }

    fn damage(self: CursorFrame, old: CursorFrame) ?[4]Damage {
        if (self.cursor == old.cursor or self.id != old.id or self.version != old.version or self.anchor != old.anchor or
            self.width != old.width or self.height != old.height or self.gutter != old.gutter or
            self.tab_width != old.tab_width or self.gutter == 0) return null;
        return .{
            .{ .x = 0, .y = 0, .width = self.gutter, .height = self.height },
            old.line,
            self.line,
            .{ .x = 0, .y = self.height, .width = self.width, .height = 2 },
        };
    }
};

pub fn run(process: std.process.Init, editor: *fie.editor.Editor) !void {
    var previous: std.posix.Sigaction = undefined;
    if (handle_hangup) {
        hangup_requested.store(false, .monotonic);
        std.posix.sigaction(.HUP, &.{
            .handler = .{ .handler = onHangup },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, &previous);
    }
    defer if (handle_hangup) std.posix.sigaction(.HUP, &previous, null);

    var recovery = fie.recovery.Session.init(process.gpa, process.io, process.environ_map);
    var clean_exit = false;
    defer recovery.finish(editor, clean_exit);
    var term: terminal.Terminal = undefined;
    try term.init(process);
    defer term.deinit();
    var app = try App.init(editor);
    defer app.deinit();
    app.background_notify = .{ .context = &term, .wake = wakeTerminal };
    var frame = std.heap.ArenaAllocator.init(process.gpa);
    defer frame.deinit();
    // Picker-only frames reuse the document behind the popup. Keep that
    // frame alive until the next full redraw, including through cancellation.
    var popup = std.heap.ArenaAllocator.init(process.gpa);
    defer popup.deinit();
    const depth = Depth.detect(&term.vx.caps, process.environ_map.get("TERM") orelse "");
    var renderer = Renderer.init(&fie.theme.night, depth);
    // Never postpone an outstanding checkpoint when more input arrives.
    // A deadline on the input wait handles idle editors without a worker.
    const Clock = std.Io.Clock;
    const interval: Clock.Duration = .{ .clock = .awake, .raw = .fromMilliseconds(500) };
    var timeout: std.Io.Timeout = .none;
    var warning: ?Message = null;
    var last_frame: ?CursorFrame = null;
    var started = Clock.Timestamp.now(process.io, .awake);
    // Checkpoint before joining picker workers or tearing down the TTY.
    errdefer recovery.flush(editor) catch {};
    while (true) {
        if (handle_hangup and hangup_requested.load(.monotonic)) return error.TerminalDisconnected;
        switch (editor.recovery_due) {
            .idle => {},
            .changed => if (timeout == .none) {
                timeout = .{ .deadline = started.addDuration(interval) };
            },
            .cleanup => if (timeout == .none or started.compare(.lt, timeout.deadline)) {
                timeout = .{ .deadline = started };
            },
        }
        editor.recovery_due = .idle;
        if (timeout == .deadline and Clock.Timestamp.now(process.io, .awake).compare(.gte, timeout.deadline)) {
            const due = timeout.deadline;
            timeout = .none;
            recovery.flush(editor) catch {
                timeout = .{ .deadline = .fromNow(process.io, interval) };
            };
            const late = Clock.Timestamp.now(process.io, .awake).compare(.gt, due.addDuration(interval));
            // A checkpoint is not interactive input. Interactive notices and
            // errors outrank recovery warnings; restore normal feedback after
            // a retry.
            const was_warned = warning != null;
            warning = if (timeout != .none)
                .{ .notice = "Recovery write failed. Save your work; retrying." }
            else if (late)
                .{ .notice = "Recovery checkpoint delayed." }
            else
                null;
            if (warning == null and !was_warned) continue;
            if (interactiveMessage(app.message)) continue;
            const feedback = warning orelse app.message;
            const screen = term.window().screen;
            if (app.focus == .picker or app.focus == .file_picker) {
                const failed = app.focus == .file_picker and app.focus.file_picker.failure != null;
                renderer.drawPickerNotice(screen, pickerNotice(feedback), failed);
            } else renderer.drawBottom(screen, feedback, app.overlay().prompt);
            try term.present();
        }
        // A standalone SIGHUP need not close the TTY. Bound an otherwise
        // indefinite input wait without scheduling any idle checkpoint.
        const wait: std.Io.Timeout = if (handle_hangup and timeout == .none) .{ .duration = interval } else timeout;
        const event = term.nextEvent(wait) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
        const window = term.window();
        const screen = window.screen;
        app.area = renderer.area(screen);
        started = Clock.Timestamp.now(process.io, .awake);
        if (timeout == .none) warning = null;
        const quit = app.dispatch(event) catch |err| failed: {
            app.reportError(err);
            break :failed false;
        };
        if (quit) {
            clean_exit = true;
            return;
        }
        const overlay = app.overlay();
        const feedback = feedbackMessage(app.message, warning);
        const picker_focus = app.focus == .picker or app.focus == .file_picker;
        const picker_frame = picker_focus and event != .resize;
        var current: ?CursorFrame = null;
        if (!picker_frame) {
            if (screen.height >= 3 and app.bottom_only) {
                renderer.drawBottom(screen, feedback, overlay.prompt);
            } else {
                _ = frame.reset(.retain_capacity);
                const viewport = app.viewport();
                const id = editor.focused.?;
                app.area.fit(viewport);
                app.reveal();
                const name = try Renderer.bufferName(frame.allocator(), editor, id);
                try renderer.draw(frame.allocator(), window, editor.view(id), viewport, name, feedback, overlay);
                if (app.focus == .document and screen.height >= 3 and screen.width > 0)
                    current = CursorFrame.capture(editor, viewport, &renderer, screen.width);
            }
        }
        if (app.focus == .picker) {
            _ = popup.reset(.retain_capacity);
            try renderer.drawPicker(popup.allocator(), window, editor, &app.focus.picker, &app.prompt);
        } else if (app.focus == .file_picker) {
            _ = popup.reset(.retain_capacity);
            try renderer.drawFilePicker(popup.allocator(), window, editor, &app.focus.file_picker, &app.prompt);
        }
        if (picker_focus) {
            const failed = app.focus == .file_picker and app.focus.file_picker.failure != null;
            renderer.drawPickerNotice(screen, pickerNotice(feedback), failed);
        }
        const old = last_frame;
        last_frame = current;
        if (event == .key and current != null and old != null) {
            if (current.?.damage(old.?)) |regions| {
                try term.presentDamaged(&regions);
                continue;
            }
        }
        try term.present();
    }
}

/// Interactive notices and errors outrank recovery warnings; warnings
/// outrank transient info messages.
fn interactiveMessage(message: ?Message) bool {
    return message != null and message.? != .info;
}

fn feedbackMessage(message: ?Message, warning: ?Message) ?Message {
    if (interactiveMessage(message)) return message;
    return warning orelse message;
}

fn pickerNotice(message: ?Message) ?Message {
    const current = message orelse return null;
    return switch (current) {
        .notice => current,
        .info, .err => null,
    };
}

/// A prompt takes input focus without changing the document mode.
const App = struct {
    editor: *fie.editor.Editor,
    viewports: std.AutoArrayHashMapUnmanaged(ViewId, Viewport) = .empty,
    area: Renderer.Area = .{ .width = 0, .height = 0, .gutter = true },
    feedback: std.ArrayList(u8) = .empty,
    background_notify: ?fie.discovery.Notify = null,
    focus: union(enum) { document, command, search: Session, picker: Picker, file_picker: FilePicker } = .document,
    prompt: Prompt = .{ .prefix = ':' },
    message: ?Message = null,
    bottom_only: bool = false,
    file_preview_visible: bool = false,

    fn init(editor: *fie.editor.Editor) !App {
        var app: App = .{ .editor = editor };
        errdefer app.deinit();
        try app.viewports.ensureTotalCapacity(editor.gpa, editor.views.count());
        for (editor.views.keys()) |id| try app.attach(id);
        return app;
    }

    fn deinit(self: *App) void {
        if (self.focus == .search) self.focus.search.deinit();
        if (self.focus == .picker) self.focus.picker.deinit();
        if (self.focus == .file_picker) self.focus.file_picker.deinit();
        for (self.viewports.values()) |*vp| vp.deinit();
        self.viewports.deinit(self.editor.gpa);
        self.feedback.deinit(self.editor.gpa);
        self.prompt.deinit(self.editor.gpa);
    }

    fn attach(self: *App, id: ViewId) !void {
        const vp = try Viewport.init(self.editor.view(id).buffer, 0, 0);
        self.viewports.putAssumeCapacityNoClobber(id, vp);
    }

    // A search session borrows this pointer. Only document commands may
    // grow or shrink the map, never a prompt while a preview is active.
    fn viewport(self: *App) *Viewport {
        return self.viewports.getPtr(self.editor.focused.?).?;
    }

    fn geometry(ptr: *anyopaque, id: ViewId) fie.action.Context {
        const self: *App = @ptrCast(@alignCast(ptr));
        const vp = self.viewports.getPtr(id).?;
        self.area.fit(vp);
        return .{ .viewport = vp };
    }

    fn pickBuffer(ptr: *anyopaque) std.mem.Allocator.Error!void {
        const self: *App = @ptrCast(@alignCast(ptr));
        self.focus = .{ .picker = try Picker.init(self.editor) };
        self.prompt.reset('>');
    }

    fn pickFile(ptr: *anyopaque) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ptr));
        const notify = self.background_notify orelse return error.FrontendUnavailable;
        const picker = try FilePicker.init(self.editor.gpa, self.editor.io, self.editor.dir);
        self.focus = .{ .file_picker = picker };
        self.prompt.reset('>');
        self.message = null;
        self.focus.file_picker.start(notify) catch |err| {
            self.focus.file_picker.deinit();
            self.focus = .document;
            return err;
        };
    }

    fn open(self: *App, path: ?[]const u8) !void {
        const editor = self.editor;
        const previous = editor.previous;
        try self.viewports.ensureUnusedCapacity(editor.gpa, 1);
        const id = if (path) |name| try editor.open(name) else try editor.scratch();
        if (self.viewports.contains(id)) return;
        errdefer {
            // Only a newly created, clean view can reach this point.
            editor.close(id, true) catch unreachable;
            editor.previous = previous;
        }
        try self.attach(id);
    }

    fn overlay(self: *const App) Overlay {
        return .{
            .prompt = if (self.focus == .command or self.focus == .search) &self.prompt else null,
            .search = if (self.focus == .search) &self.focus.search else null,
        };
    }

    fn reveal(self: *App) void {
        const vp = self.viewport();
        if (self.focus == .search) {
            const session = &self.focus.search;
            if (session.result == .found) {
                const set = &session.preview;
                vp.revealPosition(set.items.items[set.primary].cursor(&vp.buffer.document));
            }
        } else vp.revealCursor(self.editor.view(self.editor.focused.?));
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
        if (self.focus == .picker) self.focus.picker.deinit();
        if (self.focus == .file_picker) self.focus.file_picker.deinit();
        self.focus = .document;
    }

    fn openFilePickerPath(self: *App, path: []const u8) ![]u8 {
        const gpa = self.editor.gpa;
        const cwd = try self.editor.dir.realPathFileAlloc(self.editor.io, ".", gpa);
        defer gpa.free(cwd);
        const absolute = try std.fs.path.resolveAlloc(gpa, &.{ self.focus.file_picker.root, path });
        defer gpa.free(absolute);
        return try std.fs.path.relativeAlloc(gpa, cwd, null, cwd, absolute);
    }

    fn preview(self: *App, appended: bool) !void {
        const session = &self.focus.search;
        try session.update(self.prompt.text.items, appended);
        self.message = if (session.result == .missing) .{ .err = "No matches" } else if (session.wrapped) wrapMessage(session.direction) else null;
    }

    fn promptEvent(self: *App, event: terminal.Event) !bool {
        if ((self.focus == .picker or self.focus == .file_picker) and event == .key) {
            if (self.editor.keymap.pickerMotion(event.key)) |motion| {
                if (self.focus == .picker) {
                    self.focus.picker.navigate(motion);
                } else {
                    self.focus.file_picker.navigate(motion);
                }
                return false;
            }
        }
        const old_len = self.prompt.text.items.len;
        const at_end = self.prompt.cursor == old_len;
        self.bottom_only = true;
        switch (event) {
            .resize, .background, .input_discarded => unreachable,
            // Invalid text changes nothing, so the overlay keeps its state.
            .text, .paste => |text| self.prompt.insert(self.editor.gpa, text) catch |err| switch (err) {
                error.InvalidUtf8 => {
                    self.message = .{ .notice = invalid_paste_notice };
                    return false;
                },
                else => return err,
            },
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
                    if (self.focus == .picker) {
                        const number = self.focus.picker.current() orelse return false;
                        const id = self.editor.viewOf(number) orelse return error.NoSuchBuffer;
                        self.cancel();
                        self.editor.focus(id);
                        return false;
                    }
                    if (self.focus == .file_picker) {
                        const path = self.focus.file_picker.current() orelse return false;
                        const open_path = try self.openFilePickerPath(path);
                        defer self.editor.gpa.free(open_path);
                        try self.open(open_path);
                        self.cancel();
                        return false;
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
        if (self.focus == .picker and len != old_len) try self.focus.picker.filter(self.prompt.text.items);
        if (self.focus == .file_picker and len != old_len) try self.focus.file_picker.filter(self.prompt.text.items);
        if (self.focus == .search and (len != old_len or self.focus.search.stale())) {
            self.bottom_only = false;
            try self.preview(at_end and len > old_len);
        }
        return false;
    }

    /// True only for a successful quit request.
    fn dispatch(self: *App, event: terminal.Event) !bool {
        self.bottom_only = false;
        // Reconcile after navigation, filtering and discovery have settled,
        // and only if this event left the file picker open.
        defer if (self.focus == .file_picker) self.focus.file_picker.syncPreview(self.editor, self.file_preview_visible);
        errdefer {
            self.bottom_only = false;
            self.cancel();
        }
        if (event == .input_discarded) {
            self.message = .{ .notice = discard_notice };
            self.bottom_only = true;
            return false;
        }
        if (event == .background) {
            if (self.focus == .search and self.focus.search.stale()) try self.preview(false);
            if (self.focus == .file_picker) try self.focus.file_picker.poll(self.prompt.text.items);
            return false;
        }
        if (event == .resize) {
            self.file_preview_visible = Renderer.filePreviewVisible(event.resize.width, event.resize.height);
            if (self.focus == .search and self.focus.search.stale()) try self.preview(false);
            return false;
        }
        if (self.message) |message| switch (message) {
            .notice => self.message = null,
            .info, .err => {},
        };
        if (self.focus != .document) return self.promptEvent(event);

        self.message = null;
        const view = self.editor.view(self.editor.focused.?);
        switch (event) {
            .resize, .background, .input_discarded => unreachable,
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
                        self.focus = .{ .search = try Session.init(view, self.viewport(), if (key.code.char == '/') .forward else .backward, count) };
                    }
                } else {
                    try self.editor.handle(key, .{ .provider = .{
                        .ptr = self,
                        .get = geometry,
                        .pickBuffer = pickBuffer,
                        .pickFile = pickFile,
                    } });
                    if (self.editor.focused) |id| {
                        if (self.editor.view(id).wrapped) |dir| self.message = wrapMessage(dir);
                    }
                }
            },
            .text, .paste => |text| {
                if (event == .paste or view.mode == .insert) {
                    if (!std.unicode.utf8ValidateSlice(text)) {
                        self.message = .{ .notice = invalid_paste_notice };
                        self.bottom_only = true;
                        return false;
                    }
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

    fn resolve(self: *App, target: fie.command.Target) !ViewId {
        return switch (target) {
            .current => self.editor.focused.?,
            .alternate => self.editor.previous orelse error.NoAlternate,
            .number => |number| self.editor.viewOf(number) orelse error.NoSuchBuffer,
        };
    }

    fn report(self: *App, comptime format: []const u8, args: anytype) void {
        self.feedback.clearRetainingCapacity();
        self.feedback.print(self.editor.gpa, format, args) catch return;
        self.message = .{ .err = self.feedback.items };
    }

    fn reportWithPath(
        self: *App,
        path: []const u8,
        comptime prefix: []const u8,
        prefix_args: anytype,
        comptime suffix: []const u8,
        suffix_args: anytype,
    ) void {
        const gpa = self.editor.gpa;
        self.feedback.clearRetainingCapacity();
        self.feedback.print(gpa, prefix, prefix_args) catch return;
        path_label.append(&self.feedback, gpa, path) catch return;
        self.feedback.print(gpa, suffix, suffix_args) catch return;
        self.message = .{ .err = self.feedback.items };
    }

    /// A failing event replaces a transient notice. Keep an info or error
    /// the command already reported itself.
    fn reportError(self: *App, err: anyerror) void {
        if (self.message) |message| switch (message) {
            .info, .err => return,
            .notice => {},
        };
        self.message = .{ .err = errorMessage(err) };
    }

    fn describeBuffer(self: *App, number: BufferId) !void {
        const buffer = self.editor.buffers.get(number).?;
        if (buffer.location) |file| {
            try self.feedback.print(self.editor.gpa, "[{d}] ", .{@backingInt(number)});
            try path_label.append(&self.feedback, self.editor.gpa, file.path);
        } else {
            try self.feedback.print(self.editor.gpa, "[scratch {d}]", .{@backingInt(number)});
        }
    }

    fn safeQuit(self: *App) !bool {
        const count = self.editor.dirtyCount();
        if (count == 0) return true;
        const gpa = self.editor.gpa;
        self.feedback.clearRetainingCapacity();
        try self.feedback.appendSlice(gpa, "Unsaved changes: ");
        var first: ?BufferId = null;
        for (self.editor.buffers.keys(), self.editor.buffers.values()) |number, buffer| {
            if (!buffer.document.dirty) continue;
            if (first == null) first = number else try self.feedback.appendSlice(gpa, ", ");
            try self.describeBuffer(number);
            if (count > 1 and self.feedback.items.len > self.viewport().width) {
                self.feedback.clearRetainingCapacity();
                try self.feedback.print(gpa, "{d} unsaved buffers, first: ", .{count});
                try self.describeBuffer(first.?);
                break;
            }
        }
        self.message = .{ .err = self.feedback.items };
        return error.UnsavedChanges;
    }

    fn askFilename(self: *App, quit: bool) !void {
        self.prompt.reset(':');
        try self.prompt.insert(self.editor.gpa, if (quit) "wq " else "w ");
        self.focus = .command;
    }

    fn execute(self: *App, cmd: []const u8) !bool {
        self.message = null;
        const editor = self.editor;
        const id = editor.focused.?;
        switch (try fie.command.parse(cmd)) {
            .empty => {},
            .open => |path| self.open(path) catch |err| {
                self.reportWithPath(path, "Cannot open ", .{}, ": {s}", .{@errorName(err)});
                return err;
            },
            .new => try self.open(null),
            .list => try pickBuffer(self),
            .next => editor.cycle(.next, 1),
            .previous => editor.cycle(.previous, 1),
            .focus => |target| editor.focus(try self.resolve(target)),
            .close => |close| {
                const target = try self.resolve(close.target);
                editor.checkClose(target, close.force) catch |err| {
                    const number = @backingInt(editor.bufferId(target));
                    self.report("Unsaved changes in [{d}]. Use :b {d} then :w, or :bc! {d} to discard.", .{ number, number, number });
                    return err;
                };
                self.viewports.getPtr(target).?.deinit();
                _ = self.viewports.swapRemove(target);
                editor.close(target, close.force) catch unreachable;
                return editor.focused == null;
            },
            .reload => {
                try editor.reload(id);
                self.message = .{ .info = "Reloaded" };
            },
            .quit => |q| return if (q.force) true else self.safeQuit(),
            .write => |write| {
                if (write.path) |path| {
                    try editor.saveAs(id, path);
                } else if (editor.view(id).buffer.location == null) {
                    try self.askFilename(write.quit);
                    return false;
                } else try editor.save(id, if (write.force) .overwrite else .check);
                if (write.quit) return self.safeQuit();
                self.message = .{ .info = "Written" };
            },
            .write_all => |write| {
                var failed: BufferId = undefined;
                editor.saveAll(&failed) catch |err| {
                    if (err == error.NoFileName) {
                        editor.focus(editor.viewOf(failed).?);
                        try self.askFilename(false);
                        self.message = .{ .info = "Name scratch buffer, then repeat save all" };
                        return false;
                    }
                    const file = editor.buffers.get(failed).?.location.?;
                    if (err == error.FileChanged) {
                        const number = @backingInt(failed);
                        self.reportWithPath(
                            file.path,
                            "[{d}] ",
                            .{number},
                            " changed on disk. Use :b {d} then :reload or :w!, or :bc! {d} to discard.",
                            .{ number, number },
                        );
                        return err;
                    }
                    if (err == error.PathRedirected) {
                        self.reportWithPath(file.path, "[{d}] ", .{@backingInt(failed)}, " now leads to a different file. Not written.", .{});
                        return err;
                    }
                    if (err == error.NotRegularFile) {
                        self.reportWithPath(file.path, "[{d}] ", .{@backingInt(failed)}, " is not a regular file. Not written.", .{});
                        return err;
                    }
                    self.reportWithPath(file.path, "Write failed [{d}] ", .{@backingInt(failed)}, ": {s}", .{@errorName(err)});
                    return err;
                };
                if (write.quit) return true;
                self.message = .{ .info = "All changes written" };
            },
        }
        return false;
    }
};

test {
    _ = terminal;
    _ = Renderer;
}

fn press(app: *App, key: Key) !void {
    try std.testing.expect(!try app.dispatch(.{ .key = key }));
}

const PickerProgress = struct {
    ready: std.Io.Event = .unset,

    fn wake(ptr: *anyopaque) void {
        const self: *PickerProgress = @ptrCast(@alignCast(ptr));
        self.ready.set(std.testing.io);
    }

    fn notify(self: *PickerProgress) fie.discovery.Notify {
        return .{ .context = self, .wake = wake };
    }

    fn finish(self: *PickerProgress, app: *App) !void {
        while (app.focus.file_picker.scanning) {
            self.ready.reset();
            _ = try app.dispatch(.background);
            if (app.focus.file_picker.scanning) try self.ready.waitTimeout(std.testing.io, .{
                .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
            });
        }
    }
};

fn pumpFilePreview(app: *App, progress: *PickerProgress) !void {
    while (true) {
        const current = app.focus.file_picker.previewResult() orelse return;
        if (current != .pending) return;
        progress.ready.reset();
        _ = try app.dispatch(.background);
        const after = app.focus.file_picker.previewResult() orelse return;
        if (after != .pending) return;
        try progress.ready.waitTimeout(std.testing.io, .{
            .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
        });
    }
}

fn expectFilePreviewText(app: *App, expected: []const u8) !void {
    const result = app.focus.file_picker.previewResult() orelse return error.NoPreview;
    try std.testing.expect(result == .document);
    const doc = result.document.doc;
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "cursor damage covers wrapped lines and gutter only on a stable viewport" {
    const gpa = std.testing.allocator;
    var editor = fie.editor.Editor.init(gpa, std.testing.io, .cwd(), &fie.keymap.default);
    defer editor.deinit();
    const view = editor.view(try editor.scratch());
    try view.pasteText("abcde\nxyz\n");
    try editor.handle(.char('g'), .{});
    try editor.handle(.char('g'), .{});
    var vp = try Viewport.init(view.buffer, 4, 8);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 8, .rows = @intCast(vp.height + 2), .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const root: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = &screen,
    };
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    try renderer.draw(frame.allocator(), root, view, &vp, "[scratch]", null, .{});
    const old = CursorFrame.capture(&editor, &vp, &renderer, screen.width).?;
    try editor.handle(.char('j'), .{});
    try renderer.draw(frame.allocator(), root, view, &vp, "[scratch]", null, .{});
    const moved = CursorFrame.capture(&editor, &vp, &renderer, screen.width).?;
    const regions = moved.damage(old).?;
    try std.testing.expectEqual(4, regions[0].width);
    try std.testing.expectEqual(2, regions[1].height);
    try std.testing.expectEqual(2, regions[2].y);
    try std.testing.expectEqual(8, regions[3].y);
    vp.buffer.setAnchor(vp.anchor, 6);
    try renderer.draw(frame.allocator(), root, view, &vp, "[scratch]", null, .{});
    try std.testing.expect(CursorFrame.capture(&editor, &vp, &renderer, screen.width).?.damage(old) == null);
    try editor.handle(.char('v'), .{});
    try renderer.draw(frame.allocator(), root, view, &vp, "[scratch]", null, .{});
    try std.testing.expect(CursorFrame.capture(&editor, &vp, &renderer, screen.width) == null);
}

test "opening a picker consumes the rest of the binding" {
    const map: fie.keymap.Keymap = .{
        .normal = &.{.{ .key = .char('t'), .then = .{ .actions = &.{
            .buffer_picker,
            .{ .buffer = .{ .edit = .insert("hidden") } },
        } } }},
        .insert = &.{},
        .select = &.{},
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &map);
    defer editor.deinit();
    const id = try editor.scratch();
    var app = try App.init(&editor);
    defer app.deinit();
    try press(&app, .char('t'));
    try std.testing.expect(app.focus == .picker);
    try std.testing.expectEqual(0, editor.view(id).buffer.document.len());
}

test "workspace picker streams ignored-safe paths, cancels unchanged and opens or reuses files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored.txt\n" });
    for ([_][]const u8{ "a.txt", "z.txt", "日 notes.txt", "bad\xffname.txt", ".hidden", "ignored.txt" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "file\n" });
    var editor = fie.editor.Editor.init(std.testing.allocator, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const existing = try editor.open("z.txt");
    const original = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    for ("idirty") |c| try press(&app, .char(c));
    try press(&app, .{ .code = .escape });
    try press(&app, .char('v'));
    const selection = editor.view(original).selectionSet().items.items[0];
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try std.testing.expectEqual(4, app.focus.file_picker.results.items.len);
    try std.testing.expectEqualStrings("a.txt", app.focus.file_picker.current().?);
    try std.testing.expectEqual(original, editor.focused.?);
    try std.testing.expectEqual(existing, editor.previous.?);
    try press(&app, .ctrlChar('['));
    try std.testing.expectEqual(selection, editor.view(original).selectionSet().items.items[0]);
    try std.testing.expectEqual(fie.view.Mode.select, editor.view(original).mode);
    try std.testing.expectEqual(2, editor.buffers.count());
    try std.testing.expect(editor.view(original).buffer.document.dirty);

    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    _ = try app.dispatch(.{ .paste = "no such result" });
    try press(&app, .{ .code = .enter });
    try std.testing.expect(app.focus == .file_picker);
    try std.testing.expect(app.focus.file_picker.current() == null);
    app.prompt.reset('>');
    _ = try app.dispatch(.{ .paste = "zt" });
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqual(existing, editor.focused.?);
    try std.testing.expectEqual(original, editor.previous.?);
    try std.testing.expectEqual(2, editor.buffers.count());

    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    _ = try app.dispatch(.{ .paste = "日" });
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqualStrings("日 notes.txt", editor.view(editor.focused.?).buffer.location.?.path);
    try std.testing.expect(app.viewports.contains(editor.focused.?));
    try std.testing.expectEqual(existing, editor.previous.?);
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    _ = try app.dispatch(.{ .paste = "xff" });
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqualStrings("bad\xffname.txt", editor.view(editor.focused.?).buffer.location.?.path);

    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    _ = try app.dispatch(.{ .paste = "at" });
    try std.testing.expectEqualStrings("a.txt", app.focus.file_picker.current().?);
    try tmp.dir.deleteFile(io, "a.txt");
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqualStrings("a.txt", editor.view(editor.focused.?).buffer.location.?.path);
    try std.testing.expectEqual(0, editor.view(editor.focused.?).buffer.document.len());
}

test "file picker previews raw root-relative paths from a nested working directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.txt", .data = "root\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/inner.txt", .data = "inner\n" });
    var dir = try tmp.dir.openDir(io, "sub", .{});
    defer dir.close(io);
    var editor = fie.editor.Editor.init(std.testing.allocator, io, dir, &fie.keymap.default);
    defer editor.deinit();
    const scratch = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try pumpFilePreview(&app, &progress);
    try expectFilePreviewText(&app, "root\n");
    try std.testing.expectEqual(scratch, editor.focused.?);
    try std.testing.expect(app.focus.file_picker.root.len != 0 and
        std.fs.path.isAbsolute(app.focus.file_picker.root));

    _ = try app.dispatch(.{ .paste = "inner" });
    try pumpFilePreview(&app, &progress);
    try std.testing.expectEqualStrings("sub/inner.txt", app.focus.file_picker.current().?);
    try expectFilePreviewText(&app, "inner\n");
    try std.testing.expectEqual(scratch, editor.focused.?);
}

test "file picker preview prefers an open unsaved buffer without changing focus" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "disk\n" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const file = try editor.open("a.txt");
    const view = editor.view(file);
    try view.buffer.edit(view.selections, .insert("draft"));
    const scratch = try editor.scratch();
    const previous = editor.previous;
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try pumpFilePreview(&app, &progress);
    const result = app.focus.file_picker.previewResult().?;
    try std.testing.expectEqual(editor.bufferId(file), result.buffer);
    try std.testing.expectEqual(scratch, editor.focused.?);
    try std.testing.expectEqual(previous, editor.previous.?);
    try std.testing.expect(view.buffer.document.dirty);
    try std.testing.expectEqual(2, editor.buffers.count());
}

test "file picker preview appears on wide resize, reuses visible resize and revalidates after hide" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 50, .height = 12 } }));
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try std.testing.expect(app.focus.file_picker.previewResult() == null);
    try std.testing.expect(app.focus.file_picker.preview == null);

    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    try pumpFilePreview(&app, &progress);
    try expectFilePreviewText(&app, "one");
    const doc = app.focus.file_picker.previewResult().?.document.doc;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two-longer" });
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 90, .height = 24 } }));
    try std.testing.expect(app.focus.file_picker.previewResult().? == .document);
    try std.testing.expectEqual(doc, app.focus.file_picker.previewResult().?.document.doc);
    try expectFilePreviewText(&app, "one");

    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 50, .height = 12 } }));
    try std.testing.expect(app.focus.file_picker.previewResult() == null);
    try std.testing.expect(app.focus.file_picker.preview.?.current() == null);
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    try pumpFilePreview(&app, &progress);
    try expectFilePreviewText(&app, "two-longer");
    try std.testing.expect(app.focus.file_picker.previewResult().?.document.doc != doc);
}

test "file picker preview clears on no matches and requests again after clearing the query" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try pumpFilePreview(&app, &progress);
    try expectFilePreviewText(&app, "alpha");

    _ = try app.dispatch(.{ .paste = "zzz" });
    try std.testing.expect(app.focus.file_picker.current() == null);
    try std.testing.expect(app.focus.file_picker.previewResult() == null);
    try std.testing.expect(app.focus.file_picker.preview.?.current() == null);
    try press(&app, .{ .code = .enter });
    try std.testing.expect(app.focus == .file_picker);

    for (0..3) |_| try press(&app, .{ .code = .backspace });
    try pumpFilePreview(&app, &progress);
    try expectFilePreviewText(&app, "alpha");
    try std.testing.expectEqualStrings("a.txt", app.focus.file_picker.current().?);
}

test "file picker opens while preview loads and cancels loading on Esc" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "hello\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "other\n" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const scratch = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try pumpFilePreview(&app, &progress);

    _ = try app.dispatch(.{ .paste = "target" });
    try std.testing.expect(app.focus.file_picker.previewResult().? == .pending);
    try press(&app, .{ .code = .enter });
    try std.testing.expect(app.focus == .document);
    try std.testing.expectEqual(scratch, editor.previous.?);
    const opened = editor.view(editor.focused.?);
    try std.testing.expectEqualStrings("target.txt", opened.buffer.location.?.path);
    const opened_text = try opened.buffer.document.slice(
        .{ .start = 0, .end = opened.buffer.document.len() },
        gpa,
    );
    defer gpa.free(opened_text);
    try std.testing.expectEqualStrings("hello\n", opened_text);
    try std.testing.expectEqual(2, editor.buffers.count());

    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    _ = try app.dispatch(.{ .paste = "other" });
    const focused = editor.focused.?;
    try press(&app, .ctrlChar('['));
    try std.testing.expect(app.focus == .document);
    try std.testing.expectEqual(focused, editor.focused.?);
    try std.testing.expectEqual(2, editor.buffers.count());
}

test "workspace picker opens root-relative results from a nested working directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.txt", .data = "root\n" });
    var dir = try tmp.dir.openDir(io, "sub", .{});
    defer dir.close(io);
    var editor = fie.editor.Editor.init(std.testing.allocator, io, dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try std.testing.expectEqualStrings("root.txt", app.focus.file_picker.current().?);
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqualStrings("../root.txt", editor.view(editor.focused.?).buffer.location.?.path);
    try std.testing.expectEqual(5, editor.view(editor.focused.?).buffer.document.len());
}

test "background document updates refresh an active search preview" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.scratch();
    var app = try App.init(&editor);
    defer app.deinit();
    try press(&app, .char('/'));
    _ = try app.dispatch(.{ .paste = "needle" });
    try std.testing.expectEqual(.missing, app.focus.search.result);
    try editor.view(editor.focused.?).pasteText("needle");
    _ = try app.dispatch(.background);
    try std.testing.expectEqual(.found, app.focus.search.result);
    try std.testing.expect(!app.focus.search.stale());
}

test "picker navigation and query editing don't commit until Enter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const first = try editor.open("main.zig");
    const second = try editor.open("editor.zig");
    const current = try editor.scratch();
    var app = try App.init(&editor);
    defer app.deinit();
    for ("v b") |c| try press(&app, .char(c));
    const picker = &app.focus.picker;
    _ = picker.visible(4);
    try std.testing.expectEqual(editor.bufferId(second), picker.current().?);
    try press(&app, .ctrlChar('d'));
    try std.testing.expectEqual(editor.bufferId(current), picker.current().?);
    try press(&app, .ctrlChar('u'));
    try std.testing.expectEqual(editor.bufferId(second), picker.current().?);
    try press(&app, .ctrlChar('n'));
    try std.testing.expectEqual(editor.bufferId(first), picker.current().?);
    try press(&app, .ctrlChar('p'));
    try std.testing.expectEqual(editor.bufferId(second), picker.current().?);
    try std.testing.expect(!try app.dispatch(.{ .paste = "no such buffer" }));
    try press(&app, .{ .code = .enter });
    try std.testing.expect(app.focus == .picker and picker.current() == null);
    try press(&app, .ctrlChar('w'));
    try std.testing.expectEqualStrings("no such ", app.prompt.text.items);
    try press(&app, .ctrlChar('['));
    try std.testing.expectEqual(current, editor.focused.?);
    try std.testing.expectEqual(second, editor.previous.?);
    try std.testing.expectEqual(fie.view.Mode.select, editor.view(current).mode);
    for (":ls") |c| try press(&app, .char(c));
    try press(&app, .{ .code = .enter });
    try press(&app, .{ .code = .down });
    try std.testing.expectEqual(editor.bufferId(first), app.focus.picker.current().?);
    try press(&app, .{ .code = .up });
    try std.testing.expectEqual(editor.bufferId(second), app.focus.picker.current().?);
    try std.testing.expect(!try app.dispatch(.{ .paste = "MZ" }));
    try std.testing.expectEqual(current, editor.focused.?);
    try press(&app, .{ .code = .enter });
    try std.testing.expectEqual(first, editor.focused.?);
    try std.testing.expectEqual(current, editor.previous.?);
    try std.testing.expect(app.focus == .document);
    for ("i b") |c| try press(&app, .char(c));
    try std.testing.expectEqual(2, editor.view(first).buffer.document.len());
}

test "mixed bindings refresh the destination gutter, wrapped movement and viewport after a switch" {
    const map: fie.keymap.Keymap = .{
        .normal = &.{.{ .key = .char('m'), .then = .{ .actions = &.{
            .{ .editor = .next_buffer },
            .{ .selections = .{ .move = .{ .motion = .{ .visual_down = 1 }, .extend = false } } },
            .{ .view = .{ .half_page = .down } },
        } } }},
        .select = &.{},
        .insert = &.{},
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var text: [1015]u8 = @splat('\n');
    @memcpy(text[0..15], "abcdefghijklmno");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "long", .data = &text });
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &map);
    defer editor.deinit();
    const first = try editor.scratch();
    const second = try editor.open("long");
    editor.focusFirst();
    var app = try App.init(&editor);
    defer app.deinit();
    app.area = .{ .width = 13, .height = 2, .gutter = true };
    app.area.fit(app.viewport());
    // The initial viewport has 9 text columns. The previously hidden file
    // needs a five-column gutter, so its rows begin at bytes 0, 8 and 12.
    try press(&app, .char('m'));
    try std.testing.expectEqual(second, editor.focused.?);
    const v = editor.view(second);
    try std.testing.expectEqual(12, v.selectionSet().items.items[0].cursor(&v.buffer.document));
    try std.testing.expectEqual(8, v.buffer.anchor(app.viewport().anchor));
    const origin = app.viewports.get(first).?;
    try std.testing.expectEqual(0, origin.buffer.anchor(origin.anchor));
}

test "switches preserve select mode and never display an old search wrap on return" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "one", .data = "abc" });
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const first = try editor.open("one");
    const second = try editor.scratch();
    editor.focusFirst();
    var app = try App.init(&editor);
    defer app.deinit();
    for ("*vlgn") |key| try press(&app, .char(key));
    try std.testing.expectEqual(second, editor.focused.?);
    try std.testing.expectEqual(fie.view.Mode.normal, editor.view(second).mode);
    try press(&app, .char('i'));
    for ("gngpga") |key| try press(&app, .char(key));
    try press(&app, .{ .code = .escape });
    try std.testing.expectEqual(6, editor.view(second).buffer.document.len());
    for ("ga") |key| try press(&app, .char(key));
    try std.testing.expectEqual(first, editor.focused.?);
    try std.testing.expectEqual(fie.view.Mode.select, editor.view(first).mode);
    try std.testing.expectEqual(2, editor.view(first).selectionSet().items.items[0].head);
    try std.testing.expect(app.message == null);
    _ = try app.execute("b#");
    _ = try app.execute("bc! #");
    try std.testing.expectError(error.NoAlternate, press(&app, .ctrlChar('6')));
}

test "number and alternate close protect hidden edits and preserve the active view and viewport" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const a = try editor.open("one");
    const b = try editor.open("two");
    const c = try editor.open("three");
    editor.focusFirst();
    var app = try App.init(&editor);
    defer app.deinit();
    try std.testing.expectError(error.NoAlternate, app.execute("bc#"));
    try editor.view(a).pasteText("unsaved");
    _ = try app.execute("bn");
    try std.testing.expectEqual(b, editor.focused.?);
    try editor.view(b).pasteText("second");
    _ = try app.execute("bn");
    try std.testing.expectEqual(c, editor.focused.?);
    try editor.view(c).pasteText("a\nb\nc\n");
    const current = editor.view(c).buffer;
    current.setAnchor(app.viewport().anchor, 2);

    try std.testing.expectError(error.UnsavedChanges, app.execute("bc 1"));
    try std.testing.expectError(error.UnsavedChanges, app.execute("bc #"));
    try std.testing.expectError(error.UnsavedChanges, app.execute("bc"));
    try std.testing.expectEqual(3, app.viewports.count());
    try std.testing.expectEqual(b, editor.previous.?);
    try std.testing.expect(!try app.execute("bc! 1"));
    try std.testing.expectEqual(c, editor.focused.?);
    try std.testing.expectEqual(b, editor.previous.?);
    try std.testing.expectError(error.NoSuchBuffer, app.execute("bc! 1"));
    try std.testing.expect(!try app.execute("bc! #"));
    try std.testing.expectError(error.NoAlternate, app.execute("b#"));
    try std.testing.expectEqual(c, editor.focused.?);
    try std.testing.expectEqual(2, current.anchor(app.viewport().anchor));
    try std.testing.expect(current.document.dirty);
    try std.testing.expectEqual(1, app.viewports.count());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "one", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "two", .{}));
    try std.testing.expect(try app.execute("bc! 3"));
    try std.testing.expect(editor.focused == null and app.viewports.count() == 0);
}

test "switching retains per-view state, shared search and registers; failed open preserves focus" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "日 notes", .data = "x\nb\nx\n" });
    try tmp.dir.symLink(io, "日 notes", "alias", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "bad", .data = "\xff" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const scratch = try editor.scratch();
    var app = try App.init(&editor);
    defer app.deinit();
    _ = try app.execute("e 日 notes");
    const notes = editor.focused.?;
    try press(&app, .char('y'));
    try press(&app, .char('*'));
    try press(&app, .char('v'));
    const file = editor.view(notes).buffer;
    file.setAnchor(app.viewport().anchor, 2);
    _ = try app.execute("e alias");
    try std.testing.expectEqual(scratch, editor.previous.?);
    try std.testing.expectEqual(2, app.viewports.count());
    try std.testing.expectError(error.InvalidUtf8, app.execute("e bad"));
    try std.testing.expectEqual(notes, editor.focused.?);
    try std.testing.expectEqual(scratch, editor.previous.?);
    _ = try app.execute("b#");
    try std.testing.expectEqual(scratch, editor.focused.?);
    try press(&app, .char('p'));
    try std.testing.expectEqual('x', app.viewport().buffer.document.rope.byteAt(0));
    try press(&app, .char('n'));
    try press(&app, .char('u'));
    try std.testing.expectEqual(0, app.viewport().buffer.document.len());
    _ = try app.execute("b#");
    try std.testing.expectEqual(notes, editor.focused.?);
    try std.testing.expectEqual(fie.view.Mode.select, editor.view(notes).mode);
    try std.testing.expectEqual(2, file.anchor(app.viewport().anchor));
    try std.testing.expectEqual(4, editor.view(notes).selectionSet().items.items[0].cursor(&file.document));
    try std.testing.expectEqual(0, file.history.entries.items.len);
    _ = try app.execute("b 1");
    try std.testing.expect(!try app.execute("bc#"));
    try std.testing.expectEqual(scratch, editor.focused.?);
    try std.testing.expect(try app.execute("bc"));
}

test "save all asks for a scratch name before writing anything and safe quit checks hidden buffers" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const first = try editor.open("first");
    var app = try App.init(&editor);
    defer app.deinit();
    try editor.view(first).pasteText("draft");
    _ = try app.execute("new");
    const scratch = editor.focused.?;
    try editor.view(scratch).pasteText("notes");
    _ = try app.execute("new");
    app.viewport().width = 100;
    try std.testing.expectError(error.UnsavedChanges, app.execute("q"));
    try std.testing.expectEqualStrings("Unsaved changes: [1] first, [scratch 2]", app.message.?.err);
    try std.testing.expect(try app.execute("q!"));
    try std.testing.expect(!try app.execute("wqa"));
    try std.testing.expectEqual(scratch, editor.focused.?);
    try std.testing.expectEqualStrings("w ", app.prompt.text.items);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "first", .{}));
    try std.testing.expect(!try app.dispatch(.{ .paste = "saved notes" }));
    try press(&app, .{ .code = .enter });
    try std.testing.expectError(error.UnsavedChanges, app.execute("wq"));
    try std.testing.expectEqual(1, editor.dirtyCount());
    _ = try app.execute("bp");
    try std.testing.expectEqual(first, editor.focused.?);
    try std.testing.expect(!try app.execute("wa"));
    try std.testing.expectEqual(0, editor.dirtyCount());
    const contents = try tmp.dir.readFileAlloc(std.testing.io, "first", gpa, .unlimited);
    defer gpa.free(contents);
    try std.testing.expectEqualStrings("draft\n", contents);
    try std.testing.expect(try app.execute("wqa"));
}

test "messages and save-all failures escape unusual file paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw = "odd\\x0a\n\xff.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = raw, .data = "disk\n" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const id = try editor.open(raw);
    var app = try App.init(&editor);
    defer app.deinit();

    try editor.view(id).pasteText("local\n");
    try std.testing.expectError(error.UnsavedChanges, app.execute("q"));
    try std.testing.expectEqualStrings("Unsaved changes: [1] odd\\\\x0a\\x0a\\xff.txt", app.message.?.err);

    try tmp.dir.writeFile(io, .{ .sub_path = raw, .data = "changed\n" });
    try std.testing.expectError(error.FileChanged, app.execute("wa"));
    try std.testing.expectEqualStrings(
        "[1] odd\\\\x0a\\x0a\\xff.txt changed on disk. Use :b 1 then :reload or :w!, or :bc! 1 to discard.",
        app.message.?.err,
    );
    try std.testing.expectEqualStrings(raw, editor.view(id).buffer.location.?.path);
}

test "opening and viewport registration roll back together on allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn openView(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
            var editor = fie.editor.Editor.init(gpa, std.testing.io, dir, &fie.keymap.default);
            defer editor.deinit();
            const a = try editor.scratch();
            const b = try editor.scratch();
            var app = try App.init(&editor);
            defer app.deinit();
            app.open("new.txt") catch |err| {
                try std.testing.expectEqual(b, editor.focused.?);
                try std.testing.expectEqual(a, editor.previous.?);
                try std.testing.expectEqual(2, editor.buffers.count());
                try std.testing.expectEqual(2, app.viewports.count());
                try std.testing.expectEqual(0, editor.files.count());
                try std.testing.expectEqual(1, editor.view(b).buffer.anchors.count());
                return err;
            };
        }
    }.openView, .{tmp.dir});
}

test "empty search closes silently, reuses a saved pattern, and keeps a failed pattern editable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "abc abc abc" });
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("a");
    var app = try App.init(&editor);
    defer app.deinit();
    const view = editor.view(editor.focused.?);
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
    _ = try editor.open("a");
    var app = try App.init(&editor);
    defer app.deinit();
    const view = editor.view(editor.focused.?);
    const vp = app.viewport();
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
    _ = try editor.open("a");
    var app = try App.init(&editor);
    defer app.deinit();
    const view = editor.view(editor.focused.?);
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
    _ = try editor.scratch();
    var app = try App.init(&editor);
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
    _ = try app.execute("w other");
    const other = try tmp.dir.readFileAlloc(std.testing.io, "other", gpa, .unlimited);
    defer gpa.free(other);
    try std.testing.expectEqualStrings("x\n", other);
    try std.testing.expectEqualStrings("other", editor.view(editor.focused.?).buffer.location.?.path);
    const original = try tmp.dir.readFileAlloc(std.testing.io, "日 notes.txt", gpa, .unlimited);
    defer gpa.free(original);
    try std.testing.expectEqualStrings("x\n", original);
    try std.testing.expectError(error.FileAlreadyOpen, app.execute("wq other"));
    try std.testing.expect(try app.execute("wq final.txt"));
    const final = try tmp.dir.readFileAlloc(std.testing.io, "final.txt", gpa, .unlimited);
    defer gpa.free(final);
    try std.testing.expectEqualStrings("x\n", final);
}

test "reload loads an external change and leaves the buffer clean" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "disk\n" });
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();
    try editor.view(editor.focused.?).pasteText("local\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "changed on disk\n" });
    try std.testing.expectError(error.FileChanged, app.execute("w"));
    try std.testing.expect(!try app.execute("reload"));
    const buffer = editor.view(editor.focused.?).buffer;
    const text = try buffer.document.slice(.{ .start = 0, .end = buffer.document.len() }, gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("changed on disk\n", text);
    try std.testing.expect(!buffer.document.dirty);
}

test "external changes block an ordinary write but :w! overwrites" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "disk\n" });
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();
    try editor.view(editor.focused.?).pasteText("local\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "changed on disk\n" });
    try std.testing.expectError(error.FileChanged, app.execute("w"));
    const external = try tmp.dir.readFileAlloc(std.testing.io, "note", gpa, .unlimited);
    defer gpa.free(external);
    try std.testing.expectEqualStrings("changed on disk\n", external);
    _ = try app.execute("w!");
    const saved = try tmp.dir.readFileAlloc(std.testing.io, "note", gpa, .unlimited);
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("dlocal\nisk\n", saved);
}

test "commands only execute on Enter, and a failed write or dirty quit stays open" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("missing/file");
    var app = try App.init(&editor);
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
    try std.testing.expect(editor.view(editor.focused.?).buffer.document.dirty);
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
    _ = try editor.open("note");
    var app = try App.init(&editor);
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

test "background events preserve the active prompt for redraw" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();

    try press(&app, .char(':'));
    try press(&app, .char('q'));
    try std.testing.expectEqualStrings("q", app.prompt.text.items);
    try std.testing.expect(!try app.dispatch(.{ .background = {} }));
    try std.testing.expectEqual(.command, std.meta.activeTag(app.focus));
    try std.testing.expectEqualStrings("q", app.prompt.text.items);
    try std.testing.expect(!app.bottom_only);
}

test "discarded input reports a message without cancelling a prompt or typing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();

    try press(&app, .char(':'));
    try std.testing.expect(!try app.dispatch(.{ .input_discarded = {} }));
    try std.testing.expectEqual(.command, std.meta.activeTag(app.focus));
    try std.testing.expectEqualStrings("", app.prompt.text.items);
    const retry: Message = .{ .notice = "Recovery write failed" };
    try std.testing.expectEqualStrings(discard_notice, feedbackMessage(app.message, retry).?.notice);
    try std.testing.expect(app.bottom_only);
    try press(&app, .char('q'));
    try std.testing.expectEqualStrings("q", app.prompt.text.items);
    try std.testing.expect(app.message == null);
    try std.testing.expectEqualStrings(retry.notice, feedbackMessage(app.message, retry).?.notice);

    app.message = .{ .info = "kept" };
    try press(&app, .char('w'));
    try std.testing.expectEqualStrings("kept", app.message.?.info);
}

test "invalid pasted text leaves every prompt, picker and the document as they were" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "cat\ncar\ncab\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("b.txt");
    _ = try editor.open("a.txt");
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    const view = editor.view(editor.focused.?);
    const invalid: terminal.Event = .{ .paste = "ok\xff" };
    const Check = struct {
        fn rejected(a: *App, text: []const u8, cursor: usize) !void {
            try std.testing.expect(!try a.dispatch(.{ .paste = "ok\xff" }));
            try std.testing.expectEqualStrings(invalid_paste_notice, a.message.?.notice);
            const shown = feedbackMessage(a.message, .{ .notice = "Recovery write failed" });
            try std.testing.expectEqualStrings(invalid_paste_notice, pickerNotice(shown).?.notice);
            try std.testing.expectEqualStrings(text, a.prompt.text.items);
            try std.testing.expectEqual(cursor, a.prompt.cursor);
        }
    };

    // Command prompt: still open; the next key edits at the kept cursor.
    for (":wq") |c| try press(&app, .char(c));
    try press(&app, .{ .code = .left });
    try Check.rejected(&app, "wq", 1);
    try std.testing.expect(app.focus == .command);
    try press(&app, .char('a'));
    try std.testing.expectEqualStrings("waq", app.prompt.text.items);
    try std.testing.expect(app.message == null);
    try press(&app, .ctrlChar('['));

    // Search: the preview selections and scroll anchor stay.
    for ("/car") |c| try press(&app, .char(c));
    const preview = app.focus.search.preview.items.items[0];
    const top = view.buffer.anchor(app.viewport().anchor);
    try Check.rejected(&app, "car", 3);
    try std.testing.expect(app.focus == .search);
    try std.testing.expectEqual(preview, app.focus.search.preview.items.items[0]);
    try std.testing.expectEqual(top, view.buffer.anchor(app.viewport().anchor));
    try press(&app, .ctrlChar('['));

    // Buffer picker: query and the selected candidate stay.
    for (" b") |c| try press(&app, .char(c));
    try press(&app, .char('.'));
    try press(&app, .ctrlChar('n'));
    const chosen = app.focus.picker.current().?;
    try Check.rejected(&app, ".", 1);
    try std.testing.expect(app.focus == .picker);
    try std.testing.expectEqual(chosen, app.focus.picker.current().?);
    try press(&app, .ctrlChar('['));

    // File picker: query and the selected path stay.
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try press(&app, .char('t'));
    try press(&app, .ctrlChar('n'));
    const path = try gpa.dupe(u8, app.focus.file_picker.current().?);
    defer gpa.free(path);
    try Check.rejected(&app, "t", 1);
    try std.testing.expect(app.focus == .file_picker);
    try std.testing.expectEqualStrings(path, app.focus.file_picker.current().?);
    try press(&app, .ctrlChar('['));

    // Document: nothing is inserted in normal or insert mode.
    const selection = view.selectionSet().items.items[0];
    try std.testing.expect(!try app.dispatch(invalid));
    try std.testing.expectEqualStrings(invalid_paste_notice, app.message.?.notice);
    try std.testing.expectEqual(selection, view.selectionSet().items.items[0]);
    try press(&app, .char('i'));
    const cursor = view.selectionSet().items.items[0];
    try std.testing.expect(!try app.dispatch(invalid));
    try std.testing.expectEqual(fie.view.Mode.insert, view.mode);
    try std.testing.expectEqual(cursor, view.selectionSet().items.items[0]);
    try std.testing.expect(!view.buffer.document.dirty);
}

test "a pending notice does not mask a failing event's error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(std.testing.allocator, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();

    app.message = .{ .notice = discard_notice };
    app.reportError(error.NotRegularFile);
    try std.testing.expectEqualStrings("Not a regular file.", app.message.?.err);

    app.message = .{ .info = "Written" };
    app.reportError(error.NotRegularFile);
    try std.testing.expectEqualStrings("Written", app.message.?.info);

    app.message = .{ .err = "Cannot open x: FileNotFound" };
    app.reportError(error.NotRegularFile);
    try std.testing.expectEqualStrings("Cannot open x: FileNotFound", app.message.?.err);
}

test "a discard notice does not mask a later picker error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a\n" });
    var editor = fie.editor.Editor.init(std.testing.allocator, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.scratch();
    var progress: PickerProgress = .{};
    var app = try App.init(&editor);
    defer app.deinit();
    app.background_notify = progress.notify();
    try std.testing.expect(!try app.dispatch(.{ .resize = .{ .width = 80, .height = 24 } }));
    for (" f") |c| try press(&app, .char(c));
    try progress.finish(&app);
    try std.testing.expectEqualStrings("a.txt", app.focus.file_picker.current().?);
    try tmp.dir.deleteFile(io, "a.txt");
    try tmp.dir.createDir(io, "a.txt", .default_dir);
    try std.testing.expect(!try app.dispatch(.{ .input_discarded = {} }));
    try std.testing.expectEqualStrings(discard_notice, app.message.?.notice);
    try std.testing.expectError(error.NotRegularFile, app.dispatch(.{ .key = .{ .code = .enter } }));
    try std.testing.expect(app.message == null);
}

test "a multi-line paste is one edit in every mode" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "ab\n" });
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();
    const view = editor.view(editor.focused.?);
    const Selection = fie.selection.Selection;
    const Check = struct {
        fn text(v: *fie.view.View, expected: []const u8) !void {
            const doc = &v.buffer.document;
            const got = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(expected, got);
        }
    };
    const paste = "\u{e9}\r\nz";

    // Normal mode: after the selection, selecting the pasted text.
    try std.testing.expect(!try app.dispatch(.{ .paste = paste }));
    try Check.text(view, "a\u{e9}\nzb\n");
    try std.testing.expectEqual(Selection{ .anchor = 1, .head = 5 }, view.selectionSet().items.items[0]);
    try press(&app, .char('u'));
    try Check.text(view, "ab\n");

    // Select mode: replaces the selection, selects the paste, back to normal.
    try press(&app, .char('v'));
    try std.testing.expect(!try app.dispatch(.{ .paste = paste }));
    try Check.text(view, "\u{e9}\nzb\n");
    try std.testing.expectEqual(Selection{ .anchor = 0, .head = 4 }, view.selectionSet().items.items[0]);
    try std.testing.expectEqual(fie.view.Mode.normal, view.mode);
    try press(&app, .char('u'));
    try Check.text(view, "ab\n");

    // Insert mode: types at the cursor, which stays after the paste.
    try press(&app, .char('i'));
    try std.testing.expect(!try app.dispatch(.{ .paste = paste }));
    try Check.text(view, "\u{e9}\nzab\n");
    try std.testing.expectEqual(4, view.selectionSet().items.items[0].cursor(&view.buffer.document));
    try press(&app, .{ .code = .escape });
    try press(&app, .char('u'));
    try Check.text(view, "ab\n");
}

test "terminal paste respects mode, preserves registers, and writes normalized literal content" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note", .data = "ab\n" });
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("note");
    var app = try App.init(&editor);
    defer app.deinit();
    try press(&app, .char('y'));
    try std.testing.expect(!try app.dispatch(.{ .paste = ":q!\r\n" }));
    const view = editor.view(editor.focused.?);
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
