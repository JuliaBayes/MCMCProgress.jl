# 0.3.0

## Breaking changes

MCMCProgress no longer comes with a default display, so omitting `backend` is now the same as passing `backend=()`.
With that, `MCMCProgress.set_backend!` has been removed; picking and setting default backends is up to packages that use MCMCProgress.

# 0.2.2

Progress bars emitted by `ProgressLoggingBackend` will now be displayed in the terminal.
This is because `ProgressLoggingBackend` now sends logs to `TerminalLogger` if the default logger doesn't display progress bars.

# 0.2.1

Remove flickering in TermBackend when the terminal window is resized.

# 0.2.0

## Breaking changes

Passing `backend=nothing` is no longer supported.
Omit the `backend` argument to use the default, and pass `backend=()` to skip the progress display altogether.

## Other changes

ProgressLogging skips determinate updates smaller than half a percentage point to reduce log traffic.
It still reports when a phase opens, closes, or transitions to or from 100%.

# 0.1.0

Initial release with a common interface for reporting MCMC progress across chains and phases, and plain text, Term.jl, and ProgressLogging.jl display backends.
