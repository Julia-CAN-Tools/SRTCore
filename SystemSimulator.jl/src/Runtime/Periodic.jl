export run_periodic!, run!, run_pair!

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
function run!(runtime::SimulationRuntime; stop=()->false, remote=nothing, on_sample=nothing)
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
            status = if remote === nothing
                tick!(runtime, step, time; allow_missing=true)
            else
                remote_tick!(runtime, remote, step, time; allow_missing=true)
            end
            if on_sample !== nothing && status == SNAPSHOT_OK
                on_sample(runtime,step,time)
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

"""Run two connected models and their telemetry relay on three static Julia
threads. Call once from the main thread outside threaded regions. The stop
predicate is shared by both models and must be thread-safe."""
function run_pair!(plant::SimulationRuntime,controller::SimulationRuntime;
                   stop,remotes=(nothing,nothing),observe=nothing)
    bus = plant.bus
    bus isa ControlBus && controller.bus === bus || throw(ArgumentError("expected common ControlBus"))
    for (rt,output,input) in ((plant,1,2),(controller,2,1))
        rt.writer isa ControlWriter && rt.writer.group == output &&
            any(b -> b.reader isa ControlReader && b.reader.group == input,rt.bindings) ||
            throw(ArgumentError("expected reciprocal control bindings"))
    end
    stats = run_control_workers!(bus,
        done -> run!(plant;stop=done,remote=remotes[1]),
        done -> run!(controller;stop=done,remote=remotes[2]);stop,observe)
    (;plant=stats.first,controller=stats.second,telemetry=stats.telemetry,dropped=stats.dropped)
end

"""Run two cooperating producers and one telemetry relay. Each producer
accepts a shared stop predicate and must release its resources on exit."""
function run_control_workers!(bus::ControlBus,first_worker,second_worker;stop,observe=nothing)
    Threads.nthreads(:default) >= 3 || throw(ArgumentError("need three default threads"))
    halted = Threads.Atomic{Bool}(false)
    finished = Threads.Atomic{Int}(0)
    results = Vector{Any}(undef,2)
    done = () -> halted[] || stop()
    relay = Ref(SNAPSHOT_OK)
    Threads.@threads :static for i in 1:3
        try
            if i == 3
                relay[] = run_telemetry!(bus;stop=() -> finished[] == 2,observe)
            else
                results[i] = i == 1 ? first_worker(done) : second_worker(done)
            end
        finally
            halted[] = true
            i != 3 && Threads.atomic_add!(finished,1)
        end
    end
    (;first=results[1],second=results[2],telemetry=relay[],dropped=telemetry_drops(bus))
end
