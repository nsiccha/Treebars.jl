using TestItemRunner

# Progress mirrors (`mirror_progress` / `progress_replica` / `apply_frame!`,
# todo 0yn00fr): a tree in one process shown live, as an ordinary tree, in
# another. Frames pass through `Serialization` here, as they do between
# processes, unless a test says otherwise.

@testsnippet MirrorHelpers begin
    using Serialization
    roundtrip(frame) = deserialize(IOBuffer(sprint(serialize, frame)))
    # A running node's duration and ETA are read off the clock at render time,
    # so two renders a moment apart differ there and nowhere else.
    strip_live(s) = replace(s, r" \[[^\]]*\]" => "", r" · ETA ~\S+" => "")
    # Both timestamps of every node, depth first, children in their order.
    times(node) = Any[(node.impl.description, node.impl.started_at, node.impl.finalized_at),
        (times(c) for c in collect(node.children))...]
    count_nodes(node) = 1 + sum(count_nodes, collect(node.children); init=0)
    html(x) = sprint(show, MIME"text/html"(), x)
    # A source, its mirror into a replica, and a function applying everything
    # sent so far.
    function mirrored(root; interval=60, on_interrupt=nothing, target=initialize_progress!(:state; description="queued"))
        frames = ProgressFrame[]
        m = mirror_progress(f -> push!(frames, roundtrip(f)), root; interval)
        replica = progress_replica(target; on_interrupt)
        apply_all!() = (applied = [apply_frame!(replica, f) for f in frames]; empty!(frames); applied)
        sync!() = (flush(m); apply_all!())
        (; m, frames, target, replica, apply_all!, sync!)
    end
end

@testitem "a replica renders as its source, while running and when finished" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    root = initialize_progress!(:state; description="Fit")
    (; m, target, replica, sync!, apply_all!) = mirrored(root)
    @test isopen(m)
    # The opening frame, sent before mirror_progress returned, is the whole tree.
    apply_all!()
    @test strip_live(render_text(target)) == strip_live(render_text(root))

    draws = initialize_progress!(root; description="draws", N=10)
    update_progress!(draws, 4)
    update_progress!(draws; chains=4)                  # an annotation child
    broken = initialize_progress!(root; description="broken")
    fail_progress!(broken)
    never = prepare_progress!(root; description="never")
    skip_progress!(never)
    cached = prepare_progress!(root; description="cached")
    reuse_progress!(cached)
    later = prepare_progress!(root; description="later")
    hidden = initialize_progress!(root; description="", displayed=false)
    initialize_progress!(hidden; description="hoisted leaf")
    update_progress!(initialize_progress!(root; description="indeterminate"), "a message")

    mid = Ref("")
    mid_overview = Ref{Any}(nothing)
    @progress root "Items" for item in 1:3
        @progress "Load"
        if item == 2
            sync!()
            @test strip_live(render_text(target)) == strip_live(render_text(root))
            @test strip_live(render_text(target; phase_overview=true)) == strip_live(render_text(root; phase_overview=true))
            @test phase_overview(target) == phase_overview(root)
            mid[] = render_text(target; phase_overview=true)
        end
        @progress "Fit"
    end
    # The second item was mid-way: its Load running, the first item done.
    @test occursin("Load: 0 pending · 1 running · 1 finished", mid[])
    @test occursin(r"▶ Items \(1/3\)", mid[])

    finalize_progress!(draws)
    finalize_progress!(root)                           # `later` is skipped here
    close(m)
    @test !isopen(m)
    apply_all!()
    @test replica.final
    @test render_text(target) == render_text(root)
    @test render_text(target; phase_overview=true) == render_text(root; phase_overview=true)
    @test phase_overview(target) == phase_overview(root)
    @test occursin("Load: 0 pending · 0 running · 3 finished", render_text(target; phase_overview=true))
    @test times(target) == times(root)
    @test duration(target) == duration(root)
    @test is_skipped(only(c for c in target.children if c.impl.description == "later"))
    @test is_reused(only(c for c in target.children if c.impl.description == "cached"))
    @test is_failed(only(c for c in target.children if c.impl.description == "broken"))
    # Nothing in the replica is left over from nodes that left the source (the
    # finished transient items).
    @test length(replica.nodes) == count_nodes(root)
    end
end

