# Web reference

Treebars activates its HTML renderers and both forms of
[`polling_fetchindex`](@ref) when `HTMXObjects` and `HTTP` are loaded.
HTMXObjects loads HTTP and re-exports it. For the text-only
`ws_progress(ws, node)` observer, HTTP alone suffices.
The [monitoring guide](monitoring.md) describes how views relate to the work
that owns a progress tree.

## HTML trees

```@docs
htmx_render
htmx_render_children
htmx_treebar_styles
htmx_treebar_script
```

## Polling and WebSockets

Suppose `report` is an indexed property that returns rows for a given year.
Both handlers receive the finished rows in a `do` block. For HTTP, return
the fragment and have `poll_url` call the same handler for the same year.
For a WebSocket route, pass `__ws__` as `ws` and give the page's target
element the id `report-size`.

```@example polling
using Treebars
using HTMXObjects: HTTP, h

function poll_report(report, year, poll_url)
    polling_fetchindex(report, year; poll_url) do rows
        h.p("$(length(rows)) rows")
    end
end

function stream_report(ws, report, year)
    polling_fetchindex(ws, report, year; id="report-size") do rows
        h.p("$(length(rows)) rows")
    end
end
nothing # hide
```

If the report fails, `poll_report` returns an error article with the progress
tree open below it. For an error the visitor can correct, such as a year
without data, the message alone may be enough. `show_failed_progress` decides
that for each error. Here the report throws a `DomainError` for such a year.

```@example polling
using HTMXObjects: unwrap_error

function poll_checked_report(report, year, poll_url)
    show_failed_progress(err, ctx) = !(unwrap_error(err) isa DomainError)
    polling_fetchindex(report, year; poll_url, show_failed_progress) do rows
        h.p("$(length(rows)) rows")
    end
end
nothing # hide
```

To handle the exception yourself, add `keep_progress=false` or `sync=true`
to the HTTP `polling_fetchindex` call. With `stream_report` the exception
always reaches the caller.

```@docs
polling_fetchindex
ws_progress
htmx_ws_render
htmx_ws_progress
```

## Pages without a Julia server

Whenever a Web Worker reports progress, call
`treebarRender('progress', snapshot)` on the page. The snapshot's keys are
listed under [`htmx_treebar_script`](@ref).

On an `htmx()` page built with Treebars loaded and the default
`treebars_assets=true`, HTMXObjects 0.1.260 and later include both assets
in the static export. With `scripts=:after_paint`, put
`<div id="progress" class="treebar-ws-frame"></div>` in the initial markup
so the loader sees it, then start the worker inside `htmxoReady(...)`.

For a standalone page, include [`htmx_treebar_styles`](@ref) and
[`htmx_treebar_script`](@ref) once in the page head. A plain target also
works here. The first call creates the frame inside it.

An empty frame starts with pending and failed rows visible. Use the pills
to show finished, skipped or reused rows. An existing frame keeps explicit
visibility settings and any language supplied by [`htmx_ws_render`](@ref).
Later snapshots replace the tree inside the frame and keep the viewer's choices.

## Job boards

```@docs
htmx_render_board
htmx_ws_render_board
ws_board
```

## Language and messages

```@docs
TreebarTexts
treebar_texts
TreebarNotes
TreebarNote
treebar_notes
treebar_note
```

Set an app's own words once, on its root struct. Every tree, poller and job
board on its pages then uses them:

```@example words
using Treebars
using HTMXObjects: @htmx

@htmx struct App
    __progress_texts__ = treebar_texts(:en; polling="Calculating")
end
nothing # hide
```

The words count for the language they are written in, and the page's language
(`__lang__`) picks the language. For an app in several languages, declare a
tuple with one `treebar_texts` each. This needs an HTMXObjects that provides
`HTMXObjects.page_progress_texts()`.

A package can declare messages independently of their display language.
Text output uses English; HTML selects its language at render time.

```@example notes
using Treebars
notes = treebar_notes(
    en=(loaded="Loaded {size}",),
    de=(loaded="{size} geladen",),
)
tree = with_progress(:state; description="Input") do p
    update_progress!(p, notes(:loaded; size=ByteSize(4096)))
    p
end
println(render_text(tree))
```
