module MCMCProgressProgressLoggingExt

using MCMCProgress:
    MCMCProgress, ProgressLoggingBackend, PhaseSnapshot, RunSnapshot, Determinate
import MCMCProgress: setup, phase_opened, phase_closed, refresh, teardown
using ProgressLogging: ProgressLevel
using TerminalLoggers: TerminalLogger
using Logging: Logging, @logmsg
using UUIDs: UUID, uuid4

MCMCProgress.is_loaded(::ProgressLoggingBackend) = true

mutable struct LoggedPhase
    const id::UUID
    const name::String
    position::Int
end

struct ProgressLoggingHandle
    n_chains::Int
    phases::Dict{UInt,LoggedPhase}
    terminal_logger::TerminalLogger
end

function setup(::ProgressLoggingBackend, snapshot::RunSnapshot)
    return ProgressLoggingHandle(
        length(snapshot.chains),
        Dict{UInt,LoggedPhase}(),
        TerminalLogger(),
    )
end

# If this runs in VSCode or Pluto, we use their loggers, otherwise a TerminalLogger
# is needed
function log_progress(handle::ProgressLoggingHandle, state::LoggedPhase, progress)
    current = Logging.current_logger()
    shows_progress = Logging.min_enabled_level(current) <= ProgressLevel
    logger = shows_progress ? current : handle.terminal_logger
    Logging.with_logger(logger) do
        @logmsg ProgressLevel state.name progress = progress _id = state.id
    end
    return nothing
end

# ProgressLogging's `progress` value: a determinate phase's fraction of its
# total, and `nothing` for a counting or binary phase, which is how
# ProgressLogging spells indeterminate progress.
_fraction(phase::PhaseSnapshot{Determinate}) =
    phase.kind.total == 0 ? 1.0 : phase.position / phase.kind.total
_fraction(::PhaseSnapshot) = nothing

const UPDATES_PER_TOTAL = 200

function log_position!(
    handle::ProgressLoggingHandle,
    state::LoggedPhase,
    phase::PhaseSnapshot,
)
    log_progress(handle, state, _fraction(phase))
    state.position = phase.position
    return nothing
end

function phase_opened(
    handle::ProgressLoggingHandle,
    chain_index::Integer,
    phase::PhaseSnapshot,
)
    state = get!(handle.phases, phase.id) do
        name = "chain $chain_index/$(handle.n_chains): $(phase.name)"
        LoggedPhase(uuid4(), name, phase.position)
    end
    return log_position!(handle, state, phase)
end

function phase_closed(handle::ProgressLoggingHandle, ::Integer, phase::PhaseSnapshot)
    state = pop!(handle.phases, phase.id, nothing)
    state === nothing && return nothing
    return log_progress(handle, state, "done")
end

function refresh(handle::ProgressLoggingHandle, snapshot::RunSnapshot)
    for chain in snapshot.chains
        # Only the last phase of a chain can be open
        isempty(chain.phases) && continue
        phase = last(chain.phases)
        phase.closed === nothing || continue
        phase.kind isa Determinate || continue
        state = handle.phases[phase.id]
        position = phase.position
        previous = state.position
        position == previous && continue
        total = phase.kind.total
        step = cld(total, UPDATES_PER_TOTAL)
        if max(position, previous) < total && abs(position - previous) < step
            continue
        end
        log_position!(handle, state, phase)
    end
    return nothing
end

function teardown(handle::ProgressLoggingHandle, snapshot::RunSnapshot)
    isempty(handle.phases) && return nothing
    # A sibling callback can prevent the final close announcement.
    for chain in snapshot.chains, phase in chain.phases
        phase_closed(handle, chain.index, phase)
    end
    return nothing
end

end
