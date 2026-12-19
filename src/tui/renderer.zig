const std = @import("std");
const fie = @import("fie");
const vaxis = @import("vaxis");
const Cell = vaxis.Cell;
const Style = vaxis.Style;
const View = fie.view.View;
const Viewport = fie.viewport.Viewport;
const Allocator = std.mem.Allocator;
const theme = @import("theme.zig");
const Theme = theme.Theme;
const input = @import("prompt.zig");
const Prompt = input.Prompt;
const Picker = @import("picker.zig").Picker;
const FilePicker = @import("file_picker.zig").FilePicker;
const path_label = @import("path_label.zig");

pub const Message = union(enum) { info: []const u8, err: []const u8, notice: []const u8 };

pub const Overlay = struct {
    prompt: ?*const Prompt = null,
    search: ?*const @import("search.zig").Session = null,

    fn selections(self: Overlay, view: *const View) *const fie.selection.Selections {
        if (self.search) |session| {
            if (session.result == .found) return &session.preview;
        }
        return view.selectionSet();
    }

    fn pattern(self: Overlay, view: *const View) ?*const fie.search.Literal {
        if (self.search) |session| switch (session.result) {
            .found => return &session.candidate.?,
            .missing => return null,
            .empty => {},
        };
        if (view.show_matches) return &view.search_state.literal.?;
        return null;
    }
};

pub const LineNumbers = enum { none, absolute, relative, hybrid };

/// Borrowed for one draw. The destination window and anchor determine
/// which rows to lay out and which byte range to query for highlights.
pub const Display = struct {
    document: *const fie.document.Document,
    tab_width: u8 = fie.width.default_tab_width,
    syntax: ?struct {
        tree: *fie.syntax.Syntax,
        gpa: Allocator,
    } = null,
    interaction: ?Interaction = null,

    const Interaction = struct {
        selections: *const fie.selection.Selections,
        pattern: ?*const fie.search.Literal,
        cursor: usize,
        line: usize,
        underline: bool,
    };

    pub fn fromDocument(doc: *const fie.document.Document) Display {
        return .{ .document = doc };
    }

    pub fn fromView(view: *const View, overlay: Overlay) Display {
        const buffer = view.buffer;
        const doc = &buffer.document;
        const set = overlay.selections(view);
        const cursor = set.items.items[set.primary].cursor(doc);
        return .{
            .document = doc,
            .tab_width = buffer.tab_width,
            .syntax = if (buffer.syntax) |*tree| .{ .tree = tree, .gpa = buffer.gpa } else null,
            .interaction = .{
                .selections = set,
                .pattern = overlay.pattern(view),
                .cursor = cursor,
                .line = (doc.offsetToPoint(cursor) catch unreachable).row,
                .underline = view.mode != .select and set.items.items.len == 1,
            },
        };
    }
};

