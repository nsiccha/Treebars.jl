module TermExt
import Dates: Millisecond, now
import Term
import Term.Progress: ProgressBar, ProgressJob, AbstractColumn, DescriptionColumn, CompletedColumn, SeparatorColumn, ProgressColumn
import Treebars
import Treebars: initialize_progress!, finalize_progress!, update_progress!, fail_progress!,
    IncrementBy, ProgressNode, propagates_finalization, root, labels, isrunning, duration,
    short_duration, _impl_summary_bits

TermProgressNode{I<:Union{ProgressBar,ProgressJob},M,C} = ProgressNode{I,M,C}

# Raw impl finalization is supported too, so it must find the same lock as
# the node and renderer. Weak keys retain neither finished bars nor jobs;
# values contain only locks, never a node, bar, or task that owns the key.
const _impl_locks = WeakKeyDict{Union{ProgressBar,ProgressJob},ReentrantLock}()
const _impl_locks_lock = ReentrantLock()
_term_lock(impl) = lock(_impl_locks_lock) do
    get!(ReentrantLock, _impl_locks, impl)
end
function _share_lock!(job, render_lock)
    lock(_impl_locks_lock) do
        _impl_locks[job] = render_lock
    end
    job
end

# Custom column for displaying arbitrary strings
struct StringColumn <: AbstractColumn
    parent::Term.Progress.ProgressJob
    msg::Ref{String}
    StringColumn(job::Term.Progress.ProgressJob, msg::AbstractString="             ") = new(job, Ref(msg))
end
function Base.getproperty(x::StringColumn, k::Symbol)
    if hasfield(typeof(x), k)
        getfield(x, k)
    else
        @assert k == :measure
        Term.Progress.Measure(x.msg[])
    end
end
Term.Progress.update!(col::StringColumn, color::String) = Term.Segment(col.msg[], color).text

# Background render loop
function renderloop(pbar, lock)
    while true
        running = Base.lock(lock) do
            pbar.running || return false
            try
                Term.Progress.render(pbar)
            catch
                # Restore the terminal even when rendering fails. The task
                # stays failed: errormonitor reports it immediately, and the
                # finalizer joins it and propagates the failure to its caller.
                Term.Progress.stop!(pbar)
                rethrow()
            end
            true
        end
        running || return nothing
        sleep(pbar.Δt)
    end
end

_job_counter = Threads.Atomic{Int}(0)
_next_job_id() = Threads.atomic_add!(_job_counter, 1)

# Initialize root progress bar (:term backend)
function initialize_progress!(::Val{:term}; width=120, max_rows=32, kwargs...)
    bar = ProgressBar(; width, columns=[DescriptionColumn, CompletedColumn, SeparatorColumn, ProgressColumn])
    Term.Progress.start!(bar)
    lock = _term_lock(bar)
    thread = Base.lock(lock) do
        bar.task = errormonitor(Threads.@spawn renderloop(bar, lock))
    end
    ProgressNode(bar, (; lock, thread, max_rows, propagates=false, labels=Dict{Symbol,Any}()))
end

# A child's counter total arrives positionally or as `N=`, as on `:state`;
# `nothing` (or omitting it) makes a label job.
initialize_progress!(node::TermProgressNode, N::Union{Integer,Nothing}; kwargs...) =
    initialize_progress!(node; N=Treebars._positional_N(N, kwargs), kwargs...)
initialize_progress!(node::TermProgressNode; N::Union{Integer,Nothing}=nothing, kwargs...) =
    _initialize_job!(node, N; kwargs...)

# Initialize a child progress job with N steps
function _initialize_job!(node::TermProgressNode, N::Integer; description="Running...", transient=false, propagates=false, key=nothing, value="", kwargs...)
    pbar = root(node).impl
    lock = root(node).meta.lock
    pjob = Base.lock(lock) do
        pjob = ProgressJob(_next_job_id(), N, description, pbar.columns, pbar.width, pbar.columns_kwargs, transient)
        pjob.columns = [DescriptionColumn(pjob), CompletedColumn(pjob), SeparatorColumn(pjob), ProgressColumn(pjob), StringColumn(pjob, "ETA: N/A")]
        pjob.startime = Term.Progress.now()
        _share_lock!(pjob, lock)
        push!(pbar.jobs, pjob)
        _update_job!(pjob, 0)
        pjob
    end
    ProgressNode(pjob, (; propagates, labels=Dict{Symbol,Any}()); parent=node)