@testitem "notes cross as notes: the replica's page language, and the app's own words" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror, :texts] begin
    let
    notes = treebar_notes(en = (from_disk = "from disk: {size}",),
                          de = (from_disk = "von der Platte: {size}",))
    root = initialize_progress!(:state; description="Load")
    (; m, target, apply_all!) = mirrored(root)
    leaf = initialize_progress!(root; description="table")
    update_progress!(leaf, notes(:from_disk; size=ByteSize(27_000_000)))
    finalize_progress!(root)
    close(m)
    apply_all!()
    copy = only(target.children).impl.message
    @test copy isa TreebarNote
    # It crossed through Serialization: its table is a copy, with the same words.
    @test copy.notes !== notes
    @test copy.notes.fingerprint == notes.fingerprint
    @test render_text(target) == render_text(root)
    @test occursin("from disk: 25.7 MB", render_text(target))
    de = html(htmx_render(target; texts=treebar_texts(:de)))
    @test occursin("von der Platte: 25,7 MB", de)
    @test de == html(htmx_render(root; texts=treebar_texts(:de)))
    # The app's override, keyed by its own table, finds the copy too.
    own = treebar_texts(:de, notes => (from_disk = "geladen ({size})",))
    @test occursin("geladen (25,7 MB)", html(htmx_render(target; texts=own)))
    @test html(htmx_render(target; texts=own)) == html(htmx_render(root; texts=own))
    # Different words, different fingerprint.
    @test treebar_notes(en = (from_disk = "from disk {size}",)).fingerprint != notes.fingerprint
    end
end

@testitem "htmx_render and the poller draw a replica as they draw its source" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    ext = Base.get_extension(Treebars, :HTMXObjectsExt)
    root = initialize_progress!(:state; description="Export")
    (; m, target, sync!, apply_all!) = mirrored(root)
    @progress root "Items" for item in 1:2
        @progress "Load"
        @progress "Fit"
    end
    running = initialize_progress!(root; description="fit", N=4)
    update_progress!(running, 1)
    sync!()
    poller(node) = html(ext._polling_running(node; label="Background job", poll_url="/poll",
        poll_interval="200ms", cancel_url="/stop", phase_overview=true))
    # Running: the same markup, up to the times read off the clock.
    # Two passes: one `replace` call matches each position with one pattern.
    live(s) = replace(replace(s, r" data-(elapsed|eta)-ms=\"\d+\"" => ""),
        r"(<span class=\"treebar-duration\"[^>]*>)[^<]*" => s"\1")
    @test live(poller(target)) == live(poller(root))
    # The items finished and left the tree before this frame; their plan's
    # counts came along anyway.
    @test occursin("Items · 2 prepared items", poller(target))
    task = @async sleep(30)
    resolve(node) = html(ext._polling_resolve(task, node; label="Background job", poll_url="/poll",
        poll_interval="200ms", cancel_url="", render_result=identity))
    @test occursin("treebar-poller-inner", resolve(target))
    @test live(resolve(target)) == live(resolve(root))
    finalize_progress!(root)
    close(m)
    apply_all!()
    # Finished: byte for byte, overview and German words included.
    for kw in ((;), (; phase_overview=true), (; phase_overview=:collapsed, texts=treebar_texts(:de)))
        @test html(htmx_render(target; kw...)) == html(htmx_render(root; kw...))
    end
    @test poller(target) == poller(root)
    end
end

@testitem "lost, late and foreign frames: the final frame restores the exact tree" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    root = initialize_progress!(:state; description="Run")
    frames = ProgressFrame[]
    # Explicit flushes keep the lost creation frame separate from a later
    # delta. With interval=0 the background sender can coalesce them, leaving
    # only the final frame after the loss (and no gap to count yet).
    m = mirror_progress(f -> push!(frames, roundtrip(f)), root; interval=60)
    a = initialize_progress!(root; description="a", N=3)
    update_progress!(a)
    flush(m)
    b = initialize_progress!(root; description="b")
    flush(m)
    update_progress!(b, "step one")
    update_progress!(a)
    finalize_progress!(a)
    finalize_progress!(root)
    flush(m)
    close(m)
    @test frames[1].full && !frames[1].final
    @test frames[end].full && frames[end].final
    @test all(!f.full for f in frames[2:end-1])
    @test [f.seq for f in frames] == 1:length(frames)

    # Lose the frame that created `b`: later frames apply as far as they can.
    target = initialize_progress!(:state; description="queued")
    replica = progress_replica(target)
    lost = findfirst(f -> any(n -> n.description == "b", f.nodes), frames)
    @test lost !== nothing && lost < length(frames)
    for (k, f) in enumerate(frames[1:end-1])
        k == lost && continue
        @test apply_frame!(replica, f)
    end
    @test replica.gaps == 1
    @test !any(c -> c.impl.description == "b", target.children)
    @test apply_frame!(replica, frames[end])
    @test render_text(target) == render_text(root)
    @test times(target) == times(root)

    # Late: an old frame, or any frame after the final one, changes nothing.
    @test !apply_frame!(replica, frames[2])
    @test !apply_frame!(replica, frames[end])
    @test render_text(target) == render_text(root)

    # Applying the same frames twice is harmless (each node carries its whole
    # state), and a frame of another mirror is ignored.
    t2 = initialize_progress!(:state; description="queued")
    r2 = progress_replica(t2)
    for f in frames[1:end-1]
        apply_frame!(r2, f)
        r2.seq -= 1
        apply_frame!(r2, f)
    end
    @test strip_live(render_text(t2)) == strip_live(render_text(target))
    other = ProgressFrame[]
    m2 = mirror_progress(f -> push!(other, f), initialize_progress!(:state; description="other"))
    close(m2)
    @test !apply_frame!(r2, other[1])
    end
