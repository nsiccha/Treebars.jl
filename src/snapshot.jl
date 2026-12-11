# ──────────────────────────────────────────────────────────────────────────────
# Snapshot files — follow a running tree from another process
#
# A headless run (a script under a compute token, a fit on a fleet host) has no
# browser and often no terminal, so its tree is invisible until the run ends.
# `snapshot_progress` keeps the `render_text` of a tree in a file that any shell
# can read while the run goes on. The file is replaced whole (temp file +
# rename, so a reader never sees a half-written one) and never appended to: its
# size follows the tree, not the length of the run.
#
# Writes come from two places, at most one per `interval` between them:
# - Treebars' snapshot writer thread ("The writer thread" below), which keeps
#   the file current while nothing changes and while every Julia thread is
#   busy in a step that never yields;
# - the thread that changes a node (one is created, starts, ends, counts or
#   gets a message) once the last write is `interval` old, so a change shows
#   at once instead of when the writer thread next wakes.
# ──────────────────────────────────────────────────────────────────────────────

"""
    ProgressSnapshot

A live snapshot file opened by [`snapshot_progress`](@ref). `close` it to write
the final snapshot and stop updating the file; `isopen` tells whether it is
still being updated.
"""
mutable struct ProgressSnapshot
    const node::ProgressNode
    const path::String
    const tmp::String
    const interval::Float64
    const interval_ns::UInt64
    const phase_overview::Union{Bool,Symbol}
    # Held while writing; a changing thread only `trylock`s it, so it never
    # waits for another thread's write.
    const lock::ReentrantLock
    const spin::Threads.SpinLock
    const wake::Base.Event
    # The logger current where the snapshot was opened: the writer thread logs
    # a failed write there, as a task spawned at the open would.
    const logger::Base.CoreLogging.AbstractLogger
    @atomic last_ns::UInt64
    @atomic open::Bool
end

# One reference per observed parent edge (plus the root's reference). Shared
# subgraphs stay observed until their last edge goes away. No node pointer is
# retained here, so detached transient work is not kept alive by observation.
mutable struct _SnapshotTrack <: _ProgressTrack
    const snapshot::ProgressSnapshot
    refs::Int # snapshot.spin; children locks serialize adoption and removal
end
_track_owner(t::_SnapshotTrack) = t.snapshot
_snapshot_track_for(node, s) = _find_track(node, s, _SnapshotTrack)
_snapshot_children(node) = node.children isa ThreadsafeSet ? _mirrored_children(node) : collect(node.children)

function _snapshot_append!(s::ProgressSnapshot, node::ProgressNode)
    held = _lock_children(node)
    try
        (@atomic s.open) || return nothing
        t = _snapshot_track_for(node, s)
        if isnothing(t)
            t = _SnapshotTrack(s, 1)
            node.impl isa StateProgress && _add_track!(node.impl, t)
            node.children isa ThreadsafeSet && _add_track!(node.children, t)
            for child in _snapshot_children(node)
                _snapshot_append!(s, child)
            end
        else
            @lock s.spin t.refs += 1
        end
    finally
        _unlock_children(held)
    end
    nothing
end
_snapshot_append!(::ProgressSnapshot, ::Any) = nothing

function _snapshot_remove!(s::ProgressSnapshot, node::ProgressNode)
    held = _lock_children(node)
    try
        t = _snapshot_track_for(node, s)
        isnothing(t) && return nothing
        gone = @lock s.spin (t.refs -= 1; t.refs == 0)
        gone || return nothing
        node.impl isa StateProgress && _remove_track!(node.impl, t)
        node.children isa ThreadsafeSet && _remove_track!(node.children, t)
        for child in _snapshot_children(node)
            _snapshot_remove!(s, child)
        end
    finally
        _unlock_children(held)
    end
    nothing
end
_snapshot_remove!(::ProgressSnapshot, ::Any) = nothing

