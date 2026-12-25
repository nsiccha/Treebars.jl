using Documenter, DocumenterVitepress, Treebars
using AlgebraOfVega: write_vitepress_head
using DocsFits: vitepress_theme_install

include("lint.jl")  # also defines `pages`

# Figures: DocsFits' script draws them, and AlgebraOfVega supplies what it loads.
# Both write into `src`, which Git ignores there. The site serves every script itself.
let site = joinpath(@__DIR__, "src", ".vitepress")
    vitepress_theme_install(joinpath(site, "theme"))
    write_vitepress_head(joinpath(site, "vega-head.mts"), joinpath(@__DIR__, "src", "public"); source=:vendor)
end

makedocs(
    sitename = "Treebars.jl",
    modules  = [Treebars],
    format   = DocumenterVitepress.MarkdownVitepress(
        repo = "github.com/nsiccha/Treebars.jl",
        devurl = "dev",
        devbranch = "main",
    ),
    pages = pages,
    checkdocs = :exports,
    warnonly = false,
)

# Ensure a root index.html redirect exists for when no stable version is deployed
let redirect = joinpath(@__DIR__, "build", "index.html")
    isfile(redirect) || write(redirect, """
    <!DOCTYPE html>
    <html><head>
    <meta http-equiv="refresh" content="0; url=dev/">
    </head><body>Redirecting to <a href="dev/">dev</a>...</body></html>
    """)
end

DocumenterVitepress.deploydocs(
    repo = "github.com/nsiccha/Treebars.jl",
    devbranch = "main",
    push_preview = true,
)
