using TestItemRunner

@testitem "Prepared phase overview distinguishes all six states" tags=[:unit, :phase_overview] begin
    using Treebars
    let
        root = initialize_progress!(:state; description="Batch")
        ready = Channel{Nothing}(6)
        release = Channel{Nothing}(6)
        tasks = map(1:6) do i
            @async with_progress(root; description="Item $i") do item
                with_prepared_phases(item, (load="Load", fit="Fit")) do phases
                    if i == 2
                        start_progress!(phases.load)
                    elseif i == 3
                        start_progress!(phases.load)
                        finalize_progress!(phases.load)
                    elseif i == 4
                        start_progress!(phases.load)
                        fail_progress!(phases.load)
                    elseif i == 5
                        skip_progress!(phases.load)
                    elseif i == 6
                        reuse_progress!(phases.load)
                    end
                    put!(ready, nothing)
                    take!(release)
                end
            end
        end
        for _ in tasks
            take!(ready)
        end
        snapshot = only(phase_overview(root))
        @test snapshot.items == 6
        @test snapshot.phases[1] == (; key=:load, label="Load",
            pending=1, running=1, finished=1, failed=1, skipped=1, reused=1)
        @test snapshot.phases[2].pending == 6
        @test snapshot.phases[2].running == 0
        # A second reachable edge and a repeated board root count the same
        # actual trees once. Snapshotting does not change lifecycle or children.
        other = initialize_progress!(:state; description="Other view")
        for child in root.children
            add_child!(other, child)
        end
        @test phase_overview([root, other, root]) == (snapshot,)
        @test phase_overview(root) == (snapshot,)
        for _ in tasks
            put!(release, nothing)
        end
        foreach(wait, tasks)
        final = only(phase_overview(root))
        @test final.phases[1].finished == 2
        @test final.phases[1].failed == 1
        @test final.phases[1].skipped == 2
        @test final.phases[1].reused == 1   # never folded into finished
        @test final.phases[2].skipped == 6
        @test snapshot.phases[2].pending == 6 # an earlier snapshot stays frozen
    end
end

@testitem "Phase overview rendering is opt-in and keeps ordinary trees" tags=[:unit, :phase_overview, :render] begin
    using Treebars, HTMXObjects
    let
        root = initialize_progress!(:state; description="Batch")
        with_prepared_phases(root, (load="Load <public> & all labels", fit="Fit", cache="Cache")) do phases
            @with_progress phases.load nothing
            reuse_progress!(phases.cache)
        end
        html(x) = sprint(show, MIME"text/html"(), x)
        @test !occursin("treebar-phase-overview", html(htmx_render(root)))
        @test !occursin("Phase plan", render_text(root))
        view = html(htmx_render(root; phase_overview=true))
        @test occursin("1 prepared items", view)
        @test occursin("Load &lt;public&gt; &amp; all labels", view)
        @test occursin("data-phase-state=\"finished\">1</td>", view)
        @test occursin("data-phase-state=\"skipped\">1</td>", view)
        @test occursin("data-phase-state=\"reused\">1</td>", view)
        @test occursin("<th scope=\"col\">Reused</th>", view)
        @test occursin("data-phase-label=\"Reused\"", view)
        german = html(htmx_render(root; phase_overview=true, texts=treebar_texts(:de)))
        @test occursin("data-phase-label=\"Wiederverwendet\"", german)
        @test occursin("treebar-children", view)
        @test occursin("treebar-pill-finished", view)
        @test length(findall("treebar-phase-overview", view)) == 1
        @test occursin("treebar-phase-overview", html(htmx_render_children(root; phase_overview=true)))
        @test occursin("treebar-phase-overview", htmx_ws_render(root; phase_overview=true))
        @test occursin("treebar-phase-overview", html(htmx_ws_progress("Content";
            progress=root, url="/public", id="probe", phase_overview=true)))
        text = render_text(root; phase_overview=true)
        @test occursin("1 finished", text) && occursin("1 skipped", text)
        @test occursin("0 finished · 1 reused · 0 failed · 0 skipped", text)   # the Cache row
        @test occursin("↺ Cache", text)
        @test occursin("✓ Load <public> & all labels", text)
        @test render_text(nothing; phase_overview=true) == "(no progress tree)"
        entry = (; key="one", label="Item", state=:done, node=root)
        board = html(htmx_render_board([entry, entry]; phase_overview=true))
        @test occursin("1 prepared items", board)
        @test length(findall("treebar-phase-overview", board)) == 1
        @test occursin("treebar-board-tree", board)
        @test !occursin("treebar-phase-overview", html(htmx_render_board([entry])))
    end
