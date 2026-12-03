using TestItemRunner

@testitem "Threaded progress keeps sized counters" tags=[:unit, :macro] begin
    let
        root = initialize_progress!(:state)
        total = Threads.Atomic{Int}(0)
        @progress root "dynamic" Threads.@threads :dynamic for x in 1:6
            x == 3 && continue
            Threads.atomic_add!(total, x)
        end
        node = only(root.children)
        @test total[] == 18
        @test node.impl.N == 6
        @test node.impl.i == 6
        @test is_finished(node)

        empty_root = initialize_progress!(:state)
        @progress empty_root "static" Threads.@threads :static for x in 1:0
            error("empty input must not run")
        end
        empty_node = only(empty_root.children)
        @test empty_node.impl.N == 0
        @test empty_node.impl.i == 0
        @test is_finished(empty_node)
    end
end

@testitem "Greedy progress accepts unsized iterators" tags=[:unit, :macro] begin
    let
    @static if VERSION >= v"1.11"
        function consume(parent, make_input)
            total = Threads.Atomic{Int}(0)
            @progress parent "greedy" Threads.@threads :greedy for x in make_input()
                x == 3 && continue
                Threads.atomic_add!(total, x)
            end
            total[]
        end

        for parent in (nothing, initialize_progress!(:state))
            evaluations = Ref(0)
            visits = Ref(0)
            make_input() = begin
                evaluations[] += 1
                Iterators.filter(1:6) do x
                    visits[] += 1
                    isodd(x)
                end
            end
            @test consume(parent, make_input) == 6
            @test evaluations[] == 1
            @test visits[] == 6 # no extra traversal to discover a total
            if parent !== nothing
                node = only(parent.children)
                @test node.impl.N === nothing
                @test node.impl.i == 3 # continue still advances
                @test is_finished(node)
            end
        end

        for xs in (Int[], [2, 4, 6])
            root = initialize_progress!(:state)
            stream = Channel{Int}(length(xs)) do ch
                foreach(x -> put!(ch, x), xs)
            end
            @test consume(root, () -> stream) == sum(xs)
            node = only(root.children)
            @test node.impl.N === nothing
            @test node.impl.i == length(xs)
            @test is_finished(node)
        end

        # A shape-bearing input remains determinate with the same scheduler.
        root = initialize_progress!(:state)
        @test consume(root, () -> reshape(1:6, 2, 3)) == 18
        node = only(root.children)
        @test node.impl.N == 6
        @test node.impl.i == 6
        @test is_finished(node)

        # Automatic instrumentation inside a block uses the same lowering.
        nested_root = initialize_progress!(:state)
        total = Threads.Atomic{Int}(0)
        @progress nested_root begin
            Threads.@threads :greedy for x in Iterators.filter(isodd, 1:6)
                Threads.atomic_add!(total, x)
            end
        end
        @test total[] == 9
        nested = only(nested_root.children)
        @test nested.impl.N === nothing
        @test nested.impl.i == 3
        @test is_finished(nested)

        failed_root = initialize_progress!(:state)
        @test_throws CompositeException @progress failed_root "failure" Threads.@threads :greedy for x in Iterators.filter(isodd, 1:1)
            error("worker failed")
        end
        failed = only(failed_root.children)
        @test is_failed(failed)
        @test !is_running(failed)
        @test failed.impl.i == 1
    else
        @test_skip VERSION >= v"1.11" # Julia introduced :greedy in 1.11.
    end
    end
end
