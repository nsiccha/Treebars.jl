using TestItemRunner

@testitem "snapshot write failures remove temporary files and only their own tracks" tags=[:unit, :snapshot, :observation_cleanup] begin
    using Treebars
    mktempdir() do dir
        root = initialize_progress!(:state; description="root")
        child = initialize_progress!(root; description="child")
        survivor = mirror_progress(_ -> nothing, root; interval=60)
        try
            # Writing succeeds, but a directory cannot be replaced by a file.
            path = mkdir(joinpath(dir, "snapshot"))
            @test_throws Base.IOError snapshot_progress(root, path; interval=60)
            @test readdir(dir) == ["snapshot"]
            @test all(n -> Treebars._node_tracks(n) === Treebars._track_for(n, survivor), (root, child))
            @test all(s -> s.node !== root, @atomic Treebars._SNAPSHOTS.open)

            for final in (false, true)
                path = joinpath(dir, "later-$final")
                s = snapshot_progress(root, path; interval=60)
                rm(path)
                mkdir(path)
                @test_logs (:error, r"could not write the progress snapshot") begin
                    if final
                        close(s)
                    else
                        lock(s.lock) do
                            @atomic s.last_ns = time_ns() - s.interval_ns
                            update_progress!(child, "changed")
                        end
                    end
                end
                @test !isopen(s)
                @test !ispath(s.tmp)
                @test all(n -> isnothing(Treebars._track_for(n, s)), (root, child))
                @test all(n -> !isnothing(Treebars._track_for(n, survivor)), (root, child))
                @test !(s in (@atomic Treebars._SNAPSHOTS.open))
                close(s)
            end
        finally
            close(survivor)
        end
    end
end

@testitem "mirror subtree removal serializes descendant detach" tags=[:unit, :mirror, :observation_cleanup] begin
    using Treebars
    root = initialize_progress!(:state)
    child = initialize_progress!(root)
    leaf = initialize_progress!(child)
    m = mirror_progress(_ -> nothing, root; interval=60)
    try
        # The removing task must keep the child observed until it can lock
        # that child's set. Otherwise this pop loses the leaf's release hook.
        task = lock(child.children.lock) do
            task = @async pop!(root.children, child)
            yield()
            @test !istaskdone(task)
            pop!(child.children, leaf)
            task
        end
        wait(task)
        @test all(n -> isnothing(Treebars._track_for(n, m)), (child, leaf))
        @test all(t -> isnothing(@atomic t.node), m.dirty)
    finally
        close(m)
    end
end

@testitem "mirror stop releases children detached while shutdown waits" tags=[:unit, :mirror, :observation_cleanup] begin
    using Treebars
    root = initialize_progress!(:state)
    child = initialize_progress!(root)
    leaf = initialize_progress!(child)
    m = mirror_progress(_ -> nothing, root; interval=60)
    # Exercise the cleanup shared by close and send-failure paths. Hold the
    # root's lock so shutdown has closed admission but has not read its kids.
    task = lock(root.children.lock) do
        task = @async lock(() -> Treebars._stop!(m), m.lock)
        yield()
        @test !isopen(m)
        @test !istaskdone(task)
        pop!(root.children, child)
        task
    end
    wait(task)
    @test all(n -> isnothing(Treebars._track_for(n, m)), (root, child, leaf))
    @test all(n -> isnothing(@atomic n.children.track), (root, child, leaf))
    @test isempty(m.dirty) && isempty(m.ops) && isempty(m.left)
end