pub const Renderer = struct {
    numbers: LineNumbers = .hybrid,
    styles: Theme,
    /// All visible rows of the focused logical line in the last paint.
    focused_rows: ?struct { first: u16, last: u16 } = null,

    pub fn init(source: *const fie.theme.Theme, depth: theme.Depth) Renderer {
        return .{ .styles = Theme.init(source, depth) };
    }

    pub fn bufferName(frame: Allocator, editor: *fie.editor.Editor, id: fie.editor.ViewId) ![]const u8 {
        const number = @backingInt(editor.bufferId(id));
        const file = editor.view(id).buffer.location orelse
            return std.fmt.allocPrint(frame, "[scratch {d}]", .{number});
        const name = try path_label.escaped(frame, file.path);
        if (editor.buffers.count() == 1) return name;
        return std.fmt.allocPrint(frame, "[{d}] {s}", .{ number, name });
    }

    /// The gutter depends on the destination document's line count. A switch
    /// can change the available width even without a terminal resize.
    pub const Area = struct {
        width: usize,
        height: usize,
        gutter: bool,

        fn gutterWidth(self: Area, doc: *const fie.document.Document) usize {
            if (!self.gutter) return 0;
            const columns = @max(3, std.fmt.count("{d}", .{doc.lineCount()})) + 1;
            return if (self.width > columns) columns else 0;
        }

        pub fn fit(self: Area, viewport: *Viewport) void {
            viewport.width = self.width - self.gutterWidth(&viewport.buffer.document);
            viewport.height = self.height;
        }
    };

    pub fn area(self: *const Renderer, screen: *const vaxis.Screen) Area {
        return .{
            .width = screen.width,
            // Keep one text row on tiny screens, otherwise reserve two
            // rows for status and prompts.
            .height = if (screen.height >= 3) screen.height - 2 else @min(1, screen.height),
            .gutter = self.numbers != .none,
        };
    }

    /// Whether the file picker preview pane is visible at these full-screen
    /// dimensions. Scheduling and drawing share this pure layout.
    pub fn filePreviewVisible(width: u16, height: u16) bool {
        const geometry = Popup.Geometry.of(width, height) orelse return false;
        return PreviewPane.of(geometry.panel_width, geometry.fileRows().body).split;
    }

    /// Keep frame storage and document bytes alive while reusing these
    /// cells for bottom-row-only updates.
    pub fn draw(self: *Renderer, frame: Allocator, root: vaxis.Window, view: *const View, viewport: *const Viewport, path: []const u8, message: ?Message, overlay: Overlay) !void {
        const screen = root.screen;
        if (screen.height == 0 or screen.width == 0) return;
        const display = Display.fromView(view, overlay);
        const body = root.child(.{ .height = @intCast(viewport.height) });
        // Input and cursor reveal already fitted the main viewport.
        try self.paint(frame, body, display, viewport.buffer.anchor(viewport.anchor), body.width - viewport.width);
        if (screen.height >= 2) {
            const status = screenRow(screen, viewport.height);
            const interaction = display.interaction.?;
            try drawStatus(frame, status, view, path, interaction.cursor, interaction.line, interaction.selections.items.items.len, &self.styles);
        }
        self.drawBottom(screen, message, overlay.prompt);
    }

    /// Paint only this window, including its gutter and blank rows. Wrap at
    /// the visible width without resizing or scrolling the source viewport.
    /// `anchor` identifies the first visual row, as in layout.Rows.
    pub fn drawDocument(self: *Renderer, frame: Allocator, window: vaxis.Window, display: Display, anchor: usize) !void {
        const region = clipped(window) orelse return;
        const bounds: Area = .{ .width = region.width, .height = region.height, .gutter = self.numbers != .none };
        try self.paint(frame, region, display, anchor, bounds.gutterWidth(display.document));
    }

    fn paint(self: *Renderer, frame: Allocator, region: vaxis.Window, display: Display, anchor: usize, gutter: usize) !void {
        const styles = &self.styles;
        const doc = display.document;
        const line = if (display.interaction) |it| it.line else null;
        const underline = if (display.interaction) |it| it.underline else false;
        const options: fie.layout.Options = .{ .width = region.width - gutter, .tab_width = display.tab_width };
        // Keep just the visible geometry so one clipped query serves every
        // wrapped row, even when the first row starts inside a capture.
        const storage = try frame.alloc(fie.layout.DocumentRow, region.height);
        var iterator = fie.layout.Rows.init(doc, anchor, options);
        var count: usize = 0;
        while (count < storage.len) : (count += 1) storage[count] = iterator.next() orelse break;
        const rows = storage[0..count];
        var selections: SelectionScan = .{
            .doc = doc,
            .set = if (display.interaction) |it| it.selections else null,
        };
        var spans: []const fie.highlight.Highlight = &.{};
        if (rows.len != 0) {
            if (display.syntax) |source| {
                spans = try source.tree.visibleHighlights(source.gpa, doc, .{
                    .start = rows[0].visual.range.start,
                    .end = rows[rows.len - 1].visual.range.end,
                });
            }
            const pattern = if (display.interaction) |it| it.pattern else null;
            if (pattern) |literal| {
                // An occurrence can start before the first visible byte or
                // end beyond the last. Include a visible LF on a final row.
                const last = rows[rows.len - 1].visual;
                const end = last.range.end + @as(usize, @intFromBool(last.last and last.range.end < doc.len()));
                const extra = literal.text.len - 1;
                selections.matches = literal.matches(doc, .{
                    .start = rows[0].visual.range.start -| extra,
                    .end = @min(doc.len(), end +| extra),
                }, .forward) catch unreachable;
            }
        }
        var syntax: SyntaxScan = .{ .styles = styles, .spans = spans };
        self.focused_rows = null;
        for (0..region.height) |y| {
            const cells = windowRow(region, y);
            @memset(cells, .{ .style = styles.role(.text) });
            if (y >= rows.len) continue;
            const row = rows[y];
            const focused = row.line == line;
            if (focused) {
                if (self.focused_rows) |*band| {
                    band.last = @intCast(y);
                } else self.focused_rows = .{ .first = @intCast(y), .last = @intCast(y) };
            }
            if (gutter > 0) {
                // A standalone document has no cursor to count from.
                const relative = self.numbers == .relative or (self.numbers == .hybrid and !focused);
                const number = if (relative and line != null)
                    @max(row.line, line.?) - @min(row.line, line.?)
                else
                    row.line + 1;
                const mark = if (row.visual.continuation) "↪" else try std.fmt.allocPrint(frame, "{d}", .{number});
                const len = if (row.visual.continuation) 1 else mark.len;
                const role: fie.theme.Role = if (row.visual.continuation) .wrap_indicator else if (focused) .line_number_active else .line_number;
                label(cells[gutter - 1 - len ..][0..len], mark, styles.role(role));
            }
            try drawRow(frame, cells[gutter..], &selections, &syntax, row.visual, options, focused and underline);
        }
    }

    /// Overlay the active document without refitting its viewport. The
    /// preview has its own width and starts near the candidate's cursor.
    pub fn drawPicker(self: *Renderer, frame: Allocator, root: vaxis.Window, editor: *fie.editor.Editor, picker: *Picker, prompt: *const Prompt) !void {
        const styles = &self.styles;
        const popup = Popup.open(root, styles) orelse return;
        const panel = popup.panel;
        const edge = styles.role(.mode_normal);
        const text = styles.role(.text);
        const count = try std.fmt.allocPrint(frame, "{d}/{d}", .{ picker.count, picker.items.len });
        popupHeader(
            windowRow(panel, 0),
            " Buffers",
            count,
            styles.role(.status_line),
            prompt,
            styles,
        );
        if (panel.height == 1) {
            _ = picker.visible(0);
            return;
        }
        const height = panel.height - 1 - @as(u16, @intFromBool(popup.geometry.footer));
        popup.drawHelp(styles);

        const pane = PreviewPane.of(panel.width, height);
        const list = panel.child(.{ .y_off = 1, .width = pane.list_width, .height = height });
        const visible = picker.visible(height);
        if (visible.len == 0) {
            label(windowRow(list, 0), "No matching buffers", styles.role(.status_line));
            return;
        }
        const indices = try frame.alloc(usize, picker.matcher.queryLen());
        const ids = editor.buffers.keys();
        const digits = std.fmt.count("{d}", .{@backingInt(ids[ids.len - 1])});
        for (visible, 0..) |item, index| {
            const cells = windowRow(list, index);
            const active = index + picker.top == picker.selected;
            const base = if (active) styles.role(.picker_active) else text;
            if (active) {
                @memset(cells, .{ .style = base });
                label(cells, "›", theme.overlay(base, edge));
            }
            var left: usize = 1;
            if (cells.len >= digits + 7) {
                const id = try std.fmt.allocPrint(frame, "{d}", .{@backingInt(item.id)});
                label(cells[2 + digits - id.len ..], id, base);
                left = digits + 3;
            }
            if (cells.len > left + 1) {
                if (editor.buffers.get(item.id).?.document.dirty)
                    label(cells[left..], "+", theme.overlay(base, styles.role(.modified)));
                left += 2;
            }
            if (left >= cells.len) continue;
            if (indices.len != 0) _ = (try picker.matcher.positions(item.name, indices)).?;
            drawName(cells[left..], item.name, indices, base, theme.overlay(base, styles.role(.picker_match)));
        }

        if (pane.split) {
            const id = editor.viewOf(picker.current().?).?;
            const region = panel.child(.{ .x_off = pane.list_width + 1, .y_off = 1, .height = height });
            for (1..1 + height) |i| label(windowRow(panel, i)[pane.list_width..], "│", edge);
            try self.drawViewPreview(frame, region, editor.view(id));
        }
    }

    fn drawViewPreview(self: *Renderer, frame: Allocator, region: vaxis.Window, view: *const View) !void {
        const display = Display.fromView(view, .{});
        const bounds: Area = .{ .width = region.width, .height = region.height, .gutter = self.numbers != .none };
        const options: fie.layout.Options = .{
            .width = bounds.width - bounds.gutterWidth(display.document),
            .tab_width = display.tab_width,
        };
        const top = fie.layout.moveRows(display.document, display.interaction.?.cursor, .up, region.height / 2, options);
        try self.drawDocument(frame, region, display, top.visual.range.start);
    }

    /// Overlay streaming workspace files. Discovery and preview I/O run
    /// off-thread; the application thread drains batches, reconciles the
    /// selection and polls previews before drawing.
    pub fn drawFilePicker(self: *Renderer, frame: Allocator, root: vaxis.Window, editor: *fie.editor.Editor, picker: *FilePicker, prompt: *const Prompt) !void {
        const styles = &self.styles;
        const popup = Popup.open(root, styles) orelse return;
        const panel = popup.panel;
        const edge = styles.role(.mode_normal);
        const text = styles.role(.text);
        const failed = picker.failure != null;
        const status: []const u8 = if (failed)
            "error"
        else if (picker.scanning)
            "scanning"
        else if (picker.skipped != 0)
            "incomplete"
        else
            "complete";
        const info = try std.fmt.allocPrint(frame, "{d}/{d} {s}", .{
            picker.results.items.len,
            picker.candidates.items.len,
            status,
        });
        popupHeader(
            windowRow(panel, 0),
            " Files",
            info,
            styles.role(if (failed) .error_message else .status_line),
            prompt,
            styles,
        );

        const rows = popup.geometry.fileRows();
        const show_root = rows.root;
        if (show_root) {
            const row = windowRow(panel, 1);
            const prefix = " Root: ";
            label(row, prefix, styles.role(.status_line));
            if (row.len > prefix.len) {
                const root_label = try path_label.escaped(frame, picker.root);
                label(row[prefix.len..], root_label, styles.role(.status_line));
            }
        }
        popup.drawHelp(styles);
        const height = rows.body;
        const pane = PreviewPane.of(popup.geometry.panel_width, height);
        const visible = picker.visible(height);
        if (height == 0) return;
        const list = panel.child(.{ .y_off = 1 + @as(u16, @intFromBool(show_root)), .width = pane.list_width, .height = height });
        if (visible.len == 0) {
            if (failed and picker.candidates.items.len == 0) {
                const message = try std.fmt.allocPrint(frame, "Scan failed: {s}", .{@errorName(picker.failure.?)});
                label(windowRow(list, 0), message, styles.role(.error_message));
            } else if (picker.scanning) {
                label(windowRow(list, 0), "Scanning files...", styles.role(.status_line));
            } else if (picker.candidates.items.len == 0) {
                const message: []const u8 = if (picker.skipped != 0)
                    "Some directories skipped"
                else
                    "No visible files";
                label(windowRow(list, 0), message, styles.role(.status_line));
            } else {
                label(windowRow(list, 0), "No matching files", styles.role(.status_line));
            }
            return;
        }
        const indices = try frame.alloc(usize, picker.matcher.queryLen());
        for (visible, 0..) |item, index| {
            const cells = windowRow(list, index);
            const active = index + picker.top == picker.selected;
            const base = if (active) styles.role(.picker_active) else text;
            if (active) {
                @memset(cells, .{ .style = base });
                label(cells, "›", theme.overlay(base, edge));
            }
            if (cells.len <= 1) continue;
            if (indices.len != 0) _ = (try picker.matcher.positions(item.label, indices)).?;
            drawName(cells[1..], item.label, indices, base, theme.overlay(base, styles.role(.picker_match)));
        }
        if (!pane.split) return;

        const preview_x = pane.list_width + 1;
        const body_y = 1 + @as(u16, @intFromBool(show_root));
        for (0..height) |i| label(windowRow(panel, body_y + i)[pane.list_width..], "│", edge);
        const preview = panel.child(.{ .x_off = preview_x, .y_off = body_y, .width = pane.preview_width, .height = height });
        const result = picker.previewResult() orelse return;
        switch (result) {
            .pending => label(windowRow(preview, 0), "Loading preview...", styles.role(.status_line)),
            .binary => label(windowRow(preview, 0), "Binary data: NUL in first 64 KiB", styles.role(.status_line)),
            .invalid_utf8 => label(windowRow(preview, 0), "Invalid UTF-8 in first 64 KiB", styles.role(.status_line)),
            .unavailable => |err| {
                const message = try std.fmt.allocPrint(frame, "Preview failed: {s}", .{@errorName(err)});
                label(windowRow(preview, 0), message, styles.role(.error_message));
            },
            .buffer => |number| {
                const id = editor.viewOf(number) orelse return;
                try self.drawViewPreview(frame, preview, editor.view(id));
            },
            .document => |doc| {
                const syntax_error = doc.syntax_error;
                const footers = @as(u16, @intFromBool(doc.truncated)) + @as(u16, @intFromBool(syntax_error != null));
                const body_height = height - footers;
                const body = preview.child(.{ .height = body_height });
                var display = Display.fromDocument(doc.doc);
                if (doc.syntax) |tree| display.syntax = .{ .tree = tree, .gpa = picker.gpa };
                try self.drawDocument(frame, body, display, 0);
                var footer = body_height;
                if (doc.truncated) {
                    label(windowRow(preview, footer), " Truncated at 64 KiB", styles.role(.status_line));
                    footer += 1;
                }
                if (syntax_error) |err| {
                    const message = try std.fmt.allocPrint(frame, " Syntax failed: {s}", .{@errorName(err)});
                    label(windowRow(preview, footer), message, styles.role(.error_message));
                }
            },
        }
    }

    pub fn drawBottom(self: *const Renderer, screen: *vaxis.Screen, message: ?Message, prompt: ?*const Prompt) void {
        if (screen.width == 0 or screen.height == 0) return;
        if (screen.height < 3 and message == null and prompt == null) return;
        const cells = screenRow(screen, screen.height - 1);
        const styles = &self.styles;
        @memset(cells, .{ .style = styles.role(.command_line) });
        if (prompt) |p| {
            var available = cells.len;
            if (message) |msg| {
                const text = switch (msg) {
                    .info, .err, .notice => |text| text,
                };
                // Prefer an editable prompt on narrow screens. A notice has
                // no short form; it is dropped instead.
                const short: []const u8 = switch (msg) {
                    .notice => "",
                    .err => if (p.prefix == ':') "Name required" else "No match",
                    .info => if (p.prefix == ':') "Name required" else "Wrapped",
                };
                const feedback = if (text.len + 8 <= available) text else short;
                if (feedback.len != 0 and feedback.len + 4 <= available) {
                    available -= feedback.len;
                    label(cells[available..], feedback, styles.role(if (msg == .err) .error_message else .status_line));
                    available -= 1;
                }
            }
            drawPrompt(cells[0..available], p, styles);
        } else if (message) |msg| switch (msg) {
            .info, .notice => |text| label(cells, text, styles.role(.status_line)),
            .err => |text| label(cells, text, styles.role(.error_message)),
        };
    }

    /// Draw a picker's bottom row after its popup. On terminals shorter than
    /// six rows the popup takes the full height and covers that row, so a
    /// notice is painted back over the last list row unless the popup header
    /// prompt shares it or the popup reports a failure, which outlasts the
    /// notice. A popup that leaves the bottom row alone keeps it cleared
    /// here as before.
    pub fn drawPickerNotice(self: *const Renderer, screen: *vaxis.Screen, message: ?Message, popup_failed: bool) void {
        if (screen.width == 0 or screen.height == 0) return;
        const geometry = Popup.Geometry.of(screen.width, screen.height) orelse return;
        const bottom = screen.height - 1;
        const prompt_row = geometry.y + @as(u16, @intFromBool(geometry.framed));
        if (bottom == prompt_row) return;
        const covered = geometry.y + geometry.height >= screen.height;
        if (covered and (message == null or popup_failed)) return;
        self.drawBottom(screen, message, null);
    }
};

/// Shared preview split proportions. The body height excludes the popup
/// header, optional root row and help footer.
const PreviewPane = struct {
    split: bool,
    list_width: u16,
    preview_width: u16,

    fn of(panel_width: u16, body_height: u16) PreviewPane {
        if (panel_width < 64 or body_height < 3)
            return .{ .split = false, .list_width = panel_width, .preview_width = 0 };
        const list_width = @max(28, panel_width / 5 * 2);
        return .{
            .split = true,
            .list_width = list_width,
            .preview_width = panel_width - list_width - 1,
        };
    }
};

