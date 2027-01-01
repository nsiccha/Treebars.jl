using PrecompileTools: @compile_workload

# What the first poll of a process renders, in the page's language and with an
# explicit `texts=`: compiling there waits for Julia's process-wide compile lock
# while another route compiles. Nodes and keywords go through
# `inferencebarrier`, so each entry point is reached by a runtime dispatch, as
# from an app that holds an untyped node: a call inferred here would be inlined,
# and the image would hold the entry point without its native code.
@compile_workload begin
    tree = Treebars._precompile_tree()
    # A node under a parent has another type than a root, and DynamicObjects'
    # statuses, which pollers show, are such nodes.
    status = initialize_progress!(initialize_progress!(:state; description=""); description="Work")
    update_progress!(initialize_progress!(status; description="Step", N=4), 1)
    de = Treebars.treebar_texts(:de)
    # The keywords of HTMXObjects' `jobs_board`. Its entries may have any type:
    # the board reads each into a `_BoardItem` before drawing it.
    entry(key, state, node, meta) = (; key, label="Job", state, elapsed_ms=1_000, node, meta)
    entries = [
        entry(1, :running, status, Pair{String,Any}["route" => "/job", "target" => h.code("job")]),
        entry(2, :queued, nothing, Pair{String,Any}["position" => 1]),
        entry("own", :done, status, (; route="/job")),
        entry("empty", :done, initialize_progress!(:state; description=""), ()),   # keeps no box
        (; key="bare", label="Job", state=:failed, elapsed_ms=1_000.0)]
    board = (; id="jobs", empty="No running jobs.", poll_url="/jobs", poll_interval="1s",
        expanded=false, linger_ms=1500)
    for node in (tree, status), texts in ((;), (; texts=de))
        node, kw = Base.inferencebarrier(node), Base.inferencebarrier(texts)
        node_to_html(htmx_render(node; kw...))
        node_to_html(htmx_render(node; max_finished=1, kw...))
        for phase_overview in (true, :collapsed)
            phase_overview = Base.inferencebarrier(phase_overview)
            node_to_html(htmx_render(node; phase_overview, kw...))
            htmx_ws_render(node; id="work", phase_overview, kw...)
        end
        node_to_html(htmx_render_children(node; kw...))
        htmx_ws_render(node; id="work", kw...)
        node_to_html(htmx_render_board(Base.inferencebarrier(entries); board..., kw...))
    end
    # A page that declares its own words, for one language or for several.
    for declared in (nothing, de, (_EN_TEXTS, de))
        _declared_texts(Base.inferencebarrier(declared), _EN_TEXTS)
    end
    # As an app calls them itself, with few keywords.
    htmx_ws_render(Base.inferencebarrier(status))
    node_to_html(htmx_render_board(Base.inferencebarrier(entries)))
    node_to_html(htmx_render_board(Base.inferencebarrier(entries); poll_url="/jobs"))
    htmx_ws_render_board(Base.inferencebarrier(entries); id="jobs")
    # `polling_fetchindex` resolves the texts itself; it has a label or none.
    # Work that is done by the first poll answers with its kept tree.
    for node in (tree, status), texts in (_EN_TEXTS, de), label in ("Job", nothing), chrome in (:auto, :quiet),
            phase_overview in (false, :collapsed)
        node = Base.inferencebarrier(node)
        kw = Base.inferencebarrier((; label, poll_url="/poll", poll_interval="1s", cancel_url="/stop",
            chrome, phase_overview, texts, pause=true))
        node_to_html(_polling_running(node; kw...))
        node_to_html(_polling_resolve("done", node; render_result=identity, kw...))
    end
    finalize_progress!(tree)
    node_to_html(htmx_render(Base.inferencebarrier(tree)))
end