end

@testitem "Phase counts wrap with their labels in a narrow panel" setup=[BrowserFixtures] tags=[:unit, :phase_overview, :render] begin
    using Treebars, HTMXObjects
    if !browser_tests_enabled()
        @test_skip true
    else
        root = initialize_progress!(:state; description="Batch")
        with_prepared_phases(_ -> nothing, root, (load="Load",))
        panel(lang) = htmx_render(root; phase_overview=true, texts=treebar_texts(lang))
        css = HTMXObjects.h.style(Raw("""
            body { width: 224px; overflow-wrap: anywhere; }
            body.wide { width: 800px; }
        """))
        driver = raw"""
        const plans = [...document.querySelectorAll('.treebar-phase-plan')];
        const results = [];
        for (const plan of plans) {
            const cells = [...plan.querySelectorAll('tbody td')];
            const labels = [...plan.querySelectorAll('thead th')].slice(1);
            const lines = new Set(cells.map(c => c.getBoundingClientRect().top));
            const readable = cells.length === 6 && cells.every((cell, i) => {
                const label = getComputedStyle(cell, '::before');
                return label.content === JSON.stringify(labels[i].textContent) &&
                    label.overflowWrap === 'normal' && cell.scrollWidth <= cell.clientWidth;
            });
            results.push(lines.size > 1 && lines.size < 6 && readable && plan.scrollWidth <= plan.clientWidth);
        }
        document.body.classList.add('wide');
        const wide = plans.every(p => p.querySelector('thead').offsetHeight > 0);
        const out = document.createElement('pre');
        out.id = 'result';
        out.textContent = 'narrow=' + results.join(',') + ';wide=' + wide;
        document.body.appendChild(out);
        """
        result = browser_values(treebar_dom(driver, panel(:en), panel(:de); head=(css,), budget_ms=1000))
        @test result["narrow"] == "true,true"
        @test result["wide"] == "true"
    end
end

@testitem "Nested phase plans are labeled and scoped by their declaring phase" tags=[:unit, :phase_overview, :render] begin
    using Treebars, HTMXObjects
    let
        root = initialize_progress!(:state; description="Synthetic run")
        stages = (alpha="Alpha", beta="Beta", gamma="Gamma")
        # `alpha` and `gamma` declare identical preparation keys.
        preps = (alpha=(compile="Compile", warm="Warm"), beta=(build="Build",),
                 gamma=(compile="Compile", warm="Warm"))
        stage_nodes = ProgressNode[]
        for model in ("first", "second")
            with_progress(root; description="Model $model") do model_node
                with_prepared_phases(model_node, stages) do stage_phases
                    for k in keys(stages)
                        with_prepared_progress(stage_phases[k]) do stage
                            push!(stage_nodes, stage)
                            with_prepared_phases(stage, preps[k]) do prep_phases
                                foreach(p -> with_prepared_progress(_ -> nothing, p), prep_phases)
                            end
                        end
                    end
                end
            end
        end
        plans = phase_overview(root)
        @test length(plans) == 4
        outer = plans[1]
        # The two model nodes disagree, so the outer plan has no label.
        @test outer.label === nothing && outer.parent === nothing && outer.items == 2
        @test [p.label for p in plans[2:end]] == ["Alpha", "Beta", "Gamma"]
        @test [p.parent for p in plans[2:end]] ==
            [(; plan=1, phase=:alpha), (; plan=1, phase=:beta), (; plan=1, phase=:gamma)]
        # Identical declarations inside different phases stay separate.
        @test all(p -> p.items == 2, plans[2:end])
        @test plans[2].phases == plans[4].phases
        @test all(p -> p.finished == 2, plans[2].phases)
        # Outside its enclosing plan, a nested plan keeps its declaring label.
        alone = only(phase_overview(first(stage_nodes)))
        @test alone.label == "Alpha" && alone.parent === nothing && alone.items == 1

        text = render_text(root; phase_overview=true)
        @test occursin("Phase plan 1 · 2 prepared items\n", text)
        @test occursin("\n  Alpha · 2 prepared items\n    Compile: 0 pending", text)
        @test occursin("\n  Gamma · 2 prepared items\n", text)
        top = render_text(root; phase_overview=:top)
        @test occursin("Phase plan 1 · 2 prepared items", top)
        @test !occursin("Alpha · 2 prepared items", top) && !occursin("Compile:", top)
        @test_throws ArgumentError render_text(root; phase_overview=:nested)

        html(x) = sprint(show, MIME"text/html"(), x)
        captions(v) = [m.captures[1] for m in eachmatch(r"<caption>(.*?)</caption>", v)]
        view = html(htmx_render(root; phase_overview=true))
        @test captions(view) == ["Phase plan 1 · 2 prepared items", "Alpha · 2 prepared items",
            "Beta · 2 prepared items", "Gamma · 2 prepared items"]
        @test length(findall("treebar-phase-plan treebar-phase-plan-nested", view)) == 3
        @test length(findall("data-phase-depth=\"1\"", view)) == 3
        scoped = html(htmx_render(root; phase_overview=:top))
        @test captions(scoped) == ["Phase plan 1 · 2 prepared items"]
        @test !occursin("treebar-phase-plan-nested", scoped)
        @test captions(htmx_ws_render(root; phase_overview=:top)) == captions(scoped)
        entry = (; key="run", label="Run", state=:done, node=root)
        @test captions(html(htmx_render_board([entry]; phase_overview=:top))) == captions(scoped)
        @test_throws ArgumentError htmx_render(root; phase_overview=:nested)
    end
