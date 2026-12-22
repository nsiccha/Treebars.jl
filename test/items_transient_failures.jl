using TestItemRunner

@testitem "failed transient scopes retain failures and clean pending children" tags=[:unit, :lifecycle] begin
    using Treebars
    for prepared in (false, true)
        root = initialize_progress!(:state; description="root")
        failure = ErrorException("expected failure")
        entered = Ref{Any}()
        pending = Ref{Any}()
        body = function (node)
            entered[] = node
            pending[] = prepare_progress!(node; description="not entered")
            throw(failure)
        end
        caught = try
            if prepared
                with_prepared_phases(root, ["failed step", "unused"]; transient=true) do phases
                    with_prepared_progress(body, phases[1])
                end
            else
                with_progress(body, root; description="failed step", transient=true)
            end
            nothing
        catch e
            e
        end
        @test caught === failure
        @test only(root.children) === entered[]
        @test is_failed(entered[])
        @test is_skipped(pending[])
        @test occursin("✗ failed step", render_text(root))
        finalize_progress!(entered[])
        finalize_progress!(root)
        @test only(root.children) === entered[]
        @test is_failed(entered[])
    end
end

@testitem "failed transient macro and map nodes remain reachable" tags=[:unit, :lifecycle, :macro] begin
    using Treebars
    let
        root = initialize_progress!(:state; description="root")
        @test_throws ErrorException @progress root for i in 1:1
            @progress "failed phase"
            error("expected failure")
        end
        @test occursin("✗ failed phase", render_text(root))
        counter = only(root.children)
        wrapper = only(counter.children)
        @test is_failed(counter)
        @test is_failed(wrapper)
        @test is_failed(only(wrapper.children))
        finalize_progress!(root)
        @test occursin("✗ failed phase", render_text(root))

        mapped = initialize_progress!(:state; description="map root")
        @test_throws ErrorException progress_map(mapped, [1]; transient=true) do child, _
            error("expected failure")
        end
        @test is_failed(only(mapped.children))
        @test is_failed(only(only(mapped.children).children))
        finalize_progress!(mapped)
        @test length(mapped.children) == 1
    end
end

@testitem "successful skipped and reused transient scopes still detach" tags=[:unit, :lifecycle] begin
    using Treebars
    root = initialize_progress!(:state; description="root")
    @test with_progress(_ -> 42, root; transient=true) == 42
    @test isempty(root.children)
    with_prepared_phases(root, ["finished", "reused", "skipped"]; transient=true) do phases
        with_prepared_progress(_ -> 42, phases[1])
        reuse_progress!(phases[2])
    end
    @test isempty(root.children)
    @test with_progress(_ -> 42, nothing; transient=true) == 42
    @test_throws ErrorException with_progress(nothing; transient=true) do node
        error("expected failure")
    end
    finalize_progress!(root)
end

@testitem "the first end of a node is its end" tags=[:unit, :lifecycle] begin
    using Treebars, Dates
    root = initialize_progress!(:state; description="root")
    times(node) = (node.impl.started_at, node.impl.finalized_at)
    # Ended an hour ago, so a moved time cannot pass for the old one.
    function ended(end!)
        node = initialize_progress!(root; description="node")
        node.impl.started_at -= Hour(2)
        end!(node)
        node.impl.finalized_at -= Hour(1)
        node
    end
    finished, failed, reused = ended.((finalize_progress!, fail_progress!, reuse_progress!))
    for (node, state) in ((finished, is_finished), (failed, is_failed), (reused, is_reused))
        was = times(node)
        finalize_progress!(node)
        @test times(node) == was
        @test state(node)
    end
    # A later error is still shown, on the times of the work it ended.
    was = times(finished)
    fail_progress!(finished)
    @test is_failed(finished) && times(finished) == was

    skipped = prepare_progress!(root; description="skipped")
    skip_progress!(skipped)
    finalize_progress!(skipped)
    @test is_skipped(skipped)
    fail_progress!(skipped)
    @test is_failed(skipped) && duration(skipped) == Millisecond(0)
end

@testitem "a failed node leaves no child pending" tags=[:unit, :lifecycle] begin
    using Treebars
    # The caller only fails its node, as DynamicObjects does for a computation;
    # the phases were enumerated, and the error came before the first of them.
    node = initialize_progress!(:state; description="Fit")
    err = try
        @progress node begin
            error("data missing")
            @progress "Compile"
            nothing
            @progress "Sample"
            nothing
        end
    catch e
        e
    end
    fail_progress!(node, err)
    @test is_failed(node)
    @test !occursin("·", render_text(node))
    phases = filter(c -> c.impl.description in ("Compile", "Sample"), collect(node.children))
    @test length(phases) == 2 && all(is_skipped, phases)
end