end

@testitem "a lost removal cannot leave a forgotten shared child on the replica" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    for lost in (0, 2, 3), reattach in (false, true)
        root = initialize_progress!(:state; description="Job")
        a = initialize_progress!(root; description="A")
        b = initialize_progress!(root; description="B")
        cache = prepare_progress!(initialize_progress!(:state; description="Elsewhere"); description="Cached")
        reuse_progress!(cache)
        add_child!(a, cache)
        add_child!(b, cache)
        (; m, frames, target, replica) = mirrored(root)
        local_child = initialize_progress!(target; description="keep local")
        pop!(a.children, cache)
        flush(m)
        pop!(b.children, cache)
        flush(m)
        reattach && add_child!(root, cache)
        finalize_progress!(root)
        close(m)
        @test length(frames) == 4
        for f in frames
            f.seq == lost && continue
            @test apply_frame!(replica, f)
            if f.seq == 3
                @test !occursin("Cached", render_text(target))
            end
        end
        @test replica.final && replica.gaps == (lost == 0 ? 0 : 1)
        @test !apply_frame!(replica, last(frames))
        @test first(target.children) === local_child
        @test times(target)[3:end] == times(root)[2:end]
        @test count("Cached", render_text(target)) == Int(reattach)
        @test length(replica.nodes) == length(replica.ids) == count_nodes(root)
        @test length(replica.containers) == count_nodes(root) - 1
    end
end

@testitem "forgetting a container releases its links to surviving children" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    root = initialize_progress!(:state; description="Run")
    shared = initialize_progress!(root; description="shared")
    (; m, target, replica, sync!, apply_all!) = mirrored(root)
    apply_all!()
    copy = only(target.children)
    for i in 1:30
        host = initialize_progress!(root; description="reader")
        add_child!(host, shared)
        sync!()
        @test length(replica.containers[replica.ids[copy]]) == 2
        pop!(root.children, host)
        sync!()
        @test only(target.children) === copy
        @test replica.containers == Dict(replica.ids[copy] => Set([1]))
    end
    pop!(root.children, shared)
    close(m)
    apply_all!()
    @test isempty(replica.containers) && isempty(target.children)
    end
end

@testitem "Stop on the replica reaches the source node, and later children" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror, :interrupt] begin
    let
    asked = Int[]
    page = initialize_progress!(:state; description="Page")
    target = initialize_progress!(page; description="queued")
    root = initialize_progress!(:state; description="Worker fit")
    (; m, sync!, replica) = mirrored(root; target, on_interrupt = id -> push!(asked, id))
    stage = initialize_progress!(root; description="stage")
    inner = initialize_progress!(stage; description="inner")
    sync!()
    # A viewer stops a node of the replica: its id goes to the source side,
    # which applies it to the real node.
    replica_stage = only(c for c in target.children if c.impl.description == "stage")
    request_interrupt!(replica_stage)
    @test asked == [replica.ids[replica_stage]]
    request_interrupt!(m, only(asked))
    @test stage.interrupt[]
    @test interrupt_requested(inner)
    later = initialize_progress!(stage; description="created later")
    @test interrupt_requested(later)
    @test !interrupt_requested(root)
    sync!()
    @test occursin(r"▶ stage \[[^\]]*\] · interrupt requested", render_text(target))
    # A Stop above the replica (the page's) reaches the source root, once.
    request_interrupt!(page)
    @test asked[end] == 1
    request_interrupt!(page)
    @test count(==(1), asked) == 1
    request_interrupt!(m, 1)
    @test interrupt_requested(root)
    # Unknown ids are ignored.
    @test request_interrupt!(m, 10_000) === m
    finalize_progress!(root)
    close(m)
    # A request already made when the replica is set up is passed on at once.
    early = Int[]
    stopped = initialize_progress!(:state; description="stopped")
    request_interrupt!(stopped)
    progress_replica(stopped; on_interrupt = id -> push!(early, id))
    @test early == [1]
    # A failing handler is logged; the request itself stands.
    noisy = progress_replica(initialize_progress!(:state; description="noisy"); on_interrupt = _ -> error("down"))
    @test_logs (:error, r"on_interrupt") request_interrupt!(noisy.target)
    @test noisy.target.interrupt[]
    close(noisy)
    end
