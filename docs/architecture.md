# Architecture

[Design principles](#design-principles) · [Editing flow](#editing-flow) · [Editor](#editor) · [Views and actions](#views-and-actions) · [Literal search](#literal-search)

## Design principles

The design goal is a fully functional, independent terminal text editor.
A graphical frontend should preserve the same editing semantics, keyboard
interaction and configuration, extending presentation and interaction
without removing terminal functionality.

An editing command either transforms selections or transforms the text
addressed by those selections.

An [action](../src/action.zig) is tagged by the target that carries it out.
A text transform acts on a buffer, a selection transform on a selection
set. Other targets include the view, editor and frontend. The design also
allows for viewport, workspace and agent-session actions.

## Editing flow

1. A [view](#views-and-actions) resolves keys in its current mode. The
   [editor](#editor) routes actions to the focused view and its buffer.
2. [Selections](text.md#selections) address the text to change. A
   [text transform](text.md#text-transforms) edits the UTF-8 document,
   recording byte offsets and row/byte-column points for each change.
3. The [buffer](buffers.md#buffer) updates the other selection sets,
   anchors and [syntax tree](syntax.md#syntax), and records undo history.
4. [Layout](display.md#text-layout) wraps logical lines into visual rows.
   The [viewport](display.md#viewport) reveals the primary cursor before
   the terminal draws the visible rows and syntax highlights.

## Editor

The implementation and tests live together in
[src/editor.zig](../src/editor.zig).

- **An `Editor` owns buffers independently of their paths.** `BufferId`
  numbers start at one and are never reused. `scratch` creates an unnamed
  plain-text buffer with no path entry. `saveAs` writes a buffer under a
  new path, naming a scratch buffer or moving a named one, re-keying the
  file lookup without changing its number or `ViewId`. The editor also
  owns the views, shared registers and search state, and language
  grammars. It borrows the I/O, the directory paths are relative to, and
  the keymap.
  It must stay in place after `init`, since its views point into it.
- **A file is opened once.** Files go by their absolute path: resolved,
  with symlinks followed, for a file that exists. For a missing file fie
  resolves the parent directory when it exists, otherwise it uses the
  absolute path. The buffer keeps this identity, and the editor's lookup
  borrows it. `open` returns the view of a file already open; otherwise
  it opens the file in its language, as a missing file opens empty, and
  makes a view with a cursor at its start. Either way that view is focused.
  When opening fails, nothing is opened.
- **One editor-managed view per buffer.** Reopening a buffer, including
  from a picker, focuses that view rather than cloning it. Browsing never
  changes the alternate. Standalone views and agent selection sets don't
  participate in focus or keep an editor buffer open.
- **Keys go to the focused view;** with no view, they do nothing. `save`
  saves a view's file.
- **A buffer goes with its last view.** `close` removes a view, and its
  buffer when no other view shows it. Closing a dirty buffer's last view
  fails with `UnsavedChanges` unless forced, as Helix's `:q` and `:q!`
  do. Closing the focused view returns to the previous one if still open,
  otherwise to its next neighbor in opening order, wrapping if necessary.
  Focusing the current view again doesn't change the previous view.

## Views and actions

The implementation and tests live together in [src/view.zig](../src/view.zig);
the keys are in [src/keymap.zig](../src/keymap.zig) and actions in
[src/action.zig](../src/action.zig).

- **A `View` owns one selection set in a borrowed buffer.** `init` adds the
  set and `deinit` removes it. Agents use the buffer directly and have no
  view.
- **Keys go through the current mode's table.** `View.resolve` returns a
  literal character or an action list with its count and register. A
  pending prefix such as `g` waits for another key. `Editor.handle`
  resolves a binding once and runs the actions in order until one fails.
  Earlier actions stand. Each action targets the view focused at that
  step; a visual motion gets that view's current geometry from the
  frontend. Opening a picker ends the binding: remaining actions don't
  run behind it. Prompts and pickers keep their own input tables while
  they hold focus. A standalone view cannot execute editor actions.
- **Visual movement needs geometry.** Callers supply the
active viewport in `action.Context`, or just `text_width` for visual
  motions without scrolling. Without a width, visual motions return
  `LayoutUnavailable`; logical motions still work.

See [Modes and movement](usage.md#modes-and-movement) for key behavior.

## Literal search

[`search.Literal`](../src/search.zig) owns a nonempty UTF-8 pattern and
prepares KMP prefix tables for both directions. `find` returns the first
forward or last backward match wholly inside a half-open byte range, or
`null`. Matching is exact and case-sensitive, including across line and
rope leaf boundaries. Searches borrow chunks without copying the document
or allocating. Matching takes linear byte comparisons plus one rope lookup
per visited chunk.

See [Literal search](usage.md#literal-search) for preview and repeat behavior.
