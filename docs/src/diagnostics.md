# [Live diagnostics](@id live-diagnostics)

The [Metropolis example](https://github.com/JuliaBayes/MCMCProgress.jl/blob/main/examples/diagnostics.jl)
runs one random-walk chain per task. It displays each chain's draw count and acceptance rate.
The same approach works for other sampler statistics, such as a count of NUTS divergences.

## Record statistics in the sampler

Each chain tracks how many draws it has taken and how many proposals it has accepted.
After each draw, the sampling task writes both counts under that chain's lock, then
calls [`advance!`](@ref). Reset the counts after warmup if the rate should exclude warmup.

## Read the counts for display

Pass a zero-argument function to [`progress`](@ref MCMCProgress.progress) as `diagnostics`.
The example's function reads both counts under the same lock used to write them.
It returns `missing` for the acceptance rate until the chain takes its first draw.

```julia
diagnostics = () -> map(eachindex(counts)) do chain
    lock(locks[chain]) do
        n, accepted = counts[chain]
        return (draws=n, acceptance=n == 0 ? missing : accepted / n)
    end
end
```

Return one named tuple per chain in chain order, using a tuple or vector. Term shows
the field names and values below the bars. Plain text includes them in progress
updates and final summaries. An empty named tuple hides a chain's diagnostics.
Custom backends can read `snapshot.diagnostics`.

The refresh task calls the function during sampling. The task that called
`progress` calls it once more for the final display. MCMCProgress holds no
progress locks during either call.

MCMCProgress makes a shallow copy of a returned vector and shares the snapshot
with all backends. Return a vector that remains stable during the copy. Copy
mutable field values that the sampler may change while backends read them.

Progress and diagnostics may reflect different draws in a refresh. Include the
draw count used for a rate so readers can see its denominator.

## Handling callback failures

If the function throws during refresh, the display stops but sampling continues.
The error is logged immediately and rethrown when `progress` ends. A failed final
call still cleans up displays with a progress snapshot without diagnostics. If
sampling throws, its original exception takes precedence and display errors are logged.
