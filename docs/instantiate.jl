# Instantiate the committed, portable docs pins on every supported Julia.
using Pkg
Pkg.activate(@__DIR__)
Pkg.instantiate()
