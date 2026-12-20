using TestItemRunner

# `window.treebarRender` (in `htmx_treebar_script`) draws a progress tree on a
# page with no Julia at run time, from a plain snapshot a Web Worker posts.
# These items keep it in lockstep with the server's renderer: one set of trees,
# written by `htmx_ws_render` and by the script from `Treebars._client_snapshot`,
# must give the same bytes.

@testsnippet ClientRender begin
    using HTMXObjects: h, Raw
    import JSON
    NODE = Sys.which("node")
    SCRIPT = sprint(show, MIME"text/html"(), htmx_treebar_script())
    EXT = Base.get_extension(Treebars, :HTMXObjectsExt)
    # Runs the page script in Node with just enough of a page to load it (the
    # ticker never starts) and renders each case to its frame's HTML, or to
    # the error the script raised. A case is `(; snapshot, id, texts)`, with
    # `texts` a `data-treebar-texts` JSON string or `nothing` for English.
    function client_frames(cases; script=SCRIPT)
        js = chopsuffix(chopprefix(script, "<script>"), "</script>")
        mktempdir() do dir
            harness, input = joinpath(dir, "harness.js"), joinpath(dir, "cases.json")
            write(input, JSON.json(cases))
            write(harness, """
                globalThis.window = globalThis;
                globalThis.document = {readyState: 'loading', addEventListener: function(){}};
                globalThis.MutationObserver = function(){ this.observe = function(){}; };
                """ * js * """
                var cases = JSON.parse(require('fs').readFileSync(process.argv[2], 'utf8'));
                process.stdout.write(JSON.stringify(cases.map(function(c){
                    try { return {html: window.__tbRenderHTML(c.snapshot, c.id, c.texts)}; }
                    catch (e) { return {error: String(e.message)}; }
                })));
                """)
            JSON.parse(read(`$NODE $harness $input`, String))
        end
    end
    texts_attr(t) = EXT._client_texts_attr(t)
    # A tree with fixed timestamps, as items_python.jl builds one:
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
        sp.running = !isnothing(start) && isnothing(stop)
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
end

@testitem "Client snapshots render exactly like htmx_ws_render" setup=[TreebarsTestImports, ClientRender] tags=[:unit, :render, :client] begin
    if isnothing(NODE)
        @test_skip "no node on this machine"
    else
        let
        root = build(nothing, SPEC)
        # The walk the HTML renderer takes: a hidden node's children move up,
        # a node reachable twice shows once, and a label line shows no clock.
        extra = initialize_progress!(root; description="Extras")
        hidden = initialize_progress!(extra; description="hidden", displayed=false)
        finalize_progress!(initialize_progress!(hidden; description="shown through a hidden node"))
        shared = initialize_progress!(extra; description="shared")
        finalize_progress!(shared)
        only_shared = initialize_progress!(extra; description="holds only the shared node")
        Treebars.add_child!(only_shared, shared)
        finalize_progress!(only_shared)
        label = initialize_progress!(extra; description="seed:", annotation=true)
        update_progress!(label, "52")
        finalize_progress!(label)
        finalize_progress!(hidden)
        finalize_progress!(extra)
        # A pending node with only hidden children shows the busy placeholder;
        # with a message, the message instead; ended, nothing.
        waiting = initialize_progress!(root; description="Queue", pending=true)
        initialize_progress!(waiting; description="", displayed=false, pending=true)
        noted = initialize_progress!(root; description="Load", pending=true)
        update_progress!(noted, "waiting for the file")
        initialize_progress!(noted; description="", displayed=false, pending=true)
        # A pending node shows a pending interrupt request.
        request_interrupt!(initialize_progress!(root; description="Stop me", pending=true))
        # A note travels in the snapshot's language.
        update_progress!(initialize_progress!(root; description="Job", pending=true),
            treebar_note(:queued_position; position=2))

        cases, expected = Any[], String[]
        for t in (treebar_texts(:en), treebar_texts(:de))
            push!(cases, (; snapshot=Treebars._client_snapshot(root, t), id="run", texts=texts_attr(t)))
            push!(expected, htmx_ws_render(root; id="run", texts=t))
        end
        got = client_frames(cases)
        @test [get(g, "html", get(g, "error", "")) for g in got] == expected
        # Keep a reference independent of the two renderers' shared pill data.
        pills = [m.captures[1] for m in eachmatch(r"treebar-pill treebar-pill-([a-z]+)", expected[1])]
        @test pills[1:5] == ["pending", "finished", "reused", "skipped", "failed"]
        @test occursin("treebar-interrupt", expected[1])
        @test occursin("Starting", expected[1]) && occursin("waiting for the file", expected[1])
        @test count(">shared<", expected[1]) == 1                  # the shared node, once
        @test occursin("data-treebar-texts", expected[2])          # German carries its words
        @test occursin("Job queued · #2", expected[1]) && occursin("Job wartet · Nr. 2", expected[2])

        # Positive control: one class name changed in the script, and the
        # comparison sees it.
        broken = replace(SCRIPT, "<span class=\"treebar-count\">" => "<span class=\"treebar-counter\">"; count=1)
        @test broken != SCRIPT
        @test get(first(client_frames(cases[1:1]; script=broken)), "html", "") != expected[1]
        end # let
    end
