# Web reference

The HTML APIs require HTMXObjects. WebSocket transport also requires HTTP.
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
