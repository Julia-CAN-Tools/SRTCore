"""
Validated schema entry used when decoding requests. The wire ID resolves to
a local slot, an allowed operation and inclusive numeric bounds. Slot zero
means the field is read-only.
"""
struct V2Field
    id::UInt32
    slot::Int
    op::UInt8
    minimum::Float64
    maximum::Float64
end

"""
One parsed command with local slot/value entries and an atomic reply status.
Zero means pending. The service task or validator sets the final status, and
the socket reply task writes it to the client.
"""
struct V2Request
    session::UInt64
    id::UInt64
    op::UInt8
    entries::Vector{Pair{Int,Float64}}
    status::Threads.Atomic{UInt8}
end

# Only the producer advances head, only the writer advances tail. One row
# stays reserved to distinguish an empty ring from a full one.
"""
Bounded queue of telemetry rows and the step, time and session for each row.
The producer commits by advancing head after filling a row. The consumer
advances tail after copying that row into writer-owned storage.
"""
mutable struct BatchRing
    data::Vector{Vector{Float64}}
    steps::Vector{UInt64}
    times::Vector{Float64}
    sessions::Vector{Int}
    head::Threads.Atomic{Int}
    tail::Threads.Atomic{Int}
    dropped::Threads.Atomic{Int}
end
"""
Allocate a telemetry ring for n fields and capacity usable rows, reserving one extra row to
distinguish full from empty.
"""
function BatchRing(n, capacity)
    k = capacity + 1
    return BatchRing([zeros(n) for _ in 1:k], zeros(UInt64,k), zeros(k), zeros(Int,k),
                     Threads.Atomic{Int}(1), Threads.Atomic{Int}(1), Threads.Atomic{Int}(0))
end
"""
Return the next circular telemetry row index, wrapping to one.
"""
_next_row(r, i) = i == length(r.data) ? 1 : i + 1

"""
Protocol state shared by monitor tasks. Immutable-for-session schema fields
describe wire values. The request queue crosses from socket reader to service
task, while the ring crosses from telemetry producer to socket writer.
"""
mutable struct V2Server
    metadata::Vector{UInt8}
    schema::UInt64
    fields::Vector{V2Field}
    ids::Vector{UInt32}
    seen::BitVector
    reply_ready::Base.AsyncCondition
    session_lock::ReentrantLock
    session::Threads.Atomic{UInt64}
    requests::SpscQueue{V2Request}
    current::Union{Nothing,V2Request}
    candidate::SignalBuffer
    batch::Int
    ring::BatchRing
    steps::Vector{UInt64}
    times::Vector{Float64}
    averages::Vector{Int}
    sums::Vector{Float64}
    accumulated::Int
end

