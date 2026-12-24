using TreebarsWeb

begin
    TreebarsWeb.terminate()
    Threads.nthreads() < 2 && @warn "TreebarsWeb needs at least 2 threads for async progress. Start with: julia -t2 --project ..."
    port = length(ARGS) >= 1 ? parse(Int, ARGS[1]) : 8098
    # Reachable from this machine only; TREEBARS_WEB_HOST=0.0.0.0 opens the demo
    # to other machines.
    host = get(ENV, "TREEBARS_WEB_HOST", "127.0.0.1")
    TreebarsWeb.serve(; host, revise=nothing, port, async=true)
end
