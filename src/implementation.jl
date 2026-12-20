struct IncrementBy{di}
    IncrementBy(di) = new{di}()
end

# Prepared phase counts outlive transient phase nodes, without retaining them.
# Only prepared-phase owners allocate a group; ordinary counters keep nothing.
# `key` is the plan's overview identity: its declared identity plus the
# enclosing prepared phase it was declared in (`declarer`, by plan key and
# index — never a node or group reference, so no detached tree is retained).
mutable struct _PhaseGroup
    lock::ReentrantLock
    ancestor::Union{Nothing,_PhaseGroup}
    key::Any
    declarer::Any
    host::String
    keys::Tuple
    labels::Vector{Union{Nothing,String}}
    counts::Matrix{Int}
    items::Int
end

struct _PhaseMembership
    group::_PhaseGroup
    index::Int
end

# `mutable` with all-`const` fields: the node is never reassigned, but a node's
# IDENTITY is what every container keys on — `children` sets (`push!`/`pop!` on
# attach/detach), the renderers' per-pass `IdSet` dedup, DO's repeat
# `add_child!`. For an immutable struct `objectid`/`hash` are structural and
# recurse through the boxed `parent` field, i.e. cost O(depth) (~70 ns per
# ancestor, measured) on every one of those operations; a mutable node hashes
# by address in O(1). Two distinct nodes are never structurally equal (each owns
# a fresh `interrupt` Atomic), so `===` means the same thing either way.
# (Kept ABOVE the docstring: a comment between a docstring and its definition
# detaches the docstring, which broke the docs build's `ProgressNode` @refs.)
"""
    ProgressNode{I,M,C}

A node with backend state, a parent and children. Obtain nodes through
[`with_progress`](@ref) or [`with_prepared_phases`](@ref); use the public
lifecycle and query functions rather than mutating backend fields.
"""
mutable struct ProgressNode{I,M,C}
    const impl::I
    const meta::M
    const parent::Union{ProgressNode,Nothing}
    const children::C
    # Backend-agnostic, and atomic rather than lock-guarded so a runner can
    # poll `interrupt_requested` in a hot loop while a controller on another
    # thread flips it.
    const interrupt::Threads.Atomic{Bool}
    # `_attach=false` (a mirror replica, src/mirror.jl) records `parent` as the
    # creating parent without adding the node to its children: the replica
    # adds it where the frames say, in their order.
    function ProgressNode(impl, meta=(;propagates=false); parent=nothing, children=ThreadsafeSet{ProgressNode}(), _attach::Bool=true)
        rv = new{typeof(impl),typeof(meta),typeof(children)}(
            impl, meta, parent, children, Threads.Atomic{Bool}(false)
        )
        _attach && !isnothing(parent) && push!(parent.children, rv)
        # Like every lifecycle change below: an open snapshot file or a mirror
        # may be due an update (src/snapshot.jl, src/mirror.jl).
        _progress_changed(impl)
        rv
    end
end

ProgressNode(children::AbstractVector; description="", kwargs...) =
    ProgressNode(StateProgress(; description, kwargs...), (;propagates=false);
        children=ThreadsafeSet{ProgressNode}(filter(!isnothing, children)))

root(node::ProgressNode) = isnothing(node.parent) ? node : root(node.parent)

"""
    add_child!(parent, child)

Attach `child` as a child of `parent`. No-op when either argument is `nothing`,
which makes it safe to use with optional/disabled progress trees.
"""
add_child!(parent::ProgressNode, child::ProgressNode) = push!(parent.children, child)
add_child!(::Nothing, ::Any) = nothing
add_child!(::Any, ::Nothing) = nothing

function request_interrupt!(node::ProgressNode)
    node.interrupt[] = true
    # The marker shows in snapshot files and mirrors, and a mirror replica
    # passes the request on to the node it mirrors (src/mirror.jl).
    _progress_changed(node.impl)
    _forward_interrupt(node)
    node
end
# Walks `parent` (the creating parent), not `.children` reachability: a node DO
# also attaches under other trees via `add_child!` is interrupted by its own
# lineage only, so a request on one caller's tree cannot stop shared work.
interrupt_requested(node::ProgressNode) = node.interrupt[] || interrupt_requested(node.parent)

