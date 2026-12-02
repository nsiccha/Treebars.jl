using TestItemRunner

# Term-backend lifecycle regression tests (snag with-progress-te-b4c1f9b9).
# Area tag: :term. These items need only Treebars + Term, so they use a local
# snippet instead of TreebarsTestImports (which drags the DO/HTMX/HTTP stack).

@testsnippet TermTestImports begin
    using Dates: Millisecond
    using Test, Treebars, Term
    using Treebars: isrunning, is_pending, is_running, is_finished, is_failed,
        is_skipped, is_reused, duration, eta, render_text
end

@testsnippet TermRenderProbe begin
    # A real Term column pauses inside render, after the shared IOBuffer has
    # already been written. This forces the final/background render overlap
    # without depending on corrupting the buffer by chance.
    mutable struct RenderProbe <: Term.Progress.AbstractColumn
        parent::Term.Progress.ProgressJob
        measure::Term.Measure
        entered::Channel{Nothing}
        release::Channel{Nothing}
        active::Threads.Atomic{Int}
        overlaps::Threads.Atomic{Int}
        pause::Threads.Atomic{Bool}
        fail::Threads.Atomic{Bool}
    end
    RenderProbe(job) = RenderProbe(job, Term.Measure(""), Channel{Nothing}(1),
        Channel{Nothing}(1), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
        Threads.Atomic{Bool}(true), Threads.Atomic{Bool}(false))
    function Term.Progress.update!(col::RenderProbe, ::String)
        active = Threads.atomic_add!(col.active, 1)
        try
            if active != 0
                Threads.atomic_add!(col.overlaps, 1)
                error("overlapping terminal renders")
            end
            if Threads.atomic_xchg!(col.pause, false)
                put!(col.entered, nothing)
                take!(col.release)
            end
            col.fail[] && error("injected terminal render failure")
            return ""
        finally
            Threads.atomic_add!(col.active, -1)
        end
    end
    function probed_root()
        root = initialize_progress!(:term)
        probe = lock(root.meta.lock) do
            job = initialize_progress!(root, 10; description="render probe")
            probe = RenderProbe(job.impl)
            push!(job.impl.columns, probe)
            probe
        end
        root, probe
    end
end

@testitem "term finalization serializes with an in-flight render and joins it" setup=[TermTestImports, TermRenderProbe] tags=[:unit, :term] begin
    let
        root, probe = probed_root()
        fin = nothing
        try
            @test timedwait(() -> isready(probe.entered), 30) === :ok
            fin = Threads.@spawn try
                finalize_progress!(root.impl)
                nothing
            catch err
                err
            end
            # The old implementation enters the same column a second time,
            # failing while the first render is still held at the gate.
            @test timedwait(() -> istaskdone(fin), 0.2) === :timed_out
        finally
            put!(probe.release, nothing)
            if fin !== nothing
                @test timedwait(() -> istaskdone(fin), 30) === :ok
                @test fetch(fin) === nothing
                @test istaskdone(root.meta.thread)
            end
            # Also clean up on the old implementation during the positive control.
            lock(root.meta.lock) do
                root.impl.running && Term.Progress.stop!(root.impl)
            end
            @test timedwait(() -> istaskdone(root.meta.thread), 30) === :ok
            fetch(root.meta.thread)
        end
        @test probe.overlaps[] == 0
        @test !is_running(root)
        @test istaskdone(root.meta.thread)
        @test finalize_progress!(root.impl) === nothing
    end
end

@testitem "term mutations share the render lock" setup=[TermTestImports] tags=[:unit, :term] begin
    let
        root = initialize_progress!(:term)
        job = initialize_progress!(root, 100; description="shared updates")
        try
            for operation in (
                () -> update_progress!(job, 3),
                () -> update_progress!(job),
                () -> update_progress!(job, Treebars.IncrementBy(2)),
                () -> update_progress!(job, "message"),
                () -> update_progress!(job, nothing; detail="metadata"),
                () -> update_progress!(job, nothing; detail="updated metadata"),
                () -> finalize_progress!(job.impl),
            )
                task = lock(root.meta.lock) do
                    # @async stays on this thread: yield runs it until it
                    # completes (old code) or blocks on our lock (fixed code).
                    task = @async operation()
                    yield()
                    @test !istaskdone(task)
                    task
                end
                fetch(task)
            end
        finally
            finalize_progress!(root.impl)
        end
        @test istaskdone(root.meta.thread)
    end
end

