struct UnprintableDiagnostic end
Base.print(::IO, ::UnprintableDiagnostic) = error("cannot print diagnostic")

struct ZeroBasedRows{T} <: AbstractVector{T}
    rows::Vector{T}
end
Base.size(rows::ZeroBasedRows) = size(rows.rows)
Base.axes(rows::ZeroBasedRows) = (0:(length(rows)-1),)
Base.getindex(rows::ZeroBasedRows, i::Int) = rows.rows[i+1]

@testset "diagnostics are shared, owned snapshots with live and final text" begin
    left, right = MCMCProgress.RecordingBackend(), MCMCProgress.RecordingBackend()
    clock = ClockBackend()
    io, calls = IOBuffer(), Ref(0)
    live = ""
    rows = [(draws=0, divergences=0), (draws=0, divergences=2)]
    source = () -> begin
        calls[] += 1
        rows[1] = (draws=calls[], divergences=0)
        rows[2] = (draws=calls[], divergences=2)
        ZeroBasedRows(rows)
    end
    quick_run(
        (PlainTextBackend(io), left, right, clock);
        nchains=2,
        diagnostics=source,
    ) do run
        open_phase!(chain_at(run, 1), "Sampling", Binary())
        # A refresh already in flight can precede the new phase.
        target = refresh_count(clock) + 2
        @test timedwait(() -> refresh_count(clock) >= target, 10.0) === :ok
        live = String(take!(io))
    end
    snapshots = [call[2] for call in left.calls if call[1] in (:refresh, :teardown)]
    @test all(a === b for (a, b) in zip(left.calls, right.calls))
    @test calls[] == length(snapshots)
    @test Tuple(last(snapshots).diagnostics) ==
          ((draws=calls[], divergences=0), (draws=calls[], divergences=2))
    rows[1] = (draws=999, divergences=999)
    @test first(snapshots).diagnostics[1] == (draws=1, divergences=0)
    @test length(split(live, '\n'; keepempty=false)) == 1
    @test occursin("Sampling", live) && occursin("divergences=0", live)
    text = String(take!(io))
    @test occursin("finished", text) && occursin("draws=$(calls[]), divergences=2", text)
end

@testset "diagnostic vectors accept named tuples with an abstract element type" begin
    io = IOBuffer()
    progress(
        _ -> nothing;
        label="Rows",
        nchains=2,
        backend=PlainTextBackend(io),
        diagnostics=()->ZeroBasedRows(Any[(value=11,), (value=22,)]),
    )
    lines = split(String(take!(io)), '\n'; keepempty=false)
    @test occursin("chain 1/2", lines[1]) && occursin("value=11", lines[1])
    @test occursin("chain 2/2", lines[2]) && occursin("value=22", lines[2])
end

@testset "a failed final diagnostics source still cleans up displays" begin
    for fail_body in (false, true)
        recorder = MCMCProgress.RecordingBackend()
        body_error = ErrorException("sampling failed")
        caller = current_task()
        source = () -> begin
            current_task() === caller || return ((;),)
            return fail_body ? error("diagnostics failed") : ()
        end
        caught = Logging.with_logger(Logging.NullLogger()) do
            try
                quick_run(recorder; diagnostics=source) do _
                    fail_body && throw(body_error)
                end
            catch exception
                exception
            end
        end
        @test fail_body ? caught === body_error : caught isa ArgumentError
        @test last(call_names(recorder)) == :teardown
        @test final_snapshot(recorder).diagnostics === nothing
    end
end

@testset "Term keeps diagnostic entries within one row and the bar width" begin
    initial = run_snapshot(3)
    rows = ((status="first\nsecond\t" * repeat("x", 100),), (;), (status="last",))
    handle = quietly(() -> setup(TermBackend(), initial))
    old_top = handle.top
    snapshot = RunSnapshot(initial.label, initial.chains, rows)
    output = loudly(() -> refresh(handle, snapshot))
    @test occursin("\e[$(old_top - 1);1H\n\n\e[$(old_top - 2);1H", output)
    plain = plain_lines(output)
    lines = filter(line -> occursin(": status=", line), plain)
    @test length(lines) == 2
    @test any(line -> occursin("first second ", line), lines)
    @test all(line -> textwidth(line) <= handle.pbar.width, lines)
    cleared = loudly(() -> refresh(handle, initial))
    @test occursin("\e[J", cleared)
    @test !occursin("status=", cleared)
    final = RunSnapshot(initial.label, initial.chains, ((;), (status="final",), (;)))
    @test occursin("status=final", loudly(() -> teardown(handle, final)))
end

@testset "disabling the display skips diagnostics" begin
    result = progress(
        _ -> :sampled;
        label="Sampling",
        nchains=1,
        backend=(),
        diagnostics=()->error("no display"),
    )
    @test result === :sampled
end

@testset "Term restores the cursor when formatting diagnostics fails" begin
    snapshot = run_snapshot(1)
    handle = quietly(() -> setup(TermBackend(), snapshot))
    broken =
        RunSnapshot(snapshot.label, snapshot.chains, ((value=UnprintableDiagnostic(),),))
    output = loudly() do
        @test_throws "cannot print diagnostic" teardown(handle, broken)
    end
    @test occursin("\e[?25h", output)
end