/// Shared popup geometry and clearing for the buffer and file pickers.
const Popup = struct {
    panel: vaxis.Window,
    geometry: Geometry,

    /// Pure panel geometry for a full-screen terminal, before windows are
    /// clamped or pixels touched.
    const Geometry = struct {
        framed: bool,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        panel_width: u16,
        panel_height: u16,
        footer: bool,

        fn of(screen_width: u16, screen_height: u16) ?Geometry {
            if (screen_width == 0 or screen_height == 0) return null;
            const framed = screen_width >= 24 and screen_height >= 7;
            const x: u16 = if (framed) screen_width / 16 else 0;
            // Center above the status and prompt. Keep the full screen for
            // the list when a very short terminal can't spare those two rows.
            const available: u16 = if (screen_height >= 6) screen_height - 2 else screen_height;
            const y: u16 = if (framed) available / 14 else 0;
            const width = screen_width - 2 * x;
            const height = available - 2 * y;
            const panel_width = if (framed) width -| 2 else width;
            const panel_height = if (framed) height -| 2 else height;
            return .{
                .framed = framed,
                .x = x,
                .y = y,
                .width = width,
                .height = height,
                .panel_width = panel_width,
                .panel_height = panel_height,
                .footer = panel_height >= 8 and panel_width >= 32,
            };
        }

        fn fileRows(self: Geometry) struct { root: bool, body: u16 } {
            const root = self.panel_height >= 3;
            return .{
                .root = root,
                .body = self.panel_height -| 1 -| @as(u16, @intFromBool(root)) -| @as(u16, @intFromBool(self.footer)),
            };
        }
    };

    fn open(root: vaxis.Window, styles: *const Theme) ?Popup {
        const geometry = Geometry.of(root.width, root.height) orelse return null;
        const edge = styles.role(.mode_normal);
        const text = styles.role(.text);
        const outer = root.child(.{ .x_off = geometry.x, .y_off = geometry.y, .width = geometry.width, .height = geometry.height });
        for (0..outer.height) |i| {
            const row = screenRow(root.screen, i + geometry.y);
            // A wide glyph straddling the left edge would hide the border.
            if (geometry.x > 0 and row[geometry.x - 1].char.width == 2) row[geometry.x - 1] = .{ .style = text };
            @memset(row[geometry.x..][0..outer.width], .{ .style = text });
        }
        const panel = if (geometry.framed) outer.child(.{ .border = .{ .where = .all, .style = edge } }) else outer;
        return .{
            .panel = panel,
            .geometry = geometry,
        };
    }

    fn drawHelp(self: Popup, styles: *const Theme) void {
        if (!self.geometry.footer) return;
        const help = windowRow(self.panel, self.panel.height - 1);
        label(help, if (self.panel.width >= 62)
            " Enter open   Esc cancel   Ctrl-n/p move   Ctrl-d/u half page"
        else
            " Enter open   Esc cancel", styles.role(.status_line));
    }
};

fn popupHeader(header: []Cell, title: []const u8, info: []const u8, info_style: Style, prompt: *const Prompt, styles: *const Theme) void {
    var query = header;
    const title_cells = title.len + 1;
    if (header.len >= title_cells + 11) {
        label(header, title, styles.role(.mode_normal));
        query = header[title_cells..];
        if (info.len != 0 and query.len >= info.len + 7) {
            const right = query.len - info.len - 1;
            label(query[right..], info, info_style);
            query = query[0 .. right - 1];
        }
    }
    drawPrompt(query, prompt, styles);
}

// Vaxis clamps the right and bottom when creating a child, but represents
// clipped left/top edges with negative parent offsets. Intersect them before
// taking row slices, including for nested windows inside a clipped parent.
fn clipped(window: vaxis.Window) ?vaxis.Window {
    const left = -@as(i32, window.parent_x_off);
    const top = -@as(i32, window.parent_y_off);
    if (left >= window.width or top >= window.height) return null;
    if (left == 0 and top == 0) return window;
    return window.child(.{ .x_off = @intCast(left), .y_off = @intCast(top) });
}

fn windowRow(window: vaxis.Window, row: usize) []Cell {
    const x: usize = @intCast(window.x_off);
    const y: usize = @intCast(window.y_off);
    return screenRow(window.screen, y + row)[x..][0..window.width];
}

fn screenRow(screen: *vaxis.Screen, row: usize) []Cell {
    return screen.buf[row * screen.width ..][0..screen.width];
}

const Highlight = enum {
    plain,
    search_match,
    selected,
    secondary,
    primary,

    fn style(self: Highlight, base: Style, styles: *const Theme) Style {
        const role: fie.theme.Role = switch (self) {
            .plain => return base,
            .search_match => .search_match,
            .selected => .selection,
            .secondary => .cursor_secondary,
            .primary => .cursor,
        };
        return theme.overlay(base, styles.role(role));
    }
};

/// Both characters and clipped, non-overlapping syntax spans arrive in
/// ascending byte order. Never restart the scan at a soft wrap.
const SyntaxScan = struct {
    styles: *const Theme,
    spans: []const fie.highlight.Highlight,

    fn at(self: *SyntaxScan, offset: usize) Style {
        while (self.spans.len > 0) {
            const span = self.spans[0];
            if (offset < span.range.start) break;
            if (offset < span.range.end) return self.styles.highlights.getPtrConst(span.id).*;
            self.spans = self.spans[1..];
        }
        return self.styles.role(.text);
    }
};

/// Seek once on the first visible row, then advance in document order.
const SelectionScan = struct {
    doc: *const fie.document.Document,
    set: ?*const fie.selection.Selections,
    index: usize = 0,
    cursor: ?usize = null,

    matches: ?fie.search.Matches = null,
    occurrence: ?fie.document.Range = null,

    fn at(self: *SelectionScan, offset: usize) Highlight {
        const selected = self.selectionAt(offset);
        if (selected != .plain) return selected;
        if (self.matches) |*matches| {
            // The first occurrence ending after this byte determines
            // coverage, even for overlapping occurrences.
            while (self.occurrence == null or self.occurrence.?.end <= offset) {
                self.occurrence = matches.next() orelse {
                    self.matches = null;
                    return .plain;
                };
            }
            if (self.occurrence.?.start <= offset) return .search_match;
        }
        return .plain;
    }

    fn selectionAt(self: *SelectionScan, offset: usize) Highlight {
        const set = self.set orelse return .plain;
        const items = set.items.items;
        var high = items.len;
        // Find the first selection ending after offset, including an empty EOF cursor.
        if (self.index < high and self.cursor == null) {
            while (self.index < high) {
                const mid = self.index + (high - self.index) / 2;
                const sel = items[mid];
                if (!sel.isEmpty() and sel.range().end <= offset) self.index = mid + 1 else high = mid;
            }
        }
        while (self.index < items.len) {
            const sel = items[self.index];
            if (self.cursor == null) self.cursor = sel.cursor(self.doc);
            if (self.cursor.? == offset) return if (self.index == set.primary) .primary else .secondary;
            const range = sel.range();
            if (offset < range.start) return .plain;
            if (offset < range.end) return .selected;
            self.index += 1;
            self.cursor = null;
        }
        return .plain;
    }
};

fn drawRow(frame: Allocator, cells: []Cell, scan: *SelectionScan, syntax: *SyntaxScan, row: fie.layout.VisualRow, options: fie.layout.Options, focus: bool) !void {
    const styles = syntax.styles;
    const decoration = styles.role(.focused_line);
    if (focus) @memset(cells, .{ .style = theme.overlay(styles.role(.text), decoration) });
    var chars = fie.layout.displayChars(scan.doc, row, options);
    var current = chars.next();
    // With no preceding glyph, leading marks share the first cell. Keep
    // their strongest decoration even when that cell also covers the LF.
    var leading: Highlight = .plain;
    while (current) |mark| {
        if (mark.width != 0) break;
        const h = scan.at(mark.offset);
        if (@backingInt(h) > @backingInt(leading)) leading = h;
        current = chars.next();
    }
    if (current == null and row.range.start != row.range.end) {
        const bytes = try frame.alloc(u8, 1 + row.range.end - row.range.start);
        bytes[0] = ' ';
        scan.doc.rope.copyRange(row.range.start, bytes[1..]);
        cells[row.indent].char = .{ .grapheme = bytes, .width = 1 };
        cells[row.indent].style = leading.style(cells[row.indent].style, styles);
    }
    var first = row.range.start;
    while (current) |ch| {
        var highlight = scan.at(ch.offset);
        if (@backingInt(leading) > @backingInt(highlight)) highlight = leading;
        leading = .plain;
        current = chars.next();
        var bytes = if (ch.codepoint == '\t') " " else try glyph(frame, ch);
        const trailing = if (current) |next| next.offset else row.range.end;
        while (current) |mark| {
            if (mark.width != 0) break;
            const h = scan.at(mark.offset);
            if (@backingInt(h) > @backingInt(highlight)) highlight = h;
            current = chars.next();
        }
        const end = if (current) |next| next.offset else row.range.end;
        if (first != ch.offset or trailing != end) {
            const middle = bytes.len + ch.offset - first;
            const joined = try frame.alloc(u8, middle + end - trailing);
            @memcpy(joined[0..bytes.len], bytes);
            if (first != ch.offset) scan.doc.rope.copyRange(first, joined[bytes.len..middle]);
            if (trailing != end) scan.doc.rope.copyRange(trailing, joined[middle..]);
            bytes = joined;
        }
        first = end;
        const token = syntax.at(ch.offset);
        const style = highlight.style(if (focus) theme.overlay(token, decoration) else token, styles);
        if (ch.codepoint == '\t') {
            @memset(cells[ch.column..][0..ch.width], .{ .style = style });
            cells[ch.column].char.grapheme = bytes;
        } else {
            cells[ch.column] = .{ .char = .{ .grapheme = bytes, .width = @intCast(@max(1, ch.width)) }, .style = style };
        }
    }
    if (row.last) {
        const h = scan.at(row.range.end);
        if (@backingInt(h) >= @backingInt(leading)) cells[row.width].style = h.style(cells[row.width].style, styles);
    }
}

fn control(cp: u21) bool {
    return cp < 32 or (cp >= 127 and cp <= 159);
}