@testitem "term rendering failures stop and join the renderer without losing work errors" setup=[TermTestImports, TermRenderProbe] tags=[:unit, :term] begin
    let
        # A raw bar without a background task deterministically exercises a
        # foreground render failure; managed bars exercise the task path below.
        bar = Term.Progress.ProgressBar()
        job = Term.Progress.addjob!(bar; N=2, description="foreground failure")
        probe = RenderProbe(job)
        probe.pause[] = false
        probe.fail[] = true
        push!(job.columns, probe)
        Term.Progress.start!(bar)
        @test_throws "injected terminal render failure" finalize_progress!(bar)
        @test !bar.running
        @test bar.task === nothing
        @test finalize_progress!(bar) === nothing

        # The background renderer fails first. Both a successful callback and
        # a throwing one must surface that error through with_progress, even
        # though the bar's running flag is already false.
        for work_fails in (false, true)
            work_error = ErrorException("original work failure")
            seen_root = Ref{Any}(nothing)
            caught = try
                with_progress(:term, 2) do job
                    root = Treebars.root(job)
                    seen_root[] = root
                    probe = lock(root.meta.lock) do
                        probe = RenderProbe(job.impl)
                        probe.pause[] = false
                        probe.fail[] = true
                        push!(job.impl.columns, probe)
                        probe
                    end
                    @test timedwait(() -> istaskdone(root.meta.thread), 30) === :ok
                    work_fails && throw(work_error)
                    :result
                end
                nothing
            catch e
                e
            end
            if work_fails
                @test caught isa CompositeException
                @test work_error in caught.exceptions
                @test occursin("injected terminal render failure", sprint(showerror, caught.exceptions[end]))
            else
                @test occursin("injected terminal render failure", sprint(showerror, caught))
            end
            @test !is_running(seen_root[])
            @test istaskdone(seen_root[].meta.thread)
            @test seen_root[].impl.task === nothing
        end
    end
end

@testitem "term concurrent counter and label updates remain coherent" setup=[TermTestImports] tags=[:unit, :term] begin
    let
        root = initialize_progress!(:term)
        job = initialize_progress!(root, 400; description="concurrent updates")
        try
            @sync for worker in 1:4
                Threads.@spawn for i in 1:100
                    update_progress!(job; detail="worker $worker step $i")
                    render_text(root)
                    yield()
                end
            end
            @test job.impl.i == 400
            @test length(job.meta.labels) == 1
            @test length(job.children) == 1
            @test occursin("(400/400)", render_text(root))
        finally
            finalize_progress!(root)
        end
        @test is_finished(job)
        @test is_finished(root)
        @test istaskdone(root.meta.thread)
        @test !istaskfailed(root.meta.thread)
        stopped_at = job.impl.stoptime
        finalize_progress!(job.impl)
        @test job.impl.stoptime === stopped_at
    end
end

@testitem "term backend finalizes without child->parent->child recursion" setup=[TermTestImports] tags=[:unit, :term] begin
    let
        # Terminal state is observable: a stopped job / bar reads not-running.
        # (Pre-fix both read `true` forever via the `isrunning(::ProgressNode)`
        # fallback — the lie that drove the unbounded recursion.)
        root = initialize_progress!(:term)
        child = initialize_progress!(root, 3; description="term-facts")
        @test isrunning(child)
        @test isrunning(root)
        finalize_progress!(child.impl)
        @test child.impl.finished
        @test !isrunning(child)
        @test isrunning(root)
        finalize_progress!(root.impl)
        @test !root.impl.running
        @test !isrunning(root)

        # Failing marks Term impls terminal too (pre-fix: the generic
        # `fail_progress!` fallback only logged, so the fail walk recursed
        # the same way).
        froot = initialize_progress!(:term)
        fchild = initialize_progress!(froot, 2; description="term-fail-facts")
        fail_progress!(fchild.impl, ErrorException("boom"))
        @test fchild.impl.finished
        @test !isrunning(fchild)
        fail_progress!(froot.impl, ErrorException("boom"))
        @test !froot.impl.running
        @test !isrunning(froot)

        # End-to-end success path: the block runs, the bar stops, the call
        # returns. Bounded: pre-fix this recurses forever, so an unbounded
        # call would hang the suite instead of failing it.
        ran = Ref(false)
        t = @async redirect_stdout(devnull) do
            with_progress(:term, 3; description="term-e2e") do p
                for i in 1:3
                    update_progress!(p, i)
                end
            end
            ran[] = true
        end
        completed = timedwait(() -> istaskdone(t), 60) === :ok
        @test completed
        if completed
            fetch(t)  # rethrow any task exception into the test
            @test ran[]
        end

        # End-to-end fail path: the block error propagates (not a hang) and
        # the bar stops.
        caught = Ref{Any}(nothing)
        e2ebar = Ref{Any}(nothing)
        t2 = @async redirect_stdout(devnull) do
            try
                with_progress(:term, 2; description="term-e2e-fail") do p
                    e2ebar[] = p.parent
                    error("boom")
                end
            catch e
                caught[] = e
            end
        end
        completed2 = timedwait(() -> istaskdone(t2), 60) === :ok
        @test completed2
        if completed2
            fetch(t2)
            @test caught[] isa ErrorException
            @test !e2ebar[].impl.running
        end
    end
