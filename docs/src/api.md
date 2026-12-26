# Core reference

## Instrumentation

```@docs
@progress
@phases
@with_progress
with_progress
with_prepared_progress
with_prepared_phases
progress_map
```

## Nodes and lifecycle

```@docs
ProgressNode
StateProgress
initialize_progress!
update_progress!
prepare_progress!
start_progress!
finalize_progress!
fail_progress!
skip_progress!
reuse_progress!
add_child!
```

## State queries

```@docs
is_pending
is_running
is_finished
is_failed
is_skipped
is_reused
is_displayed
duration
eta
```

## Interrupts

```@docs
request_interrupt!
interrupt_requested
throw_if_interrupted
ProgressInterrupted
```

## Resource acquisition

```@docs
with_busy_retry
BusyRetryPolicy
ResourceBusy
ResourceAcquired
BusyRetryExhausted
```

## Formatting

```@docs
short_duration
short_string
round2
Fraction
ByteSize
```

```@example formatting
using Treebars, Dates
for value in (Millisecond(47), Second(13), Minute(2) + Second(5))
    println(value, " → ", short_duration(value))
end
for value in (1_500_000, -72_000.0, 12.0)
    println(value, " → ", short_string(value))
end
```

## Files

Use `replace_file` to write the new contents in a callback. If you already
have a complete file or symbolic link on the same filesystem, use
`replace_staged_file` to move it into place.

```@docs
replace_file
replace_staged_file
```

```@example files
using Treebars
mktempdir() do dir
    path = joinpath(dir, "result.txt")
    replace_file(tmp -> write(tmp, "first"), path)
    try
        replace_file(path) do tmp
            write(tmp, "half of the sec")
            error("the writer fails")
        end
    catch err
        println(err.msg, "; the file still holds: ", read(path, String))
    end
    staged = joinpath(dir, "ready.txt")
    write(staged, "second")
    replace_staged_file(staged, path)
    println("replaced: ", read(path, String), "; files: ", readdir(dir))
end
```