fn glyph(frame: Allocator, ch: fie.layout.DisplayChar) ![]const u8 {
    if (control(ch.codepoint)) return "?";
    if (ch.bytes.len != 0) return ch.bytes;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(ch.codepoint, &buf) catch unreachable;
    return frame.dupe(u8, buf[0..len]);
}

/// Clip UI text on cell boundaries. Paths can contain invalid UTF-8 or
/// escape bytes; neither may be forwarded to the terminal as instructions.
fn label(cells: []Cell, text: []const u8, style: Style) void {
    var start: usize = 0;
    var x: usize = 0;
    while (start < text.len and x < cells.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[start]) catch 0;
        const bytes = text[start..][0..@min(len, text.len - start)];
        const cp = if (len != 0 and bytes.len == len) std.unicode.utf8Decode(bytes) catch 0 else 0;
        start += if (cp == 0) 1 else bytes.len;
        const w = fie.width.codePointWidth(cp);
        if (w == 0) continue;
        if (x + w > cells.len) break;
        cells[x] = .{ .char = .{ .grapheme = if (control(cp)) "?" else bytes, .width = w }, .style = style };
        x += w;
    }
}

/// Keep the filename visible on long paths. Match positions refer to
/// original bytes, not display columns or the truncated suffix.
fn drawName(cells: []Cell, name: []const u8, positions: []const usize, base: Style, matched: Style) void {
    var start = name.len;
    var used: usize = 0;
    while (start > 0) {
        const prev = input.previous(name, start);
        const width = promptWidth(name, prev);
        if (used + width > cells.len) break;
        used += width;
        start = prev;
    }
    var x: usize = 0;
    if (start > 0) {
        label(cells, "…", base);
        x = 1;
        if (used == cells.len) {
            while (start < name.len and promptWidth(name, start) == 0) start = input.next(name, start);
            if (start < name.len) start = input.next(name, start);
        }
    }
    var remaining = positions;
    while (start < name.len and x < cells.len) {
        var end = input.next(name, start);
        const cp = std.unicode.utf8Decode(name[start..end]) catch unreachable;
        const width = fie.width.codePointWidth(cp);
        if (width == 0) {
            start = end;
            continue;
        }
        while (end < name.len and promptWidth(name, end) == 0) end = input.next(name, end);
        while (remaining.len > 0 and remaining[0] < start) remaining = remaining[1..];
        cells[x] = .{
            .char = .{ .grapheme = if (control(cp)) "?" else name[start..end], .width = width },
            .style = if (remaining.len > 0 and remaining[0] < end) matched else base,
        };
        x += width;
        start = end;
    }
}

fn drawStatus(frame: Allocator, cells: []Cell, view: *const View, path: []const u8, cursor: usize, line: usize, selection_count: usize, styles: *const Theme) !void {
    const style = styles.role(.status_line);
    @memset(cells, .{ .style = style });
    const mode, const mode_style = switch (view.mode) {
        .normal => .{ "NORMAL", styles.role(.mode_normal) },
        .insert => .{ "INSERT", styles.role(.mode_insert) },
        .select => .{ "SELECT", styles.role(.mode_select) },
    };
    const buf = view.buffer;
    const dirty = if (buf.document.dirty) " [+]" else "";
    label(cells, mode, mode_style);
    if (cells.len <= mode.len) return;
    const left = mode.len + 1;
    const column = fie.width.column(&buf.document, cursor, buf.tab_width) catch unreachable;
    const info = try std.fmt.allocPrint(frame, "{d} sel  {d}:{d}  {s}", .{ selection_count, line + 1, column + 1, if (buf.line_ending == .lf) "LF" else "CRLF" });
    var right = cells.len;
    if (left + dirty.len + info.len + 2 <= right) {
        right -= info.len;
        label(cells[right..], info, style);
        right -= 1;
    }
    const path_end = @max(left, right -| dirty.len);
    label(cells[left..path_end], path, style);
    label(cells[path_end..right], dirty, styles.role(.modified));
}

fn drawPrompt(cells: []Cell, prompt: *const Prompt, styles: *const Theme) void {
    const style = styles.role(.command_line);
    cells[0].char.grapheme = (&prompt.prefix)[0..1];
    if (cells.len == 1) return;

    // Leave room for the character under the cursor (or a blank at end).
    const text = prompt.text.items;
    var start = prompt.cursor;
    const cursor_width = if (start == text.len) 1 else @max(1, promptWidth(text, start));
    var room = cells.len -| (1 + @as(usize, cursor_width));
    while (start > 0) {
        const prev = input.previous(text, start);
        const width = promptWidth(text, prev);
        if (width > room) break;
        room -= width;
        start = prev;
    }
    var x: usize = 1;
    var cursor = x;
    while (start < text.len and x < cells.len) {
        const end = input.next(text, start);
        const cp = std.unicode.utf8Decode(text[start..end]) catch unreachable;
        const width = fie.width.codePointWidth(cp);
        if (start <= prompt.cursor) cursor = x;
        if (width > cells.len - x) break;
        if (width == 0) {
            start = end;
            continue;
        }
        var after = end;
        while (after < text.len and promptWidth(text, after) == 0) after = input.next(text, after);
        cells[x].char = .{ .grapheme = if (control(cp)) "?" else text[start..after], .width = width };
        x += width;
        start = after;
    }
    if (prompt.cursor == text.len) cursor = x;
    cells[cursor].style = theme.overlay(style, styles.role(.cursor));
}

fn promptWidth(text: []const u8, start: usize) usize {
    const cp = std.unicode.utf8Decode(text[start..input.next(text, start)]) catch unreachable;
    return fie.width.codePointWidth(cp);
}

fn testWindow(screen: *vaxis.Screen) vaxis.Window {
    return .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = screen,
    };
}

fn rowContains(cells: []const Cell, needle: []const u8) bool {
    if (needle.len > cells.len) return false;
    outer: for (0..cells.len - needle.len + 1) |start| {
        for (needle, 0..) |byte, i| {
            const cell = cells[start + i];
            if (cell.char.width != 1 or cell.char.grapheme.len != 1 or cell.char.grapheme[0] != byte)
                continue :outer;
        }
        return true;
    }
    return false;
}

fn expectRowContains(cells: []const Cell, needle: []const u8) !void {
    try std.testing.expect(rowContains(cells, needle));
}

fn screenHas(screen: *vaxis.Screen, needle: []const u8) bool {
    for (0..screen.height) |row| {
        if (rowContains(screenRow(screen, row), needle)) return true;
    }
    return false;
}

fn testFilePicker(editor: *const fie.editor.Editor, paths: []const []const u8) !FilePicker {
    try editor.dir.createDir(editor.io, ".git", .default_dir);
    var picker = try FilePicker.init(editor.gpa, editor.io, editor.dir);
    errdefer picker.deinit();
    for (paths) |path| {
        const escaped = try path_label.escaped(picker.arena.allocator(), path);
        try picker.candidates.append(picker.gpa, .{ .path = path, .label = escaped, .score = 0 });
    }
    return picker;
}

test "file picker stays safe at zero and tiny sizes" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"src/main.zig"});
    defer picker.deinit();
    try picker.filter("");
    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    for (0..6) |size| {
        var screen = try vaxis.Screen.init(gpa, .{ .cols = @intCast(size), .rows = @intCast(size), .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(gpa);
        try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
        if (size == 0) continue;
        try std.testing.expectEqualStrings(">", screenRow(&screen, 0)[0].char.grapheme);
        if (size >= 2) try std.testing.expectEqualStrings("›", screenRow(&screen, 1 + @as(usize, @intFromBool(size >= 3)))[0].char.grapheme);
        if (size >= 3) {
            const root = screenRow(&screen, 1);
            try std.testing.expectEqualStrings(" ", root[0].char.grapheme);
            try std.testing.expectEqualStrings("R", root[1].char.grapheme);
            try std.testing.expectEqualStrings("o", root[2].char.grapheme);
        }
    }
}

test "picker notice stays visible on short screens without covering the prompt" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"src/main.zig"});
    defer picker.deinit();
    try picker.filter("");
    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const notice = "Ignored a malformed terminal sequence.";

    var four = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer four.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&four), &editor, &picker, &prompt);
    renderer.drawPickerNotice(&four, .{ .notice = notice }, false);
    try expectRowContains(screenRow(&four, 0), ">");
    try expectRowContains(screenRow(&four, 3), notice);

    // A scan failure on the popup's only body row outlasts the notice.
    var two = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 2, .x_pixel = 0, .y_pixel = 0 });
    defer two.deinit(gpa);
    picker.candidates.clearRetainingCapacity();
    try picker.filter("");
    picker.failure = error.AccessDenied;
    try renderer.drawFilePicker(frame.allocator(), testWindow(&two), &editor, &picker, &prompt);
    renderer.drawPickerNotice(&two, .{ .notice = notice }, true);
    try std.testing.expect(screenHas(&two, "Scan failed"));
    try std.testing.expect(!screenHas(&two, notice));
    picker.failure = null;

    var one = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 1, .x_pixel = 0, .y_pixel = 0 });
    defer one.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&one), &editor, &picker, &prompt);
    renderer.drawPickerNotice(&one, .{ .notice = notice }, false);
    try expectRowContains(screenRow(&one, 0), ">");
    try std.testing.expect(!screenHas(&one, notice));
}

test "full-width file picker shows safe root, counts, highlights and popup help" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{ "src/rendering/file_picker.zig", "src/main.zig" });
    defer picker.deinit();
    const bad_root = try gpa.dupe(u8, "/tmp/\\x0a\xff\x1b[31m\nroot");
    gpa.free(picker.root);
    picker.root = bad_root;
    try picker.filter("picker");
    var prompt: Prompt = .{ .prefix = '>' };
    defer prompt.deinit(gpa);
    try prompt.insert(gpa, "picker");
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 50, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try std.testing.expectEqualStrings("╭", screenRow(&screen, 0)[3].char.grapheme);
    const header = screenRow(&screen, 1);
    try expectRowContains(header, ">picker");
    try expectRowContains(header, "1/2 complete");
    const root = screenRow(&screen, 2);
    try expectRowContains(root, "Root: /tmp/\\\\x0a\\xff\\x1b[31m\\x0aroot");
    for (root) |cell| {
        if (cell.char.grapheme.len == 0) continue;
        try std.testing.expect(std.unicode.utf8ValidateSlice(cell.char.grapheme));
        for (cell.char.grapheme) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    }
    const row = screenRow(&screen, 3);
    try expectRowContains(row, "src/rendering/file_picker.zig");
    const base = renderer.styles.role(.picker_active);
    const matched = theme.overlay(base, renderer.styles.role(.picker_match));
    try std.testing.expectEqualStrings("›", row[4].char.grapheme);
    try std.testing.expectEqual(theme.overlay(base, renderer.styles.role(.mode_normal)), row[4].style);
    try std.testing.expectEqualStrings("s", row[5].char.grapheme);
    try std.testing.expectEqual(base, row[5].style);
    try std.testing.expectEqualStrings("p", row[24].char.grapheme);
    try std.testing.expectEqual(matched, row[24].style);
    try std.testing.expectEqualStrings("r", row[29].char.grapheme);
    try std.testing.expectEqual(matched, row[29].style);
    const help = screenRow(&screen, 8);
    try expectRowContains(help, "Enter open");
    try expectRowContains(help, "Esc cancel");
}