_tracked_append(t::_SnapshotTrack, x) = _snapshot_append!(t.snapshot, x)
_tracked_remove(t::_SnapshotTrack, x) = _snapshot_remove!(t.snapshot, x)
@inline function _track_changed(t::_SnapshotTrack)
    _track_changed(t, time_ns())
end
@inline function _track_changed(t::_SnapshotTrack, tick::UInt64)
    s = t.snapshot
    _is_due(s, tick) && _write_due_snapshot(s)
    nothing
end

function _unwatch_snapshot(s::ProgressSnapshot)
    seen = Base.IdSet{ProgressNode}()
    stack = ProgressNode[s.node]
    while !isempty(stack)
        node = pop!(stack)
        _first_seen!(seen, node) || continue
        held = _lock_children(node)
        try
            t = _snapshot_track_for(node, s)
            if !isnothing(t)
                node.impl isa StateProgress && _remove_track!(node.impl, t)
                node.children isa ThreadsafeSet && _remove_track!(node.children, t)
            end
            append!(stack, (c for c in _snapshot_children(node) if c isa ProgressNode))
        finally
            _unlock_children(held)
        end
    end
    nothing
end

# The open snapshots for exit-time cleanup only. Counter changes consult the
# tracks on their own node, never this process-wide registry.
mutable struct _SnapshotRegistry
    @atomic open::Vector{ProgressSnapshot}
    const lock::ReentrantLock
end
const _SNAPSHOTS = _SnapshotRegistry(ProgressSnapshot[], ReentrantLock())
# Names each snapshot's temp file. A counter, not `rand`: drawing from the
# task's RNG would change the random numbers the run being watched draws next.
const _SNAPSHOT_IDS = Threads.Atomic{Int}(0)

_register!(s::ProgressSnapshot) = lock(_SNAPSHOTS.lock) do
    @atomic _SNAPSHOTS.open = vcat(_SNAPSHOTS.open, s)
end
function _unregister!(s::ProgressSnapshot)
    @atomic s.open = false
    _unwatch_snapshot(s)
    lock(_SNAPSHOTS.lock) do
        @atomic _SNAPSHOTS.open = filter(!=(s), _SNAPSHOTS.open)
    end
    notify(s.wake)
    nothing
end

@noinline function _write_due_snapshot(s::ProgressSnapshot)
    # Another thread writing this snapshot right now writes this change too.
    trylock(s.lock) || return nothing
    try
        (@atomic s.open) && _is_due(s, time_ns()) && _write_or_stop(s, "live")
    finally
        unlock(s.lock)
    end
end

# The next write is due once `interval` has passed since the last one. Added,
# not subtracted: another thread may have written after `t` was read.
_is_due(s::ProgressSnapshot, t) = t >= (@atomic s.last_ns) + s.interval_ns

function _snapshot_header(s::ProgressSnapshot, state)
    t = time()
    stamp = Dates.format(Dates.unix2datetime(floor(t)), "yyyy-mm-ddTHH:MM:SS")
    header = "treebars snapshot · $state · pid $(getpid()) on $(gethostname()) · " *
        "written $(stamp)Z (unix $(floor(Int, t)))"
    state == "live" ? header * " · every $(_seconds_text(s.interval))s" : header
end

_seconds_text(x) = isinteger(x) ? string(Int(x)) : string(x)

function _write_snapshot(s::ProgressSnapshot, state)
    text = render_text(s.node; phase_overview=s.phase_overview)
    open(s.tmp, "w") do io
        println(io, _snapshot_header(s, state))
        println(io, text)
    end
    _replace_file(s.tmp, s.path)
    @atomic s.last_ns = time_ns()
    nothing
end

