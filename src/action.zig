const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const Mode = @import("view.zig").Mode;

/// Geometry borrowed for this key or action, never retained by the view.
/// A caller without a viewport can still supply a width for visual motions.
pub const Context = struct {
    viewport: ?*@import("viewport.zig").Viewport = null,
    text_width: usize = 0,

    pub fn width(self: Context) usize {
        return if (self.viewport) |vp| vp.width else self.text_width;
    }
};

/// What a key, a command palette entry or an agent asks fie to do, tagged by
/// the target that carries it out. A binding can mix focus changes and
/// operations on the newly focused view.
pub const Action = union(enum) {
    editor: EditorAction,
    /// Ask the frontend to present open buffers without changing focus.
    buffer_picker,
    /// Ask the frontend to find and open a workspace file.
    file_picker,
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

pub const EditorAction = enum {
    next_buffer,
    previous_buffer,
    alternate_buffer,
    /// Without a count, alternate. With a count, use the stable buffer id.
    alternate_or_number,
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
    /// Add `count` cursors a line below or above the primary selection,
    /// copying its logical column and goal.
    add_cursor: @import("layout.zig").Direction,
};

/// Kinds of indented line break `ViewAction.newline` inserts.
pub const Newline = enum { split, above, below };

pub const ViewAction = union(enum) {
    half_page: @import("layout.zig").Direction,
    /// Scroll so the primary cursor's row sits at the center, top or bottom
    /// of the viewport, within the scroll margins.
    align_cursor: @import("viewport.zig").Alignment,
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
    /// Insert an indented line break: `split` at each block cursor,
    /// `above` before each selection's first line, or `below` after the
    /// line of each selection's last touched character.
    newline: Newline,
};
