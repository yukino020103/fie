const std = @import("std");
const Key = @import("key.zig").Key;
const action = @import("action.zig");
const Action = action.Action;
const Context = action.Context;
const keymap = @import("keymap.zig");
const Binding = keymap.Binding;
const Keymap = keymap.Keymap;
const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const buffer_module = @import("buffer.zig");
const Buffer = buffer_module.Buffer;
const SelectionSetId = buffer_module.SelectionSetId;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const Motion = selection.Motion;
const Registers = @import("register.zig").Registers;
const search = @import("search.zig");

pub const Mode = enum { normal, insert, select };

/// Resolution borrows actions from the keymap, not from the originating
/// view. Count and register belong to this binding even if focus changes.
pub const Resolved = union(enum) {
    character: u21,
    binding: struct {
        actions: []const Action,
        count: ?usize,
        register: ?u21,
    },
};

/// One person's view of a buffer: a selection set in it, a mode, and the
/// keys typed so far of a binding that isn't complete. Keys go through the
/// current mode's table of `keymap` into actions.
pub const View = struct {
    /// Borrowed, as are `keymap`, `registers` and `search_state`.
    /// Each must outlive the view.
    buffer: *Buffer,
    selections: SelectionSetId,
    keymap: *const Keymap,
    /// Shared with other views.
    registers: *Registers,
    search_state: *search.Search,
    /// Hiding highlights does not discard the editor's shared pattern.
    show_matches: bool = false,
    /// Direction of a wrap during the most recent key, for status feedback.
    wrapped: ?search.Direction = null,
    mode: Mode = .normal,
    /// A count typed in normal or select mode.
    count: ?usize = null,
    /// The nested table a prefix such as `g` reached.
    prefix: ?[]const Binding = null,
    /// The register `"` chose for the next key's actions.
    register: ?u21 = null,
    /// Whether `"` waits for the register's name.
    awaiting_register: bool = false,
    /// Whether the selections took in a character with `append` that
    /// leaving insert mode gives back.
    appending: bool = false,

    /// A view whose selection set holds `initial`, in normal mode.
    pub fn init(buffer: *Buffer, initial: Selection, map: *const Keymap, registers: *Registers, search_state: *search.Search) std.mem.Allocator.Error!View {
        return .{
            .buffer = buffer,
            .selections = try buffer.addSelectionSet(initial),
            .keymap = map,
            .registers = registers,
            .search_state = search_state,
        };
    }

    /// Remove the view's selection set from its buffer.
    pub fn deinit(self: *View) void {
        self.buffer.removeSelectionSet(self.selections);
        self.* = undefined;
    }

    /// The view's selections.
    pub fn selectionSet(self: *const View) *const Selections {
        return self.buffer.selectionSet(self.selections);
    }

    /// Resolve one key without executing actions. Prefixes, counts and
    /// register names update pending input but produce no command yet.
    pub fn resolve(self: *View, key: Key) ?Resolved {
        self.wrapped = null;
        if (self.awaiting_register) {
            self.awaiting_register = false;
            switch (key.code) {
                .char => |c| if (!key.ctrl and !key.alt) {
                    self.register = c;
                    return null;
                },
                else => {},
            }
            self.clearPending();
            return null;
        }
        const bindings = self.prefix orelse self.keymap.table(self.mode);
        if (keymap.lookup(bindings, key)) |then| switch (then) {
            .table => |nested| {
                self.prefix = nested;
                return null;
            },
            .actions => |actions| {
                defer self.clearPending();
                return .{ .binding = .{ .actions = actions, .count = self.count, .register = self.register } };
            },
        };

        const was_prefixed = self.prefix != null;
        const count = self.count;
        const register = self.register;
        self.clearPending();
        if (was_prefixed or key.ctrl or key.alt) return null;
        const c = switch (key.code) {
            .char => |c| c,
            else => return null,
        };
        switch (self.mode) {
            .normal, .select => if (c >= '0' and c <= '9' and (c != '0' or count != null)) {
                self.count = (count orelse 0) *| 10 +| (c - '0');
                // A count after `"` and its register name keeps the register.
                self.register = register;
            },
            .insert => return .{ .character = c },
        }
        return null;
    }

    /// A standalone view has no editor to change focus. Editor.handle
    /// dispatches bindings for views that belong to an editor.
    pub fn handle(self: *View, key: Key, context: Context) !void {
        switch (self.resolve(key) orelse return) {
            .character => |c| try self.typeCharacter(c),
            .binding => |binding| for (binding.actions) |act| {
                try self.perform(act, binding.count, binding.register, context);
            },
        }
    }

    pub fn typeCharacter(self: *View, c: u21) !void {
        if (TextTransform.typeBracket(c)) |edit| {
            try self.buffer.edit(self.selections, edit);
            return;
        }
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(c, &bytes) catch unreachable;
        try self.buffer.edit(self.selections, .typeAtCursor(bytes[0..len]));
    }

    /// Carry out `action`. Moves by characters, lines or words and line
    /// selection multiply by `count`, as do half-page jumps. Adding cursors
    /// adds `count` of them. Searches count matches, undo and redo repeat,
    /// paste and replace repeat each value, and `await_register` keeps it for
    /// the next key; other actions ignore it. Visual motions need a text
    /// width; half-page jumps need a viewport.
    pub fn perform(self: *View, act: Action, count: ?usize, register: ?u21, context: Context) !void {
        const times = count orelse 1;
        switch (act) {
            .editor => return error.EditorUnavailable,
            .buffer_picker, .file_picker => return error.FrontendUnavailable,
            .buffer => |buffer_action| switch (buffer_action) {
                .edit => |text_transform| try self.buffer.edit(self.selections, text_transform),
                .erase => |deletion| try self.buffer.erase(self.selections, deletion),
                .undo => for (0..times) |_| {
                    if (self.buffer.history.position == 0) break;
                    try self.buffer.undo();
                },
                .redo => for (0..times) |_| {
                    if (self.buffer.history.position == self.buffer.history.entries.items.len) break;
                    try self.buffer.redo();
                },
                .add_cursor => |direction| try self.buffer.addCursors(self.selections, direction, times),
            },
            .selections => |selection_transform| self.buffer.select(self.selections, switch (selection_transform) {
                .move => |m| move: {
                    if (context.width() == 0 and (m.motion == .visual_up or m.motion == .visual_down))
                        return error.LayoutUnavailable;
                    const motion: Motion = switch (m.motion) {
                        // Every motion that takes a count takes it as `usize`.
                        inline else => |n, tag| if (@TypeOf(n) == usize)
                            @unionInit(Motion, @tagName(tag), n *| times)
                        else
                            m.motion,
                    };
                    break :move .{ .move = .{ .motion = motion, .extend = m.extend } };
                },
                .select_lines => |n| .{ .select_lines = n *| times },
                else => selection_transform,
            }, context.width()),
            .view => |view_action| switch (view_action) {
                .half_page => |direction| {
                    const viewport = context.viewport orelse return error.LayoutUnavailable;
                    try viewport.halfPage(self, direction, times);
                },
                .align_cursor => |alignment| {
                    const viewport = context.viewport orelse return error.LayoutUnavailable;
                    try viewport.alignCursor(self, alignment);
                },
                .dismiss_matches => self.show_matches = false,
                .enter_mode => |mode| self.enterMode(mode),
                .checkpoint => if (self.mode == .insert) {
                    self.buffer.endStep(self.selections);
                    self.buffer.beginStep(self.selections);
                },
                .await_register => {
                    self.awaiting_register = true;
                    self.count = count;
                },
                .append => try self.append(),
                .newline => |kind| try self.newline(kind),
            },
            .search => |request| {
                const state = self.search_state;
                if (request == .selection) {
                    const set = self.selectionSet();
                    const primary = set.items.items[set.primary];
                    try state.remember(&self.buffer.document, primary.range(), .forward);
                }
                const literal = if (state.literal) |*literal| literal else return error.NoPreviousSearch;
                const direction = if (request == .previous) state.direction.reverse() else state.direction;
                const extend = self.mode == .select and request != .selection;
                if (try self.buffer.selectMatches(self.selections, literal, direction, times, extend))
                    self.wrapped = direction;
                self.show_matches = true;
            },
            .registers => |register_action| {
                const name = register orelse Registers.default;
                switch (register_action) {
                    .yank => try self.yank(name),
                    .paste => |where| try self.paste(name, where, times),
                    .replace => try self.replace(name, times),
                }
            },
        }
    }

    /// Copy each selection's text into register `name`.
    fn yank(self: *View, name: u21) !void {
        if (name == Registers.discard) return;
        const gpa = self.registers.gpa;
        const doc = &self.buffer.document;
        const items = self.selectionSet().items.items;
        const values = try gpa.alloc([]u8, items.len);
        var made: usize = 0;
        errdefer {
            for (values[0..made]) |value| gpa.free(value);
            gpa.free(values);
        }
        for (items) |sel| {
            // Selections hold valid ranges.
            values[made] = doc.slice(sel.range(), gpa) catch |err| switch (err) {
                error.InvalidRange => unreachable,
                else => |e| return e,
            };
            made += 1;
        }
        try self.registers.put(name, values);
    }

    /// Insert register `name`'s values, each `count` times, after or before
    /// the selections, which then select them. When a value ends with a line
    /// break, they go on lines of their own: before the selections' first
    /// lines or after their last.
    fn paste(self: *View, name: u21, where: action.Paste, count: usize) !void {
        const values = self.registers.get(name);
        if (values.len == 0) return;
        const linewise = for (values) |value| {
            if (std.mem.endsWith(u8, value, "\n")) break true;
        } else false;
        // Values past the selection count are never used; don't repeat them.
        const selections = self.selectionSet().items.items.len;
        const used = values[0..@min(values.len, selections)];
        if (!self.repeatFits(used, count, selections, buffer_module.repeat_limit)) return error.DocumentTooLarge;
        const gpa = self.buffer.gpa;
        var repeated: Repeated = try .init(gpa, used, count);
        defer repeated.deinit(gpa);
        try self.buffer.edit(self.selections, .{
            .address = switch (where) {
                .after => if (linewise) .next_line else .end,
                .before => if (linewise) .line_start else .start,
            },
            .text = .{ .each = repeated.values },
            .placement = .select_inserted,
        });
    }

    /// Replace each non-empty selection's text with register `name`'s
    /// values, each `count` times, in order, as Helix does: the last value
    /// goes to every selection past the last value, and empty selections
    /// get none.
    fn replace(self: *View, name: u21, count: usize) !void {
        const values = self.registers.get(name);
        if (values.len == 0) return;
        const items = self.selectionSet().items.items;
        // Only non-empty selections take values, so only that many are used.
        var filled: usize = 0;
        for (items) |sel| filled += @intFromBool(!sel.isEmpty());
        if (filled == 0) return;
        const used = values[0..@min(values.len, filled)];
        // The edit bounds growth by every selection, empty ones included;
        // check the same bound before anything is allocated.
        if (!self.repeatFits(used, count, items.len, buffer_module.repeat_limit)) return error.DocumentTooLarge;
        const gpa = self.buffer.gpa;
        var repeated: Repeated = try .init(gpa, used, count);
        defer repeated.deinit(gpa);
        const texts = try gpa.alloc([]const u8, items.len);
        defer gpa.free(texts);
        var next: usize = 0;
        for (items, texts) |sel, *text| {
            if (sel.isEmpty()) {
                text.* = "";
                continue;
            }
            text.* = repeated.values[@min(next, repeated.values.len - 1)];
            next += 1;
        }
        try self.buffer.edit(self.selections, .{ .address = .selection, .text = .{ .each = texts } });
    }

    /// Whether giving `targets` selections the longest of `values` `count`
    /// times, plus a line break, keeps the document within `limit` bytes.
    /// A count of 1 copies nothing and is left to the edit.
    fn repeatFits(self: *const View, values: []const []const u8, count: usize, targets: usize, limit: usize) bool {
        if (count == 1) return true;
        var longest: usize = 0;
        for (values) |value| longest = @max(longest, value.len);
        const each = std.math.mul(usize, longest, count) catch return false;
        const per = std.math.add(usize, each, 1) catch return false;
        const growth = std.math.mul(usize, per, targets) catch return false;
        const length = std.math.add(usize, self.buffer.document.len(), growth) catch return false;
        return length <= limit;
    }

    /// See `action.ViewAction.append`. The line break is the view's own
    /// edit, so in insert mode it joins the session's undo step.
    fn append(self: *View) !void {
        const items = self.selectionSet().items.items;
        const last = items[items.len - 1];
        if (!last.isEmpty() and last.range().end == self.buffer.document.len()) {
            const gpa = self.buffer.gpa;
            const texts = try gpa.alloc([]const u8, items.len);
            defer gpa.free(texts);
            @memset(texts, "");
            texts[texts.len - 1] = "\n";
            // Placed by `keep`, the last selection takes in the line break.
            try self.buffer.edit(self.selections, .{ .address = .end, .text = .{ .each = texts } });
        }
        self.buffer.select(self.selections, .append, 0);
        self.appending = true;
    }

    /// Prepare each line's indent before editing, while offsets still refer
    /// to the original text. Cache each line's original indent so cursors on
    /// one line choose expansion independently and share an expanded text.
    fn newline(self: *View, kind: action.Newline) !void {
        const doc = &self.buffer.document;
        const items = self.selectionSet().items.items;
        var arena = std.heap.ArenaAllocator.init(self.buffer.gpa);
        defer arena.deinit();
        const temp = arena.allocator();
        var single: [1][]const u8 = undefined;
        const texts: [][]const u8 = if (items.len == 1) &single else try temp.alloc([]const u8, items.len);
        var scratch: [256]u8 = undefined;
        var available: []u8 = &scratch;
        var line_start: usize = std.math.maxInt(usize);
        var plain: []const u8 = "";
        var expanded: ?[]const u8 = null;
        var i = items.len;
        while (i > 0) {
            i -= 1;
            const sel = items[i];
            const at = switch (kind) {
                .split => sel.cursor(doc),
                .above => sel.range().start,
                .below => if (sel.isEmpty()) sel.head else doc.previousBoundary(sel.range().end) catch unreachable,
            };
            // The rightmost split needs the longest prefix on this line.
            if (at < line_start) {
                const line = doc.lineAt(at) catch unreachable;
                line_start = line.start;
                const limit = if (kind == .split) at else line.end;
                var end = line.start;
                while (end < limit) : (end += 1) {
                    const byte = doc.rope.byteAt(end);
                    if (byte != ' ' and byte != '\t') break;
                }
                const len = end - line.start;
                const bytes = try takeScratch(&available, temp, len + 1);
                bytes[if (kind == .split) 0 else len] = '\n';
                if (len != 0) doc.rope.copyRange(line.start, if (kind == .split) bytes[1..] else bytes[0..len]);
                plain = bytes;
                expanded = null;
            }
            if (kind != .split) {
                texts[i] = plain;
            } else if (!transform.betweenPair(doc, at)) {
                texts[i] = plain[0..@min(plain.len, at - line_start + 1)];
            } else {
                // A pair always follows the full indentation. Both new
                // lines inherit it, but only the inner one gets a unit.
                if (expanded == null) {
                    const unit: []const u8 = if (std.mem.indexOfScalar(u8, plain, '\t') != null) "\t" else "    ";
                    const bytes = try takeScratch(&available, temp, plain.len * 2 + unit.len);
                    @memcpy(bytes[0..plain.len], plain);
                    @memcpy(bytes[plain.len..][0..unit.len], unit);
                    @memcpy(bytes[plain.len + unit.len ..], plain);
                    expanded = bytes;
                }
                texts[i] = expanded.?;
            }
        }
        try self.buffer.edit(self.selections, .{
            .address = switch (kind) {
                .split => .cursor,
                .above => .line_start,
                .below => .next_line,
            },
            .text = .{ .each = texts },
            .placement = if (kind == .split) .keep else .select_last,
            .typing = if (kind == .split) .newline else .literal,
        });
    }

    /// Insert mode is one undo step: entering it opens one, leaving closes
    /// it and gives back what `append` took in.
    fn enterMode(self: *View, mode: Mode) void {
        if (self.mode == mode) return;
        if (self.mode == .insert) {
            self.buffer.endStep(self.selections);
            if (self.appending) self.buffer.select(self.selections, .unappend, 0);
            self.appending = false;
        }
        if (mode == .insert) self.buffer.beginStep(self.selections);
        self.mode = mode;
    }

    /// Paste external text literally, independently of registers and counts.
    /// As with typing, insert-mode edits join the current undo step.
    pub fn pasteText(self: *View, text: []const u8) !void {
        self.clearPending();
        if (text.len == 0) return;
        const edit: TextTransform = switch (self.mode) {
            .insert => .typeAtCursor(text),
            .normal, .select => .{
                .address = if (self.mode == .normal) .end else .selection,
                .text = .{ .one = text },
                .placement = .select_inserted,
            },
        };
        try self.buffer.edit(self.selections, edit);
        if (self.mode == .select) self.enterMode(.normal);
    }

    /// Cancel a partial binding when input focus leaves the document.
    pub fn clearPending(self: *View) void {
        self.awaiting_register = false;
        self.count = null;
        self.prefix = null;
        self.register = null;
    }
};

