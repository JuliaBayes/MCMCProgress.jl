module MCMCProgressProgbioticExt

using MCMCProgress:
    MCMCProgress,
    ProgbioticBackend,
    PhaseSnapshot,
    RunSnapshot,
    Determinate,
    Counting,
    Outcome,
    failed,
    interrupted
import MCMCProgress: setup, phase_opened, phase_closed, refresh, teardown
using Progbiotic:
    Progbiotic,
    Progress,
    Theme,
    update!,
    render_column,
    theme_layout,
    Spinner,
    Tag,
    Bar,
    Percent,
    Count

MCMCProgress.is_loaded(::ProgbioticBackend) = true

_theme(::ProgbioticBackend{Nothing}) = Progbiotic.AMBER
_theme(backend::ProgbioticBackend) = backend.theme

# Progbiotic treats a total of `nothing` as unknown: its bar then sweeps back and
# forth instead of filling. A total of zero reads as complete.
_total(phase::PhaseSnapshot{Determinate}) = phase.kind.total
_total(::PhaseSnapshot) = nothing

# Text from the user is written into a fixed area of the screen, where a newline
# or an escape code would move the cursor, clear the screen or split a row.
# Control characters, line separators and invalid characters become spaces.
_clean(text::AbstractString) =
    map(c -> isvalid(c) && !iscntrl(c) && c ∉ ('\u2028', '\u2029') ? c : ' ', text)

# A bar has no other place to show its chain, so the description carries the
# chain index.
_description(chain_index::Integer, nchains::Integer) = "chain $chain_index/$nchains"
_description(
    chain_index::Integer,
    nchains::Integer,
    phase::PhaseSnapshot,
) = "chain $chain_index/$nchains: $(_clean(phase.name))"

# A `Progress` built with `start=false` never starts Progbiotic's drawing task.
# Only `update!` is called on it: `finish!` and `cancel!` would start that task
# on a node with no parent. `io=devnull` keeps Progbiotic away from the terminal
# even so.
_node(total, description, theme) =
    Progress(total; desc=description, theme, start=false, io=devnull, tty=false)

"""
    ChainLine

What one chain's line shows: a Progbiotic node holding its position, the
description the node was built with, the latest snapshot of the phase it is in (`nothing` until it opens
one), and how the chain ended (`nothing` while it runs).

The node is replaced when the chain opens a phase, since Progbiotic fixes a
node's total when it is built.
"""
mutable struct ChainLine
    node::Progress
    description::String
    phase::Union{Nothing,PhaseSnapshot}
    outcome::Union{Nothing,Outcome}
end

"""
    ProgbioticHandle

The mutable state behind [`ProgbioticBackend`](@ref MCMCProgress.ProgbioticBackend):
the theme, the run's label, one [`ChainLine`](@ref) per chain index in the order
the chains are shown, a buffer each frame is built in, and the terminal size and
first row of the last layout.
"""
mutable struct ProgbioticHandle{T<:Theme}
    const theme::T
    const label::String
    const order::Vector{Int}
    const lines::Dict{Int,ChainLine}
    const buffer::IOBuffer
    # The terminal size, as (height, width), the bars were last laid out for.
    size::Tuple{Int,Int}
    # The row of the title line. The scroll region is the rows above it.
    top::Int
end

_nchains(handle::ProgbioticHandle) = length(handle.order)

_console_size() = displaysize(stdout)

# One line for the title and one per chain.
_nlines(handle::ProgbioticHandle) = 1 + _nchains(handle)

# Keep at least one row for the scroll region, however short the terminal.
_top(height::Integer, nlines::Integer) = max(2, height - nlines + 1)