# rename(2) replaces the old file in one step. `Base.Filesystem.rename` would
# fall back to a copy that a reader can catch half-written. On Windows the
# rename fails while a reader has the file open; a reader holds it for
# milliseconds, so a few tries get past it.
function _replace_file(tmp, path)
    tries = Sys.iswindows() ? 5 : 1
    for attempt in 1:tries
        err = ccall(:jl_fs_rename, Int32, (Cstring, Cstring), tmp, path)
        err == 0 && return nothing
        attempt == tries && throw(Base.IOError("could not replace $(repr(path)) with $(repr(tmp))", err))
        # `sleep` waits on a `Timer`, which on the writer thread would last
        # until thread 1 is idle again.
        _on_snapshot_writer() ? _gc_safe_systemsleep(0.02) : sleep(0.02)
    end
end

# After the first write a failure stops the snapshot rather than the run it
# watches: the file only reports on the work, and a full disk should not end a
# fit. It is logged as an error once, naming the file.
function _write_or_stop(s::ProgressSnapshot, state)
    try
        _write_snapshot(s, state)
    catch err
        _unregister!(s)
        rm(s.tmp; force=true)
        @error "Treebars could not write the progress snapshot $(s.path); it is no longer updated" exception=(err, catch_backtrace())
    end
    nothing
end

# The fallback for a process without the writer thread (it could not start, or
# a package image is being written): a task per snapshot. Its `Timer` fires
# only while some thread runs libuv's event loop, which outside a `@threads`
# region is thread 1 when it is idle, so it keeps the cadence only then.
function _snapshot_loop(s::ProgressSnapshot)
    while @atomic s.open
        wait_s = (signed((@atomic s.last_ns) + s.interval_ns) - signed(time_ns())) / 1e9
        if wait_s > 0
            timer = Timer(_ -> notify(s.wake), wait_s)
            try
                wait(s.wake)
            finally
                close(timer)
            end
            continue
        end
        lock(s.lock) do
            (@atomic s.open) && _is_due(s, time_ns()) && _write_or_stop(s, "live")
        end
    end
end

# ──────────────────────────────────────────────────────────────────────────────
# The writer thread
#
# A snapshot matters most while the run sits in one long step that never yields
# (a native call, a tight loop), usually on thread 1, where the main task runs.
# A Julia task cannot keep the cadence then: its `Timer` fires only when libuv's
# event loop runs, which outside a `@threads` region only thread 1 does, and it
# needs a free thread of its pool, which `-t 1` does not have. Measured with
# Julia 1.10.12 to 1.13.4 (snag snapshot-frozen-d40bdd22): with thread 1 busy, a
# `Timer` never fired under any thread layout, `-t auto,1` included, since the
# main task holds the only interactive thread.
#
# So the cadence comes from one OS thread of Treebars' own, started by the first
# snapshot and kept for the life of the process. Julia adopts it when it first
# enters Julia code, as `Base.Experimental.make_io_thread` adopts its IO thread
# on 1.12+. It belongs to no thread pool: the scheduler never gives it other
# tasks, and `Threads.nthreads()` does not change. It waits on an OS condition
# variable inside a GC-safe region, so a collection never waits for it (a plain
# `Libc.systemsleep` there cut a busy run's collections about a hundredfold),
# and it writes due snapshots itself with the same `trylock` and `_is_due` as a
# changing thread. Its mutex, condition variable and counters live in
# `Libc.malloc` memory, not in a Julia object, because it reads them while a
# collection may be running.
# ──────────────────────────────────────────────────────────────────────────────

mutable struct _SnapshotWriter
    @atomic state::Int8 # _WRITER_IDLE, _WRITER_RUNNING or _WRITER_FAILED
    const start_lock::ReentrantLock
    mem::Ptr{UInt8} # set once, before `state` becomes _WRITER_RUNNING
    @atomic task::Union{Nothing,Task} # the thread's task, once it runs
end
const _WRITER_IDLE = Int8(0)
const _WRITER_RUNNING = Int8(1)
const _WRITER_FAILED = Int8(2)
const _SNAPSHOT_WRITER = _SnapshotWriter(_WRITER_IDLE, ReentrantLock(), C_NULL, nothing)

