# Changelog

All notable changes to Treebars.jl are documented here, newest first.

Every landing that adds or changes public API (an export, a keyword, a method,
or documented behaviour a dependant can call) bumps the patch digit in
`Project.toml` and adds its entry under a new heading at the top of this file.
An entry that breaks something a dependant relies on says **Breaking:** and
what to change. A package or app that calls that API states the version as its
floor, for example `[compat] Treebars = "0.1.1"`, so an environment that pins
an older Treebars commit is refused when it resolves instead of failing at run
time. Changes before 0.1.1 are recorded in the git history only.

## 0.1.24

- New: `polling_fetchindex(…; show_failed_progress=(err, ctx) -> …)` decides for
  each error whether the failed run's progress tree is shown below the error
  message. Return `false` for input the viewer can correct and `true` for a
  crash. `err` is the caught exception (`HTMXObjects.unwrap_error(err)` is the
  original one) and `ctx` the `error_obj` whose error hooks have just run. The
  error is recorded and ends polling either way. Without the callback every
  failed tree is shown, as before.

## 0.1.23

- An app declares its own progress words once, as `__progress_texts__` on its
  root struct: one `treebar_texts(…)`, or a tuple with one per language. Every
  tree, poller and job board drawn for its answers uses them, words for other
  packages' notes included (`treebar_texts(:en, table => (…))`). The page's
  language still decides which language is shown, and an explicit `texts=`
  still wins. This needs an HTMXObjects that hands the declaration over, as
  `HTMXObjects.page_progress_texts()`; with an older one nothing changes.
- Fix: an app's own words for a package's note no longer make the first poll of
  a process compile (30 ms measured on Julia 1.10).

## 0.1.22

- `replace_staged_file(source, destination)` moves a staged file or symbolic
  link into place in one rename on the same filesystem. It keeps the file's
  permissions or the link's exact text and replaces a destination link itself.
  `replace_file` still writes through a destination link.

## 0.1.21

- Fix: a finished or failed item of `htmx_render_board` has no "Progress" box
  when its tree displays nothing, as below a polled result since 0.1.20. An
  item that is queued or running keeps its box, because steps can still appear
  in it.

## 0.1.20

- Fix: `polling_fetchindex` leaves out the kept "Progress" box when its tree
  displays nothing, for example after an HTMXObjects route without a docstring
  and without `@progress` steps. Before, a box with only its heading stayed
  below the result (collapsed) or the error (open). A test that expects
  `treebar-frozen` in such an answer has to expect its absence.

## 0.1.19

- Fix: a poller of `polling_fetchindex` and a polled `htmx_render_board` work
  inside an element with `hx-sync`. Before, they inherited it: under
  `hx-sync="this:replace"` every tick aborted the poll still out, so a poll
  slower than `poll_interval` never showed its answer or the finished result,
  and the surrounding element's own request was aborted too. Polls now ignore
  an ancestor's `hx-sync`, and so do controls inside the running tree. The
  finished result still inherits it.

## 0.1.18

- New: `replace_file(f, path)` replaces a file in one step. `f(tmp)` writes the
  new content, which is then renamed over `path`, so a reader or a process that
  dies never leaves `path` missing or half-written. `mv(tmp, path; force=true)`
  does not promise that on Julia 1.10 and 1.11. An existing file keeps its
  permission bits, and a symbolic link stays a link.
- Fix: labels made from source (`@phases`, plain loops) and the messages of the
  macros no longer show the file and line of a macro call. Before, a label such
  as `Threads.@threads for i = 1:n …` began with `#= /path/file.jl:12 =#`, which
  could fill all of its 60 characters.
- The demo app (`web/app/main.jl`) listens on this machine only. Set
  `TREEBARS_WEB_HOST=0.0.0.0` to open it to other machines.

## 0.1.17

- Fix: `ws_progress` and the WebSocket form of `polling_fetchindex` follow a
  node that has not started yet. Before, a pending node counted as ended: the
  stream sent one frame and stopped, so queued work showed no live progress.
