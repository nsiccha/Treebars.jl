# Run the real entry points against tiny test items. SelectiveTests tests the
# selection itself; this checks what Treebars adds: both files start it, keys are
# relative to the package root, and `--htmxo-test` is the flag for exact keys.
# Usage: julia --startup-file=no --project=test test/selection_contract.jl
using Test

@testset "Treebars test entry points" begin
    mktempdir() do root
        mkpath(joinpath(root, "test"))
        write(joinpath(root, "Project.toml"), "name = \"SelectionFixture\"\n")
        for file in ("runtests.jl", "select.jl")
            cp(joinpath(@__DIR__, file), joinpath(root, "test", file))
        end
        write(joinpath(root, "test", "items.jl"), """
        using TestItemRunner
        @testitem "passing" default_imports=false begin
            using Test
            println("BODY:passing")
            @test true
        end
        @testitem "failing" default_imports=false begin
            using Test
            println("BODY:failing")
            @test false
        end
        """)
        project = dirname(Base.active_project())
        load_path = join(("@", "@stdlib"), Sys.iswindows() ? ';' : ':')
        function invoke(entry, args...)
            output = IOBuffer()
            cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project $(joinpath(root, "test", entry)) $args`
            result = run(pipeline(ignorestatus(addenv(cmd, "JULIA_LOAD_PATH" => load_path)),
                stdout=output, stderr=output))
            result.exitcode, String(take!(output))
        end
        bodies(text) = Set(m.captures[1] for m in eachmatch(r"BODY:(\w+)", text))

        # Without arguments everything runs, and a failing item fails the run.
        code, output = invoke("runtests.jl")
        @test code != 0
        @test bodies(output) == Set(["passing", "failing"])
        @test occursin("Test Failed", output)

        code, output = invoke("select.jl", "--htmxo-test=test/items.jl::passing")
        @test code == 0
        @test bodies(output) == Set(["passing"])

        code, output = invoke("select.jl", "--list")
        @test code == 0
        @test isempty(bodies(output))
        @test filter(contains("::"), split(output, '\n')) ==
            ["test/items.jl::failing", "test/items.jl::passing"]

        code, output = invoke("select.jl", "--htmxo-test=test/items.jl::missing")
        @test code != 0
        @test isempty(bodies(output))
    end
end
