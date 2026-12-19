const std = @import("std");
const Key = @import("key.zig").Key;
const action = @import("action.zig");
const Action = action.Action;
const TextTransform = @import("transform.zig").TextTransform;
const SelectionTransform = @import("transform.zig").SelectionTransform;
const Mode = @import("view.zig").Mode;
const Motion = @import("selection.zig").Motion;

/// One key in a table: either actions to perform, in order, or a nested
/// table that waits for the next key.
pub const Binding = struct {
    key: Key,
    then: Then,

    pub const Then = union(enum) {
        actions: []const Action,
        table: []const Binding,
    };
};

pub const LineEdit = enum {
    submit,
    cancel,
    backspace,
    delete_forward,
    left,
    right,
    home,
    end,
    word_back,
    word_forward,
    erase_back,
    erase_forward,
    erase_start,
};

pub const LineBinding = struct { Key, LineEdit };

pub const PickerMotion = enum { up, down, page_up, page_down };
pub const PickerBinding = struct { Key, PickerMotion };

/// One table of bindings per mode.
pub const Keymap = struct {
    normal: []const Binding,
    insert: []const Binding,
    select: []const Binding,
    prompt: []const LineBinding = &.{},
    picker: []const PickerBinding = &.{},

    pub fn pickerMotion(self: *const Keymap, key: Key) ?PickerMotion {
        for (self.picker) |binding| if (binding[0].eql(key)) return binding[1];
        return null;
    }

    pub fn promptAction(self: *const Keymap, key: Key) ?LineEdit {
        for (self.prompt) |binding| if (binding[0].eql(key)) return binding[1];
        return null;
    }

    pub fn table(self: *const Keymap, mode: Mode) []const Binding {
        return switch (mode) {
            .normal => self.normal,
            .insert => self.insert,
            .select => self.select,
        };
    }
};

/// The binding of `key` in `bindings`, if any.
pub fn lookup(bindings: []const Binding, key: Key) ?Binding.Then {
    for (bindings) |binding| {
        if (binding.key.eql(key)) return binding.then;
    }
    return null;
}

fn bind(key: Key, actions: []const Action) Binding {
    return .{ .key = key, .then = .{ .actions = actions } };
}

fn moving(comptime motion: Motion, comptime extend: bool) Action {
    return .{ .selections = .{ .move = .{ .motion = motion, .extend = extend } } };
}

fn move(comptime motion: Motion, comptime extend: bool) []const Action {
    return &.{moving(motion, extend)};
}

fn select(comptime selection_transform: SelectionTransform) []const Action {
    return &.{.{ .selections = selection_transform }};
}

fn enter(comptime mode: Mode) Action {
    return .{ .view = .{ .enter_mode = mode } };
}

fn newline(comptime kind: action.Newline) Action {
    return .{ .view = .{ .newline = kind } };
}

fn edit(comptime text_transform: TextTransform) Action {
    return .{ .buffer = .{ .edit = text_transform } };
}

const left: Key = .{ .code = .left };
const right: Key = .{ .code = .right };
const up: Key = .{ .code = .up };
const down: Key = .{ .code = .down };
const home: Key = .{ .code = .home };
const end: Key = .{ .code = .end };
const escape: Key = .{ .code = .escape };

/// The motions of normal and select mode; select mode extends.
fn motions(comptime extend: bool) []const Binding {
    return &.{
        bind(.char('h'), move(.{ .left = 1 }, extend)),
        bind(left, move(.{ .left = 1 }, extend)),
        bind(.char('l'), move(.{ .right = 1 }, extend)),
        bind(right, move(.{ .right = 1 }, extend)),
        bind(.char('j'), move(.{ .down = 1 }, extend)),
        bind(.char('k'), move(.{ .up = 1 }, extend)),
        bind(.altChar('j'), move(.{ .visual_down = 1 }, extend)),
        bind(.altChar('k'), move(.{ .visual_up = 1 }, extend)),
        bind(.ctrlChar('u'), &.{.{ .view = .{ .half_page = .up } }}),
        bind(.ctrlChar('d'), &.{.{ .view = .{ .half_page = .down } }}),
        .{ .key = .char('z'), .then = .{ .table = &.{
            bind(.char('z'), &.{.{ .view = .{ .align_cursor = .center } }}),
            bind(.char('t'), &.{.{ .view = .{ .align_cursor = .top } }}),
            bind(.char('b'), &.{.{ .view = .{ .align_cursor = .bottom } }}),
        } } },
        bind(down, move(.{ .visual_down = 1 }, extend)),
        bind(up, move(.{ .visual_up = 1 }, extend)),
        bind(home, move(.line_start, extend)),
        bind(end, move(.line_end, extend)),
        .{ .key = .char('g'), .then = .{ .table = &.{
            bind(.char('h'), move(.line_start, extend)),
            bind(.char('l'), move(.line_end, extend)),
            bind(.char('s'), move(.first_non_blank, extend)),
            bind(.char('g'), move(.{ .line_number = 1 }, extend)),
            bind(.char('e'), move(.last_line, extend)),
            bind(.char('n'), &.{.{ .editor = .next_buffer }}),
            bind(.char('p'), &.{.{ .editor = .previous_buffer }}),
            bind(.char('a'), &.{.{ .editor = .alternate_buffer }}),
        } } },
        bind(.char('w'), move(.{ .next_word_start = 1 }, extend)),
        bind(.char('b'), move(.{ .previous_word_start = 1 }, extend)),
        bind(.char('e'), move(.{ .next_word_end = 1 }, extend)),
        bind(.char('W'), move(.{ .next_long_word_start = 1 }, extend)),
        bind(.char('B'), move(.{ .previous_long_word_start = 1 }, extend)),
        bind(.char('E'), move(.{ .next_long_word_end = 1 }, extend)),
    };
}