test "file picker header and empty states track progress, filtering and failure" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{});
    defer picker.deinit();
    var prompt: Prompt = .{ .prefix = '>' };
    defer prompt.deinit(gpa);
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);

    picker.scanning = true;
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "0/0 scanning");
    try expectRowContains(screenRow(&screen, 4), "Scanning files...");

    picker.scanning = false;
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "0/0 complete");
    try expectRowContains(screenRow(&screen, 4), "No visible files");

    picker.skipped = 1;
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "0/0 incomplete");
    try expectRowContains(screenRow(&screen, 4), "Some directories skipped");
    try std.testing.expectEqual(renderer.styles.role(.status_line), screenRow(&screen, 4)[6].style);
    picker.skipped = 0;

    try picker.candidates.append(gpa, .{ .path = "src/main.zig", .label = "src/main.zig", .score = 0 });
    try picker.candidates.append(gpa, .{ .path = "src/view.zig", .label = "src/view.zig", .score = 0 });
    try picker.filter("");
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "2/2 complete");
    try expectRowContains(screenRow(&screen, 4), "src/main.zig");
    try expectRowContains(screenRow(&screen, 5), "src/view.zig");

    picker.skipped = 1;
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "2/2 incomplete");
    try expectRowContains(screenRow(&screen, 4), "src/main.zig");
    picker.skipped = 0;

    try picker.filter("zzz");
    prompt.reset('>');
    try prompt.insert(gpa, "zzz");
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "0/2 complete");
    try expectRowContains(screenRow(&screen, 4), "No matching files");

    prompt.reset('>');
    try picker.filter("");
    picker.failure = error.AccessDenied;
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "2/2 error");
    try std.testing.expectEqual(renderer.styles.role(.error_message), screenRow(&screen, 2)[64].style);
    try expectRowContains(screenRow(&screen, 4), "src/main.zig");

    picker.candidates.clearRetainingCapacity();
    picker.results.clearRetainingCapacity();
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 2), "0/0 error");
    try expectRowContains(screenRow(&screen, 4), "Scan failed: AccessDenied");
    try std.testing.expectEqual(renderer.styles.role(.error_message), screenRow(&screen, 4)[6].style);
}

const PreviewNotify = struct {
    ready: std.Io.Event = .unset,

    fn notify(self: *PreviewNotify) fie.discovery.Notify {
        return .{ .context = self, .wake = wake };
    }

    fn wake(ptr: *anyopaque) void {
        const self: *PreviewNotify = @ptrCast(@alignCast(ptr));
        self.ready.set(std.testing.io);
    }

    fn wait(self: *PreviewNotify) !void {
        try self.ready.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        self.ready.reset();
    }
};

fn settlePreview(progress: *PreviewNotify, picker: *FilePicker, editor: *const fie.editor.Editor) !fie.preview.Result {
    while (true) {
        picker.syncPreview(editor, true);
        const result = picker.previewResult() orelse return error.NoPreview;
        if (result != .pending) return result;
        try progress.wait();
    }
}

fn waitSyntax(progress: *PreviewNotify, picker: *FilePicker, editor: *const fie.editor.Editor) !fie.preview.Result {
    var result = try settlePreview(progress, picker, editor);
    while (result == .document and result.document.syntax == null) {
        try progress.wait();
        picker.syncPreview(editor, true);
        result = picker.previewResult() orelse return error.NoPreview;
    }
    return result;
}

fn selectOnly(picker: *FilePicker, path: []const u8) !void {
    picker.candidates.clearRetainingCapacity();
    picker.results.clearRetainingCapacity();
    try picker.candidates.append(picker.gpa, .{ .path = path, .label = path, .score = 0 });
    try picker.filter("");
}

test "file preview split geometry matches drawn panes at resize thresholds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"a.txt"});
    defer picker.deinit();
    try picker.filter("");

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    for ([_]struct { w: u16, h: u16, split: bool }{
        .{ .w = 64, .h = 4, .split = false },
        .{ .w = 64, .h = 5, .split = true },
        .{ .w = 73, .h = 9, .split = false },
        .{ .w = 74, .h = 8, .split = false },
        .{ .w = 74, .h = 9, .split = true },
    }) |size| {
        _ = frame.reset(.retain_capacity);
        var screen = try vaxis.Screen.init(gpa, .{ .cols = size.w, .rows = size.h, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(gpa);
        try std.testing.expectEqual(size.split, Renderer.filePreviewVisible(size.w, size.h));
        try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
        // Count only dividers inside the list row, not the popup borders.
        const row = screenRow(&screen, if (size.h < 7) 2 else 3);
        try expectRowContains(row, "a.txt");
        var separators: usize = 0;
        for (row[6 .. row.len - 6]) |cell| {
            if (std.mem.eql(u8, cell.char.grapheme, "│")) separators += 1;
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(size.split)), separators);
    }
}

test "file preview renders highlighted standalone document with persistent gpa" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const answer = 42;\n// note\n" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"a.zig"});
    defer picker.deinit();
    var progress: PreviewNotify = .{};
    picker.notify = progress.notify();
    try picker.filter("");
    const result = try waitSyntax(&progress, &picker, &editor);
    try std.testing.expect(result == .document);
    try std.testing.expect(result.document.syntax != null);

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    const first = screenRow(&screen, 4);
    try std.testing.expectEqualStrings("1", first[37].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.line_number), first[37].style);
    try std.testing.expectEqualStrings("c", first[39].char.grapheme);
    try std.testing.expectEqual([3]u8{ 0xbb, 0x9a, 0xf7 }, first[39].style.fg.rgb);
    const second = screenRow(&screen, 5);
    try std.testing.expectEqualStrings("2", second[37].char.grapheme);
    try std.testing.expectEqualStrings("/", second[39].char.grapheme);
    try std.testing.expect(second[39].style.italic);

    frame.deinit();
    var second_frame = std.heap.ArenaAllocator.init(gpa);
    defer second_frame.deinit();
    try renderer.drawFilePicker(second_frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try std.testing.expectEqualStrings("c", first[39].char.grapheme);
    try std.testing.expectEqual([3]u8{ 0xbb, 0x9a, 0xf7 }, first[39].style.fg.rgb);
    try std.testing.expect(second[39].style.italic);

    // Replacing the preview with the same bytes under another language must
    // not reuse the previous document's spans.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "const answer = 42;\n// note\n" });
    try selectOnly(&picker, "b.md");
    const replacement = try waitSyntax(&progress, &picker, &editor);
    try std.testing.expect(replacement == .document);
    try std.testing.expect(replacement.document.syntax != null);
    try renderer.drawFilePicker(second_frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try std.testing.expectEqualStrings("c", first[39].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.text), first[39].style);
    try std.testing.expectEqualStrings("/", second[39].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.text), second[39].style);
}

test "file preview wraps and clips long standalone content inside its pane" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const extra_lines: [30]u8 = @splat('\n');
    const text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789\n" ++ extra_lines;
    try tmp.dir.writeFile(io, .{ .sub_path = "long.txt", .data = text });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"long.txt"});
    defer picker.deinit();
    var progress: PreviewNotify = .{};
    picker.notify = progress.notify();
    try picker.filter("");
    const result = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(result == .document);

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);

    const first = screenRow(&screen, 4);
    try std.testing.expectEqualStrings("A", first[39].char.grapheme);
    try std.testing.expectEqualStrings("i", first[73].char.grapheme);
    const wrapped = screenRow(&screen, 5);
    try std.testing.expectEqualStrings("↪", wrapped[37].char.grapheme);
    try std.testing.expectEqualStrings("j", wrapped[43].char.grapheme);
    for (4..19) |row| {
        const cells = screenRow(&screen, row);
        try std.testing.expectEqualStrings("│", cells[34].char.grapheme);
        try std.testing.expectEqualStrings("│", cells[74].char.grapheme);
    }
    try expectRowContains(screenRow(&screen, 19), "Enter open");
}

test "file preview shows loading, binary, failure and clears stale cells when empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "hello preview" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin.dat", .data = "a\x00b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.dat", .data = "\xff" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"text.txt"});
    defer picker.deinit();
    var progress: PreviewNotify = .{};
    picker.notify = progress.notify();
    try picker.filter("");

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);

    picker.syncPreview(&editor, true);
    try std.testing.expect(picker.previewResult() != null);
    try std.testing.expect(picker.previewResult().? == .pending);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "Loading preview...");
    try std.testing.expectEqual(renderer.styles.role(.status_line), screenRow(&screen, 4)[35].style);

    const loaded = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(loaded == .document);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "hello preview");

    try selectOnly(&picker, "bin.dat");
    const binary = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(binary == .binary);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "Binary data: NUL in first 64 KiB");
    try std.testing.expect(!screenHas(&screen, "hello preview"));
    for (5..19) |row| {
        const cells = screenRow(&screen, row);
        for (35..74) |col| try std.testing.expectEqualStrings(" ", cells[col].char.grapheme);
    }

    try selectOnly(&picker, "bad.dat");
    const invalid = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(invalid == .invalid_utf8);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "Invalid UTF-8 in first 64 KiB");
    try std.testing.expect(!screenHas(&screen, "Binary data"));

    try selectOnly(&picker, "missing.txt");
    const missing = try settlePreview(&progress, &picker, &editor);
    try std.testing.expectEqual(error.FileNotFound, missing.unavailable);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "Preview failed: FileNotFound");
    try std.testing.expectEqual(renderer.styles.role(.error_message), screenRow(&screen, 4)[35].style);

    try picker.filter("zzz");
    picker.syncPreview(&editor, true);
    try std.testing.expect(picker.previewResult() == null);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "No matching files");
    try std.testing.expect(!screenHas(&screen, "Preview failed"));
    try std.testing.expect(!screenHas(&screen, "Invalid UTF-8"));
}

