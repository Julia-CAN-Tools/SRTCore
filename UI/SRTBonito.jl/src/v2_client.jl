include("../../../IO/TCP/V2Reader.jl")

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