"""
    ProgressInterrupted(node)

Thrown by [`throw_if_interrupted`](@ref) when an interrupt was requested on
`node` or one of its ancestors. `node` is the node that was checked.
"""
struct ProgressInterrupted <: Exception
    node::ProgressNode
end
Base.showerror(io::IO, e::ProgressInterrupted) =
    print(io, "ProgressInterrupted: interrupt requested for ", e.node)

"""
    throw_if_interrupted(node) -> nothing

Throw [`ProgressInterrupted`](@ref) if [`interrupt_requested`](@ref)`(node)`,
else return `nothing` — the one-line opt-in for work that aborts. Under
`@progress` / `with_progress` the exception fails the node like any other
error. A runner that should instead stop *cleanly* (finish its node, keep a
partial result) checks [`interrupt_requested`](@ref) and returns. No-op for
`nothing`.
"""
throw_if_interrupted(node) = interrupt_requested(node) ? throw(ProgressInterrupted(node)) : nothing

# Render-side, shared by `render_text` and `htmx_render`: the node a request was
# made ON shows it until that node terminates, so whoever clicked Stop sees it
# registered while the runner winds down. Own flag only — repeating one request
# on every descendant would bury the tree in markers. A terminal node drops it:
# by then the runner has answered (or ignored) the request.
_shows_interrupt_request(node::ProgressNode) = node.interrupt[] && (isrunning(node) || is_pending(node))

istransient(node::ProgressNode) = get(node.meta, :transient, false)
propagates_finalization(node::ProgressNode) = get(node.meta, :propagates, false)
labels(node::ProgressNode) = get(node.meta, :labels, nothing)

"""
    is_displayed(node) -> Bool

Whether a node is allowed to render. An explicit `displayed=false` makes it
transparent: its children render one level up, while its lifecycle still runs.
Unset and explicit `true` both return true. With no explicit preference, a
bare wrapper without a description, message or counter is also inlined by
the renderer. Set `displayed=true` to show such a wrapper.
"""
is_displayed(node::ProgressNode) = get(node.meta, :displayed, true) !== false
is_displayed(::Nothing) = false

# Raw three-state display preference: `true`/`false` when set explicitly via
# `displayed=`, or `nothing` when the caller expressed none. `_renders_self`
# uses this to tell "explicitly show/hide" apart from "decide automatically".
_display_pref(node::ProgressNode) = get(node.meta, :displayed, nothing)
# `_is_bare_wrapper` / `_renders_self` are defined below, after the
# `StateProgress` struct, since their dispatch mentions that type.

# Initialize a child progress node. `displayed` is a three-state preference:
# `false` = transparent passthrough, `true` = always render, `nothing`
# (default) = let the render side decide (bare wrappers inline). Lifecycle is
# unaffected either way — this is render-side only.
#
# `annotation` marks a `key: value` annotation label (set by `_update_labels!`):
# its "duration" is just the parent's lifetime, so the render side suppresses
# the duration suffix on it (a plain message work-leaf, `annotation=false`, keeps
# the suffix). Consumed here (a render-side flag), not forwarded to the impl.
function initialize_progress!(node::ProgressNode, args...; transient=false, propagates=false, displayed=nothing, annotation=false, kwargs...)
    ProgressNode(
        initialize_progress!(node.impl, args...; transient, propagates, kwargs...),
        (; propagates, transient, displayed, annotation, labels=ThreadsafeDict{Symbol,Any}());
        parent=node
    )
end

prepare_progress!(node::ProgressNode, args...; kwargs...) =
    initialize_progress!(node, args...; pending=true, kwargs...)

start_progress!(node::ProgressNode) = (start_progress!(node.impl); node)

# Update: forward to impl, then handle kwargs as labeled sub-nodes
update_progress!(node::ProgressNode; kwargs...) = update_progress!(node, IncrementBy(1); kwargs...)
function update_progress!(node::ProgressNode, i; kwargs...)
    update_progress!(node.impl, i)
    _update_labels!(node; kwargs...)
end
update_progress!(node::ProgressNode, ::Nothing; kwargs...) = _update_labels!(node; kwargs...)
function update_progress!(node::ProgressNode, msg::AbstractString; kwargs...)
    update_progress!(node.impl, msg)
    _update_labels!(node; kwargs...)
end