test "file preview reports failed syntax parsing beside truncation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big: [64 * 1024 + 10]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.zig", .data = &big });
    try tmp.dir.createDir(io, ".git", .default_dir);
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var progress: PreviewNotify = .{};
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var picker = try FilePicker.init(gpa, io, tmp.dir);
    defer picker.deinit();
    try picker.candidates.append(picker.gpa, .{ .path = "big.zig", .label = "big.zig", .score = 0 });
    // Fail only grammar compilation. Configure it before submitting work
    // rather than racing the 150 ms timer with a shared allocator.
    picker.preview = @as(fie.preview.Preview, undefined);
    picker.preview.?.start(gpa, io, tmp.dir, progress.notify()) catch |err| {
        picker.preview = null;
        return err;
    };
    picker.preview.?.highlighter.languages.gpa = failing.allocator();
    try picker.filter("");
    const loaded = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(loaded == .document);
    try std.testing.expect(loaded.document.truncated);

    while (picker.previewResult().?.document.syntax_error == null) {
        try progress.wait();
        picker.syncPreview(&editor, true);
    }
    const failed = picker.previewResult().?;
    try std.testing.expect(failed == .document);
    try std.testing.expect(failed.document.syntax == null);
    try std.testing.expectEqual(error.OutOfMemory, failed.document.syntax_error.?);

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 17), "Truncated at 64 KiB");
    try expectRowContains(screenRow(&screen, 18), "Syntax failed: OutOfMemory");
    try std.testing.expectEqual(renderer.styles.role(.status_line), screenRow(&screen, 17)[36].style);
    try std.testing.expectEqual(renderer.styles.role(.error_message), screenRow(&screen, 18)[36].style);
    try expectRowContains(screenRow(&screen, 19), "Enter open");

    var tiny = try vaxis.Screen.init(gpa, .{ .cols = 64, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    defer tiny.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&tiny), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&tiny, 3), "Truncated at 64 KiB");
    try expectRowContains(screenRow(&tiny, 4), "Syntax failed: OutOfMemory");
}

test "file preview shows open buffer edits and preserves view state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "saved\nsecond\n" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const note = try editor.open("note.txt");
    const note_id = editor.bufferId(note);
    const view = editor.view(note);
    try view.buffer.edit(view.selections, .insert("draft "));
    try std.testing.expect(view.buffer.document.dirty);
    const selection = view.selectionSet().items.items[0];
    const scratch = try editor.scratch();

    var picker = try testFilePicker(&editor, &.{"note.txt"});
    defer picker.deinit();
    var progress: PreviewNotify = .{};
    picker.notify = progress.notify();
    try picker.filter("");
    const result = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(result == .buffer);
    try std.testing.expectEqual(note_id, result.buffer);

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "draft saved");
    try std.testing.expectEqual(scratch, editor.focused.?);
    try std.testing.expectEqual(note, editor.previous.?);
    try std.testing.expectEqual(selection, view.selectionSet().items.items[0]);
}

test "file preview indicates truncation outside the body even at the smallest split" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big: [64 * 1024 + 10]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = &big });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"big.txt"});
    defer picker.deinit();
    var progress: PreviewNotify = .{};
    picker.notify = progress.notify();
    try picker.filter("");
    const result = try settlePreview(&progress, &picker, &editor);
    try std.testing.expect(result == .document);
    try std.testing.expect(result.document.truncated);

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 18), "Truncated at 64 KiB");
    try std.testing.expectEqual(renderer.styles.role(.status_line), screenRow(&screen, 18)[36].style);
    try expectRowContains(screenRow(&screen, 19), "Enter open");

    var small = try vaxis.Screen.init(gpa, .{ .cols = 74, .rows = 9, .x_pixel = 0, .y_pixel = 0 });
    defer small.deinit(gpa);
    picker.syncPreview(&editor, true);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&small), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&small, 5), "Truncated at 64 KiB");
    try std.testing.expectEqual(renderer.styles.role(.status_line), screenRow(&small, 5)[35].style);
    try std.testing.expectEqualStrings("│", screenRow(&small, 5)[69].char.grapheme);

    var tiny = try vaxis.Screen.init(gpa, .{ .cols = 64, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    defer tiny.deinit(gpa);
    picker.syncPreview(&editor, true);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&tiny), &editor, &picker, &prompt);
    try std.testing.expect(Renderer.filePreviewVisible(64, 5));
    try expectRowContains(screenRow(&tiny, 4), "Truncated at 64 KiB");
    try std.testing.expectEqual(renderer.styles.role(.status_line), screenRow(&tiny, 4)[30].style);
}

test "file preview hides the pane and reflows at narrow sizes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "preview body" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    var picker = try testFilePicker(&editor, &.{"a.txt"});
    defer picker.deinit();
    var progress: PreviewNotify = .{};
    picker.notify = progress.notify();
    try picker.filter("");
    _ = try settlePreview(&progress, &picker, &editor);

    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try expectRowContains(screenRow(&screen, 4), "preview body");

    picker.syncPreview(&editor, false);
    try std.testing.expect(picker.previewResult() == null);
    var narrow = try vaxis.Screen.init(gpa, .{ .cols = 50, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    defer narrow.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&narrow), &editor, &picker, &prompt);
    try std.testing.expectEqualStrings("›", screenRow(&narrow, 3)[4].char.grapheme);
    try expectRowContains(screenRow(&narrow, 3)[5..], "a.txt");
    try std.testing.expect(!screenHas(&narrow, "preview body"));
    for (3..8) |row| {
        const cells = screenRow(&narrow, row);
        for (4..46) |col| try std.testing.expect(!std.mem.eql(u8, cells[col].char.grapheme, "│"));
    }
}

test "picker previews unsaved text near the hidden cursor, without moving the view or its anchor" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const hidden = try editor.open("日 editor.zig");
    const view = editor.view(hidden);
    try view.pasteText("\n\n\n\n\n\n\n\n\n\n\n\nconst saved = 42;");
    const original = view.selectionSet().items.items[0];
    var vp = try Viewport.init(view.buffer, 52, 12);
    defer vp.deinit();
    view.buffer.setAnchor(vp.anchor, 3);
    const current = try editor.scratch();
    var picker = try Picker.init(&editor);
    defer picker.deinit();
    var prompt: Prompt = .{ .prefix = '>' };
    defer prompt.deinit(gpa);
    try prompt.insert(gpa, "EDZ");
    try picker.filter(prompt.text.items);

    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 100, .rows = 16, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    @memset(screen.buf, .{ .char = .{ .grapheme = "#", .width = 1 } });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    try renderer.drawPicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
    try std.testing.expectEqualStrings("#", screen.buf[0].char.grapheme);
    for (screenRow(&screen, screen.height - 2)) |cell| try std.testing.expectEqualStrings("#", cell.char.grapheme);
    var preview = false;
    var marked = false;
    var dirty = false;
    for (0..screen.height) |y| {
        const cells = screenRow(&screen, y);
        for (cells, 0..) |cell, x| {
            if (x > 50 and x + 1 < cells.len and std.mem.eql(u8, cell.char.grapheme, "4") and std.mem.eql(u8, cells[x + 1].char.grapheme, "2")) preview = true;
            if (x < 40 and std.mem.eql(u8, cell.char.grapheme, "e") and cell.style.bold and cell.style.bg != .default) marked = true;
            if (x < 40 and std.mem.eql(u8, cell.char.grapheme, "+")) dirty = true;
        }
    }
    try std.testing.expect(preview and marked and dirty);
    try std.testing.expectEqual(current, editor.focused.?);
    try std.testing.expectEqual(hidden, editor.previous.?);
    try std.testing.expectEqual(original, view.selectionSet().items.items[0]);
    try std.testing.expectEqual(3, view.buffer.anchor(vp.anchor));
    try std.testing.expectEqual(52, vp.width);
}

test "narrow buffer picker hides the preview, clips wide names and clears stale results" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("a very long directory/測試.txt");
    var picker = try Picker.init(&editor);
    defer picker.deinit();
    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .mono);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    for (0..21) |size| {
        var screen = try vaxis.Screen.init(gpa, .{ .cols = @intCast(size), .rows = @intCast(@min(5, size)), .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(gpa);
        try renderer.drawPicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
        if (size >= 2) try std.testing.expectEqualStrings("›", screenRow(&screen, 1)[0].char.grapheme);
        if (size == 20) {
            const row = screenRow(&screen, 1);
            try std.testing.expectEqualStrings("t", row[19].char.grapheme);
            try picker.filter("zzz");
            try renderer.drawPicker(frame.allocator(), testWindow(&screen), &editor, &picker, &prompt);
            try std.testing.expectEqualStrings("N", row[0].char.grapheme);
            try std.testing.expect(!row[0].style.reverse);
            try std.testing.expectEqualStrings(" ", row[19].char.grapheme);
        }
    }
}

test "buffer name and status escape unusual paths" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const raw = "dir/a\\b\xff\nλ.zig";
    const id = try editor.open(raw);
    const view = editor.view(id);
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const name = try Renderer.bufferName(frame.allocator(), &editor, id);
    try std.testing.expectEqualStrings("dir/a\\\\b\\xff\\x0aλ.zig", name);
    try std.testing.expectEqualStrings(raw, view.buffer.location.?.path);

    var vp = try Viewport.init(view.buffer, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 60, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), view, &vp, name, null, .{});
    try expectRowContains(screenRow(&screen, vp.height), "dir/a\\\\b\\xff\\x0a");
}

