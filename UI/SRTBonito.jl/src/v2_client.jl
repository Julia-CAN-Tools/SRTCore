mutable struct V2Connection
    schema::UInt64
    session::UInt64
    names::Vector{String}
    metadata::Dict{String,Any}
    stride::Int
    batch::Int
    expected::Union{UInt64,Nothing}
    last_time::Float64
    gaps::Int
    request_id::UInt64
    replies::Channel{Tuple{UInt64,UInt8}}
end

"""
Validate the V2 wire header and JSON signal metadata and allocate connection tracking.
Reject inconsistent IDs, bounds, names and sampling dimensions.
"""
function _v2_handshake(io, parameters)
    schema,session,n,raw = _read_v2_header(io,parameters)
    json = String(raw)
    isvalid(json) || error("malformed UTF-8")
    metadata = Bonito.JSON.parse(json; dicttype=Dict{String,Any})
    stride, batch = Int(metadata["stride"]), Int(metadata["batch"])
    _check_batch(n,batch)
    0 < stride <= typemax(Int) ÷ batch && Int(metadata["period_ms"]) > 0 ||
        error("invalid sampling interval")
    signals = metadata["signals"]
    length(signals) == n || error("inconsistent schema")
    names = String[]
    ids = Set{UInt32}()
    for field in signals
        name = String(field["name"])
        id = UInt32(field["id"])
        id == _signal_id(name) && !(id in ids) || error("invalid signal ID")
        field["unit"] isa String && field["group"] isa String &&
            field["average"] isa Bool && field["writable"] isa Bool || error("invalid signal metadata")
        command = field["command"]
        op = findfirst(==(command), _COMMANDS)
        isnothing(op) && error("unknown command")
        op > 1 && (field["writable"] || name != _COMMAND_FIELDS[op-1]) &&
            error("invalid command field")
        lo, hi = field["min"],field["max"]
        (isnothing(lo) || isfinite(lo)) && (isnothing(hi) || isfinite(hi)) &&
            something(lo,-Inf) <= something(hi,Inf) || error("invalid bounds")
        push!(ids,id)
        push!(names,name)
    end
    return V2Connection(schema,session,_validate_names(names),metadata,stride,batch,
                        nothing,NaN,0,0,Channel{Tuple{UInt64,UInt8}}(1))
end

"""
Read one bounded telemetry batch into frame and return first step/time/count. Reject
backward steps, malformed dimensions and overflow; the caller handles byte conversion and
cursor advancement.
"""
function _read_batch!(io, v, frame)
    step, t = _le(io,UInt64), _le(io,Float64)
    count, bytes = Int(_le(io,UInt32)), Int(_le(io,UInt32))
    n = length(v.names)
    1 <= count <= v.batch && bytes == 8*n*count && isfinite(t) || error("invalid batch")
    !isnothing(v.expected) && step < v.expected && error("out of order telemetry")
    step <= typemax(UInt64) - UInt64(count*v.stride) || error("step overflow")
    read!(io, @view frame[1:n*count])
    return step,t,count
end

"""
Continuously decode acknowledgements into the connection reply channel. Throw on stale
sessions, invalid statuses or unexpected queued replies.
"""
function _watch_replies!(sock,v)
    while true
        _le(sock,UInt64) == v.session || error("stale acknowledgement")
        id, status = _le(sock,UInt64), read(sock,UInt8)
        1 <= status <= 6 && !isready(v.replies) || error("unexpected acknowledgement")
        put!(v.replies,(id,status))
    end
end

"""
Validate requested fields against connection metadata, send one ordered command and wait for
an applied reply. Return false on rejection or unknown outcome; interrupt the socket on
transport failure.
"""
function _send_v2!(client,sock,params,op)
    v = @lock client.lock client.param_sock === sock ? client.control : nothing
    isnothing(v) && return false
    isempty(params) && return false
    entries = Pair{UInt32,Float64}[]
    for field in v.metadata["signals"]
        name = field["name"]
        haskey(params,name) || continue
        value = params[name]
        field["command"] == _COMMANDS[op+1] || return false
        op == 0 && !field["writable"] && return false
        isfinite(value) && something(field["min"],-Inf) <= value <= something(field["max"],Inf) ||
            return false
        push!(entries,UInt32(field["id"]) => value)
    end
    length(entries) == length(params) || return false
    v.request_id += 1
    try
        _write_request(sock,v.schema,v.session,v.request_id,op,entries)
        timedwait(() -> isready(v.replies) || !isopen(v.replies),5; pollint=0.001) == :ok ||
            error("acknowledgement timeout")
        id,status = take!(v.replies)
        id == v.request_id || error("unexpected acknowledgement ID")
        status == 1 || @warn "Monitor rejected request" id status
        return status == 1
    catch err
        @warn "Monitor result unknown" exception=err
        _interrupt_socket!(sock)
        return false
    end
end

"""Read a snapshot of v2 metadata and the next expected simulation step."""
function stream_info(client)
    @lock client.lock begin
        v = client.telemetry
        isnothing(v) && return nothing
        return (; schema=v.schema, session=v.session, next_step=v.expected,
                last_time=v.last_time, gaps=v.gaps, metadata=deepcopy(v.metadata))
    end
end

"""Submit one ordered v2 command. A true result requires an applied reply."""
function send_command!(client, command::Symbol, value::Real=1.0;
                       session=_request_connection!(client,true))
    op = findfirst(==(String(command)),_COMMANDS)
    (isnothing(op) || op == 1) && throw(ArgumentError("unknown command"))
    return _submit!(client,Dict(_COMMAND_FIELDS[op-1] => Float64(value)),session,op-1)
end
