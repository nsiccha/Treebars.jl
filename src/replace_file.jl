# ──────────────────────────────────────────────────────────────────────────────
# Replacing a file in one step, for snapshot files (src/snapshot.jl) and for
# packages that keep files of their own
# ──────────────────────────────────────────────────────────────────────────────

"""
    replace_file(f, path) -> f(tmp)

Write a new version of the file `path` and put it in place in one step. `f(tmp)`
writes the complete content to the path `tmp`; when it returns, that file is
renamed over `path`.

A reader of `path` sees the old file or the new one, never a missing or a
half-written one. If `f` throws, the process dies or the rename fails, `path`
stays as it was. `mv(tmp, path; force=true)` does not promise that: on Julia
1.10 and 1.11 it removes `path` first, and it can fall back to copying.

```julia
replace_file(tmp -> write(tmp, text), path)
replace_file(path) do tmp
    open(io -> serialize(io, value), tmp, "w")
end
```

- `tmp` has the file name of `path`, so a writer that goes by the extension
  works. It lies in a temporary directory beside `path`, which on Unix only this
  user can read, and which is removed afterwards. A process that is killed
  leaves that directory, named `.replace_file_…`, behind.
- The directory of `path` must exist. `path` itself need not.
- An existing file keeps its permission bits. If `path` is a symbolic link, the
  file it points to is replaced and the link stays. To replace the link itself
  or put an existing file in place, use [`replace_staged_file`](@ref).
- On Windows a file that another handle has open cannot be replaced. The rename
  is tried again for about two seconds before its error is thrown.
- Two writers at once do not mix their contents: the last rename wins.
- The file is not flushed to the device, so a power loss or a crash of the
  operating system is not covered.
"""
function replace_file(f, path::AbstractString)
    target = islink(path) ? realpath(path) : abspath(path)
    dir = mktempdir(dirname(target); prefix=".replace_file_", cleanup=false)
    try
        tmp = joinpath(dir, basename(target))
        result = f(tmp)
        isfile(tmp) || throw(ArgumentError("replace_file: the function wrote no file at the path it was given, $(repr(tmp))"))
        isfile(target) && chmod(tmp, filemode(target) & 0o777)
        replace_staged_file(tmp, target)
        result
    finally
        rm(dir; recursive=true, force=true)
    end
end

"""
    replace_staged_file(source, destination) -> destination

Move a completed file or symbolic link over `destination` in one rename.
Stage it on the same filesystem under a separate name and close it first.
The destination directory must exist. If `destination` already exists,
readers see the old entry or the new one without a gap.

A file keeps its own permissions. A symbolic link keeps its exact text,
so a relative link can start working only after the move. If `destination`
is a link, the rename replaces the link itself. Neither link needs to resolve.
Use [`replace_file`](@ref) to write through a destination link instead.

On Windows, a busy file gets about two seconds of retries. A failed rename
throws without deleting the destination or falling back to a copy.
"""
function replace_staged_file(source::AbstractString, destination::AbstractString)
    _replace_file(source, destination, 100)
    destination
end

# rename(2) replaces the old file in one step. `Base.Filesystem.rename` would
# fall back to a copy that a reader can catch half-written. On Windows the
# rename is refused while another handle has either file open. A reader holds
# it for milliseconds, so up to `tries` tries, 20 ms apart, get past it.
function _replace_file(tmp, path, tries=5)
    for attempt in 1:tries
        err = ccall(:jl_fs_rename, Int32, (Cstring, Cstring), tmp, path)
        err == 0 && return nothing
        refused = Sys.iswindows() && err in (Base.UV_EACCES, Base.UV_EPERM, Base.UV_EBUSY)
        refused && attempt < tries || Base.uv_error("could not replace $(repr(path)) with $(repr(tmp))", err)
        # `sleep` waits on a `Timer`, which on the writer thread would last
        # until thread 1 is idle again.
        _on_snapshot_writer() ? _gc_safe_systemsleep(0.02) : sleep(0.02)
    end
end
