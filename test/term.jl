# The extension writes to `stdout`, as Term's `addjob!` does, so calls into it
# are wrapped in `quietly`.
quietly(f) = redirect_stdout(f, devnull)

const TERM_RENDER_ERROR = ErrorException("column render failed")
struct FailingRenderColumn <: Term.Progress.AbstractColumn
    job::Term.Progress.ProgressJob
end
function Term.Progress.update!(column::FailingRenderColumn, args...)
    column.job.finished && throw(TERM_RENDER_ERROR)
    return ""
end

# Like `quietly`, but returns what was written.
function loudly(f)
    pipe = Pipe()
    Base.link_pipe!(pipe; reader_supports_async=true, writer_supports_async=true)
    written = @async read(pipe, String)
    try
        redirect_stdout(f, pipe)
    finally
        close(pipe.in)
    end
    return fetch(written)
end

run_snapshot(nchains::Integer) =
    RunSnapshot("Sampling mymodel", ntuple(j -> ChainSnapshot(j, (), nothing), nchains))

@testset "one bar per chain, created before the run starts and kept for the whole run" begin
    rs0 = run_snapshot(3)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(), rs0)
    end
    @test handle.pbar.title == "Sampling mymodel"
    @test length(handle.pbar.jobs) == 3
    @test Set(keys(handle.jobs)) == Set(1:3)
    @test [handle.jobs[j].description for j in 1:3] == ["chain $j/3" for j in 1:3]

    # Term scrolls the terminal for every job added to a running bar, so the
    # number of jobs must not change as chains move between phases.
    quietly() do
        for j in 1:3
            phase_opened(
                handle,
                j,
                PhaseSnapshot(UInt(j), "Warmup", Determinate(500), 0, UInt64(0), nothing),
            )
        end
        for j in 1:3
            phase_closed(
                handle,
                j,
                PhaseSnapshot(
                    UInt(j),
                    "Warmup",
                    Determinate(500),
                    500,
                    UInt64(0),
                    UInt64(1),
                ),
            )
            phase_opened(
                handle,
                j,
                PhaseSnapshot(
                    UInt(10 + j),
                    "Sampling",
                    Determinate(100),
                    0,
                    UInt64(0),
                    nothing,
                ),
            )
        end
    end
    @test length(handle.pbar.jobs) == 3

    quietly() do
        teardown(handle, rs0)
    end
end

@testset "closing one chain's phase leaves every other chain's bar alone" begin
    rs0 = run_snapshot(4)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(), rs0)
    end

    warmups = [
        PhaseSnapshot(UInt(j), "Warmup", Determinate(40), 0, UInt64(0), nothing) for
        j in 1:4
    ]
    quietly() do
        for j in 1:4
            phase_opened(handle, j, warmups[j])
        end
        # Chain 1 alone moves on to sampling, and later finishes it.
        phase_closed(
            handle,
            1,
            PhaseSnapshot(UInt(1), "Warmup", Determinate(40), 40, UInt64(0), UInt64(1)),
        )
        phase_opened(
            handle,
            1,
            PhaseSnapshot(UInt(11), "Sampling", Determinate(20), 0, UInt64(0), nothing),
        )
        phase_closed(
            handle,
            1,
            PhaseSnapshot(UInt(11), "Sampling", Determinate(20), 20, UInt64(0), UInt64(2)),
        )
    end

    # Chains 2 to 4 are still in warmup. Removing jobs per phase would delete the
    # wrong bar, since Term derives a job's `id` from the number of jobs.
    for j in 2:4
        @test handle.jobs[j].description == "chain $j/4: Warmup"
        @test handle.jobs[j].N == 40
    end
    @test handle.jobs[1].description == "chain 1/4: Sampling"
    @test length(handle.pbar.jobs) == 4

    quietly() do
        teardown(handle, rs0)
    end
end