# The shared memory: a `uv_mutex_t` and a `uv_cond_t` (each far smaller than
# 256 bytes on every platform libuv supports), then three counters the mutex
# guards: signals sent, the signal count the thread had seen when it last
# started waiting, and whether it is waiting now.
const _WRITER_SYNC_BYTES = 256
const _WRITER_BYTES = 2 * _WRITER_SYNC_BYTES + 3 * sizeof(Int64)
_writer_mutex(mem::Ptr{UInt8}) = Ptr{Cvoid}(mem)
_writer_cond(mem::Ptr{UInt8}) = Ptr{Cvoid}(mem + _WRITER_SYNC_BYTES)
_writer_signals(mem::Ptr{UInt8}) = Ptr{Int64}(mem + 2 * _WRITER_SYNC_BYTES)
_writer_seen(mem::Ptr{UInt8}) = Ptr{Int64}(mem + 2 * _WRITER_SYNC_BYTES + sizeof(Int64))
_writer_waiting(mem::Ptr{UInt8}) = Ptr{Int64}(mem + 2 * _WRITER_SYNC_BYTES + 2 * sizeof(Int64))

# A snapshot still due after the thread tried to write it is being written by
# another thread at this moment: look again this much later instead of spinning
# until that write ends.
const _WRITER_RETRY_NS = UInt64(10_000_000)

_snapshot_writer_running() = (@atomic _SNAPSHOT_WRITER.state) == _WRITER_RUNNING
_on_snapshot_writer() = current_task() === (@atomic _SNAPSHOT_WRITER.task)

# A pause for the writer thread: an OS sleep, which neither waits for libuv's
# event loop, as `sleep` does, nor holds up a collection.
function _gc_safe_systemsleep(seconds::Float64)
    gc_state = ccall(:jl_gc_safe_enter, Int8, ())
    Libc.systemsleep(seconds)
    ccall(:jl_gc_safe_leave, Cvoid, (Int8,), gc_state)
    nothing
end

# The thread's entry point. No exception may leave it: one that leaves a C
# callback ends the process. If the loop ever fails, snapshots opened later
# fall back to `_snapshot_loop`, and the open ones are written on changes.
function _snapshot_writer_main(::Ptr{Cvoid})
    try
        @atomic _SNAPSHOT_WRITER.task = current_task()
        _snapshot_writer_loop(_SNAPSHOT_WRITER.mem)
    catch err
        @atomic _SNAPSHOT_WRITER.state = _WRITER_FAILED
        try
            @error "Treebars' snapshot writer thread stopped; open snapshot files are now written only when their trees change" exception=(err, catch_backtrace())
        catch
        end
    end
    nothing
end

# Starts the writer thread, once per process (after its entry point, which
# `@cfunction` needs defined). Never while a package image is
# being written: snapshots opened then fall back to `_snapshot_loop`.
function _start_snapshot_writer()
    w = _SNAPSHOT_WRITER
    (@atomic w.state) == _WRITER_IDLE || return nothing
    ccall(:jl_generating_output, Cint, ()) == 0 || return nothing
    @lock w.start_lock begin
        (@atomic w.state) == _WRITER_IDLE || return nothing
        err = _launch_snapshot_writer(w)
        if err == 0
            @atomic w.state = _WRITER_RUNNING
        else
            @atomic w.state = _WRITER_FAILED
            @warn "Treebars could not start its snapshot writer thread (libuv error $err). Snapshot files fall back to a task that keeps their interval only while thread 1 is idle."
        end
    end
    nothing
end