end

@testitem "structure changes made anywhere are mirrored: add_child!, a direct pop!, empty!" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    root = initialize_progress!(:state; description="Reader")
    (; m, target, replica, sync!, apply_all!) = mirrored(root)
    # A node made elsewhere and attached, as DynamicObjects attaches a shared
    # computation's node under each reader.
    elsewhere = initialize_progress!(:state; description="elsewhere")
    shared = initialize_progress!(elsewhere; description="shared lookup", N=2)
    initialize_progress!(shared; description="its own child")
    a = initialize_progress!(root; description="a")
    b = initialize_progress!(root; description="b")
    add_child!(a, shared)
    add_child!(b, shared)                              # held twice
    sync!()
    @test strip_live(render_text(target)) == strip_live(render_text(root))
    update_progress!(shared)                           # one change, under both
    sync!()
    replica_of(desc) = only(n for n in values(replica.nodes) if n.impl.description == desc)
    @test replica_of("shared lookup") in replica_of("a").children
    @test replica_of("shared lookup") in replica_of("b").children
    @test replica_of("shared lookup").impl.i == 1
    # Removed straight from the children set, the way DynamicObjects detaches.
    pop!(a.children, shared, nothing)
    sync!()
    @test strip_live(render_text(target)) == strip_live(render_text(root))
    @test !(replica_of("shared lookup") in replica_of("a").children)
    @test Treebars._track_for(shared, m) !== nothing   # b still holds it
    pop!(b.children, shared, nothing)
    sync!()
    @test Treebars._track_for(shared, m) === nothing   # left the tree: no longer followed
    @test Treebars._track_for(only(shared.children), m) === nothing
    update_progress!(shared)                           # no longer mirrored
    @test !(@atomic m.pending)
    add_child!(root, shared)                           # back again, followed afresh
    initialize_progress!(b; description="b1")
    initialize_progress!(b; description="b2")
    empty!(b.children)
    sync!()
    @test strip_live(render_text(target)) == strip_live(render_text(root))
    # Order follows the source, including a node pushed again after removal.
    pop!(root.children, a)
    push!(root.children, a)
    sync!()
    @test [c.impl.description for c in target.children] == [c.impl.description for c in root.children]
    @test length(replica.nodes) == count_nodes(root)
    close(m)
    apply_all!()
    @test strip_live(render_text(target)) == strip_live(render_text(root))
    @test times(target) == times(root)
    # A closed mirror leaves nothing on the nodes it followed.
    @test isnothing(@atomic root.impl.track)
    @test isnothing(@atomic root.children.track)
    @test isnothing(@atomic shared.impl.track)
    end
end

@testitem "mirror_progress: do-block, nothing, bad arguments, a failing send" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    frames = ProgressFrame[]
    root = initialize_progress!(:state; description="Job")
    rv = mirror_progress(f -> push!(frames, f), root) do
        @progress root "steps" for i in 1:3
        end
        :done
    end
    @test rv === :done
    @test frames[end].final
    @test sprint(show, frames[end]) == "ProgressFrame(#$(length(frames)), final, 2 nodes, 2 child lists, 0 plans)"
    @test mirror_progress(identity, nothing) === nothing
    @test mirror_progress(() -> 7, identity, nothing) == 7
    @test_throws ArgumentError mirror_progress(identity, root; interval=-1)
    # The first send fails loudly, before any work runs, and leaves no trace.
    @test_throws ErrorException mirror_progress(_ -> error("no channel"), root)
    @test isnothing(@atomic root.impl.track)
    # Later, a failing send closes the mirror once, logged; the run carries on.
    sends = Ref(0)
    m = Ref{Any}(nothing)
    @test_logs (:error, r"could not send a progress frame") match_mode=:any begin
        m[] = mirror_progress(_ -> (sends[] += 1) > 1 && error("gone"), root; interval=0)
        initialize_progress!(root; description="next")
        timedwait(() -> !isopen(m[]), 5)
    end
    @test !isopen(m[])
    @test isnothing(@atomic root.impl.track)
    close(m[])                                         # nothing more is sent
    @test sends[] == 2
    @test sprint(show, m[]) == "ProgressMirror(\"Job\", closed)"
    end
end