- Fix: the WebSocket form of `polling_fetchindex` accepts `do` syntax, as
  documented.
- **Breaking:** the WebSocket form of `polling_fetchindex` throws when the
  computation or `render_result` fails. Before, the error was dropped and the
  page kept its last progress frame. A failed computation still sends its
  failed tree first. In a `@ws` route HTMXObjects logs the error; elsewhere
  catch it around the call.
- **Breaking:** `ws_progress` and `htmx_ws_render` throw an `ArgumentError`
  when no method fits their arguments, for example because HTTP or HTMXObjects
  is not loaded. Before, they logged an error and returned `nothing`. A
  `render` function whose result cannot be sent as a frame is an error too,
  no longer taken for a client that left.
- Fix: failing a node marks its pending children skipped, as finalizing it
  does. Before, a computation that failed ahead of its first phase kept
  showing its phases as pending. The Python writer does the same.
- Fix: a node keeps the time it first ended. Finalizing an ended node again
  no longer lengthens its duration or turns a skipped node into a finished
  one. The Python writer does the same.

## 0.1.16

- A waiting `mirror_progress` callback no longer holds up other mirrors when
  Julia can run a task. The dedicated sender still runs during busy steps.
  Calls to `send` remain serialized within each mirror.
- A replica removes deleted shared children even if it missed an earlier
  removal. Moving a subtree between frames keeps its prepared-phase counts
  and order, including when the next frame is the final one.
- `treebarRender` fills in missing visibility settings when it adopts a
  frame. An empty `treebar-ws-frame` now starts with the same rows visible
  as a newly created frame, and the first click toggles each group.

## 0.1.15

- Fix: a `mirror_progress` change made less than `interval` after the last
  frame, just before a step that never yields, is now sent during that step.
  Before, it waited for the step to end under every thread layout, so the
  replica showed the step as not yet started (measured on Julia 1.10.12,
  1.11.9, 1.12.7 and 1.13.4). The trailing frame came from a task waiting on a
  `Timer`, which fires only while thread 1 runs libuv's event loop. Treebars
  now starts a mirror sender thread with the first mirror: an OS thread
  outside Julia's thread pools, like the 0.1.14 snapshot writer, so
  `Threads.maxthreadid()` grows by one more. It sends pending changes once
  they are `interval` old, through the mirror's `send`, under the logger
  current at `mirror_progress`. `send` can therefore now run on that thread.
  It is a separate thread from the snapshot writer, because a `send` may wait:
  a socket write finishes only when thread 1 runs the event loop. So such a
  send's frame still arrives when the step ends, while snapshot files keep
  their interval. A send that hands the frame on without waiting, such as a
  `put!` into an unbounded `Channel`, queues it during the step, and it
  travels on as soon as the task reading the channel can run. A thread
  that changes the tree while the sender thread is sending now waits for that
  send instead of skipping its own, so a socket write the sender thread
  started finishes as soon as thread 1 waits.

## 0.1.14

- Fix: a `snapshot_progress` file now stays current while the run sits in a
  step that never yields, such as a long native call or a tight loop. Before,
  the file was not rewritten until the step ended, under every thread layout,
  and it showed the step as not yet started. Its interval came from a task
  waiting on a `Timer`, which fires only when thread 1 runs libuv's event
  loop, and thread 1 holds the main task. Treebars now starts one OS thread of
  its own with the first snapshot. The thread is outside Julia's thread pools:
  `Threads.nthreads()` is unchanged and `Threads.maxthreadid()` grows by one.
  It waits in a GC-safe region, so it never holds up a garbage collection, and
  it writes due snapshots itself. `-t 1` keeps the interval too, and no
  interactive thread is needed. During a native call that never reaches a GC
  safepoint, a write that triggers a collection still waits for that call to
  return; `treebars show` now names that cause when it reports a snapshot as
  stale.

## 0.1.13