end

@testitem "Nested phase plans render as keyed disclosures, collapsed on request" tags=[:unit, :phase_overview, :render] begin
    using Treebars, HTMXObjects
    let
        html(x) = sprint(show, MIME"text/html"(), x)
        disclosures(v) = [m.match for m in eachmatch(r"<details class=\"treebar-phase-disclosure\"[^>]*>", v)]
        keys_of(v) = [m.captures[1] for m in eachmatch(r"data-treebar-disclosure=\"([^\"]+)\"", v)]
        isopen(tag) = occursin(r"\bopen(?:=|\s|>)", tag)
        root = initialize_progress!(:state; description="Synthetic run")
        stages = (alpha="Alpha", beta="Beta", gamma="Gamma")
        # `alpha` and `gamma` declare identical preparation keys.
        preps = (alpha=(compile="Compile", warm="Warm"), beta=(build="Build",),
                 gamma=(compile="Compile", warm="Warm"))
        early = Ref("")   # one model, before its last stage prepared
        for model in ("first", "second")
            with_progress(root; description="Model $model") do model_node
                with_prepared_phases(model_node, stages) do stage_phases
                    for k in keys(stages)
                        model == "first" && k === :gamma &&
                            (early[] = html(htmx_render(root; phase_overview=:collapsed)))
                        with_prepared_progress(stage_phases[k]) do stage
                            with_prepared_phases(stage, preps[k]) do prep_phases
                                foreach(p -> with_prepared_progress(_ -> nothing, p), prep_phases)
                            end
                        end
                    end
                end
            end
        end
        collapsed = html(htmx_render(root; phase_overview=:collapsed))
        tags = disclosures(collapsed)
        @test length(tags) == 3 && !any(isopen, tags)
        # The outermost plan stays a plain table ahead of its nested disclosures.
        @test findfirst("Phase plan 1 · 2 prepared items", collapsed)[1] < findfirst("<details", collapsed)[1]
        @test occursin("<summary>Alpha · 2 prepared items</summary>", collapsed)
        @test occursin("treebar-phase-expand", collapsed) && occursin("treebar-phase-collapse", collapsed)
        # Every plan keeps a stable key: identical declarations under different
        # phases differ, and neither a plan that appears later nor the outer
        # label changing ("Model first" -> unlabeled) renames the earlier ones.
        @test allunique(keys_of(collapsed))
        @test occursin("Model first · 1 prepared items", early[])
        @test keys_of(early[]) == keys_of(collapsed)[1:2]
        @test keys_of(html(htmx_render(root; phase_overview=true))) == keys_of(collapsed)

        expanded = html(htmx_render(root; phase_overview=true))
        @test length(disclosures(expanded)) == 3 && all(isopen, disclosures(expanded))
        top = html(htmx_render(root; phase_overview=:top))
        @test isempty(disclosures(top)) && !occursin("treebar-phase-expand", top)
        # A plan with nothing nested in it gets no disclosure controls.
        flat = initialize_progress!(:state; description="Flat batch")
        with_prepared_phases(flat, (load="Load", fit="Fit")) do phases
            foreach(p -> with_prepared_progress(_ -> nothing, p), phases)
        end
        @test !occursin("treebar-phase-expand", html(htmx_render(flat; phase_overview=true)))

        # Every renderer that accepts `true` accepts `:collapsed`.
        @test disclosures(htmx_ws_render(root; phase_overview=:collapsed)) == tags
        @test disclosures(html(htmx_ws_progress("Content"; progress=root, url="/public", id="probe",
            phase_overview=:collapsed))) == tags
        @test disclosures(html(htmx_render_children(root; phase_overview=:collapsed))) == tags
        entry = (; key="run", label="Run", state=:done, node=root)
        @test disclosures(html(htmx_render_board([entry]; phase_overview=:collapsed))) == tags
        @test_throws "phase_overview accepts true, false, :top or :collapsed" htmx_render(root; phase_overview=:nested)

        # Text shows what the HTML view shows before a viewer opens anything.
        text = render_text(root; phase_overview=:collapsed)
        @test occursin("Phase plan 1 · 2 prepared items\n  Alpha: 0 pending", text)
        @test occursin("\n  ▸ Alpha · 2 prepared items\n  ▸ Beta · 2 prepared items\n  ▸ Gamma · 2 prepared items\n", text)
        @test !occursin("Compile:", text)
        @test !occursin("▸", render_text(root; phase_overview=true))
    end