@testset "a chain's bar takes the description, total and columns of the phase it is in" begin
    rs0 = run_snapshot(1)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(), rs0)
    end

    det = PhaseSnapshot(UInt(1), "Warmup", Determinate(500), 0, UInt64(0), nothing)
    quietly() do
        phase_opened(handle, 1, det)
    end
    job = handle.jobs[1]
    @test job.description == "chain 1/1: Warmup"
    @test job.N == 500
    # A determinate phase gets a bar column; phases with no total get a spinner.
    @test any(c -> c isa Term.Progress.ProgressColumn, job.columns)
    @test !any(c -> c isa Term.Progress.SpinnerColumn, job.columns)
    @test !any(c -> c isa Term.Progress.ElapsedColumn, job.columns)
    @test any(c -> c isa Term.Progress.ETAColumn, job.columns)

    counting = PhaseSnapshot(UInt(2), "Adapting", Counting(), 0, UInt64(0), nothing)
    quietly() do
        phase_closed(
            handle,
            1,
            PhaseSnapshot(UInt(1), "Warmup", Determinate(500), 500, UInt64(0), UInt64(1)),
        )
        phase_opened(handle, 1, counting)
    end
    @test handle.jobs[1] === job  # the same bar, pointed at the next phase
    @test job.N === nothing
    @test job.i == 0
    @test any(c -> c isa Term.Progress.SpinnerColumn, job.columns)

    binary = PhaseSnapshot(UInt(3), "Finding step size", Binary(), 0, UInt64(0), nothing)
    quietly() do
        phase_closed(
            handle,
            1,
            PhaseSnapshot(UInt(2), "Adapting", Counting(), 7, UInt64(0), UInt64(2)),
        )
        phase_opened(handle, 1, binary)
    end
    @test job.N === nothing
    @test any(c -> c isa Term.Progress.SpinnerColumn, job.columns)

    # A determinate phase after a phase with no total gets its bar column back.
    quietly() do
        phase_closed(
            handle,
            1,
            PhaseSnapshot(UInt(3), "Finding step size", Binary(), 0, UInt64(0), UInt64(3)),
        )
        phase_opened(
            handle,
            1,
            PhaseSnapshot(UInt(4), "Sampling", Determinate(100), 0, UInt64(0), nothing),
        )
    end
    @test job.N == 100
    @test any(c -> c isa Term.Progress.ProgressColumn, job.columns)
    @test !any(c -> c isa Term.Progress.SpinnerColumn, job.columns)

    quietly() do
        teardown(handle, rs0)
    end
end

@testset "column configuration on the backend value reaches Term" begin
    custom_columns = DataType[Term.Progress.DescriptionColumn, Term.Progress.ProgressColumn]
    rs0 = run_snapshot(1)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(custom_columns), rs0)
    end
    @test handle.template_columns == custom_columns

    kwargs_backend = MCMCProgress.TermBackend(;
        columns_kwargs=Dict(:DescriptionColumn => Dict(:style => "red")),
    )
    handle2 = quietly() do
        setup(kwargs_backend, rs0)
    end
    @test handle2.pbar.columns_kwargs ==
          Dict{Symbol,Any}(:DescriptionColumn => Dict(:style => "red"))

    quietly() do
        teardown(handle, rs0)
        teardown(handle2, rs0)
    end
end

@testset "long labels render with narrow and custom layouts" begin
    saved_width = Term.ACTIVE_CONSOLE_WIDTH[]
    custom = DataType[
        Term.Progress.DescriptionColumn,
        Term.Progress.ProgressColumn,
        Term.Progress.PercentageColumn,
    ]
    try
        for (width, columns, name, expected) in (
            (80, nothing, "Sampling posterior predictive draws", "100%"),
            (40, nothing, "Sampling", "100%"),
            (80, custom, "推定"^50, "100%"),
            (80, DataType[Term.Progress.ProgressColumn], "Sampling", "━"^75),
        )
            Term.Consoles.enable(Term.Consoles.Console(width))
            drawn = loudly() do
                result = progress(;
                    label=name,
                    nchains=1,
                    backend=(TermBackend(columns), PlainTextBackend(IOBuffer())),
                ) do run
                    p = open_phase!(chain_at(run, 1), name, Determinate(100))
                    advance!(p, 100)
                    close_phase!(p)
                    :samples
                end
                @test result === :samples
            end
            @test occursin(expected, Term.cleantext(drawn))
        end
    finally
        Term.ACTIVE_CONSOLE_WIDTH[] = saved_width
    end