# Escape codes, as in the Term extension. Synchronised output asks the terminal
# to show a frame only once all of it has arrived; terminals without it ignore
# the codes. With line wrapping off, a line wider than the terminal is cut at
# the right edge instead of running onto the next row.
const _BEGIN_SYNC = "\e[?2026h"
const _END_SYNC = "\e[?2026l"
const _SAVE_CURSOR = "\e7"
const _RESTORE_CURSOR = "\e8"
const _HIDE_CURSOR = "\e[?25l"
const _SHOW_CURSOR = "\e[?25h"
const _WRAP_OFF = "\e[?7l"
const _WRAP_ON = "\e[?7h"
const _CLEAR_TO_END_OF_LINE = "\e[K"
const _CLEAR_TO_END_OF_SCREEN = "\e[J"
const _RESET_STYLE = "\e[0m"
const _BOLD = "\e[1m"
const _GREEN = "\e[32m"
const _RED = "\e[31m"
_move_to(row::Integer) = "\e[$(row);1H"
# Setting the scroll region also moves the cursor to the top left corner.
_scroll_region(bottom::Integer) = "\e[1;$(bottom)r"
const _RESET_SCROLL_REGION = "\e[r"

# The number of terminal cells `text` takes, not counting style escape codes.
_visible_width(text::AbstractString) =
    textwidth(replace(text, r"\e\[[0-9;?]*[A-Za-z]" => ""))

function setup(backend::ProgbioticBackend, snapshot::RunSnapshot)
    theme = _theme(backend)
    nchains = length(snapshot.chains)
    order = Int[chain.index for chain in snapshot.chains]
    lines = Dict{Int,ChainLine}(
        j => _chain_line(_description(j, nchains), theme) for j in order
    )
    size = _console_size()
    label = _clean(snapshot.label)
    handle = ProgbioticHandle(theme, label, order, lines, IOBuffer(), size, 0)
    nlines = _nlines(handle)
    handle.top = _top(first(size), nlines)

    # Scroll the screen up to make room for the bars at the bottom, move back up
    # to the line the output had reached, and keep the scroll region above the
    # bars. Text printed while the bars are shown scrolls within that region.
    io = handle.buffer
    write(io, _HIDE_CURSOR, "\n"^nlines, "\e[$(nlines)A")
    write(io, _SAVE_CURSOR, _scroll_region(handle.top - 1), _RESTORE_CURSOR)
    _send!(handle)
    return handle
end

function _chain_line(description::String, theme::Theme)
    return ChainLine(_node(nothing, description, theme), description, nothing, nothing)
end

function _send!(handle::ProgbioticHandle, io::IO=stdout)
    write(io, take!(handle.buffer))
    flush(io)
    return nothing
end

function phase_opened(handle::ProgbioticHandle, chain_index::Integer, phase::PhaseSnapshot)
    line = handle.lines[chain_index]
    line.description = _description(chain_index, _nchains(handle), phase)
    line.node = _node(_total(phase), line.description, handle.theme)
    _set_phase!(line, phase)
    return nothing
end

function phase_closed(handle::ProgbioticHandle, chain_index::Integer, phase::PhaseSnapshot)
    _set_phase!(handle.lines[chain_index], phase)
    return nothing
end

function _set_phase!(line::ChainLine, phase::PhaseSnapshot)
    line.phase = phase
    update!(line.node, phase.position)
    return nothing
end

# Copy each chain's outcome, and the position of the phase it is in, from
# `snapshot`. The refresh task announces new phases before it calls `refresh`,
# so a chain's last phase is the one its line already shows.
function _update!(handle::ProgbioticHandle, snapshot::RunSnapshot)
    for chain in snapshot.chains
        line = handle.lines[chain.index]
        line.outcome = chain.outcome
        isempty(chain.phases) && continue
        phase = last(chain.phases)
        line.phase !== nothing && line.phase.id == phase.id && _set_phase!(line, phase)
    end
    return nothing
end

# Seconds between two `time_ns` readings.
_seconds(from::UInt64, to::UInt64) = max(0.0, (Float64(to) - Float64(from)) / 1e9)