end

# Initialize a child label job (no N, displays key:value)
function _initialize_job!(node::TermProgressNode, ::Nothing; description="Running...", transient=false, propagates=false, key=nothing, value="", kwargs...)
    pbar = root(node).impl
    lock = root(node).meta.lock
    pjob = Base.lock(lock) do
        pjob = ProgressJob(_next_job_id(), nothing, description, pbar.columns, pbar.width, pbar.columns_kwargs, transient)
        pjob.columns = [DescriptionColumn(pjob), StringColumn(pjob, string(value))]
        pjob.startime = Term.Progress.now()
        _share_lock!(pjob, lock)
        push!(pbar.jobs, pjob)
        pjob
    end
    ProgressNode(pjob, (; propagates, labels=Dict{Symbol,Any}()); parent=node)
end

# Counter, message, and metadata updates all mutate state that rendering reads.
# Label creation also reenters this lock, hence one ReentrantLock per tree.
function _update_term!(node, value; kwargs...)
    lock(root(node).meta.lock) do
        _update_job!(node.impl, value)
        Treebars._update_labels!(node; kwargs...)
    end
end
update_progress!(node::TermProgressNode, value::Integer; kwargs...) = _update_term!(node, value; kwargs...)
update_progress!(node::TermProgressNode, value::AbstractString; kwargs...) = _update_term!(node, value; kwargs...)
update_progress!(node::TermProgressNode, value::IncrementBy; kwargs...) = _update_term!(node, value; kwargs...)
update_progress!(node::TermProgressNode, value::Nothing; kwargs...) = _update_term!(node, value; kwargs...)
update_progress!(node::TermProgressNode; kwargs...) = update_progress!(node, IncrementBy(1); kwargs...)

# A note is written in English, like every terminal word
update_progress!(node::TermProgressNode, note::Treebars.TreebarNote; kwargs...) =
    update_progress!(node, Treebars._note_text(note, Treebars._EN_TEXTS); kwargs...)

# Low-level job updates
function _update_job!(pjob::ProgressJob, i::Integer)
    pjob.i = isnothing(pjob.N) ? 0 : clamp(i, 0, pjob.N)
    dt = Term.Progress.now() - pjob.startime
    eta = if isnothing(pjob.N) || pjob.i == 0
        Inf
    else
        (1 - pjob.i / pjob.N) / ((pjob.i / pjob.N) / (dt).value)
    end
    msg = if eta == 0
        "Took $(Term.Progress.canonicalize(dt))"
    elseif !isfinite(eta)
        "ETA: N/A"
    else
        "ETA: $(Term.Progress.canonicalize(Term.Progress.Millisecond(round(Int, eta))))"
    end
    _update_job!(pjob, msg)
end
_update_job!(pjob::ProgressJob, ::IncrementBy{di}) where {di} = _update_job!(pjob, pjob.i + di)
# Width contribution of a column when computing remaining space for the message column.
# ProgressColumns size dynamically, so contribute 0; everything else uses its measured width.
_col_width(::Term.Progress.ProgressColumn) = 0
_col_width(c) = c.measure.w

function _update_job!(pjob::ProgressJob, msg::AbstractString)
    pjob.columns[end].msg[] = msg
    Term.Progress.setwidth!(pjob.columns[end-1], pjob.width - length(pjob.columns) - sum(_col_width, pjob.columns))
end
_update_job!(::ProgressJob, ::Nothing) = nothing
_update_job!(::ProgressBar, ::Nothing) = nothing

# Finalize
function finalize_progress!(pbar::ProgressBar)
    render_lock = _term_lock(pbar)
    thread = nothing
    try
        lock(render_lock) do
            thread = pbar.task
            if pbar.running
                try
                    Term.Progress.render(pbar)
                finally
                    Term.Progress.stop!(pbar)
                end
            end
        end
    finally
        # Never join while holding the render lock: the task may already be
        # queued on it. No renderer can outlive a completed finalization.
        if thread !== nothing
            try
                wait(thread)
            finally
                lock(render_lock) do
                    pbar.task === thread && (pbar.task = nothing)
                end
            end
        end
    end
    nothing