/// Bytes for a newline edit, from `scratch` while it lasts, else from `temp`.
fn takeScratch(scratch: *[]u8, temp: std.mem.Allocator, len: usize) std.mem.Allocator.Error![]u8 {
    if (len <= scratch.*.len) {
        const bytes = scratch.*[0..len];
        scratch.* = scratch.*[len..];
        return bytes;
    }
    return temp.alloc(u8, len);
}

/// Values each repeated `count` times; the values themselves when `count`
/// is 1.
const Repeated = struct {
    values: []const []const u8,
    bytes: []u8 = &.{},
    list: [][]const u8 = &.{},

    fn init(gpa: std.mem.Allocator, values: []const []const u8, count: usize) std.mem.Allocator.Error!Repeated {
        if (count == 1) return .{ .values = values };
        var total: usize = 0;
        for (values) |value| {
            const each = std.math.mul(usize, value.len, count) catch return error.OutOfMemory;
            total = std.math.add(usize, total, each) catch return error.OutOfMemory;
        }
        const bytes = try gpa.alloc(u8, total);
        errdefer gpa.free(bytes);
        const list = try gpa.alloc([]const u8, values.len);
        var at: usize = 0;
        for (values, list) |value, *item| {
            if (value.len == 0) {
                item.* = "";
                continue;
            }
            const start = at;
            for (0..count) |_| {
                @memcpy(bytes[at..][0..value.len], value);
                at += value.len;
            }
            item.* = bytes[start..at];
        }
        return .{ .values = list, .bytes = bytes, .list = list };
    }

    fn deinit(self: *Repeated, gpa: std.mem.Allocator) void {
        gpa.free(self.bytes);
        gpa.free(self.list);
    }
};