test "both pickers show escaped unusual names" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var editor = fie.editor.Editor.init(gpa, std.testing.io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    _ = try editor.open("a\\b");
    _ = try editor.open("a\nb");
    _ = try editor.open("a\xffb");
    const prompt: Prompt = .{ .prefix = '>' };
    var renderer = Renderer.init(&fie.theme.night, .mono);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();

    var buffer_picker = try Picker.init(&editor);
    defer buffer_picker.deinit();
    var buffer_screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer buffer_screen.deinit(gpa);
    try renderer.drawPicker(frame.allocator(), testWindow(&buffer_screen), &editor, &buffer_picker, &prompt);
    try std.testing.expect(screenHas(&buffer_screen, "a\\\\b"));
    try std.testing.expect(screenHas(&buffer_screen, "a\\x0ab"));
    try std.testing.expect(screenHas(&buffer_screen, "a\\xffb"));

    var file_picker = try testFilePicker(&editor, &.{ "a\\b", "a\nb", "a\xffb" });
    defer file_picker.deinit();
    try file_picker.filter("");
    var file_screen = try vaxis.Screen.init(gpa, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer file_screen.deinit(gpa);
    try renderer.drawFilePicker(frame.allocator(), testWindow(&file_screen), &editor, &file_picker, &prompt);
    try std.testing.expect(screenHas(&file_screen, "a\\\\b"));
    try std.testing.expect(screenHas(&file_screen, "a\\x0ab"));
    try std.testing.expect(screenHas(&file_screen, "a\\xffb"));
}

test "a nested document region matches full-screen text at the same width without touching its surroundings" {
    const gpa = std.testing.allocator;
    var languages = fie.language.Languages.init(gpa);
    defer languages.deinit();
    var buf = try fie.buffer.Buffer.init(gpa, "const s = \"日abc\";\n// hi\n", try languages.grammarFor("a.zig"));
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .{ .anchor = 10, .head = 14 }, &fie.keymap.default, &regs, &state);
    defer view.deinit();
    try state.remember(&buf.document, .{ .start = 14, .end = 17 }, .forward);
    view.show_matches = true;
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);

    var full = try vaxis.Screen.init(gpa, .{ .cols = 16, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    defer full.deinit(gpa);
    renderer.area(&full).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&full), &view, &vp, "a.zig", null, .{});

    var screen = try vaxis.Screen.init(gpa, .{ .cols = 29, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    @memset(screen.buf, .{ .char = .{ .grapheme = "#", .width = 1 }, .style = .{ .reverse = true } });
    const outer = testWindow(&screen).child(.{ .x_off = 3, .y_off = 2, .width = 21, .height = 7 });
    // Right and bottom clamp at the parent edge, not the screen edge.
    const inner = outer.child(.{ .x_off = 5, .y_off = 1, .width = 30, .height = 12 });
    try renderer.drawDocument(frame.allocator(), inner, .fromView(&view, .{}), 0);
    for (0..screen.height) |y| {
        for (screenRow(&screen, y), 0..) |cell, x| {
            if (x < 8 or x >= 24 or y < 3 or y >= 9) {
                try std.testing.expectEqualStrings("#", cell.char.grapheme);
                try std.testing.expect(cell.style.reverse);
                continue;
            }
            const expected = screenRow(&full, y - 3)[x - 8];
            try std.testing.expectEqualStrings(expected.char.grapheme, cell.char.grapheme);
            try std.testing.expectEqual(expected.char.width, cell.char.width);
            try std.testing.expectEqual(expected.style, cell.style);
        }
    }
    // The wide character doesn't fit after the opening quote, so the
    // second row starts with an indented two-column cursor and a search hit.
    const second = screenRow(&screen, 4)[8..24];
    try std.testing.expectEqualStrings("↪", second[2].char.grapheme);
    try std.testing.expectEqualStrings("日", second[8].char.grapheme);
    try std.testing.expectEqual(2, second[8].char.width);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, second[8].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, second[10].style.bg);
    try std.testing.expectEqualStrings(" ", screenRow(&screen, 8)[8].char.grapheme);
}

test "standalone document wraps inside its window without cursor or focused line" {
    const gpa = std.testing.allocator;
    var doc = try fie.document.Document.init("a\t日b\nnext\noutside", gpa);
    defer doc.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 14, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    @memset(screen.buf, .{ .char = .{ .grapheme = "#", .width = 1 } });
    const window = testWindow(&screen).child(.{ .x_off = 2, .y_off = 1, .width = 10, .height = 3 });
    try renderer.drawDocument(frame.allocator(), window, .fromDocument(&doc), 0);

    // Six text columns fit the tab and wide glyph, but not the final b.
    const first = screenRow(&screen, 1)[2..12];
    try std.testing.expectEqualStrings("a", first[4].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.text), first[4].style);
    try std.testing.expectEqual(renderer.styles.role(.line_number), first[2].style);
    try std.testing.expectEqualStrings("日", first[8].char.grapheme);
    try std.testing.expectEqualStrings("↪", screenRow(&screen, 2)[4].char.grapheme);
    try std.testing.expectEqualStrings("b", screenRow(&screen, 2)[9].char.grapheme);
    try std.testing.expectEqualStrings("2", screenRow(&screen, 3)[4].char.grapheme);
    try std.testing.expectEqualStrings("n", screenRow(&screen, 3)[6].char.grapheme);
    for (0..screen.height) |y| {
        for (screenRow(&screen, y), 0..) |cell, x| {
            if (x < 2 or x >= 12 or y == 0 or y == 4)
                try std.testing.expectEqualStrings("#", cell.char.grapheme);
        }
    }
}

test "clipped regions reflow at their visible width, keep independent anchors and skip empty windows" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "abc日XYZ\nlast", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 12, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    @memset(screen.buf, .{ .char = .{ .grapheme = "#", .width = 1 } });
    const parent = testWindow(&screen).child(.{ .x_off = 2, .y_off = 2, .width = 8, .height = 3 });
    const display = Display.fromView(&view, .{});
    const left = parent.child(.{ .x_off = -2, .y_off = -1, .width = 6, .height = 3 });
    try renderer.drawDocument(frame.allocator(), left, display, 0);
    const right = parent.child(.{ .x_off = 4, .width = 4, .height = 2 });
    try renderer.drawDocument(frame.allocator(), right, display, 10);
    for ([_]vaxis.Window{
        parent.child(.{ .width = 0 }),
        parent.child(.{ .height = 0 }),
        parent.child(.{ .x_off = -5, .width = 4 }),
        parent.child(.{ .y_off = 4 }),
    }) |empty| try renderer.drawDocument(frame.allocator(), empty, display, 0);

    // Both four-column windows hide the gutter. The first wraps before
    // 日, while the other starts at the line containing byte 10.
    const first = screenRow(&screen, 2);
    try std.testing.expectEqualStrings("a", first[2].char.grapheme);
    try std.testing.expectEqualStrings(" ", first[5].char.grapheme);
    try std.testing.expectEqualStrings("日", screenRow(&screen, 3)[4].char.grapheme);
    try std.testing.expectEqualStrings("l", first[6].char.grapheme);
    try std.testing.expectEqualStrings("t", first[9].char.grapheme);
    for (0..screen.height) |y| {
        for (screenRow(&screen, y), 0..) |cell, x| {
            if (x < 2 or x >= 10 or y < 2 or y >= 4)
                try std.testing.expectEqualStrings("#", cell.char.grapheme);
        }
    }
}

test "Zig syntax survives selection, soft wrap, clipping, edits and history" {
    const gpa = std.testing.allocator;
    var languages = fie.language.Languages.init(gpa);
    defer languages.deinit();
    var buf = try fie.buffer.Buffer.init(gpa, "const s = \"abcdefghijk\";\n// example\n", try languages.grammarFor("a.zig"));
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .{ .anchor = 8, .head = 14 }, &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 16, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a.zig", null, .{});
    const first = screenRow(&screen, 0)[4..];
    const second = screenRow(&screen, 1)[4..];
    const keyword = [3]u8{ 0xbb, 0x9a, 0xf7 };
    const green = [3]u8{ 0x9e, 0xce, 0x6a };
    try std.testing.expectEqual(keyword, first[0].style.fg.rgb);
    try std.testing.expect(first[0].style.bg == .default);
    // The selected string spans two rows. Its 'c' has the block cursor.
    for ([_]Cell{ first[11], second[4] }) |cell| {
        try std.testing.expectEqual(green, cell.style.fg.rgb);
        try std.testing.expectEqual([3]u8{ 0x33, 0x46, 0x7c }, cell.style.bg.rgb);
        try std.testing.expect(cell.style.ul_style == .single);
    }
    try std.testing.expectEqual([3]u8{ 0xc0, 0xca, 0xf5 }, second[5].style.bg.rgb);
    try std.testing.expect(second[6].style.bg == .default);
    try std.testing.expectEqual(green, second[6].style.fg.rgb);
    for (screenRow(&screen, 3)) |cell| try std.testing.expect(cell.style.bg == .default and !cell.style.reverse);
    var prompt: Prompt = .{ .prefix = ':' };
    defer prompt.deinit(gpa);
    try prompt.insert(gpa, "w日q");
    prompt.cursor = 1;
    renderer.drawBottom(&screen, null, &prompt);
    const bottom = screenRow(&screen, 4);
    try std.testing.expectEqualStrings("日", bottom[2].char.grapheme);
    try std.testing.expectEqual(2, bottom[2].char.width);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, bottom[2].style.bg);
    try std.testing.expectEqualStrings("q", bottom[4].char.grapheme);
    try std.testing.expectEqualStrings("N", screenRow(&screen, 3)[0].char.grapheme);
    try std.testing.expectEqual(green, second[6].style.fg.rgb);
    renderer.drawBottom(&screen, null, null);
    try std.testing.expectEqualStrings(" ", bottom[0].char.grapheme);
    // A notice too long to fit beside the prompt is dropped, not replaced
    // by another message's short form.
    renderer.drawBottom(&screen, .{ .notice = "Ignored pasted text that is not valid UTF-8." }, &prompt);
    try std.testing.expectEqualStrings("q", bottom[4].char.grapheme);
    for (bottom[6..]) |cell| try std.testing.expectEqualStrings(" ", cell.char.grapheme);

    buf.setAnchor(vp.anchor, 14);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a.zig", null, .{});
    try std.testing.expectEqualStrings("b", first[4].char.grapheme);
    try std.testing.expectEqual(green, first[4].style.fg.rgb);
    try std.testing.expect(screenRow(&screen, 2)[4].style.italic);

    buf.setAnchor(vp.anchor, 0);
    const agent = try buf.addSelectionSet(.point(0));
    try buf.edit(agent, .insert("//"));
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a.zig", null, .{});
    try std.testing.expect(first[2].style.italic);
    try buf.undo();
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a.zig", null, .{});
    try std.testing.expectEqual(keyword, first[0].style.fg.rgb);
    try std.testing.expect(!first[0].style.italic);
    try buf.redo();
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a.zig", null, .{});
    try std.testing.expect(first[2].style.italic);
}

