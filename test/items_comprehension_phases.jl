using TestItemRunner

@testitem "eager comprehension phases enumerate per element and preserve values" tags=[:unit, :macro] begin
    using Treebars: @progress
    let
        root = initialize_progress!(:state)
        events = Tuple{Symbol,Int}[]
        plans = Any[]
        label(i) = (push!(events, (:label, i)); i)
        choose(i) = (push!(events, (:choose, i)); isodd(i))
        result = @progress root [begin
            @progress "load"
            push!(events, (:body, i))
            counter = only(root.children)
            wrapper = only(counter.children)
            phases = collect(wrapper.children)
            push!(plans, phases)
            @test __progress__ === phases[1]
            @test wrapper.impl.description == ""
            @test map(p -> p.impl.description, phases) ==
                ["load", "fit $i", isodd(i) ? "odd $i" : "even $i"]
            @test is_running(phases[1])
            @test all(is_pending, phases[2:3])
            @progress "fit $(label(i))"
            @test __progress__ === phases[2]
            @progress choose(i) ? "odd $i" : "even $i"
            @test __progress__ === phases[3]
            10i
        end for i in 1:3]
        @test result == [10, 20, 30]
        @test events == [(kind, i) for i in 1:3 for kind in (:label, :choose, :body)]
        @test all(phases -> all(is_finished, phases), plans)
        @test isempty(only(root.children).children)
        @test is_finished(only(root.children))
        finalize_progress!(root)
    end
end

@testitem "failed comprehension phases stay visible and skip unentered phases" tags=[:unit, :macro] begin
    using Treebars: @progress
    let
        root = initialize_progress!(:state)
        entered = Int[]
        plans = Any[]
        @test_throws ErrorException @progress root [begin
            @progress "load"
            push!(entered, i)
            push!(plans, collect(only(only(root.children).children).children))
            @progress "fit $i"
            i == 2 && error("comprehension failed")
            @progress "publish"
            i
        end for i in 1:3]
        @test entered == [1, 2]
        @test all(is_finished, plans[1])
        @test is_finished(plans[2][1])
        @test is_failed(plans[2][2])
        @test is_skipped(plans[2][3])
        counter = only(root.children)
        wrapper = only(counter.children)
        @test is_failed(counter)
        @test is_failed(wrapper)
        @test only(wrapper.children) === plans[2][2]
        @test occursin("fit 2", render_text(root))
        finalize_progress!(root)
        @test is_failed(wrapper)
    end
end

@testitem "comprehension phases keep disabled progress and scalar bodies working" tags=[:unit, :macro] begin
    using Treebars: @progress
    let
        seen = Any[]
        labels = Int[]
        label(i) = (push!(labels, i); i)
        result = @progress nothing [begin
            @progress "element $(label(i))"
            push!(seen, __progress__)
            i + 1
        end for i in 1:3]
        @test result == [2, 3, 4]
        @test labels == [1, 2, 3]
        @test seen == [nothing, nothing, nothing]
        root = initialize_progress!(:state)
        @test (@progress root [i for i in 1:3]) == [1, 2, 3]
        @test (@progress root [7 for i in 1:3]) == [7, 7, 7]
        @test (@progress root ["value" for i in 1:2]) == ["value", "value"]
        @test isempty(@progress root [begin @progress "empty $i"; i end for i in 1:0])
        @test all(p -> isempty(p.children) && is_finished(p), root.children)
        finalize_progress!(root)
    end
end

@testitem "stray phase markers diagnose consistently outside supported element blocks" tags=[:unit, :macro] begin
    using Treebars: @progress
    # Design decision Treebars:burn/08edd2t: supported eager element blocks
    # gain phases; plain, interpolated and conditional markers elsewhere error.
    for label in ("plain", :("interpolated $i"), :(flag ? "one" : "two"))
        marker = Expr(:macrocall, Symbol("@progress"), LineNumberNode(1), label)
        for body in (:(if flag; $marker; end),
                     :([begin $marker; i end for i in 1:2]),
                     :((begin $marker; i end for i in 1:2)))
            for head in (Symbol("@progress"), GlobalRef(Treebars, Symbol("@progress_scope")))
                ex = Expr(:macrocall, head, LineNumberNode(1), :root, Expr(:block, body))
                err = try
                    macroexpand(@__MODULE__, ex)
                    nothing
                catch e
                    e
                end
                @test err !== nothing
                @test occursin("phase marker must be a direct statement", sprint(showerror, err))
            end
        end
    end
    # An explicit block remains a supported phase boundary in a nested branch.
    let
        root = initialize_progress!(:state)
        @progress root begin
            if true
                @progress begin
                    @progress "inner $(2)"
                    @test is_running(__progress__)
                end
            end
        end
        @test only(root.children).impl.description == "inner 2"
        @test is_finished(only(root.children))
        finalize_progress!(root)
    end
end
