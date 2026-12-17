# fie

fie is an early-stage project building a text editor. The long-term goal is
to combine the editor with coding agents. The architecture is not yet settled.

`Document` wraps the rope with byte-offset edits that keep the text valid
UTF-8. `Rope` and `Document` convert byte offsets to and from row/column
points, which Tree-sitter edits need. `Syntax` parses a document with
Tree-sitter and turns highlight query captures into non-overlapping
highlight spans. `Selections` hold a user's or agent's selections over a
document and follow its edits; `width` measures the columns text takes on
screen, which moving up and down keeps. Text transforms edit a document at
every selection and report the changes. A `Buffer` owns a document, its
syntax tree, selection sets and anchors, passes every edit's changes to
them, keeps an undo history, and opens and saves the document's file. A
`View` turns keys into actions through a keymap, in a mode, at its own
selection set in a buffer. `layout` wraps text into visual rows, and a
`Viewport` shows a window of those rows around a view's primary cursor.
`Registers` hold yanked text that views paste.
`Languages` choose a file's grammar by its extension. `discovery` lists
the visible files in a workspace. An `Editor` owns named and scratch
buffers, their views, the registers and the languages, and sends keys to
the focused view.

See the [prioritized TODO list](TODO.md) for proposed fixes and open decisions.

## Run fie

With Zig 0.17.1, run `zig build run -- src/editor.zig` or `zig build`
and then `./zig-out/bin/fie [file ...]`. Without arguments fie opens
an empty scratch buffer. Pass multiple UTF-8 files to open them in order
and focus the first. Duplicate paths reuse a buffer. A missing file starts
empty and is created on the first write. If opening any file fails, fie
reports its path and exits before entering terminal mode. See `fie --help`.