end

@testitem "Viewer disclosure choices survive live replacement in a browser" setup=[BrowserFixtures] tags=[:unit, :phase_overview, :render] begin
    using Treebars, HTMXObjects
    let
        # Opt in with TREEBARS_BROWSER_TESTS=1 (needs google-chrome or chromium).
        # No htmx and no server: the page replaces markup exactly as each live
        # transport does — a WebSocket frame swaps its whole `<div id>`, a poll
        # swaps the poller's inner, a board update goes through the reconciler —
        # and records which nested plans are open afterwards.
        if !browser_tests_enabled()
            @test_skip true
        else
            html(x) = sprint(show, MIME"text/html"(), x)
            root = initialize_progress!(:state; description="Synthetic run")
            frames = String[]
            board(; id="b") = html(htmx_render_board([(; key="run", label="Run", state=:running,
                elapsed_ms=1, node=root)]; id, phase_overview=:collapsed))
            with_prepared_phases(root, (alpha="Alpha", beta="Beta")) do stages
                for k in (:alpha, :beta)
                    with_prepared_progress(stages[k]) do stage
                        with_prepared_phases(stage, (compile="Compile", warm="Warm")) do steps
                            foreach(p -> with_prepared_progress(_ -> nothing, p), steps)
                            push!(frames, htmx_ws_render(root; id="run-progress", phase_overview=:collapsed))
                        end
                    end
                end
            end
            poll = html(HTMXObjects.h.div(class="treebar-poller")(HTMXObjects.h.div(class="treebar-poller-inner")(
                htmx_render(root; scoped=false, phase_overview=:collapsed))))
            literal(s) = "'" * replace(s, "\\"=>"\\\\", "'"=>"\\'", "\n"=>"\\n", "</"=>"<\\/") * "'"
            driver = """
            window.addEventListener('load', async function(){
                var F = [$(join(literal.(frames), ","))], P = $(literal(poll)), B = $(literal(board()));
                // Each transport replaces markup in its own task; the carried
                // state lands before the next one, so yield after each update.
                var settle = function(){ return new Promise(function(done){ setTimeout(done, 0); }); };
                var opened = function(el){ return Array.prototype.map.call(el.querySelectorAll('details.treebar-phase-disclosure'),
                    function(d){ return d.open ? 1 : 0; }).join(''); };
                var r = [];
                var ws = document.getElementById('run-progress');
                r.push(opened(ws));                                   // one nested plan, closed
                ws.querySelector('details.treebar-phase-disclosure').open = true;
                ws.outerHTML = F[1];                                  // next frame adds a second plan
                await settle();
                var ws2 = document.getElementById('run-progress');
                r.push(ws2 !== ws ? opened(ws2) : 'same');
                var poller = document.querySelector('.treebar-poller');
                poller.querySelector('details.treebar-phase-disclosure').open = true;
                var t = document.createElement('template'); t.innerHTML = P;
                poller.querySelector('.treebar-poller-inner').replaceWith(t.content.querySelector('.treebar-poller-inner'));
                await settle();
                r.push(opened(poller));
                var b = document.getElementById('b');
                b.querySelector('.treebar-phase-expand').click();
                treebarUpdateBoard(B);
                await settle();
                r.push(opened(b));
                b.querySelector('.treebar-phase-collapse').click();
                treebarUpdateBoard(B);
                await settle();
                r.push(opened(b));
                var out = document.createElement('pre'); out.id = 'result';
                out.textContent = r.join('|');
                document.body.appendChild(out);
            });
            """
            dom = treebar_dom(driver, Raw(frames[1]), Raw(poll), Raw(board()); budget_ms=2000)
            result = match(r"<pre id=\"result\">([^<]*)</pre>", dom)
            @test result !== nothing
            # ws: opened plan stays open, the newly appearing one starts closed;
            # poll: the opened plan stays open; board: expand all / collapse all hold.
            @test result === nothing ? false : result.captures[1] == "0|10|10|11|00"
        end
    end
