export SimulationRuntime, tick!, submit!, service!, inhibit!, Request, acknowledge

"""
One command addressed to a runtime in a specific bus session. The ID
orders commands from a single producer, and the entries carry parameter
slot/value pairs. After submission the runtime owns the request contents.
The producer reads the outcome with `acknowledge`.
"""
mutable struct Request
    session::UInt64
    target::Symbol
    id::UInt64
    operation::Symbol
    entries::Vector{Pair{Int,Float64}}
    issued::UInt64
    @atomic status::Symbol
end
"""
Create a pending request for a session and target, copying slot/value entries and recording
monotonic issue time. IDs must be nonzero when submitted.
"""
Request(session,target,id,op,entries=Pair{Int,Float64}[]) =
    Request(session,target,id,op,copy(entries),monotonic_ns(),:pending)
"""
Read the request status atomically without consuming or waiting for it.
"""
acknowledge(req) = @atomic req.status

"""
Connect one group reader to the runtime's combined input buffer. Read
into `scratch` first, then use the precomputed source and destination
slot pairs to copy values after every group passes validation.
"""
struct InputBinding{R}
    reader::R
    scratch::SignalBuffer
    pairs::Vector{IndexPair}
end

"""
Own the model, bound bus endpoints, preallocated buffers and command
state for a single model loop. Construction resolves names and calls
the setup hooks. Each tick services requests, gathers a usable set of
inputs, calls the active model and publishes its output group.
"""
mutable struct SimulationRuntime{S,B,I,W,P}
    system::S
    bus::B
    target::Symbol
    bindings::I
    writer::W
    parameter_writer::P
    inputs::SignalBuffer
    outputs::SignalBuffer
    params::SignalBuffer
    candidate::SignalBuffer
    dt::Float64
    max_skew_ns::UInt64
    queue::SpscQueue{Request}
    last_id::UInt64
    last_result::Symbol
    active::Bool
    fault::Bool
    inhibited::Threads.Atomic{Bool}
end

# Bind and allocate all signal storage before the first tick. The model owns
# exactly one output group; each input binding has an independent read cursor.
"""
Bind model inputs, outputs and optional parameter publication to a bus and allocate tick
storage. Require positive finite dt in seconds and unique input names; the runtime starts
inactive.
"""
function SimulationRuntime(system::AbstractSystem,bus,target,groups::Tuple,output,dt;
                           max_age_ns=typemax(UInt64),max_skew_ns=typemax(UInt64),
                           parameter_group=nothing,capacity=32)
    isfinite(dt) && dt > 0 || throw(ArgumentError("invalid period"))
    readers = map(name -> bind_reader(bus,name;max_age_ns),groups)
    names = String[]
    for r in readers
        append!(names,r.schema.names)
    end
    allunique(names) || throw(ArgumentError("conflicting input slots"))
    inputs = SignalBuffer(names)
    bindings = map(readers) do r
        InputBinding(r,SignalBuffer(r),compute_index_pairs(r.schema,inputs.schema,r.schema.names))
    end
    params = SignalBuffer(parameter_names(system))
    initialize_parameters!(system,params)
    pw = isnothing(parameter_group) ? nothing : bind_writer(bus,parameter_group,target)
    w = bind_writer(bus,output,target)
    rt = SimulationRuntime(system,bus,target,bindings,w,pw,inputs,SignalBuffer(w),params,
        copy(params),Float64(dt),UInt64(max_skew_ns),SpscQueue{Request}(capacity),
        UInt64(0),:rejected,false,false,Threads.Atomic{Bool}(false))
    bind!(system,rt)
    rt
end

"""
Latch runtime inhibition atomically. Subsequent ticks publish invalid zero output; this
operation does not clear itself.
"""
inhibit!(rt::SimulationRuntime) = (rt.inhibited[] = true)
"""
Queue a pending request after checking session, target and nonzero ID. Return its atomic
status; reject mismatched requests and mark queue overflow as :full.
"""
function submit!(rt,req)
    acknowledge(req) == :pending || return acknowledge(req)
    if req.session != rt.bus.session || req.target != rt.target || req.id == 0
        @atomic req.status = :rejected
    elseif !try_push!(rt.queue,req)
        @atomic req.status = :full
    end
    acknowledge(req)
end

"""Opt in only when the model can reinitialize all state while inactive."""
reset_model!(::AbstractSystem,params) = false