# Handle kwargs as labeled child nodes (like WarmupHMC's labels pattern)
function _update_labels!(node::ProgressNode; kwargs...)
    labs = labels(node)
    isnothing(labs) && isempty(kwargs) && return node
    for (key, value) in pairs(kwargs)
        skey = replace(string(key), "_" => " ")
        description = "$skey:"
        sjob = if !isnothing(labs)
            get(labs, key, nothing)
        else
            nothing
        end
        if isnothing(sjob)
            if isnothing(labs)
                initialize_progress!(node; description, key, value=string(value), transient=false, annotation=true)
                continue
            end
            # Creation attaches a child, so it must share the dictionary's
            # transaction with insertion. Separate get/set locks race here.
            created = Ref(false)
            sjob = get!(labs, key) do
                child = initialize_progress!(node; description, key, value=string(value), transient=false, annotation=true)
                created[] = true
                child
            end
            created[] && continue
        end
        update_progress!(sjob, string(value))
    end
    node
end

function fail_progress!(node::ProgressNode, args...; kwargs...)
    fail_progress!(node.impl, args...; kwargs...)
    # collect() snapshot — a child failing may mutate node.children mid-walk
    for child in node.children
        isrunning(child) && fail_progress!(child, args...; kwargs...)
    end
    propagates_finalization(node) && !isnothing(node.parent) && isrunning(node.parent) && fail_progress!(node.parent, args...; kwargs...)
    # Intentional asymmetry with finalize_progress!: failed transient nodes stay
    # pinned to their parent so htmx_render_children's "N failed" pill can show
    # them until the user retries (which clears the DO cache entry).
end

function finalize_progress!(node::ProgressNode)
    finalize_progress!(node.impl)
    # collect() snapshot — a transient child detaches itself mid-walk
    for child in node.children
        if isrunning(child)
            finalize_progress!(child)
        elseif is_pending(child)
            # This node is done, so a child still waiting to start never will.
            # Terminating it as skipped is what stops a ✓ parent from hanging
            # over `·` pending children on a request that completed minutes ago
            # — the shape a bypassed phase left behind before `skip_progress!`
            # existed. Covers every hand-rolled `prepare_progress!` caller, not
            # just the two phase macros.
            skip_progress!(child)
        end
    end
    propagates_finalization(node) && !isnothing(node.parent) && isrunning(node.parent) && finalize_progress!(node.parent)
    # Wrappers finalize in `finally`, including after `fail_progress!`.
    # Keep the failed node visible while still cleaning up pending children.
    if istransient(node) && !isnothing(node.parent) && !is_failed(node)
        pop!(node.parent.children, node, nothing)
    end
end

function skip_progress!(node::ProgressNode)
    skip_progress!(node.impl)
    # The backend may decline to skip a running/terminal node, or have no
    # pending state. Its no-op must also preserve the node's children/link.
    is_skipped(node) || return nothing
    # A pending node normally has no children (they are attached as it runs),
    # but if it does they are pending too and equally never going to run.
    for child in node.children
        is_pending(child) && skip_progress!(child)
    end
    # Detach transients exactly as finalize_progress! does. The `fail_progress!`
    # asymmetry (failed transients stay pinned so the "N failed" pill survives
    # until the user retries) deliberately does NOT extend here: a skipped node
    # carries no error to come back to, and pinning one would accumulate a fresh
    # set under every iteration of a transient per-iteration wrapper.
    if istransient(node) && !isnothing(node.parent)
        pop!(node.parent.children, node, nothing)
    end
end