function _launch_snapshot_writer(w::_SnapshotWriter)
    mem = Ptr{UInt8}(Libc.malloc(_WRITER_BYTES))
    mem == C_NULL && return Int(Base.UV_ENOMEM)
    for counter in (_writer_signals(mem), _writer_seen(mem), _writer_waiting(mem))
        unsafe_store!(counter, 0)
    end
    err = ccall(:uv_mutex_init, Cint, (Ptr{Cvoid},), _writer_mutex(mem))
    err == 0 || return Int(err)
    err = ccall(:uv_cond_init, Cint, (Ptr{Cvoid},), _writer_cond(mem))
    err == 0 || return Int(err)
    w.mem = mem
    # Room for a `uv_thread_t` (a `pthread_t` or a Windows `HANDLE`) to spare.
    tid = Ref{NTuple{4,UInt64}}()
    entry = @cfunction(_snapshot_writer_main, Cvoid, (Ptr{Cvoid},))
    err = ccall(:uv_thread_create, Cint, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), tid, entry, C_NULL)
    err == 0 || return Int(err)
    ccall(:uv_thread_detach, Cint, (Ptr{Cvoid},), tid)
    0
end

function _snapshot_writer_loop(mem::Ptr{UInt8})
    seen = Int64(0)
    while true
        next = typemax(UInt64)
        for s in @atomic _SNAPSHOTS.open
            next = min(next, _write_if_due(s))
        end
        seen = _writer_wait(mem, seen, next)
    end
end

# Writes `s` if it is due, then returns the `time_ns()` reading at which it is
# next due (`typemax` once it is closed).
function _write_if_due(s::ProgressSnapshot)
    (@atomic s.open) || return typemax(UInt64)
    _is_due(s, time_ns()) && Base.CoreLogging.with_logger(() -> _write_due_snapshot(s), s.logger)
    next = (@atomic s.last_ns) + s.interval_ns
    now = time_ns()
    next > now ? next : now + _WRITER_RETRY_NS
end

# Waits until `deadline` (a `time_ns()` reading; `typemax` waits for a signal
# only) or until a signal arrives that `seen` does not count yet, and returns the
# signal count. The whole wait is one GC-safe region: between the two transitions
# this touches no Julia object and calls nothing that allocates, and the mutex is
# released before the thread leaves it, so a thread waiting for the mutex never
# waits for a collection.
function _writer_wait(mem::Ptr{UInt8}, seen::Int64, deadline::UInt64)
    mutex, cond = _writer_mutex(mem), _writer_cond(mem)
    signals, seenp, waiting = _writer_signals(mem), _writer_seen(mem), _writer_waiting(mem)
    gc_state = ccall(:jl_gc_safe_enter, Int8, ())
    ccall(:uv_mutex_lock, Cvoid, (Ptr{Cvoid},), mutex)
    unsafe_store!(seenp, seen)
    unsafe_store!(waiting, 1)
    while unsafe_load(signals) == seen
        if deadline == typemax(UInt64)
            ccall(:uv_cond_wait, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), cond, mutex)
        else
            now = time_ns()
            now >= deadline && break
            ccall(:uv_cond_timedwait, Cint, (Ptr{Cvoid}, Ptr{Cvoid}, UInt64), cond, mutex, deadline - now)
        end
    end
    seen = unsafe_load(signals)
    unsafe_store!(waiting, 0)
    ccall(:uv_mutex_unlock, Cvoid, (Ptr{Cvoid},), mutex)
    ccall(:jl_gc_safe_leave, Cvoid, (Int8,), gc_state)
    seen
end

