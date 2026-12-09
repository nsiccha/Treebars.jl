# The plain snapshot `window.treebarRender` (in `htmx_treebar_script`) draws:
# for each node the HTML renderer would show, in the order it would show
# them, the fields that renderer reads. A static page's Web Worker builds the
# same shape itself; this is its one Julia definition, and Treebars' tests
# render one set of trees both ways and compare the bytes. Keys:
#
#   description  the node's label ("" for none)
#   N, i         a determinate node's total and position (both absent: no bar)
#   message      its running message, in the texts' language (absent: none)
#   status       pending | running | finished | failed | skipped | reused
#   elapsed_ms   its duration in whole milliseconds; absent while pending, and
#                on a reused node that was never entered (it shows "reused")
#   interrupt    true while an interrupt request is pending
#   annotation   true on a label line, which shows no duration
#   children     the children to show; absent when the node has none. Present
#                but empty, it shows the "Starting..." placeholder (or the
#                node's message) unless the node has ended.
#
# Like the HTML renderer, the walk hoists the children of hidden and bare
# wrapper nodes and shows a node reachable twice in the tree only once.
_client_snapshot(node::ProgressNode, t::TreebarTexts=_EN_TEXTS) =
    _client_snapshot(node, t, _DisplayTraversal())

function _client_snapshot(node::ProgressNode{<:StateProgress}, t::TreebarTexts, walk::_DisplayTraversal)
    sp = node.impl
    snap = lock(sp.lock) do
        d = OrderedDict{String,Any}("description" => sp.description)
        isnothing(sp.N) || (d["N"] = sp.N; d["i"] = sp.i)
        _isempty_text(sp.message) || (d["message"] = _note_text(sp.message, t))
        status = _status_string(sp)
        d["status"] = status
        status == "pending" || (status == "reused" && isnothing(sp.started_at)) ||
            (d["elapsed_ms"] = value(duration(sp)))
        d
    end
    _shows_interrupt_request(node) && (snap["interrupt"] = true)
    get(node.meta, :annotation, false) === true && (snap["annotation"] = true)
    if !isempty(node.children)
        children, found = _displayed_children(node, walk)
        # Every child already shown elsewhere in this tree: the HTML renderer
        # writes no children section, exactly as for a node with none.
        isempty(children) && found ||
            (snap["children"] = Any[_client_snapshot(c, t, walk) for c in children])
    end
    snap
end

_client_snapshot(node::ProgressNode, ::TreebarTexts, ::_DisplayTraversal) = throw(ArgumentError(
    "a client snapshot needs the :state backend, got a $(typeof(node.impl)) node"))
