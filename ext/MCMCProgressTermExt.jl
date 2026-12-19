module MCMCProgressTermExt

using MCMCProgress: MCMCProgress, TermBackend, PhaseSnapshot, RunSnapshot, Determinate
import MCMCProgress: setup, phase_opened, phase_closed, refresh, teardown
using Term: Measure, str_trunc, default_width, hLine
using Term.Consoles: console_height, console_width
using Term.Progress:
    ProgressBar,
    ProgressJob,
    addjob!,
    start!,
    render,
    setwidth!,
    DescriptionColumn,
    SeparatorColumn,
    ProgressColumn,
    CompletedColumn,
    PercentageColumn,
    ETAColumn

MCMCProgress.requisite_packages_loaded(::TermBackend) = true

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
`Term.Progress.ProgressJob` per chain index, the run's label, a buffer each
frame is built in, and the terminal size and first row of the last layout.

All jobs are created before the bar starts, and none is added or removed during
the run. Term scrolls the terminal for each job added to a running bar, and
identifies a job to remove by an `id` derived from the number of jobs, so
removing a job mid-run can delete another chain's bar.

A newly added job's `columns` is the same array as `pbar.columns`, and
`ProgressJob.start!` mutates it in place when the job's total is `nothing`,
replacing the bar column with a spinner. Each job therefore gets its own copy of
`template_columns`.

The `ProgressBar` holds the jobs and their colours, but the backend draws each
frame itself rather than with `Term.Progress.render(pbar)`. Term reads the
terminal size only once, so after a resize its frames write past the bottom of
the screen or wrap, and the terminal scrolls on every frame. Term also clears
everything below the bars before drawing them again, so they can blink.
"""
mutable struct TermHandle
    const pbar::ProgressBar
    const template_columns::Vector{DataType}
    const jobs::Dict{Int,ProgressJob}
    const label::String
    const buffer::IOBuffer
    # The terminal size, as (height, width), the bars were last laid out for.
    size::Tuple{Int,Int}
    # The row of the title line. The scroll region is the rows above it.
    top::Int
end

_console_size() = (console_height(), console_width())

# The width `ProgressBar` gives itself when built without a `width` argument.
_bar_width(console_width::Integer) = min(max(default_width(), 20), console_width - 5)

# Leave room for title padding and a wide character at the truncation boundary.
_fit_title(label::AbstractString, width::Integer) =
    width > 4 ? str_trunc(label, width - 4; trailing_dots="…") : ""

# One line for the title and one per chain.
_nlines(handle::TermHandle) = 1 + length(handle.pbar.jobs)

# Keep at least one row for the scroll region, however short the terminal.
_top(height::Integer, nlines::Integer) = max(2, height - nlines + 1)

# Escape codes. Synchronised output asks the terminal to show a frame only once
# all of it has arrived; terminals without it ignore the codes.
const _BEGIN_SYNC = "\e[?2026h"
const _END_SYNC = "\e[?2026l"
const _SAVE_CURSOR = "\e7"
const _RESTORE_CURSOR = "\e8"
const _HIDE_CURSOR = "\e[?25l"
const _SHOW_CURSOR = "\e[?25h"
const _CLEAR_TO_END_OF_LINE = "\e[K"
const _CLEAR_TO_END_OF_SCREEN = "\e[J"
const _RESET_STYLE = "\e[0m"
_move_to(row::Integer) = "\e[$(row);1H"
# Setting the scroll region also moves the cursor to the top left corner.
_scroll_region(bottom::Integer) = "\e[1;$(bottom)r"
const _RESET_SCROLL_REGION = "\e[r"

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
    # Mark the bar running only after adding its jobs; a job added to a running
    # bar scrolls the terminal.
    pbar.running = true

    size = _console_size()
    handle = TermHandle(pbar, template_columns, jobs, snapshot.label, IOBuffer(), size, 0)
    nlines = _nlines(handle)
    handle.top = _top(first(size), nlines)
    _set_widths!(handle, last(size))

    # Scroll the screen up to make room for the bars at the bottom, move back up
    # to the line the output had reached, and keep the scroll region above the
    # bars. Text printed while the bars are shown scrolls within that region.
    io = handle.buffer
    write(io, _HIDE_CURSOR, "\n"^nlines, "\e[$(nlines)A")
    write(io, _SAVE_CURSOR, _scroll_region(handle.top - 1), _RESTORE_CURSOR)
    _send!(handle)
    return handle
end

function _send!(handle::TermHandle, io::IO=stdout)
    write(io, take!(handle.buffer))
    flush(io)
    return nothing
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

# Size the bars and the title line for a terminal `console_width` columns wide.
function _set_widths!(handle::TermHandle, console_width::Integer)
    pbar = handle.pbar
    pbar.width = _bar_width(console_width)
    pbar.title = _fit_title(handle.label, pbar.width)
    for job in pbar.jobs
        job.width = pbar.width
        startime = job.startime
        _rebuild_columns!(handle, job)
        job.startime = startime
    end
    return nothing
end

"""
    _update_layout!(handle::TermHandle, nlines)