@testitem "a waiting send does not delay an independent mirror" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    a = initialize_progress!(:state; description="A")
    b = initialize_progress!(:state; description="B")
    gate = Base.Event()
    waiting = Threads.Atomic{Bool}(false)
    delivered = Threads.Atomic{Bool}(false)
    sent_a, sent_b = ProgressFrame[], ProgressFrame[]
    ma = mirror_progress(a; interval=0.05) do frame
        push!(sent_a, frame)
        if !frame.full
            waiting[] = true
            wait(gate)
        end
    end
    mb = mirror_progress(b; interval=0.05) do frame
        push!(sent_b, frame)
        frame.full || (delivered[] = true)
    end
    try
        # Structural changes alone queue a frame without a leading-edge
        # send on this task. There is no flush or further change to help B.
        add_child!(a, initialize_progress!(:state; description="a1"))
        @test timedwait(() -> waiting[], 5) == :ok
        add_child!(b, initialize_progress!(:state; description="b1"))
        @test timedwait(() -> delivered[], 5) == :ok
    finally
        notify(gate)
        close(ma)
        close(mb)
    end
    for (frames, label) in ((sent_a, "a1"), (sent_b, "b1"))
        @test [(f.seq, f.full, f.final) for f in frames] ==
            [(1, true, false), (2, false, false), (3, true, true)]
        @test only(frames[2].nodes).description == label
    end
    end
end

