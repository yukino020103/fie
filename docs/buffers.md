# Buffers and files

[Buffer](#buffer) · [Undo history](#undo-history) · [File handling](#file-handling) · [Registers](#registers)

## Buffer

The implementation and tests live together in
[src/buffer.zig](../src/buffer.zig).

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
  the tree never falls behind the document. `saveAs` with a language fails
  the same way before writing when the document or any state its undo
  history can replay is that long. A buffer without a language has no
  highlights and no such limit, except for a [counted paste or
  replace](#registers).
- **One allocator.** A `Buffer` keeps the allocator it was given and uses
  it for the document, selection sets, anchors, transaction and history.

## Undo history

The implementation and tests live together in
[src/history.zig](../src/history.zig), used by
[src/buffer.zig](../src/buffer.zig).

- **One linear history per buffer.** Each entry is one undo step: the
  transactions of one or more edits and the selections of the set they
  were made at, before the first and after the last. A failed edit is
  recorded with what it changed. Save's added final line break is
  addressed by a cursor at the end of the text in a selection set of its
  own, and recorded as an entry with no author. A new entry discards what
  could be redone, and the history has no size limit.
  Keep insert sessions grouped without collapsing the individual
  changes: anchor remapping and partial replay rely on their order.
  Revisit compact storage before truncating undo. In a quick optimized
  retention measurement, 512 one-byte
  insertions held 66,048 bytes of text capacity and 107,936 bytes of
  transaction and change capacity. A 64 KiB deletion in 32 chunks held
  80,000 and 3,664 bytes respectively. These exclude snapshots, the
  rope and allocator overhead.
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
  The editor owner serializes edits; agents use separate selection sets,
  not concurrent access to a buffer or a separate undo stack. During
  [search](usage.md#literal-search), a version change invalidates the
  preview. Confirmation recomputes from mapped selections; cancelling
  restores the mapped scroll anchor without rolling back anyone's edits.
- **Recording can't fail after an edit.** `edit` reserves room in the
  history, or in the entry it joins, and copies the author's selections
  before editing. A replay that fails partway keeps what it replayed,
  which every set follows, as an entry of its own that undo takes back.
- **Undo and redo know the saved text.** The history remembers its
  position at the last save. Arriving back at it marks the document saved;
  an edit that discards it leaves the buffer dirty until the next save.

## File handling

Line endings live in [src/file.zig](../src/file.zig); opening and saving in
[src/buffer.zig](../src/buffer.zig).

- **`Buffer.open` reads a whole file.** The file must be valid UTF-8, or
  opening fails with `InvalidUtf8` and no buffer is made. The path must be
  a regular file: FIFOs, devices, sockets, directories and symlinks to them
  fail with `NotRegularFile` without blocking on them. A missing file
  gives an empty buffer that `save` creates. The buffer borrows the
  directory handle it was opened in, which must stay open while it can
  save. `Buffer.init` makes a buffer with no file.
- **CRLF files are held with LF.** A file is CRLF when it has an LF and
  every LF follows a CR; its CRs before LFs are dropped on opening and put
  back on saving. A file with mixed endings is held as it is, its `\r`
  characters included, so it saves unchanged. A converted file's byte
  offsets differ from the file on disk by one per line.
  New breaks in mixed files use LF. Revisit this if users need explicit
  conversion or preservation of a particular surrounding line's ending;
  do not silently normalize an entire file on save.
- **Saving adds a missing final line break.** As in Helix, non-empty text
  that doesn't end with LF first gets one, as an edit that every selection
  set and the syntax tree follow; the file then gets it in its line ending.
- **Saving refuses a file changed since fie read or wrote it.** `open`,
  `save` and `saveAs` record the inode, size and modification time of the
  file they read or wrote (none when `open` finds the path missing). `save`
  in `.check` mode compares the path's current fingerprint before adding a
  final LF or writing anything. A file changed in place, replaced, deleted,
  or created at a path that was missing fails with `FileChanged`, and the
  buffer keeps its edits. When the path was missing, the file is installed
  without replacement, so one created during the save fails the same way,
  after any final LF was added. `.overwrite` skips both, but not the
  identity check below. A file with the same size and modification time
  goes unnoticed when it keeps its inode, as when written in place, or
  gets it back, as when deleted and created again; coarse timestamps and
  tools that restore modification times, such as `cp -p` and `tar`, make
  this likelier. Replacing an existing file leaves a window between the
  check and the rename.
- **Saving refuses a path that now leads to another file.** A buffer keeps
  the identity it was opened or named by (see
  [A file is opened once](architecture.md#editor)). Before checking the
  fingerprint or writing anything, `save` resolves its path again and
  fails with `PathRedirected` in either mode when it now leads to another
  file, as with a retargeted symlink. For a missing file it also compares
  the parent directory's inode with the one recorded, so replacing the
  parent at the same path also fails with `PathRedirected` even though the
  resolved path is unchanged; only the inode is compared, so sibling
  entries created or removed in the parent don't matter. So a write doesn't
  land in another file, including one another buffer has open, unless the
  path changes between this check and installing. In either mode, `save`
  also refuses a path that is now not a regular file with `NotRegularFile`,
  so a FIFO or device is never replaced.
- **Saving under a new name never overwrites a path.** `saveAs` writes a
  buffer to a new path, whether it is a scratch buffer or one that
  already has a file. It refuses paths open in any buffer, existing
  files, directories and symlinks, including dangling ones, and never
  creates missing parent directories. It installs the temporary file
  atomically without replacement. On success the buffer moves to the new
  path, identity, fingerprint and the new name's language, keeping its
  number, line ending, selections, scroll anchors and undo history; its
  old file is left untouched. A failed write leaves the buffer where it
  was; as with an ordinary save, a final LF already added to the document
  remains undoable.
- **Saving refuses read-only files**, including through a symlink. The
  buffer keeps its unsaved edits.
- **`reload` reads the file again through the same checks as save.**
  It checks identity and that the path is a regular file, reads the file
  and requires UTF-8, and replaces only the lines that differ as one undo
  step with no author, so positions on unchanged lines stay, shifted only
  by length changes before them, and undo brings back the replaced text.
  Above 10,000 changed lines it replaces one span from the first to the
  last change instead. It records the new fingerprint and line ending and
  marks the text saved; a missing file is refused.
- **Saving replaces the file whole.** The text goes to a temporary file in
  the same directory, which then replaces the file, so a failed save leaves
  the file as it was and the buffer dirty. Through a symlink, the link's
  target is replaced and the link stays; saving through a symlink to a
  missing file fails.
- **`Written` means installed, not power-loss safe.** fie flushes its
  writer before installation and marks the document saved on success.
  It does not request a file or parent-directory sync, so it cannot
  report sync failures. A power loss can lose the contents or the new
  directory entry. A durable mode would need to stop on a file sync
  failure before installation and distinguish a directory sync failure
  after installation from a failed write: the new file is already visible.
- **Replacement creates a new file.** On POSIX it keeps the ordinary
  read, write and execute bits but drops setuid, setgid and sticky bits.
  Ownership and group follow file creation rules. Other hard links still
  name the old file. ACLs and extended attributes are not copied; directory
  defaults can apply. If these matter, write a separate copy with `:w path`
  and install it with a metadata-aware tool.

## Recovery

[Session](../src/recovery.zig) checkpoints changed buffers on the editor
thread. The first edit schedules a 500 ms deadline that later keys don't
postpone. Handled terminal or redraw failures trigger a final attempt.
An abrupt process exit leaves only previously written data. This is not
a power-loss guarantee. Saving, undoing back to the saved state or
discarding a buffer retires its checkpoint. A failed active flush leaves
the edits in the editor and is reported so the editor warns and retries.

Each [journal](../src/journal.zig) starts with an atomic snapshot, then
appends checksummed batches of replacements in application order. Replay
stops at a torn or checksum-damaged tail. Edits are captured independently
of undo entries, including applied parts of failed edits. A pending batch
over 1 MiB or an allocation failure triggers a fresh snapshot instead.
The journal compacts when appends would exceed the larger of the current
document size and 1 MiB.

A journal records the inode of the checkpoint it installed, and the
session records each installed checkpoint's inode separately from the
buffer. Before appending, replacing or removing a checkpoint, and before
removing the session directory, fie checks that the entry has the
expected inode and kind without following symlinks. An entry with another
inode or kind fails with `CheckpointReplaced` and is left untouched. A
missing checkpoint may be recreated, but creation does not overwrite a
name that appears in the meantime. A filesystem can reuse a deleted
inode, and POSIX checks are separate from creation, rename and unlink.
A replacement in those gaps can go unnoticed. See
[recovery commands](usage.md#recovering-unsaved-text).

## Registers

The implementation and tests live in [src/register.zig](../src/register.zig);
yanking and pasting are in [src/view.zig](../src/view.zig).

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
- **A paste or replace with a count above 1 keeps every buffer under
  4 GiB.** It repeats only the values its selections use: one per
  selection for paste, one per non-empty selection for replace. Before
  building the repeated text it fails with `DocumentTooLarge`, changing
  nothing, if giving every selection, empty ones included, the longest
  used value that many times could pass 4 GiB, with or without a
  language; this is the bound the edit itself checks. Empty values
  are never copied, so a huge count with them does no work. Without a
  count, or with a count of 1, nothing is repeated and only the language
  limit applies.
- **Yanking, deleting, pasting and replacing leave select mode,** as in
  Helix.
