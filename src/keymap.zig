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

/// One table of bindings per mode.
pub const Keymap = struct {
    normal: []const Binding,
    insert: []const Binding,
    select: []const Binding,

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
        bind(.char('o'), &.{ enter(.insert), edit(.{ .address = .next_line, .text = .{ .one = "\n" }, .placement = .select_inserted }) }),
        bind(.char('O'), &.{ enter(.insert), edit(.{ .address = .line_start, .text = .{ .one = "\n" }, .placement = .select_inserted }) }),
    };
}

const yank: Action = .{ .registers = .yank };

/// Bindings normal and select mode share.
const shared: []const Binding = &.{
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
};

/// Helix's keys for what fie can do so far. In insert mode, characters the
/// table doesn't bind are typed.
pub const default: Keymap = .{
    .normal = motions(false) ++ inserts(false) ++ shared ++ &[_]Binding{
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
    },
    .insert = &.{
        bind(escape, &.{enter(.normal)}),
        bind(.ctrlChar('s'), &.{.{ .view = .checkpoint }}),
        bind(.{ .code = .backspace }, &.{edit(.backspace)}),
        bind(.{ .code = .enter }, &.{edit(.typeAtCursor("\n"))}),
        bind(.{ .code = .tab }, &.{edit(.typeAtCursor("\t"))}),
        bind(left, move(.{ .left = 1 }, false)),
        bind(right, move(.{ .right = 1 }, false)),
        bind(up, move(.{ .visual_up = 1 }, false)),
        bind(down, move(.{ .visual_down = 1 }, false)),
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
