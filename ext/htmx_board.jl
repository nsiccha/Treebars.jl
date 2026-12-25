# --- Keyed board ---------------------------------------------------------------
#
# A board is a keyed, changing collection of progress trees (a "running jobs"
# list). The server always renders the FULL current list; the client script
# (`htmx_treebar_script`) reconciles it into the live board by
# `data-treebar-key`, so each `.treebar-board-item` wrapper — and the UI state on
# it — persists while only its content is replaced. See `htmx_render_board` in
# src/interface.jl for the entry contract.

const _BOARD_STATES = (:queued, :running, :done, :failed)

# An entry as the board draws it. The type of an entry follows the job's values
# and the type of its node, and the type of a list whether it is empty or mixed.
# Drawn as they come, each new type would compile the whole board on the thread
# answering the poll; read into this one type first, it compiles nothing.
struct _BoardItem
    key::String
    label::String
    state::Symbol
    ms::Int
    node::Any
    href::Union{Nothing,String}
    meta::Vector{Pair{String,Any}}
end

# Entries are NamedTuples by contract; any object with the same properties works.
# `isdefined` and `getfield` are builtins: they compile nothing for a new type.
_board_get(@nospecialize(entry), name::Symbol, @nospecialize(default)) =
    hasproperty(entry, name) ? getproperty(entry, name) : default
_board_get(@nospecialize(entry::NamedTuple), name::Symbol, @nospecialize(default)) =
    isdefined(entry, name) ? getfield(entry, name) : default

# `meta` is a NamedTuple / Dict of label => value, or any iterable of Pairs.
_board_meta_pairs(meta::AbstractDict) = Pair{String,Any}[Pair{String,Any}(string(k), v) for (k, v) in meta]
_board_meta_pairs(::Nothing) = Pair{String,Any}[]
_board_meta_pairs(meta) = Pair{String,Any}[Pair{String,Any}(string(first(p)), last(p)) for p in meta]
_board_meta_pairs(@nospecialize(meta::NamedTuple)) = _board_meta_pairs(Treebars._named_values(meta))

# `string(::Int)`, for a job's number as its key, is in the package image only
# through a call resolved here.
_board_text(@nospecialize(v)) = v isa Int ? string(v) : string(v)::String

_board_key(@nospecialize(entry)) = _board_text(_board_field(entry, :key))
# A required property: a missing one is the error `entry.name` gives.
_board_field(@nospecialize(entry), name::Symbol) = getproperty(entry, name)
_board_field(@nospecialize(entry::NamedTuple), name::Symbol) = getfield(entry, name)

function _BoardItem(@nospecialize(entry))
    given = _board_field(entry, :state)
    state = Symbol(given)::Symbol
    state in _BOARD_STATES || throw(ArgumentError(
        "board entry state must be one of $(_BOARD_STATES) (got $(repr(given)))"))
    href = _board_get(entry, :href, nothing)
    _BoardItem(_board_key(entry), _board_text(_board_field(entry, :label)), state,
        _board_ms(_board_get(entry, :elapsed_ms, 0))::Int, _board_get(entry, :node, nothing),
        isnothing(href) ? nothing : _board_text(href),
        _board_meta_pairs(_board_get(entry, :meta, nothing))::Vector{Pair{String,Any}})
end

_board_blank(@nospecialize(v)) = v === nothing || v === missing || (v isa AbstractString && isempty(v))
_board_value(@nospecialize(v)) = v isa Node || v isa AbstractString ? v : _board_text(v)

_board_ms(::Nothing) = 0
_board_ms(ms::Real) = isfinite(ms) ? max(0, round(Int, ms)) : 0
_board_ms(p::Dates.Period) = max(0, Dates.value(convert(Millisecond, p)))

