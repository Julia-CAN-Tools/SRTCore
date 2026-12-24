module SRTExperiments
using SystemSimulator
import SRTLogger, SRTMonitor, SRTCANGateway
export experiment_clock, run_experiment
include("Telemetry.jl")
include("OfflineCAN.jl")
include("Deployment.jl")

"""
    experiment_clock(duration, dt; policy)

Build simulation times in seconds from zero using positive finite duration and dt.
Use :range for Julia endpoint-range semantics, or :floor for exactly
floor(Int, duration/dt)+1 samples. The last time need not equal duration when the
interval is not divisible by dt. Reject unknown policies with ArgumentError.
"""
function experiment_clock(duration, dt; policy)
    isfinite(duration) && duration > 0 && isfinite(dt) && dt > 0 || throw(ArgumentError("time"))
    policy == :range && return collect(0.:Float64(dt):Float64(duration))
    policy == :floor && return collect(range(0.;step=Float64(dt),length=floor(Int,duration/dt)+1))
    throw(ArgumentError("clock policy must be :range or :floor"))
end

function start_runtime(model,bus,group,input,dt)
    age = max(UInt64(50_000_000),round(UInt64,5dt*1e9))
    rt = SimulationRuntime(model,bus,group.owner,(input,),group.name,dt;max_age_ns=age)
    submit!(rt,Request(bus.session,rt.target,1,:start)) == :pending || error("start failed")
    rt
end

# Hold the configured initial state until the first command arrives. In
# particular, loading a SIL controller process must not advance the plant.
mutable struct InitialHold{M,S} <: AbstractSystem
    model::M
    initial::S
    waiting::Bool
    missing::Bool
end
function SystemSimulator.fallback_inputs!(m::InitialHold,x)
    m.missing = true
    fallback_inputs!(m.model,x)
end
function SystemSimulator.control_step!(m::InitialHold,x,y,p,dt)
    if m.waiting && m.missing
        copyto!(y.values,m.initial)
    else
        m.waiting = false
        control_step!(m.model,x,y,p,dt)
    end
    m.missing = false
    nothing
end

# Copy the exact input/output pair before the next controller release.
# The relay handles history, callbacks, CSV and monitor publication separately.
function run_controller(bus,model,dt,n,stop)
    state,command,trace = bus.registry.groups
    rt = start_runtime(model,bus,command,state.name,dt)
    w = bind_writer(bus,trace.name,trace.owner)
    sample = SignalBuffer(w)
    count = Ref(0)
    function record(runtime,k,t)
        x,u = runtime.inputs.values,runtime.outputs.values
        sample[1] = count[]*dt
        copyto!(sample.values,2,x,1,length(x))
        copyto!(sample.values,2+length(x),u,1,length(u))
        require_ok(publish!(w,sample,k,sample[1]))
        count[] += 1
    end
    result = SystemSimulator.run!(rt;stop=()->count[] >= n || stop(),on_sample=record)
    rt.fault && error("controller fault")
    count[] == n || error("incomplete controller run")
    result
end

function controller_process(make_controller)
    path,registry,session,settings,n,capacity,history,report = SystemSimulator.endpoint_config()
    bus = attach_control(path,registry,session;capacity,history)
    try
        stats = run_controller(bus,make_controller(settings),settings.dt,n,()->false)
        write(report,stats.missed,stats.worst)
    finally
        close!(bus)
    end
end

"""Collect one record per successful controller update. The returned clock
is controller integration time. releases records actual scheduler indices."""
function run_experiment(registry,clock,settings,make_plant,make_controller,entry;
                        mode,dt,logdir,state_catalog,command_catalog,limits,can_dt,
                        timeout=60.,logfile=nothing,monitor_port=0,observe=nothing)
    mode in (:mil,:sil,:offline_can) || throw(ArgumentError("unsupported experiment mode"))
    mode == :offline_can && dt != can_dt && throw(ArgumentError("CAN timestep"))
    isfinite(timeout) && timeout > 0 || throw(ArgumentError("timeout"))
    n = length(clock)
    n > 0 && clock == range(0.;step=dt,length=n) || throw(ArgumentError("expected uniform clock"))
    x,u = registry.groups
    trace = SignalGroup(:trace,:recorder,("Time",x.names...,u.names...),("s",x.units...,u.units...))
    contract = SignalRegistry((x,u,trace))
    capacity = min(max(n,256),8192)
    history = isnothing(logfile) ? 256 : n
    bus = ControlBus(contract;capacity,history)
    try
        with_telemetry(bus.telemetry,clock,dt,logdir;logfile,monitor_port) do
            plant_model = InitialHold(make_plant(settings),settings.initial_state,true,false)
            if mode == :offline_can
                plant_model = encoded(plant_model,x,state_catalog,nothing)
            end
            plant = start_runtime(plant_model,bus,x,u.name,dt)
            sample_count = Ref(0)
            releases = Vector{UInt64}(undef,n)
            width = length(trace.names)-1
            samples = Matrix{Float64}(undef,width,n)
            state,command = SignalBuffer(x),SignalBuffer(u)
            function collect_trace(lane,seq,k,t,valid)
                lane.group == 3 || return
                valid && seq == sample_count[]+1 && seq <= n || error("trace gap")
                i = Int(seq)
                releases[i] = k
                values = lane.buffer.values
                copyto!(samples,(i-1)*width+1,values,2,width)
                copyto!(state.values,1,values,2,length(state))
                copyto!(command.values,1,values,length(state)+2,length(command))
                isnothing(observe) || observe(i-1,clock[i],state,command)
                sample_count[] = i
            end
            deadline = monotonic_ns()+round(UInt64,(timeout+last(clock))*1e9)
            function controller_worker(done)
                if mode == :sil
                    config = (bus.path,contract,bus.session,settings,n,capacity,history)
                    return mktemp() do report,io
                        SystemSimulator.run_endpoint(entry,(config...,report),done)
                        (;missed=read(io,UInt64),worst=read(io,UInt64))
                    end
                end
                model = make_controller(settings)
                if mode == :offline_can
                    model = encoded(model,u,command_catalog,limits)
                end
                run_controller(bus,model,dt,n,done)
            end
            stats = run_control_workers!(bus,done -> SystemSimulator.run!(plant;stop=done),
                controller_worker;stop=()->monotonic_ns() >= deadline,observe=collect_trace)
            require_ok(stats.telemetry)
            plant.fault && error("plant fault")
            sample_count[] == n || error("incomplete trace or staging overflow")
            worst = max(stats.first.worst,stats.second.worst)
            (;time=clock,samples,releases,worst_lateness_ns=worst,dropped=stats.dropped)
        end
    finally
        close!(bus)
    end
end
end
