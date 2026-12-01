"""
    AbstractBackend

An abstract type for backends that display or log the progress of an MCMC run.

The `AbstractBackend` interface consists of five functions:

| Function        | Called                      |
|:--------------- |:--------------------------- |
| `setup`         | once, as the run starts     |
| `phase_opened`  | when a chain enters a phase |
| `phase_closed`  | when a chain leaves a phase |
| `refresh`       | on a fixed clock            |
| `teardown`      | once, as the run ends       |

`phase_opened` and `phase_closed` default to doing nothing, so the minimal implementation
consists of only `setup`, `refresh`, and `teardown`.

A backend must not throw when a chain opens a phase at any point during the run,
or when a run ends as `failed` or `interrupted`.
"""
abstract type AbstractBackend end

const BackendTuple = Tuple{Vararg{AbstractBackend}}

"""
    setup(backend, snapshot::RunSnapshot) -> handle

Turn `backend` into a handle holding whatever mutable state its display
needs. Called once, as the run starts; `snapshot` is the run's initial state,
with every chain present and no phase open yet.

Every other function in the interface is called with what `setup` returns
here, never with `backend` itself.

"""
function setup end

"""
    phase_opened(handle, chain_index::Integer, phase::PhaseSnapshot)

Called when the chain at `chain_index` opens `phase`. The default does
nothing.

`phase` is a snapshot rather than a reference into live state. Two phases on one
chain may share a name, as when a sampler runs adaptation a second time, so a
backend tells them apart by `phase.id`.
"""
phase_opened(handle, chain_index::Integer, phase::PhaseSnapshot) = nothing

"""
    phase_closed(handle, chain_index::Integer, phase::PhaseSnapshot)

Called when the chain at `chain_index` leaves `phase`. The default does
nothing.
"""
phase_closed(handle, chain_index::Integer, phase::PhaseSnapshot) = nothing

"""
    refresh(handle, snapshot::RunSnapshot)

Called on a fixed clock, independent of how fast chains report, so the
active backend can redraw from `snapshot`, the run's current state.
"""
function refresh end

"""
    teardown(handle, snapshot::RunSnapshot)

Called once, as the run ends, so the backend can release whatever `setup`
acquired. `snapshot` is the run's final state, including every chain's
outcome.
"""
function teardown end

"""
    backend_package(backend) -> Union{String,Nothing}

The name of the package whose extension must be loaded before `backend` can
be used, or `nothing` if `backend` needs no extension. A backend supplied by a
package extension overrides this method, so selecting it before its package is
loaded throws an error naming the package rather than a `MethodError` from
inside [`setup`](@ref).
"""
backend_package(::AbstractBackend) = nothing

"""
    is_loaded(backend) -> Bool

Returns `true` if the extension for `backend` is loaded or if `backend`
doesn't require an extension.
"""
is_loaded(backend::AbstractBackend) = backend_package(backend) === nothing

function _check_backend_loaded(backend::AbstractBackend)
    is_loaded(backend) && return nothing
    pkg = backend_package(backend)
    throw(
        ArgumentError(
            "extension for $(typeof(backend)) missing; load it with `using $pkg`",
        ),
    )
end

_check_backend_loaded(backends::BackendTuple) =
    (foreach(_check_backend_loaded, backends); backends)

"""
    PlainTextBackend(io::IO=stdout; now=time_ns)

This backend writes plain text progress bars to `io`. It is what
`resolve_backend` returns when no other backend is selected, and needs
no package extension.

`now` times a phase that is still open: called with no arguments, it must
return a `UInt64` count of nanoseconds, as `time_ns` does. It is not called for
a closed phase.
"""
struct PlainTextBackend{F} <: AbstractBackend
    io::IO
    now::F

    PlainTextBackend{F}(io, now) where {F} = new{F}(io, now)
end
PlainTextBackend(io::IO=stdout; now=time_ns) = PlainTextBackend{typeof(now)}(io, now)

const _DEFAULT_BACKEND = Ref{Union{Nothing,AbstractBackend,BackendTuple}}(nothing)
default_backend() = something(_DEFAULT_BACKEND[], PlainTextBackend())

"""
    set_backend!(backend)

Set the process-wide default backend: what `resolve_backend` returns
for a run started without an explicit `backend` argument. Can be called from
`startup.jl`. Throws if `backend` needs a package extension that is not loaded.
"""
function set_backend!(backend::Union{AbstractBackend,BackendTuple})
    _check_backend_loaded(backend)
    _DEFAULT_BACKEND[] = backend
    return backend
end

"""
    resolve_backend(backend) -> BackendTuple

Return the backends used by a run, as a tuple. Backends can be passed explicitly or
via `set_backend!`. A single backend is wrapped in a one-element tuple. If `()` is
passed, progress recording is skipped.
"""
resolve_backend(backend::AbstractBackend) = resolve_backend((backend,))
resolve_backend(backends::BackendTuple) = _check_backend_loaded(backends)

"""
    with_backend_logger(f, backend)

Call `f()` with the logger required by `backend`.
"""
with_backend_logger(f, ::AbstractBackend) = f()
with_backend_logger(f, backends::BackendTuple) =
    isempty(backends) ? f() : with_backend_logger(first(backends)) do
        with_backend_logger(f, Base.tail(backends))
    end

# Keep custom backends' tuple-valued handles separate from composed handles.
struct BackendHandles{T<:Tuple}
    handles::T
end

setup(backends::BackendTuple, snapshot::RunSnapshot) =
    BackendHandles(_setup_backends(backends, snapshot))

function _setup_backends(backends::BackendTuple, snapshot::RunSnapshot)
    isempty(backends) && return ()
    handle = setup(first(backends), snapshot)
    rest = try
        _setup_backends(Base.tail(backends), snapshot)
    catch exception
        steps = [
            "cleaning up a backend after setup failed" =>
                () -> teardown(handle, snapshot),
        ]
        run_teardown_steps(steps, exception)
        rethrow()
    end
    return (handle, rest...)
end

phase_opened(group::BackendHandles, i::Integer, phase::PhaseSnapshot) =
    foreach(handle -> phase_opened(handle, i, phase), group.handles)
phase_closed(group::BackendHandles, i::Integer, phase::PhaseSnapshot) =
    foreach(handle -> phase_closed(handle, i, phase), group.handles)
refresh(group::BackendHandles, snapshot::RunSnapshot) =
    foreach(handle -> refresh(handle, snapshot), group.handles)
teardown(group::BackendHandles, snapshot::RunSnapshot) = run_teardown_steps(
    [
        "tearing down backend $i" => () -> teardown(handle, snapshot) for
        (i, handle) in pairs(group.handles)
    ],
    nothing,
)