@testitem "closed mirrors discard late callbacks and retained plan indexes" tags=[:unit, :mirror, :observation_cleanup] begin
    using Treebars
    for failure in (:none, :opening, :later, :final)
        root = initialize_progress!(:state; description="root")
        @progress root begin
            @progress "phase"
        end
        nodes = [root; collect(root.children)]
        other = mirror_progress(_ -> nothing, root; interval=60)
        sends = Ref(0)
        send(frame) = begin
            sends[] += 1
            (failure === :opening || (failure === :later && sends[] > 1) ||
                (failure === :final && frame.final)) && error("transport failed")
        end
        try
            if failure === :opening
                @test_throws ErrorException mirror_progress(send, root; interval=60)
                @test all(n -> Treebars._node_tracks(n) === Treebars._track_for(n, other), nodes)
                continue
            end
            m = mirror_progress(send, root; interval=60)
            tracks = [Treebars._track_for(n, m) for n in nodes]
            @test !isempty(m.groups)
            if failure === :later
                update_progress!(root, "changed")
                @test_logs (:error, r"could not send a progress frame") flush(m)
            elseif failure === :final
                @test_logs (:error, r"could not send the final progress frame") close(m)
            else
                close(m)
            end
            @test !isopen(m)
            # Model callbacks that captured their track before shutdown.
            foreach(Treebars._track_changed, tracks)
            @test isempty(m.dirty) && isempty(m.ops) && isempty(m.left) && isempty(m.left_hosts)
            @test all(isempty, (m.group_ids, m.groups, m.group_host, m.group_sent, m.host_groups))
            @test all(t -> isnothing(@atomic t.node), tracks)
            @test all(n -> Treebars._node_tracks(n) === Treebars._track_for(n, other), nodes)
            close(m)
        finally
            close(other)
        end
    end
end

@testitem "observers preserve shared edges during concurrent attach and detach" tags=[:unit, :mirror, :snapshot, :observation_cleanup] begin
    using Treebars
    mktempdir() do dir
        root = initialize_progress!(:state; description="root")
        parents = [initialize_progress!(root; description="parent $i") for i in 1:3]
        shared = initialize_progress!(:state; description="shared")
        leaf = initialize_progress!(shared; description="leaf")
        add_child!(parents[1], shared)
        replica = progress_replica(initialize_progress!(:state))
        m = mirror_progress(f -> apply_frame!(replica, f), root; interval=60)
        s = snapshot_progress(root, joinpath(dir, "snapshot"); interval=60)
        try
            @sync for parent in parents[2:end]
                Threads.@spawn for _ in 1:30
                    add_child!(parent, shared)
                    yield()
                    update_progress!(leaf)
                    pop!(parent.children, shared)
                end
            end
            @test Treebars._track_for(shared, m).refs == 1
            @test Treebars._track_for(shared, s).refs == 1
            @test Treebars._track_for(leaf, m).refs == 1
            flush(m)
            @test length(replica.nodes) == 6
            close(s)
            @test !isnothing(Treebars._track_for(leaf, m))
            pop!(parents[1].children, shared)
            flush(m)
            @test length(replica.nodes) == 4
            @test all(n -> isnothing(Treebars._track_for(n, m)), (shared, leaf))
            @test all(n -> isnothing(@atomic n.impl.track) && isnothing(@atomic n.children.track), (shared, leaf))
        finally
            close(s)
            close(m)
            close(replica)
        end
    end
end

@testitem "mirror shutdown clears cycles and rejects captured append callbacks" tags=[:unit, :mirror, :observation_cleanup] begin
    using Treebars
    for ending in (:close, :send_failure, :detach_during_stop)
        root = initialize_progress!(:state)
        a = initialize_progress!(root)
        b = initialize_progress!(a)
        add_child!(b, a)
        other = mirror_progress(_ -> nothing, root; interval=60)
        sends = Ref(0)
        m = mirror_progress(root; interval=60) do frame
            sends[] += 1
            ending === :send_failure && sends[] > 1 && error("transport failed")
        end
        tracks = [Treebars._track_for(n, m) for n in (root, a, b)]
        try
            if ending === :close
                close(m)
            elseif ending === :send_failure
                update_progress!(root, "changed")
                @test_logs (:error, r"could not send a progress frame") flush(m)
            else
                task = lock(root.children.lock) do
                    task = @async lock(() -> Treebars._stop!(m), m.lock)
                    yield()
                    @test !isopen(m)
                    pop!(root.children, a)
                    task
                end
                wait(task)
            end
            @test all(n -> isnothing(Treebars._track_for(n, m)), (root, a, b))
            @test all(t -> isnothing(@atomic t.node), tracks)
            @test all(n -> !isnothing(Treebars._track_for(n, other)), (root, a, b))
            # A callback may have read its parent's old track before stop.
            late = initialize_progress!(:state)
            Treebars._tracked_append(first(tracks), late)
            @test isnothing(Treebars._track_for(late, m))
            @test isempty(m.ops) && isempty(m.dirty)
            @test isempty(m.unwatch)
        finally
            close(m)
            close(other)
        end
        @test all(n -> isnothing(Treebars._node_tracks(n)), (root, a, b))
    end
