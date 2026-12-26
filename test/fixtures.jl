using TestItemRunner

# The Python text writer and the JS HTML renderer each have to agree with
# Julia on the same clock-independent tree and duration band boundaries.
@testsnippet RenderFixtures begin
    # (description, N, i, message, started ms, ended ms, failed, reused, children).
    base = DateTime(2026, 12, 9)
    function build(parent, s)
        desc, N, i, msg, start, stop, failed, reused, children = s
        node = isnothing(parent) ? initialize_progress!(:state; description=desc, N) :
            initialize_progress!(parent; description=desc, N)
        sp = node.impl
        sp.i = i
        sp.message = msg
        sp.started_at = isnothing(start) ? nothing : base + Millisecond(start)
        sp.finalized_at = isnothing(stop) ? nothing : base + Millisecond(stop)
        sp.failed = failed
        sp.reused = reused
        foreach(c -> build(node, c), children)
        node
    end
    # Every lifecycle state but running (no clock), counters, messages, a bare
    # wrapper whose children move up a level, nesting, and every pill.
    SPEC = ["Fit", nothing, 0, "", 0, 3_725_000, false, false, [
        ["Check density", nothing, 0, "agreement passed", 0, 1_480, false, false, []],
        ["Compile", nothing, 0, "", nothing, 2_000, false, true, []],
        ["Warm-up", 4, 4, "", 1_500, 62_250, false, false, [
            ["window", 100, 100, "", 1_500, 1_599, false, false, []],
            ["", nothing, 0, "", 1_600, 62_000, false, false, [
                ["hoisted", nothing, 0, "from a bare wrapper", 1_600, 1_600, false, false, []],
            ]],
        ]],
        ["Sample", 400, 37, "seed <52> & \"more\"", 62_300, 3_700_000, true, false, [
            ["chains", 4, 2, "", 62_300, 90_061_000, true, false, []],
        ]],
        ["Cached draws", nothing, 0, "", 3_700_000, 3_700_010, false, true, []],
        ["Write", nothing, 0, "", nothing, 3_725_000, false, false, []],
        ["Plot", nothing, 0, "", nothing, nothing, false, false, []],
        ["Report", 3, 0, "", nothing, nothing, false, false, []],
    ]]
    durations = vcat(0:250, 9_900:10_100, 59_900:61_100, [3_599_999, 3_600_000, 3_660_000,
        86_399_999, 86_400_000, 90_000_000, 604_800_000, 1_209_600_000, 1_300_000_000,
        -5, -500, -60_000])  # negative: a clock stepped back
end

# Read a snapshot file its writer may be replacing. On Windows the open is
# refused in the instant of the rename, the counterpart of the refused rename
# that `_replace_file` tries again. Any other error is a real one.
@testsnippet LiveSnapshot begin
    function read_live(path)
        tries = Sys.iswindows() ? 5 : 1
        for attempt in 1:tries
            try
                return read(path, String)
            catch err
                refused = err isa SystemError && err.errnum == Libc.EACCES
                refused && attempt < tries || rethrow()
                sleep(0.02)
            end
        end
    end
end

# In the single-threaded child, the go file marks entry into a non-yielding
# step. Keep compilation and startup out of the deadlines for live updates.
@testsnippet BusyStep begin
    function wait_for_step(proc, go)
        timedwait(() -> isfile(go) || !process_running(proc), 300; pollint=0.05)
        isfile(go) || error("Child did not enter the long step")
    end

    # Needs the LiveSnapshot setup too.
    function check_live_snapshot(proc, go, path; first_by, next_by)
        stamp(text) = parse(Int, match(r"\(unix (\d+)\)", text)[1])
        wait_for_step(proc, go)
        start = time()
        seen = read_live(path)
        while !occursin("▶ long step", seen) && time() - start < first_by
            sleep(0.05)
            seen = read_live(path)
        end
        @test occursin("▶ long step", seen)
        @test startswith(seen, "treebars snapshot · live")
        later = seen
        while stamp(later) <= stamp(seen) && time() - start < next_by
            sleep(0.1)
            later = read_live(path)
        end
        @test stamp(later) > stamp(seen)
        @test startswith(later, "treebars snapshot · live")
        @test occursin("▶ long step", later)
        @test process_running(proc)
    end
end

# Run each browser item in a fresh profile. Its driver publishes the result
# in the DOM after advancing the page's virtual clock.
@testmodule BrowserFixtures begin
    using Treebars: htmx_treebar_styles, htmx_treebar_script
    using HTMXObjects: h, Raw, vendor_head, copy_vendorfiles
    export browser_tests_enabled, browser_dom, treebar_dom, browser_values, EXPECTED_HTMX_VERSION

    # Check the browser actually loaded the release these interaction tests exercise.
    const EXPECTED_HTMX_VERSION = "2.0.8"

    browser_tests_enabled() = get(ENV, "TREEBARS_BROWSER_TESTS", "") == "1"

    function browser_dom(page; budget_ms, with_htmx=false)
        chrome = something(Sys.which("google-chrome"), Sys.which("chromium"), "")
        isempty(chrome) && error("TREEBARS_BROWSER_TESTS=1 requires google-chrome or chromium")
        mktempdir() do dir
            with_htmx && copy_vendorfiles(joinpath(dir, "vendor"); packages=(:htmx,), runtime=false)
            file = joinpath(dir, "test.html")
            write(file, page)
            profile = joinpath(dir, "profile")
            cmd = `$chrome --headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage --virtual-time-budget=$budget_ms --dump-dom --user-data-dir=$profile file://$file`
            read(pipeline(cmd; stderr=devnull), String)
        end
    end

    function treebar_dom(driver, nodes...; budget_ms, with_htmx=false, head=())
        scripts = with_htmx ? vendor_head() : ()
        page = h.html(
            h.head(h.meta(charset="utf-8"), head..., scripts..., htmx_treebar_styles(), htmx_treebar_script()),
            h.body(nodes..., h.script(Raw(driver))))
        browser_dom("<!DOCTYPE html>" * repr(MIME"text/html"(), page); budget_ms, with_htmx)
    end

    function browser_values(dom)
        result = match(r"<pre id=\"result\">([^<]*)</pre>", dom)
        isnothing(result) && error("Browser driver did not publish its result")
        Dict(split(kv, '='; limit=2) for kv in split(result[1], ';') if occursin('=', kv))
    end
end