# Makes the writer thread look at the open snapshots again: one opened, which
# may be due before the current wait ends, or one closed.
function _signal_snapshot_writer()
    _snapshot_writer_running() || return nothing
    mem = _SNAPSHOT_WRITER.mem
    ccall(:uv_mutex_lock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    signals = _writer_signals(mem)
    unsafe_store!(signals, unsafe_load(signals) + 1)
    ccall(:uv_cond_signal, Cvoid, (Ptr{Cvoid},), _writer_cond(mem))
    ccall(:uv_mutex_unlock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    nothing
end

# Whether the writer thread is in a wait that began after it had seen every
# signal sent so far: after the last snapshot closed, that wait has no deadline,
# so the thread runs no Julia code until another snapshot opens.
function _snapshot_writer_parked()
    mem = _SNAPSHOT_WRITER.mem
    ccall(:uv_mutex_lock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    parked = unsafe_load(_writer_waiting(mem)) == 1 &&
        unsafe_load(_writer_seen(mem)) == unsafe_load(_writer_signals(mem))
    ccall(:uv_mutex_unlock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    parked
end

# At exit, once every snapshot is closed, wait for the writer thread to park, so
# that it runs no Julia code while Julia shuts down. Bounded: a write stuck on
# a hung filesystem does not hold up the exit.
function _park_snapshot_writer(; timeout=2.0)
    _snapshot_writer_running() || return nothing
    _signal_snapshot_writer()
    t0 = time()
    while !_snapshot_writer_parked() && time() - t0 < timeout
        sleep(0.001)
    end
    nothing
end

"""
    snapshot_progress(node, path; interval=2, phase_overview=false) -> ProgressSnapshot
    snapshot_progress(f, node, path; interval=2, phase_overview=false)

Keep a text snapshot in `path`, replacing it atomically. The header records
writer, UTC write time and live/final status; the body is [`render_text`](@ref).
The first write occurs before returning. Node changes and Treebars' snapshot
writer thread trigger later writes, at most once per `interval` seconds.

The writer thread is one OS thread per process, started by the first snapshot
and outside Julia's thread pools. It keeps the interval under any thread
layout, `-t 1` included, while every Julia thread is busy in a step that never
yields. A native call that never reaches a GC safepoint holds up every garbage
collection, so a write that triggers one waits until that call returns.
`close(handle)` writes the final snapshot. Open snapshots close at Julia exit;
a killed process may leave an old live record. After the first write, I/O
errors are logged and stop observation without stopping the work.

The do-block calls `f()` and closes on every exit, returning its result.
A final header means observation closed, not that every node finished.
With `node=nothing`, write no file; the do-block still calls `f()`.
"""
function snapshot_progress(node::ProgressNode, path::AbstractString;
        interval::Real=2, phase_overview::Union{Bool,Symbol}=false)
    interval > 0 || throw(ArgumentError("snapshot_progress interval must be positive, got $interval"))
    path = abspath(path)
    tmp = joinpath(dirname(path), ".$(basename(path)).$(getpid())-$(Threads.atomic_add!(_SNAPSHOT_IDS, 1)).tmp")
    s = ProgressSnapshot(node, path, tmp, Float64(interval), round(UInt64, interval * 1e9),
        phase_overview, ReentrantLock(), Threads.SpinLock(), Base.Event(true),
        Base.CoreLogging.current_logger(), time_ns(), true)
    lock(s.lock) do
        try
            _snapshot_append!(s, node)
            _write_snapshot(s, "live")
            _register!(s)
        catch
            _unregister!(s)
            rm(s.tmp; force=true)
            rethrow()
        end
    end
    _start_snapshot_writer()
    if _snapshot_writer_running()
        _signal_snapshot_writer()
    else
        errormonitor(Threads.@spawn :interactive _snapshot_loop(s))
    end
    s
end
snapshot_progress(::Nothing, path::AbstractString; kwargs...) = nothing

function snapshot_progress(f, node, path::AbstractString; kwargs...)
    s = snapshot_progress(node, path; kwargs...)
    try
        f()
    finally
        isnothing(s) || close(s)
    end
end

function Base.close(s::ProgressSnapshot)
    lock(s.lock) do
        if @atomic s.open
            _unregister!(s)
            _write_or_stop(s, "final")
        end
    end
    notify(s.wake)
    _signal_snapshot_writer()
    nothing
end
Base.isopen(s::ProgressSnapshot) = @atomic s.open

Base.show(io::IO, s::ProgressSnapshot) =
    print(io, "ProgressSnapshot(", repr(s.path), isopen(s) ? ", live)" : ", closed)")

function _close_open_snapshots()
    foreach(close, @atomic _SNAPSHOTS.open)
    _park_snapshot_writer()
end