/// Press keys written as text: characters stand for themselves, and
/// `<esc>`, `<ret>`, `<bs>`, `<tab>`, `<left>`, `<right>`, `<up>`, `<down>`,
/// `<home>`, `<end>`, `<C-x>` and `<A-x>` for the other keys.
fn press(view: *View, keys: []const u8) !void {
    return pressWith(view, keys, .{});
}

fn pressWith(view: *View, keys: []const u8, context: Context) !void {
    var index: usize = 0;
    while (index < keys.len) {
        if (keys[index] == '<') {
            const close = std.mem.indexOfScalarPos(u8, keys, index, '>').?;
            const name = keys[index + 1 .. close];
            index = close + 1;
            const key: Key = if (std.mem.startsWith(u8, name, "C-"))
                .ctrlChar(name[2])
            else if (std.mem.startsWith(u8, name, "A-"))
                .altChar(name[2])
            else if (std.mem.eql(u8, name, "esc"))
                .{ .code = .escape }
            else if (std.mem.eql(u8, name, "ret"))
                .{ .code = .enter }
            else if (std.mem.eql(u8, name, "bs"))
                .{ .code = .backspace }
            else if (std.mem.eql(u8, name, "tab"))
                .{ .code = .tab }
            else if (std.mem.eql(u8, name, "left"))
                .{ .code = .left }
            else if (std.mem.eql(u8, name, "right"))
                .{ .code = .right }
            else if (std.mem.eql(u8, name, "up"))
                .{ .code = .up }
            else if (std.mem.eql(u8, name, "down"))
                .{ .code = .down }
            else if (std.mem.eql(u8, name, "home"))
                .{ .code = .home }
            else if (std.mem.eql(u8, name, "end"))
                .{ .code = .end }
            else
                unreachable;
            try view.handle(key, context);
        } else {
            const len = try std.unicode.utf8ByteSequenceLength(keys[index]);
            try view.handle(.char(try std.unicode.utf8Decode(keys[index .. index + len])), context);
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

fn expectSelections(view: *const View, expected: []const Selection) !void {
    try std.testing.expectEqualSlices(Selection, expected, view.selectionSet().items.items);
}

test "search selects overlapping matches in direction, counts, wraps and leaves history untouched" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ababa aba", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 3, .goal = .{ .logical = 7 } }, &keymap.default, &registers, &state);
    defer view.deinit();

    try std.testing.expectError(error.NoPreviousSearch, press(&view, "n"));
    try press(&view, "y*");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 5 }});
    try std.testing.expectEqual(null, view.wrapped);
    try press(&view, "N");
    try expectSelections(&view, &.{.{ .anchor = 3, .head = 0 }});
    try press(&view, "N");
    try expectSelections(&view, &.{.{ .anchor = 9, .head = 6 }});
    try std.testing.expectEqual(search.Direction.backward, view.wrapped.?);
    try press(&view, "2n");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 5 }});
    try std.testing.expectEqual(search.Direction.forward, view.wrapped.?);
    try press(&view, "n");
    try expectSelections(&view, &.{.{ .anchor = 6, .head = 9 }});
    try std.testing.expectEqual(null, view.wrapped);
    try expectRegister(&registers, Registers.default, &.{"aba"});
    try std.testing.expectEqual(0, buffer.document.version);
    try std.testing.expect(!buffer.document.dirty);
    try std.testing.expectEqual(0, buffer.history.entries.items.len);
}

test "one primary literal moves each selection, reorders the primary and merges duplicate destinations" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "a x b x", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();
    try buffer.addSelection(view.selections, .point(1));
    try buffer.addSelection(view.selections, .point(2));
    try press(&view, "*");
    try expectSelections(&view, &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 6, .head = 7 } });
    try std.testing.expectEqual(1, view.selectionSet().primary);
    try press(&view, "n");
    try expectSelections(&view, &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 6, .head = 7 } });
    try std.testing.expectEqual(0, view.selectionSet().primary);
    try press(&view, "d");
    try expectText(&buffer, "a  b ");
    try std.testing.expectError(error.NoMatch, press(&view, "n"));
    try press(&view, "un");
    try expectSelections(&view, &.{ .{ .anchor = 2, .head = 3 }, .{ .anchor = 6, .head = 7 } });
    try press(&view, "U");
    try std.testing.expectError(error.NoMatch, press(&view, "N"));
    try expectText(&buffer, "a  b ");
}

test "search remembers a backward direction, extends in select mode and types in insert mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "foo foo foo", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    try state.remember(&buffer.document, .{ .start = 0, .end = 3 }, .backward);
    var view = try View.init(&buffer, .point(7), &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "n");
    try expectSelections(&view, &.{.{ .anchor = 7, .head = 4 }});
    try press(&view, "N");
    try expectSelections(&view, &.{.{ .anchor = 8, .head = 11 }});
    try press(&view, "v2n");
    try expectSelections(&view, &.{.{ .anchor = 9, .head = 0 }});
    try press(&view, "<esc>ggvn");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 11 }});
    try press(&view, "<esc>i*nN<esc>");
    try expectText(&buffer, "*nNfoo foo foo");
}

test "View selects literal Unicode across LF and a rope boundary, retaining the only match" {
    const gpa = std.testing.allocator;
    var text: [1034]u8 = @splat(' ');
    @memcpy(text[1023..], "日\nx 日\nx");
    var buffer = try Buffer.init(gpa, &text, null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 1023, .head = 1028 }, &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "*");
    try expectSelections(&view, &.{.{ .anchor = 1029, .head = 1034 }});
    try press(&view, "N");
    try expectSelections(&view, &.{.{ .anchor = 1028, .head = 1023 }});
    try press(&view, "dn");
    try expectSelections(&view, &.{.{ .anchor = 1024, .head = 1029 }});
    try press(&view, "N");
    try expectSelections(&view, &.{.{ .anchor = 1024, .head = 1029 }});
}

test "View moves with counts and prefixes" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "  abcdef\nxy", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "3l");
    try expectSelections(&view, &.{.{ .anchor = 3, .head = 4 }});
    try press(&view, "gs");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 3 }});
    try press(&view, "gl");
    try expectSelections(&view, &.{.{ .anchor = 7, .head = 8 }});
    try press(&view, "gh");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    try press(&view, "<end>");
    try expectSelections(&view, &.{.{ .anchor = 7, .head = 8 }});
    try press(&view, "<home><right>");
    try expectSelections(&view, &.{.{ .anchor = 1, .head = 2 }});
    // A count stops at the end of the text; `h` multiplies too, here back
    // onto the line break.
    try press(&view, "12lh2h");
    try expectSelections(&view, &.{.{ .anchor = 8, .head = 9 }});
    // Line motions ignore a count.
    try press(&view, "5gh");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
}

test "View cancels a count or prefix on an unbound key" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdef", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // `g` then an unbound key: nothing happens, and `l` moves one.
    try press(&view, "gzl");
    try expectSelections(&view, &.{.{ .anchor = 1, .head = 2 }});
    // A count then Esc, or an unbound key: the next move is one.
    try press(&view, "3<esc>l");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 3 }});
    try press(&view, "3Ql");
    try expectSelections(&view, &.{.{ .anchor = 3, .head = 4 }});
    // `0` doesn't start a count, but continues one.
    try press(&view, "0l");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    try press(&view, "10h");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    try std.testing.expectEqual(null, view.count);
    try std.testing.expectEqual(null, view.prefix);
}

