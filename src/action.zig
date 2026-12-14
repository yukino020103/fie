const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const Mode = @import("view.zig").Mode;

/// Geometry supplied by the caller for this key or action, not kept on
/// the view. Zero means no layout is available.
pub const Context = struct {
    text_width: usize = 0,
};

/// What a key, a command palette entry or an agent asks fie to do, tagged by
/// the target that carries it out. Each target's owner handles its own
/// kind; today that is `View`, which owns a selection set in a buffer.
pub const Action = union(enum) {
    /// The buffer, at the view's selection set.
    buffer: BufferAction,
    /// The view's selection set.
    selections: SelectionTransform,
    /// The view.
    view: ViewAction,
    /// The register the view chose, `"` by default: yank fills it from the
    /// view's selections, and paste and replace edit the buffer there with
    /// its values.
    registers: RegisterAction,
    /// The last literal search shared by the editor's views.
    search: SearchAction,
};

pub const SearchAction = enum { selection, next, previous };

pub const RegisterAction = union(enum) {
    /// Copy each selection's text into the register, one value each.
    yank,
    /// Insert the register's values after or before the selections.
    paste: Paste,
    /// Replace each non-empty selection's text with the register's values.
    replace,
};

pub const Paste = enum { after, before };

pub const BufferAction = union(enum) {
    edit: TextTransform,
    erase: transform.Erase,
    undo,
    redo,
};

pub const ViewAction = union(enum) {
    dismiss_matches,
    enter_mode: Mode,
    /// In insert mode, end the undo step and start another.
    checkpoint,
    /// Take the next key's character as the register for the next key's
    /// actions.
    await_register,
    /// Make every selection take in the character after it, so insert mode
    /// types after its text; leaving insert mode gives the character back.
    /// A non-empty last selection that ends the text first gets a line break
    /// after it to take in.
    append,
};