# StateProgress: a thread-safe progress backend that stores state for inspection.
# Useful for remote/web progress (HTMXObjects, polling, etc.)
"""
    StateProgress

The thread-safe state backend selected by `:state`. It retains labels,
counters, messages and lifecycle state for text, snapshot and web views.
Query it through [`is_pending`](@ref), [`is_running`](@ref),
[`is_finished`](@ref), [`is_failed`](@ref), [`is_skipped`](@ref) and
[`is_reused`](@ref), rather than reading its storage fields.
"""
mutable struct StateProgress
    lock::ReentrantLock
    description::String
    N::Union{Int,Nothing}
    i::Int
    message::Union{String,TreebarNote}  # a note is written in the renderer's language
    running::Bool
    failed::Bool
    reused::Bool
    # The two timestamps plus two Bools encode all six lifecycle states; there
    # is no separate state field. `failed` and `reused` exist only because
    # "finished" vs "failed" vs "reused" is NOT derivable from timestamps —
    # "skipped" is:
    #
    #   started_at   finalized_at   failed  reused  →  state
    #   ───────────  ─────────────  ──────  ──────     ───────
    #   nothing      nothing        false   false      pending    (enumerated, not yet run)
    #   set          nothing        false   false      running
    #   set          set            false   false      finished   (ran, completed)
    #   any          set            true    any        failed     (ran, threw)
    #   nothing      set            false   false      SKIPPED    (never ran, never will)
    #   any          set            false   true       REUSED     (result already available)
    #
    # The skipped row is why `finalize_progress!`/`fail_progress!` backfill
    # `started_at` and `skip_progress!` deliberately does NOT: "terminal but
    # never started" is exactly the combination that says the phase was
    # pre-enumerated and then bypassed. `reuse_progress!` does not backfill it
    # either: a phase reused before it was entered did no work and has no
    # duration, while one reused after entering keeps the time spent finding
    # out. A failure outranks reuse — an exception thrown after the reuse is
    # still the error that phase must show.
    started_at::Union{DateTime,Nothing}  # nothing = never started (pending, skipped, or reused unentered)
    finalized_at::Union{DateTime,Nothing}
    phase_groups::Union{Nothing,OrderedDict{Any,_PhaseGroup}}
    phase_member::Union{Nothing,_PhaseMembership}
    # The mirrors following this node (src/mirror.jl), `nothing` when none.
    @atomic track::Any
    function StateProgress(; description="Running...", N=nothing, pending=false, _phase_member=nothing)
        sp = new(ReentrantLock(), description, N, 0, "",
            !pending, false, false, pending ? nothing : now(), nothing, nothing, _phase_member, nothing)
        isnothing(_phase_member) || _record_phase_transition!(sp, 1)
        sp
    end
end

# A node is a *bare wrapper* when it would render as a pure structural level —
# no description, no running message, no counter — i.e. its only content is its
# children. Such a node carries no information of its own, so with no explicit
# display preference the render side inlines it (hoisting its children).
# Non-`StateProgress` impls are never treated as bare. Defined here (after the
# StateProgress struct) so the type is in scope for the method signature.
_is_bare_wrapper(node::ProgressNode{<:StateProgress}) =
    isempty(node.impl.description) && _isempty_text(node.impl.message) && isnothing(node.impl.N)
_is_bare_wrapper(::ProgressNode) = false

# Render-time first-seen dedup for one render PASS (not a lifecycle op). DO
# intentionally attaches the same substatus node under multiple caller trees
# (`getstatus`/`_attach_fetched!` in DynamicObjects), so `.children`
# reachability is a DAG, not a tree — a shared node can appear under more
# than one parent within a single rendered tree. `.parent`/`add_child!` stay
# untouched (reparenting would need retroactively removing edges once a
# "proper" parent hangs in later); instead the renderer threads an identity
# `seen` set through one descent and skips every encounter after the first.
# A FRESH `seen` per top-level render call is what keeps the same node
# rendering once per DIFFERENT tree (a different pass ⇒ a different `seen`).
# `IdSet` (identity, not `==`/`hash`) so two structurally-equal-but-distinct
# nodes never collide.
_first_seen!(seen::Base.IdSet{ProgressNode}, node::ProgressNode) =
    node in seen ? false : (push!(seen, node); true)

# Render-side display decision, sharper than `is_displayed`: an explicit
# `displayed=false` hides, an explicit `displayed=true` always shows, and with
# no preference set the node shows iff it is not a bare wrapper. When `false`
# the node emits nothing and its children hoist one level up.
function _renders_self(node::ProgressNode)
    pref = _display_pref(node)
    pref === false && return false
    pref === true && return true
    !_is_bare_wrapper(node)
end
_renders_self(::Nothing) = false

# Walk `node.children` and replace each non-self-rendering child with its own
# (recursively flattened) children. A child does not render itself when it is
# explicitly `displayed=false` OR it is a bare wrapper with no display
# preference set (see `_renders_self`). Pure render-time transform; the
# underlying tree is unchanged. Returns a flat Vector{ProgressNode},
# preserving iteration order.
#
# Lives HERE rather than in a render backend because both renderers need it —
# the HTMXObjects extension's `htmx_render` and the core text renderer
# (`render_text`, src/text.jl). Two copies would be free to drift, and a text
# dump that disagreed with the browser about which nodes exist is worse than
# no text dump at all: the whole point of the text form is to verify what the
# live render will show.
# Visible siblings are claimed before descending into any of them. Remember
# transparent nodes too: flattening first and deduplicating afterwards expands
# every path through a shared hidden DAG, potentially exponentially many times.
# The Bool remembers whether a hidden branch contains a visible node, even if
# that node was already claimed. HTML uses this to distinguish an empty branch
# ("Starting...") from a branch whose contents are shown elsewhere.
struct _DisplayTraversal
    seen::Base.IdSet{ProgressNode}
    hidden::IdDict{ProgressNode,Bool}
