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
    render_text, phase_overview, snapshot_progress, ProgressSnapshot, replace_file,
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
    polling_fetchindex(render_result, ip, keys...; kwargs...)

Generic fetchindex + HTMX polling + progress rendering pattern. Implementation
lives in the HTMXObjects package extension — load `HTMXObjects` to activate
it.

Renders the running progress tree inside a `.treebar-poller` wrapper; each
poll only swaps the inner fragment, so pill toggle state on the wrapper
survives while work is live. Completion terminalizes the stable wrapper as
`.treebar-terminal`, removes poll transport and controls, and leaves the
rendered result plus any frozen progress record. Three response shapes are
handled automatically:

- the IP's value is a `Pending` handle (compute still in flight) → renders the
  progress tree (and an optional Stop button if `cancel_url` is provided);
- the compute failed → `fetchindex` re-throws so HTMXObjects' route-error
  machinery renders the exception as an error article and the polling loop
  stops naturally;
- the value is done → calls `render_result(rv)`.

Common kwargs:

- `poll_url::String` — URL to poll while running (use `query_url`).
- `label::String` — label shown in the running-state article header.
- `cancel_url::String` — optional URL for a "Stop" button.
- `poll_interval::String` — HTMX polling interval (default `"200ms"`).
- `force::Bool` — passed through to `fetchindex`; default `false`.

See the HTMXObjects extension source for the full call signature.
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
