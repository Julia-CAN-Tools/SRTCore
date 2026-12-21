@enum ExperimentState::UInt8 Idle Ready Running Finished Faulted

mutable struct SystemLifecycle
    prev_start_cmd::Float64
    prev_stop_cmd::Float64
    active::Bool
    elapsed::Float64
    state::ExperimentState
    experiment_id::Float64
    coordinated::Bool
    session::Union{Nothing,Threads.Atomic{UInt64}}
    owner::UInt64
end

SystemLifecycle(; coordinated=false) = SystemLifecycle(0, 0, false, 0, Idle, 0, coordinated, nothing, 0)
SystemLifecycle(a,b,active,t) = SystemLifecycle(a,b,active,t,active ? Running : Idle,0,false,nothing,0)

struct LifecycleSlots
    start_cmd::Int
    stop_cmd::Int
    running::Int
    elapsed::Int
    duration::Int
    reset::Int
    requested_id::Int
    experiment_id::Int
    ready::Int
    faulted::Int
    experiment_state::Int
end

LifecycleSlots(a,b,c,d,e) = LifecycleSlots(a,b,c,d,e,0,0,0,0,0,0)

function bind_lifecycle(params::SignalBuffer)
    base = map(name -> signal_slot(params,name),
               ("start_cmd","stop_cmd","running","elapsed","duration"))
    # Existing systems may already own a reset signal with different semantics.
    haskey(params.schema.index,"requested_id") || return LifecycleSlots(base...)
    extra = map(name -> signal_slot(params,name),
                ("reset","requested_id","experiment_id","ready","faulted","experiment_state"))
    return LifecycleSlots(base...,extra...)
end

"""Bind a coordinated run to the V2 control session that prepared it."""
function bind_experiment!(lc::SystemLifecycle, runtime)
    if lc.coordinated && !isnothing(runtime.monitor)
        lc.session = runtime.monitor.v2.session
    end
    return bind_lifecycle(runtime.params)
end

function _advance!(lc, start, stop, duration, dt, reset, requested)
    starting = start > lc.prev_start_cmd
    stopping = stop > lc.prev_stop_cmd
    lc.prev_start_cmd = start
    lc.prev_stop_cmd = stop
    if reset
        lc.active = false
        lc.elapsed = 0.0
        lc.experiment_id = requested
        lc.owner = isnothing(lc.session) ? 0 : lc.session[]
        lc.state = Ready
        return :prepared
    end
    if lc.state in (Ready,Running) && lc.owner != 0 && lc.session[] != lc.owner
        lc.active = false
        lc.state = Faulted
        return :stopped
    end
    lc.state == Faulted && return :idle
    event = :idle
    if starting && (!lc.coordinated ||
                    (lc.state == Ready && requested == lc.experiment_id && requested > 0))
        lc.active = true
        lc.state = Running
        lc.elapsed = 0.0
        event = :started
    end
    if stopping && lc.active
        lc.active = false
        lc.state = Idle
        return :stopped
    end
    if lc.active
        lc.elapsed += dt
        if lc.elapsed >= duration
            lc.active = false
            lc.state = Finished
            return :stopped
        end
        event == :started || return :running
    end
    return event
end

function _publish_lifecycle!(lc, p, s)
    p[s.running] = Float64(lc.active)
    p[s.elapsed] = lc.elapsed
    if s.requested_id != 0
        p[s.experiment_id] = lc.experiment_id
        p[s.ready] = Float64(lc.state == Ready)
        p[s.faulted] = Float64(lc.state == Faulted)
        p[s.experiment_state] = Float64(Int(lc.state))
    end
    return nothing
end

function fault_lifecycle!(lc::SystemLifecycle, p, s)
    lc.active = false
    lc.state = Faulted
    _publish_lifecycle!(lc,p,s)
end

function update_lifecycle!(lc::SystemLifecycle, p::SignalBuffer, s::LifecycleSlots, dt::Float64)
    extended = s.requested_id != 0
    reset = extended && lc.coordinated && p[s.reset] >= 1
    event = _advance!(lc,p[s.start_cmd],p[s.stop_cmd],p[s.duration],dt,reset,
                      extended ? p[s.requested_id] : 0.0)
    reset && (p[s.reset] = 0.0)
    _publish_lifecycle!(lc,p,s)
    return event
end

function update_lifecycle!(lc::SystemLifecycle, p::AbstractDict{String,Float64}, dt::Float64)
    reset = lc.coordinated && get(p,"reset",0.0) >= 1
    event = _advance!(lc,get(p,"start_cmd",0.0),get(p,"stop_cmd",0.0),
                      get(p,"duration",Inf),dt,reset,get(p,"requested_id",0.0))
    p["running"] = Float64(lc.active)
    p["elapsed"] = lc.elapsed
    if lc.coordinated
        reset && (p["reset"] = 0.0)
        p["experiment_id"] = lc.experiment_id
        p["ready"] = Float64(lc.state == Ready)
        p["faulted"] = Float64(lc.state == Faulted)
        p["experiment_state"] = Float64(Int(lc.state))
    end
    return event
end