- Add `window.treebarRender(target, snapshot)` to `htmx_treebar_script()`. A
  page with no Julia at run time, such as a static page whose Web Worker does
  the work, draws a progress tree from a plain snapshot. The markup equals the
  frame `htmx_ws_render` writes, so styles, pill toggles, ticking clocks and
  translated words work unchanged. The snapshot keys are documented on
  `htmx_treebar_script`.
- The `data-treebar-texts` attribute of a tree in a language other than
  English now also carries the words a tree is drawn with (states, pills,
  "Starting..."). A tree whose texts differ from English only in those words
  now carries the attribute.

## 0.1.12

- Add phases to explicitly instrumented eager comprehension element blocks.
  Direct plain, interpolated and conditional markers prepare their labels
  once per element, preserve returned values and use the existing transient
  phase lifecycle, including failed-phase retention and pending cleanup.
- **Breaking:** stray interpolated phase markers now raise the same expansion
  error as plain and conditional markers. Put markers directly in an explicit
  progress block, loop body or supported eager comprehension element block.

## 0.1.11

- Fix: threaded progress uses iterator size traits to select its counter.
  On Julia 1.11 and later, `Threads.@threads :greedy` accepts unsized inputs
  such as filters and channels without calling `length` or traversing them
  before work starts. Known-length inputs retain determinate counters.

## 0.1.10

- Fix: mirror detach and shutdown release observation hooks safely while child
  sets change. Closing a mirror clears retained queues and phase-plan indexes,
  and late callbacks cannot refill them. Other observers keep their hooks.
- Fix: a failed opening snapshot write removes its temporary file before
  propagating the error.

## 0.1.9

- Fixed: skipping a running or terminal node leaves its parent link and
  children unchanged, matching the documented no-op behavior. Only skipped
  nodes perform recursive pending cleanup and transient detachment.

## 0.1.8

- Fixed: concurrent first updates to the same annotation key create one child.
- Fixed: an initial busy-retry clock error marks the waiting node failed.
- Fixed: failed transient children stay attached after wrapper finalization,
  so their failure remains visible. This applies to `with_progress`,
  `with_prepared_progress`, `@progress` and `progress_map`, and to the Python
  writer's scopes (Python package 0.1.1). Cleanup still skips pending children
  and removes successful transient nodes.

## 0.1.7

- New: a Python process can report a Treebars tree and keep a live snapshot
  file of it without Julia. `python/treebars.py` (standard library only,
  Python 3.8+, installable with `pip install "treebars @
  git+https://github.com/nsiccha/Treebars.jl@<commit>#subdirectory=python"`)
  offers `with_progress`, `with_prepared_phases`, `with_prepared_progress`,
  `update_progress`, `IncrementBy`, `reuse_progress`, `snapshot_progress` and
  `render_text` with Treebars.jl's meanings, and writes the same file
  `snapshot_progress` writes, so `bin/treebars` and the KB's `/compute` page
  (`KB_PROGRESS_FILE`) read it unchanged. `with_progress("state", …,
  snapshot=path)` opens a root that writes its final snapshot after the root
  ended; `snapshot=None` writes no file. The test suite checks that the Python
  renderer prints exactly what `render_text` prints.

## 0.1.6

- New: a progress tree can be shown live in another process.
  `mirror_progress(send, node; interval=0.05)` (also a do-block form) follows
  the tree and passes `ProgressFrame`s to `send`; `progress_replica(target;
  on_interrupt)` plus `apply_frame!(replica, frame)` turn them into an ordinary
  `ProgressNode{StateProgress}` tree under `target`, which every renderer and
  poller draws as it draws the source. `request_interrupt!` on the replica
  calls `on_interrupt(id)`, and `request_interrupt!(mirror, id)` passes the
  request on to the source node. `close`, `isopen` and `flush` work on a
  `ProgressMirror`. Frames carry only what changed; the first and final ones
  carry the whole tree.
- `request_interrupt!` now counts as a change of the tree: an open snapshot
  file that is due writes the "interrupt requested" marker at once instead of
  at the next other change.
