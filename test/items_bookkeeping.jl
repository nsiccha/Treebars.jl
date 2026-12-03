@testitem "initial retry clock failure leaves a failed node" tags=[:unit, :retry] begin
    using Treebars
    original = ErrorException("clock failed")
    for (clock, expected) in ((() -> throw(original), original), (() -> NaN, ArgumentError))
        root = initialize_progress!(:state)
        acquisitions = Ref(0)
        bodies = Ref(0)
        caught = try
            with_busy_retry(root, () -> (acquisitions[] += 1; ResourceAcquired(:ok));
                            policy=BusyRetryPolicy(max_retries=0), clock) do _
                bodies[] += 1
            end
            nothing
        catch err
            err
        end
        @test expected isa Exception ? caught === expected : caught isa expected
        @test acquisitions[] == 0
        @test bodies[] == 0
        @test is_failed(only(root.children))
        @test !is_running(only(root.children))
    end
end

@testitem "concurrent first annotation updates attach one child" tags=[:unit, :bookkeeping] begin
    using Treebars
    # Yield during the first insertion to exercise competing tasks even on -t1.
    struct YieldingLabel
        value::Int
    end
    Base.show(io::IO, value::YieldingLabel) = (yield(); print(io, value.value))
    root = initialize_progress!(:state)
    @sync for i in 1:8
        @async update_progress!(root, nothing; step=YieldingLabel(i))
    end
    @test length(root.children) == 1
    @test length(root.meta.labels) == 1
    @test root.meta.labels[:step] === only(root.children)
    update_progress!(root, nothing; step=9, other=10)
    @test length(root.children) == 2
    @test occursin("step: — 9", render_text(root))
    @test occursin("other: — 10", render_text(root))
end