end
finalize_progress!(pjob::ProgressJob) = lock(_term_lock(pjob)) do
    pjob.finished || Term.Progress.stop!(pjob)
    nothing
end

# A failed renderer has already stopped its bar. The generic node walk only
# propagates to running parents, but the owning scope must still join that
# failed task. Follow precisely the same propagating-parent chain, stopping
# at the raw bar so we do not repeat the tree's child traversal.
function _finish_renderer!(f, node::TermProgressNode{ProgressJob}, args...; kwargs...)
    if propagates_finalization(node) && node.parent !== nothing
        _finish_renderer!(f, node.parent, args...; kwargs...)
    end
    nothing
end
_finish_renderer!(f, node::TermProgressNode{ProgressBar}, args...; kwargs...) = f(node.impl, args...; kwargs...)
function finalize_progress!(node::TermProgressNode{ProgressJob})
    invoke(finalize_progress!, Tuple{ProgressNode}, node)
    _finish_renderer!(finalize_progress!, node)
end
function fail_progress!(node::TermProgressNode{ProgressJob}, args...; kwargs...)
    invoke(fail_progress!, Tuple{ProgressNode,Vararg{Any}}, node, args...; kwargs...)
    _finish_renderer!(fail_progress!, node, args...; kwargs...)
end

# Terminal state for Term nodes. Term.jl tracks it on the impl object: a root
# bar runs until `stop!` clears `running`; a child job is done once `stop!`
# sets `finished`. Without these the core finalize/fail walk keeps seeing the
# `isrunning(::ProgressNode) = true` fallback and recurses child -> parent ->
# child without end (snag with-progress-te-b4c1f9b9).
isrunning(node::TermProgressNode{ProgressBar}) = lock(root(node).meta.lock) do
    node.impl.running
end
isrunning(node::TermProgressNode{ProgressJob}) = lock(root(node).meta.lock) do
    !node.impl.finished
end

# Failing a Term node stops it, exactly like finalizing: Term.jl has no failed
# display state, so both outcomes mean terminal. Without these the fail walk
# never reaches terminal state (the generic fallback only logs) and recurses
# the same way.
fail_progress!(pbar::ProgressBar, args...; kwargs...) = finalize_progress!(pbar)
fail_progress!(pjob::ProgressJob, args...; kwargs...) = finalize_progress!(pjob)
function fail_progress!(pbar::ProgressBar, err::Exception; kwargs...)
    try
        finalize_progress!(pbar)
    catch render_error
        # Preserve the work error when cleanup independently fails. The task
        # has been joined/consumed, so with_progress's finally is a no-op.
        throw(CompositeException([err, render_error]))
    end
end

# Elapsed wall-clock time from Term.jl's own job timestamps (`startime` is set
# at creation, `stoptime` by `stop!`). Frozen once the job stops, like the
# StateProgress contract; `Millisecond(0)` when no start was recorded.
function duration(node::TermProgressNode{ProgressJob})
    lock(root(node).meta.lock) do
        job = node.impl
        isnothing(job.startime) && return Millisecond(0)
        (isnothing(job.stoptime) ? now() : job.stoptime) - job.startime
    end
end
# The root bar carries no timestamps in Term.jl, so any value would be a lie —
# say so rather than returning one. Query a job node instead.
duration(::TermProgressNode{ProgressBar}) =
    error("duration is not tracked for :term root bars (Term.jl keeps no bar timestamps); query a job node instead")

# Text-dump content for a Term job: description, counter and elapsed time, in
# the same shape as the StateProgress summary (the marker and interrupt flag
# are added by the shared `_text_summary`). The root bar keeps the default
# (its impl type name — it carries no description).
function _impl_summary_bits(node::TermProgressNode{ProgressJob})
    lock(root(node).meta.lock) do
        job = node.impl
        bits = String[]
        isempty(job.description) || push!(bits, job.description)
        isnothing(job.N) || push!(bits, "($(job.i)/$(job.N))")
        push!(bits, "[$(short_duration(duration(node)))]")
        bits
    end
end

end
