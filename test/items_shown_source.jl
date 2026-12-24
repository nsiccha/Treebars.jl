# Source text Treebars shows (labels of `@phases` and of plain loops, expansion
# errors and warnings) must not carry the `#= file:line =#` that Julia prints
# for the location inside every macro call.

@testitem "labels made from source leave out a macro call's file and line" tags=[:unit, :macro] begin
    labels(node) = [c.impl.description for c in node.children]
    a = [1, 2, 3]

    root = initialize_progress!(:state; description="Root")
    result = @phases root begin
        x = @view a[1:2]
        @assert length(x) == 2
        y = sum(@view(x[1:1]))
    end
    finalize_progress!(root)
    @test result == 1
    @test labels(only(root.children)) ==
        ["x = @view(a[1:2])", "@assert length(x) == 2", "y = sum(@view(x[1:1]))"]

    # The reported case: with the location, a threaded loop's 60 characters
    # were the file path alone.
    threaded = Meta.parseall("Threads.@threads for i in 1:n\n f(i)\nend";
        filename="/a/long/path/to/some/project/src/fit_every_group.jl").args[end]
    @test Treebars._short_label(threaded) == "Threads.@threads for i = 1:n f(i) end"
    @test Treebars._auto_for_label(:i, :(@view a[1:2])) == "for i in @view a[1:2]"

    # Printing works on a copy: the code that runs keeps its locations.
    @test threaded.args[2] isa LineNumberNode
end

@testitem "expansion messages leave out a macro call's file and line" tags=[:unit, :macro] begin
    expansion_error(ex) = try
        macroexpand(@__MODULE__, ex); ""
    catch e
        sprint(showerror, e)
    end
    refused = expansion_error(:(@progress p begin
        @progress f(@view a[1:2])
    end))
    @test occursin("@progress f(@view(a[1:2])) does nothing", refused)
    @test !occursin("#=", refused)

    stray = expansion_error(:(@progress "n = $(@something n 1)"))
    @test occursin("STANDALONE", stray)
    @test !occursin("#=", stray)

    # The warning about a marker the parser took for a docstring.
    logs, _ = Test.collect_test_logs() do
        macroexpand(@__MODULE__, :(@progress p begin
            "n = $(@something n 1)"
            x = 1
        end))
    end
    warning = only(logs).message
    @test occursin("DOCSTRING", warning)
    @test !occursin("#=", warning)
end

@testitem "the demo app listens on this machine only unless told otherwise" tags=[:unit] begin
    # The start file itself, against a stand-in for the app package that records
    # what it is asked to serve.
    served = []
    app = Module()
    Core.eval(app, :(const ARGS = String[]))
    Core.eval(app, :(module TreebarsWeb
        terminate() = nothing
        serve(; options...) = push!($served, options)
    end))
    main = joinpath(pkgdir(Treebars), "web", "app", "main.jl")
    start() = Base.include(ex -> Meta.isexpr(ex, :using) ? nothing : ex, app, main)
    withenv(start, "TREEBARS_WEB_HOST" => nothing)
    withenv(start, "TREEBARS_WEB_HOST" => "0.0.0.0")
    @test [options[:host] for options in served] == ["127.0.0.1", "0.0.0.0"]
end