end

@testitem "Nested macro phase plans name the phase that declared them" tags=[:unit, :phase_overview, :macro] begin
    using Treebars
    let
        batch = initialize_progress!(:state; description="Synthetic batch")
        @progress batch "Items" for item in 1:3
            @progress "Load"
            @progress "Fit"
            with_prepared_phases(__progress__, (warm="Warm", draw="Draw")) do phases
                foreach(p -> with_prepared_progress(_ -> nothing, p), phases)
            end
        end
        outer, inner = phase_overview(batch)
        # Transient iterations retain the outer plan on the loop node they share.
        @test outer.label == "Items" && outer.items == 3
        @test inner.label == "Fit" && inner.parent == (; plan=1, phase=2)
        @test inner.items == 3 && all(p -> p.finished == 3, inner.phases)
        @test startswith(render_text(batch; phase_overview=true),
            "Items · 3 prepared items\n  Load: 0 pending · 0 running · 3 finished")
    end
end

@testmodule PhaseOverviewPollingFixtures begin
    using Treebars, DynamicObjects
    export PhaseOverviewPoll, _PHASE_READY, _PHASE_RELEASE
    const _PHASE_READY = Ref(Channel{Nothing}(1))
    const _PHASE_RELEASE = Ref(Channel{Nothing}(1))
    @dynamicstruct struct PhaseOverviewPoll
        __status__ = initialize_progress!(:state; description="Synthetic batch")
        "Synthetic item"
        @progress result(key) = begin
            @progress "Load"
            put!(_PHASE_READY[], nothing)
            take!(_PHASE_RELEASE[])
            key === :fail && error("Synthetic failure")
            @progress "Fit"
            "Done"
        end
    end
end

