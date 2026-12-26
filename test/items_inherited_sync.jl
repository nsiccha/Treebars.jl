using TestItemRunner

# A poll syncs with nothing but its own element. `hx-sync` is inherited, so a
# poller inside an element that orders its requests took part in that order:
# under `this:replace` every tick aborted the poll still out, and the element's
# own request with it (snag put-a-poller-ren-526c67c3).

@testitem "Polling elements do not inherit hx-sync" setup=[TreebarsTestImports] tags=[:unit, :polling] begin
    let
    html(x) = repr(MIME"text/html"(), x)
    ext = Base.get_extension(Treebars, :HTMXObjectsExt)
    job = initialize_progress!(:state; description="Job", N=2)
    start_progress!(job)
    running = html(ext._polling_running(job; label="Job", poll_url="/poll",
        poll_interval="200ms", cancel_url="/stop"))
    # On the polling element, not on the wrapper: a finished poller keeps the
    # wrapper around the result, whose own controls follow the page's rule.
    @test occursin(r"<div class=\"treebar-poller-inner\"[^>]* hx-sync=\"unset\"", running)
    @test count("hx-sync", running) == 1
    finalize_progress!(job)
    done = html(ext._polling_wrap(ext._polling_inner_done("result"); terminal=true))
    @test !occursin("hx-sync", done)

    entries = [(; key=1, label="one", state=:running, elapsed_ms=10)]
    board = html(htmx_render_board(entries; poll_url="/jobs"))
    @test occursin(r"<div class=\"treebar-board-poll\"[^>]* hx-sync=\"unset\"", board)
    @test count("hx-sync", board) == 1
    @test !occursin("hx-sync", html(htmx_render_board(entries; live=true)))
    end
end

@testitem "Polls slower than their tick land inside an element with hx-sync (browser)" setup=[BrowserFixtures, TreebarsTestImports] tags=[:unit, :polling] begin
    let
    # Real htmx sends, queues and aborts the requests; only XMLHttpRequest is
    # replaced, by one that answers after 450 ms in Chrome's virtual time, so
    # each answer takes longer than the 200 ms tick. Each region of the page
    # stands for an element whose requests follow one `hx-sync` rule.
    if !browser_tests_enabled()
        @test_skip true
    else
        html(x) = repr(MIME"text/html"(), x)
        ext = Base.get_extension(Treebars, :HTMXObjectsExt)
        job = initialize_progress!(:state; description="Job", N=10)
        start_progress!(job)
        poller(name) = html(ext._polling_running(job; label="Background job",
            poll_url="/poll/$name", poll_interval="200ms", cancel_url=""))
        result(name) = html(ext._polling_wrap(ext._polling_inner_done(h.p("result of $name")); terminal=true))
        board(state) = html(htmx_render_board([(; key=1, label="one", state, elapsed_ms=10)];
            id="board", poll_url="/poll/board", poll_interval="200ms"))
        # `slow-…` only polls. In `change-…` the reader changes an input while
        # the poller runs, so the region asks for another result.
        rules = ("replace", "drop", "abort", "queue")
        names = [string(kind, "-", rule) for kind in ("slow", "change") for rule in rules]
        body = h.div(
            [h.div(id=name, hx_sync="this:" * last(split(name, '-')))(Raw(poller(name))) for name in names]...,
            h.div(id="slot-board", hx_sync="this:replace")(Raw(board(:running))))
        templates = [
            [h.template(id="running-$name")(Raw(poller(name))) for name in names]...,
            [h.template(id="done-$name")(Raw(result(name))) for name in names]...,
            h.template(id="running-board")(Raw(board(:running))),
            h.template(id="done-board")(Raw(board(:done)))]
        driver = raw"""
        var stats = {};
        function of(name){ return stats[name] = stats[name] || {polls: 0, aborted: 0, asks: 0, asksAborted: 0}; }
        function tpl(id){ return document.getElementById(id).innerHTML; }
        function FakeXhr(){ this.upload = {addEventListener: function(){}}; this.status = 0; this.response = ''; }
        FakeXhr.prototype = {
            overrideMimeType: function(){}, setRequestHeader: function(){}, addEventListener: function(){},
            getAllResponseHeaders: function(){ return ''; },
            getResponseHeader: function(){ return null; },
            open: function(verb, url){
                var m = /\/(poll|view)\/([\w-]+)/.exec(url);
                this.poll = m[1] === 'poll'; this.name = m[2];
            },
            send: function(){
                var x = this, s = of(this.name);
                if (this.poll) s.polls += 1; else s.asks += 1;
                this.timer = setTimeout(function(){
                    // The operation behind every poller ends at 2.5 s.
                    x.status = 200;
                    x.response = x.poll ? tpl((performance.now() >= 2500 ? 'done-' : 'running-') + x.name) :
                        '<p>changed result of ' + x.name + '</p>';
                    x.onload();
                }, 450);
            },
            abort: function(){
                clearTimeout(this.timer);
                var s = of(this.name);
                if (this.poll) s.aborted += 1; else s.asksAborted += 1;
                this.onabort();
            }
        };
        window.XMLHttpRequest = FakeXhr;
        document.querySelectorAll('[id^="change-"]').forEach(function(region){
            setTimeout(function(){
                htmx.ajax('GET', '/view/' + region.id, {source: region, target: region, swap: 'innerHTML'});
            }, 1300);
        });
        setTimeout(function(){
            document.querySelectorAll('[id^="slow-"], [id^="change-"]').forEach(function(region){
                var p = region.querySelector('p');
                of(region.id).shows = region.querySelector('.treebar-poller-inner') ? 'running' : p ? p.textContent : '';
            });
            of('board').shows = document.querySelector('#board .treebar-board-item').dataset.treebarState;
            var out = document.createElement('pre'); out.id = 'sync-result';
            out.textContent = htmx.version + '\n' + Object.keys(stats).map(function(name){
                var s = stats[name];
                return [name, s.polls, s.aborted, s.asks, s.asksAborted, s.shows].join('|');
            }).join('\n');
            document.body.appendChild(out);
        }, 6000);
        """
        dom = treebar_dom(driver, body, templates...; budget_ms=7000, with_htmx=true)
        found = match(r"<pre id=\"sync-result\">([^<]*)</pre>", dom)
        @test found !== nothing
        lines = found === nothing ? ["missing"] : split(found[1], '\n')
        @test lines[1] == EXPECTED_HTMX_VERSION
        rows = Dict(first(r) => r[2:end] for r in split.(lines[2:end], '|'))
        number(name, i) = parse(Int, rows[name][i])
        shows(name) = rows[name][5]
        for rule in rules
            # Every poll is answered, so the finished result replaces the poller.
            name = "slow-$rule"
            @test shows(name) == "result of $name"
            @test number(name, 1) >= 3
            @test number(name, 2) == 0
            # The region's own request is sent and answered once, whether or
            # not a poll is out, and its answer stays.
            name = "change-$rule"
            @test shows(name) == "changed result of $name"
            @test number(name, 2) == 0
            @test rows[name][3:4] == ["1", "0"]
        end
        @test shows("board") == "done"
        @test number("board", 2) == 0
        finalize_progress!(job)
    end
    end
end