- An app's own words for a package's notes (`treebar_texts(…, table => (…))`)
  now also apply to a copy of that table with the same words, such as one in a
  note that came from another process. Two different tables with exactly the
  same words are therefore treated as one.

## 0.1.5

- A pushed answer (`window.treebarUpdatePoller`) is now offered to
  `htmx:beforeSwap` on the polling element before it lands, as htmx offers a
  poll answer. It was swapped directly, so a page's swap gate or rewrite never
  saw it. The detail has a poll answer's fields, without `xhr` since no request
  ran, plus `treebarPushed: true`. A listener can skip the answer
  (`shouldSwap = false` or `preventDefault()`), which still confirms the poller
  live, or change `serverResponse`, `target`, `selectOverride`, `ignoreTitle`
  and the style in `swapOverride` (its modifiers have no effect). A listener
  that reads `detail.xhr` unguarded now throws on a pushed answer, which the
  browser reports; the answer still lands. Guard it.

## 0.1.4

- A poller's first pushed answer (`window.treebarUpdatePoller`) no longer
  aborts a poll already in flight. htmx reports every aborted request as an
  error, so each such push wrote two `console.error` lines and fired
  `htmx:error` twice on a healthy page. That poll now finishes and its answer
  is dropped before htmx reads it: it changes nothing on the page, and the
  page's own `htmx:beforeOnLoad` listeners do not see it. Its bytes are still
  downloaded, at most one poll per time a poller enters push mode. If it fails,
  htmx still reports that, but the poller does not read "Connection lost" on
  its account while the push source is alive. Failed polls of a poller that is
  not pushed are reported as before.

## 0.1.3

- A phase marker's label may be a conditional choosing between string
  literals: `@progress fast ? "Quick fit" : "Full fit"`, or an `if` /
  `elseif` / `else` chain whose every branch is a string. It is evaluated once,
  before any phase runs, like an interpolated label, and works wherever
  `@progress "label"` does (`begin` blocks, loop bodies, `@progress_scope`,
  DynamicObjects property bodies). Before, the marker was read as a wrapper
  around plain code: no phase appeared and its time went to the previous
  phase, with no warning.
- A one-argument `@progress x` inside a `@progress` block that would do
  nothing now fails at macro expansion, naming `@progress "$(x)"` for a
  computed label, `@progress "label" x` for a node of its own, or plain `x`.
  This applies when `x` is a name, a call, an index, or a conditional that is
  not between strings, and `x` contains no loop or nested `@progress`. Such a
  form used to run as plain code and add no node. One-argument loops, `map`,
  comprehensions, `begin … end` blocks, assignments (`@progress name = …`,
  DynamicObjects' property marker), definitions and macro calls are lowered as
  before.

## 0.1.2

- A `@progress node begin … end` block (and `Treebars.@progress_scope node
  begin … end`) finishes its last phase when the block ends. Before, a block
  that ran its phases on a node it did not create left that phase `▶` running,
  its time growing, until something finalized the node, so a caller that kept
  working under the node showed the block's last phase as the current one. On
  an early `return` or `break` the phase control was in finishes the same way.
  A dependant that relies on this states `[compat] Treebars = "0.1.2"`.

## 0.1.1

- `snapshot_progress(node, path; interval=2, phase_overview=false)` keeps the
  `render_text` of a progress tree in a file while a run goes on, so another
  process can follow a headless run: `cat path`, or `bin/treebars watch path`.
  The file is replaced whole every `interval` seconds at most (temp file plus
  rename), never appended to, and starts with a line naming its state (`live`
  or `final`), the writing process and the time. The do-block form
  `snapshot_progress(f, node, path)` runs `f()` and then writes the final
  snapshot; the handle form returns a `ProgressSnapshot` to `close`. A thread
  that changes the tree writes a due snapshot itself, so a run whose threads
  never yield still updates its file.
- `bin/treebars show FILE` prints a snapshot with its age, and reports a live
  snapshot that has not been written for far longer than its interval as
  stale. `bin/treebars watch FILE [SECONDS]` redraws it until it is final.
