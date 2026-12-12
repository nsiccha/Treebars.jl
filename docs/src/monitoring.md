# Monitoring

Read a state-backed tree during work, save it for another process, or feed its
updates to a replica. These views observe the existing computation; they do
not start a second run.

## Text

Retain the node explicitly. The first print occurs during work; the second
occurs after the wrapper finalizes it.

```@example monitoring
using Treebars
tree = with_progress(:state, 4; description="Worker") do p
    update_progress!(p, 2)
    println(render_text(p))
    update_progress!(p, 4)
    p
end
println(render_text(tree))
```

The state symbol, counter and duration distinguish the observations. An ETA
appears only for a running determinate node with a rate sample between the
initial and final counter positions. Short documentation runs do not provide
useful performance estimates.

## Snapshot files

`snapshot_progress` replaces a text file atomically. Open it inside the work
and close it after the owning wrapper finishes so its final record also
contains the root's terminal state.

```@example monitoring
snapshot_text = mktempdir() do dir
    path = joinpath(dir, "progress.txt")
    snapshot = Ref{Any}(nothing)
    try
        with_progress(:state, 3; description="Saved run") do p
            snapshot[] = snapshot_progress(p, path)
            for i in 1:3
                update_progress!(p, i)
            end
        end
    finally
        isnothing(snapshot[]) || close(snapshot[])
    end
    read(path, String)
end
lines = split(snapshot_text, '\n')
println("Final snapshot: ", occursin(" · final · ", first(lines)))
println(join(lines[2:end], '\n'))
```

The example prints the final flag and tree, omitting machine identity from
the public output. The header identifies the writer, write time in UTC and whether the snapshot
is live or final. That flag describes the snapshot handle, not necessarily
the lifecycle of every node. This example uses a temporary directory that is
removed afterwards; use a persistent path for an external observer.

These shell commands observe an existing file and are not run by the docs
build. The watcher script is distributed in the repository's `bin/` directory.

```sh
cat progress.txt
./bin/treebars watch progress.txt
```

`interval` is the minimum time between two writes. A change in the tree is
written at once when the last write is that old. Between changes, Treebars'
writer thread rewrites the file every `interval`, also while the run is inside
a long native call or a loop that never yields. The thread is started by the
first snapshot and is outside Julia's thread pools, so `julia -t 1` keeps the
interval too. One limit remains: a step that never reaches a garbage
collection safepoint, such as a native call, holds up every collection, and a
write that triggers one waits until that step returns. Closing writes the
final snapshot; a killed process may leave an old live record.

### Processes without Julia

A Python process writes the same file with the module in the repository's
`python/` directory. It uses only the Python standard library and the names
used here: `with_progress`, `with_prepared_phases`, `with_prepared_progress`,
`update_progress`, `reuse_progress`, `snapshot_progress` and `render_text`.
Its renderer prints a tree exactly as `render_text` does, which the test
suite checks, so `bin/treebars` reads either writer's file. The module's
README shows a complete run and its snapshot. Install it at the commit you
build against, or put the directory on `sys.path`. When importing directly from
a Julia package directory, start Python with `-B` (or set
`PYTHONDONTWRITEBYTECODE=1` before Python starts) to keep bytecode caches out of
the package source. For an embedded interpreter, set `sys.dont_write_bytecode`
to `True` before importing the module. See the Python README for the full setup.

```sh
pip install "treebars @ git+https://github.com/nsiccha/Treebars.jl@<commit>#subdirectory=python"
```

## Replicas

A mirror emits `ProgressFrame` values. A replica applies those frames to a
local node that the text and web renderers can read. This in-process example
transfers a completed tree through exactly that frame API; an application
supplies its own transport for a separate process.

```@example monitoring
target = initialize_progress!(:state; description="Replica")
replica = progress_replica(target)
frames = ProgressFrame[]
mirror = mirror_progress(frame -> push!(frames, frame), tree)
try
    flush(mirror)
finally
    close(mirror)
end
for frame in frames
    apply_frame!(replica, frame)
end
@assert is_finished(target)
@assert render_text(target) == render_text(tree)
println("Replica matches source: ", render_text(target) == render_text(tree))
println(render_text(target))
close(replica)
```

Here the replica owns `target`'s state: the final frame supplies its lifecycle
rather than a work wrapper running on the receiver. The first and closing
frames contain the full tree. Applying an already applied frame does not
repeat increments; frames older than the receiver's current sequence are
ignored. Both processes must load the same Treebars version when using Julia
serialization. See [`progress_replica`](@ref) for forwarding interrupt requests.

`interval` (0.05 seconds by default) is the minimum time between two frames. A
change is sent at once when the last frame is that old. Otherwise Treebars'
mirror sender thread sends it once it is, also while the run is inside a long
native call or a loop that never yields. Like the snapshot writer, the thread
is started by the first mirror and is outside Julia's thread pools, so
`julia -t 1` sends it too. The thread runs Julia code: a garbage collection it
starts waits, as any thread's does, until thread 1 reaches a GC safepoint, and
a loop that neither allocates nor yields, or a native call not marked GC-safe,
reaches none, so such a frame arrives when the step ends.

Each mirror also has a Julia task. If the sender is waiting in one mirror's
callback, another mirror's task can deliver its pending frame as soon as
the scheduler can run it and the frame is due. If both the sender and Julia
are busy, delivery waits. Calls to `send` are serialized per mirror and can
run on the sender thread, the task, or a thread changing the tree.
A `send` that waits for libuv's event
loop, such as a socket write, finishes only when thread 1 runs that loop: while
thread 1 is busy in such a step, its frame arrives when the step ends. A `send`
that hands the frame on without waiting, such as a `put!` into an unbounded
`Channel`, returns at once, and the frame travels on as soon as the task
reading the channel can run.

## Web views

Load HTMXObjects for HTML renderers and HTTP for WebSocket transport. Include
[`htmx_treebar_styles`](@ref) and [`htmx_treebar_script`](@ref) in the host page;
then render the same state tree with [`htmx_render`](@ref). Rendering a fragment
does not schedule work. [`polling_fetchindex`](@ref) observes an HTMXObjects
indexed property; [`ws_progress`](@ref) has distinct observer and producer
forms. Choose the observer form when the job already exists independently of
the connection. The [web reference](web.md) groups these entry points.

[Batch processing](batch.md) shows the work whose tree these views observe.
