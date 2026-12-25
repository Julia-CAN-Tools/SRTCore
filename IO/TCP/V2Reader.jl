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
    metadata = JSON.parse(json; dicttype=Dict{String,Any})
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
function _read_batch!(io, v, frame; repeated_snapshot=false)
    step, t = _le(io,UInt64), _le(io,Float64)
    count, bytes = Int(_le(io,UInt32)), Int(_le(io,UInt32))
    n = length(v.names)
    1 <= count <= v.batch && bytes == 8*n*count && isfinite(t) || error("invalid batch")
    !isnothing(v.expected) && step < v.expected &&
        !(repeated_snapshot && count == 1 && step+UInt64(v.stride) == v.expected && t == v.last_time) && error("out of order telemetry")
    step <= typemax(UInt64) - UInt64(count*v.stride) || error("step overflow")
    read!(io, @view frame[1:n*count])
    return step,t,count
end