# Header duration. The same `.treebar-duration` contract as a tree node, so a
# running item ticks locally between updates through the existing ticker; the
# extra class lets the reconciler find the header span when it ends an item.
# A queued item reads like a pending node — no clock, just its queue position.
function _board_duration_span(state::Symbol, ms::Int, position::Union{Nothing,String}, t::TreebarTexts)
    d = _duration_text(Millisecond(ms), t)
    cls = "treebar-duration treebar-board-duration"
    if state === :queued
        text = " — " * (isnothing(position) ? t.queued : _fill_text(t.queued_position; position))
        return h.span(class=cls, data_treebar_status="pending")(text)
    end
    status, text = state === :running ? ("running", " — " * _fill_text(t.running; elapsed=d)) :
                   state === :done    ? ("finished", " — " * _fill_text(t.done; elapsed=d)) :
                                        ("failed", " — " * _fill_text(t.failed; elapsed=d))
    h.span(class=cls, data_treebar_status=status, data_elapsed_ms=string(ms))(text)
end

# The tree collapses under the item header. `scoped=false`: the item wrapper
# carries the data-show-* pill state, like `.treebar-poller` does. A terminal
# item's tree is frozen, so a node it still holds as "running" does not tick.
function _board_tree(@nospecialize(node), t::TreebarTexts; open::Bool, frozen::Bool)
    body = Any[h.summary(t.progress),
        node isa ProgressNode ? _htmx_render(node, t; scoped=false) : node]
    cls = frozen ? "treebar-board-tree treebar-frozen" : "treebar-board-tree"
    open ? h.details(class=cls, open=true)(body) : h.details(class=cls)(body)
end

function _board_item(item::_BoardItem, t::TreebarTexts; expanded::Bool)
    (; state, ms, node, href, label) = item
    # `position` is the queue position a queued item's state text shows; it is
    # not repeated as a meta item.
    position = nothing
    shown = Node[]
    for (k, v) in item.meta
        if k == "position"
            position = _board_blank(v) ? nothing : _board_text(v)
            continue
        end
        _board_blank(v) && continue
        push!(shown, h.span(class="treebar-board-meta-item")(Any[
            h.span(class="treebar-board-meta-key")(k), " ", _board_value(v)]))
    end
    over = state in (:done, :failed)
    # No box for the tree of an item that is over and shows nothing in it, as
    # below a polled result. An item still going keeps its box for later steps.
    boxed = !isnothing(node) &&
        !(over && node isa ProgressNode && _displays_nothing(node, false))
    label_node = isnothing(href) ?
        h.strong(class="treebar-board-label")(label) :
        h.a(class="treebar-board-label", href=href)(label)
    h.div(; class="treebar-board-item",
        data_treebar_key=item.key,
        data_treebar_state=string(state),
        data_open=expanded ? "1" : "0",
        _PILL_DEFAULTS...)(
        h.div(class="treebar-board-item-content")(
            h.div(class="treebar-board-item-header")(
                label_node,
                _board_duration_span(state, ms, position, t),
                isempty(shown) ? "" : h.div(class="treebar-board-meta")(shown),
            ),
            boxed ? _board_tree(node, t; open=expanded, frozen=over) : "",
        ),
    )
end

# Board-level Pause: toggles data-paused on the board; the script then cancels
# its poll requests, drops pushed frames, freezes its clocks and holds lingering
# items — the `.treebar-pause` mechanism, keyed on the board.
_board_pause_button(t::TreebarTexts) = h.button(class="treebar-board-pause", type="button",
    onclick="var b=this.closest('.treebar-board'); if(!b) return; var v=b.dataset.paused==='1'?'0':'1'; b.dataset.paused=v; this.textContent=v==='1'?$(JSON.json(t.board_resume)):$(JSON.json(t.board_pause));")(t.board_pause)