end

@testset "a zero-step phase renders completed work without inventing iterations" begin
    drawn = loudly() do
        progress(;
            label="test",
            nchains=1,
            backend=(MCMCProgress.TermBackend(), PlainTextBackend(IOBuffer())),
        ) do run
            p = open_phase!(chain_at(run, 1), "Empty", Determinate(0))
            close_phase!(p)
        end
    end
    drawn = Term.cleantext(drawn)
    @test occursin(r"\b0\b", drawn)
    @test occursin("✔", drawn)
end

@testset "a sampling phase's time-remaining clock is not distorted by a slow adaptation before it" begin
    rs0 = run_snapshot(1)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(), rs0)
    end

    warmup = PhaseSnapshot(UInt(1), "Warmup", Determinate(1), 0, UInt64(0), nothing)
    quietly() do
        phase_opened(handle, 1, warmup)
    end
    # Give adaptation an older start without waiting on the scheduler.
    handle.jobs[1].startime -= Dates.Second(1)
    quietly() do
        phase_closed(
            handle,
            1,
            PhaseSnapshot(UInt(1), "Warmup", Determinate(1), 1, UInt64(0), UInt64(1)),
        )
    end

    before_sampling_opened = Dates.now()
    sampling = PhaseSnapshot(UInt(2), "Sampling", Determinate(1000), 0, UInt64(0), nothing)
    quietly() do
        phase_opened(handle, 1, sampling)
    end
    job = handle.jobs[1]

    # Opening a phase resets the job's `startime`, so the estimate excludes adaptation.
    @test job.startime >= before_sampling_opened

    quietly() do
        phase_closed(
            handle,
            1,
            PhaseSnapshot(
                UInt(2),
                "Sampling",
                Determinate(1000),
                1000,
                UInt64(0),
                UInt64(1),
            ),
        )
        teardown(handle, rs0)
    end
end

@testset "tearing down draws where the run ended" begin
    rs0 = run_snapshot(1)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(), rs0)
    end
    sampling = PhaseSnapshot(UInt(1), "Sampling", Determinate(50), 0, UInt64(0), nothing)
    closed = PhaseSnapshot(UInt(1), "Sampling", Determinate(50), 50, UInt64(0), UInt64(1))
    quietly() do
        phase_opened(handle, 1, sampling)
    end

    # The refresh task has stopped, so teardown must draw the closing positions.
    drawn = loudly() do
        phase_closed(handle, 1, closed)
        teardown(handle, RunSnapshot(rs0.label, (ChainSnapshot(1, (closed,), finished),)))
    end
    @test occursin("50", drawn)
    @test occursin("100%", drawn)
end

@testset "interrupting a run stops the progress bar and leaves each chain where it stopped" begin
    rs0 = run_snapshot(2)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(), rs0)
    end

    p1 = PhaseSnapshot(UInt(1), "Warmup", Determinate(100), 40, UInt64(0), nothing)
    p2 = PhaseSnapshot(UInt(2), "Finding step size", Binary(), 0, UInt64(0), nothing)
    quietly() do
        phase_opened(handle, 1, p1)
        phase_opened(handle, 2, p2)
    end
    @test length(handle.pbar.jobs) == 2

    # The calls `end_run!` makes: close the open phases, then tear down.
    p1_closed = PhaseSnapshot(UInt(1), "Warmup", Determinate(100), 40, UInt64(0), UInt64(1))
    p2_closed =
        PhaseSnapshot(UInt(2), "Finding step size", Binary(), 0, UInt64(0), UInt64(1))
    quietly() do
        phase_closed(handle, 1, p1_closed)
        phase_closed(handle, 2, p2_closed)
        teardown(
            handle,
            RunSnapshot(
                rs0.label,
                (
                    ChainSnapshot(1, (p1_closed,), interrupted),
                    ChainSnapshot(2, (p2_closed,), interrupted),
                ),
            ),
        )
    end

    @test handle.pbar.running == false
    @test handle.jobs[1].i == 40  # the position chain 1 had reached when it was cut short
    @test all(job -> job.finished, values(handle.jobs))
end

