export command_groups, CommandClient, issue!, poll_ack!, wait_ack!

# A single sequencer per target. The step field holds the exact UInt64 request ID.
# One outstanding transaction keeps a latest-value transport lossless for commands.
const OPERATIONS = (:parameters,:start,:stop,:reset)
const RESULTS = (:applied,:rejected,:fault,:expired)
"""
Build request and acknowledgement signal groups for a target and ordered parameter names.
Request IDs travel in record metadata, not Float64 payload slots.
"""
function command_groups(target,names)
    fields = ["operation"]
    for name in names
        push!(fields,"set."*name,"value."*name)
    end
    (SignalGroup(Symbol(target,:_request),:coordinator,fields,fill("1",length(fields))),
     SignalGroup(Symbol(target,:_ack),target,["status"],["1"]))
end
"""
Coordinator-side state for one target's command stream. Reuse the payload
and acknowledgement buffers, and hold the current request ID until a
matching reply is decoded. Call from a single sequencer.
"""
mutable struct CommandClient{W,R}
    writer::W
    replies::R
    payload::SignalBuffer
    status::SignalBuffer
    id::UInt64
    pending::Bool
end
"""
Claim the target's coordinator request writer and bind its acknowledgement reader. Permit
one outstanding transaction at a time.
"""
function CommandClient(bus,target)
    w = bind_writer(bus,Symbol(target,:_request),:coordinator)
    r = bind_reader(bus,Symbol(target,:_ack))
    CommandClient(w,r,SignalBuffer(w),SignalBuffer(r),UInt64(0),false)
end
"""
Validate and publish an operation with optional parameter slot/value entries. Return
:pending on publication or a rejection/full/fault status; reserve the transaction slot until
acknowledged.
"""
function issue!(c::CommandClient,op,entries=())
    c.pending && return :full
    index = findfirst(==(op),OPERATIONS)
    isnothing(index) && return :rejected
    (op == :parameters) == isempty(entries) && return :rejected
    fill!(c.payload,0)
    c.payload[1] = index
    for (slot,v) in entries
        1 <= slot <= (length(c.payload)-1)÷2 && isfinite(v) || return :rejected
        c.payload[2slot] == 0 || return :rejected
        c.payload[2slot] = 1
        c.payload[2slot+1] = v
    end
    c.id == typemax(UInt64) && return :expired
    result = publish!(c.writer,c.payload,c.id+1,0.)
    result == BUSY && return :full
    result == SNAPSHOT_OK || return :fault
    # Reserve the ID only after the bus accepts the publication.
    c.id += 1
    c.pending = true
    :pending
end
"""
Poll the outstanding command and return its decoded result, :pending or :idle. Reject
mismatched IDs and malformed status codes as :fault.
"""
function poll_ack!(c::CommandClient)
    c.pending || return :idle
    result = read_snapshot!(c.status,c.replies)
    result.status in (NO_DATA,BUSY,UNCHANGED) && return :pending
    result.status == SNAPSHOT_OK && result.metadata.step == c.id || return :fault
    code = c.status[1]
    isinteger(code) && 1 <= code <= length(RESULTS) || return :fault
    c.pending = false
    RESULTS[Int(code)]
end
"""
Yield for an acknowledgement up to timeout seconds. Return :timeout without freeing the
pending slot, because the remote operation may still complete.
"""
function wait_ack!(c::CommandClient,timeout)
    isfinite(timeout) && timeout > 0 || throw(ArgumentError("timeout"))
    start = monotonic_ns()
    while monotonic_ns()-start < timeout*1e9
        status = poll_ack!(c)
        status == :pending || return status
        yield()
    end
    # Keep the slot reserved until explicitly drained or the session is retired.
    :timeout
end
