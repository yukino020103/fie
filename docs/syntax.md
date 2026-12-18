# Syntax and themes

[Languages](#languages) · [Syntax](#syntax) · [Highlight IDs](#highlight-ids) · [Theme and syntax colors](#theme-and-syntax-colors)

## Languages

The implementation and tests live together in
[src/language.zig](../src/language.zig).

- **Languages are compiled into fie.** Each has a name, the file
  extensions that mark its files, its Tree-sitter language and its
  highlight query. Zig also handles ZON, whose highlighting is approximate
  because the Zig parser reports an error for a ZON document.
- **A file's language goes by its extension,** the part after the last dot
  of its name, compared exactly: `MAIN.ZIG` has no language, and neither
  has a name whose only dot starts it, such as `.zig`.
- **Grammars are compiled on first use and kept.** `Languages` compiles a
  language's grammar the first time a file needs it and shares it with
  every later one, until `deinit`; a failed compilation keeps nothing. Each
  grammar is allocated on its own, so buffers can borrow it.

| Language | Extensions |
|---|---|
| Zig | `.zig`, `.zon` |
| Markdown | `.md`, `.markdown` |
| YAML | `.yaml`, `.yml` |
| JSON | `.json` |
| LaTeX | `.tex`, `.latex`, `.sty`, `.cls` |
| TOML | `.toml` |
| C | `.c`, `.h` |
| Python | `.py`, `.pyi` |
| Julia | `.jl` |
| fish | `.fish` |
| Bash | `.bash`, `.sh` |
| Typst | `.typ` |

Markdown highlights blocks such as headings, lists, quotations and code
fences. It doesn't parse inline Markdown such as emphasis and code spans.
Each document uses one grammar: code embedded in another language doesn't
switch highlighters. The same rules apply in [file previews](workspace.md#previews).

Add languages for concrete editing workflows, with a pinned parser and
tests that check visible tokens after edits and undo. Extend the predicate
subset only when a bundled query needs semantics that cannot be expressed
with the existing checks. Treat embedded languages as a separate change:
they require tracking more than one syntax tree through edits.

## Syntax

The implementation and tests live together in [src/syntax.zig](../src/syntax.zig).
The syntax tests use the vendored Zig grammar and its highlight query.
The [editor tests](../src/editor.zig) exercise the other
[queries](../src/queries) when opening, editing and undoing changes.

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

## Highlight IDs

The ids and tests live in [src/highlight.zig](../src/highlight.zig).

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

The [built-in theme](../src/theme.zig) uses the
[Tokyo Night Night palette](https://github.com/folke/tokyonight.nvim).
The TUI keeps the terminal background behind text, empty space, the gutter,
the command prompt and the status line. Set transparency or a background
image in the terminal itself. The mode uses bold colored text, not a badge.
The solid variant `tokyoNight(true)` supplies `#1a1b26` as the base
background when constructing a theme in code.

- **Syntax colors follow highlight names.** The nearest defined dotted
  ancestor supplies the entire style when a name has none. Unspecified
  colors fall back to the text style, then to the frontend default.
  The [renderer](../src/tui/renderer.zig) queries the visible byte range once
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
- **Terminal colors** are [converted at startup](../src/tui/theme.zig).
  Use RGB when detected, otherwise the 256-color palette for a `256color`
  terminal or the basic 16 colors. Set `NO_COLOR=1` to use attributes
  instead of colors for selection and cursor visibility.
