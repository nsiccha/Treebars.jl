using TestItemRunner

# `polling_fetchindex` keeps the tree of a finished or failed run in a
# "Progress" box below the answer. A route without a docstring or steps has a
# tree that displays nothing, and its box held only the heading
# (snag kept-progress-bo-693ca57d).

@testitem "a kept tree that displays nothing gets no Progress box" setup=[TreebarsTestImports] tags=[:unit, :polling] begin
    let
    html(x) = repr(MIME"text/html"(), x)
    ext = Base.get_extension(Treebars, :HTMXObjectsExt)
    kept(node; kw...) = html(ext._polling_inner_done("answer",
        ext._kept_progress(node, treebar_texts(); kw...)))
    bare = "<div class=\"treebar-terminal-content\">answer</div>"
    wrapper(; kw...) = initialize_progress!(:state; description="", kw...)

    @test kept(nothing) == bare
    # A route's own node, and that node below an operation's root.
    alone, nested, hidden = wrapper(), wrapper(), wrapper()
    initialize_progress!(nested; description="")
    initialize_progress!(hidden; description="Hidden", displayed=false)
    # A root that nobody ended would say "Starting..." in the box.
    @test kept(nested) == kept(hidden) == bare
    for root in (alone, nested, hidden), finish! in (finalize_progress!, fail_progress!)
        finish!(root)
        @test kept(root) == bare
        @test kept(root; open=true) == bare
        @test kept(root; phase_overview=true) == bare
    end
    # The run's own node can be hidden, below a parent: a root always shows.
    @test kept(initialize_progress!(wrapper(); description="Hidden", displayed=false)) == bare
    end
end

@testitem "a kept tree that displays anything keeps its Progress box" setup=[TreebarsTestImports] tags=[:unit, :polling] begin
    let
    html(x) = repr(MIME"text/html"(), x)
    ext = Base.get_extension(Treebars, :HTMXObjectsExt)
    kept(node; kw...) = html(ext._kept_progress(node, treebar_texts(); kw...))
    wrapper(; kw...) = initialize_progress!(:state; description="", kw...)

    described = initialize_progress!(:state; description="Work")
    noted = wrapper()
    update_progress!(noted, "3 rows read")
    counted = wrapper(; N=4)
    stepped = wrapper()
    initialize_progress!(initialize_progress!(stepped; description=""); description="Load")
    # Shown on request: a bare step counts in its parent's pills.
    requested = wrapper()
    initialize_progress!(requested; description="", displayed=true)
    for (node, shown) in (described => "Work", noted => "3 rows read", counted => "0 / 4",
            stepped => "Load", requested => "1 finished")
        foreach(finalize_progress!, node.children)
        finalize_progress!(node)
        @test startswith(kept(node), "<details class=\"treebar-frozen\"><summary>Progress</summary>")
        @test startswith(kept(node; open=true), "<details class=\"treebar-frozen\" open")
        @test occursin(shown, kept(node))
    end

    # The overview of a phase plan is content, also where no phase has a row.
    planned = wrapper()
    with_prepared_phases(_ -> nothing, planned, (; load="Load", fit="Fit"); displayed=false)
    finalize_progress!(planned)
    @test kept(planned) == ""
    @test occursin("treebar-phase-overview", kept(planned; phase_overview=true))
    end
end

@testmodule KeptProgressFixtures begin
    using Treebars, DynamicObjects
    export KeptProgressRuns
    @dynamicstruct struct KeptProgressRuns
        __status__ = initialize_progress!(:state; description="")
        plain(key) = key === :fail ? error("Synthetic failure") : "Answer"
        "Documented run"
        documented(key) = key === :fail ? error("Synthetic failure") : "Answer"
    end
end

@testitem "polling_fetchindex answers a run without a displayed step without a Progress box" setup=[KeptProgressFixtures, TreebarsTestImports] tags=[:unit, :polling] begin
    using Logging
    let
    html(x) = repr(MIME"text/html"(), x)
    runs = KeptProgressRuns()
    function answer(ip, key)
        poll() = html(polling_fetchindex(identity, ip, key; poll_url="/poll"))
        with_logger(NullLogger()) do   # `safely` logs the synthetic failure
            timedwait(() -> !occursin("hx-trigger", poll()), 30) === :ok ||
                error("The synthetic run did not end")
            poll()
        end
    end
    mktempdir() do dir
        previous = HTMXObjects.ERROR_DIR[]
        HTMXObjects.ERROR_DIR[] = dir
        try
            @test occursin("Answer", answer(runs.plain, :ok))
            @test !occursin("<details", answer(runs.plain, :ok))
            @test occursin("aria-invalid", answer(runs.plain, :fail))
            @test !occursin("treebar-frozen", answer(runs.plain, :fail))
            failed = answer(runs.documented, :fail)
            @test occursin("aria-invalid", failed)
            @test occursin("treebar-frozen", failed)
            @test occursin("Documented run", failed)
        finally
            HTMXObjects.ERROR_DIR[] = previous
        end
    end
    end
end