@testitem "a -t1 worker process mirrors its tree over a socket; Stop goes back" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror, :interrupt] begin
    using Sockets
    let
    server = listen(IPv4(127, 0, 0, 1), 0)
    port = getsockname(server)[2]
    # One thread: while the worker busy-waits, every frame comes from the
    # thread changing the tree. The worker reads Stop requests from the same
    # socket whenever it yields.
    script = """
    using Treebars, Serialization, Sockets
    spin(s) = (t = time(); while time() - t < s; end)
    sock = connect(ip"127.0.0.1", $port)
    write_lock = ReentrantLock()
    send(x) = lock(() -> serialize(sock, x), write_lock)
    root = initialize_progress!(:state; description="Worker fit")
    m = mirror_progress(send, root; interval=0.02)
    @async while isopen(sock)
        id = try deserialize(sock) catch; break end
        request_interrupt!(m, id)
    end
    @progress root "busy" for i in 1:20
        spin(0.02)
    end
    waiting = initialize_progress!(root; description="waiting for Stop")
    t0 = time()
    while !interrupt_requested(waiting) && time() - t0 < 60
        sleep(0.01)
    end
    stopped = interrupt_requested(waiting)
    finalize_progress!(root)
    close(m)
    send((:done, stopped, render_text(root)))
    sleep(0.5)
    close(sock)
    """
    proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no -t1 --project=$(Base.active_project()) -e $script`;
        stdout=stderr, stderr=stderr); wait=false)
    sock = accept(server)
    target = initialize_progress!(:state; description="queued")
    replica = progress_replica(target; on_interrupt = id -> serialize(sock, id))
    busy_frames = 0
    stop_sent = false
    done = nothing
    while true
        x = deserialize(sock)
        if x isa ProgressFrame
            @test apply_frame!(replica, x)
            occursin(r"▶ busy \(\d+/20\)", render_text(target)) && (busy_frames += 1)
            if !stop_sent && occursin("waiting for Stop", render_text(target))
                request_interrupt!(only(c for c in target.children if c.impl.description == "waiting for Stop"))
                stop_sent = true
            end
        else
            done = x
            break
        end
    end
    wait(proc)
    close(server)
    @test success(proc)
    @test busy_frames >= 3                             # the tree moved while the worker was busy
    @test stop_sent
    @test done[1] == :done
    @test done[2]                                      # the worker saw the Stop
    @test replica.final
    @test render_text(target) == done[3]
    @test occursin("✓ busy (20/20)", done[3])
    end
end

@testitem "a step that never yields still sends its mirror's last change to an outside reader" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    # The run enters a phase, then stays in one step that never yields (a long
    # native call in real runs). The step starts less than `interval` after the
    # frame that finished the previous phase, so the changing thread leaves it
    # for the trailing frame, and nothing changes during the step. Before the
    # mirror sender thread (todo 0pqvxp3) the trailing frame waited on a
    # `Timer`, which never fired while thread 1 was busy, so the replica showed
    # the step as not started until it ended, under every thread layout.
    # Frames go through a file with plain writes, which need no event loop.
    dir = mktempdir()
    frames = joinpath(dir, "frames")
    go = joinpath(dir, "go")
    script = """
    using Treebars, Serialization
    Base.cumulative_compile_timing(true)
    spin(s) = (t = time(); x = 0.0; while time() - t < s; x += sin(x); end; x)
    out = open($(repr(frames)), "w")
    function send(frame)
        bytes = sprint(serialize, frame)
        write(out, Int64(sizeof(bytes)), bytes)
        flush(out)
    end
    root = initialize_progress!(:state; description="busy")
    mirror_progress(send, root; interval=0.5) do
        @progress root begin
            @progress "prepare"
            spin(1.0)
            @progress "long step"
            touch($(repr(go)))
            gcs, compiling = Base.gc_num().pause, Base.cumulative_compile_time_ns()[1]
            spin(8.0)
            println(stderr, "during the step: ", Base.gc_num().pause - gcs, " collections, ",
                (Base.cumulative_compile_time_ns()[1] - compiling) ÷ 1_000_000, " ms compiling")
        end
    end
    close(out)
    println(Threads.nthreads(), " ", Threads.maxthreadid())
    """
    out = joinpath(dir, "out")
    cmd = `$(Base.julia_cmd()) --startup-file=no -t1 --project=$(Base.active_project()) -e $script`
    err = joinpath(dir, "err")
    proc = run(pipeline(cmd; stdout=out, stderr=err); wait=false)
    target = initialize_progress!(:state; description="queued")
    replica = progress_replica(target)
    offset = 0
    buffer = UInt8[]
    shown = false
    # Applies every complete frame written so far.
    function apply_new!()
        isfile(frames) || return
        open(frames) do io
            seek(io, offset)
            bytes = read(io)
            offset += length(bytes)
            append!(buffer, bytes)
        end
        while length(buffer) >= 8
            n = only(reinterpret(Int64, buffer[1:8]))
            length(buffer) >= 8 + n || break
            @test apply_frame!(replica, deserialize(IOBuffer(buffer[9:8+n])))
            deleteat!(buffer, 1:8+n)
        end
    end
    try
        t0 = time()
        while !isfile(go) && process_running(proc) && time() - t0 < 300
            sleep(0.05)
        end
        @test isfile(go)
        # Within a few intervals of the step starting, it shows as running,
        # while the step still runs.
        t1 = time()
        apply_new!()
        while !occursin("▶ long step", render_text(target)) && time() - t1 < 6
            sleep(0.05)
            apply_new!()
        end
        shown = occursin("▶ long step", render_text(target))
        @test shown
        @test process_running(proc)
        @test !replica.final
    finally
        wait(proc)
    end
    # Thread 1 neither allocates nor compiles during the step, so the child's
    # counts are the sender thread's. A collection it starts waits until thread
    # 1 reaches a GC safepoint, which the step never does, and its frame waits
    # with it; compiling allocates. Code the sender thread runs is compiled
    # beforehand (src/writer_threads.jl, `group_sent` in src/mirror.jl).
    shown || @info "The mirror's child process, for the failure above" child_stderr = read(err, String)
    @test success(proc)
    apply_new!()
    @test replica.final
    @test occursin("✓ long step", render_text(target))
    # The sender thread is outside Julia's thread pools: one more thread id,
    # the same number of threads.
    @test readchomp(out) == "1 2"
    end # let (restores @testset hard scope)
end

@testitem "a mirror whose send waits for thread 1 does not hold up snapshot files" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror, :snapshot] begin
    using Sockets
    let
    # A socket write waits for libuv's event loop, which only thread 1 runs, so
    # the mirror sender thread's write of the step's start cannot finish while
    # thread 1 is busy. Snapshot files have their own thread, which runs only
    # Treebars' code, so the snapshot of the same tree stays current meanwhile.
    server = listen(IPv4(127, 0, 0, 1), 0)
    port = getsockname(server)[2]
    dir = mktempdir()
    path = joinpath(dir, "busy.progress")
    go = path * ".go"
    script = """
    using Treebars, Serialization, Sockets
    spin(s) = (t = time(); x = 0.0; while time() - t < s; x += sin(x); end; x)
    sock = connect(ip"127.0.0.1", $port)
    root = initialize_progress!(:state; description="busy")
    snapshot_progress(root, $(repr(path)); interval=0.2) do
        mirror_progress(frame -> serialize(sock, frame), root; interval=0.2) do
            @progress root begin
                @progress "prepare"
                spin(0.5)
                @progress "long step"
                touch($(repr(go)))
                spin(5.0)
            end
            # Finished before the final frame, which then carries no running
            # duration: the exact comparison below needs that.
            finalize_progress!(root)
        end
    end
    serialize(sock, (:done, render_text(root), Threads.nthreads(), Threads.maxthreadid()))
    close(sock)
    """
    proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no -t1 --project=$(Base.active_project()) -e $script`;
        stdout=stderr, stderr=stderr); wait=false)
    sock = accept(server)
    target = initialize_progress!(:state; description="queued")
    replica = progress_replica(target)
    received = Threads.@spawn begin
        while true
            x = deserialize(sock)
            x isa ProgressFrame || return x
            apply_frame!(replica, x)
        end
    end
    stamp(text) = parse(Int, match(r"\(unix (\d+)\)", text)[1])
    try
        t0 = time()
        while !isfile(go) && process_running(proc) && time() - t0 < 300
            sleep(0.05)
        end
        @test isfile(go)
        t1 = time()
        seen = read(path, String)
        while !occursin("▶ long step", seen) && time() - t1 < 3
            sleep(0.05)
            seen = read(path, String)
        end
        @test occursin("▶ long step", seen)
        later = seen
        while stamp(later) <= stamp(seen) && time() - t1 < 4.5
            sleep(0.1)
            later = read(path, String)
        end
        @test stamp(later) > stamp(seen)
        @test startswith(later, "treebars snapshot · live")
        @test process_running(proc)
    finally
        wait(proc)
    end
    @test success(proc)
    done = fetch(received)
    close(server)
    @test done[1] == :done
    @test replica.final
    @test render_text(target) == done[2]
    @test occursin("✓ long step", done[2])
    # One snapshot writer and one mirror sender: two more thread ids.
    @test (done[3], done[4]) == (1, 3)
    @test startswith(read(path, String), "treebars snapshot · final")
    end # let (restores @testset hard scope)
