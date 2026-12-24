using TestItemRunner

# `replace_file`: the one public way to replace a file so that neither a reader
# nor a failed writer ever finds it missing or half-written.

@testitem "replace_file puts the complete new file in place and returns f's value" tags=[:unit, :files] begin
    let
    dir = mktempdir()
    path = joinpath(dir, "result.json")
    @test replace_file(path) do tmp
        @test basename(tmp) == "result.json"
        @test !ispath(tmp) && !ispath(path)
        write(tmp, "old")
        :value
    end === :value
    @test read(path, String) == "old"

    replace_file(path) do tmp
        write(tmp, "ne")
        # Half-written: a reader still finds the old file, and a scan of the
        # directory for its kind of file finds no other.
        @test read(path, String) == "old"
        @test filter(endswith(".json"), readdir(dir)) == ["result.json"]
        write(tmp, "new")
    end
    @test read(path, String) == "new"
    @test readdir(dir) == ["result.json"]

    # A relative path means the directory at the call, whatever `f` does.
    cd(dir) do
        replace_file("result.json") do tmp
            write(tmp, "relative")
            cd(tempdir())
        end
    end
    @test read(path, String) == "relative"
    @test readdir(dir) == ["result.json"]
    end # let (restores @testset hard scope)
end

@testitem "replace_file leaves the old file when it cannot finish" tags=[:unit, :files] begin
    let
    dir = mktempdir()
    path = joinpath(dir, "result.txt")
    write(path, "old")
    @test_throws ErrorException("stop") replace_file(path) do tmp
        write(tmp, "ne")
        error("stop")
    end
    # The writer ignored the path it was given.
    @test_throws ArgumentError replace_file(_ -> nothing, path)
    @test read(path, String) == "old"
    @test readdir(dir) == ["result.txt"]

    # The rename itself fails: `path` is a directory, which `mv(force=true)`
    # would delete with all it holds.
    taken = mkdir(joinpath(dir, "taken"))
    write(joinpath(taken, "kept.txt"), "kept")
    @test_throws Base.IOError replace_file(tmp -> write(tmp, "new"), taken)
    @test read(joinpath(taken, "kept.txt"), String) == "kept"
    @test sort(readdir(dir)) == ["result.txt", "taken"]

    @test_throws Base.IOError replace_file(tmp -> write(tmp, "new"), joinpath(dir, "missing", "result.txt"))
    @test !ispath(joinpath(dir, "missing"))
    end # let (restores @testset hard scope)
end

@testitem "replace_file keeps permission bits and symbolic links" tags=[:unit, :files] begin
    let
    if !Sys.iswindows() # no permission bits, and links need a privilege
        dir = mktempdir()
        path = joinpath(dir, "result.txt")
        bits(p) = filemode(p) & 0o777
        # A new file gets the bits any new file gets, not a temp file's 0o600.
        write(joinpath(dir, "plain.txt"), "")
        replace_file(tmp -> write(tmp, "old"), path)
        @test bits(path) == bits(joinpath(dir, "plain.txt"))

        for mode in (0o600, 0o640)
            chmod(path, mode)
            replace_file(path) do tmp
                # Nobody else can read the new content while it is written.
                @test bits(dirname(tmp)) == 0o700
                write(tmp, "new")
            end
            @test bits(path) == mode
        end

        elsewhere = mkdir(joinpath(dir, "elsewhere"))
        link = joinpath(elsewhere, "link.txt")
        symlink(joinpath("..", "result.txt"), link)
        replace_file(tmp -> write(tmp, "through the link"), link)
        @test islink(link)
        @test !islink(path) && read(path, String) == "through the link"
        @test readdir(elsewhere) == ["link.txt"]
    end
    end # let (restores @testset hard scope)
end

@testitem "a reader never finds the file missing or half-written while replace_file runs" setup=[LiveSnapshot] tags=[:unit, :files, :concurrency] begin
    let
    path = joinpath(mktempdir(), "result.txt")
    versions = [repeat(c, 200_000) for c in ("a", "b")]
    replace_file(tmp -> write(tmp, versions[1]), path)
    # A process of its own, so that reads interleave with every step of a write.
    writer = """
        using Treebars
        versions = [repeat(c, 200_000) for c in ("a", "b")]
        for i in 1:300
            replace_file(tmp -> write(tmp, versions[mod1(i, 2)]), ARGS[1])
        end
        """
    proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $writer $path`;
        stdout=stdout, stderr=stderr); wait=false)
    seen = Set{String}()
    while process_running(proc)
        push!(seen, read_live(path))
        # Julia notices the end of the process only when this task lets go. On
        # Windows the writer also needs gaps between the reads.
        Sys.iswindows() ? sleep(0.001) : yield()
    end
    @test success(proc)
    @test seen == Set(versions)
    end # let (restores @testset hard scope)
end

@testitem "replace_file waits for a reader that has the file open" tags=[:unit, :files] begin
    let
    # Only Windows refuses the rename meanwhile.
    path = joinpath(mktempdir(), "result.txt")
    write(path, "old")
    reader = open(path)
    closing = @async (sleep(0.4); close(reader))
    replace_file(tmp -> write(tmp, "new"), path)
    wait(closing)
    @test read(path, String) == "new"
    end # let (restores @testset hard scope)
end