"""
Apply one lifecycle or parameter request at step k and time t. Return :applied, :rejected or
:fault; validate the complete parameter candidate before committing it.
"""
function apply!(rt,req,k,t)
    if req.operation == :stop
        rt.active = false
        return :applied
    end
    (rt.inhibited[] || rt.fault || bus_status(rt.bus) != SNAPSHOT_OK) && return :fault
    if req.operation == :start
        rt.active = true
        return :applied
    elseif req.operation == :reset
        rt.active && return :rejected
        reset_model!(rt.system,rt.params) || return :rejected
        fill!(rt.outputs,0.)
        return :applied
    elseif req.operation == :parameters
        isempty(req.entries) && return :rejected
        # Stage the entire patch: one invalid entry must not partly update live parameters.
        sync_values!(rt.candidate,rt.params)
        for (i,v) in req.entries
            1 <= i <= length(rt.params) && isfinite(v) || return :rejected
            rt.candidate[i] = v
        end
        valid_monitor_parameters(rt.system,rt.candidate) || return :rejected
        parameters_updated!(rt.system,rt.candidate)
        sync_values!(rt.params,rt.candidate)
        if rt.parameter_writer !== nothing
            publish!(rt.parameter_writer,rt.params,k,t) == SNAPSHOT_OK || error("parameter publication failed")
        end
        return :applied
    end
    :rejected
end

# Single sequencer, single consumer. Retain the newest result for retry.
"""
Consume at most one queued request at the model tick boundary. Leave the queue untouched when empty.
"""
function service!(rt,k,t)
    req = try_pop!(rt.queue)
    isnothing(req) && return
    process_request!(rt,req,k,t)
end

"""
Apply a new request and publish its atomic result. Reuse the newest result for an equal ID,
expire older IDs and latch model faults on application errors.
"""
function process_request!(rt,req,k,t)
    # Retrying the newest ID returns its result without repeating side effects.
    if req.id <= rt.last_id
        @atomic req.status = req.id == rt.last_id ? rt.last_result : :expired
        return
    end
    rt.last_id = req.id
    rt.last_result = try
        apply!(rt,req,k,t)
    catch exception
        exception isa InterruptException && rethrow()
        rt.fault = true
        rt.active = false
        :fault
    end
    @atomic req.status = rt.last_result
    nothing
end

# Read every input into scratch first. Only commit a complete, valid set to the
# model buffer. Input age and skew determine whether a sample is usable.
"""
Read all input bindings into scratch storage and commit only a complete valid set. Return a
bus status and enforce the maximum acquisition skew in nanoseconds.
"""
function gather!(rt)
    lo,hi = typemax(UInt64),UInt64(0)
    for binding in rt.bindings
        result = read_snapshot!(binding.scratch,binding.reader)
        result.status in (SNAPSHOT_OK,UNCHANGED) || return result.status
        m = result.metadata
        lo,hi = min(lo,m.timestamp_ns),max(hi,m.timestamp_ns)
    end
    !isempty(rt.bindings) && hi-lo > rt.max_skew_ns && return STALE
    for binding in rt.bindings
        copy_by_pairs!(rt.inputs.values,binding.scratch.values,binding.pairs)
    end
    SNAPSHOT_OK
end

"""
Service one request, gather inputs, execute a healthy active model and publish output.
Return the input or publication status; failures publish invalid zero and model exceptions
latch a fault. k is a logical step and t is seconds.
"""
function tick!(rt::SimulationRuntime,k,t;allow_missing=false)
    service!(rt,k,t)
    status = rt.active && !rt.inhibited[] && !rt.fault ? gather!(rt) : INVALID
    try
        # Only an active, healthy model can opt into a missing-input fallback.
        if allow_missing && rt.active && !rt.fault && !rt.inhibited[] &&
           status in (NO_DATA, STALE, INVALID, BUSY) && !isempty(rt.bindings)
            fallback_inputs!(rt.system, rt.inputs) && (status = SNAPSHOT_OK)
        end
        if status == SNAPSHOT_OK
            control_step!(rt.system,rt.inputs,rt.outputs,rt.params,rt.dt)
            all(isfinite,rt.outputs.values) || error("non-finite output")
        end
    catch exception
        exception isa InterruptException && rethrow()
        rt.fault = true
        rt.active = false
        status = INVALID
    end
    rt.inhibited[] && (status = INVALID)
    status == SNAPSHOT_OK || fill!(rt.outputs,0)
    result = publish!(rt.writer,rt.outputs,k,t;valid=status==SNAPSHOT_OK)
    result == SNAPSHOT_OK ? status : result
end