end

@testitem "Client snapshots: durations and ETA match the server's" setup=[TreebarsTestImports, ClientRender] tags=[:unit, :render, :client] begin
    if isnothing(NODE)
        @test_skip "no node on this machine"
    else
        let
        # Every duration band edge, in English (short_duration) and German (the
        # ticker's bands), through whole frames of finished nodes.
        durations = vcat(0:250, 9_900:10_100, 59_900:61_100, [3_599_999, 3_600_000, 3_660_000,
            86_399_999, 86_400_000, 90_000_000, 604_800_000, 1_209_600_000, 1_300_000_000,
            -5, -500, -60_000])  # negative: a clock stepped back
        root = build(nothing, ["durations", nothing, 0, "", 0, 1, false, false,
            [["d$ms", nothing, 0, "", 0, ms, false, false, []] for ms in durations]])
        cases = [(; snapshot=Treebars._client_snapshot(root, t), id="d", texts=texts_attr(t))
                 for t in (treebar_texts(:en), treebar_texts(:de))]
        got = client_frames(cases)
        @test get(got[1], "html", "") == htmx_ws_render(root; id="d")
        @test get(got[2], "html", "") == htmx_ws_render(root; id="d", texts=treebar_texts(:de))

        # The ETA, against `_eta` itself: halves round to the even neighbour
        # as Julia's `round` does, and no estimate at 0 or N.
        combos = [(e, N, i) for e in (0, 1, 3, 5, 7, 999, 1_001, 59_999, 3_600_001)
                  for (N, i) in ((4, 2), (3, 2), (7, 3), (10, 0), (10, 10), (1000, 1), (1000, 999))]
        snaps = [(; snapshot=(; description="x", N, i, status="running", elapsed_ms=e), id=nothing, texts=nothing)
                 for (e, N, i) in combos]
        sp = Treebars.StateProgress(; description="x", N=1)
        function julia_eta(e, N, i)
            sp.N, sp.i = N, i
            eta = Treebars._eta(sp, Millisecond(e))
            isnothing(eta) ? nothing : Dates.value(eta)
        end
        js_eta(g) = (m = match(r"data-eta-ms=\"(\d+)\"", get(g, "html", "")); isnothing(m) ? nothing : parse(Int, m[1]))
        @test map(js_eta, client_frames(snaps)) == [julia_eta(c...) for c in combos]
        @test any(c -> c[1] == 5 && c[2:3] == (3, 2), combos)       # 5 * 1/2 = 2.5 → 2
        end # let
    end
end

@testitem "Client snapshots of running work match the live render" setup=[TreebarsTestImports, ClientRender] tags=[:unit, :render, :client] begin
    if isnothing(NODE)
        @test_skip "no node on this machine"
    else
        let
        # Running clocks read `now()`: keep a snapshot only when the server
        # render before it and the one after it agree, so all three saw the
        # same milliseconds.
        root = initialize_progress!(:state; description="Fit", N=10)
        update_progress!(root, 4)
        initialize_progress!(root; description="Warm-up")
        update_progress!(initialize_progress!(root; description="Sampling", N=200), 0)
        request_interrupt!(initialize_progress!(root; description="Forward trajectories"))
        root.impl.started_at -= Millisecond(83_000)
        stable = false
        for _ in 1:50
            before = htmx_ws_render(root; id="live")
            snap = Treebars._client_snapshot(root)
            after = htmx_ws_render(root; id="live")
            before == after || continue
            got = only(client_frames([(; snapshot=snap, id="live", texts=nothing)]))
            @test get(got, "html", get(got, "error", "")) == after
            @test occursin("data-eta-ms", after)                   # the root's estimate
            @test occursin("treebar-interrupt", after)
            stable = true
            break
        end
        @test stable
        finalize_progress!(root)
        end # let
    end
