# Workspace and file discovery

[Discovery](#discovery) · [Fuzzy matching](workspace.md#fuzzy-matching) · [Previews](#previews) · [Tasks](#tasks)

## Discovery

`workspaceRoot` returns the nearest ancestor containing `.git` (including
a linked-worktree `.git` file) or `.jj`. Outside a repository it returns
the starting directory. The walk respects inherited Git ignore rules,
`.git/info/exclude`, `core.excludesFile`, `.ignore`, and nested ignore
files. Hidden entries are omitted. Symlinked directories are never
followed; symlinks to regular files are listed under their own path.

[`discovery.Walk`](../src/discovery.zig) streams owned batches of paths
relative to the walk root on a worker thread started through a
[`Task`](../src/task.zig) handle. Call `take()` from the UI thread; it returns a
batch, `pending`, or `done`. Release each batch with `deinit()`.
`cancel()` signals discovery to stop, closes the bounded result queue,
then joins the worker; it also releases unclaimed batches. Closing the
queue first wakes a producer that is blocked on a full queue.

The worker calls the optional `Notify.wake` from its walk thread. Use it
to wake an event loop; drain results on the UI thread. Allocator, `Io`, and
notification context must be thread-safe and outlive the walk.

Discovery uses [zlob](https://github.com/dmtrKovalenko/zlob), pinned in
`build.zig.zon` to `dc8b987`. It is a deliberate dependency for fast first
results and full workspace discovery. Local comparisons with Git-backed
discovery showed lower first-batch latency and total walk time. Keep other
helpers dependency-free when practical. Debug builds compile zlob as
ReleaseSafe. Binaries that include zlob must carry its MIT notice, kept in
[LICENSES/zlob.txt](../LICENSES/zlob.txt).

## Fuzzy matching

[`fuzzy.Matcher`](../src/fuzzy.zig) ranks candidate strings independently
of [literal document search](usage.md#literal-search). It doesn't open files or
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

## Previews

In the [file picker](usage.md#file-picker), discovery streams in the
background. The application thread drains available batches and filters
or ranks on prompt changes and new batches.

- Open files show the live buffer near its cursor, including unsaved
  edits. Other files [preview](../src/preview.zig) from the beginning, up to
  64 KiB, opening without blocking under the same
  [file handling rule](buffers.md#file-handling). Text appears first; after
  a selection has stayed put for 150 ms, syntax parsing runs in the
  background for [known languages](syntax.md#languages). Highlighting of a
  truncated file can be approximate. The NUL and UTF-8 checks cover
  only the preview prefix, not the whole file. A failed syntax pass
  leaves the text readable and displays the error beside any truncation
  notice. Reselect the file to retry.
- The picker keeps up to 16 recent documents. Reselecting a file checks
  its modification time and size. External changes that preserve both can
  go unnoticed. Resizing rewraps the preview without reloading it. Narrow
  terminals hide the preview; showing it again rechecks the file.

## Tasks

- **One owner per [`Task`](../src/task.zig).** Keep it and its worker
  state at stable addresses from `start` through `join` or `cancelAndJoin`,
  even when `isDone` already reports completion. A failed start leaves
  the handle reusable. Workers return `void`: producers must publish
  errors alongside results rather than lose them on join.
- **Cancellation is cooperative.** Discovery sets a stop flag and closes
  the queue before joining; walking doesn't observe cancellation. Preview
  wakes its conditions before stopping the reader and joining the parser.
  A parse in progress can delay shutdown.
- **Wakes are hints, not results.** [`Terminal`](../src/tui/terminal.zig)
  coalesces background wakes under the Vaxis queue lock without waiting
  for capacity. Poll every relevant producer when handling a wake. A
  reader failure closes the queue and surfaces after pending events.
  When changing Vaxis, check the queue lock, timed condition wait, drain
  and reader shutdown together against the full-queue and wake-race tests.
