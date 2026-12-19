# Performance measurement

Record M1 and M2 **before** implementing
[recovery and durability](../TODO.md#3-make-saved-and-unsaved-work-recoverable).
The primary comparison is fie against earlier revisions. Other editors give
context, not acceptance criteria.

## Run the Linux benchmarks

Use Zig 0.17.1 from the project root. The build runs the optimized editor
directly, not through `zig build run`.

```fish
zig build bench-test -Doptimize=fast
zig build bench -Doptimize=fast -- --quick
zig build bench -Doptimize=fast -- --save zig-out/bench/baseline.json
```

`bench-test` runs unit tests and checks both live profiles, startup replay,
negotiation failure, early exit and calibration. `--quick` uses one warm-up
and three measured launches per profile in a single run. Use it for a smoke
check, not a baseline. Omit `--save` for a unique file in `zig-out/bench/`.
Choose a new output path for each run. A failed measurement writes diagnostics
and returns an error; do not use that artifact as a baseline.

## What the clock measures

Measure when the editor's update reaches the terminal, not when a monitor
shows it. Use one monotonic clock in the runner. Timestamp each successful
PTY read immediately on return. Decode the stream in order across reads.
For fie, take the timestamp of the read containing the final byte of the
first synchronized update (`CSI ? 2026 h` … `CSI ? 2026 l`) that produces
the expected state. Validate at the reset, even if another frame follows in
the same read. M1 rejects unexpected trailing output rather than attributing
it to another key. Never finish on the first byte, an intermediate match or a
period of silence. A no-op need not produce a frame.

- **Startup with a file:** start immediately before spawning a fresh process,
  after PTY and fixture setup. Include [file opening](../src/main.zig),
  negotiation and the first verified clean `NORMAL` frame. Use warm filesystem
  caches; this is not a cold boot or a test of input readiness.
- **Typing:** start immediately before writing one key. Wait for its verified
  frame before sending another. Keep the first clean-to-dirty edit separate
  from later edits. Entering insert mode is setup, not part of typing latency.
- **Throughput (later):** stream a known sequence while draining output.
  Measure through the verified final state. Report operations or bytes per
  second, not per-key latency inferred from a batch.

## Terminal contract

Use a separate Zig runner on Linux and an unmodified optimized fie executable,
with both built for speed. No hooks in the editor. Make a 120×40 PTY slave the
child's controlling terminal and standard streams. Use a private working
directory, isolated HOME and XDG directories, fixed UTF-8 locale and
`TERM=xterm-256color`. Do not inherit multiplexer, color or Vaxis overrides.

At the [pinned Vaxis revision](../build.zig.zon), the terminal widget's
[reader and draw path](https://github.com/yukino020103/libvaxis/blob/35a1e0a8f582119d0e05cbf89a952a06f1b8c6c2/src/widgets/terminal/Terminal.zig#L240-L345)
can signal redraw before applying an event and walk the entire screen on draw.
The [runner](../src/bench/main.zig) owns the [PTY](../src/bench/pty.zig)
reads. The widget's VT parser is private. The [observer](../src/bench/vt.zig)
handles the ASCII fixture's VT subset, not arbitrary terminal applications.

- For [capability probes](https://github.com/yukino020103/libvaxis/blob/35a1e0a8f582119d0e05cbf89a952a06f1b8c6c2/src/Vaxis.zig#L450-L503),
  answer unsupported DECRQM requests with `CSI ? Ps ; 0 $ y`. Ignore OSC 66,
  Kitty keyboard and graphics probes. Answer both home-position requests with
  `CSI 1 ; 1 R` in order, then answer DA1 last. Record the reply profile.
- Require a complete exchange and receipt of bracketed-paste enable within
  500 ms of observing DA1, in a later read and before one second from spawn.
  This conservatively excludes the [one-second fallback](../src/tui/terminal.zig)
  for M1's small fixtures. It also rejects slow launches where the runner
  cannot rule out fallback. Do not apply this bound to large-file opens.
- Check visible text, viewport limits, filename, mode, dirty marker, selection
  count and line/column. Check the [painted cursor cell](../src/tui/renderer.zig),
  not the terminal's hidden cursor. Verify syntax on an unobscured keyword.

## M1 — Trustworthy measurement

Generate identical 64 KiB files `bench.txt` and `bench.zig`: valid Zig with
short, distinct ASCII lines, LF endings and a first declaration beginning
`const item`. Only the [language selected by extension](syntax.md#languages)
changes. Move to the `i` in `item`, enter insert mode and verify a clean
`INSERT` frame. Type `abcdefghijklmnopq` one character at a time without
wrapping or scrolling. Check the accumulated prefix, displaced original text
and advancing cursor after every key.

Per profile, run five warm-up launches and 100 measured launches. Each measured
session yields one startup, one first edit and 16 subsequent edits. Repeat the
run three times. Report sample counts, median, nearest-rank p95 and median
absolute deviation per metric and run. Show session medians alongside the
pooled subsequent edits: keys in one process are not independent trials.
Report between-run variation; don't trim outliers or retry away failures.

### Calibration and acceptance

- Pair a minimal Zig PTY child's small edit, full 120×40 redraw and split
  redraw with a drain-only control. Alternate order. Use identical payloads
  and the same start and final-byte read endpoints, with and without online
  decoding. Verify exact bytes afterward in both paths. Report distributions
  and paired differences. Parsing earlier reads can delay later reads; never
  subtract a calibration median from editor latency.
- Replay captured output whole, split at every byte boundary and byte by byte.
  Require identical frame decisions. Reject an intermediate-only match, wrong
  cursor or viewport, truncated update and premature exit. Withholding DA1
  must fail the handshake even if fie eventually draws.
- Bound every wait and reap children. Require all reference sessions and
  calibration integrity checks to pass before accepting a baseline. Publish
  failures and noise, not a hard CI time threshold.
- Save versioned JSON locally under `zig-out/bench/`, outside Git. Include
  runner and editor revisions and binary hashes, Zig version and optimization,
  CPU, kernel, terminal profile, fixture hashes, workload version, warm-ups,
  run/session/operation IDs, raw nanoseconds, calibration and summaries.
  Preserve failure stage, reason, elapsed time, byte count and exit status
  where available. Recompute summaries from raw records as a check.

The [report](../src/bench/report.zig) stores session and key IDs as array
indices in execution order. A session's final wait status includes harness
cleanup, not necessarily a natural exit. Git revision is optional; use the
binary hashes to identify the exact executables.
The runner opens each editor once and launches the file it hashed. Replacing
the executable by rename does not switch later trials to the new build.
Do not modify an executable in place during a run.

## Pre-recovery suite

```fish
zig build bench -Doptimize=fast -- --suite --quick
zig build bench -Doptimize=fast -- --suite --save zig-out/bench/before.json
zig build bench -Doptimize=fast -- --suite --workload save,session,wrapped
```

The [suite](../src/bench/suite.zig) runs one warm-up and five measured
processes per workload, size and editor. Here `--quick` means one process
without warm-up. It is deliberately separate from the M1 reference protocol.
Each trial uses a fresh working directory under `zig-out/bench/`, on the
filesystem reported in the artifact. Failed trials retain diagnostics and
are excluded from summaries; any failure invalidates the comparison.

### M2 — Editing, saving and memory

- [save](../src/bench/editing.zig): dirty an existing 64 KiB or 1 MiB file.
  Time Enter on a prepared `:w` through a clean status and `Written`. Verify
  exact file bytes afterward. This is acknowledgment, **not** a claim of
  power-loss durability.
- `scratch` separates the first and subsequent edits. `session` types 256,
  4,096 or 16,384 keys into a named file. Sum active 256-key burst times,
  excluding checks between bursts. Verify the expected final position and
  visible text, not a frame count. Checkpoint times are cumulative; `typing`
  also reports operations per second.
- [navigation](../src/bench/navigation.zig): open 64 KiB, 1 MiB and 8 MiB of
  short lines, move without changing the visible range and scroll half a page.
  Compare `highlighted` with the byte-identical 64 KiB plain fixture to
  investigate [repeated highlight queries](syntax.md#theme-and-syntax-colors).
  `wrapped` exercises movement, scrolling and typing near the end of an
  8 KiB or 64 KiB line. `unicode` uses 1,024 or 8,192 lines of wide characters.
- [Memory checkpoints](../src/bench/lab.zig) read Linux `VmRSS` and `VmHWM`
  in KiB outside the clock. Intermediate picker frames omit memory to avoid
  interrupting overlapping timings. Summary peaks are the largest sampled high-water
  marks. `wait4_peak_kib` is the separate process-exit figure and can include
  the runner's pre-exec footprint. RSS is approximate and includes native
  libraries and allocator reserves; it does not identify retained history.

### Comparing revisions

A full fie suite preserves the optimized editor locally as
`zig-out/bench/fie-<sha256>`. Keep that file and the JSON outside Git. Run
the **same runner** against both executables on the same host. For example,
set `old` to the saved executable's path in fish, then run:

```fish
zig build bench -Doptimize=fast -- --suite --against $old --workload save,session
zig build bench -Doptimize=fast -- --compare zig-out/bench/before.json zig-out/bench/after.json
```

Use `-Dbench-fie=path/to/fie` on `bench` or `bench-test` to run a preserved
optimized binary instead of building the current editor. The revision in the
report describes the harness checkout. Identify editors by binary hash.

`--against` alternates the order of current and baseline processes. Positive
time differences mean slower. [Offline comparison](../src/bench/compare.zig)
requires compatible successful artifacts; keep the same workloads, environment
and harness, including editor order and the paired baseline, if any.
Machine load and filesystem cache state are not controlled.

### M3 — External references

```fish
zig build bench -Doptimize=fast -- --suite --editor fie,vim,helix
```

The shared [reference workloads](../src/bench/reference.zig) use the same
fixture bytes for all editors. Choose a subset with e.g.
`--workload navigation,highlighted,wrapped`.
- `plain` and `syntax` use the M1 files and edits.
- `navigation` and `highlighted` use short lines. Time opening, eight
  individual `j`/`k` movements with the viewport unchanged, then `Ctrl-d`.
  Check the cursor and that the viewport moved 19 rows.
- `wrapped` uses one unbroken 8 or 64 KiB line. Enable soft wrap in
  Helix without a continuation indicator and `smoothscroll` in Vim.
  Near EOF, time one visual row up (Up, `k`, `gk` respectively for fie,
  Helix and Vim), `Ctrl-u` from the last character, and typing `x` at EOF.
  The viewport must shift by 19 visual rows. Columns and the number of
  bytes repainted differ because gutters, indentation, EOF margins and
  goal-column rules differ.

Executables are resolved on PATH (`vim`,
`helix` or `hx`). Vim runs without user configuration, plugins, swap or viminfo;
Helix uses an isolated configuration with language servers off. Keep the
editors' bundled syntax definitions. Verify actual keyword contrast in the
Zig profile, not just the filename.

The [ANSI observer](../src/bench/ansi.zig) checks all visible text rows and
the editor-specific mode, position, dirty flag and cursor. It waits through
synchronized updates. Otherwise Vim needs its visible cursor restored at the
expected position; Helix needs its final cursor hide and painted block.
A missing or unsupported boundary fails the trial. These are observations of
terminal state, not proofs of application idleness. Syntax engines, default
rendering and configuration work differ, so results are informational.

### M4 — Stress and workspace workloads

The [remaining workload questions](../TODO.md#4-measure-responsiveness-and-memory-before-optimizing)
stay in TODO. The [stress cases](../src/bench/stress.zig) include `search`
(64- and 4,096-byte patterns pasted into the search prompt, with confirmation
timed separately), `paste` (bracketed) and `deletion` (select all, delete,
undo, redo). The latter two use 64 KiB and 1 MiB payloads. Untimed writes
check the full document and change the saved history position between steps.

[picker](../src/bench/picker.zig) uses 128 or 4,096 generated files. Opening,
the queued query, discovery completion and the first resolved preview share
one start time. Reranking and switching preview share another. A queued
open/cancel pair includes opening; a separate bare-Escape cancellation
includes the [legacy input timeout](display.md#terminal-backend).

### M5 — Native components

```fish
zig build bench-components -Doptimize=fast -- --save zig-out/bench/native.json
```

The [component runner](../src/bench/native.zig) measures in-process Zig APIs
without terminal work. Use `--quick` for one pass instead of three. Raw
samples record elapsed nanoseconds and operation counts; summaries use
nanoseconds per operation. Do not subtract native costs from PTY timings.

- [Syntax](../src/bench/native_syntax.zig): query compilation, fresh and
  incremental parsing, repeated unchanged 4 KiB highlight ranges, and matched
  queries over a cross-chunk comment with and without a predicate. The
  difference includes predicate evaluation as well as copying.
- [Layout](../src/bench/native_layout.zig): width, wrap, row movement and
  word scans near the end of 8 KiB, 64 KiB and 1 MiB ASCII lines.
- [Editing](../src/bench/native_edit.zig): compile literals, search from many
  selections, map anchors through batched edits and measure retained undo
  storage after typing or deleting. `anchor_map` counts anchor/change pairs.
  `retained_text_bytes` counts allocated transaction text capacity, not
  payload length. `overhead_bytes` counts change and transaction array
  capacity. Neither counts the rope, selection snapshots, entry array,
  allocator overhead or Tree-sitter.

Keep [rope node allocation](../src/bench/node_alloc.zig) separate.

### M6 — Automatic regression reports

Choose the baseline explicitly. Run the **same benchmark executable** twice
with matching profiles, sample counts and options. For example, set `old`
to the preserved editor path, then measure the same save operations before
and after a change:

```fish
zig build bench -Doptimize=fast -Dbench-fie=$old -- --suite --workload save --save zig-out/bench/old-save.json
zig build bench -Doptimize=fast -- --suite --workload save --baseline zig-out/bench/old-save.json --save zig-out/bench/new-save.json
```

`--baseline` also works for M1 and `bench-components`. It keeps the raw
candidate and writes a separate `new-save.json.report.json` beside it
unless you pass `--report PATH`. Neither file replaces existing data. To
report on two saved runs without remeasuring, use `--compare OLD NEW
--report PATH`. Use `--against` instead of `--baseline` to alternate live
executables.

The [report](../src/bench/regression.zig) ranks signed median changes
(candidate minus baseline), largest increase first. Ties use p95 change,
then name. Vim and Helix rows come last and are informational. Times are
nanoseconds for PTY operations and nanoseconds per operation for native
components. Memory changes use KiB for peak RSS and bytes for maximum
retained transaction capacities. A percentage is unavailable when its
baseline is zero. Overlapping median ± MAD ranges are a caution about
dispersion, not a significance test.

Slower measurements do not fail the command. Failed or incompatible runs
return an error and produce no ranking. The JSON records `valid`, `reason`,
missing and added rows, and failure details when available. Do not mix
hosts, workload versions, fixture sets or quick and reference runs. PTY
reports require matching runner hashes; if the runner changed, remeasure
the preserved fie binary with the new runner. Native comparisons check the
benchmark sources, target settings and Zig highlight query rather than the
linked executable, which includes the library under test. Regenerate native
artifacts with the new fingerprint. Host metadata includes the hostname;
the filesystem label includes the device number.
