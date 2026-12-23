export lockstep, worker, require_ok

require_ok(status) = status == SNAPSHOT_OK ? nothing : error("experiment failed: $status")

# An offline coordinator can expose paired samples to any application callback.
observe!(::Nothing,k,t,x,u) = nothing
observe!(callback,k,t,x,u) = callback(k,t,x,u)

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

"""The plant callback publishes x0 during setup, then advances only on command k."""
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