end

@testitem "a cycle detached before or during snapshot close loses only that observer" tags=[:unit, :mirror, :snapshot, :observation_cleanup] begin
    using Treebars
    for during in (false, true)
        root = initialize_progress!(:state)
        branch = initialize_progress!(root)
        a = initialize_progress!(branch)
        b = initialize_progress!(a)
        add_child!(b, a)
        m = mirror_progress(identity, root; interval=60)
        s = snapshot_progress(root, tempname(); interval=60)
        try
            if during
                task = lock(root.children.lock) do
                    task = @async close(s)
                    yield()
                    @test !isopen(s)
                    pop!(root.children, branch)
                    task
                end
                wait(task)
            else
                pop!(root.children, branch)
                close(s)
            end
            @test all(n -> isnothing(Treebars._track_for(n, s)), (root, branch, a, b))
            @test isempty(s.unwatch)
            @test !isnothing(Treebars._track_for(root, m))
            @test isnothing(Treebars._track_for(branch, m))
        finally
            close(s)
            close(m)
        end
        @test all(n -> isnothing(Treebars._node_tracks(n)), (root, branch, a, b))
    end
end

@testitem "opposite cyclic edge removals complete before and during mirror shutdown" tags=[:unit, :mirror, :snapshot, :observation_cleanup] begin
    # A subprocess can report a lock regression and exit without hanging the
    # test runner on the two intentionally blocked tasks or cleanup.
    program = raw"""
        using Treebars
        root = initialize_progress!(:state)
        a = initialize_progress!(root)
        b = initialize_progress!(a)
        add_child!(b, a)
        m = mirror_progress(_ -> nothing, root; interval=60)
        s = snapshot_progress(root, tempname(); interval=60)
        # On a lock regression the exit hook must not wait on a stuck task.
        Treebars._registry_remove!(Treebars._SNAPSHOTS, s)
        go = Base.Event()
        ready = Channel{Nothing}(2)
        tasks = [@async(lock(parent.children.lock) do
            put!(ready, nothing)
            wait(go)
            pop!(parent.children, child)
        end) for (parent, child) in ((a, b), (b, a))]
        take!(ready); take!(ready)
        stopping = ARGS[1] == "stopping"
        if stopping
            lock(root.children.lock)
            stopper = @async lock(() -> Treebars._stop!(m), m.lock)
            snapshot_stop = @async close(s)
            yield()
            @assert !isopen(m) && !isopen(s)
        end
        notify(go)
        for _ in 1:10
            yield()
        end
        all(istaskdone, tasks) || exit(1)
        foreach(fetch, tasks)
        if stopping
            unlock(root.children.lock)
            wait(stopper)
            wait(snapshot_stop)
        else
            close(m)
            close(s)
        end
        @assert all(n -> isnothing(Treebars._node_tracks(n)), (root, a, b))
        @assert isempty(m.unwatch) && isempty(s.unwatch)
    """
    for mode in ("live", "stopping")
        cmd = `$(Base.julia_cmd()) --startup-file=no --compiled-modules=no --compile=min --project=$(dirname(Base.active_project())) -e $program $mode`
        @test success(cmd)
    end
end