end

@testitem "treebarRender refuses an unknown status" setup=[TreebarsTestImports, ClientRender] tags=[:unit, :render, :client] begin
    if isnothing(NODE)
        @test_skip "no node on this machine"
    else
        got = only(client_frames([(; snapshot=(; description="x", status="done"), id=nothing, texts=nothing)]))
        @test !haskey(got, "html")
        @test occursin("status must be one of pending, running, finished, failed, skipped, reused", got["error"])
        @test occursin("\"done\"", got["error"])
    end
end

@testitem "treebarRender updates a frame in place in a browser" setup=[TreebarsTestImports, ClientRender] tags=[:unit, :render, :client] begin
    # Drives the script in headless Chrome (opt in with TREEBARS_BROWSER_TESTS=1;
    # needs google-chrome or chromium on PATH). No htmx and no server: the page
    # draws successive snapshots, as a Web Worker's messages would bring them,
    # and writes what it observed into #result, which `--dump-dom` returns.
    if get(ENV, "TREEBARS_BROWSER_TESTS", "") != "1"
        @test_skip true
    else
        let
        chrome = something(Sys.which("google-chrome"), Sys.which("chromium"), Some(nothing))
        isnothing(chrome) && error("TREEBARS_BROWSER_TESTS=1 requires google-chrome or chromium")
        # A frame the page's Julia build rendered, in German, all pending.
        planned = initialize_progress!(:state; description="Anpassung", pending=true)
        initialize_progress!(planned; description="Vorbereitung", pending=true)
        de = treebar_texts(:de)
        driver = """
        window.addEventListener('load', function(){
          var r = {};
          var snap = function(i, ms){ return {description: 'Fit', status: 'running', elapsed_ms: ms, children: [
            {description: 'Prepare', status: 'finished', elapsed_ms: 40},
            {description: 'Warm-up', N: 100, i: i, status: 'running', elapsed_ms: ms - 40},
            {description: 'Sampling', status: 'pending'}]}; };
          var frame = treebarRender('worker', snap(40, 1000));
          frame._mark = 1;
          var warm = function(){ return frame.querySelectorAll('.treebar-duration[data-treebar-status="running"]')[1]; };
          r.created = frame.parentElement.id === 'worker' && frame.classList.contains('treebar-ws-frame') ? 1 : 0;
          r.t0 = warm().textContent;
          frame.querySelector('.treebar-pill-finished').click();
          setTimeout(function(){
            r.t1 = warm().textContent;
            var again = treebarRender(document.getElementById('worker'), snap(80, 1600));
            r.same = again === frame && again._mark === 1 ? 1 : 0;
            r.pill = frame.dataset.showFinished;
            r.count = frame.querySelectorAll('.treebar-count')[0].textContent;
            r.eta = warm().hasAttribute('data-eta-ms') ? 1 : 0;
            r.shown = getComputedStyle(frame.querySelector('.treebar-child-finished')).display;
            var adopted = treebarRender('planned', {description: 'Anpassung', status: 'running', elapsed_ms: 10,
              children: [{description: 'Vorbereitung', status: 'pending'}]});
            r.adopt = adopted.id;
            r.de = adopted.querySelector('.treebar-child-pending .treebar-duration').textContent;
            // Compare a newly created frame, the static loader's marker, a
            // partially configured frame and a translated server frame.
            var statuses = ['pending', 'finished', 'reused', 'skipped', 'failed'];
            var rows = statuses.map(function(s){ return {description:s, status:s}; });
            function visible(f){
              return Array.from(f.querySelectorAll('.treebar-children > [class^="treebar-child-"]'))
                .filter(function(row){ return getComputedStyle(row).display !== 'none'; })
                .map(function(row){ return row.className.slice('treebar-child-'.length); }).join(',');
            }
            ['plain', 'empty', 'partial', 'planned'].forEach(function(id){
              var el = document.getElementById(id);
              var before = el.outerHTML;
              try { treebarRender(el, {status:'running', children:[{status:'bogus'}]}); }
              catch (e) { r[id+'Invalid'] = el.outerHTML === before; }
              var f = treebarRender(el, {status:'running', children:rows});
              var badge = f.querySelector('.treebar-freshness');
              r[id+'Initial'] = visible(f);
              f.querySelector('.treebar-pill-reused').click();
              f.querySelector('.treebar-pill-pending').click();
              r[id+'Click'] = visible(f);
              var next = treebarRender(id, {status:'finished', children:[rows[4], rows[2], rows[0]]});
              r[id+'Next'] = visible(next);
              r[id+'Stable'] = next === f && (id !== 'empty' && id !== 'partial' || f === el)
                && next.querySelector('.treebar-freshness') === badge;
              r[id+'Rows'] = next.querySelectorAll('.treebar-children > [class^="treebar-child-"]').length;
              if (id === 'planned') r.deNext = next.querySelector('.treebar-child-pending .treebar-duration').textContent;
            });
            try { treebarRender('worker', {description: 'x', status: 'bogus'}); r.err = 0; } catch (e) { r.err = 1; }
            treebarRender('worker', {description: 'Fit', status: 'finished', elapsed_ms: 2500});
            r.f0 = frame.querySelector('.treebar-duration').textContent;
          }, 700);
          setTimeout(function(){
            r.f1 = frame.querySelector('.treebar-duration').textContent;
            var out = document.createElement('pre');
            out.id = 'result';
            out.textContent = Object.keys(r).map(function(k){ return k + '=' + r[k]; }).join(';');
            document.body.appendChild(out);
          }, 1200);
        });
        """
        page = "<!DOCTYPE html>" * sprint(show, MIME"text/html"(), h.html(
            h.head(h.meta(charset="utf-8"), htmx_treebar_styles(), htmx_treebar_script()),
            h.body(h.div(id="worker"),
                   h.div(id="plain"), h.div(id="empty", class="treebar-ws-frame"),
                   h.div(id="partial", class="treebar-ws-frame", data_show_finished="1", data_show_pending="0"),
                   h.div(id="planned", Raw(htmx_ws_render(planned; id="planned-progress", texts=de))),
                   h.script(Raw(driver)))))
        dir = mktempdir()
        file = joinpath(dir, "client.html")
        write(file, page)
        profile = joinpath(dir, "profile")
        cmd = `$chrome --headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage --virtual-time-budget=3000 --dump-dom --user-data-dir=$profile file://$file`
        dom = read(pipeline(cmd; stderr=devnull), String)
        m = match(r"<pre id=\"result\">([^<]*)</pre>", dom)
        @test m !== nothing
        r = Dict(split(kv, '='; limit=2)[1] => split(kv, '='; limit=2)[2]
                 for kv in split(something(m, (; captures=[""])).captures[1], ';') if occursin('=', kv))
        @test get(r, "created", "") == "1"          # the first call puts a frame in the target
        @test get(r, "t0", "") != get(r, "t1", "")  # the clock ticks between calls
        @test get(r, "same", "") == "1"             # a later call keeps the frame…
        @test get(r, "pill", "") == "1"             # …and the viewer's pill toggle
        @test get(r, "shown", "") == "block"        # …which still shows the finished child
        @test get(r, "count", "") == "80 / 100"
        @test get(r, "eta", "") == "1"
        @test get(r, "adopt", "") == "planned-progress"  # a frame already there is adopted…
        @test get(r, "de", "") == " — " * de.pending      # …and keeps its language
        @test get(r, "deNext", "") == " — " * de.pending
        for id in ("plain", "empty", "partial", "planned")
            partial = id == "partial"
            @test r[id*"Invalid"] == "true"
            @test r[id*"Initial"] == (partial ? "finished,failed" : "pending,failed")
            @test r[id*"Click"] == (partial ? "pending,finished,reused,failed" : "reused,failed")
            @test r[id*"Next"] == (partial ? "failed,reused,pending" : "failed,reused")
            @test r[id*"Stable"] == "true"
            @test r[id*"Rows"] == "3"
        end
        @test get(r, "err", "") == "1"
        @test get(r, "f0", "") == " — done (2.5s)"
        @test get(r, "f1", "") == get(r, "f0", "x") # an ended clock stays still
        end # let
    end
end