end
_DisplayTraversal(seen=Base.IdSet{ProgressNode}()) =
    _DisplayTraversal(seen, IdDict{ProgressNode,Bool}())

function _append_hidden!(out, node, walk::_DisplayTraversal)
    haskey(walk.hidden, node) && return walk.hidden[node]
    walk.hidden[node] = false # also breaks cycles through transparent nodes
    # An explicit stack avoids both recursive vector copying and call-stack
    # growth for long chains of transparent wrappers.
    stack = Tuple{ProgressNode,Vector{ProgressNode},Int,Bool}[
        (node, collect(node.children), 1, false)]
    found = false
    while !isempty(stack)
        parent, children, i, found = pop!(stack)
        if i > length(children)
            walk.hidden[parent] = found
            if !isempty(stack)
                p, cs, j, previous = pop!(stack)
                push!(stack, (p, cs, j, previous | found))
            end
            continue
        end
        child = children[i]
        if _renders_self(child)
            _first_seen!(walk.seen, child) && push!(out, child)
            push!(stack, (parent, children, i + 1, true))
        elseif haskey(walk.hidden, child)
            push!(stack, (parent, children, i + 1, found | walk.hidden[child]))
        else
            push!(stack, (parent, children, i + 1, found))
            walk.hidden[child] = false
            push!(stack, (child, collect(child.children), 1, false))
        end
    end
    found
end

function _displayed_children(node::ProgressNode, walk::_DisplayTraversal)
    push!(walk.seen, node)
    out = ProgressNode[]
    found = false
    for child in node.children
        if _renders_self(child)
            found = true
            _first_seen!(walk.seen, child) && push!(out, child)
        else
            found |= _append_hidden!(out, child, walk)
        end
    end
    out, found
end

_flatten_displayed_children(node::ProgressNode) =
    first(_displayed_children(node, _DisplayTraversal()))

"""
    is_pending(s)

`true` when a progress node has been created (via [`prepare_progress!`](@ref))
but not yet started and has not been terminated — i.e. it is still expected
to run. Defined on `StateProgress` and on `ProgressNode{<:StateProgress}`;
`false` for backends without a pending concept and for `nothing`.

A node that was pre-enumerated and then bypassed is [`is_skipped`](@ref), not
pending — see the state table on `StateProgress`.
"""
is_pending(s::StateProgress) = isnothing(s.started_at) && isnothing(s.finalized_at)

"""
    is_running(s)

`true` when a progress node has been started (via [`start_progress!`](@ref) or
an eager `initialize_progress!`) and not yet finalized or failed.

For backends without lifecycle timestamps (e.g. Term.jl jobs), answers from
the backend's own running flag instead — see `isrunning`.
"""
is_running(s::StateProgress) = !isnothing(s.started_at) && isnothing(s.finalized_at)

"""
    is_finished(s)

`true` when a progress node ran and was finalized successfully (via
[`finalize_progress!`](@ref)). A node that never started is
[`is_skipped`](@ref), not finished, and a node whose result was reused is
[`is_reused`](@ref).

For backends without lifecycle timestamps, `true` when the node is neither
running nor failed — see `isrunning`.
"""
is_finished(s::StateProgress) =
    !isnothing(s.finalized_at) && !isnothing(s.started_at) && !s.failed && !s.reused

"""
    is_failed(s)

`true` when a progress node has been finalized as a failure (via
[`fail_progress!`](@ref)).

`false` for backends without a failure concept (e.g. Term.jl, which neither
records nor displays failure): a failed Term node reads finished, so check
for the propagated exception instead.
"""
is_failed(s::StateProgress) = !isnothing(s.finalized_at) && s.failed

