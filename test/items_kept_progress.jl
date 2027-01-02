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
    using Treebars, DynamicObjects, HTMXObjects, HTTP, Logging
    export KeptProgressRuns, CountedRun, ended, with_error_dir
    @dynamicstruct struct KeptProgressRuns
        __status__ = initialize_progress!(:state; description="")
        plain(key) = key === :fail ? error("Synthetic failure") : "Answer"
        "Documented run"
        documented(key) = key === :fail ? error("Synthetic failure") :
            key === :refused ? throw(ArgumentError("Synthetic refusal")) : "Answer"
    end

    # An indexed property that counts how often its progress tree is looked up.
    struct CountedRun
        ip::Any
        lookups::Base.RefValue{Int}
    end
    CountedRun(ip) = CountedRun(ip, Ref(0))
    DynamicObjects.fetchindex(f, run::CountedRun, keys...; kw...) = fetchindex(f, run.ip, keys...; kw...)
    DynamicObjects.getstatus(run::CountedRun, keys...; kw...) =
        (run.lookups[] += 1; getstatus(run.ip, keys...; kw...))

    # The first answer that ends the polling.
    function ended(args...; kw...)
        answer = ""
        poll() = repr(MIME"text/html"(), polling_fetchindex(args...; poll_url="/poll", kw...))
        with_logger(NullLogger()) do   # `safely` logs the synthetic failure
            over = timedwait(30) do
                answer = poll()
                !occursin("hx-trigger", answer)
            end
            over === :ok || error("The synthetic run did not end")
        end
        answer
    end

    # `safely` writes its log files to a directory of this test.
    with_error_dir(f) = mktempdir() do dir
        previous = HTMXObjects.ERROR_DIR[]
        HTMXObjects.ERROR_DIR[] = dir
        try
            f(dir)
        finally
            HTMXObjects.ERROR_DIR[] = previous
        end
    end
end

@testitem "polling_fetchindex answers a run without a displayed step without a Progress box" setup=[KeptProgressFixtures, TreebarsTestImports] tags=[:unit, :polling] begin
    let
    runs = KeptProgressRuns()
    with_error_dir() do _
        done = ended(runs.plain, :ok)
        @test occursin("Answer", done)
        @test !occursin("<details", done)
        failed = ended(runs.plain, :fail)
        @test occursin("aria-invalid", failed)
        @test !occursin("treebar-frozen", failed)
        failed = ended(runs.documented, :fail)
        @test occursin("aria-invalid", failed)
        @test occursin("treebar-frozen", failed)
        @test occursin("Documented run", failed)
    end
    end
end

# An app shows a correction message alone for input it rejects, and the tree
# for a crash of the same operation (snag use-polling-fetc-80eb1fb5).
@testitem "show_failed_progress leaves the tree out for some errors of one operation" setup=[KeptProgressFixtures, TreebarsTestImports] tags=[:unit, :polling] begin
    let
    run = CountedRun(KeptProgressRuns().documented)
    handled, asked = Any[], Any[]
    refused = Ref(false)
    context = (; refused, __on_error__=(err, uid, path) -> begin
        push!(handled, (; err, logged=isfile(path)))
        refused[] = unwrap_error(err) isa ArgumentError
    end)
    # Reuses what the error hook noted, so it has to run after the hook.
    show_failed_progress = (err, ctx) -> (push!(asked, (; err, ctx)); !ctx.refused[])
    answer(key; kw...) = ended(identity, run, key; error_obj=context, show_failed_progress, kw...)
    terminal(html) = startswith(html, "<div class=\"treebar-terminal\"><div class=\"treebar-terminal-content\"><article")

    with_error_dir() do dir
        refusal = answer(:refused)
        @test terminal(refusal)
        @test occursin("aria-invalid", refusal)
        @test !occursin("treebar-frozen", refusal) && !occursin("Documented run", refusal)
        @test run.lookups[] == 0
        @test only(asked).err === only(handled).err
        @test unwrap_error(only(asked).err) == ArgumentError("Synthetic refusal")
        @test only(asked).ctx === context
        @test only(handled).logged && length(readdir(dir)) == 1

        crash = answer(:fail)
        @test terminal(crash)
        @test occursin("aria-invalid", crash)
        @test occursin("<details class=\"treebar-frozen\" open", crash)
        @test occursin("Documented run", crash)
        @test run.lookups[] == 1
        @test length(asked) == length(handled) == length(readdir(dir)) == 2
        @test asked[2].err === handled[2].err
        @test unwrap_error(asked[2].err) == ErrorException("Synthetic failure")

        # An error of the renderer is asked about too.
        unrendered = ended(_ -> throw(ArgumentError("Synthetic refusal")), run, :ok;
            error_obj=context, show_failed_progress)
        @test terminal(unrendered) && !occursin("treebar-frozen", unrendered)
        @test length(asked) == 3 && run.lookups[] == 1

        # Without the callback, both errors show the tree.
        for key in (:refused, :fail)
            @test occursin("<details class=\"treebar-frozen\" open", ended(identity, run, key))
        end
    end

    # Nothing to decide: a success keeps its collapsed tree, and a failure that
    # propagates reaches the caller.
    empty!(asked)
    done = answer(:ok)
    @test occursin("Answer", done) && occursin("<details class=\"treebar-frozen\"><summary>", done)
    for kw in ((; keep_progress=false), (; sync=true)), key in (:refused, :fail)
        err = try
            answer(key; kw...)
        catch err
            err
        end
        @test unwrap_error(err) isa (key === :refused ? ArgumentError : ErrorException)
    end
    @test isempty(asked)
    end
end
