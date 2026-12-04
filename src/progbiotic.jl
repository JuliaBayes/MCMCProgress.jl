"""
    ProgbioticBackend(theme=nothing) <: AbstractBackend

An experimental backend that draws one progress bar per chain with the columns of
[Progbiotic.jl](https://github.com/impact-basin/Progbiotic.jl), each bar showing
the phase its chain is in. Requires `using Progbiotic`, which needs Julia 1.13 or
later.

`theme` is a `Progbiotic.Theme`, such as `Progbiotic.OCEAN`. With `nothing`,
Progbiotic's `AMBER` theme is used.

Progbiotic's own drawing task is never started: the bars are drawn by the run's
refresh task, like every other backend.
"""
struct ProgbioticBackend{T} <: AbstractBackend
    theme::T

    ProgbioticBackend{T}(theme) where {T} = new{T}(theme)
end

ProgbioticBackend(theme=nothing) = ProgbioticBackend{typeof(theme)}(theme)

backend_package(::ProgbioticBackend) = "Progbiotic"
