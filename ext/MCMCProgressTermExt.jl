module MCMCProgressTermExt

using MCMCProgress: MCMCProgress, TermBackend, PhaseSnapshot, RunSnapshot, Determinate
import MCMCProgress: setup, phase_opened, phase_closed, refresh, teardown
using Term: Measure, str_trunc, default_width, hLine
using Term.Consoles: console_height, console_width, change_scroll_region, move_to_line,
    cleartoend
using Term.Progress:
    ProgressBar,
    ProgressJob,
    addjob!,
    start!,
    stop!,
    render,
    setwidth!,
    DescriptionColumn,
    SeparatorColumn,
    ProgressColumn,
    CompletedColumn,
    PercentageColumn,
    ETAColumn

MCMCProgress.is_loaded(::TermBackend) = true

"""
    _DEFAULT_COLUMNS

The columns [`TermBackend`](@ref MCMCProgress.TermBackend) builds each chain's
bar from when given no column configuration: a description, the bar, the
position and percentage for a determinate phase, and an estimate of the time
remaining. There is no elapsed-time column, which would leave too little width
with several chains.

The list serves every phase kind. For a phase with no total,
`ProgressJob.start!` replaces `ProgressColumn` with a spinner column, and
`PercentageColumn` and `ETAColumn` render blank when a job's `N` is `nothing`.
"""
const _DEFAULT_COLUMNS = DataType[
    DescriptionColumn,
    SeparatorColumn,
    ProgressColumn,
    SeparatorColumn,
    CompletedColumn,
    PercentageColumn,
    SeparatorColumn,
    ETAColumn,
]

_columns(::TermBackend{Nothing}) = copy(_DEFAULT_COLUMNS)
_columns(backend::TermBackend) = backend.columns

# A job with no total gets a spinner from `ProgressJob.start!`.
# Term divides by numeric totals, so zero-step phases use a spinner.
_total(phase::PhaseSnapshot{Determinate}) =
    iszero(phase.kind.total) ? nothing : phase.kind.total
_total(::PhaseSnapshot) = nothing

# A bar has no other place to show its chain, so the description carries the
# chain index.
_description(chain_index::Integer, nchains::Integer) = "chain $chain_index/$nchains"
_description(
    chain_index::Integer,
    nchains::Integer,
    phase::PhaseSnapshot,
) = "chain $chain_index/$nchains: $(phase.name)"

"""
    TermHandle

The mutable state behind [`TermBackend`](@ref MCMCProgress.TermBackend): the
`Term.Progress.ProgressBar`, a copy of its initial columns, one
`Term.Progress.ProgressJob` per chain index, the run's label, and the terminal
size the bars were last laid out for.

All jobs are created before the bar starts, and none is added or removed during
the run. Term scrolls the terminal for each job added to a running bar, and
identifies a job to remove by an `id` derived from the number of jobs, so
removing a job mid-run can delete another chain's bar.

A newly added job's `columns` is the same array as `pbar.columns`, and
`ProgressJob.start!` mutates it in place when the job's total is `nothing`,
replacing the bar column with a spinner. Each job therefore gets its own copy of
`template_columns`.
"""
struct TermHandle
    pbar::ProgressBar
    template_columns::Vector{DataType}
    jobs::Dict{Int,ProgressJob}
    label::String
    size::Base.RefValue{Tuple{Int,Int}}
end

_console_size() = (console_height(), console_width())

# The width `ProgressBar` gives itself when built without a `width` argument.
_bar_width() = min(max(default_width(), 20), console_width() - 5)

# Leave room for title padding and a wide character at the truncation boundary.
_fit_title(label::AbstractString, width::Integer) =
    width > 4 ? str_trunc(label, width - 4; trailing_dots="…") : ""

function setup(backend::TermBackend, snapshot::RunSnapshot)
    pbar = ProgressBar(;
        columns=_columns(backend),
        columns_kwargs=backend.columns_kwargs,
        title=snapshot.label,
    )
    pbar.title = _fit_title(pbar.title, pbar.width)
    template_columns = copy(pbar.columns)
    jobs = Dict{Int,ProgressJob}()
    for chain in snapshot.chains
        pbar.columns = copy(template_columns)
        jobs[chain.index] =
            addjob!(pbar; description=_description(chain.index, length(snapshot.chains)))
    end
    # Starting the bar after adding its jobs reserves room for all of them at
    # once; a job added to a running bar scrolls the terminal.
    start!(pbar)
    return TermHandle(pbar, template_columns, jobs, snapshot.label, Ref(_console_size()))
end

