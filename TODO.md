# fie TODO

Proposed order, highest priority first. Unchecked items marked **Measure**,
**Verify** or **Decide** are open questions, not commitments to change existing
behavior.

## 1. Protect files from unintended writes

- [x] Detect external changes before `:w`, `:wq`, `:wa` and `:wqa`, even for
  a clean buffer written explicitly. Cover deletion, replacement and a file
  created by someone else after fie opened a missing path. Keep local edits
  on conflict. [Save](src/buffer.zig) · [Save all](src/editor.zig)
- [x] Prevent a retargeted symlink or changed parent directory from redirecting
  a write. Keep the [file identity](src/file.zig) used for lookup and saving
  consistent, including when another buffer already owns the new target.
- [x] Reject non-regular files on [open and save](src/buffer.zig). Cover FIFOs,
  devices, sockets and symlinks to them. **Verify** that replacing a preview
  candidate with a FIFO cannot hang [picker shutdown](src/preview.zig).
- [x] Give users a way to recover from a write conflict or unusable destination:
  reload explicitly or save a copy elsewhere. Cover dangling symlinks and
  missing parent directories. [Buffer commands](docs/usage.md#buffer-commands)

## 2. Keep terminal input from losing work

- [x] Recover from oversized or malformed [terminal sequences](src/tui/terminal.zig)
  without exiting or interpreting discarded bytes as commands. Check that the
  next valid key works and unsaved edits survive. Distinguish transient read
  errors from a disconnected terminal.
- [x] Treat one bracketed paste as one [editing operation](src/view.zig), even
  when Vaxis splits it. Test UTF-8 and CRLF across chunk boundaries, all three
  modes, selection placement, undo and [prompt input](src/tui/app.zig).
- [x] Reject invalid pasted text without closing a [prompt or picker](src/tui/app.zig)
  or losing the existing query, cursor and selection.
- [x] Bound [counted paste and replace](src/view.zig) work for empty register
  values. Check saturated counts and reject oversized results before copying.

## 3. Make saved and unsaved work recoverable

- [x] **Decide** how to recover dirty named and scratch buffers after terminal
  loss, a fatal redraw error or a crash. Test recovery without overwriting a
  newer disk version. [Application loop](src/tui/app.zig) · [Exit](src/main.zig)
- [x] **Decide** what durability a successful [write](src/buffer.zig) promises
  across power loss, including file and directory synchronization failures.
- [x] **Decide** which metadata to preserve or warn about on replacement:
  ownership, hard links, special permission bits, ACLs and extended attributes.
  [File handling](docs/buffers.md#file-handling)
- [x] Keep every replayable history state within Tree-sitter's offset limit
  when [naming a scratch buffer](src/buffer.zig). Cover undo and redo through
  oversized intermediate states without hitting `catch unreachable`.

## 4. Measure responsiveness and memory before optimizing

- [x] **Measure** long typing sessions, large deletes and undo/redo. Separate
  transaction overhead from retained text; decide whether to coalesce edits
  or limit [history](src/history.zig).
- [x] **Measure** typing, scrolling and vertical motion near the end of a long
  wrapped line. Isolate [column scans](src/width.zig), [wrap scans](src/layout.zig)
  and [word motions](src/document.zig).
- [x] **Measure** large-file open time, peak memory, incremental parsing and
  cursor-only redraws. Separate [highlight queries](src/syntax.zig) and predicate
  copies from layout. [Existing performance note](docs/syntax.md#theme-and-syntax-colors)
- [x] **Measure** [literal search](src/search.zig) with large patterns and many
  [selections](src/selection.zig), plus anchor mapping across large edit batches.
- [x] **Measure** [file picker](src/tui/file_picker.zig) input latency and peak
  memory during discovery, full reranking, preview changes and cancellation.

## 5. Settle interfaces before adding dependent features

- [x] **Decide** how user and agent edits share [undo history](docs/buffers.md#undo-history),
  including interleaved edits, partial failures and changes made during a search.
- [x] **Decide** how multiple [views](src/editor.zig) of one buffer affect focus,
  alternate-buffer history, picker targets and closing the last view.
- [x] Expose creation and removal of multiple cursors through the [keymap](src/keymap.zig).
- [x] **Decide** whether prompts and pickers should use the same [action](src/action.zig)
  dispatch rules as other commands, including what happens to remaining actions
  when input focus changes. Clarify counts on both sides of a register name.
- [x] Review [task](src/task.zig) error reporting, cancellation, stable-address
  requirements and [Vaxis queue coupling](src/tui/terminal.zig) before adding
  more background producers.

## 6. Polish and release checks

- [x] Keep the [cursor visible](src/tui/renderer.zig) on a leading combining mark,
  including a line containing only zero-width characters.
- [x] **Verify** shifted punctuation and non-ASCII keys on terminals that omit
  text or alternate key codes. [Key translation](src/tui/terminal.zig)
- [x] Make unusual filenames distinguishable across both pickers, status and
  messages. Check literal escape-looking names against [escaped labels](src/tui/file_picker.zig).
- [x] Clarify [preview](src/preview.zig) and [discovery](src/discovery.zig) feedback
  for prefix-only binary detection, failed syntax parsing and skipped directories.
- [x] **Decide** when to revisit [Unicode word classes](docs/text.md#document),
  [grapheme widths](docs/display.md#display-width), mixed line endings,
  [language support](docs/syntax.md#languages) and query predicates.
- [x] Before distribution, build from a clean [source package](build.zig.zon)
  containing the vendored dependencies. Check that [installation](build.zig)
  includes the [zlob notice](LICENSES/zlob.txt) and other required notices.
