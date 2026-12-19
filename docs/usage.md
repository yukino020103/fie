# Using fie

[Startup and screen](#startup-and-screen) · [Modes and movement](#modes-and-movement) · [Line editing](#line-editing) · [Literal search](#literal-search) · [Buffer commands](#buffer-commands) · [Buffer picker](#buffer-picker) · [File picker](#file-picker)

## Startup and screen

Without arguments fie opens an empty scratch buffer. Pass multiple UTF-8 files to open them in order
and focus the first. Duplicate paths reuse a buffer. A missing file starts
empty and is created on the first write. If opening any file fails, fie
reports its path and exits before entering terminal mode. See `fie --help`.

- The [gutter](../src/tui/renderer.zig) shows the primary cursor's absolute
  line number and the distance in document lines to every other line,
  including in insert mode. `↪` marks a wrapped continuation. The focused
  line is underlined unless selecting or using multiple cursors.
- The status line shows the mode, path, `[+]` for unsaved edits, selection
  count, one-based document line and display column, and line endings.
  It stays on the second row from the bottom. Prompts and messages share
  the last row; messages last until the next input. On a two-row screen
  they replace status, and on a one-row screen they replace text.

### Recovering unsaved text

On POSIX, fie writes private recovery files for dirty buffers, including
scratch buffers. Look under `$XDG_STATE_HOME/fie/recovery` or, by default,
`~/.local/state/fie/recovery`. Each session has a separate `session-*`
directory containing `<buffer-number>.fie` checkpoints. Set
`FIE_RECOVERY_DIR` to an absolute path to choose a different directory.
These files contain **unencrypted text**, possibly including deleted
text. To disable recovery for sensitive work, use `FIE_RECOVERY_DIR='' fie`.

After a crash, open a checkpoint with `fie --recover path/to/1.fie`.
This creates an **unsaved scratch buffer**. Inspect it and use `:w new-path`
to save a separate copy. Neither the original file nor the checkpoint
is overwritten. Delete the old checkpoint yourself once you're done.
Recovery restores text, not undo history, selections or file settings.

The target is at most one second of lost edits with healthy I/O, not a
guarantee. A crash before the first checkpoint can lose all changes.
Slow storage or a long command can delay a checkpoint. Save explicitly
if fie reports lag or a write failure. A normal quit, including `:q!`,
cleans up this session's checkpoints. See [recovery](buffers.md#recovery).

## Modes and movement

Press `i` to insert, `Esc` for normal mode and `v` to select. Move with
`h`, `j`, `k`, `l` or the arrows. Use `u` to undo and `U` to redo.
See the [keymap](../src/keymap.zig) for all default bindings.

- **Three modes: normal, insert and select.** Select mode is normal mode
  whose motions extend. Entering insert mode opens an undo step for the
  view's selection set and leaving it closes the step, so a typing session
  undoes at once; `Ctrl-s` in insert mode closes the step and opens another.
  Undo restores the selections as they were when the step's first edit
  was made.
- **`j` and `k` move by document line; `Alt-j` and `Alt-k` by visual row.**
  Both take counts in normal and select modes and extend in select mode.
  Down and Up move by visual row in all three modes.
- **Multiple cursors:** in normal or select mode, `C` adds a cursor on
  the line below the primary and `Alt-C` adds one above. The new cursor
  becomes primary and keeps the desired display column across short
  lines. A count repeats the addition until a boundary or collision.
  `,` keeps just the primary; `Alt-,` removes it if another remains.
  Cursor changes alone don't enter undo history.
- **`Ctrl-u` and `Ctrl-d` scroll up and down half a page** in normal and
  select modes. They move each cursor by half the text height in visual
  rows, rounded down but at least one. Counts multiply that distance.
  Select mode extends. The primary cursor keeps its screen row where
  document boundaries and scroll margins allow. These commands require
  a nonempty viewport. In insert mode and prompts `Ctrl-u` still deletes
  back to the start.
- **`zz`, `zt` and `zb` scroll the primary cursor's row to the center, top
  or bottom** of the viewport in normal and select modes, without moving
  any cursor. They keep the [scroll margin](display.md#viewport) and
  stop at the first line or when the last line reaches the bottom margin.
  Counts are ignored. These commands require a nonempty viewport.
- **Insert mode types at each block cursor,** as Helix does. The arrows
  move the cursor. `Ctrl-n` and `Ctrl-p` move down and up one visual row,
  just like Down and Up, including within a wrapped line. `Ctrl-f` and
  `Ctrl-b` move by character. The keys into
  insert mode place the cursors first: `i` turns each selection backward,
  so its cursor is on its first character; `I` puts a cursor on its line's
  first non-blank character, or its start on a blank line; `A` on its
  line's line break; `o` and `O` open a line below or above and select its
  line break, with one line per selection and a line break first after a
  last line without one; `c` deletes the selection. In select mode, `I`
  and `A` extend instead.
- **New lines inherit indentation.** Enter copies the spaces and tabs at
  the start of the line up to the cursor. If you split the indentation
  itself, the rest moves with the text. `o` copies the indentation of
  the last line in each selection and `O` that of the first. The cursor
  lands after the copied whitespace. Tab still inserts a literal tab.
- **Brackets pair in insert mode.** Typing `(`, `[` or `{` before
  whitespace, `)`, `]`, `}` or the end of the file inserts both brackets
  and puts the cursor between them. Elsewhere it inserts just the opener.
  Typing a closing bracket already under the cursor steps over it.
  Between adjacent matching brackets, Backspace deletes both and Enter
  opens a line between them, even for pairs already in the file. The
  closing bracket keeps the line's indentation. The new line gets one
  extra tab if that indentation contains a tab, otherwise four extra
  spaces. Each cursor acts independently. Prompts and pasted text stay
  literal.
- **`a` types after each selection's text.** It points each selection
  forward and takes in the character after it, so typed text goes inside
  the selection; leaving insert mode gives that character back. A
  non-empty last selection that ends the text first gets a line break
  after it to take in, which joins the typing session's undo step.
- **Counts follow Helix.** In normal and select mode a digit that isn't
  bound adds to a count, and `0` only continues one. Each action decides
  what a count means: moves by characters, lines or words and line
  selection multiply by it, `gg` takes it as the line to go to, undo and
  redo repeat, and [searches](#literal-search) count occurrences.
- **Unbound keys.** In insert mode, an unbound character without Ctrl or
  Alt is typed. Any other unbound key cancels a count, prefix or register
  and does nothing else.
- **`"` chooses a register for the next key.** The character typed after
  `"` names the register the next key's actions use, `"` by default.
  Digits on either side form one count: `3"ap` and `"a3p` paste three
  times, `2"a3p` pastes 23 times. A non-character register name cancels
  both the count and the register.
- A bracketed terminal paste is literal text, not keystrokes. It inserts
  at each cursor in insert mode, goes after each selection in normal mode,
  and replaces selections in select mode. It leaves registers alone.
  Pasting into the prompt doesn't run a command. Pasted text that is not
  valid UTF-8 is ignored with a notice; the document, and any open prompt,
  search or picker with its query, cursor and selection, stay as they were.

See [Registers](buffers.md#registers) for yank, delete, paste and replace.

## Line editing

The [command and search prompts](../src/tui/prompt.zig) and insert mode share these
[default bindings](../src/keymap.zig). In a document, line boundaries are
logical, not soft wraps. In the prompt, Home and End address the whole
input. Pasting inserts at the cursor without running commands.

| Key | Action |
|---|---|
| `Left` / `Ctrl-b`, `Right` / `Ctrl-f` | Move one Unicode character back or forward |
| `Home` / `Ctrl-a`, `End` / `Ctrl-e` | Move to the start or end |
| `Alt-b`, `Alt-f` | Move back or forward one word |
| `Ctrl-w`, `Alt-d` | Delete back or forward one word |
| `Ctrl-u` | Delete back to the start |
| `Backspace`, `Ctrl-h` | Delete the preceding character, or both brackets of an empty pair in insert mode |
| `Ctrl-d` | Delete the character at the cursor, including a line break in insert mode |
| `Esc`, `Ctrl-[` | Cancel the prompt or leave insert or select mode |

Word commands skip adjacent whitespace, then take one run of the same
[character class](../src/document.zig), never crossing LF. For `foo.bar`,
`Alt-f` stops after `foo`, then after `.`, then after `bar`. Insert-mode
deletions act at every cursor and join the typing session's undo step.
Both pickers accept `Ctrl-h` to edit the query, but `Ctrl-d` still pages down.
Traditional terminals can send the same byte for `Ctrl-[` and `Esc`.

## Literal search

Matching is exact and case-sensitive, even across line breaks. Type the
text to find, then press Enter to select the match or Esc to cancel.
See [search implementation](architecture.md#literal-search) for the algorithm.

- **`/` and `?` preview matches as you type** in normal and select modes.
  [Each preview](../src/tui/search.zig) starts from the committed selections.
  `3/foo` previews the third following `foo`. In select mode the preview
  extends each selection through its match. In insert mode both keys
  type their characters.
- **Enter confirms; Esc or `Ctrl-[` cancels.** Cancellation restores the
  original scroll anchor, selections and highlighting without changing
  the remembered search. With no match, the original view returns and
  Enter leaves the prompt open for corrections. Enter on an empty prompt
  repeats the previous literal in the requested direction, or closes
  silently if there is no previous search.
- **Visible matches stay highlighted** after confirmation. Esc in normal
  mode hides them without forgetting the pattern. `n`, `N` and `*` show
  them again. The renderer streams overlapping occurrences including
  those crossing the screen edges. Selections and cursors take priority.
- **`*` remembers the primary selection literally and jumps forward.** A
  single character stays a single character. The editor shares the pattern
  between views, independently of registers. An empty selection or a
  failed allocation leaves the previous search intact.
- **`n` repeats the search, `N` reverses it once.** In normal mode the
  whole match is selected, pointing in the search direction. In select
  mode `n` and `N` extend from the anchor through the match. In insert
  mode all three keys type their characters.
- **Counts include overlapping matches.** Search orders matches by start
  byte, starting strictly beyond the current match's start or, for other
  selections, the block cursor. Each selection searches independently.
  Results are sorted and merged like other [motions](text.md#selections).
  Searching doesn't edit text or add undo steps.
- **Search wraps at either end of the file** and reports the wrap on the
  bottom row. A full cycle counts the matches so even very large counts
  need at most one more pass per selection. With no match, the selections
  stay unchanged.

## Buffer commands

- In normal or select mode, `:` opens the command prompt. `Enter` runs
  the command and `Esc` cancels. See [line editing](#line-editing) for
  movement and deletion keys.
- `[scratch N]` is an unnamed buffer. Use `:w notes.tex` or
  `:wq notes.tex` to give it a new file. Without a path, either command
  stays in the prompt with a space ready for the filename. Spaces within
  the path are literal; don't quote it. With a path, `:w path` and
  `:wq path` also work on a named buffer: the buffer moves to the new
  file and the old file is left as it was. The destination is never
  replaced: an existing file, directory or symlink (including a dangling
  one) is refused, as is a path open in another buffer, and missing
  parent directories are not created. Saving under a new name is the way
  out when the buffer's file can't be written, such as after a conflict,
  a path that now leads elsewhere, a dangling symlink or a missing
  directory.

[Commands](../src/command.zig) act on the current buffer unless given a
target. With several buffers, `[N]` before a filename is its stable buffer
number, not its position. Scratch labels always show their number. `#`
means the previously focused buffer; initially there is none.

In normal and select modes, `gn` and `gp` go to the next and previous
buffer. A count jumps directly in opening order, wrapping across the ends.
`ga`, `Ctrl-6` and `Ctrl-^` toggle the alternate buffer. With a count,
`Ctrl-6` and `Ctrl-^` go to that stable number instead: `3 Ctrl-6` is
`:b 3`. A full cycle keeps the previous alternate. A jump over several
buffers makes the starting buffer the alternate, not the last one skipped.

| Command | Action |
|---|---|
| `:e <path>` | Open or refocus a file, relative to the working directory or absolute. Spaces in the path are literal. |
| `:new` | Create a new scratch buffer. Keep the old one even if empty. |
| `:ls` | Open the [buffer picker](#buffer-picker), also bound to `Space b`. |
| `:bn`, `:bp` | Cycle forward or backward in opening order, wrapping at either end. |
| `:b 3`, `:b#` | Focus buffer 3, or toggle between the current and previous buffers. |
| `:bc`, `:bc 3`, `:bc #` | Close the current, numbered or previous buffer. `:bc#` also works. Refuse unsaved changes. |
| `:bc!`, `:bc! 3`, `:bc! #` | Discard changes in the targeted buffer only. |
| `:w`, `:wa` | Write the current buffer, or all modified buffers. |
| `:w!` | Overwrite the current buffer's file despite an external change; read-only files are still refused, and so is a path that now leads to another file. Takes no path. |
| `:reload`, `:rl` | Reload the current buffer's file; undoable with `u`, so it works on unsaved changes; refuses a deleted file, a path that now leads elsewhere and a non-regular file. |
| `:q`, `:q!` | Quit if every buffer is clean, or discard **all** unsaved changes. |
| `:wq`, `:wqa` | Write the current buffer or all modified buffers, then quit only if all are clean. |
| `:wq!` | Like `:w!`, then quit only if all buffers are clean. Takes no path. |

`:w`, `:wq`, `:wa` and `:wqa` refuse a file changed on disk since fie read or
wrote it, keeping the buffer's edits; use `:reload` to take the disk version;
see [File handling](buffers.md#file-handling).

Closing a hidden buffer leaves focus alone. Closing the final buffer exits.
Each view retains its own selections, mode, history in its buffer, and
[viewport](display.md#viewport). Returning after a resize reflows
the text at the new width. Registers and the search pattern remain shared.

Before `:wa` or `:wqa` writes anything, a modified scratch buffer takes
focus with `:w ` ready for its filename. Name it and repeat the original
command. Empty, unmodified scratch buffers don't block saving or quitting.
Writes proceed in opening order and stop at the first failure. Earlier
successful writes stand; the editor stays open.

## Buffer picker

Press `Space b` in normal or select mode, or run `:ls`. Type to
[fuzzy match](workspace.md#fuzzy-matching) paths or scratch labels. The
[picker](../src/tui/picker.zig) prefers basename matches and ignores ASCII
case. With an empty query or tied scores, the alternate buffer comes
first, then the others in opening order. Numbers are stable buffer ids;
`+` marks unsaved edits.

- `Ctrl-n` / `Ctrl-p` or Down / Up move through results. `Ctrl-d` /
  `Ctrl-u` move down / up half the visible list. `Ctrl-w` deletes the
  previous word. Other [prompt editing keys](#line-editing) still work.
- The preview shows the in-memory document near its cursor, including
  unsaved edits. Narrow terminals show only the list. Browsing leaves
  focus, alternate-buffer history, selections and scroll positions alone.
- Enter focuses the selected result. With no matches, Enter leaves the
  picker open. `Esc` or `Ctrl-[` cancels without switching buffers.

## File picker

Press `Space f` in normal or select mode to list files under the workspace
root. The [file picker](../src/tui/file_picker.zig) starts from the editor's
working directory. The root is the closest enclosing directory with a `.git`
or `.jj` marker, or the working directory when there is none. Hidden and ignored
entries are excluded. The popup shows the safe root path, a
`matches/discovered` count and scan status. `incomplete` means the walker
reported skipped directories; `error` means the walk failed. Both keep
the results already found. Hidden and ignored entries don't count as errors.
The pickers, status and messages display a literal backslash as `\\`,
invalid bytes and ASCII controls as `\xHH`, and invisible characters
as `\u{hex}`. For example, a newline displays as `\x0a`, distinct from
the literal characters `\\x0a`. These are display labels, not escapes
to type in a command. On wide terminals the selected file appears beside
the list.

- Typing filters and ranks paths with the same [fuzzy matcher](workspace.md#fuzzy-matching)
  and highlights the matched characters. `Ctrl-n` / `Ctrl-p` or Down / Up
  move through results, `Ctrl-d` / `Ctrl-u` move down / up half the visible
  list, `Ctrl-w` deletes the previous word, and the other
  [prompt editing keys](#line-editing) work as in the buffer picker.
- The popup updates while scanning. The best match stays selected as
  results arrive until you move; after moving, a rerank keeps the selected
  path, and editing the query returns to the best match. Partial results
  remain visible after a scan error, with the header showing `error`.
- The empty list distinguishes scanning, no visible files, no matching
  files and scan failure.
- Open files show unsaved edits near the cursor. Other files show a
  [preview](workspace.md#previews) from the beginning.
- Enter opens the selected path relative to the root, like `:e`. Browsing
  leaves the current buffer and focus alone. With no matches, Enter leaves
  the picker open. A selected path that has since disappeared still follows
  [Editor.open](architecture.md#editor): a missing file opens empty and
  is created on its first write.
- `Esc` or `Ctrl-[` cancels without opening anything. Closing the picker
waits for discovery and preview work to stop, so it can pause on slow
  filesystem operations or an in-progress parse.