"""
    _duration(seconds) -> String

`seconds` as at most `_DURATION_WIDTH` characters below a hundred hours: whole
milliseconds under a second (`"614ms"`), tenths of a second under a minute
(`"12.3s"`), then minutes and seconds (`"1m05s"`), then hours and minutes
(`"2h03m"`).
"""
function _duration(seconds::Real)
    seconds < 1 && return string(floor(Int, 1000 * seconds), "ms")
    seconds < 60 && return string(round(seconds; digits=1), "s")
    minutes = floor(Int, seconds / 60)
    minutes < 60 && return string(minutes, "m", lpad(floor(Int, seconds) % 60, 2, '0'), "s")
    return string(minutes ÷ 60, "h", lpad(minutes % 60, 2, '0'), "m")
end

const _DURATION_WIDTH = 6

# The time column is padded to this width, the widest it gets below a hundred
# hours, so the space left for the bars does not change as the times change.
# The outcome words are kept short because the line's cross already marks a
# chain that did not finish.
const _TIME_WIDTH = textwidth("interrupted ") + _DURATION_WIDTH

# The position of a counting phase is padded to this width, so a count gaining
# a digit does not shrink the bars.
const _COUNT_WIDTH = 6

# The time column. While a determinate phase runs it estimates the time left
# from the average step time so far; any other open phase shows its elapsed
# time. A closed phase shows how long it took, and how the chain ended if it
# did not finish.
function _time_text(phase::PhaseSnapshot, outcome, now::UInt64)
    if phase.closed !== nothing
        took = _duration(_seconds(phase.opened, phase.closed))
        outcome == failed && return "failed $took"
        outcome == interrupted && return "interrupted $took"
        return "done in $took"
    end
    elapsed = _seconds(phase.opened, now)
    if phase isa PhaseSnapshot{Determinate} && 0 < phase.position < phase.kind.total
        left = elapsed * (phase.kind.total - phase.position) / phase.position
        return "ETA: $(_duration(left))"
    end
    return "elapsed: $(_duration(elapsed))"
end

# The glyph at the start of a line: blank before the chain's first phase, a
# spinner while a phase is open, a tick once it closes, and a cross on the last
# phase of a chain that failed or was interrupted.
function _status(line::ChainLine, spinner::Spinner)
    phase = line.phase
    phase === nothing && return " "
    phase.closed === nothing && return render_column(spinner, line.node.state)
    line.outcome in (failed, interrupted) && return string(_RED, "✗", _RESET_STYLE)
    return string(_GREEN, "✓", _RESET_STYLE)
end

# The text after the bar.
function _after_bar(line::ChainLine, now::UInt64)
    phase = line.phase
    phase === nothing && return String[]
    state = line.node.state
    parts = if phase isa PhaseSnapshot{Determinate}
        [render_column(Percent(; digits=0, pad=3), state), render_column(Count(), state)]
    elseif phase isa PhaseSnapshot{Counting}
        [lpad(phase.position, _COUNT_WIDTH)]
    else
        String[]
    end
    push!(parts, rpad(_time_text(phase, line.outcome, now), _TIME_WIDTH))
    return parts
end

# A finished determinate phase keeps its full bar; a phase with no total stops
# sweeping once it closes, so it then has no bar at all.
_has_bar(line::ChainLine) =
    line.phase !== nothing &&
    (line.phase isa PhaseSnapshot{Determinate} || line.phase.closed === nothing)

# Bars never grow past this width, and are left out below the smaller one.
const _BAR_MAX = 40
const _BAR_MIN = 5

