# [Live diagnostics](@id live-diagnostics)

The [Metropolis example](https://github.com/JuliaBayes/MCMCProgress.jl/blob/main/examples/diagnostics.jl)
runs one random-walk chain per task. It displays each chain's draw count and acceptance rate.
The same approach works for other sampler statistics, such as a count of NUTS divergences.

## Record statistics in the sampler

Each chain tracks how many draws were taken and how many proposals were accepted.
After each draw, the sampling task writes both counts under that chain's lock, then
calls [`advance!`](@ref). If you want the rate to exclude warmup, you should reset 
the counts after warmup.

## Read the counts for display

Pass a zero-argument function to [`progress`](@ref MCMCProgress.progress) as `diagnostics`.
The function in the example reads both counts under the same lock used to write them.
It returns `missing` for the acceptance rate until the first draw was stored in the chain.

```julia
diagnostics = () -> map(eachindex(counts)) do chain
    lock(locks[chain]) do
        n, accepted = counts[chain]
        return (draws=n, acceptance=n == 0 ? missing : accepted / n)
    end
end
```

The function should return a named tuple per chain in chain order, using a tuple or vector.
The TermBackend will display the field names and values below the bars, while PlainTextBackend 
includes them in progress updates and final summaries. No diagnostics will be shown if you 
return an empty named tuple. Custom backends can read `snapshot.diagnostics`.

The refresh task calls the function during sampling, and the task that called
`progress` calls said function once more for the final display. No progress locks are held 
during either call.

A shallow copy of a returned vector is made and shared by the snapshot with all backends.
Make sure to return a vector that remains stable during the copy, and copy mutable field values
that the sampler may change while backends read them.

Progress and diagnostics may reflect different draws in a refresh, so it's a good idea to include 
the draw count (denominator) used for a rate.

## Handling callback failures

If the function throws during refresh, the display stops but sampling continues.
The error is logged immediately and rethrown when `progress` ends. A failed final
call still cleans up displays with a progress snapshot without diagnostics. If
sampling throws, its original exception takes precedence and display errors are logged.
