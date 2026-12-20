# ──────────────────────────────────────────────────────────────────────────────
# Treebars' own OS threads
#
# Snapshot files and mirrors matter most while the run sits in one long step
# that never yields (a native call, a tight loop), usually on thread 1, where
# the main task runs. A Julia task cannot keep their cadence then: its `Timer`
# fires only when libuv's event loop runs, which outside a `@threads` region
# only thread 1 does, and it needs a free thread of its pool, which `-t 1` does
# not have. Measured with Julia 1.10.12 to 1.13.4 (snag snapshot-frozen-d40bdd22
# for snapshots, todo 0pqvxp3 for mirrors): with thread 1 busy, a `Timer` never
# fired under any thread layout, `-t auto,1` included, since the main task
# holds the only interactive thread.
#
# So their cadence comes from OS threads of Treebars' own, each started by the
# first snapshot or mirror that needs it and kept for the life of the process:
# - the snapshot writer writes due snapshot files (src/snapshot.jl);
# - the mirror sender sends the frames mirrors have pending through their
#   `send` (src/mirror.jl).
# They are two threads because `send` is the caller's code and may wait: a
# socket write waits for libuv's event loop, so it cannot finish while thread 1
# is busy. The snapshot writer runs only Treebars' code, so snapshot files stay
# current whatever a mirror's `send` does.
#
# Julia adopts each thread when it first enters Julia code, as
# `Base.Experimental.make_io_thread` adopts its IO thread on 1.12+. It belongs
# to no thread pool: the scheduler never gives it other tasks, and
# `Threads.nthreads()` does not change. It waits on an OS condition variable
# inside a GC-safe region, so a collection never waits for it (a plain
# `Libc.systemsleep` there cut a busy run's collections about a hundredfold).
# Its mutex, condition variable and counters live in `Libc.malloc` memory, not
# in a Julia object, because it reads them while a collection may be running.
# ──────────────────────────────────────────────────────────────────────────────

const _WRITER_IDLE = Int8(0)
const _WRITER_RUNNING = Int8(1)
const _WRITER_FAILED = Int8(2)

# `K` names the thread's work: `_writer_pass(::_WriterThread{K})` does one round
# of it and returns when it is next due, and `_writer_entry(::_WriterThread{K})`
# is the thread's entry point. `@cfunction` needs the function it wraps defined
# before the method containing it is compiled, so each entry point follows its
# function.
mutable struct _WriterThread{K}
    @atomic state::Int8 # _WRITER_IDLE, _WRITER_RUNNING or _WRITER_FAILED
    const start_lock::ReentrantLock
    mem::Ptr{UInt8} # set once, before the thread starts
    @atomic task::Union{Nothing,Task} # the thread's task, once it runs
end
_WriterThread{K}() where {K} = _WriterThread{K}(_WRITER_IDLE, ReentrantLock(), C_NULL, nothing)

# The open snapshots or mirrors a thread looks at, copied on write: a thread
# reads the vector without a lock while another opens or closes one.
mutable struct _Registry{T}
    @atomic open::Vector{T}
    const lock::ReentrantLock
end
_Registry{T}() where {T} = _Registry{T}(T[], ReentrantLock())
_registry_add!(r::_Registry, x) = lock(r.lock) do
    @atomic r.open = vcat(r.open, x)
end
_registry_remove!(r::_Registry, x) = lock(r.lock) do
    x in r.open && (@atomic r.open = filter(!=(x), r.open))
end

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

# Work still due after the thread tried to do it is being done by another
# thread at this moment: look again this much later instead of spinning until
# that thread is done.
const _WRITER_RETRY_NS = UInt64(10_000_000)

_writer_running(w::_WriterThread) = (@atomic w.state) == _WRITER_RUNNING
_on_writer(w::_WriterThread) = current_task() === (@atomic w.task)

# A pause for a writer thread: an OS sleep, which neither waits for libuv's
# event loop, as `sleep` does, nor holds up a collection.
function _gc_safe_systemsleep(seconds::Float64)
    gc_state = ccall(:jl_gc_safe_enter, Int8, ())
    Libc.systemsleep(seconds)
    ccall(:jl_gc_safe_leave, Cvoid, (Int8,), gc_state)
    nothing
end