"""
    is_skipped(s)

`true` when a progress node was pre-enumerated but never entered, and never
will be — control flow left the enclosing block (an early `return`/`break`, or
an exception raised in an earlier phase) before reaching it. Set by
[`skip_progress!`](@ref).

Distinct from [`is_pending`](@ref) ("will run, hasn't yet") and from
[`is_failed`](@ref) ("ran and threw"): a skipped node has no duration, no error
and no started timestamp. `false` for backends without the concept and for
`nothing`, so a `Term`/disabled backend is unaffected.
"""
is_skipped(s::StateProgress) =
    isnothing(s.started_at) && !isnothing(s.finalized_at) && !s.failed && !s.reused

"""
    is_reused(s)

`true` when a progress node's result was already available, so the work it
stands for was not done — a cache hit, or output prepared by an earlier run.
Set by [`reuse_progress!`](@ref).

Distinct from [`is_finished`](@ref) ("ran and completed") and from
[`is_skipped`](@ref) ("never entered, and its result does not exist"): a reused
phase is a success whose output exists. It has a duration only when it was
entered before being marked reused. `false` for backends without the concept
(Term.jl, where [`reuse_progress!`](@ref) finalizes instead) and for `nothing`.
"""
is_reused(s::StateProgress) = !isnothing(s.finalized_at) && s.reused && !s.failed

# One classification for phase counters, HTML and client snapshots. The names
# follow the storage order of the phase matrix, independent of display order.
const _STATUS_NAMES = ("pending", "running", "finished", "failed", "skipped", "reused")
_phase_state_index(sp::StateProgress) =
    is_pending(sp) ? 1 : is_running(sp) ? 2 : is_failed(sp) ? 4 :
    is_skipped(sp) ? 5 : is_reused(sp) ? 6 : 3
_status_string(sp::StateProgress) = _STATUS_NAMES[_phase_state_index(sp)]

"""
    duration(s)

Elapsed wall-clock time for a progress node as a `Dates.Period`. Returns
`Millisecond(0)` for pending, skipped, or never-entered reused nodes; for
running nodes counts up to `now()`; for finished/failed nodes, and reused nodes
that were entered, returns the frozen `finalized_at - started_at`.
"""
function duration(s::StateProgress)
    isnothing(s.started_at) && return Millisecond(0)
    (isnothing(s.finalized_at) ? now() : s.finalized_at) - s.started_at
end

"""
    eta(s)

Estimated wall-clock time remaining for a *determinate, running* progress
node, as a `Dates.Period`, or `nothing` when no estimate is meaningful.

A node qualifies only while it is [`is_running`](@ref) with a known total (`N`)
and at least one but not yet all steps done (`0 < i < N`); the estimate is the
linear extrapolation `elapsed * (N - i) / i` (the same formula the `Term`
backend uses for its `ETA:` column). Every other node — indeterminate
(`N === nothing`), pending, skipped, finished/failed, or a node still at `i == 0`
(no rate yet) — returns `nothing`, so a renderer shows an ETA only when one
exists. Read under the node's lock like [`duration`](@ref) (both render paths
already hold it).
"""
function eta(s::StateProgress)
    (isnothing(s.N) || !is_running(s) || s.i <= 0 || s.i >= s.N) && return nothing
    _eta(s, duration(s))
end

function _eta(s::StateProgress, elapsed::Millisecond)
    (isnothing(s.N) || !is_running(s) || s.i <= 0 || s.i >= s.N) && return nothing
    Millisecond(round(Int, value(elapsed) * (s.N - s.i) / s.i))
end

is_pending(node::ProgressNode{<:StateProgress}) = is_pending(node.impl)
is_running(node::ProgressNode{<:StateProgress}) = is_running(node.impl)
is_finished(node::ProgressNode{<:StateProgress}) = is_finished(node.impl)
is_failed(node::ProgressNode{<:StateProgress}) = is_failed(node.impl)
is_skipped(node::ProgressNode{<:StateProgress}) = is_skipped(node.impl)
is_reused(node::ProgressNode{<:StateProgress}) = is_reused(node.impl)
duration(node::ProgressNode{<:StateProgress}) = duration(node.impl)
eta(node::ProgressNode{<:StateProgress}) = eta(node.impl)