test "View extends in select mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdef", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "vll");
    try std.testing.expectEqual(Mode.select, view.mode);
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 3 }});
    try press(&view, "gl");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 6 }});
    // `v` leaves select mode; the next move collapses the selection.
    try press(&view, "vh");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    try press(&view, "vh<esc>");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectSelections(&view, &.{.{ .anchor = 5, .head = 3 }});
}

test "View deletes in normal and select mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdef", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "d");
    try expectText(&buffer, "bcdef");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    // In select mode, `d` deletes and returns to normal.
    try press(&view, "vld");
    try expectText(&buffer, "def");
    try std.testing.expectEqual(Mode.normal, view.mode);
}

test "View makes each insert session one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // `i` turns the block cursor backward; it stays on 'x'.
    try press(&view, "ihello<esc>");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectText(&buffer, "hellox");
    try expectSelections(&view, &.{.{ .anchor = 6, .head = 5 }});
    // Undo restores the selections as typing began.
    try press(&view, "u");
    try expectText(&buffer, "x");
    try expectSelections(&view, &.{.{ .anchor = 1, .head = 0 }});
    try press(&view, "U");
    try expectText(&buffer, "hellox");

    // Two sessions are two steps; a count repeats undo.
    try press(&view, "iab<esc>");
    try expectText(&buffer, "helloabx");
    try press(&view, "u");
    try expectText(&buffer, "hellox");
    try press(&view, "U2u");
    try expectText(&buffer, "x");
    // Undo with nothing left stops.
    try press(&view, "9u");
    try expectText(&buffer, "x");
    try press(&view, "9U");
    try expectText(&buffer, "helloabx");
}

test "View checkpoints an insert session with Ctrl-s" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "iab<C-s>cd<esc>");
    try expectText(&buffer, "abcdx");
    try press(&view, "u");
    try expectText(&buffer, "abx");
    try press(&view, "u");
    try expectText(&buffer, "x");
}

test "View changes a selection as one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abc", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 2 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "cxy");
    try std.testing.expectEqual(Mode.insert, view.mode);
    try expectText(&buffer, "xyc");
    try press(&view, "<esc>u");
    try expectText(&buffer, "abc");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 2 }});
}

test "View enters insert mode six ways, as in Helix" {
    const gpa = std.testing.allocator;
    const Case = struct {
        keys: []const u8,
        text: []const u8,
        /// After Esc.
        after: Selection,
        /// As typing began, which undo restores.
        began: Selection,
        /// Another user's block cursor, which starts on the 'b' of "baz".
        other: Selection,
    };
    const cases = [_]Case{
        .{ .keys = "i", .text = "  Xfoo bar\nbaz", .after = .{ .anchor = 6, .head = 3 }, .began = .{ .anchor = 5, .head = 2 }, .other = .{ .anchor = 11, .head = 12 } },
        // The selection grows over what is typed.
        .{ .keys = "a", .text = "  fooX bar\nbaz", .after = .{ .anchor = 2, .head = 6 }, .began = .{ .anchor = 2, .head = 6 }, .other = .{ .anchor = 11, .head = 12 } },
        .{ .keys = "I", .text = "  Xfoo bar\nbaz", .after = .{ .anchor = 3, .head = 4 }, .began = .{ .anchor = 2, .head = 3 }, .other = .{ .anchor = 11, .head = 12 } },
        .{ .keys = "A", .text = "  foo barX\nbaz", .after = .{ .anchor = 10, .head = 11 }, .began = .{ .anchor = 9, .head = 10 }, .other = .{ .anchor = 11, .head = 12 } },
        .{ .keys = "o", .text = "  foo bar\n  X\nbaz", .after = .{ .anchor = 13, .head = 14 }, .began = .{ .anchor = 2, .head = 5 }, .other = .{ .anchor = 14, .head = 15 } },
        .{ .keys = "O", .text = "  X\n  foo bar\nbaz", .after = .{ .anchor = 3, .head = 4 }, .began = .{ .anchor = 2, .head = 5 }, .other = .{ .anchor = 14, .head = 15 } },
    };
    for (cases) |case| {
        var buffer = try Buffer.init(gpa, "  foo bar\nbaz", null);
        defer buffer.deinit();
        var registers: Registers = .init(gpa);
        defer registers.deinit();
        var state: search.Search = .{ .gpa = gpa };
        defer state.deinit();
        var view = try View.init(&buffer, .{ .anchor = 2, .head = 5 }, &keymap.default, &registers, &state);
        defer view.deinit();
        const other = try buffer.addSelectionSet(.{ .anchor = 10, .head = 11 });

        try press(&view, case.keys);
        try std.testing.expectEqual(Mode.insert, view.mode);
        try press(&view, "X<esc>");
        try expectText(&buffer, case.text);
        try expectSelections(&view, &.{case.after});
        try std.testing.expectEqualSlices(Selection, &.{case.other}, buffer.selectionSet(other).items.items);
        // One undo step.
        try press(&view, "u");
        try expectText(&buffer, "  foo bar\nbaz");
        try expectSelections(&view, &.{case.began});
    }
}

test "View appends after every selection" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();

    // A last selection that ends the text gets a line break to take in,
    // in the same undo step; another user's cursor at the end stays on
    // that line break.
    {
        var buffer = try Buffer.init(gpa, "abc", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .{ .anchor = 2, .head = 3 }, &keymap.default, &registers, &state);
        defer view.deinit();
        const other = try buffer.addSelectionSet(.point(3));
        try press(&view, "a");
        try expectText(&buffer, "abc\n");
        try expectSelections(&view, &.{.{ .anchor = 2, .head = 4 }});
        try press(&view, "x<esc>");
        try expectText(&buffer, "abcx\n");
        try expectSelections(&view, &.{.{ .anchor = 2, .head = 4 }});
        try std.testing.expectEqualSlices(Selection, &.{.{ .anchor = 4, .head = 5 }}, buffer.selectionSet(other).items.items);
        try press(&view, "u");
        try expectText(&buffer, "abc");
        try expectSelections(&view, &.{.{ .anchor = 2, .head = 3 }});
    }
    // After `x` on a final line that has a line break, the typed text goes
    // on a line of its own.
    {
        var buffer = try Buffer.init(gpa, "abc\n", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
        defer view.deinit();
        try press(&view, "xaxy<esc>");
        try expectText(&buffer, "abc\nxy\n");
        try expectSelections(&view, &.{.{ .anchor = 0, .head = 6 }});
    }
    // An empty document has nothing to take in.
    {
        var buffer = try Buffer.init(gpa, "", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
        defer view.deinit();
        try press(&view, "ax<esc>");
        try expectText(&buffer, "x");
        try expectSelections(&view, &.{.point(1)});
        try press(&view, "u");
        try expectText(&buffer, "");
        try expectSelections(&view, &.{.point(0)});
    }
    // Backspace removes what was typed, then the selection's own last
    // character; an arrow then moves the block cursor, and typing follows
    // it.
    {
        var buffer = try Buffer.init(gpa, "abcd", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .{ .anchor = 1, .head = 2 }, &keymap.default, &registers, &state);
        defer view.deinit();
        try press(&view, "ax<bs>");
        try expectText(&buffer, "abcd");
        try expectSelections(&view, &.{.{ .anchor = 1, .head = 3 }});
        try press(&view, "<bs>");
        try expectText(&buffer, "acd");
        try expectSelections(&view, &.{.{ .anchor = 1, .head = 2 }});
        try press(&view, "<left>y<esc>");
        try expectText(&buffer, "yacd");
        try expectSelections(&view, &.{.{ .anchor = 1, .head = 2 }});
    }
    // Every selection takes in a character; touching ones stay apart.
    {
        var buffer = try Buffer.init(gpa, "ab cd ef", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .{ .anchor = 0, .head = 2 }, &keymap.default, &registers, &state);
        defer view.deinit();
        try buffer.addSelection(view.selections, .{ .anchor = 3, .head = 5 });
        try press(&view, "aX<esc>");
        try expectText(&buffer, "abX cdX ef");
        try expectSelections(&view, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 4, .head = 7 } });
    }
}

test "View opens lines below and above" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();

    // Below a last line without a line break, the line gets one first.
    {
        var buffer = try Buffer.init(gpa, "ab", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
        defer view.deinit();
        try press(&view, "oX<esc>");
        try expectText(&buffer, "ab\nX\n");
        try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    }
    // Two cursors on one line open two lines, below or above.
    {
        var buffer = try Buffer.init(gpa, "ab\ncd", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
        defer view.deinit();
        try buffer.addSelection(view.selections, .{ .anchor = 1, .head = 2 });
        try press(&view, "oX<esc>");
        try expectText(&buffer, "ab\nX\nX\ncd");
        try expectSelections(&view, &.{ .{ .anchor = 4, .head = 5 }, .{ .anchor = 6, .head = 7 } });
        try press(&view, "uOY<esc>");
        try expectText(&buffer, "Y\nY\nab\ncd");
        try expectSelections(&view, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 3, .head = 4 } });
    }
}