test "reused viewport highlights follow a save-as language change" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const s = \"abc\";\n" });
    var editor = fie.editor.Editor.init(gpa, io, tmp.dir, &fie.keymap.default);
    defer editor.deinit();
    const id = try editor.open("a.zig");
    const view = editor.view(id);
    var vp = try Viewport.init(view.buffer, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), view, &vp, "a.zig", null, .{});
    const cell = &screenRow(&screen, 0)[5]; // 'o' in const, clear of the cursor
    try std.testing.expectEqual([3]u8{ 0xbb, 0x9a, 0xf7 }, cell.style.fg.rgb);
    const version = view.buffer.document.version;
    try editor.saveAs(id, "note.md");
    try std.testing.expectEqual(version, view.buffer.document.version);
    try renderer.draw(frame.allocator(), testWindow(&screen), view, &vp, "note.md", null, .{});
    try std.testing.expectEqual(renderer.styles.role(.text).fg, cell.style.fg);
}

test "plain text, empty space, gutter and status share the chosen background" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "const", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    inline for (.{ false, true }) |solid| {
        const source = comptime fie.theme.tokyoNight(solid);
        var renderer = Renderer.init(&source, .rgb);
        renderer.area(&screen).fit(&vp);
        try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "notes", null, .{});
        const expected: vaxis.Color = if (solid) .{ .rgb = .{ 0x1a, 0x1b, 0x26 } } else .default;
        for (screen.buf, 0..) |cell, i| {
            if (i != 4) try std.testing.expectEqual(expected, cell.style.bg);
        }
        try std.testing.expectEqual([3]u8{ 0xc0, 0xca, 0xf5 }, screenRow(&screen, 0)[5].style.fg.rgb);
        try std.testing.expectEqual([3]u8{ 0x7a, 0xa2, 0xf7 }, screenRow(&screen, 2)[0].style.fg.rgb);
    }
}

test "search paints overlapping matches crossing both viewport edges without covering selections" {
    const gpa = std.testing.allocator;
    // With eight text columns row two is [8,12). 'aba' starts at
    // 6, 8 and 10, so both outside edges overlap the visible row.
    var buf = try fie.buffer.Buffer.init(gpa, "xxxxxxabababa!", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .{ .anchor = 6, .head = 9 }, &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 12, .rows = 3, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.area(&screen).fit(&vp);
    buf.setAnchor(vp.anchor, 8);
    try view.handle(.char('*'), .{});
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    const row = screenRow(&screen, 0)[8..];
    try std.testing.expectEqual(renderer.styles.role(.selection).bg, row[0].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, row[2].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, row[3].style.bg);
    try view.handle(.char('g'), .{});
    try view.handle(.char('g'), .{});
    // A longer pattern starts outside the screen and includes the first
    // two visible characters, with no complete occurrence on screen.
    try state.remember(&buf.document, .{ .start = 5, .end = 10 }, .forward);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, row[0].style.bg);
    try std.testing.expectEqual(renderer.styles.role(.search_match).bg, row[1].style.bg);
    try std.testing.expect(row[2].style.bg == .default);
    try view.handle(.{ .code = .escape }, .{});
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expect(row[0].style.bg == .default);
    try view.handle(.char('n'), .{});
    try std.testing.expect(view.show_matches);
}

test "hybrid gutter counts document lines in insert mode, even on a continuation" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "one\ntwo\nabcdefghijk\nlast", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(18), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    try view.handle(.char('i'), .{});
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 12, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    for ([_][]const u8{ "2", "1", "3", "↪", "1" }, 0..) |number, row| {
        try std.testing.expectEqualStrings(number, screenRow(&screen, row)[2].char.grapheme);
    }
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&screen, 3)[10].style.bg);
    try std.testing.expectEqualStrings("k", screenRow(&screen, 3)[10].char.grapheme);
    try std.testing.expect(screenRow(&screen, 2)[4].style.ul_style == .single);
    try std.testing.expect(screenRow(&screen, 3)[11].style.ul_style == .single);
    try std.testing.expect(screenRow(&screen, 4)[4].style.ul_style == .off);

    renderer.numbers = .absolute;
    renderer.styles.ui.getPtr(.focused_line).ul_style = .off;
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("4", screenRow(&screen, 4)[2].char.grapheme);
    try std.testing.expect(screenRow(&screen, 2)[4].style.ul_style == .off);
    renderer.numbers = .relative;
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("0", screenRow(&screen, 2)[2].char.grapheme);
    renderer.numbers = .none;
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("o", screenRow(&screen, 0)[0].char.grapheme);
}

test "wide and tab cursors, marks, selection styling and control bytes" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "\t日e\u{301}\x1b\nx", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    try buf.addSelection(view.selections, .point(1));
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 40, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "\x1b[2J", null, .{});
    const cells = screenRow(&screen, 0)[4..];
    for (cells[0..4]) |cell| try std.testing.expect(cell.style.bg != .default);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, cells[4].style.bg);
    try std.testing.expectEqual(2, cells[4].char.width);
    try std.testing.expectEqualStrings("e\u{301}", cells[6].char.grapheme);
    try std.testing.expectEqualStrings("?", cells[7].char.grapheme);
    try std.testing.expect(cells[7].style.ul_style == .off);
    try std.testing.expectEqualStrings("?", screenRow(&screen, 2)[7].char.grapheme);
    try view.handle(.char('v'), .{});
    try view.handle(.char('l'), .{});
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "file", null, .{});
    try std.testing.expect(cells[4].style.bg != .default);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, cells[6].style.bg);
    try std.testing.expect(cells[6].style.ul_style == .off);
}

test "leading combining marks join the following character and show the cursor" {
    const gpa = std.testing.allocator;
    // Two leading marks before 'a' and a wide character; 'b' wraps.
    var buf = try fie.buffer.Buffer.init(gpa, "\u{0301}\u{0302}a日b\nx", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 3, .rows = 5, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.numbers = .none;
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});

    const first = screenRow(&screen, 0);
    try std.testing.expectEqualStrings("a\u{0301}\u{0302}", first[0].char.grapheme);
    try std.testing.expectEqual(1, first[0].char.width);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, first[0].style.bg);
    try std.testing.expectEqualStrings("日", first[1].char.grapheme);
    try std.testing.expectEqual(2, first[1].char.width);
    try std.testing.expectEqualStrings("b", screenRow(&screen, 1)[1].char.grapheme);
    try std.testing.expectEqualStrings("x", screenRow(&screen, 2)[0].char.grapheme);

    // The second leading mark shares the base cell and keeps the cursor.
    try view.handle(.char('l'), .{});
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings("a\u{0301}\u{0302}", first[0].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, first[0].style.bg);
}

test "combining-only line renders its marks and keeps the cursor visible" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "\u{0301}\u{0302}\nnext", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(0), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .cols = 4, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    renderer.numbers = .none;
    renderer.area(&screen).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});

    const first = screenRow(&screen, 0);
    try std.testing.expectEqualStrings(" \u{0301}\u{0302}", first[0].char.grapheme);
    try std.testing.expectEqual(1, first[0].char.width);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, first[0].style.bg);
    for ([_]u8{ 'n', 'e', 'x', 't' }, 0..) |expected, column| {
        const cell = screenRow(&screen, 1)[column];
        try std.testing.expectEqual(@as(usize, 1), cell.char.grapheme.len);
        try std.testing.expectEqual(expected, cell.char.grapheme[0]);
        try std.testing.expect(!std.meta.eql(cell.style.bg, renderer.styles.role(.cursor).bg));
    }

    // A later mark and the line break share the row's only cell.
    try view.handle(.char('l'), .{});
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings(" \u{0301}\u{0302}", first[0].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, first[0].style.bg);
    try view.handle(.char('l'), .{});
    try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "a", null, .{});
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, first[0].style.bg);

    // Even at the narrowest text width the zero-width row has a cell.
    try view.handle(.char('h'), .{});
    try view.handle(.char('h'), .{});
    var narrow = try vaxis.Screen.init(gpa, .{ .cols = 1, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer narrow.deinit(gpa);
    renderer.area(&narrow).fit(&vp);
    try renderer.draw(frame.allocator(), testWindow(&narrow), &view, &vp, "a", null, .{});
    try std.testing.expectEqualStrings(" \u{0301}\u{0302}", screenRow(&narrow, 0)[0].char.grapheme);
    try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&narrow, 0)[0].style.bg);
    try std.testing.expectEqualStrings("n", screenRow(&narrow, 1)[0].char.grapheme);
}

test "small screens prioritize a text row and the active prompt over status" {
    const gpa = std.testing.allocator;
    var buf = try fie.buffer.Buffer.init(gpa, "ab\n", null);
    defer buf.deinit();
    var regs = fie.register.Registers.init(gpa);
    defer regs.deinit();
    var state: fie.search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buf, .point(2), &fie.keymap.default, &regs, &state);
    defer view.deinit();
    var vp = try Viewport.init(&buf, 0, 0);
    defer vp.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var renderer = Renderer.init(&fie.theme.night, .rgb);
    for (0..5) |size| {
        var screen = try vaxis.Screen.init(gpa, .{ .cols = @intCast(size), .rows = @intCast(size), .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(gpa);
        renderer.area(&screen).fit(&vp);
        vp.revealCursor(&view);
        try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "file", null, .{});
        try std.testing.expectEqual(size, vp.width);
        if (size >= 3) try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&screen, 0)[2].style.bg);
        var prompt: Prompt = .{ .prefix = ':' };
        defer prompt.deinit(gpa);
        try prompt.insert(gpa, "long日q");
        try renderer.draw(frame.allocator(), testWindow(&screen), &view, &vp, "file", null, .{ .prompt = &prompt });
        if (size > 0) try std.testing.expectEqualStrings(":", screenRow(&screen, size - 1)[0].char.grapheme);
        if (size >= 2) {
            const bottom = screenRow(&screen, size - 1);
            // Neither three nor four cells can fit ':', '日', 'q' and the cursor.
            if (size >= 3) try std.testing.expectEqualStrings("q", bottom[1].char.grapheme);
            try std.testing.expectEqual(renderer.styles.role(.cursor).bg, bottom[if (size == 2) 1 else 2].style.bg);
            // At width 2, "ab" exactly fills the preceding row and the
            // document cursor is on its own continuation at column 1.
            const lf_column: usize = if (size == 2) 1 else 2;
            try std.testing.expectEqual(renderer.styles.role(.cursor).bg, screenRow(&screen, 0)[lf_column].style.bg);
        }
    }
}
