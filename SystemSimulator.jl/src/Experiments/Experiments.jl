export lockstep, worker, require_ok

"""
Return nothing for SNAPSHOT_OK; throw an experiment error for any other bus status.
"""
require_ok(status) = status == SNAPSHOT_OK ? nothing : error("experiment failed: $status")

# An offline coordinator can expose paired samples to any application callback.
"""
Invoke the optional observation callback with step, simulation time, state and command
buffers. Passing nothing disables observation; callbacks must copy values they retain.
"""
observe!(::Nothing,k,t,x,u) = nothing
"""
Invoke the optional observation callback with step, simulation time, state and command
buffers. Passing nothing disables observation; callbacks must copy values they retain.
"""
observe!(callback,k,t,x,u) = callback(k,t,x,u)

"""
Yield until reader r supplies exactly step k into dst. Throw on timeout in seconds, a bus
fault, an unexpected step, or worker exit without the requested sample.
"""
function await_step!(dst,r,k,timeout,process=nothing)
    start = monotonic_ns()
    while true
        exited = !isnothing(process) && process_exited(process)
        require_ok(bus_status(r.bus))
        if exited || has_update(r)
            result = read_snapshot!(dst,r)
            if result.status == SNAPSHOT_OK
                result.metadata.step == k || error("unexpected step at $k")
                return
            end
            result.status in (BUSY,NO_DATA,UNCHANGED) || require_ok(result.status)
            exited && error("controller exited at step $k")
        end
        monotonic_ns()-start < timeout*1e9 || error("timeout at step $k")
        yield()
    end
end

# The initiating process sends trusted startup configuration through stdin.
# Only the bus carries model data after startup.
"""
Read trusted startup configuration from stdin, attach to the experiment bus and execute the
controller factory once per clock entry. Always close the attachment.
"""
function worker(make_controller)
    registry,path,session,clock,settings,timeout = deserialize(stdin)
    bus = attach_bus(path,registry,session)
    try
        control = make_controller(bus,settings)
        state = bind_reader(bus,:plant_state)
        scratch = SignalBuffer(state)
        for i in eachindex(clock)
            await_step!(scratch,state,i-1,timeout)
            require_ok(control(i-1,clock[i]))
        end
    finally
        close!(bus)
    end
end

"""
Start a Julia worker in the active project, passing serialized configuration through a
finite stdin stream. Return the process without waiting for completion.
"""
function launch(entry,config)
    project = dirname(Base.active_project())
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project -e $entry`
    # Supply a finite input stream without waiting for child compilation.
    mktemp() do _,io
        serialize(io,config)
        flush(io)
        seekstart(io)
        run(pipeline(cmd;stdin=io,stderr=stderr);wait=false)
    end
end

"""
    lockstep(registry, clock, settings, make_plant, make_controller, entry;
             mode=:mil, timeout=60.0, telemetry=nothing)

Run a finite experiment on a nonempty, finite, strictly increasing clock in seconds.
Factories bind models to the supplied bus and settings. The plant factory publishes
x0 during setup; the plant then advances only after command k is available. MIL runs
both factories locally; SIL starts a controller worker using entry in the active project.

timeout bounds each peer wait in seconds. telemetry, when supplied, receives
(k, time, state_buffer, command_buffer) after a matching pair is available; copy any
values retained beyond the callback. Return (; time=clock, samples), with state rows
followed by command rows and one column per clock entry. Close the bus and retire
any worker on success or failure; unexpected steps and worker failures throw.
"""
function lockstep(registry,clock,settings,make_plant,make_controller,entry;
                  mode=:mil,timeout=60.0,telemetry=nothing)
    mode in (:mil,:sil) || throw(ArgumentError("expected :mil or :sil"))
    isfinite(timeout) && timeout > 0 || throw(ArgumentError("timeout"))
    !isempty(clock) && all(isfinite,clock) && all(>(0),diff(clock)) ||
        throw(ArgumentError("invalid clock"))
    bus = mode == :mil ? LocalSignalBus(registry) : SharedMemoryBus(registry)
    child = nothing
    try
        plant = make_plant(bus,settings)
        state = bind_reader(bus,:plant_state)
        command = bind_reader(bus,:controller_command)
        x,u = SignalBuffer(state),SignalBuffer(command)
        samples = Matrix{Float64}(undef,length(x)+length(u),length(clock))
        if mode == :sil
            child = launch(entry,(registry,bus.path,bus.session,clock,settings,timeout))
        end
        control = mode == :mil ? make_controller(bus,settings) : nothing
        for i in eachindex(clock)
            k = i-1
            await_step!(x,state,k,timeout)
            isnothing(control) || require_ok(control(k,clock[i]))
            await_step!(u,command,k,timeout,child)
            observe!(telemetry,k,clock[i],x,u)
            copyto!(samples,(i-1)*size(samples,1)+1,x.values,1,length(x))
            copyto!(samples,(i-1)*size(samples,1)+1+length(x),u.values,1,length(u))
            i == lastindex(clock) || require_ok(plant(k,clock[i],clock[i+1]))
        end
        if !isnothing(child)
            timedwait(() -> process_exited(child),timeout) == :ok || error("shutdown timeout")
            success(child) || error("controller failed")
        end
        (;time=clock,samples)
    finally
        close!(bus)
        if !isnothing(child) && process_running(child)
            kill(child)
            timedwait(() -> process_exited(child),2) == :ok || kill(child,Base.SIGKILL)
            wait(child)
        end
    end
end