"""
    _chain_lines(handle::ProgbioticHandle, width) -> Vector{String}

One line per chain, built from the columns of the handle's theme. Descriptions
are padded to the widest one and every bar has the same width, so the columns
after them line up. The bars take what the widest line leaves of `width`, and
are left out when that is too little; the terminal cuts anything wider still.
"""
function _chain_lines(handle::ProgbioticHandle, width::Integer)
    now = time_ns()
    lines = [handle.lines[j] for j in handle.order]
    desc_width = maximum(line -> textwidth(line.description), lines; init=0)
    layout = theme_layout(handle.theme; desc_width)
    spinner = only(filter(c -> c isa Spinner, layout))
    tag = only(filter(c -> c isa Tag, layout))

    rows = map(lines) do line
        state = line.node.state
        (
            status=_status(line, spinner),
            description=render_column(tag, state),
            after=_after_bar(line, now),
            bar=_has_bar(line),
        )
    end

    # The width of everything but the bar, with a space between columns.
    others(row) =
        sum(_visible_width, (row.status, row.description, row.after...)) +
        1 +
        length(row.after)
    bar_rows = filter(row -> row.bar, rows)
    bar_width = if isempty(bar_rows)
        0
    else
        # The cells a bar takes besides its own width: its caps.
        caps =
            _visible_width(render_column(_bar(handle.theme, 1), first(lines).node.state)) - 1
        # Leave the last column free, and a space before the bar.
        min(width - 1 - maximum(others, bar_rows) - 1 - caps, _BAR_MAX)
    end

    return map(zip(lines, rows)) do (line, row)
        parts = String[row.status, row.description]
        if row.bar && bar_width >= _BAR_MIN
            push!(parts, render_column(_bar(handle.theme, bar_width), line.node.state))
        end
        append!(parts, row.after)
        join(parts, " ")
    end
end

_bar(theme::Theme, width::Integer) =
    only(filter(c -> c isa Bar, theme_layout(theme; width=Int(width))))

"""
    _update_layout!(handle::ProgbioticHandle, nlines)

Lay out the frame when the terminal size changes or the number of diagnostic
rows moves the top of the frame. Clear the old layout and set the scroll region.

The cursor goes to the last row of the new scroll region, on a new blank line,
because where it was saved may now be inside the bars.
"""
function _update_layout!(handle::ProgbioticHandle, nlines)
    size = _console_size()
    height, _ = size
    top = _top(height, nlines)
    old_top = handle.top
    same_size = size == handle.size
    same_size && old_top == top && return nothing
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

function _diagnostic_lines(handle::ProgbioticHandle, snapshot::RunSnapshot)
    snapshot.diagnostics === nothing && return String[]
    lines = String[]
    for chain in snapshot.chains
        row = snapshot.diagnostics[chain.index]
        isempty(row) && continue
        text = _clean(MCMCProgress._diagnostics_text(row))
        push!(lines, "$(_description(chain.index, _nchains(handle))): $text")
    end
    return lines
end

# Draw the title, bars and diagnostics. Clear the rest of each line and
# return the cursor to where output had reached.
function _draw(handle::ProgbioticHandle, snapshot::RunSnapshot)
    diagnostics = _diagnostic_lines(handle, snapshot)
    io = handle.buffer
    write(io, _BEGIN_SYNC)
    _update_layout!(handle, _nlines(handle) + length(diagnostics))
    write(io, _SAVE_CURSOR, _WRAP_OFF)
    height, width = handle.size
    lines = [string(_BOLD, handle.label, _RESET_STYLE)]
    append!(lines, _chain_lines(handle, width))
    append!(lines, diagnostics)
    for (row, line) in zip(handle.top:height, lines)
        write(io, _move_to(row), line, _RESET_STYLE, _CLEAR_TO_END_OF_LINE)
    end
    write(io, _WRAP_ON, _RESTORE_CURSOR, _END_SYNC)
    _send!(handle)
    return nothing
end

# Give the whole screen back to scrolling text and leave the cursor on a new
# line below the bars, which stay on screen.
function _release!(handle::ProgbioticHandle)
    take!(handle.buffer)  # anything left by a frame that failed part way
    write(
        handle.buffer,
        _WRAP_ON,
        _RESET_SCROLL_REGION,
        _move_to(first(handle.size)),
        "\n",
        _SHOW_CURSOR,
    )
    _send!(handle)
    return nothing
end

function refresh(handle::ProgbioticHandle, snapshot::RunSnapshot)
    _update!(handle, snapshot)
    _draw(handle, snapshot)
    return nothing
end

# The refresh task has stopped before teardown, so this frame is what draws each
# chain's final position and outcome.
function teardown(handle::ProgbioticHandle, snapshot::RunSnapshot)
    try
        _update!(handle, snapshot)
        _draw(handle, snapshot)
    finally
        _release!(handle)
    end
    return nothing
end

end