@testitem "Board phase overview updates without resetting inspection" setup=[BrowserFixtures] tags=[:unit, :phase_overview, :board] begin
    using Treebars, HTMXObjects
    let
        if !browser_tests_enabled()
            @test_skip true
        else
            root = initialize_progress!(:state; description="Synthetic item")
            html(x) = sprint(show, MIME"text/html"(), x)
            entry = (; key="one", label="Item one", state=:running, node=root)
            board(; enabled=true) = htmx_render_board([entry]; id="overview-board", phase_overview=enabled)
            initial = html(board()) # no instantiated phase plan yet
            snapshots = String[]
            with_prepared_phases(root, (load="Load", fit="Fit")) do phases
                start_progress!(phases.load)
                push!(snapshots, html(board()))
                finalize_progress!(phases.load)
                skip_progress!(phases.fit)
                push!(snapshots, html(board()))
            end
            push!(snapshots, html(board(; enabled=false)))
            literal(s) = "'" * replace(s, "\\"=>"\\\\", "'"=>"\\'", "\n"=>"\\n", "</"=>"<\\/") * "'"
            driver = """
            window.addEventListener('load', function(){
                var S = [$(join(literal.(snapshots), ","))];
                var item = document.querySelector('.treebar-board-item');
                item._owned = true;
                item.querySelector('details').open = true;
                item.dataset.open = '1';
                treebarUpdateBoard(S[0]);
                var overview = document.querySelector('.treebar-board-overview');
                var live = overview.querySelector('td[data-phase-state="running"]').textContent;
                treebarUpdateBoard(S[1]);
                var done = document.querySelector('.treebar-board-overview td[data-phase-state="finished"]').textContent;
                var same = document.querySelector('.treebar-board-item') === item;
                var open = item.querySelector('details').open;
                treebarUpdateBoard(S[2]);
                var removed = !document.querySelector('.treebar-board-overview');
                var out = document.createElement('pre'); out.id = 'result';
                out.textContent = [live, done, same, open, removed].join('|');
                document.body.appendChild(out);
            });
            """
            dom = treebar_dom(driver, Raw(initial); budget_ms=2000)
            result = match(r"<pre id=\"result\">([^<]*)</pre>", dom)
            @test result !== nothing
            @test result === nothing ? false : result.captures[1] == "1|1|true|true|true"
        end
    end
end

@testitem "Polling phase overview reaches live success and error trees" setup=[PhaseOverviewPollingFixtures] tags=[:unit, :phase_overview, :polling] begin
    using Treebars, HTMXObjects, DynamicObjects
    let
        app = PhaseOverviewPoll()
        _PHASE_READY[] = Channel{Nothing}(1)
        _PHASE_RELEASE[] = Channel{Nothing}(1)
        html(x) = sprint(show, MIME"text/html"(), x)
        polling_fetchindex(identity, app.result, :public; poll_url="/public", phase_overview=true)
        timedwait(() -> isready(_PHASE_READY[]), 10) === :ok || error("Synthetic compute did not prepare its phases")
        take!(_PHASE_READY[])
        try
            running = html(polling_fetchindex(identity, app.result, :public;
                poll_url="/public", phase_overview=true))
            @test occursin("data-phase-state=\"running\">1</td>", running)
            @test occursin("data-phase-state=\"pending\">1</td>", running)
        finally
            put!(_PHASE_RELEASE[], nothing)
        end
        # Observe compute completion before asking for the retained tree.
        polling_fetchindex(identity, app.result, :public; sync=true)
        done = html(polling_fetchindex(identity, app.result, :public; phase_overview=true))
        @test occursin("treebar-frozen", done)
        @test occursin("data-phase-state=\"finished\">1</td>", done)
        @test occursin("Done", done)
        polling_fetchindex(identity, app.result, :fail; poll_url="/public", phase_overview=true)
        timedwait(() -> isready(_PHASE_READY[]), 10) === :ok || error("Synthetic failing compute did not prepare its phases")
        take!(_PHASE_READY[])
        put!(_PHASE_RELEASE[], nothing)
        @test_throws Exception polling_fetchindex(identity, app.result, :fail; sync=true)
        failed = html(polling_fetchindex(identity, app.result, :fail; phase_overview=true))
        @test occursin("treebar-phase-overview", failed)
        @test occursin("data-phase-state=\"skipped\">1</td>", failed)
        @test occursin("treebar-frozen", failed)
    end
end

@testitem "Streaming phase overview survives the final frame" setup=[StreamingFixtures] tags=[:unit, :phase_overview, :streaming] begin
    using Treebars, HTMXObjects
    frames, outcome = StreamingFixtures.capture_stream() do ws
        ws_progress(ws; id="batch-stream", phase_overview=true, interval=0.001) do publish, node
            @progress node begin
                @progress "Load"
                publish(HTMXObjects.h.span("Public fragment"))
                @progress "Fit"
                nothing
            end
        end
    end
    @test outcome == (:ok, nothing)
    @test occursin("treebar-phase-overview", last(frames))
    @test occursin("data-phase-state=\"finished\">1</td>", last(frames))
    @test occursin("Public fragment", join(frames))
end