# Term assigns negative bar widths when text columns exceed the terminal width.
# Size the rendered description after Term has applied the column configuration.
function _fit_columns!(job::ProgressJob)
    any(c -> c isa ProgressColumn, job.columns) || return nothing
    non_progress_width =
        sum((c.measure.w for c in job.columns if !(c isa ProgressColumn)); init=0)
    remaining = job.width - length(job.columns) + 1 - non_progress_width
    for column in job.columns
        if column isa DescriptionColumn && remaining < 1
            width = max(0, column.measure.w + remaining - 1)
            text = if width == 0
                ""
            else
                str_trunc(column.text, width; trailing_dots="…")
            end
            measure = Measure(text)
            remaining += column.measure.w - measure.w
            column.text = text
            column.measure = measure
        end
    end
    for column in job.columns
        column isa ProgressColumn && setwidth!(column, max(0, remaining))
    end
    return nothing
end

# Reset a chain's job for a new phase: fresh columns, position zero, and a new
# `startime` from `ProgressJob.start!`, so the time-remaining estimate starts
# from this phase.
function _restart!(handle::TermHandle, job::ProgressJob, description, total)
    job.description = description
    job.N = total
    job.i = 0
    job.finished = false
    job.stoptime = nothing
    _rebuild_columns!(handle, job)
    return job
end

# Build a job's columns afresh from the template, at the job's current width.
# `ProgressJob.start!` builds them and sets `startime`; a caller that is not
# starting a new phase puts the old `startime` back.
function _rebuild_columns!(handle::TermHandle, job::ProgressJob)
    job.columns = copy(handle.template_columns)
    job.started = false
    start!(job)
    _fit_columns!(job)
    return job
end

"""
    _follow_resize!(handle::TermHandle)

Lay the bars out again if the terminal has changed size since the last frame.

Term reads the terminal size once: the bar width when the `ProgressBar` is
built, and the rows it keeps at the bottom of the screen on the first render.
After a resize, every frame then writes past the bottom of the screen or wraps
lines that are now too wide, and the terminal scrolls on every frame. Many
terminals also reset the scroll region on resize.

This updates the widths, the title line and the reserved rows, clears the rows
the bars used before, and sets the scroll region again. The escape codes go into
`pbar.buff`, which `render` sends together with the next frame.
"""
function _follow_resize!(handle::TermHandle)
    size = _console_size()
    size == handle.size[] && return nothing
    handle.size[] = size
    pbar = handle.pbar

    pbar.width = _bar_width()
    pbar.title = _fit_title(handle.label, pbar.width)
    for job in pbar.jobs
        job.width = pbar.width
        startime = job.startime
        _rebuild_columns!(handle, job)
        job.startime = startime
    end

    status = pbar.renderstatus
    if status.rendered
        status.hline = string(hLine(pbar.width, pbar.title; style="blue dim")) * "\n"
        height = first(size)
        old_scrollline = status.scrollline
        status.scrollline = max(1, height - status.maxnlines)
        # Clear from whichever is higher, the old bars or the new ones.
        top = clamp(min(old_scrollline, status.scrollline) + 1, 1, height)
        move_to_line(pbar.buff, top)
        cleartoend(pbar.buff)
        change_scroll_region(pbar.buff, status.scrollline)
    end
    return nothing
end

phase_opened(handle::TermHandle, chain_index::Integer, phase::PhaseSnapshot) = (
    _restart!(
        handle,
        handle.jobs[chain_index],
        _description(chain_index, length(handle.jobs), phase),
        _total(phase),
    );
    nothing
)

# Sets `job.i` directly rather than through `ProgressJob.update!`, which stops a
# job already at its total, and `ProgressJob.stop!` sleeps for 50 ms on the
# refresh task.
_set_position!(job::ProgressJob, position::Integer) = (job.i=position; nothing)

function phase_closed(handle::TermHandle, chain_index::Integer, phase::PhaseSnapshot)
    job = handle.jobs[chain_index]
    _set_position!(job, phase.position)
    # `finished` makes a spinner column show its tick. The job is kept, so the
    # chain's last phase stays visible until it opens another.
    job.finished = true
    return nothing
end

function refresh(handle::TermHandle, snapshot::RunSnapshot)
    for chain in snapshot.chains
        for phase in chain.phases
            phase.closed === nothing || continue
            _set_position!(handle.jobs[chain.index], phase.position)
        end
    end
    _follow_resize!(handle)
    render(handle.pbar)
    return nothing
end

# The refresh task has stopped before teardown, so this render is what draws
# each chain's final position.
function teardown(handle::TermHandle, ::RunSnapshot)
    try
        _follow_resize!(handle)
        render(handle.pbar)
    finally
        stop!(handle.pbar)
    end
    return nothing
end

end