test "new lines inherit the source line's exact indentation at each cursor" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    const Case = struct {
        before: []const u8,
        start: Selection,
        second: ?usize = null,
        keys: []const u8,
        want: []const u8,
    };
    const indent: [300]u8 = @splat(' ');
    for ([_]Case{
        .{ .before = "\t  αb", .start = .point(5), .keys = "i<ret>", .want = "\t  α\n\t  Xb" },
        .{ .before = "  \tword", .start = .point(1), .keys = "i<ret>", .want = " \n X \tword" },
        .{ .before = "   a", .start = .point(1), .second = 3, .keys = "i<ret>", .want = " \n X  \n   Xa" },
        .{ .before = &indent ++ "a", .start = .point(300), .keys = "O", .want = &indent ++ "X\n" ++ &indent ++ "a" },
        .{ .before = "\t  \n", .start = .point(3), .keys = "i<ret>", .want = "\t  \n\t  X\n" },
        .{ .before = "\t  ", .start = .point(3), .keys = "i<ret>", .want = "\t  \n\t  X" },
        .{ .before = "  a\n\tb", .start = .point(2), .second = 5, .keys = "i<ret>", .want = "  \n  Xa\n\t\n\tXb" },
        .{ .before = "  a\n\tb", .start = .point(2), .second = 5, .keys = "o", .want = "  a\n  X\n\tb\n\tX\n" },
        .{ .before = "\tab", .start = .point(1), .second = 2, .keys = "O", .want = "\tX\n\tX\n\tab" },
        .{ .before = "\tab", .start = .point(1), .second = 2, .keys = "o", .want = "\tab\n\tX\n\tX\n" },
        .{ .before = " a\n\tb\nc", .start = .{ .anchor = 6, .head = 1 }, .keys = "vo", .want = " a\n\tb\n\tX\nc" },
        .{ .before = " a\n\tb\nc", .start = .{ .anchor = 6, .head = 1 }, .keys = "vO", .want = " X\n a\n\tb\nc" },
        // A second newline separates the closer from the indented cursor.
        .{ .before = "", .start = .point(0), .keys = "i{<ret>", .want = "{\n    X\n}" },
        .{ .before = "  f()", .start = .point(4), .keys = "i<ret>", .want = "  f(\n      X\n  )" },
        .{ .before = "\t  [[]];", .start = .point(5), .keys = "i<ret>", .want = "\t  [[\n\t  \tX\n\t  ]];" },
        .{ .before = "α\n", .start = .point(0), .keys = "a[<ret>", .want = "α[\n    X\n]\n" },
        .{ .before = "  (]", .start = .point(3), .keys = "i<ret>", .want = "  (\n  X]" },
        .{ .before = " { }", .start = .point(2), .keys = "i<ret>", .want = " {\n X }" },
        // The same line can need both an expansion and an ordinary split.
        .{ .before = " {}ab", .start = .point(2), .second = 4, .keys = "i<ret>", .want = " {\n     X\n }a\n Xb" },
        .{ .before = " ab{}", .start = .point(2), .second = 4, .keys = "i<ret>", .want = " a\n Xb{\n     X\n }" },
        .{ .before = "\t{}[]", .start = .point(2), .second = 4, .keys = "i<ret>", .want = "\t{\n\t\tX\n\t}[\n\t\tX\n\t]" },
    }) |case| {
        var buffer = try Buffer.init(gpa, case.before, null);
        defer buffer.deinit();
        var view = try View.init(&buffer, case.start, &keymap.default, &registers, &state);
        defer view.deinit();
        if (case.second) |at| try buffer.addSelection(view.selections, .point(at));
        try press(&view, case.keys);
        try press(&view, "X<esc>");
        try expectText(&buffer, case.want);
        try press(&view, "u");
        try expectText(&buffer, case.before);
        try press(&view, "U");
        try expectText(&buffer, case.want);
    }
}

test "pasting a newline between brackets does not expand the pair" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "  {}", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(3), &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "i");
    try view.pasteText("\n");
    try press(&view, "X<esc>");
    try expectText(&buffer, "  {\nX}");
}

test "View inserts at a blank line's start with I" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var buffer = try Buffer.init(gpa, "a\n  \nb", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 3, .head = 4 }, &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "IX<esc>");
    try expectText(&buffer, "a\nX  \nb");
    try expectSelections(&view, &.{.{ .anchor = 3, .head = 4 }});
}

test "View extends to a line's start or line break in select mode" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var buffer = try Buffer.init(gpa, "  foo bar\nbaz", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 2, .head = 5 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // As Helix's `put_cursor`: the anchor's character and the target's.
    try press(&view, "vI");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 3 }});
    try press(&view, "<esc>vlA");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 10 }});
    try press(&view, "X<esc>");
    try expectText(&buffer, "  foo barX\nbaz");
    try std.testing.expectEqual(Mode.normal, view.mode);
}

test "View types special keys and any character in insert mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // Digits and keys bound in normal mode are typed.
    try press(&view, "i3dé<ret><tab>ab<bs>");
    try expectText(&buffer, "3dé\n\tax");
    // Arrows move in insert mode; Ctrl and Alt characters aren't typed.
    try press(&view, "<left><C-q>z");
    try expectText(&buffer, "3dé\n\tzax");
    try view.handle(.{ .code = .{ .char = 'q' }, .alt = true }, .{});
    try expectText(&buffer, "3dé\n\tzax");
}

test "View pairs typed brackets in insert mode" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    const Case = struct {
        before: []const u8,
        cursors: []const usize = &.{0},
        keys: []const u8,
        want: []const u8,
        after: ?Selection = null,
    };
    const cases = [_]Case{
        // Before EOF, whitespace or any closer, each opener pairs.
        .{ .before = "", .keys = "i(x", .want = "(x)" },
        .{ .before = " ", .keys = "i[x", .want = "[x] " },
        .{ .before = "\t", .keys = "i{x", .want = "{x}\t" },
        .{ .before = "\n", .keys = "i(x", .want = "(x)\n" },
        .{ .before = ")", .keys = "i(x", .want = "(x))" },
        .{ .before = "]", .keys = "i[x", .want = "[x]]" },
        .{ .before = "}", .keys = "i{x", .want = "{x}}" },
        .{ .before = "]", .keys = "i(x", .want = "(x)]" },
        .{ .before = "", .keys = "i([{x", .want = "([{x}])" },
        // Before words and other characters, openers and mismatched closers stay literal.
        .{ .before = "word", .keys = "i(x", .want = "(xword" },
        .{ .before = "日", .keys = "i[x", .want = "[x日" },
        .{ .before = ",", .keys = "i{x", .want = "{x," },
        .{ .before = "(", .keys = "i[x", .want = "[x(" },
        .{ .before = "]", .keys = "i)x", .want = ")x]" },
        // Existing pairs and mismatches under Backspace.
        .{ .before = "()(]", .cursors = &.{1}, .keys = "i<bs>x", .want = "x(]" },
        .{ .before = "(]", .cursors = &.{1}, .keys = "i<bs>x", .want = "x]" },
        .{ .before = "(())", .cursors = &.{2}, .keys = "i<bs>x", .want = "(x)" },
        // Cursors decide independently.
        .{ .before = "x y", .cursors = &.{ 0, 1 }, .keys = "i(X", .want = "(Xx(X) y" },
        .{ .before = "a)", .cursors = &.{ 0, 1 }, .keys = "i)X", .want = ")Xa)X" },
        .{ .before = "() x (] y", .cursors = &.{ 1, 6 }, .keys = "i<bs>X", .want = "X x X] y" },
        // Append keeps the cursor inside a pair or after a deleted one.
        .{ .before = "a", .keys = "a(x", .want = "a(x)\n", .after = .{ .anchor = 0, .head = 3 } },
        .{ .before = "a", .keys = "a(<bs>x", .want = "ax\n" },
        .{ .before = "a)b) ", .cursors = &.{ 0, 2 }, .keys = "a)X", .want = "a)Xb)X " },
    };
    for (cases) |case| {
        var buffer = try Buffer.init(gpa, case.before, null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .point(case.cursors[0]), &keymap.default, &registers, &state);
        defer view.deinit();
        for (case.cursors[1..]) |at| try buffer.addSelection(view.selections, .point(at));
        try press(&view, case.keys);
        try press(&view, "<esc>");
        try expectText(&buffer, case.want);
        if (case.after) |sel| try expectSelections(&view, &.{sel});
        try press(&view, "u");
        try expectText(&buffer, case.before);
        try press(&view, "U");
        try expectText(&buffer, case.want);
    }
}

