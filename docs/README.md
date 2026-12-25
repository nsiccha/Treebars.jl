# Documentation

The site has four navigation groups, in this order.

| Group | Page | Purpose |
| --- | --- | --- |
| Start | `src/index.md` | Install Treebars and run a complete progress example. |
| Guides | `src/instrumentation.md` | Attach counters and nested work to the intended parent. |
| Guides | `src/phases.md` | Distinguish finished, failed, reused and skipped work. |
| Guides | `src/monitoring.md` | Read a running tree through text, snapshots or a replica. |
| Examples | `src/batch.md` | Process a batch and inspect its retained phase counts. |
| Reference | `src/api.md` | Look up instrumentation, lifecycle and formatting APIs. |
| Reference | `src/observation.md` | Look up text, snapshot and mirror APIs. |
| Reference | `src/web.md` | Look up HTML, polling, WebSocket and language APIs. |

`make.jl` runs `lint.jl`, executes examples and checks exported docstrings.
The batch figure comes from AlgebraOfVega and the executed `phase_overview`.
Generated assets belong in `docs/build/` or the paths in `.gitignore`, never in
git. No fits or external datasets are needed. The example's Reproduce footer
records the build's package, Julia version and source revision.

Three parts are shared with our other documentation sites:

- The lint and the script that draws figures come from DocsFits, at the commit
  that `Project.toml` pins. `lint.jl` fetches the lint with git and needs no
  installed package.
- AlgebraOfVega writes the figure scripts into `src/public/aov/`, so the site
  loads nothing from another server.
- DocumenterVitepress supplies the template files that `src/.vitepress/` and
  `src/components/` do not have. Add a file there only to change it.

## Build

Run `julia --project=docs docs/instantiate.jl`, then
`julia --project=docs docs/make.jl`. The setup script fetches the exact public
source pins and registered versions from the committed `Manifest.toml`.
Treebars itself uses this checkout through the relative parent path.
CI uses the same commands. No GitHub token is required for dependency reads.
Move Julia source pins with the maintained `pin-deps.sh --app Treebars docs`
tool and commit the resulting project and manifest. The renderer uses the pinned NodeJS
runtime; install its npm dependencies with `--engine-strict --strict-peer-deps`.
`package-lock.json`, `node_modules/` and `build/` remain untracked.
