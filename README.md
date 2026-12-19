# fie

fie is an early-stage terminal text editor written in Zig. The long-term
goal is to combine the editor with coding agents. The architecture is
still taking shape.

## Build and run

With **Zig 0.17.1**, open a file from the project directory:

```fish
zig build run -- src/editor.zig
```

Or build once and run the executable directly:

```fish
zig build
./zig-out/bin/fie src/editor.zig src/view.zig
```

Run `./zig-out/bin/fie` without arguments for an empty scratch buffer.
Files must be UTF-8. A missing file starts empty and is created on the
first write. Use `./zig-out/bin/fie --help` for command-line help.

## First session

Start in normal mode. Press `i` to type, then `Esc` to return to normal
mode. Press `:` to enter a command and `Enter` to run it.

| Task | Keys or command |
|---|---|
| Move | `h` `j` `k` `l` or arrow keys |
| Extend a selection | `v`, then move |
| Copy, delete, paste after | `y`, `d`, `p` |
| Undo, redo | `u`, `U` |
| Search forward, repeat, reverse once | `/` then text and `Enter`, `n`, `N` |
| Find a workspace file | `Space f` |
| Switch buffers | `Space b` |
| Save a file or name a scratch buffer | `:w` or `:w notes.txt` |
| Quit if all buffers are saved | `:q` |

See [Using fie](docs/usage.md) for modes, line editing, search, pickers
and the full [buffer command list](docs/usage.md#buffer-commands).

## Project map

An `Editor` routes keys to the focused `View`. Each view has its own
selections in a `Buffer`. Editing commands either move selections or
change the text they address. The buffer keeps other selections, anchors,
syntax and undo history in step with those changes.

| Guide | What it covers |
|---|---|
| [Architecture](docs/architecture.md) | Design principles, ownership, action dispatch and editing flow |
| [Text and selections](docs/text.md) | Rope, UTF-8 boundaries, movement and text transforms |
| [Buffers and files](docs/buffers.md) | Anchors, undo, file handling and registers |
| [Display and terminal](docs/display.md) | Column widths, wrapping, scrolling, input and rendering |
| [Syntax and themes](docs/syntax.md) | Languages, Tree-sitter queries, highlight IDs and colors |
| [Workspace](docs/workspace.md) | File discovery, fuzzy matching, previews and background tasks |

Run `zig build test` to check the editor library and terminal application.
Tests live alongside the implementations linked from each guide.

## Planning and research

- [Prioritized TODO list](TODO.md) — proposed fixes, measurements and open decisions.
- [Performance measurement](docs/performance.md) — Linux PTY workloads,
  revision comparisons, Vim and Helix references, and native Zig benchmarks.
- [Modal editing across editors](docs/research/modal-editing.md) — modes,
  grammar, counts and transient states in Vim, Neovim, Helix, Kakoune and
  other editors, drawn from their own documentation.
