# Bounded adapter acceptance: run the real entry points against tiny test items.
# Usage: julia --startup-file=no --project=test test/selection_contract.jl
using Test

@testset "Treebars selection adapter" begin
    mktempdir() do root
        mkpath(joinpath(root, "test"))
        write(joinpath(root, "Project.toml"), "name = \"SelectionFixture\"\n")
        for file in ("runtests.jl", "select.jl")
            cp(joinpath(@__DIR__, file), joinpath(root, "test", file))
        end
        write(joinpath(root, "test", "first.jl"), """
        using TestItemRunner
        @testitem "shared name" tags=[:fast] default_imports=false begin
            using Test
            println("BODY:first")
            @test true
        end
        @testitem "other name" tags=[:slow] default_imports=false begin
            using Test
            println("BODY:other")
            @test true
        end
        """)
        write(joinpath(root, "test", "second.jl"), """
        using TestItemRunner
        @testitem "shared name" tags=[:slow] default_imports=false begin
            using Test
            println("BODY:second")
            @test true
        end
        """)
        project = dirname(Base.active_project())
        load_path = join(("@", "@stdlib"), Sys.iswindows() ? ';' : ':')
        function invoke(args...; entry="select.jl")
            output = IOBuffer()
            cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project $(joinpath(root, "test", entry)) $args`
            result = run(pipeline(ignorestatus(addenv(cmd, "JULIA_LOAD_PATH" => load_path)),
                stdout=output, stderr=output))
            result.exitcode, String(take!(output))
        end
        bodies(text) = Set(m.captures[1] for m in eachmatch(r"BODY:(\w+)", text))
        first_key = "test/first.jl::shared name"
        other_key = "test/first.jl::other name"
        second_key = "test/second.jl::shared name"
        function succeeds(args...; expected, entry="select.jl")
            code, output = invoke(args...; entry)
            @test code == 0
            @test bodies(output) == Set(expected)
            output
        end
        succeeds(; expected=["first", "other", "second"], entry="runtests.jl")
        succeeds("--htmxo-test=$first_key"; expected=["first"])
        output = succeeds("--htmxo-test=$first_key", "--htmxo-test=$second_key",
            "--htmxo-test=$first_key"; expected=["first", "second"])
        @test count("BODY:first", output) == 1
        succeeds("--name=shared name"; expected=["first", "second"])
        succeeds("--file=test/first.jl", "--tag=slow"; expected=["other"])
        succeeds("--htmxo-test=$first_key", "--htmxo-test=$second_key", "--tag=slow";
            expected=["second"])
        succeeds("--htmxo-test", "test\\first.jl::shared name"; expected=["first"])
        for args in (("--list",), ("--list", "--name=shared name"))
            code, output = invoke(args...)
            @test code == 0
            @test isempty(bodies(output))
            expected = length(args) == 1 ? [first_key, other_key, second_key] : [first_key, second_key]
            @test filter(line -> startswith(line, "test/"), split(output, '\n')) == sort(expected)
        end
        for args in (("--htmxo-test=test/missing.jl::missing",),
                     ("--htmxo-test=$first_key", "--htmxo-test=test/missing.jl::missing"),
                     ("--htmxo-test=",), ("--htmxo-test=malformed",),
                     ("--name=missing",), ("--tag=missing",), ("--file=test/missing.jl",),
                     ("--htmxo-test=$first_key", "--tag=slow"),
                     ("--list", "--file=test/second.jl", "--tag=fast"))
            code, output = invoke(args...)
            @test code != 0
            @test occursin(r"(?i)unknown|missing|nonempty|zero tests", output)
        end
        # A test-body failure still prints its diagnostics and exits nonzero.
        write(joinpath(root, "test", "failure.jl"), """
        using TestItemRunner
        @testitem "intentional failure" default_imports=false begin
            using Test
            println("FAILURE_SENTINEL")
            @test false
        end
        """)
        code, output = invoke("--htmxo-test=test/failure.jl::intentional failure")
        @test code != 0
        @test occursin("FAILURE_SENTINEL", output)
        @test occursin("Test Failed", output)
    end
end