# Defaults for non-StateProgress (no pending concept) and disabled backend.
# A `nothing` phase is a no-op target, so it's neither pending nor running —
# with_prepared_phases' cleanup handler skips it.
is_pending(::Any) = false
is_pending(::Nothing) = false
# Running/finished answer from the backend's own flag (`isrunning`), so they
# agree with the finalize/fail walks on every backend; failure has no generic
# flag, so backends without the concept (Term.jl) answer `false`.
is_running(node::ProgressNode) = isrunning(node)
is_running(::Nothing) = false
is_finished(node::ProgressNode) = !isrunning(node) && !is_failed(node)
is_finished(::Nothing) = false
is_failed(::Any) = false
is_failed(::Nothing) = false
# Mirrors is_pending's defaults: a backend with no pending concept can have
# nothing to skip, so every render/cleanup site sees `false` and behaves
# exactly as it did before this state existed.
is_skipped(::Any) = false
is_skipped(::Nothing) = false
is_reused(::Any) = false
is_reused(::Nothing) = false
# No ETA concept for backends without a counter, or for a nil node.
eta(::Any) = nothing
eta(::Nothing) = nothing

isrunning(node::ProgressNode{<:StateProgress}) = is_running(node.impl)
isrunning(node::ProgressNode) = true

# Root initializer for the :state backend. Only `description`/`N`/`pending`
# reach `StateProgress`; node-meta kwargs a caller might pass (`transient`,
# `propagates`, `displayed`) are irrelevant to a parent-less root, so they are
# dropped rather than splatted into the constructor (which would error).
initialize_progress!(::Val{:state}; description="Running...", N=nothing, pending=false, kwargs...) = ProgressNode(
    StateProgress(; description, N, pending), (;propagates=false, labels=ThreadsafeDict{Symbol,Any}())
)
# A child's counter total arrives positionally or as `N=`; `nothing` (or
# omitting it) makes the child indeterminate.
initialize_progress!(sp::StateProgress, N::Union{Integer,Nothing}; kwargs...) =
    initialize_progress!(sp; N=_positional_N(N, kwargs), kwargs...)
function initialize_progress!(sp::StateProgress; description="Running...", N::Union{Integer,Nothing}=nothing, transient=false, propagates=false, key=nothing, value="", pending=false, _phase_member=nothing, kwargs...)
    child = StateProgress(; description, N, pending, _phase_member)
    child.message = value isa TreebarNote ? value : String(value)
    child
end

# Transition a pending node to running. Idempotent — no-op if already started.
# A terminal node is never restarted: a skipped or unentered reused node has no
# `started_at` either, and backfilling one would invent a duration (and a
# negative one, since `finalized_at` is earlier).
function start_progress!(sp::StateProgress)
    rv = lock(sp.lock) do
        previous = isnothing(sp.phase_member) ? 0 : _phase_state_index(sp)
        if isnothing(sp.started_at) && isnothing(sp.finalized_at)
            sp.started_at = now()
            sp.running = true
        end
        _record_phase_transition!(sp, previous)
    end
    _progress_changed(sp)
    rv
end

function update_progress!(sp::StateProgress, i::Integer)
    rv = lock(sp.lock) do
        if isnothing(sp.N)
            sp.message = string(i)
        else
            sp.i = clamp(i, 0, sp.N)
        end
    end
    _progress_changed(sp)
    rv
end
function update_progress!(sp::StateProgress, ::IncrementBy{di}) where {di}
    rv = lock(sp.lock) do
        sp.i = isnothing(sp.N) ? sp.i + di : clamp(sp.i + di, 0, sp.N)
    end
    _progress_changed(sp)
    rv
end
function update_progress!(sp::StateProgress, msg::AbstractString)
    rv = lock(sp.lock) do
        sp.message = String(msg)
    end
    _progress_changed(sp)
    rv
end
function update_progress!(sp::StateProgress, note::TreebarNote)
    rv = lock(sp.lock) do
        sp.message = note
    end
    _progress_changed(sp)
    rv
end
update_progress!(sp::StateProgress, ::Nothing) = nothing

function fail_progress!(sp::StateProgress, args...; kwargs...)
    rv = lock(sp.lock) do
        previous = isnothing(sp.phase_member) ? 0 : _phase_state_index(sp)
        sp.failed = true
        sp.running = false
        t = now()
        isnothing(sp.started_at) && (sp.started_at = t)
        sp.finalized_at = t
        _record_phase_transition!(sp, previous)
    end
    _progress_changed(sp)
    rv
