export run_periodic!, run!

"""
    run_periodic!(tick, stop, period_ns::UInt64; epoch=monotonic_ns())

Call tick(step, actual_release_ns) against absolute monotonic deadlines until stop()
returns true. period_ns must be positive; epoch is in monotonic nanoseconds.
Yield while early and skip missed releases rather than running catch-up ticks.
Return (; missed, worst), where missed counts skipped releases and worst is the
maximum lateness relative to the deadline considered before skipping, in nanoseconds.
Exceptions from tick or stop propagate to the caller, which owns cleanup.
"""
function run_periodic!(tick,stop,period_ns::UInt64;epoch=monotonic_ns())
    period_ns > 0 || throw(ArgumentError("period"))
    k = missed = worst = UInt64(0)
    while !stop()
        due = epoch+k*period_ns
        now = monotonic_ns()
        if now < due
            yield()
            continue
        end
        skip = (now-due) ÷ period_ns
        missed += skip
        k += skip
        worst = max(worst,now-due)
        tick(k,now)
        k += 1
    end
    (;missed,worst)
end


"""
    run!(runtime; stop, remote=nothing)

Run exactly one model against its bus, using the freshest inputs available at
each release. The caller owns the bus and may attach independent services.
Missed releases are counted by the scheduler; the model still uses its fixed dt.
"""
function run!(runtime::SimulationRuntime; stop=()->false, remote=nothing)
    period_ns = round(UInt64, runtime.dt * 1e9)
    epoch = monotonic_ns()
    # Typed references avoid boxed loop counters in the periodic callback.
    last_step = Ref{UInt64}(0)
    last_time = Ref{Float64}(0.0)
    try
        run_periodic!(() -> stop() || runtime.fault || runtime.inhibited[] ||
                           bus_status(runtime.bus) != SNAPSHOT_OK, period_ns; epoch) do step, _
            time = Float64(step) * runtime.dt
            last_step[] = step
            last_time[] = time
            # There is no peer-step barrier in a free-running model.
            if remote === nothing
                tick!(runtime, step, time; expected=nothing, allow_missing=true)
            else
                remote_tick!(runtime, remote, step, time; expected=nothing, allow_missing=true)
            end
        end
    finally
        # Invalidate our last output immediately, so readers cannot use it as a
        # fresh command. A gateway independently enforces age and zero output.
        runtime.active = false
        inhibit!(runtime)
        fill!(runtime.outputs, 0.0)
        deadline = monotonic_ns() + 10_000_000
        while publish!(runtime.writer, runtime.outputs, last_step[], last_time[]; valid=false) == BUSY
            monotonic_ns() >= deadline && break
            yield()
        end
    end
end
