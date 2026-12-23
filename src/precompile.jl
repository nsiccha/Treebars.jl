using PrecompileTools: @compile_workload

# Small, in-memory workloads only: no terminal, timers, files, network or
# process-global BACKEND changes. The HTML extension reuses the same tree.
function _precompile_tree()
    node = initialize_progress!(:state; description="Work")
    @progress node "Items" for i in 1:2
        @progress "Load"
        update_progress!(__progress__, "loading")
        @progress "Compute"
    end
    counter = initialize_progress!(node; description="Counter", N=4)
    update_progress!(counter, 1)
    update_progress!(node; result=2)
    prepare_progress!(node; description="Pending")
    skip_progress!(prepare_progress!(node; description="Skipped"))
    reuse_progress!(prepare_progress!(node; description="Reused"))
    failed = initialize_progress!(node; description="Failed")
    fail_progress!(failed)
    # A plan nested in a phase of another one, by name and by label.
    with_prepared_phases(node, (; outer="Outer")) do phases
        with_prepared_progress(phases.outer) do outer
            with_prepared_phases(_ -> nothing, outer, ("Inner",))
        end
    end
    node
end

# Treebars' own threads (src/writer_threads.jl) run code compiled before they
# start: compiling on them can wait for a busy thread 1.
precompile(_writer_main, (typeof(_SNAPSHOT_WRITER),))
precompile(_writer_main, (typeof(_MIRROR_SENDER),))

@compile_workload begin
    node = _precompile_tree()
    render_text(node)
    render_text(node; phase_overview=true)
    finalize_progress!(node)
    render_text(node)
    sprint(show, MIME"text/plain"(), node)
    with_progress(_ -> nothing, nothing)
    # Each kind of value a note takes.
    for position in (2, "2", ByteSize(2048))
        _note_text(treebar_note(:queued_position; position), _EN_TEXTS)
    end
end