@testitem "Macro phase overview keeps completed transient counts" tags=[:unit, :phase_overview, :macro] begin
    using Treebars
    let
        root = initialize_progress!(:state; description="Batch")
        snapshots = Any[]
        @progress root "Items" for i in 1:3
            @progress "Load $i"
            push!(snapshots, only(phase_overview(root)))
            @progress "Fit"
            push!(snapshots, only(phase_overview(root)))
        end
        final = only(phase_overview(root))
        @test final.items == 3
        @test final.phases[1].label == "Phase 1"
        @test final.phases[2].label == "Fit"
        @test all(p -> p.finished == 3 && p.running == 0 && p.pending == 0, final.phases)
        @test isempty(only(root.children).children)
        @test snapshots[1].phases[1].running == 1
        @test snapshots[1].phases[2].pending == 1
        @test snapshots[4].phases[1].finished == 2
        @test snapshots[4].phases[2].running == 1
        @test snapshots[4].phases[2].finished == 1
    end
end

@testitem "Transient phase overviews respect subtree scope and input order" tags=[:unit, :phase_overview] begin
    using Treebars
    let
        root = initialize_progress!(:state; description="Batch")
        items = ProgressNode[]
        snapshots = Any[]
        for i in 1:2
            with_progress(root; description="Item $i", transient=true) do item
                push!(items, item)
                with_prepared_phases(item, (load="Load", fit="Fit")) do phases
                    @with_progress phases.load nothing
                    push!(snapshots, only(phase_overview(item)))
                    @test only(phase_overview(root)).items == i
                end
            end
        end
        @test isempty(root.children)
        @test all(s -> s.items == 1 && s.phases[1].finished == 1 &&
            s.phases[2].pending == 1, snapshots)
        total = phase_overview(root)
        @test only(total).items == 2
        @test phase_overview([items..., root]) == total
        @test phase_overview([root, items...]) == total
        @test phase_overview(items) == total
    end
end

@testitem "Prepared phase collection shapes remain compatible" tags=[:unit, :phase_overview] begin
    using Treebars
    let
        labels = ("Load", "Fit")
        @test with_prepared_phases(nothing, labels) do phases
            phases isa Tuple && length(phases) == 2
        end
        @test with_prepared_phases(nothing, collect(labels)) do phases
            phases isa Vector && length(phases) == 2
        end
        @test with_prepared_phases(nothing, (label for label in labels)) do phases
            phases isa Vector && length(phases) == 2
        end
        root = initialize_progress!(:state)
        @test with_prepared_phases(root, reshape(["A", "B", "C", "D"], 2, 2)) do phases
            size(phases) == (2, 2)
        end
        @test all(p -> p.skipped == 1, only(phase_overview(root)).phases)
    end
end

@testitem "Phase plans stay separate and labels remain eager" tags=[:unit, :phase_overview, :macro] begin
    using Treebars
    let
        root = initialize_progress!(:state; description="Batch")
        evaluations = Ref(0)
        label() = (evaluations[] += 1; "Phase")
        @test (@progress root begin
            @progress "$(label())"
            42
        end) == 42
        @test evaluations[] == 1
        @progress root begin
            @progress "Phase"
            nothing
        end
        @test length(phase_overview(root)) == 2
        # Ordinary nodes with matching descriptions are not declared phases.
        with_progress(root; description="Phase") do _
            nothing
        end
        @test length(phase_overview(root)) == 2
        with_prepared_phases(root, (first="Same", second="Same")) do phases
            @with_progress phases.first nothing
        end
        named = last(phase_overview(root))
        @test named.phases[1].finished == 1
        @test named.phases[2].skipped == 1
        @test named.phases[1].key != named.phases[2].key
        @test phase_overview(nothing) == ()
        @test with_prepared_phases(nothing, (first="A", second="B")) do phases
            all(isnothing, phases)
        end
    end
end

@testitem "Threaded macro phase counts conserve every item" tags=[:unit, :phase_overview, :concurrency] begin
    using Treebars
    let
        root = initialize_progress!(:state; description="Batch")
        @progress root Threads.@threads for i in 1:64
            @progress "Load"
            yield()
            @progress "Fit"
            yield()
        end
        result = only(phase_overview(root))
        @test result.items == 64
        @test all(p -> p.finished == 64 && p.pending == 0 && p.running == 0 &&
            p.failed == 0 && p.skipped == 0, result.phases)
    end
end