# The body of each thread's entry point, a `@cfunction` of a function that
# calls this with its `_WriterThread` constant (`_writer_entry`): every call
# from there down is to a concrete type, so creating that `@cfunction` compiles
# the whole loop on the thread that starts it. The thread itself then compiles
# nothing, which matters because a compilation can start a garbage collection,
# and a collection waits until a busy thread 1 reaches a safepoint. No
# exception may leave it: one that leaves a C callback ends the process. If the
# loop ever fails, work opened later falls back to a task
# (`_writer_fallback_text`), and open work is done on changes only.
function _writer_main(w::_WriterThread)
    try
        @atomic w.task = current_task()
        _writer_loop(w)
    catch err
        @atomic w.state = _WRITER_FAILED
        try
            @error "Treebars' $(_writer_name(w)) thread stopped; $(_writer_stopped_text(w))" exception=(err, catch_backtrace())
        catch
        end
    end
    nothing
end

# Starts `w`'s thread, once per process. Never while a package image is being
# written: work opened then falls back to a task.
function _start_writer!(w::_WriterThread)
    (@atomic w.state) == _WRITER_IDLE || return nothing
    ccall(:jl_generating_output, Cint, ()) == 0 || return nothing
    @lock w.start_lock begin
        (@atomic w.state) == _WRITER_IDLE || return nothing
        err = _launch_writer(w)
        if err == 0
            @atomic w.state = _WRITER_RUNNING
        else
            @atomic w.state = _WRITER_FAILED
            @warn "Treebars could not start its $(_writer_name(w)) thread (libuv error $err). $(_writer_fallback_text(w))"
        end
    end
    nothing
end

function _launch_writer(w::_WriterThread)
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
    err = ccall(:uv_thread_create, Cint, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), tid, _writer_entry(w), C_NULL)
    err == 0 || return Int(err)
    ccall(:uv_thread_detach, Cint, (Ptr{Cvoid},), tid)
    0
end

# Each writer services a snapshot of its registry and waits for the earliest
# deadline. No pending work means it can sleep until the next signal.
function _writer_pass(service!, registry::_Registry)
    next = typemax(UInt64)
    for observer in @atomic registry.open
        next = min(next, service!(observer))
    end
    next
end

# Add instead of subtracting unsigned times: a concurrent write can set
# last_ns to a time later than the sample supplied by the caller.
_due_at(observer) = (@atomic observer.last_ns) + observer.interval_ns
_is_due(observer, tick) = tick >= _due_at(observer)
function _next_attempt(observer)
    next = _due_at(observer)
    now = time_ns()
    next > now ? next : now + _WRITER_RETRY_NS
end

function _writer_loop(w::_WriterThread)
    seen = Int64(0)
    while true
        seen = _writer_wait(w.mem, seen, _writer_pass(w))
    end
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

# Makes `w`'s thread do a round of its work again: something was opened or
# closed, or became due before the current wait ends.
function _signal_writer(w::_WriterThread)
    _writer_running(w) || return nothing
    mem = w.mem
    ccall(:uv_mutex_lock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    signals = _writer_signals(mem)
    unsafe_store!(signals, unsafe_load(signals) + 1)
    ccall(:uv_cond_signal, Cvoid, (Ptr{Cvoid},), _writer_cond(mem))
    ccall(:uv_mutex_unlock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    nothing
end

# Whether `w`'s thread is in a wait that began after it had seen every signal
# sent so far: once nothing is open, that wait has no deadline, so the thread
# runs no Julia code until something opens again.
function _writer_parked(w::_WriterThread)
    mem = w.mem
    ccall(:uv_mutex_lock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    parked = unsafe_load(_writer_waiting(mem)) == 1 &&
        unsafe_load(_writer_seen(mem)) == unsafe_load(_writer_signals(mem))
    ccall(:uv_mutex_unlock, Cvoid, (Ptr{Cvoid},), _writer_mutex(mem))
    parked
end

# At exit, once nothing is open, wait for `w`'s thread to park, so that it
# runs no Julia code while Julia shuts down. Bounded: a write stuck on a hung
# filesystem, or a `send` stuck on a dead peer, does not hold up the exit.
function _park_writer(w::_WriterThread; timeout=2.0)
    _writer_running(w) || return nothing
    _signal_writer(w)
    t0 = time()
    while !_writer_parked(w) && time() - t0 < timeout
        sleep(0.001)
    end
    nothing
end
