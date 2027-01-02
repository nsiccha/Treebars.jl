# The texts a render writes in (`treebar_texts`). An explicit `texts=` wins;
# left out, the HTMXObjects answer being rendered decides. Its language, the
# `__lang__` its route's mount chain declares (`HTMXObjects.page_lang()`),
# picks the built-in texts, and the app's own texts for that language replace
# them: the `__progress_texts__` the chain declares, read through
# `HTMXObjects.page_progress_texts()` (snag an-app-s-own-pro-60ae5bae). An
# HTMXObjects before 0.1.360 has no such accessor and declares nothing there,
# and a render outside any answer writes the built-in English. Each public
# entry point resolves once and threads the value down, so one render speaks
# one language.
_page_texts() = isdefined(HTMXObjects, :page_progress_texts) ? HTMXObjects.page_progress_texts() : nothing
_texts(::Nothing) = _declared_texts(_page_texts(), _lang_texts(HTMXObjects.page_lang()))::TreebarTexts
_texts(texts::TreebarTexts) = texts
_texts(texts) = throw(ArgumentError(string(
    "texts must be a TreebarTexts, e.g. treebar_texts(:de); got ", repr(texts))))

# The texts a page declares (one `TreebarTexts`, or a tuple with one per
# language) for the language of `builtin`, or `builtin` when it declares none.
# The language stays the page's: words in another one are not used. HTMXObjects
# has checked the declaration, one text per language, before the route ran.
_declared_texts(::Nothing, builtin::TreebarTexts) = builtin
_declared_texts(own::TreebarTexts, builtin::TreebarTexts) = own.locale === builtin.locale ? own : builtin
# Read by builtins, a tuple of any length compiles nothing on the thread that
# answers the first poll.
function _declared_texts(@nospecialize(declared::Tuple), builtin::TreebarTexts)
    for i in 1:nfields(declared)
        own = getfield(declared, i)::TreebarTexts
        own.locale === builtin.locale && return own
    end
    builtin
end

# Whether a live region shows its pause/play control (`pause=`): the poller
# badge's ❚❚ and a live board's Pause. An explicit Bool wins; left out, the
# HTMXObjects answer being rendered decides, exactly as for `texts`: the
# `__progress_pause__` its route's mount chain declares, read through
# `HTMXObjects.page_progress_pause()` (`nothing` when the chain declares none).
# A chain that declares nothing, or a render outside any answer, shows the
# control. A visitor-facing app declares `__progress_pause__ = false` once on
# its root (snag visitor-apps-can-148cfaf6). Resolved once per public entry
# point and threaded down, like the texts.
function _pause(::Nothing)
    declared = HTMXObjects.page_progress_pause()
    isnothing(declared) || declared::Bool
end
_pause(pause::Bool) = pause
_pause(pause) = throw(ArgumentError(string(
    "pause must be true, false, or nothing to follow the page's `__progress_pause__`; got ", repr(pause))))

# Both renderers use the pill labels in TreebarTexts declaration order.
const _PILLS = map(filter(k -> startswith(string(k), "pill_"), Treebars._TEXT_NAMES)) do label
    status = String(chopprefix(string(label), "pill_"))
    (; status, key="show" * uppercasefirst(status), label)
end

# The words `htmx_treebar_script` writes itself — a ticking duration, the
# badge's status mirror and pause label, the freshness notes, a board item
# that ended, the board's Pause label, the duration units, and every word of a
# tree `treebarRender` draws from a client snapshot — as the JSON object it
# reads from the nearest `data-treebar-texts`. Each live region (poller
# wrapper, WebSocket frame, board) and each standalone tree carries it, but
# only when the words are not the script's own English, so English markup is
# unchanged.
const _CLIENT_TEXTS = (:running, :eta, :polling, :paused, :pause, :resume, :stale, :updated,
    :connection_lost, :updates_failing, :retrying, :ended, :board_pause, :board_resume,
    Treebars._UNIT_KEYS...,
    :done, :failed, :pending, :skipped, :reused, :reused_after, :interrupt,
    map(p -> p.label, _PILLS)..., :starting)

# The text called `name`, typed: `getfield` with a name known only at run time
# infers `Any`, and what is then called with it is chosen at run time.
_text(t::TreebarTexts, name::Symbol) = getfield(t, name)::String

# `ntuple` with a `Val` length, not `map`: over 32 or more names `map` infers
# only `Tuple`, so the `JSON.json` call became a runtime dispatch. The package
# image keeps another package's method only where a call resolved during
# precompilation leads to it, so every process compiled the encoder on its
# first render.
_client_texts_json(t::TreebarTexts) =
    JSON.json(NamedTuple{_CLIENT_TEXTS}(
        ntuple(i -> _text(t, _CLIENT_TEXTS[i]), Val(length(_CLIENT_TEXTS)))))
const _EN_CLIENT_TEXTS_JSON = _client_texts_json(_EN_TEXTS)

# The `data-treebar-texts` value for `t`, or `nothing` (no attribute) for the
# script's own English.
_client_texts_attr(t::TreebarTexts) =
    (json = _client_texts_json(t); json == _EN_CLIENT_TEXTS_JSON ? nothing : json)

# A standalone tree's outermost element with the texts its script words need;
# an empty render stays empty.
_with_client_texts(x::Node, t::TreebarTexts) =
    (json = _client_texts_attr(t); isnothing(json) ? x : x(; data_treebar_texts=json))
_with_client_texts(x, ::TreebarTexts) = x