test "backspace stays at the cut when another cursor already deleted the closer" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x(())az", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 3 }, &keymap.default, &registers, &state);
    defer view.deinit();
    try buffer.addSelection(view.selections, .point(5));
    try press(&view, "a<bs><bs>X<esc>");
    try expectText(&buffer, "xXz");
    try press(&view, "u");
    try expectText(&buffer, "x(())az");
}

test "backspace keeps backward insert cursors across a deleted pair and line break" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "()\nabc\n", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "jClkvgli");
    try std.testing.expectEqual(Mode.insert, view.mode);
    try expectSelections(&view, &.{
        .{ .anchor = 2, .head = 1 },
        .{ .anchor = 6, .head = 3 },
    });
    try press(&view, "<bs>X<esc>");
    try expectText(&buffer, "Xabc\n");
    try press(&view, "u");
    try expectText(&buffer, "()\nabc\n");
    try press(&view, "U");
    try expectText(&buffer, "Xabc\n");
}

test "View skips an existing closer cleanly and pastes literally" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    {
        var buffer = try Buffer.init(gpa, "()", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .point(1), &keymap.default, &registers, &state);
        defer view.deinit();
        try press(&view, "i)");
        try expectText(&buffer, "()");
        try std.testing.expect(!buffer.document.dirty);
        try std.testing.expectEqual(0, buffer.document.version);
        try std.testing.expectEqual(0, buffer.history.entries.items.len);
        try press(&view, "x<esc>");
        try expectText(&buffer, "()x");
    }
    {
        var buffer = try Buffer.init(gpa, ")", null);
        defer buffer.deinit();
        var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
        defer view.deinit();
        try press(&view, "i");
        try view.pasteText("([{)");
        try expectText(&buffer, "([{))");
        try press(&view, "x<esc>");
        try expectText(&buffer, "([{)x)");
    }
}

test "View goes to the first, nth and last line" {
    const gpa = std.testing.allocator;
    // Lines start at 0, 17, 34 and 45, and an empty line follows the final
    // line break; 'x' on the third line is at 42.
    var buffer = try Buffer.init(gpa, "fn main() void {\n    const x = 1;\n    _ = x;\n}\n", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 42, .head = 43 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "ge");
    try expectSelections(&view, &.{.{ .anchor = 45, .head = 46 }});
    // A count is the line to go to, and past the end gives the last line.
    try press(&view, "3gg");
    try expectSelections(&view, &.{.{ .anchor = 34, .head = 35 }});
    try press(&view, "9gg");
    try expectSelections(&view, &.{.{ .anchor = 45, .head = 46 }});
    try press(&view, "gg");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    // Select mode extends: from the third line's start back to the first.
    try press(&view, "3ggvgg<esc>");
    try expectSelections(&view, &.{.{ .anchor = 35, .head = 0 }});
}

test "View moves up and down a line" {
    const gpa = std.testing.allocator;
    // A tab from column 2 to 4, wide characters, and a short line: 'd' at
    // 4, 語 at 12, the line break after "hi" at 19, and '5' at 25.
    var buffer = try Buffer.init(gpa, "ab\tcd\n日本語x\nhi\n0123456789", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 4, .head = 5 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // Column 5 all the way down, past the short line, and back up.
    try press(&view, "j");
    try expectSelections(&view, &.{.{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } }});
    try press(&view, "j");
    try expectSelections(&view, &.{.{ .anchor = 19, .head = 20, .goal = .{ .logical = 5 } }});
    try press(&view, "j");
    try expectSelections(&view, &.{.{ .anchor = 25, .head = 26, .goal = .{ .logical = 5 } }});
    // A count multiplies.
    try press(&view, "2k");
    try expectSelections(&view, &.{.{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } }});
    try press(&view, "k");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5, .goal = .{ .logical = 5 } }});
    // Select mode extends.
    try press(&view, "vj<esc>");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 15, .goal = .{ .logical = 5 } }});
    // Insert mode moves with Up and Down: `i` puts the cursor on 'd', Down
    // moves it onto 語, and typing goes before it.
    try pressWith(&view, "i<down>Z<esc>", .{ .text_width = 20 });
    try expectText(&buffer, "ab\tcd\n日本Z語x\nhi\n0123456789");
}

test "visual keys count wrapped rows, extend and switch goals with logical movement" {
    const Range = @import("document.zig").Range;
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdefghijk\n0123456789", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(1), &keymap.default, &registers, &state);
    defer view.deinit();
    const context: Context = .{ .text_width = 8 };

    // Column 1 lands on 'i' in the indented continuation, then on '1'.
    try pressWith(&view, "v2<A-j>", context);
    try std.testing.expectEqual(Range{ .start = 1, .end = 14 }, view.selectionSet().items.items[0].range());
    try pressWith(&view, "<up>", context);
    try std.testing.expectEqual(Range{ .start = 1, .end = 9 }, view.selectionSet().items.items[0].range());
    try pressWith(&view, "<esc>j", context);
    // Logical column 8 from 'i' reaches '8'. Its visual column is 4.
    try expectSelections(&view, &.{.{ .anchor = 20, .head = 21, .goal = .{ .logical = 8 } }});
    try pressWith(&view, "2<A-k>", context);
    try expectSelections(&view, &.{.{ .anchor = 8, .head = 9, .goal = .{ .visual = .{ .column = 4, .width = 8 } } }});
    try std.testing.expectEqual(0, buffer.history.entries.items.len);

    // Insert-mode arrows also cross soft wraps, without splitting the undo step.
    try pressWith(&view, "i<up>X<down>Y<esc>", context);
    try expectText(&buffer, "abcdXefghYijk\n0123456789");
    try press(&view, "u");
    try expectText(&buffer, "abcdefghijk\n0123456789");
}

test "Ctrl-n and Ctrl-p move within wrapped lines in insert mode and preserve the goal" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdefghijk\n0123456789", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(2), &keymap.default, &registers, &state);
    defer view.deinit();
    const context: Context = .{ .text_width = 8 };
    try pressWith(&view, "i<C-n>", context);
    try std.testing.expectEqual(8, view.selectionSet().items.items[0].cursor(&buffer.document));
    try pressWith(&view, "<C-n>", context);
    try std.testing.expectEqual(14, view.selectionSet().items.items[0].cursor(&buffer.document));
    try pressWith(&view, "<C-p><C-p>X<C-f><C-b>Y<esc>", context);
    try expectText(&buffer, "abXYcdefghijk\n0123456789");
    try press(&view, "u");
    try expectText(&buffer, "abcdefghijk\n0123456789");
}

test "visual goals survive short rows but are recomputed at a different width" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdefg\nx\n0123456789", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(5), &keymap.default, &registers, &state);
    defer view.deinit();
    const context: Context = .{ .text_width = 8 };

    try pressWith(&view, "<down><A-j>", context);
    try std.testing.expectEqual(15, view.selectionSet().items.items[0].cursor(&buffer.document));
    try pressWith(&view, "<up>", context);
    // After resizing the goal comes from the LF after x, at column 1.
    try pressWith(&view, "<down>", .{ .text_width = 12 });
    try expectSelections(&view, &.{.{ .anchor = 11, .head = 12, .goal = .{ .visual = .{ .column = 1, .width = 12 } } }});
}

test "insert word and character shortcuts use insertion points and stay in one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ab日.cd  ef\nnext", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "i<A-f><A-d>");
    try expectText(&buffer, "ab日cd  ef\nnext");
    try press(&view, "<C-b>!<C-f>?<C-e><A-d><A-f>");
    try expectText(&buffer, "ab!日?cd  ef\nnext");
    try press(&view, "<A-b><C-w>");
    try expectText(&buffer, "ab!日?ef\nnext");
    try press(&view, "<C-u><C-a><C-w><A-b>X<C-[>");
    try expectText(&buffer, "Xef\nnext");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try press(&view, "u");
    try expectText(&buffer, "ab日.cd  ef\nnext");
    try press(&view, "v<C-[>");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try press(&view, "i<end>Y<home>Z<esc>");
    try expectText(&buffer, "Zab日.cd  efY\nnext");
}

test "overlapping insert cuts remove each byte once, preserve other lines and restore cursors on undo" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "<A-d>", "<C-w>", "<C-u>" }) |keys| {
        var buffer = try Buffer.init(gpa, "abcdef!\nxyz", null);
        defer buffer.deinit();
        var registers: Registers = .init(gpa);
        defer registers.deinit();
        var state: search.Search = .{ .gpa = gpa };
        defer state.deinit();
        var view = try View.init(&buffer, .point(1), &keymap.default, &registers, &state);
        defer view.deinit();
        try buffer.addSelection(view.selections, .point(4));
        try buffer.addSelection(view.selections, .point(9));
        try press(&view, "i");
        try press(&view, keys);
        try press(&view, "|<esc>");
        try expectText(&buffer, if (keys[1] == 'A') "a|!\nx|" else "|ef!\n|yz");
        try std.testing.expectEqual(2, view.selectionSet().items.items.len);
        try press(&view, "u");
        try expectText(&buffer, "abcdef!\nxyz");
        try std.testing.expectEqual(3, view.selectionSet().items.items.len);
    }
}