end

@testitem "threads changing one tree at once: the frames alone reproduce it" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    # Every structure change is recorded inside the children set's lock, so the
    # replica gets the children in the order the source has them even when
    # threads add and remove at once. The test needs real threads to mean
    # anything; at -t1 it still runs, serially.
    root = initialize_progress!(:state; description="Parallel")
    frames = ProgressFrame[]
    frames_lock = ReentrantLock()
    m = mirror_progress(f -> lock(() -> push!(frames, roundtrip(f)), frames_lock), root; interval=0.001)
    elsewhere = initialize_progress!(:state; description="elsewhere")
    shared = [initialize_progress!(elsewhere; description="shared $k", N=3) for k in 1:4]
    workers = [initialize_progress!(root; description="worker $w", N=50) for w in 1:4]
    Threads.@threads for w in 1:4
        node = workers[w]
        for i in 1:50
            item = initialize_progress!(node; description="item $i", transient=i % 2 == 0)
            if i % 5 == 0
                add_child!(item, shared[mod1(i ÷ 5, 4)])
                update_progress!(shared[mod1(i ÷ 5, 4)])
                pop!(item.children, shared[mod1(i ÷ 5, 4)], nothing)
            end
            update_progress!(item, "step $i")
            i % 7 == 0 ? fail_progress!(item) : finalize_progress!(item)
            update_progress!(node)
        end
        @progress node "phased" for j in 1:5
            @progress "Load"
            @progress "Fit"
        end
        finalize_progress!(node)
    end
    finalize_progress!(root)
    flush(m)
    target = initialize_progress!(:state; description="queued")
    replica = progress_replica(target)
    deltas = lock(() -> copy(frames), frames_lock)
    @test all(f -> apply_frame!(replica, f), deltas)
    @test replica.gaps == 0
    @test render_text(target; phase_overview=true) == render_text(root; phase_overview=true)
    @test times(target) == times(root)
    @test length(replica.nodes) == count_nodes(root)
    close(m)
    @test apply_frame!(replica, lock(() -> frames[end], frames_lock))
    @test render_text(target; phase_overview=true) == render_text(root; phase_overview=true)
    @test phase_overview(target) == phase_overview(root)
    end
end

@testitem "frames through a Channel, applied by another task while the run goes on" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    # The shape a worker transport has: frames queue in a channel and a
    # receiving task applies them as they arrive, concurrently with the run.
    root = initialize_progress!(:state; description="Streamed")
    target = initialize_progress!(:state; description="queued")
    replica = progress_replica(target)
    channel = Channel{ProgressFrame}(Inf)
    seen_running = Threads.Atomic{Int}(0)
    receiver = Threads.@spawn for frame in channel
        apply_frame!(replica, roundtrip(frame))
        occursin(r"▶ steps \(\d+/40\)", render_text(target)) && Threads.atomic_add!(seen_running, 1)
    end
    mirror_progress(frame -> put!(channel, frame), root; interval=0.005) do
        @progress root "steps" for i in 1:40
            sleep(0.005)
            i % 10 == 0 && update_progress!(__progress__, "at $i")
        end
        finalize_progress!(root)
    end
    close(channel)
    wait(receiver)
    @test seen_running[] >= 3
    @test replica.final
    @test render_text(target) == render_text(root)
    @test times(target) == times(root)
    end
end

