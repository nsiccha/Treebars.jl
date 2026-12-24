# The lint that all our documentation sites share, from the DocsFits commit that
# Project.toml pins. It needs no installed package: `julia docs/lint.jl`.
using Downloads, TOML
include("pages.jl")
let commit = TOML.parsefile(joinpath(@__DIR__, "Project.toml"))["sources"]["DocsFits"]["rev"]
    include(Downloads.download("https://raw.githubusercontent.com/nsiccha/DocsFits.jl/$commit/src/Lint.jl"))
end
Lint.lint_docs(@__DIR__, pages; figure="fit_figure(", bold=false, count_code=true,
    example_contains=["<details><summary>Environment and commands</summary>"])