test "insert Ctrl-d erases forward by scalar and line break, stops at EOF and Ctrl-h keeps pairing" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "日\n()x\n", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();

    // Ctrl-d removes 日, then the line break joining the lines, then one
    // scalar, never a bracket pair.
    try press(&view, "i<C-d><C-d><C-d>");
    try expectText(&buffer, ")x\n");
    try press(&view, "<esc>u");
    try expectText(&buffer, "日\n()x\n");

    // Ctrl-h keeps paired backspace; Ctrl-d crosses the line break and is a
    // no-op at EOF, all in one undo step.
    try press(&view, "llli<C-h>");
    try expectText(&buffer, "日\nx\n");
    try press(&view, "<C-d><C-d><C-d><esc>");
    try expectText(&buffer, "日\n");
    try press(&view, "u");
    try expectText(&buffer, "日\n()x\n");

    // Adjacent forward cuts from two cursors merge: 日 and its line break.
    try press(&view, "gg");
    try buffer.addSelection(view.selections, .point(3));
    try press(&view, "i<C-d><esc>");
    try expectText(&buffer, "()x\n");
    try std.testing.expectEqual(1, view.selectionSet().items.items.len);
    try press(&view, "u");
    try expectText(&buffer, "日\n()x\n");
}

test "View splits an insert session where another set edits" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x-", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();
    const agent = try buffer.addSelectionSet(.{ .anchor = 1, .head = 2 });

    try press(&view, "iab");
    try buffer.edit(agent, .insert("Z"));
    try press(&view, "cd<esc>");
    try expectText(&buffer, "abcdxZ-");
    try press(&view, "u");
    try expectText(&buffer, "abxZ-");
    try press(&view, "u");
    try expectText(&buffer, "abx-");
    try press(&view, "u");
    try expectText(&buffer, "x-");
}

test "View selects words and lines" {
    const gpa = std.testing.allocator;
    // Spaces at 3 and 7, LF at 13.
    var buffer = try Buffer.init(gpa, "one two three\nfour", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "w");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 4 }});
    try press(&view, "<esc>gh2w");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 8 }});
    try press(&view, "<A-;>");
    try expectSelections(&view, &.{.{ .anchor = 8, .head = 4 }});
    try press(&view, ";");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    // Select mode extends by words.
    try press(&view, "vww<esc>");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 13 }});
    try press(&view, "xd");
    try expectText(&buffer, "four");
    try press(&view, "%d");
    try expectText(&buffer, "");
    try expectSelections(&view, &.{.point(0)});
}

test "View multiplies line selection by a count" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "a\nb\nc", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "2x");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 4 }});
    try press(&view, "x");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 5 }});
}

/// Set register `name` to copies of `texts`.
fn setRegister(registers: *Registers, name: u21, texts: []const []const u8) !void {
    const gpa = registers.gpa;
    const values = try gpa.alloc([]u8, texts.len);
    var made: usize = 0;
    errdefer {
        for (values[0..made]) |value| gpa.free(value);
        gpa.free(values);
    }
    for (texts) |text| {
        values[made] = try gpa.dupe(u8, text);
        made += 1;
    }
    try registers.put(name, values);
}

fn expectRegister(registers: *const Registers, name: u21, expected: []const []const u8) !void {
    const values = registers.get(name);
    try std.testing.expectEqual(expected.len, values.len);
    for (expected, values) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "View yanks and pastes after and before" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "one two three", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "wy");
    try expectRegister(&registers, Registers.default, &.{"one "});
    // The pasted text is selected, and undoes in one step.
    try press(&view, "p");
    try expectText(&buffer, "one one two three");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 8 }});
    try press(&view, "u");
    try expectText(&buffer, "one two three");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 4 }});
    try press(&view, "P");
    try expectText(&buffer, "one one two three");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 4 }});
    // A count repeats the value.
    try press(&view, "u2p");
    try expectText(&buffer, "one one one two three");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 12 }});
}

test "View bounds counted paste and replace before copying anything" {
    const gpa = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var buffer = try Buffer.init(failing.allocator(), "ab", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();
    const saturated = std.math.maxInt(usize);

    // One byte fits the size arithmetic; two overflow it. Neither copies.
    for ([_][]const u8{ "x", "xy" }) |value| {
        try setRegister(&registers, Registers.default, &.{value});
        for ([_]u8{ 'p', 'R' }) |key| {
            const allocations = failing.allocations;
            view.count = saturated;
            try std.testing.expectError(error.DocumentTooLarge, press(&view, &.{key}));
            try std.testing.expectEqual(allocations, failing.allocations);
            try expectText(&buffer, "ab");
            try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
            try std.testing.expectEqual(null, view.count);
        }
    }

    // An empty value is never copied, however large the count: paste adds
    // nothing, and replace empties the selection, now on `b`, as without a
    // count.
    try setRegister(&registers, Registers.default, &.{""});
    view.count = saturated;
    try press(&view, "p");
    try expectText(&buffer, "ab");
    view.count = saturated;
    try press(&view, "R");
    try expectText(&buffer, "a");

    // Replace bounds growth by every selection, as the edit does: `a`
    // alone would fit, but the empty cursor at the end makes two
    // selections, and the copies are never made.
    try press(&view, "u");
    try expectText(&buffer, "ab");
    var prepared = try Selections.init(buffer.gpa, &buffer.document, .{ .anchor = 0, .head = 1 });
    try prepared.items.append(buffer.gpa, .point(2));
    buffer.swapSelections(view.selections, &prepared);
    prepared.deinit(buffer.gpa);
    try setRegister(&registers, Registers.default, &.{"x"});
    const allocations = failing.allocations;
    view.count = (1 << 31) - 1;
    try std.testing.expectError(error.DocumentTooLarge, press(&view, "R"));
    try std.testing.expectEqual(allocations, failing.allocations);
    try expectText(&buffer, "ab");

    // The bound: the two bytes there, plus the longest value twice and a
    // line break for the one target.
    const values: []const []const u8 = &.{ "x", "xyz" };
    try std.testing.expect(view.repeatFits(values, 2, 1, 9));
    try std.testing.expect(!view.repeatFits(values, 2, 1, 8));
    try std.testing.expect(view.repeatFits(values, 1, 1, 0));
}

test "View repeats only the register values its selections use" {
    const gpa = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var buffer = try Buffer.init(failing.allocator(), "ab\n", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // One selection uses only the first of many values: the repeated text
    // is that value's 1000 copies, not every value's. A later line break
    // still makes the paste linewise.
    var texts: [100][]const u8 = undefined;
    @memset(texts[0..99], "x");
    texts[99] = "y\n";
    try setRegister(&registers, Registers.default, &texts);
    // Repeating every value would allocate over 100 000 bytes.
    failing.allocated_bytes = 0;
    try press(&view, "1000p");
    try std.testing.expect(failing.allocated_bytes < 100 * 1000);
    const doc = &buffer.document;
    try std.testing.expectEqual(3 + 1000, doc.len());
    // Linewise: the copies start on the next line, not after `a`.
    const head = try doc.slice(.{ .start = 0, .end = 5 }, gpa);
    defer gpa.free(head);
    try std.testing.expectEqualStrings("ab\nxx", head);

    // Replace uses one value for its one non-empty selection.
    try press(&view, "u");
    try expectText(&buffer, "ab\n");
    failing.allocated_bytes = 0;
    try press(&view, "1000R");
    try std.testing.expect(failing.allocated_bytes < 100 * 1000);
    try std.testing.expectEqual(1000 + 2, doc.len());
}

test "View pastes whole lines on lines of their own" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "a\nb\nc", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "xyp");
    try expectText(&buffer, "a\na\nb\nc");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 4 }});
    try press(&view, "uP");
    try expectText(&buffer, "a\na\nb\nc");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 2 }});
    try press(&view, "u3p");
    try expectText(&buffer, "a\na\na\na\nb\nc");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 8 }});
    // After a last line without a line break, one goes before the lines.
    try press(&view, "u;lllp");
    try expectText(&buffer, "a\nb\nc\na\n");
    try expectSelections(&view, &.{.{ .anchor = 6, .head = 8 }});
}

