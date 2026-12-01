"""
    ProgressLoggingBackend() <: AbstractBackend

A backend that emits
[ProgressLogging.jl](https://github.com/JuliaLogging/ProgressLogging.jl) records for phase
opens, progress updates, and closes. Requires `using ProgressLogging`.

To display progress bars in the terminal you additionally need to load `TerminalLoggers` and
`LoggingExtras`.
"""
struct ProgressLoggingBackend <: AbstractBackend end

backend_package(::ProgressLoggingBackend) = "ProgressLogging"
