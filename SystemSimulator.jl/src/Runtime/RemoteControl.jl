export RemoteControl, remote_tick!

"""
Bridge a target's request and acknowledgement groups to its runtime.
Keep one decoded request and matching payload buffers for reuse. A
pending reply prevents the request slot from being reused before its
acknowledgement is published.
"""
mutable struct RemoteControl{R,W}
    requests::R
    replies::W
    payload::SignalBuffer
    status::SignalBuffer
    request::Request
    pending::Bool
end

"""Bind before startup. Remote control replaces the local request producer."""
function RemoteControl(rt;max_age_ns=1_000_000_000)
    bus,target = rt.bus,rt.target
    r = bind_reader(bus,Symbol(target,:_request);max_age_ns)
    w = bind_writer(bus,Symbol(target,:_ack),target)
    expected = command_groups(target,signal_names(rt.params))
    Tuple(r.schema.names) == expected[1].names && Tuple(w.schema.names) == expected[2].names ||
        throw(ArgumentError("command layout"))
    req = Request(bus.session,target,0,:stop)
    # A patch has at most one entry per parameter. Reserve that space at setup.
    sizehint!(req.entries,length(rt.params))
    RemoteControl(r,w,SignalBuffer(r),SignalBuffer(w),req,false)
end

"""
Decode operation and parameter-presence flags from buf into the reusable request. Return
false for malformed fields; entries may be partially changed on failure.
"""
function decode_request!(req,buf)
    index = buf[1]
    isinteger(index) && 1 <= index <= length(OPERATIONS) || return false
    req.operation = OPERATIONS[Int(index)]
    empty!(req.entries)
    for i in 1:((length(buf)-1)÷2)
        flag = buf[2i]
        flag == 0 && continue
        flag == 1 || return false
        push!(req.entries,i=>buf[2i+1])
    end
    (req.operation == :parameters) != isempty(req.entries)
end

"""
Read and process at most one remote request unless a reply is pending. Return whether a
request was handled; inhibit the runtime on a failed request transport.
"""
function receive_request!(rt,port,k,t)
    port.pending && return false
    bus_status(rt.bus) == SNAPSHOT_OK || (inhibit!(rt); return false)
    has_update(port.requests) || return false
    result = read_snapshot!(port.payload,port.requests)
    result.status in (NO_DATA,UNCHANGED,BUSY) && return false
    if result.status != SNAPSHOT_OK
        inhibit!(rt)
        return false
    end
    req = port.request
    req.id = result.metadata.step
    if decode_request!(req,port.payload)
        process_request!(rt,req,k,t)
    else
        @atomic req.status = :rejected
    end
    true
end

"""Process at most one request, run the tick and acknowledge its outcome.
A busy reply is retried without applying the model change again."""
function remote_tick!(rt,port,k,t;kwargs...)
    received = receive_request!(rt,port,k,t)
    result = tick!(rt,k,t;kwargs...)
    if received
        status = acknowledge(port.request)
        if status == :applied && (rt.fault || (rt.active && result != SNAPSHOT_OK))
            status = :fault
            inhibit!(rt)
        end
        port.status[1] = something(findfirst(==(status),RESULTS),3)
        port.pending = true
    end
    # Retain a busy acknowledgement; reapplying its request would duplicate model changes.
    if port.pending
        status = publish!(port.replies,port.status,port.request.id,t)
        status == SNAPSHOT_OK && (port.pending = false)
        status in (SNAPSHOT_OK,BUSY) || inhibit!(rt)
    end
    result
end