end
function finalize_progress!(sp::StateProgress)
    rv = lock(sp.lock) do
        # A reused node is already terminal. Wrappers (`with_prepared_progress`,
        # the next phase marker) finalize the phase they entered after its body
        # called `reuse_progress!`; that must neither move `finalized_at` nor
        # backfill `started_at`.
        is_reused(sp) && return nothing
        previous = isnothing(sp.phase_member) ? 0 : _phase_state_index(sp)
        sp.running = false
        t = now()
        isnothing(sp.started_at) && (sp.started_at = t)
        sp.finalized_at = t
        _record_phase_transition!(sp, previous)
    end
    _progress_changed(sp)
    rv
end
# Terminate a pending node WITHOUT backfilling `started_at` — the one thing
# that separates "never ran" from "ran instantaneously". Guarded on pending so
# it is idempotent and can never downgrade a node that actually ran: a running
# node finalizes or fails, a terminal node stays as it is.
function skip_progress!(sp::StateProgress)
    rv = lock(sp.lock) do
        previous = isnothing(sp.phase_member) ? 0 : _phase_state_index(sp)
        if isnothing(sp.started_at) && isnothing(sp.finalized_at)
            sp.running = false
            sp.finalized_at = now()
        end
        _record_phase_transition!(sp, previous)
    end
    _progress_changed(sp)
    rv
end
# Terminate a pending or running node as reused. `started_at` is left as it is:
# unset for a phase reused before it was entered (no work, no duration), set for
# one reused from inside its body. Guarded on non-terminal, so it is idempotent
# and never relabels a node that already finished, failed, or was skipped.
function reuse_progress!(sp::StateProgress)
    rv = lock(sp.lock) do
        previous = isnothing(sp.phase_member) ? 0 : _phase_state_index(sp)
        if isnothing(sp.finalized_at)
            sp.running = false
            sp.reused = true
            sp.finalized_at = now()
        end
        _record_phase_transition!(sp, previous)
    end
    _progress_changed(sp)
    rv
end

# Backends without a reused state (Term.jl) degrade to their closest terminal
# success, exactly as they already degrade pending and failed display.
reuse_progress!(node::ProgressNode) = finalize_progress!(node)

function reuse_progress!(node::ProgressNode{<:StateProgress})
    reuse_progress!(node.impl)
    # Already finished, failed, or skipped: a terminal node stays as it was.
    is_reused(node) || return nothing
    for child in node.children
        if isrunning(child)
            # It ran; reusing its parent's result does not erase that.
            finalize_progress!(child)
        elseif is_pending(child)
            # Its parent's result already exists, so its output does too.
            reuse_progress!(child)
        end
    end
    propagates_finalization(node) && !isnothing(node.parent) && isrunning(node.parent) && finalize_progress!(node.parent)
    # Detach transients like finalize_progress!: a reused node is a success with
    # no error to come back to.
    if istransient(node) && !isnothing(node.parent)
        pop!(node.parent.children, node, nothing)
    end
    nothing
end

# JSON-serializable snapshot (non-exported — prefer working with ProgressNode directly)
function progress_state(sp::StateProgress)
    lock(sp.lock) do
        Dict{String,Any}(
            "description" => sp.description,
            "N" => sp.N,
            "i" => sp.i,
            "message" => _note_text(sp.message, _EN_TEXTS),
            "running" => sp.running,
            "failed" => sp.failed,
            # A bypassed phase is terminal but never started, so neither
            # `running` nor `failed` distinguishes it from a pending one —
            # a JSON consumer needs this key to tell them apart.
            "skipped" => is_skipped(sp),
            # A reused phase is terminal and not failed, like a finished or
            # skipped one; only this key says its result came from elsewhere.
            "reused" => is_reused(sp),
            "started_at" => isnothing(sp.started_at) ? nothing : string(sp.started_at),
            "finalized_at" => isnothing(sp.finalized_at) ? nothing : string(sp.finalized_at),
        )
    end
end
function progress_state(node::ProgressNode{<:StateProgress})
    d = progress_state(node.impl)
    if !isempty(node.children)
        d["children"] = [progress_state(child) for child in node.children]
    end
    d
end
function progress_state(node::ProgressNode)
    d = Dict{String,Any}("type" => string(typeof(node.impl)))
    if !isempty(node.children)
        d["children"] = [progress_state(child) for child in node.children]
    end
    d
end
progress_state(::Nothing) = nothing