function _board_count(items::Vector{_BoardItem}, t::TreebarTexts)
    n_running = count(e -> e.state === :running, items)
    n_queued = count(e -> e.state === :queued, items)
    text = n_queued == 0 ? _fill_text(t.board_running; running=n_running) :
        _fill_text(t.board_running_queued; running=n_running, queued=n_queued)
    h.span(class="treebar-board-count", data_running=string(n_running),
           data_queued=string(n_queued))(text)
end

function htmx_render_board(@nospecialize(entries); poll_url=nothing, poll_interval="1s",
        empty=nothing, id="treebar-board", linger_ms::Integer=3000,
        expanded::Bool=false, live::Bool=!isnothing(poll_url), phase_overview::Union{Bool,Symbol}=false,
        texts=nothing, pause=nothing)
    t = _texts(texts)
    show_pause = _pause(pause)
    # First occurrence of a key wins: the client matches items by key, so a
    # duplicate would make two DOM items fight over one identity.
    seen = Set{String}()
    items = _BoardItem[]
    # `svec` is a builtin: a list of a new type is read without compiling its
    # `iterate`.
    for entry in Core.svec(entries...)
        key = _board_key(entry)
        key in seen && continue
        push!(seen, key)
        push!(items, _BoardItem(entry))
    end
    _board(items, t; poll_url=isnothing(poll_url) ? nothing : string(poll_url)::String,
        poll_interval=string(poll_interval)::String, empty=something(empty, t.no_jobs),
        id=string(id)::String, linger_ms=Int(linger_ms), expanded, live, phase_overview, show_pause)
end

function _board(items::Vector{_BoardItem}, t::TreebarTexts; poll_url::Union{Nothing,String},
        poll_interval::String, @nospecialize(empty), id::String, linger_ms::Int,
        expanded::Bool, live::Bool, phase_overview::Union{Bool,Symbol}, show_pause::Bool)
    # The poll element's hx-target/hx-select describe the no-script fallback
    # (replace the whole board); with `htmx_treebar_script` loaded, the
    # `htmx:beforeSwap` hook hands the response to the keyed reconciler instead.
    # `hx-sync="unset"`: a poll does not take part in the request order of the
    # element the board stands in (see `_polling_inner_running`).
    poller = isnothing(poll_url) ? "" :
        h.div(class="treebar-board-poll",
            hx_get=poll_url,
            hx_trigger="every $poll_interval",
            hx_sync="unset",
            hx_target="closest .treebar-board",
            hx_swap="outerHTML",
            hx_select="#$(id)")()
    empty_node = isempty(items) ?
        h.p(class="treebar-board-empty")(Any[empty]) :
        h.p(class="treebar-board-empty", hidden=true)(Any[empty])
    h.div(class="treebar-board", id=id, data_paused="0",
          data_treebar_linger_ms=string(linger_ms), data_treebar_texts=_client_texts_attr(t))(
        h.div(class="treebar-board-header")(
            _board_count(items, t),
            live ? _freshness_span() : "",
            (live && show_pause) ? _board_pause_button(t) : "",
        ),
        Treebars._overview_enabled(phase_overview) ? _phase_overview_html(
            ProgressNode[item.node for item in items if item.node isa ProgressNode], phase_overview, t; board=true) : "",
        h.div(class="treebar-board-list")(Node[_board_item(item, t; expanded) for item in items]),
        empty_node,
        poller,
    )
end

htmx_ws_render_board(@nospecialize(entries); kwargs...) =
    node_to_html(htmx_render_board(entries; live=true, kwargs..., poll_url=nothing))

# The texts and the pause control are resolved once, in the route's task, for
# every frame.
function ws_board(ws::WebSocket, entries; interval=1.0, until=() -> false, texts=nothing, pause=nothing, kwargs...)
    t = _texts(texts)
    show_pause = _pause(pause)
    while true
        stop = until()
        frame = htmx_ws_render_board(entries(); texts=t, pause=show_pause, kwargs...)
        (_send_frame(ws, frame) && !stop) || break
        sleep(interval)
    end
    nothing
end
