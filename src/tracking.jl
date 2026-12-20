# Node-local observer storage, shared by mirrors and snapshot files. Replaced
# atomically so a counter with no observers needs only one atomic load.
abstract type _ProgressTrack end

# A node's tracks (one per observer following it): `nothing`, one `_ProgressTrack`, or a
# vector of them, replaced (never mutated) so the hooks read it with one load.
_tracks_with(old, t) = isnothing(old) ? t : old isa _ProgressTrack ? [old, t] : vcat(old, t)
function _tracks_without(old, t)
    old === t && return nothing
    old isa Vector || return old
    rest = filter(x -> x !== t, old)
    isempty(rest) && return nothing
    length(rest) == 1 ? only(rest) : rest
end
function _add_track!(holder, t)
    old = @atomic holder.track
    while true
        res = @atomicreplace holder.track old => _tracks_with(old, t)
        res.success && return nothing
        old = res.old
    end
end
function _remove_track!(holder, t)
    old = @atomic holder.track
    while true
        res = @atomicreplace holder.track old => _tracks_without(old, t)
        res.success && return nothing
        old = res.old
    end
end

_node_tracks(node::ProgressNode{<:StateProgress}) = @atomic node.impl.track
_node_tracks(node::ProgressNode) = node.children isa ThreadsafeSet ? (@atomic node.children.track) : nothing

function _find_track(node::ProgressNode, owner, ::Type{T}) where {T<:_ProgressTrack}
    tracks = _node_tracks(node)
    tracks isa T && return _track_owner(tracks) === owner ? tracks : nothing
    tracks isa Vector || return nothing
    for t in tracks
        t isa T && _track_owner(t) === owner && return t
    end
    nothing
end

_children_lock(node) = node.children isa ThreadsafeSet ? node.children.lock : nothing
_lock_children(node) = (l = _children_lock(node); isnothing(l) || lock(l); l)
_unlock_children(l) = isnothing(l) || unlock(l)
# A snapshot of `node`'s children; no allocation for a leaf, the common case
# when a finished item leaves the tree.
function _mirrored_children(node)
    kids = node.children
    kids isa ThreadsafeSet || return ProgressNode[]
    # `collect(ProgressNode, …)`, not `collect(…)`: for an abstractly typed node
    # the latter compiles `similar(::UnitRange, ::Type, …)`, which a package
    # loaded later can invalidate (CategoricalArrays does; todo `1w372fb`).
    @lock kids.lock isempty(kids.inner) ? _NO_CHILDREN : collect(ProgressNode, kids.inner)
end
const _NO_CHILDREN = ProgressNode[]

# Removing an edge and stopping observation must agree about who releases
# the child. The parent set is locked. Only the last reference needs the
# child's lock: taking it on every removal can deadlock on opposite edges
# of a cycle. Never hold the observer's spin lock while taking another lock.
function _drop_edge!(owner, parent, node::ProgressNode)
    t = _track_for(node, owner)
    isnothing(t) && return nothing
    handled = @lock owner.spin begin
        if !(@atomic owner.open)
            true
        elseif t.refs > 1
            _unref!(owner, parent, t, node)
            true
        else
            false
        end
    end
    if !handled
        held = _lock_children(node)
        try
            t = _track_for(node, owner)
            isnothing(t) && return nothing
            gone = @lock owner.spin begin
                (@atomic owner.open) && _unref!(owner, parent, t, node)
            end
            if gone
                _detach_track!(node, t)
                for child in _observed_children(owner, node)
                    # Descendants lose a reference, but their own edges have
                    # not been removed from the tree.
                    child isa ProgressNode && _drop_edge!(owner, nothing, child)
                end
                return nothing
            end
        finally
            _unlock_children(held)
        end
    end
    # Another edge still holds this node (possibly inside a detached cycle),
    # or shutdown has taken over. Remember it weakly until the final walk.
    # This runs inside the parent's lock, before shutdown can pass that parent.
    owner.unwatch[t] = nothing
    nothing
end

function _detach_track!(node, t)
    @atomic t.node = nothing
    node.impl isa StateProgress && _remove_track!(node.impl, t)
    node.children isa ThreadsafeSet && _remove_track!(node.children, t)
    nothing
end

# After closing admission, remove exactly this observer's tracks. Capture
# children and drop their parent's track under the same lock. A concurrent
# detach therefore either leaves the child on the stack or queues it below.
# Reuse one identity set across batches for shared subtrees and cycles.
function _unwatch!(owner, root::ProgressNode)
    seen = Base.IdSet{ProgressNode}()
    stack = ProgressNode[root]
    while true
        while !isempty(stack)
            node = pop!(stack)
            _first_seen!(seen, node) || continue
            held = _lock_children(node)
            try
                t = _track_for(node, owner)
                isnothing(t) || _detach_track!(node, t)
                for child in _observed_children(owner, node)
                    child isa ProgressNode && push!(stack, child)
                end
            finally
                _unlock_children(held)
            end
        end
        lock(owner.unwatch) do
            for (t, _) in owner.unwatch
                node = @atomic t.node
                isnothing(node) || push!(stack, node)
            end
            empty!(owner.unwatch)
        end
        isempty(stack) && break
    end
    nothing
end

# Structural hooks run inside the children lock; they only update tracking.
_tracked_append(ts::Vector, x) = foreach(t -> _tracked_append(t, x), ts)
_tracked_remove(ts::Vector, x) = foreach(t -> _tracked_remove(t, x), ts)

# State hooks run outside node/children locks, so a due observer may render.
@inline function _progress_changed(sp::StateProgress)
    tracks = @atomic :acquire sp.track
    isnothing(tracks) || _tracks_changed(tracks)
    nothing
end
_progress_changed(::Any) = nothing
_tracks_changed(t::_ProgressTrack) = _track_changed(t)
function _tracks_changed(ts::Vector)
    # Sample the clock once even when many observers follow this node. Keep
    # homogeneous vectors concrete so their tight loop needs no dispatch.
    tick = time_ns()
    for t in ts
        _track_changed(t, tick)
    end
    nothing
end