@testitem "a long run's mirror and replica stay the size of its tree" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    # Many transient items, each with its own prepared phases: what they leave
    # behind on either side is their counts on the node that keeps them, not
    # one entry per item.
    root = initialize_progress!(:state; description="Long")
    (; m, target, replica, sync!, apply_all!) = mirrored(root; interval=0.001)
    @progress root "Items" for item in 1:300
        @progress "Load"
        @progress "Fit"
        item % 50 == 0 && sync!()
    end
    sync!()
    @test occursin("Load: 0 pending · 0 running · 300 finished", render_text(target; phase_overview=true))
    @test phase_overview(target) == phase_overview(root)
    @test length(replica.nodes) == count_nodes(root)
    @test length(replica.groups) <= 2
    @test length(m.group_ids) <= 2
    @test length(m.groups) == length(m.group_ids)
    @test length(replica.group_ids) == length(replica.groups)
    @test length(m.group_sent) <= 2
    # Finished first: a running root's duration is read off the clock, so two
    # renders of it a moment apart can differ by a millisecond.
    finalize_progress!(root)
    close(m)
    apply_all!()
    @test render_text(target; phase_overview=true) == render_text(root; phase_overview=true)
    end
end

@testitem "moving a prepared subtree preserves nested plans on deltas and on close" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    for split in (false, true), immediate in (false, true), shared in (false, true)
        root = initialize_progress!(:state; description="Job")
        a = initialize_progress!(root; description="A")
        b = initialize_progress!(root; description="B")
        with_prepared_phases(a, (cache="Cache", load="Load")) do phases
            reuse_progress!(phases.cache)
            with_prepared_progress(phases.load) do stage
                with_prepared_phases(stage, ["Index"]) do nested
                    reuse_progress!(only(nested))
                end
            end
        end
        shared && add_child!(b, a)
        finalize_progress!(a)
        finalize_progress!(b)
        (; m, target, replica, sync!, apply_all!) = mirrored(root)
        apply_all!()
        original = first(target.children)
        @test phase_overview(target) == phase_overview(root)
        @test length(phase_overview(root)) == 2
        for i in 1:(immediate ? 1 : 8)
            pop!(root.children, a)
            if split
                sync!()
                @test phase_overview(target) == phase_overview(root)
            end
            add_child!(root, a)
            immediate && break
            sync!()
            @test phase_overview(target) == phase_overview(root)
            @test times(target) == times(root)
            @test length(m.groups) == length(m.group_ids) == length(m.group_sent) == 2
            @test length(m.group_host) == length(m.host_groups) == 2
            @test length(replica.groups) == length(replica.group_ids) == length(replica.host_groups) == 2
        end
        finalize_progress!(root)
        close(m)
        apply_all!()
        @test (last(collect(target.children)) === original) == shared
        @test phase_overview(target) == phase_overview(root)
        @test times(target) == times(root)
        @test render_text(target; phase_overview=true) == render_text(root; phase_overview=true)
        @test occursin("1 reused", render_text(target; phase_overview=true))
    end
end

@testitem "mirror plan indexes preserve order and release departed hosts" setup=[TreebarsTestImports, MirrorHelpers] tags=[:unit, :mirror] begin
    let
    root = initialize_progress!(:state; description="plans")
    # Many plans on one host used to copy and scan that host for each plan.
    for i in 1:1600
        with_prepared_phases(_ -> nothing, root, ["plan $i"])
    end
    frames = ProgressFrame[]
    m = mirror_progress(f -> push!(frames, f), root; interval=1e6)
    full() = lock(() -> Treebars._build_frame(m; full=true), m.lock)
    frame = full()
    @test length(frame.groups) == 1600
    @test @allocated(full()) < 8_000_000
    @test frame.group_order == first(frames).group_order
    close(m)

    # Many hosts used to rebuild a global membership set for each one.
    root = initialize_progress!(:state; description="hosts")
    for i in 1:800
        host = initialize_progress!(root; description="host $i")
        with_prepared_phases(_ -> nothing, host, ["plan $i"])
    end
    (; m, target, replica, sync!, apply_all!) = mirrored(root)
    apply_all!()
    frame = lock(() -> Treebars._build_frame(m; full=true), m.lock)
    reorder() = Treebars._apply_groups!(replica, Treebars._GroupState[], frame.group_order)
    reorder()
    @test @allocated(reorder()) < 8_000_000
    @test phase_overview(target) == phase_overview(root)
    empty!(root.children)
    sync!()
    @test isempty(m.groups) && isempty(m.group_ids) && isempty(m.group_host)
    @test isempty(replica.groups) && isempty(replica.group_ids)
    @test isempty(m.host_groups) && isempty(replica.host_groups)
    close(m)
    end
end