/// The ways into insert mode, as in Helix; `I` and `A` extend in select
/// mode. Insert mode types at the block cursor: `i` puts it on each
/// selection's first character, `a` just past its text, `I` on its line's
/// first non-blank character, `A` on its line's line break, and `o` and `O`
/// on a new line below or above. Entering insert first opens the undo step
/// the edits then join.
fn inserts(comptime extend: bool) []const Binding {
    return &.{
        bind(.char('i'), &.{ .{ .selections = .face_backward }, enter(.insert) }),
        bind(.char('a'), &.{ enter(.insert), .{ .view = .append } }),
        bind(.char('I'), &.{ moving(.first_non_blank_or_line_start, extend), enter(.insert) }),
        bind(.char('A'), &.{ moving(.line_break, extend), enter(.insert) }),
        bind(.char('o'), &.{ enter(.insert), newline(.below) }),
        bind(.char('O'), &.{ enter(.insert), newline(.above) }),
    };
}

const yank: Action = .{ .registers = .yank };

/// Bindings normal and select mode share.
const shared: []const Binding = &.{
    .{ .key = .char(' '), .then = .{ .table = &.{
        bind(.char('b'), &.{.buffer_picker}),
        bind(.char('f'), &.{.file_picker}),
    } } },
    bind(.ctrlChar('6'), &.{.{ .editor = .alternate_or_number }}),
    bind(.ctrlChar('^'), &.{.{ .editor = .alternate_or_number }}),
    bind(.char('*'), &.{.{ .search = .selection }}),
    bind(.char('n'), &.{.{ .search = .next }}),
    bind(.char('N'), &.{.{ .search = .previous }}),
    // Entering insert first opens the undo step the deletion then joins.
    // `c` yanks what it deletes, as `d` does; `Alt-c` and `Alt-d` don't.
    bind(.char('c'), &.{ yank, enter(.insert), edit(.delete) }),
    bind(.altChar('c'), &.{ enter(.insert), edit(.delete) }),
    bind(.char('"'), &.{.{ .view = .await_register }}),
    bind(.char('u'), &.{.{ .buffer = .undo }}),
    bind(.char('U'), &.{.{ .buffer = .redo }}),
    bind(.char('x'), select(.{ .select_lines = 1 })),
    bind(.char(';'), select(.collapse)),
    bind(.altChar(';'), select(.flip)),
    bind(.char('%'), select(.select_all)),
    // Multiple cursors: `C` and `Alt-C` add one below or above the primary,
    // `,` keeps only the primary and `Alt-,` removes it.
    bind(.char('C'), &.{.{ .buffer = .{ .add_cursor = .down } }}),
    bind(.altChar('C'), &.{.{ .buffer = .{ .add_cursor = .up } }}),
    bind(.char(','), select(.keep_primary)),
    bind(.altChar(','), select(.remove_primary)),
};