@testset "an interrupted run using the Term backend still ends and rethrows" begin
    caught = nothing
    quietly() do
        try
            MCMCProgress.display_run(
                "Sampling mymodel",
                2,
                MCMCProgress.TermBackend(),
                MCMCProgress.REFRESH_PERIOD,
            ) do run
                open_phase!(chain_at(run, 1), "Warmup", Determinate(100))
                throw(InterruptException())
            end
        catch exception
            caught = exception
        end
    end
    @test caught isa InterruptException
end

@testset "a failed final render still stops the progress bar" begin
    snapshot = run_snapshot(1)
    handle = quietly() do
        setup(MCMCProgress.TermBackend(DataType[FailingRenderColumn]), snapshot)
    end
    phase = PhaseSnapshot(UInt(1), "Sampling", Binary(), 0, UInt64(0), UInt64(1))
    quietly() do
        phase_opened(handle, 1, phase)
        phase_closed(handle, 1, phase)
    end
    caught, stopped = quietly() do
        try
            teardown(handle, snapshot)
            (nothing, !handle.pbar.running)
        catch err
            (err, !handle.pbar.running)
        finally
            handle.pbar.running && Term.Progress.stop!(handle.pbar)
        end
    end
    @test caught === TERM_RENDER_ERROR
    @test stopped
end

# The text of each line drawn. Lines are placed by moving the cursor to a row,
# and Term's `cleantext` leaves cursor movement codes in, so remove those too.
function plain_lines(drawn)
    text = replace(Term.cleantext(drawn), r"\e\[\d+;1H" => "\n")
    return split(replace(text, r"\e(\[[0-9;?]*[A-Za-z]|[78])" => ""), '\n')
end

@testset "bars are laid out again after the terminal is resized" begin
    saved_width, saved_height = Term.ACTIVE_CONSOLE_WIDTH[], Term.ACTIVE_CONSOLE_HEIGHT[]
    try
        Term.ACTIVE_CONSOLE_WIDTH[], Term.ACTIVE_CONSOLE_HEIGHT[] = 100, 40
        rs0 = run_snapshot(2)
        handle = nothing
        drawn = loudly() do
            handle = setup(MCMCProgress.TermBackend(), rs0)
        end
        # Three rows at the bottom: the title and two chains.
        @test handle.top == 38
        @test occursin("\e[1;37r", drawn)

        warmup = PhaseSnapshot(UInt(1), "Warmup", Determinate(100), 30, UInt64(0), nothing)
        snapshot = RunSnapshot(
            rs0.label,
            (ChainSnapshot(1, (warmup,), nothing), ChainSnapshot(2, (), nothing)),
        )
        drawn = loudly() do
            phase_opened(handle, 1, warmup)
            refresh(handle, snapshot)
        end
        startime = handle.jobs[1].startime
        @test handle.pbar.width == 88
        @test occursin("\e[38;1H", drawn)
        # No resize, so the scroll region is left alone.
        @test !occursin(r"\e\[1;\d+r", drawn)

        Term.ACTIVE_CONSOLE_WIDTH[], Term.ACTIVE_CONSOLE_HEIGHT[] = 50, 20
        drawn = loudly() do
            refresh(handle, snapshot)
        end
        @test handle.top == 18
        @test handle.pbar.width == 45
        @test all(job -> job.width == 45, handle.pbar.jobs)
        @test occursin("\e[1;17r", drawn)
        # Every drawn line fits the narrower terminal, so none wraps.
        @test all(line -> textwidth(line) <= 50, plain_lines(drawn))
        # Resizing keeps the phase's time-remaining clock and position.
        @test handle.jobs[1].startime == startime
        @test handle.jobs[1].i == 30

        drawn = loudly() do
            teardown(handle, snapshot)
        end
        # The whole screen scrolls again, and the cursor is shown again.
        @test occursin("\e[r", drawn)
        @test endswith(drawn, "\e[?25h")
    finally
        Term.ACTIVE_CONSOLE_WIDTH[], Term.ACTIVE_CONSOLE_HEIGHT[] =
            saved_width, saved_height
    end
end

@testset "backend_package names the Term extension" begin
    @test MCMCProgress.backend_package(MCMCProgress.TermBackend()) == "Term"
end