end

@testitem "term backend query parity and text dump" setup=[TermTestImports] tags=[:unit, :term] begin
    let
        # A running counter job answers every lifecycle query (pre-fix
        # `is_running`/`is_finished`/`is_failed`/`duration` threw MethodError).
        root = initialize_progress!(:term)
        @test is_pending(root) == false
        @test is_running(root) == true
        @test is_finished(root) == false
        @test is_failed(root) == false
        @test is_skipped(root) == false
        @test eta(root) === nothing
        @test_throws ErrorException duration(root)

        job = initialize_progress!(root, 4; description="term-query")
        update_progress!(job, 1)
        @test is_pending(job) == false
        @test is_running(job) == true
        @test is_finished(job) == false
        @test is_failed(job) == false
        @test is_skipped(job) == false
        @test eta(job) === nothing
        @test duration(job) isa Millisecond
        @test duration(job) >= Millisecond(0)

        # A label job (no counter) has the same query shape.
        lab = initialize_progress!(root; description="term-label", value="v")
        @test is_running(lab) == true
        @test is_finished(lab) == false
        @test duration(lab) isa Millisecond

        # A running tree dumps as text instead of throwing: markers plus the
        # jobs' descriptions, counters and durations; the description-less
        # root bar keeps its impl type name.
        txt = render_text(root)
        @test occursin("▶", txt)
        @test occursin("term-query", txt)
        @test occursin("term-label", txt)
        @test occursin("(1/4)", txt)
        @test occursin("ProgressBar", txt)

        # Terminal states: finished reads finished, and the job duration is
        # frozen (two reads agree exactly).
        finalize_progress!(job.impl)
        @test is_running(job) == false
        @test is_finished(job) == true
        d1 = duration(job)
        sleep(0.05)
        @test duration(job) == d1

        # Term.jl records no failure, so a failed job reads finished — the
        # documented contract (check for the propagated exception instead).
        froot = initialize_progress!(:term)
        fjob = initialize_progress!(froot, 2; description="term-query-fail")
        fail_progress!(fjob.impl, ErrorException("boom"))
        @test is_running(fjob) == false
        @test is_failed(fjob) == false
        @test is_finished(fjob) == true

        # Term.jl has no reused display either: reusing a job finalizes it.
        rjob = initialize_progress!(froot, 2; description="term-query-reused")
        reuse_progress!(rjob)
        @test is_running(rjob) == false
        @test is_finished(rjob) == true
        @test is_reused(rjob) == false

        # A finished tree dumps with finished markers.
        finalize_progress!(lab.impl)
        finalize_progress!(root.impl)
        @test is_running(root) == false
        @test is_finished(root) == true
        ftxt = render_text(root)
        @test occursin("✓", ftxt)
        @test !occursin("▶", ftxt)
        fail_progress!(froot.impl, ErrorException("boom"))
    end
end

# Snag consumer-instrum-6aa1c5bc: the counter total spells the same on `:term`
# as on `:state` — positionally, as `N=`, or `nothing` for a label job.
@testitem "term backend child counter total: positional, N= keyword, or nothing" setup=[TermTestImports] tags=[:unit, :term] begin
    let
        root = initialize_progress!(:term)
        kw = initialize_progress!(root; description="term-kw", N=4)
        @test kw.impl.N == 4
        @test initialize_progress!(root, 3; description="term-positional").impl.N == 3
        label = initialize_progress!(root, nothing; description="term-nothing")
        @test isnothing(label.impl.N)
        @test is_running(label)
        update_progress!(kw, 1)
        txt = render_text(root)
        @test occursin("term-kw", txt) && occursin("(1/4)", txt)
        @test occursin("term-nothing", txt)
        @test_throws ArgumentError initialize_progress!(root, 3; N=4)
        @test_throws ArgumentError initialize_progress!(root, "label")
        finalize_progress!(root.impl)
    end
end