// Default bindings, not terminal-level aliases. A different map may bind
// the same keys differently in the prompt and in the document.
const line_keys = [_]LineBinding{
    .{ escape, .cancel },
    .{ .ctrlChar('['), .cancel },
    .{ .{ .code = .enter }, .submit },
    .{ .{ .code = .backspace }, .backspace },
    .{ .ctrlChar('h'), .backspace },
    .{ .ctrlChar('d'), .delete_forward },
    .{ left, .left },
    .{ right, .right },
    .{ home, .home },
    .{ end, .end },
    .{ .ctrlChar('b'), .left },
    .{ .ctrlChar('f'), .right },
    .{ .ctrlChar('a'), .home },
    .{ .ctrlChar('e'), .end },
    .{ .altChar('b'), .word_back },
    .{ .altChar('f'), .word_forward },
    .{ .altChar('d'), .erase_forward },
    .{ .ctrlChar('w'), .erase_back },
    .{ .ctrlChar('u'), .erase_start },
};

const insert_line_keys = blk: {
    var bindings: [line_keys.len]Binding = undefined;
    for (line_keys, 0..) |binding, i| {
        bindings[i] = bind(binding[0], switch (binding[1]) {
            .submit => &.{newline(.split)},
            .cancel => &.{enter(.normal)},
            .backspace => &.{edit(.backspace)},
            .delete_forward => &.{.{ .buffer = .{ .erase = .character_forward } }},
            .left => move(.{ .left = 1 }, false),
            .right => move(.{ .right = 1 }, false),
            .home => move(.line_start, false),
            .end => move(.line_break, false),
            .word_back => move(.word_back, false),
            .word_forward => move(.word_forward, false),
            .erase_forward => &.{.{ .buffer = .{ .erase = .word_forward } }},
            .erase_back => &.{.{ .buffer = .{ .erase = .word_back } }},
            .erase_start => &.{.{ .buffer = .{ .erase = .line_start } }},
        });
    }
    break :blk bindings;
};

/// In insert mode, characters the table doesn't bind are typed.
pub const default: Keymap = .{
    .normal = motions(false) ++ inserts(false) ++ shared ++ &[_]Binding{
        bind(escape, &.{.{ .view = .dismiss_matches }}),
        bind(.ctrlChar('['), &.{.{ .view = .dismiss_matches }}),
        bind(.char('d'), &.{ yank, edit(.delete) }),
        bind(.altChar('d'), &.{edit(.delete)}),
        bind(.char('y'), &.{yank}),
        bind(.char('p'), &.{.{ .registers = .{ .paste = .after } }}),
        bind(.char('P'), &.{.{ .registers = .{ .paste = .before } }}),
        bind(.char('R'), &.{.{ .registers = .replace }}),
        bind(.char('v'), &.{enter(.select)}),
    },
    // As in Helix, yanking, deleting, pasting and replacing leave select
    // mode.
    .select = motions(true) ++ inserts(true) ++ shared ++ &[_]Binding{
        bind(.char('d'), &.{ yank, edit(.delete), enter(.normal) }),
        bind(.altChar('d'), &.{ edit(.delete), enter(.normal) }),
        bind(.char('y'), &.{ yank, enter(.normal) }),
        bind(.char('p'), &.{ .{ .registers = .{ .paste = .after } }, enter(.normal) }),
        bind(.char('P'), &.{ .{ .registers = .{ .paste = .before } }, enter(.normal) }),
        bind(.char('R'), &.{ .{ .registers = .replace }, enter(.normal) }),
        bind(.char('v'), &.{enter(.normal)}),
        bind(escape, &.{enter(.normal)}),
        bind(.ctrlChar('['), &.{enter(.normal)}),
    },
    .prompt = &line_keys,
    .picker = &.{
        .{ up, .up },
        .{ down, .down },
        .{ .ctrlChar('p'), .up },
        .{ .ctrlChar('n'), .down },
        .{ .ctrlChar('u'), .page_up },
        .{ .ctrlChar('d'), .page_down },
    },
    .insert = &insert_line_keys ++ &[_]Binding{
        bind(.ctrlChar('s'), &.{.{ .view = .checkpoint }}),
        bind(.{ .code = .tab }, &.{edit(.typeAtCursor("\t"))}),
        bind(up, move(.{ .visual_up = 1 }, false)),
        bind(down, move(.{ .visual_down = 1 }, false)),
        bind(.ctrlChar('p'), move(.{ .visual_up = 1 }, false)),
        bind(.ctrlChar('n'), move(.{ .visual_down = 1 }, false)),
    },
};

test "the default keymap binds each key once per table" {
    const tables = [_][]const Binding{ default.normal, default.select, default.insert };
    for (tables) |bindings| try expectDistinct(bindings);
}

fn expectDistinct(bindings: []const Binding) !void {
    for (bindings, 0..) |a, index| {
        for (bindings[index + 1 ..]) |b| try std.testing.expect(!a.key.eql(b.key));
        switch (a.then) {
            .table => |nested| try expectDistinct(nested),
            .actions => {},
        }
    }
}
