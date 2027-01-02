module Treebars

using Dates: Dates, DateTime, Millisecond, now, canonicalize, CompoundPeriod, value
using OrderedCollections: OrderedSet, OrderedDict

export @progress, @phases, @with_progress, with_progress, with_prepared_progress, with_prepared_phases, progress_map,
    initialize_progress!, update_progress!, fail_progress!, finalize_progress!,
    BusyRetryPolicy, ResourceBusy, ResourceAcquired, BusyRetryExhausted, with_busy_retry,
    add_child!,
    ProgressNode, StateProgress, htmx_render, htmx_render_children, htmx_treebar_styles, htmx_treebar_script, ws_progress, htmx_ws_render, htmx_ws_progress,
    polling_fetchindex, htmx_render_board, htmx_ws_render_board, ws_board,
    is_pending, is_running, is_finished, is_failed, is_skipped, is_reused, is_displayed, duration, eta, short_duration,
    prepare_progress!, start_progress!, skip_progress!, reuse_progress!,
    request_interrupt!, interrupt_requested, throw_if_interrupted, ProgressInterrupted,
    round2, short_string, Fraction,
    render_text, phase_overview, snapshot_progress, ProgressSnapshot, replace_file, replace_staged_file,
    mirror_progress, ProgressMirror, ProgressFrame, progress_replica, ProgressReplica, apply_frame!,
    TreebarTexts, treebar_texts, TreebarNotes, TreebarNote, treebar_notes, treebar_note, ByteSize

BACKEND = Ref{Any}(nothing)

include("threadsafe.jl")
include("interface.jl")
# Before implementation.jl: a node's message can be a `TreebarNote`.
include("texts.jl")
include("implementation.jl")
include("phase_overview.jl")
function round2 end
function short_string end
include("formatting.jl")
include("text.jl")
include("client_snapshot.jl")
include("tracking.jl")
include("writer_threads.jl")
include("replace_file.jl")
include("snapshot.jl")
include("mirror.jl")
include("convenience.jl")
include("macros.jl")
include("busy_retry.jl")
include("dispatch_parent.jl")

"""
    polling_fetchindex(render_result, ip, keys...; poll_url=nothing,
                       poll_context=nothing, poll_interval="200ms",
                       keep_progress=true, show_failed_progress=Returns(true),
                       sync=false, kwargs...)
    polling_fetchindex(ws::WebSocket, render_result, ip, keys...;
                       id="treebar-progress", interval=0.1, kwargs...)

Show progress as an indexed property `ip` computes a value for `keys...`.
Load both `HTMXObjects` and `HTTP` to activate these methods. Both accept a
`do` block as the renderer. Treebars resolves pending work before calling
`render_result(value)`, so use the value directly. Omit the renderer to use
`identity` for an `IndexableProperty`.

For HTTP polling, return the HTML fragment from the route. Set `poll_url` to
the URL for the same property and keys. While work runs, htmx requests that
URL every `poll_interval` and replaces only the inside of `.treebar-poller`,
preserving the viewer's choices. The final fragment stops polling and the
page script changes the wrapper to `.treebar-terminal`.

- By default (`keep_progress=true`, `sync=false`), success leaves a frozen
  progress tree collapsed below the result. If the computation or renderer
  fails, Treebars records the error through `HTMXObjects.safely` and returns
  a final error article with the tree open. Since 0.1.20, either outcome
  omits the Progress box when the tree has nothing to display.
- To leave the tree out for some errors, such as input the viewer can correct,
  pass `show_failed_progress=(err, ctx) -> …` and return `false` for them.
  Treebars calls it after recording the error, with the exception and the
  error context described below (`nothing` without one). `err` may wrap the
  original exception, which `HTMXObjects.unwrap_error(err)` returns. The
  error article and the end of polling stay the same.
- With `keep_progress=false`, the result has no frozen tree and failures
  propagate to the caller, without a call to `show_failed_progress`.
- With `sync=true`, wait for the value and return the final HTML fragment
  without polling or keeping a tree. Failures propagate regardless of
  `keep_progress`. The result still has the HTML wrapper.

Use `poll_context=__self__` on a route with a `force` field to derive the
poll URL and error context. This overrides `poll_url` and `force`, and sets
`force=false` on subsequent polls. Without a context, you can pass `error_obj`
and `req` for the route's error hooks and request log.

Other HTTP options control the live view and where the work appears.

- Use `label` to name the work and `cancel_url` with that label to point a
  Stop button at your own route. Stopping the work is up to that route.
- `chrome=:quiet` collapses the expanded badge and tree to a strip.
  `pause=false` hides the pause control. Pausing only freezes the view.
- `parent=:auto` follows the dispatch caller when available. Pass a progress
  node to attach the live tree there, or `nothing` to keep it separate.
  Set `track_job=false` to skip reporting the work to HTMXObjects' job ledger.

For WebSocket delivery, pass the socket from an `@ws` route as
`polling_fetchindex(__ws__, ip, keys...) do value`. While work is pending,
[`ws_progress`](@ref) sends the live tree every `interval` seconds. On success
Treebars sends the rendered result as one final frame and returns `nothing`.
Use the same `id` for the frames and the target element on the page.

Since 0.1.17 the WebSocket form accepts `do` syntax and propagates both
computation and renderer errors to the caller. A computation that fails
while streaming sends its failed tree first. HTMXObjects logs errors that
escape an `@ws` route. A disconnect stops delivery and lets the work finish.

Both forms accept `force=false`, `phase_overview=false` and `texts=nothing`.
See [`htmx_render`](@ref) for the display options. Other keywords pass to
`fetchindex` along with `force`.
"""
function polling_fetchindex end

# A snapshot file the program never closed is marked final when Julia exits,
# and Treebars' own threads (src/writer_threads.jl) park before it shuts down.
function __init__()
    atexit(_close_open_snapshots)
    atexit(_release_mirror_sender)
end

include("precompile.jl")

end # module Treebars