Lay out the frame when the terminal size changes or the number of diagnostic
rows moves the top of the frame. Clear the old layout and set the scroll region.

The cursor goes to the last row of the new scroll region, on a new blank line,
because where it was saved may now be inside the bars.
"""
function _update_layout!(handle::TermHandle, nlines)
    size = _console_size()
    height, width = size
    top = _top(height, nlines)
    old_top = handle.top
    same_size = size == handle.size
    same_size && old_top == top && return nothing
    last(handle.size) == width || _set_widths!(handle, width)
    handle.top = top
    handle.size = size
    io = handle.buffer
    if same_size && top < old_top
        # Scroll existing sampler output before reserving extra rows.
        write(io, _move_to(old_top - 1), "\n"^(old_top - top))
    end
    write(io, _move_to(clamp(min(old_top, top), 1, height)), _CLEAR_TO_END_OF_SCREEN)
    write(io, _scroll_region(top - 1), _move_to(top - 1), "\n")
    return nothing
end

function _diagnostic_lines(snapshot::RunSnapshot)
    snapshot.diagnostics === nothing && return ()
    nchains = length(snapshot.chains)
    lines = String[]
    for chain in snapshot.chains
        row = snapshot.diagnostics[chain.index]
        isempty(row) && continue
        text = MCMCProgress._diagnostics_text(row)
        push!(lines, "$(_description(chain.index, nchains)): $text")
    end
    return lines
end

# Draw the title, bars and diagnostics. Clear the rest of each line and
# return the cursor to where output had reached.
function _draw(handle::TermHandle, snapshot::RunSnapshot)
    diagnostics = _diagnostic_lines(snapshot)
    io = handle.buffer
    write(io, _BEGIN_SYNC)
    _update_layout!(handle, _nlines(handle) + length(diagnostics))
    write(io, _SAVE_CURSOR)
    height = first(handle.size)
    pbar = handle.pbar
    lines = [string(hLine(pbar.width, pbar.title; style="blue dim"))]
    append!(lines, render(job, pbar) for job in pbar.jobs)
    if pbar.width > 1
        append!(
            lines,
            str_trunc(line, pbar.width; trailing_dots="…") for line in diagnostics
        )
    end
    for (row, line) in zip(handle.top:height, lines)
        write(io, _move_to(row), line, _RESET_STYLE, _CLEAR_TO_END_OF_LINE)
    end
    write(io, _RESTORE_CURSOR, _END_SYNC)
    _send!(handle)
    return nothing
end

# Give the whole screen back to scrolling text and leave the cursor on a new
# line below the bars, which stay on screen.
function _release!(handle::TermHandle)
    take!(handle.buffer)  # anything left by a frame that failed part way
    write(
        handle.buffer,
        _RESET_SCROLL_REGION,
        _move_to(first(handle.size)),
        "\n",
        _SHOW_CURSOR,
    )
    _send!(handle)
    handle.pbar.running = false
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
    _draw(handle, snapshot)
    return nothing
end

# The refresh task has stopped before teardown, so this render is what draws
# each chain's final position.
function teardown(handle::TermHandle, snapshot::RunSnapshot)
    try
        _draw(handle, snapshot)
    finally
        _release!(handle)
    end
    return nothing
end

end
