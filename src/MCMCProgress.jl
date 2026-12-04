module MCMCProgress

using DocStringExtensions: TYPEDFIELDS

export RunProgress, progress, ChainProgress, chains, num_chains, chain_at
export Determinate, Counting, Binary
export open_phase!, advance!, close_phase!
export AbstractBackend,
    PlainTextBackend, ProgressLoggingBackend, TermBackend, ProgbioticBackend

include("phase_kinds.jl")
include("outcome.jl")
include("phase.jl")
include("chain.jl")
include("run.jl")
include("backends.jl")
include("plaintext.jl")
include("progresslogging.jl")
include("term.jl")
include("progbiotic.jl")
include("scope.jl")
include("recording_backend.jl")

end
