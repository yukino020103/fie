# Text and selections

[Rope](#rope) · [Document](#document) · [Selections](#selections) · [Text transforms](#text-transforms)

## Rope

The implementation and tests live together in [src/rope.zig](../src/rope.zig).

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

The [build file](../build.zig) wires up tests and a
[node allocation benchmark](../src/bench/node_alloc.zig). The benchmark compares
pooled and direct node allocation; it does not measure editing speed. The
build also compiles the [Tree-sitter grammars](syntax.md#languages) into
the library.

## Document

The implementation and tests live together in
[src/document.zig](../src/document.zig).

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
  Revisit Unicode classes with concrete non-ASCII punctuation and
  whitespace cases that should split words in both motions and deletion.
- **Line breaks are LF; `\r` is an ordinary character.** A file's line
  endings are converted when a `Buffer` opens and saves it (see
  [File handling](buffers.md#file-handling)). The TUI converts
  `\r\n` in pasted text to LF before editing. `Document` itself doesn't
  normalize edits: an edit can still join a `\r` to an LF.

## Selections

The implementation and tests live together in
[src/selection.zig](../src/selection.zig).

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
  follow [wrapped rows](display.md#text-layout), including hanging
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

## Text transforms

The implementation and tests live together in
[src/transform.zig](../src/transform.zig).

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
  before with no text, `insert(text)` the start with `text`, and
  `typeAtCursor(text)` the cursor with literal `text`. Typed brackets
  and `backspace` use the [insert-mode pairing rules](usage.md#modes-and-movement)
  at each cursor. Text that isn't valid UTF-8 fails with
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
  order of the selections. `select_last` selects only the last character
  of that text, such as the newline after the indentation for `o` or `O`.
- **Selections are then sorted, widened and merged** as `Selections`
  requires: neighbouring cursors that delete each other's characters
  merge. Placing them takes time linear in selections and edits.
- **A failed edit keeps what it changed.** When an edit fails, from
  allocation or version overflow, the edits before it stay, the
  transaction holds exactly those, every selection is placed for them, and
  the error is returned. Undo takes them back.