# Only strings require escaping in this fixed JSON layout. Numeric values
# are validated before serialization. Keep JSON dependencies out of the runtime.
"""
Serialize a bounded valid string as a JSON string literal, escaping control characters,
quotes and backslashes. Throw for invalid or oversized strings.
"""
function _quoted(s::AbstractString)
    isvalid(s) && ncodeunits(s) <= 256 || throw(ArgumentError("invalid metadata string"))
    io = IOBuffer()
    print(io, '"')
    for c in s
        if c < ' ' || c == '"' || c == Char(92)
            print(io, Char(92), 'u', string(Int(c); base=16, pad=4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    return String(take!(io))
end

"""
Validate monitor metadata and writable fields, build schema bytes and allocate
request/telemetry storage. Reject duplicate signal IDs, invalid bounds and oversized queues.
"""
function _v2_server(mc, period, stride, names, writable, params)
    n = length(names)
    _validate_names(names)
    _check_batch(n, mc.batch_size)
    capacity = mc.batch_size == 1 ? 0 : mc.queue_capacity
    (capacity + 1) * n <= 8 * 1024^2 || throw(ArgumentError("telemetry ring exceeds 64 MiB"))
    fields = Dict{UInt32,V2Field}()
    averages = Int[]
    objects = String[]
    allowed = Set(writable)
    all(in(names), keys(mc.metadata)) || throw(ArgumentError("unknown metadata field"))
    for (i,name) in enumerate(names)
        options = get(mc.metadata, name, (;))
        unit = _quoted(get(options, :unit, name == "Time" ? "s" : ""))
        group = _quoted(get(options, :group, ""))
        average = get(options, :average, false)::Bool
        average && name == "Time" && throw(ArgumentError("cannot average Time"))
        average && push!(averages, i)
        lo = Float64(get(options, :min, -Inf))
        hi = Float64(get(options, :max, Inf))
        lo <= hi && lo < Inf && hi > -Inf || throw(ArgumentError("invalid limits"))
        slot = name in allowed ? signal_slot(params, name) : 0
        op = slot == 0 ? 0 : something(findfirst(==(name), _COMMAND_FIELDS), 0)
        id = _signal_id(name)
        haskey(fields,id) && throw(ArgumentError("signal ID collision"))
        fields[id] = V2Field(id, slot, op, lo, hi)
        low, high = isfinite(lo) ? string(lo) : "null", isfinite(hi) ? string(hi) : "null"
        command = _quoted(_COMMANDS[op+1])
        writeable = slot != 0 && op == 0
        push!(objects, """{"id":$id,"name":$(_quoted(name)),"unit":$unit,"group":$group,"writable":$writeable,"min":$low,"max":$high,"command":$command,"average":$average}""")
    end
    metadata = Vector{UInt8}("""{"period_ms":$period,"stride":$stride,"batch":$(mc.batch_size),"signals":[$(join(objects, ","))]}""")
    length(metadata) <= _MAX_META || throw(ArgumentError("metadata too large"))
    ids = sort!(collect(keys(fields)))
    return V2Server(metadata, _schema_id(metadata), [fields[id] for id in ids],
        ids, falses(n), Base.AsyncCondition(), ReentrantLock(), Threads.Atomic{UInt64}(0),
        SpscQueue{V2Request}(mc.command_capacity), nothing, SignalBuffer(params.schema),
        mc.batch_size, BatchRing(n,capacity), zeros(UInt64,3), zeros(3), averages, zeros(n), 0)
end

"""
Return the number of committed telemetry rows currently available in the ring.
"""
_available(r) = mod(r.head[] - r.tail[], length(r.data))

"""
Copy a sample and its session/step/time into the producer-owned ring slot. Drop and count a
row when full; wake the writer once a batch is available.
"""
function _enqueue_sample!(mon, v, frame, session, step, time)
    r = v.ring
    i = r.head[]
    next = _next_row(r,i)
    if next == r.tail[]
        r.dropped[] += 1
        return nothing
    end
    copyto!(r.data[i], frame)
    r.steps[i] = step
    r.times[i] = time
    r.sessions[i] = session
    # Publish the row only after its payload and metadata are complete.
    r.head[] = next
    mon.published[] += 1
    _available(r) >= v.batch && _wake_writer!(mon)
    return nothing
end

"""
Accumulate configured averages and publish eligible decimated samples through the triple
buffer or batch ring. Reset averaging state after each eligible publication.
"""
function _publish_v2!(mon, v, frame, session, step, time, eligible)
    for i in v.averages
        v.sums[i] += frame[i]
    end
    v.accumulated += 1
    eligible || return nothing
    for i in v.averages
        frame[i] = v.sums[i] / v.accumulated
        v.sums[i] = 0
    end
    v.accumulated = 0
    if v.batch == 1
        v.steps[mon.producer] = step
        v.times[mon.producer] = time
        _publish_frame!(mon,session)
    else
        _enqueue_sample!(mon,v,frame,session,step,time)
    end
    return nothing
end

# Copy before releasing each ring slot. The control task never touches
# this writer-owned staging buffer, even when a socket write stalls.
"""
Copy a contiguous same-session, stride-consistent batch into writer-owned payload storage.
Retire consumed ring rows and return first step/time/count, or nothing when insufficient
data remains.
"""
function _collect_batch!(v, session, stride, payload)
    r = v.ring
    while r.tail[] != r.head[] && r.sessions[r.tail[]] != session
        r.tail[] = _next_row(r, r.tail[])
    end
    _available(r) >= v.batch || return nothing
    i = r.tail[]
    first_step, first_time = r.steps[i], r.times[i]
    count = 0
    n = length(r.data[i])
    while count < v.batch
        r.sessions[i] == session && r.steps[i] == first_step + count * stride || break
        copyto!(payload, count*n+1, r.data[i], 1, n)
        count += 1
        i = _next_row(r,i)
        # The producer can reuse this slot once the staged copy is complete.
        r.tail[] = i
    end
    return first_step, first_time, count
end

"""
Drain available batches to the current output socket. Convert payloads to wire byte order
and disconnect only the failed client on write errors.
"""
function _send_batches!(mon,v,payload)
    while !mon.closed[]
        sock, session = @lock mon.out_lock (mon.out_client, mon.session[])
        isnothing(sock) && return
        batch = _collect_batch!(v,session,mon.stride,payload)
        isnothing(batch) && return
        step, time, count = batch
        data = @view payload[1:count*length(mon.out_names)]
        data .= htol.(data)
        try
            _write_batch(sock,step,time,count,data)
            mon.sent[] += count
        catch
            _monitor_disconnect!(mon,:out,sock)
            return
        end
    end
end

"""
Read and validate a complete V2 command, enqueue acceptable requests and return the request
plus newest seen ID. Mark stale, duplicate, invalid and full requests with protocol
statuses.
"""
function _read_request!(sock, v, session, last)
    schema = _le(sock,UInt64)
    supplied = _le(sock,UInt64)
    id = _le(sock,UInt64)
    op = read(sock,UInt8)
    count = Int(_le(sock,UInt32))
    count <= _MAX_SIGNAL_COUNT || throw(ArgumentError("oversized patch"))
    stale = schema != v.schema || supplied != session || v.session[] != session
    duplicate = id <= last
    valid = op == 0 ? count > 0 : op <= 4 && count == 1
    entries = Pair{Int,Float64}[]
    fill!(v.seen,false)
    for _ in 1:count
        key = _le(sock,UInt32)
        value = _le(sock,Float64)
        i = searchsortedfirst(v.ids,key)
        if i > length(v.fields) || v.ids[i] != key || v.seen[i]
            valid = false
            continue
        end
        field = v.fields[i]
        if field.slot == 0 || field.op != op ||
           !isfinite(value) || !(field.minimum <= value <= field.maximum) ||
           (op == 4 && !isinteger(value)) || (1 <= op <= 3 && value != 1)
            valid = false
        else
            v.seen[i] = true
            push!(entries,field.slot => value)
        end
    end
    # Consume the full bounded request before replying, even when validation rejects it.
    status = stale ? 3 : duplicate ? 4 : valid ? 0 : 2
    request = V2Request(session,id,op,entries,Threads.Atomic{UInt8}(status))
    if status == 0 && !try_push!(v.requests,request)
        request.status[] = 5
    end
    return request, stale || duplicate ? last : id
end

# A separate reply task permits pipelining. Backpressure affects this
# connection only. The control task writes a status byte and never waits.
"""
Wait for queued request results and write replies on this control connection. End on session
retirement or shutdown and close the reply channel on exit.
"""
function _reply_loop(mon,sock,session,replies)
    try
        for request in replies
            while request.status[] == 0
                (mon.closed[] || mon.v2.session[] != session) && return
                wait(mon.v2.reply_ready)
            end
            _write_reply(sock,session,request.id,request.status[])
        end
    finally
        close(replies)
        _monitor_disconnect!(mon,:in,sock)
    end
end

"""
Read ordered requests for one control session while a separate task writes replies. Close
the channel, disconnect and join the sender on exit.
"""
function _read_v2_session!(mon,sock,session)
    replies = Channel{V2Request}(length(mon.v2.requests.storage))
    sender = @async _reply_loop(mon,sock,session,replies)
    last = UInt64(0)
    try
        while !mon.closed[] && mon.v2.session[] == session
            request,last = _read_request!(sock,mon.v2,session,last)
            put!(replies,request)
        end
    finally
        _monitor_disconnect!(mon,:in,sock)
        close(replies)
        wait(sender)
    end
end