test "View pastes after the last line once for every cursor on it" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ab", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    try setRegister(&registers, Registers.default, &.{ "x\n", "y\n" });
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();
    try buffer.addSelection(view.selections, .{ .anchor = 1, .head = 2 });

    try press(&view, "p");
    try expectText(&buffer, "ab\nx\ny\n");
    try expectSelections(&view, &.{ .{ .anchor = 3, .head = 5 }, .{ .anchor = 5, .head = 7 } });
}

test "View gives each selection its own value" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "a b c", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();
    try buffer.addSelection(view.selections, .{ .anchor = 2, .head = 3 });

    try press(&view, "y");
    try expectRegister(&registers, Registers.default, &.{ "a", "b" });
    // Past the last value, the last repeats.
    try buffer.addSelection(view.selections, .{ .anchor = 4, .head = 5 });
    try press(&view, "p");
    try expectText(&buffer, "aa bb cb");
    try expectSelections(&view, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 4, .head = 5 }, .{ .anchor = 7, .head = 8 } });

    // Replacing, with a count; the replaced text stays selected.
    try press(&view, "2R");
    try expectText(&buffer, "aaa bbb cbb");
    try expectSelections(&view, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 5, .head = 7 }, .{ .anchor = 9, .head = 11 } });
}

test "View replaces nothing at an empty selection" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    try setRegister(&registers, Registers.default, &.{"x"});
    var view = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
    defer view.deinit();
    try press(&view, "R");
    try expectText(&buffer, "");
    try press(&view, "p");
    try expectText(&buffer, "x");
}

test "View chooses registers and yanks what it deletes" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ab", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "\"ayl\"ap");
    try expectRegister(&registers, 'a', &.{"a"});
    try expectRegister(&registers, Registers.default, &.{});
    try expectText(&buffer, "aba");
    try std.testing.expectEqual(null, view.register);
    // `_` discards; `Alt-d` doesn't yank; `d` does.
    try press(&view, "\"_d");
    try expectText(&buffer, "ab");
    try expectRegister(&registers, Registers.default, &.{});
    try press(&view, "h<A-d>");
    try expectText(&buffer, "a");
    try expectRegister(&registers, Registers.default, &.{});
    try press(&view, "hd");
    try expectText(&buffer, "");
    try expectRegister(&registers, Registers.default, &.{"a"});
    // The register keeps its copy: the text is gone, and pastes back.
    try press(&view, "p");
    try expectText(&buffer, "a");
    // A count before `"` carries over.
    try press(&view, "3\"ap");
    try expectText(&buffer, "aaaa");
}

test "View keeps a chosen register through a count" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    try setRegister(&registers, Registers.default, &.{"default"});
    try setRegister(&registers, 'a', &.{"a"});
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "\"a3p");
    try expectText(&buffer, "xaaa");
    try std.testing.expectEqual(null, view.register);
    try std.testing.expectEqual(null, view.count);
    try press(&view, "u2\"a3p");
    try expectText(&buffer, "xaaaaaaaaaaaaaaaaaaaaaaa");
    // An unbound key still clears a chosen register.
    try press(&view, "\"aQ");
    try std.testing.expectEqual(null, view.register);
}

test "View yanks with c and leaves select mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ab", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer view.deinit();

    try press(&view, "cx<esc>");
    try expectText(&buffer, "xb");
    try expectRegister(&registers, Registers.default, &.{"a"});
    try press(&view, "<A-c>y<esc>");
    try expectText(&buffer, "xy");
    try expectRegister(&registers, Registers.default, &.{"a"});
    // The cursor is past the end; back onto "y".
    try press(&view, "hvy");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try press(&view, "vp");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectText(&buffer, "xyy");
}

test "View pastes at its selections while another set follows" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ab cd", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var user = try View.init(&buffer, .{ .anchor = 4, .head = 5 }, &keymap.default, &registers, &state);
    defer user.deinit();
    var agent = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
    defer agent.deinit();
    try buffer.addSelection(agent.selections, .{ .anchor = 3, .head = 4 });

    try press(&agent, "yP");
    try expectText(&buffer, "aab ccd");
    try expectSelections(&user, &.{.{ .anchor = 6, .head = 7 }});
    try press(&agent, "u");
    try expectText(&buffer, "ab cd");
    try expectSelections(&user, &.{.{ .anchor = 4, .head = 5 }});
}

test "View keeps a register when a yank fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn yankTwice(gpa: std.mem.Allocator) !void {
            var buffer = try Buffer.init(std.testing.allocator, "abc def", null);
            defer buffer.deinit();
            var registers: Registers = .init(gpa);
            defer registers.deinit();
            var state: search.Search = .{ .gpa = gpa };
            defer state.deinit();
            var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default, &registers, &state);
            defer view.deinit();
            try press(&view, "wy");
            press(&view, "wy") catch |err| {
                try expectRegister(&registers, Registers.default, &.{"abc "});
                return err;
            };
            try expectRegister(&registers, Registers.default, &.{"def"});
        }
    }.yankTwice, .{});
}

test "View cursor commands follow the logical goal, preserve selections and share undo" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "ab\tcd\n日本語x\nhi\n0123456789", null);
    defer buffer.deinit();
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    var state: search.Search = .{ .gpa = gpa };
    defer state.deinit();
    var view = try View.init(&buffer, .{ .anchor = 4, .head = 5 }, &keymap.default, &registers, &state);
    defer view.deinit();

    // Column 5 past a tab, wide character and short line; new cursors advance
    // primary, keep goals and stop at the last line.
    try press(&view, "C");
    view.count = std.math.maxInt(usize);
    try press(&view, "C");
    try expectSelections(&view, &.{
        .{ .anchor = 4, .head = 5 },
        .{ .anchor = 12, .head = 15, .goal = .{ .logical = 5 } },
        .{ .anchor = 19, .head = 20, .goal = .{ .logical = 5 } },
        .{ .anchor = 25, .head = 26, .goal = .{ .logical = 5 } },
    });
    try std.testing.expectEqual(3, view.selectionSet().primary);
    try press(&view, "C");
    try std.testing.expectEqual(4, view.selectionSet().items.items.len);

    // `,` keeps the primary; `Alt-C` walks up in select mode; `Alt-,` removes
    // it while one remains.
    try press(&view, ",v<A-C>");
    try std.testing.expectEqual(Mode.select, view.mode);
    try std.testing.expectEqual(2, view.selectionSet().items.items.len);
    try std.testing.expectEqual(0, view.selectionSet().primary);
    try std.testing.expectEqual(Selection{ .anchor = 19, .head = 20, .goal = .{ .logical = 5 } }, view.selectionSet().items.items[0]);
    try press(&view, "<A-C><A-C><A-C>");
    try std.testing.expectEqual(4, view.selectionSet().items.items.len);
    try std.testing.expectEqual(0, view.selectionSet().primary);
    try std.testing.expectEqual(Selection{ .anchor = 4, .head = 5, .goal = .{ .logical = 5 } }, view.selectionSet().items.items[0]);
    try press(&view, "<A-,><A-,><A-,><A-,>");
    try expectSelections(&view, &.{.{ .anchor = 25, .head = 26, .goal = .{ .logical = 5 } }});
    try std.testing.expectEqual(0, buffer.history.entries.items.len);

    // Independent backward selection on '5'; `Alt-C` adds the line break
    // above and `C` collides with that range; all three edit and undo together.
    var edit = try View.init(&buffer, .point(0), &keymap.default, &registers, &state);
    defer edit.deinit();
    const kept: Selection = .{ .anchor = 26, .head = 25 };
    try buffer.addSelection(edit.selections, kept);
    try press(&edit, "<A-C>");
    try expectSelections(&edit, &.{
        .{ .anchor = 0, .head = 1 },
        .{ .anchor = 19, .head = 20, .goal = .{ .logical = 5 } },
        kept,
    });
    try std.testing.expectEqual(1, edit.selectionSet().primary);
    try press(&edit, "C");
    try std.testing.expectEqual(3, edit.selectionSet().items.items.len);
    try std.testing.expectEqual(1, edit.selectionSet().primary);
    try std.testing.expectEqual(kept, edit.selectionSet().items.items[2]);
    try std.testing.expectEqual(0, buffer.history.entries.items.len);

    try press(&edit, "iX<esc>");
    try expectText(&buffer, "Xab\tcd\n日本語x\nhiX\n01234X56789");
    try std.testing.expectEqual(1, buffer.history.entries.items.len);
    try press(&edit, "u");
    try expectText(&buffer, "ab\tcd\n日本語x\nhi\n0123456789");
    try expectSelections(&edit, &.{
        .{ .anchor = 1, .head = 0 },
        .{ .anchor = 20, .head = 19 },
        .{ .anchor = 26, .head = 25 },
    });
    try std.testing.expectEqual(1, edit.selectionSet().primary);
    try press(&edit, "U");
    try expectText(&buffer, "Xab\tcd\n日本語x\nhiX\n01234X56789");
}