- Press `i` to insert, `Esc` for normal mode, `v` to select. Move with
  `h`/`j`/`k`/`l` or the arrows. `Ctrl-u` and `Ctrl-d` scroll up and
  down half a page. See [view behavior](#current-view-behavior)
  for logical and visual movement. `u` undoes and `U` redoes.
- `/` [searches forward](#literal-search), `?` backward. Type a literal,
  then press Enter to select the match or Esc to cancel. `*` searches
  for the primary selection, `n` repeats and `N` reverses once.
- In normal or select mode, `:` opens the command prompt. `Enter` runs
  the command and `Esc` cancels. See [line editing](#line-editing) for
  movement and deletion keys and [buffer commands](#buffer-commands)
  for opening, switching, saving and closing files.
- `[scratch N]` is an unnamed buffer. Use `:w notes.tex` or
  `:wq notes.tex` to give it a new file. Without a path, either command
  stays in the prompt with a space ready for the filename. Spaces within
  the path are literal; don't quote it. Once named, use `:w` or `:wq`
  without a path. A different name is not supported for a named buffer.
- A bracketed terminal paste is literal text, not keystrokes. It inserts
  at each cursor in insert mode, goes after each selection in normal mode,
  and replaces selections in select mode. It leaves registers alone.
  Pasting into the prompt doesn't run a command.
- The [gutter](src/tui/renderer.zig) shows the primary cursor's absolute
  line number and the distance in document lines to every other line,
  including in insert mode. `↪` marks a wrapped continuation. The focused
  line is underlined unless selecting or using multiple cursors.
- The status line shows the mode, path, `[+]` for unsaved edits, selection
  count, one-based document line and display column, and line endings.
  It stays on the second row from the bottom. Prompts and messages share
  the last row; messages last until the next input. On a two-row screen
  they replace status, and on a one-row screen they replace text.

## Buffer commands

[Commands](src/command.zig) act on the current buffer unless given a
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
| `:q`, `:q!` | Quit if every buffer is clean, or discard **all** unsaved changes. |
| `:wq`, `:wqa` | Write the current buffer or all modified buffers, then quit only if all are clean. |

Closing a hidden buffer leaves focus alone. Closing the final buffer exits.
Each view retains its own selections, mode, history in its buffer, and
[viewport](#current-viewport-behavior). Returning after a resize reflows
the text at the new width. Registers and the search pattern remain shared.

Before `:wa` or `:wqa` writes anything, a modified scratch buffer takes
focus with `:w ` ready for its filename. Name it and repeat the original
command. Empty, unmodified scratch buffers don't block saving or quitting.
Writes proceed in opening order and stop at the first failure. Earlier
successful writes stand; the editor stays open.

## Buffer picker

Press `Space b` in normal or select mode, or run `:ls`. Type to
[fuzzy match](#fuzzy-matching) paths or scratch labels. The
[picker](src/tui/picker.zig) prefers basename matches and ignores ASCII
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

## Line editing

The [command and search prompts](src/tui/prompt.zig) and insert mode share these
[default bindings](src/keymap.zig). In a document, line boundaries are
logical, not soft wraps. In the prompt, Home and End address the whole
input. Pasting inserts at the cursor without running commands.

| Key | Action |
|---|---|
| `Left` / `Ctrl-b`, `Right` / `Ctrl-f` | Move one Unicode character back or forward |
| `Home` / `Ctrl-a`, `End` / `Ctrl-e` | Move to the start or end |
| `Alt-b`, `Alt-f` | Move back or forward one word |
| `Ctrl-w`, `Alt-d` | Delete back or forward one word |
| `Ctrl-u` | Delete back to the start |
| `Backspace` | Delete the preceding character |
| `Esc`, `Ctrl-[` | Cancel the prompt or leave insert or select mode |

Word commands skip adjacent whitespace, then take one run of the same
[character class](src/document.zig), never crossing LF. For `foo.bar`,
`Alt-f` stops after `foo`, then after `.`, then after `bar`. Insert-mode
deletions act at every cursor and join the typing session's undo step.
Traditional terminals can send the same byte for `Ctrl-[` and `Esc`.

## Design principles

fie is a fully functional, independent terminal text editor. Its graphical
frontend is a strict functional superset, preserving the same editing
semantics, keyboard interaction and configuration while extending
presentation and interaction capabilities.

An editing command either transforms selections or transforms the text
addressed by those selections.

Above commands, an `Action` is tagged by the target that carries it out: a
buffer, a selection set, a view, and later a viewport, the editor, a
workspace, the frontend or an agent session. A text transform is the
action on a buffer, and a selection transform the action on a selection
set.

## Research notes

- [Modal editing across editors](docs/research/modal-editing.md): the
  modes, grammar, counts and transient states of Vim, Neovim, Helix,
  Kakoune and other modal editors, from their own documentation.

## Terminal backend

The executable uses the low-level [Vaxis](https://github.com/rockorager/libvaxis)
library pinned in `build.zig.zon`. The `fie` library does not import Vaxis.
The [application](src/tui/app.zig) opens the file before taking over the
terminal, dispatches events and reveals the cursor before drawing.

- [Terminal](src/tui/terminal.zig) owns the raw terminal, alternate screen
  and input reader. The application thread takes events, draws into the
  current cell grid and presents the frame. A resize replaces that grid.
- The [renderer](src/tui/renderer.zig) draws a document into a Vaxis
  window, wrapping at its visible width after the gutter. Drawing a
  smaller region leaves neighboring cells and the view's scroll anchor
  alone. The full-screen layout reserves status and prompt rows separately.
- Key presses become [fie keys](src/key.zig). Text containing several
  Unicode scalars and bracketed pastes arrive separately from key bindings.
  The application consumes borrowed text before asking for the next event.
- On POSIX, when Kitty keyboard disambiguation is active, Esc sends its
  own complete sequence. A lone escape byte starts an unfinished sequence.
  With traditional encoding, fie waits up to 25 ms for more input before
  treating that byte as an Esc key press.
- Keep the terminal in place from `init` through `deinit`. Deinitializing
  stops input, leaves the alternate screen and restores terminal settings.

## Current rope behavior

The implementation and tests live together in [src/rope.zig](src/rope.zig).

- **Rope edits use byte offsets.** `Rope` has no cursor; callers supply the
  offset or range for each edit.
- **Newlines and lines are different counts.** `Summary.lines` counts LF
  bytes; `Rope.lineCount()` adds one. An empty buffer has one line,
  and a trailing LF starts another empty line.
- **Points count rows by LF and columns by byte.** Both are zero-based, and
  a CR before an LF is the last column byte of its row. `offsetToPoint`
  and `pointToOffset` assert valid input. Each walks the tree at most twice
  and scans one leaf, so it takes O(log n) time.
- **Tree metadata follows the children.** Leaves hold byte chunks. Internal
  nodes cache left-subtree and total byte and LF counts, plus height. Byte
  lookup, point conversion, and AVL balancing rely on refreshing those
  caches after edits.
- **Failed pastes leave text unchanged.** The allocation-failure
  test covers a multi-chunk paste in the middle of the buffer. That path
  reserves join nodes before splitting the live tree.
- **Leaves can be read in place.** `chunkAt` returns the bytes from an
  offset to the end of its leaf. `chunkBefore` returns the bytes from
  the start of the preceding byte's leaf up to the offset, in source
  order. Any edit invalidates both borrowed slices.

The [build file](build.zig) wires up tests and a
[node allocation benchmark](src/bench/node_alloc.zig). The benchmark compares
pooled and direct node allocation; it does not measure editing speed. The
build also compiles the vendored Tree-sitter Zig grammar into the library
and exposes its highlight query as the `zig_highlights` import.

## Current document behavior

The implementation and tests live together in
[src/document.zig](src/document.zig).

- **Edits keep the text valid UTF-8.** Offsets are bytes and ranges are
  half-open. Initial and inserted text must be valid UTF-8, and every
  offset must fall on a code-point boundary.
- **One edit replaces a range.** `replace` swaps a range for new text in
  one edit; `insert` replaces an empty range and `delete` replaces with no
  text. An empty range with no text returns `null`. Any other edit
  advances `version` once, sets `dirty`, and returns a `Change`. `Change`
  gives the edit's start, old end and new end both as byte offsets and as
  points, the six values a Tree-sitter edit takes. It records the old end's
  point because removed text is needed to compute it afterwards. `Change`
  carries no text.
- **Failed edits leave the document unchanged.** This includes allocation
  failure and version overflow.
- **Slices are copies.** `slice` allocates with the caller's allocator, and
  the caller frees the result.
- **Point conversions check their input.** `offsetToPoint` returns
  `InvalidOffset` for an offset past the end or inside a code point.
  `pointToOffset` returns `InvalidPoint` for a missing row, a column past
  the row's LF or the end of the text, or a column inside a code point.
- **Movement steps over code points and lines.** `nextBoundary` and
  `previousBoundary` step over one code point. `lineAt` gives the line
  around an offset without its LF, and `firstNonBlank` its first byte that
  isn't a space or tab. They return `InvalidOffset` for an offset inside a
  code point or past the end.
- **Characters have classes for word motions.** `charAt` reads the code
  point at a boundary. `classOf` sorts code points into line break (LF),
  whitespace (space, tab, CR, VT, FF), word (ASCII letters, digits and `_`,
  and for now every code point outside ASCII), punctuation (the rest of
  printable ASCII), and other (the remaining ASCII control characters).
- **Line breaks are LF; `\r` is an ordinary character.** A file's line
  endings are converted when a `Buffer` opens and saves it (see
  [Current file behavior](#current-file-behavior)). The TUI converts
  `\r\n` in pasted text to LF before editing. `Document` itself doesn't
  normalize edits: an edit can still join a `\r` to an LF.

## Literal search

[`search.Literal`](src/search.zig) owns a nonempty UTF-8 pattern and
prepares KMP prefix tables for both directions. `find` returns the first
forward or last backward match wholly inside a half-open byte range, or
`null`. Matching is exact and case-sensitive, including across line and
rope leaf boundaries. Searches borrow chunks without copying the document
or allocating. Matching takes linear byte comparisons plus one rope lookup
per visited chunk.

- **`/` and `?` preview matches as you type** in normal and select modes.
  [Each preview](src/tui/search.zig) starts from the committed selections.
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
  Results are sorted and merged like other [motions](#current-selection-behavior).
  Searching doesn't edit text or add undo steps.
- **Search wraps at either end of the file** and reports the wrap on the
  bottom row. A full cycle counts the matches so even very large counts
  need at most one more pass per selection. With no match, the selections
  stay unchanged.

## Workspace file discovery

[`discovery.Walk`](src/discovery.zig) streams owned batches of paths
relative to the walk root on a worker thread started through a
[`Task`](src/task.zig) handle. Call `take()` from the UI thread; it returns a
batch, `pending`, or `done`. Release each batch with `deinit()`.
`cancel()` signals discovery to stop, closes the bounded result queue,
then joins the worker; it also releases unclaimed batches. Closing the
queue first wakes a producer that is blocked on a full queue.

`workspaceRoot` returns the nearest ancestor containing `.git` (including
a linked-worktree `.git` file) or `.jj`. Outside a repository it returns
the starting directory. The walk respects inherited Git ignore rules,
`.git/info/exclude`, `core.excludesFile`, `.ignore`, and nested ignore
files. Hidden entries are omitted. Symlinked directories are never
followed; symlinks to regular files are listed under their own path.

The worker calls the optional `Notify.wake` from its walk thread. Use it
to wake an event loop; drain results on the UI thread. Allocator, `Io`, and
notification context must be thread-safe and outlive the walk.

[`task.Task`](src/task.zig) is a small Zig concurrency wrapper around a
`std.Io` task. Its handle starts void-returning work with `start`,
reports completion without blocking through `isDone`, waits with `join`,
and requests cancellation before waiting with `cancelAndJoin`.
Cancellation is cooperative: `cancelAndJoin` requests cancellation and
waits, but does not itself wake a task blocked in code that never
observes cancellation. For that reason discovery keeps its own stop
flag and queue close before calling `join`, rather than relying on
`cancelAndJoin` to unblock its worker. The concurrency and task
execution details live in this module to keep compiler-upgrade
migration contained.

Discovery uses [zlob](https://github.com/dmtrKovalenko/zlob), pinned in
`build.zig.zon` to `dc8b987`. It is a deliberate dependency for fast first
results and full workspace discovery. Local comparisons with Git-backed
discovery showed lower first-batch latency and total walk time. Keep other
helpers dependency-free when practical. Debug builds compile zlob as
ReleaseSafe. Binaries that include zlob must carry its MIT notice, kept in
[LICENSES/zlob.txt](LICENSES/zlob.txt).

## Fuzzy matching

[`fuzzy.Matcher`](src/fuzzy.zig) ranks candidate strings independently
of [literal document search](#literal-search). It doesn't open files or
change selections. Compile a query with `setQuery`, call `score` for each
candidate, then call `positions` for the results that need highlighting.

- **Match in order.** A query matches a subsequence of Unicode scalars.
  ASCII letters ignore case unless `case_sensitive` is set. Other scalars
  match exactly, without normalization. Invalid UTF-8 is rejected. An empty
  query scores zero for every valid candidate; a miss returns `null`.
- **Higher scores rank first.** Consecutive matches, exact case, path and
  word starts, and lowercase-to-uppercase transitions earn bonuses. Opening
  a gap costs more than extending it. `prefer_basename` rewards matches
  after the last `/` or `\`. On equal scores within a candidate prefer the
  earliest end, then closer preceding matches. Candidate ordering on ties
  is up to the caller.
- **Offsets refer to the original UTF-8.** `positions` returns the same
  score and fills one byte offset per query scalar. Provide `queryLen()`
  slots or more. The matcher reuses working storage and borrows candidates
  only for the duration of each call.
- **Bounded scoring.** Reject misses in a linear pass. When query scalars
  times candidate bytes is at most 65,536, use optimal dynamic programming
  with one rolling row; only `positions` needs a traceback table (at most
  128 KiB). Above that budget, score the earliest greedy alignment in
  linear time instead. This can change ranking, not whether an item matches.

## Current highlight ids

The ids and tests live in [src/highlight.zig](src/highlight.zig).

- **Ids don't depend on a language or a theme.** `HighlightId` tags are
  nvim-treesitter's standard highlight capture names, plus the parents
  `punctuation`, `markup` and `diff`.
- **Capture names fall back by dotted prefix.** `fromCaptureName` returns
  the id for the longest prefix that names one, so `keyword.storage` maps
  to `keyword`. A name with no such prefix, such as `spell`, maps to null.
- **Every dotted id has a parent id.** `parent` drops the last segment,
  and the build fails if that parent is not an id.
- **A `Highlight` is a byte range with one id.** The range is a
  `document.Range`.

## Theme and syntax colors

The [built-in theme](src/theme.zig) uses the
[Tokyo Night Night palette](https://github.com/folke/tokyonight.nvim).
The TUI keeps the terminal background behind text, empty space, the gutter,
the command prompt and the status line. Set transparency or a background
image in the terminal itself. The mode uses bold colored text, not a badge.
The solid variant `tokyoNight(true)` supplies `#1a1b26` as the base
background when constructing a theme in code.

- **Syntax colors follow highlight names.** The nearest defined dotted
  ancestor supplies the entire style when a name has none. Unspecified
  colors fall back to the text style, then to the frontend default.
  The [renderer](src/tui/renderer.zig) queries the visible byte range once
  per document redraw for a buffer with syntax, including partially visible
  tokens. With a dedicated prompt row, opening, editing and cancelling the
  command prompt redraw just that row.
- **Known performance issue:** even a cursor-only redraw repeats the
  highlight query when the document and visible byte range haven't changed.
  Keep the current behavior for now. If profiling shows a navigation cost
  worth addressing, consider reusing the last exact range in `Syntax`,
  invalidating it on edits. This would not speed up the first frame.
- **Decorations layer over syntax.** The focused-line underline leaves
  token colors intact. A selection changes the background, preserving
  syntax colors where distinguishable. Block cursors take precedence.
- **Terminal colors** are [converted at startup](src/tui/theme.zig).
  Use RGB when detected, otherwise the 256-color palette for a `256color`
  terminal or the basic 16 colors. Set `NO_COLOR=1` to use attributes
  instead of colors for selection and cursor visibility.

## Current syntax behavior

The implementation and tests live together in [src/syntax.zig](src/syntax.zig).
The tests use the vendored Zig grammar and its highlight query.

- **A `Grammar` is one language and its highlight query.** Documents in
  that language share it. Each capture maps to a `HighlightId` through
  `fromCaptureName`; captures with no id, such as `@spell`, are ignored.
- **fie checks predicates; Tree-sitter does not.** `Grammar.init` accepts
  `#eq?`, `#any-of?` and `#lua-match?` on one capture. It accepts and
  ignores `#set!`, so `priority` has no effect. Any other predicate or
  directive fails with `UnsupportedPredicate`.
- **`#lua-match?` supports part of Lua's pattern syntax.** Literal bytes,
  `[...]` sets with ranges, `*` and `+`, and `^` and `$` anchors work as in
  Lua: a repeat tries the longest run first, and an unanchored pattern
  matches anywhere. Anything else fails with `UnsupportedPattern`.
- **`Syntax` follows edits.** `init` parses the whole document and records
  its version. After each edit, and before the next, `edit` takes the
  edit's changes in the order they were made, updates the tree for each,
  and reparses once, reusing the parts the edits didn't touch. Changes that
  don't lead from the tree's version to the document's are a caller bug,
  and `highlights` asserts the tree is at the document's version.
- **Tree-sitter reads the rope in place.** Every chunk it gets holds whole
  code points: a code point that leaves split is copied whole, because
  Tree-sitter lexes a cut-off code point as invalid bytes.
- **Documents stay under 4 GiB.** Tree-sitter offsets are 32-bit, so `init`
  and `edit` fail with `DocumentTooLarge` past that. A failed `edit` leaves
  the tree at the old version, and the `Syntax` can only be deinitialized.
- **Highlights don't overlap.** `highlights` returns the spans in a range,
  sorted and cut to the range, with adjacent spans of the same id merged.
  A node inside another wins over it. On the same byte range the later
  pattern in the query wins, as nvim-treesitter queries expect. A range
  past the end fails with `InvalidRange`.
- **Zig allocators don't track Tree-sitter memory.** The parser, tree,
  query and cursor allocate with Tree-sitter's libc allocator.

## Current language behavior

The implementation and tests live together in
[src/language.zig](src/language.zig).

- **Languages are compiled into fie.** Each has a name, the file
  extensions that mark its files, its Tree-sitter language and its
  highlight query. Today there is only Zig, for `zig` and `zon` files, as in
  Helix; the grammar parses a ZON file with an error, so its highlighting
  is approximate.
- **A file's language goes by its extension,** the part after the last dot
  of its name, compared exactly: `MAIN.ZIG` has no language, and neither
  has a name whose only dot starts it, such as `.zig`.
- **Grammars are compiled on first use and kept.** `Languages` compiles a
  language's grammar the first time a file needs it and shares it with
  every later one, until `deinit`; a failed compilation keeps nothing. Each
  grammar is allocated on its own, so buffers can borrow it.

## Current display width behavior

The implementation and tests live together in [src/width.zig](src/width.zig).
Its tables, [src/width_table.zig](src/width_table.zig), are generated by
[tools/gen_width.zig](tools/gen_width.zig) from the Unicode Character
Database's `EastAsianWidth.txt` and `DerivedGeneralCategory.txt`, version
18.0.0.

- **A code point takes 0, 1 or 2 columns.** Combining marks and format
  characters (general categories Mn, Me and Cf) take 0. East Asian Wide and
  Fullwidth characters, which include most emoji and the unassigned code
  points that default to wide, take 2 unless they also take 0. Everything
  else takes 1, control characters included, as in Helix, so they stay
  visible and editable. Widths go by code point: a cluster of several, such
  as a flag or a family emoji, takes the sum of theirs.
- **A tab runs to the next tab stop.** `column` counts the columns before a
  character on its line, where a tab runs to the next multiple of the
  buffer's tab width, 4 by default as in Helix. `offsetAtColumn` gives the
  character covering a column, never one of zero width, or the line's end
  on a line too short. Both scan the line from its start.

## Current text layout behavior

The implementation and tests live together in [src/layout.zig](src/layout.zig).

- **Soft wrapping leaves the document unchanged.** `LineLayout` takes a
  line from `Document.lineAt`, the available text width and the buffer's
  tab width. Each `next` gives one visual row: its source byte range,
  virtual indentation, occupied width including that indentation, and
  whether it continues the line or ends it (a row can do both). The
  iterator borrows the document until the next edit and allocates nothing.
- **Wrap before the first code point that doesn't fit.** A zero-width
  mark still fits on a full row. Tabs advance to stops measured from the
  start of the visual row, including virtual indentation. A character
  too wide even for an empty, unindented row displays as `�` in one
  column; `Options.displayChar` gives the character to display.
- **Continuation rows hang one tab width past the line's leading spaces
  and tabs**, capped at half the text width and reduced if needed to fit
  the first character. Virtual indentation contributes no source bytes.
- **The line break or end of the document needs a cursor position.**
  A line that fills its last row exactly gets an empty continuation row.
  An empty line occupies one row. At zero text width there are no rows.
- **Visual positions are relative to one document line.** At positive
  text width, `layout.position` locates a byte offset by zero-based visual
  row and column. The first character after a wrap belongs to the new
  row. A column counts the virtual indentation and the characters before
  the offset, so a zero-width mark can share a column with the next
  character.
- **`layout.offsetAtColumn` stays on the requested visual row.** Virtual
  indentation leads to the first character with width. All columns of a
  tab or wide character lead to its first byte. Past the text, the result
  is the last character with width on a non-final row, or the line break
  or end of text on the final row. A row without visible characters leads
  to the line break or end of text.
- **`layout.Rows` starts at the visual row containing a byte offset** and
  continues across document lines to the end of the text. Each row carries
  its zero-based document line number. An offset at a wrap belongs to the
  following row; LF and EOF belong to the final row of their line.
- **`layout.moveRows` moves up or down a count of visual rows** at positive
  text width, stopping at the first or last row. Moving up measures wrapped
  rows forward from document line starts, visiting each crossed line once
  and at most twice for the destination line. Neither operation allocates
  or keeps a document-wide index of wraps.

## Current viewport behavior

The implementation and tests live together in
[src/viewport.zig](src/viewport.zig).

- **Each viewport scrolls independently.** It registers a byte anchor
  at the start of its [buffer](#current-buffer-behavior) and removes it
  on `deinit`. The buffer must outlive the viewport. `visibleRows` starts
  with the [visual row](#current-text-layout-behavior) containing the
  anchor and stops at the viewport height or the end of the text.
- **`revealCursor` scrolls just enough to show the primary block cursor**
  of a view on the same buffer. It leaves `scrolloff` visual rows above
  and below the cursor where possible, defaulting to 5 and capped at
  `(height - 1) / 2` rounded down. Empty space below EOF counts toward
  the bottom margin. Scrolling changes neither selections nor history.
- **Resize by changing `width` and `height` before revealing the cursor.**
  These are text columns and rows, excluding the gutter and status line.
  Rewrapping keeps the same anchor byte unless revealing the cursor
  requires scrolling. At zero width or height there are no visible rows
  and revealing the cursor leaves the anchor alone.

## Current selection behavior

The implementation and tests live together in
[src/selection.zig](src/selection.zig).

- **Positions sit between bytes, and the cursor is a block.** A
  `Selection` has an `anchor` where it started and a `head` that moves,
  both byte offsets at code-point boundaries, and `range` gives the
  half-open selected bytes whichever way it points. A cursor is a selection
  one character wide. `cursor` gives the character the block covers: the
  one before `head` when the selection points forward, else the one at
  `head`.
- **Selections live outside `Document`.** Each user or agent keeps its own,
  and every `Change` must be mapped through all of them.
- **Selections follow edits they didn't make.** `map` takes one edit's
  changes and maps every offset through each in order. It leaves offsets
  before an edit alone, and the start of removed text too, and shifts
  offsets at or after the end of removed text, so a selection that ended
  where replaced text ended now ends after the new text. An offset inside
  removed text moves to the start of what replaced it. At a pure insertion
  point, an empty selection stays before the inserted text, and a non-empty
  one never grows from text inserted at its edges, so a block cursor stays
  on its character. Direction is kept.
  Widening and merging run once, after the last change. The text transform
  that made the edits places its own selections itself.
- **Mapping takes time linear in selections and changes** for each run of
  changes made back to front, as a text transform makes them, or front to
  back, as undoing one replays them. Every change starting a new run costs
  one more pass over the selections.
- **`Selections` is a sorted set with a primary.** It holds at least one
  selection, sorted by start. Selections that overlap merge, and so do
  selections that touch when one is empty; non-empty selections that touch
  stay apart. As in Helix, a merged selection points backward only when
  every selection merged into it does; otherwise it points forward. `add`
  makes the new selection the primary, and the primary stays on whatever
  it merges into. When selections out of order are sorted again, those
  with the same start go by end, so an empty one merges into the selection
  whose end it touches whatever order they had.
- **Every selection is at least one character wide.** The exception is an
  empty selection at the end of the text, where no character follows; an
  empty document has only that. `init`, `add`, `map` and `move` widen an
  empty selection over the next character before merging, so a cursor that
  an edit collapses onto another selection's edge stays a separate cursor.
- **Motions move the block cursor.** `left` and `right` step a count of
  characters across line breaks and stop at the start and end of the text.
  `line_start` goes to the line's first byte, `line_end` to its last
  character or, on an empty line, its line break, and `first_non_blank` to
  its first byte that isn't a space or tab, leaving a blank line's selection
  alone, where `first_non_blank_or_line_start` goes to the line's start.
  `line_break` goes to the line's line break, or to the end of the text on
  a last line without one. `line_number` goes to the start of a line
  counted from 1, and `last_line` to the start of the last line; both stop
  on the last line that holds something, so, as in Helix, an empty line
  after a final line break is never a target, and a number past the end
  gives the last line. Without extending, the result is a cursor on the
  target. Extending keeps the anchor's character selected: when the head
  crosses the anchor, the anchor moves to the other side of its character.
- **Vertical motions count document lines or visual rows.** `up` and
  `down` measure columns from the start of the document line, landing
  on its line break if it is too short. `visual_up` and `visual_down`
  follow [wrapped rows](#current-text-layout-behavior), including hanging
  indentation. A count stops at the first or last row. If there is no
  visual row in the requested direction, the selection stays as it is.
  Neither kind of motion extends onto an empty final document line.
- **Each selection keeps a goal column** so a vertical motion returns to
  that column past shorter rows. Switching between logical and visual
  movement, or changing the text width for visual movement, sets a new
  goal from the block cursor's current column. Flipping and widening keep
  the goal; other motions, mapping through an edit and merging drop it.
- **Word motions select what they move over,** as Helix's do: to the next
  word's start, the next word's end, or back to a word's start, a count of
  times, stopping at either end of the text. A word boundary is where the
  character class changes; long words treat words and punctuation as one
  class. A motion skips line breaks first and then starts its selection
  after them. Extending moves the block cursor to the block cursor of what
  the motion selected. A selection whose head is already at the end of the
  text, or for a backward motion at its start, stays put while another may
  move past it, so selections are sorted again after a motion, then merged.
- **Other selection transforms.** Selecting lines takes the whole lines a
  selection touches, line breaks included, pointing forward, and adds the
  next line when it already holds whole lines; a count adds more lines.
  Collapsing makes each selection a cursor on its block cursor's
  character, flipping swaps anchor and head, and selecting all leaves one
  selection over the whole text. Facing backward points each selection
  backward. Appending points each selection forward and takes in the
  character after it, where the text has one, so neighbours can merge;
  unappending gives a forward selection's last character back.

## Current editing behavior

The implementation and tests live together in
[src/transform.zig](src/transform.zig).

- **Two kinds of transform.** Following the design principle, a
  `SelectionTransform` changes selections and only reads the text; a
  `TextTransform` changes the text its selections address. Only text
  transforms are edits.
- **A text transform is an address, text and a placement.** At every
  selection it replaces the range its `address` gives with the selection's
  text: `selection` addresses the selection's own text, `start` and `end`
  the empty range at its start and end, `character_before` the character
  before its start, empty at the start of the text, `line_start` the start
  of its first line, `next_line` the start of the line after its last,
  `cursor` the empty range at its block cursor, before its last character
  when it points forward, and `character_before_cursor` the character
  before that, empty at the start of the text.
  After a last line without a line break, `next_line` is the end of the
  text, and the first selection there gets a line break before its text.
  The text is `one` for every selection, or `each`, one value per
  selection in order, where selections past the last value get the last.
  `delete` is the selection with no text, `delete_backward` the character
  before with no text, `insert(text)` the start with `text`, `backspace`
  the character before the cursor with no text, and `typeAtCursor(text)`
  the cursor with `text`. Text that isn't valid UTF-8 fails with
  `InvalidUtf8`, and `each` with no values fails with `EmptyText`, both
  before any edit; an empty range with no text changes nothing.
- **Edits go back to front.** An edit only shifts text after it, so each
  address uses its selection's offsets as they were; addresses must not
  overlap. Each replacement is one edit through a `Transaction`, which
  records each edit's `Change` and the text it removed and inserted.
  `Buffer` passes the changes to everything else that follows the
  document: other `Selections` through `map`, and `Syntax` through `edit`,
  which reparses once per edit.
- **By default, each selection keeps its own text.** For its own
  replacement, offsets at or after the end of the replaced range shift,
  other offsets at or before its start stay, and offsets inside it move to
  the end of the new text. Other selections' replacements move it as `map`
  does. So a deleted selection becomes a cursor on the character after it,
  text inserted at a selection's start goes before it and the next
  keystroke lands after it, text typed at a forward selection's block
  cursor goes inside it, before its last character, a selection whose text
  was replaced covers the new text, and a cursor at the end of the text
  stays at the end.
- **Or each selection selects its new text,** pointing the way it pointed,
  with the `select_inserted` placement. Other selections' new text at the
  same offset, as at the start of a shared line, comes before it in the
  order of the selections.
- **Selections are then sorted, widened and merged** as `Selections`
  requires: neighbouring cursors that delete each other's characters
  merge. Placing them takes time linear in selections and edits.
- **A failed edit keeps what it changed.** When an edit fails, from
  allocation or version overflow, the edits before it stay, the
  transaction holds exactly those, every selection is placed for them, and
  the error is returned. Undo takes them back.

## Current buffer behavior

The implementation and tests live together in
[src/buffer.zig](src/buffer.zig).

- **A `Buffer` owns a document and everything that follows its edits.**
  That is its `Syntax` when it has a language, one selection set per
  view or agent, and independent anchors. Selection set ids and anchor
  ids are never reused; an unknown id is a caller bug. The `Grammar` is
  shared by every buffer in its language and must outlive them.
- **Anchors track byte positions at code-point boundaries.** Edits before
  an anchor shift it. Inserting exactly there leaves it before the new
  text; removing text containing it moves it to the start of the change.
  Undo and redo map anchors from their current positions rather than
  restoring old scroll positions.
- **Text changes through `edit`, `erase`, `undo` and `redo`.** `erase`
  combines overlapping insert-mode deletions before editing. `edit` takes a
  `TextTransform` and the id of the selection set it applies at, as one
  undo step. Even on partial failure, every other selection set and all
  anchors follow its changes and the syntax tree is updated before it
  returns. `select` applies a `SelectionTransform` to one set
  alone, changing no text and recording no history; so does
  `addSelection`.
- **A buffer with a language stays under 4 GiB.** `edit` fails with
  `DocumentTooLarge` before editing when the text it would add at every
  selection could grow the document past Tree-sitter's 32-bit offsets, so
  the tree never falls behind the document. A buffer without a language
  has no such limit, and no highlights.
- **One allocator.** A `Buffer` keeps the allocator it was given and uses
  it for the document, selection sets, anchors, transaction and history.

## Current history behavior

The implementation and tests live together in
[src/history.zig](src/history.zig), used by
[src/buffer.zig](src/buffer.zig).

- **One linear history per buffer.** Each entry is one undo step: the
  transactions of one or more edits and the selections of the set they
  were made at, before the first and after the last. A failed edit is
  recorded with what it changed. Save's added final line break is
  addressed by a cursor at the end of the text in a selection set of its
  own, and recorded as an entry with no author. A new entry discards what
  could be redone, and the history has no size limit.
- **A set's edits are one undo step each, or join an open step.**
  `beginStep` opens a step for a selection set and `endStep` closes it.
  While it is open, each `edit` at the set joins the newest entry if that
  entry holds the step's earlier edits; otherwise it starts a new entry
  that later edits join. Another set's edit, an undo or redo, and a save
  each split the step there: the step stays open, and the next edit starts
  a new entry. So an undo never stops partway through another set's edit,
  and undoing back to a save always reaches the saved text.
- **`undo` and `redo` act on the buffer's history**, whichever set made the
  edit, so undo also takes back an agent's edit. `undo` replays an entry's
  edits inverted, newest first; `redo` replays them in order. The entry's
  author gets back its selections from before or after it, every other set
  is mapped, and the tree follows. With nothing to undo or redo, nothing
  happens.
- **Recording can't fail after an edit.** `edit` reserves room in the
  history, or in the entry it joins, and copies the author's selections
  before editing. A replay that fails partway keeps what it replayed,
  which every set follows, as an entry of its own that undo takes back.
- **Undo and redo know the saved text.** The history remembers its
  position at the last save. Arriving back at it marks the document saved;
  an edit that discards it leaves the buffer dirty until the next save.

## Current file behavior

Line endings live in [src/file.zig](src/file.zig); opening and saving in
[src/buffer.zig](src/buffer.zig).

- **`Buffer.open` reads a whole file.** The file must be valid UTF-8, or
  opening fails with `InvalidUtf8` and no buffer is made. A missing file
  gives an empty buffer that `save` creates. The buffer borrows the
  directory handle it was opened in, which must stay open while it can
  save. `Buffer.init` makes a buffer with no file.
- **CRLF files are held with LF.** A file is CRLF when it has an LF and
  every LF follows a CR; its CRs before LFs are dropped on opening and put
  back on saving. A file with mixed endings is held as it is, its `\r`
  characters included, so it saves unchanged. A converted file's byte
  offsets differ from the file on disk by one per line.
- **Saving adds a missing final line break.** As in Helix, non-empty text
  that doesn't end with LF first gets one, as an edit that every selection
  set and the syntax tree follow; the file then gets it in its line ending.
- **Naming a scratch buffer never overwrites a path.** The first write
  refuses open paths, existing files, directories and symlinks, including
  dangling ones. It installs the temporary file atomically without
  replacement. Only success attaches the path and its language, preserving
  the buffer's identity, selections, scroll anchors and undo history.
  A failed write leaves it unnamed; as with an ordinary save, a final LF
  already added to the document remains undoable.
- **Saving replaces the file whole.** The text goes to a temporary file in
  the same directory, which then replaces the file, so a failed save leaves
  the file as it was and the buffer dirty. The file keeps its permissions;
  a new file gets the default ones. Through a symlink, the link's target is
  replaced and the link stays; saving through a symlink to a missing file
  fails. The file's owner and any hard links are not kept. A successful
  save marks the document saved.

## Current view behavior

The implementation and tests live together in [src/view.zig](src/view.zig);
the keys are in [src/keymap.zig](src/keymap.zig) and actions in
[src/action.zig](src/action.zig).

- **A `View` owns one selection set in a borrowed buffer.** `init` adds the
  set and `deinit` removes it. Agents use the buffer directly and have no
  view.
- **Three modes: normal, insert and select.** Select mode is normal mode
  whose motions extend. Entering insert mode opens an undo step for the
  view's selection set and leaving it closes the step, so a typing session
  undoes at once; `Ctrl-s` in insert mode closes the step and opens another.
  Undo restores the selections as they were when the step's first edit
  was made.
- **`j` and `k` move by document line; `Alt-j` and `Alt-k` by visual row.**
  Both take counts in normal and select modes and extend in select mode.
  Down and Up move by visual row in all three modes. Callers supply the
  active viewport in `action.Context`, or just `text_width` for visual
  motions without scrolling. Without a width, visual motions return
  `LayoutUnavailable`; logical motions still work.
- **`Ctrl-u` and `Ctrl-d` scroll up and down half a page** in normal and
  select modes. They move each cursor by half the text height in visual
  rows, rounded down but at least one. Counts multiply that distance.
  Select mode extends. The primary cursor keeps its screen row where
  document boundaries and scroll margins allow. These commands require
  a nonempty viewport. In insert mode and prompts `Ctrl-u` still deletes
  back to the start.
- **Insert mode types at each block cursor,** as Helix does; Backspace
  deletes the character before it, and the arrows move it. `Ctrl-n` and
  `Ctrl-p` move down and up one visual row, just like Down and Up, including
  within a wrapped line. `Ctrl-f` and `Ctrl-b` move by character. The keys into
  insert mode place the cursors first: `i` turns each selection backward,
  so its cursor is on its first character; `I` puts a cursor on its line's
  first non-blank character, or its start on a blank line; `A` on its
  line's line break; `o` and `O` open a line below or above and select its
  line break, with one line per selection and a line break first after a
  last line without one; `c` deletes the selection. In select mode, `I`
  and `A` extend instead.
- **`a` types after each selection's text.** It points each selection
  forward and takes in the character after it, so typed text goes inside
  the selection; leaving insert mode gives that character back. A
  non-empty last selection that ends the text first gets a line break
  after it to take in, which joins the typing session's undo step.
- **Keys go through the current mode's table.** `View.resolve` returns a
  literal character or an action list with its count and register. A
  pending prefix such as `g` waits for another key. `Editor.handle`
  resolves a binding once and runs the actions in order until one fails.
  Earlier actions stand. Each action targets the view focused at that
  step; a visual motion gets that view's current geometry from the
  frontend. A standalone view cannot execute editor actions.
- **Counts follow Helix.** In normal and select mode a digit that isn't
  bound adds to a count, and `0` only continues one. Each action decides
  what a count means: moves by characters, lines or words and line
  selection multiply by it, `gg` takes it as the line to go to, undo and
  redo repeat, and [searches](#literal-search) count occurrences.
- **Unbound keys.** In insert mode, an unbound character without Ctrl or
  Alt is typed. Any other unbound key cancels a count, prefix or register
  and does nothing else.
- **`"` chooses a register for the next key.** The character typed after
  `"` names the register the next key's actions use, `"` by default; a
  count typed before `"` carries over. Any other key cancels both.

## Current register behavior

The implementation and tests live in [src/register.zig](src/register.zig);
yanking and pasting are in [src/view.zig](src/view.zig).

- **A register holds one value per selection.** `Registers` maps a
  character to a list of text values, which it owns; writing a register
  replaces its values. `_` discards what is written and reads as empty.
  Views share the `Registers` they are given.
- **Yank copies each selection's text** into the register (`y`). `d` and
  `c` yank before deleting; `Alt-d` and `Alt-c` don't.
- **Paste inserts the values and selects them.** `p` inserts after each
  selection and `P` before it, in one undo step. Values go to the
  selections in order, the last to every selection past the last value,
  and a count repeats each value. When any value ends with a line break,
  the values go on lines of their own: `p` at the start of the line after
  each selection's last line, `P` at the start of its first line.
- **Replace swaps each non-empty selection's text** for the values, in the
  same order and with a count as paste (`R`); empty selections get none,
  and the new text stays selected.
- **Yanking, deleting, pasting and replacing leave select mode,** as in
  Helix.

## Current editor behavior

The implementation and tests live together in
[src/editor.zig](src/editor.zig).

- **An `Editor` owns buffers independently of their paths.** `BufferId`
  numbers start at one and are never reused. `scratch` creates an unnamed
  plain-text buffer with no path entry. `saveNew` names it without changing
  its number or `ViewId`. The editor also owns the views, shared registers
  and search state, and language grammars.
  It borrows the I/O, the directory paths are relative to, and the keymap.
  It must stay in place after `init`, since its views point into it.
- **A file is opened once.** Files go by their absolute path: resolved,
  with symlinks followed, for a file that exists. For a missing file fie
  resolves the parent directory when it exists, otherwise it uses the
  absolute path. `open` returns the view of a file already open; otherwise
  it opens the file in its language, as a missing file opens empty, and
  makes a view with a cursor at its start. Either way that view is focused.
  When opening fails, nothing is opened.
- **Keys go to the focused view;** with no view, they do nothing. `save`
  saves a view's file.
- **A buffer goes with its last view.** `close` removes a view, and its
  buffer when no other view shows it. Closing a dirty buffer's last view
  fails with `UnsavedChanges` unless forced, as Helix's `:q` and `:q!`
  do. Closing the focused view returns to the previous one if still open,
  otherwise to its next neighbor in opening order, wrapping if necessary.
  Focusing the current view again doesn't change the previous view.
