"""Attach optional observers to the trace history produced by the native relay.
Write a CSV only after successful completion. The caller owns the session."""
function with_telemetry(run, bus, clock, dt, logdir; logfile=nothing, monitor_port=0)
    logfile === nothing && monitor_port == 0 && return run()
    0 <= monitor_port <= 65535 || throw(ArgumentError("monitor port"))
    path = if logfile !== nothing
        basename(logfile) == logfile && endswith(logfile, ".csv") ||
            throw(ArgumentError("expected a CSV basename"))
        mkpath(logdir)
        file = joinpath(logdir, logfile)
        any(f -> ispath(f) || islink(f), (file, file*".index")) && error("log exists")
        file
    end
    trace = only(g for g in bus.registry.groups if g.name == :trace)
    names,units = trace.names,trace.units
    reader = bind_reader(bus,:trace)
    mon = nothing
    task = nothing
    stop = Threads.Atomic{Bool}(false)
    try
        if monitor_port > 0
            period = round(Int, dt*1000)
            period > 0 && isapprox(dt*1000, period) || throw(ArgumentError("V2 needs whole ms"))
            mon = SRTMonitor.serve(reader; out_port=monitor_port, period_ms=period,
                                  batch_size=1, metadata=Dict(n=>(unit=v,) for (n,v) in zip(names,units)))
            task = @async SRTMonitor.run_monitor!(mon, reader; stop=()->stop[],
                                                 period_ns=UInt64(period*1_000_000))
        end
        result = run()
        # Disk I/O begins only after successful model execution, outside the step callback.
        if path !== nothing
            report = SRTLogger.record_history!(bind_reader(bus,:trace), path, length(clock))
            report.complete || error("incomplete trace: $report")
        end
        result
    finally
        stop[] = true
        try
            isnothing(task) || wait(task)
        finally
            isnothing(mon) || SRTMonitor.close_monitor!(mon)
        end
    end
end
