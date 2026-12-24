export ControlBus, attach_control, telemetry_drops, run_telemetry!, control_path

const NativeMeta = Tuple{UInt64,UInt64,UInt64,Float64,UInt64}
const ZERO_META = (UInt64(0),UInt64(0),UInt64(0),0.,UInt64(0))

mutable struct ChannelHandle
    ptr::Ptr{Cvoid}
end
Base.cconvert(::Type{Ptr{Cvoid}},h::ChannelHandle) = h
Base.unsafe_convert(::Type{Ptr{Cvoid}},h::ChannelHandle) = h.ptr

"""A session owns one native channel per group and a separate history mapping.
Use attach_control for producers and critical consumers, attach_bus for observers."""
struct ControlBus <: AbstractSignalBus
    telemetry::SharedMemoryBus
    registry::SignalRegistry
    session::UInt64
    path::String
    capacity::Int
    readers::Int
    channels::Vector{ChannelHandle}
    closed::Threads.Atomic{Bool}
end
control_path(b::ControlBus,i::Integer) = string(b.path,".ipc.",i)

function channel(b,i,create=false)
    width = length(b.registry.groups[i].names)
    p = ccall((:srt_channel_open,LIB),Ptr{Cvoid},
        (Cstring,UInt64,UInt64,UInt64,UInt64,UInt64,UInt64,Cint),
        control_path(b,i),b.session,b.registry.schema_id,i,width,b.capacity,b.readers,create)
    p == C_NULL && error("incompatible or unavailable IPC channel $i")
    finalizer(ChannelHandle(p)) do h
        ccall((:srt_close,LIB),Cvoid,(Ptr{Cvoid},),h.ptr)
    end
end

function map_control(history,capacity,readers)
    b = ControlBus(history,history.registry,history.session,history.path,capacity,readers,
                   ChannelHandle[],Threads.Atomic{Bool}(false))
    try
        for i in eachindex(b.registry.groups)
            push!(b.channels,channel(b,i,history.creator))
        end
        b
    catch
        close!(b)
        rethrow()
    end
end

function ControlBus(registry::SignalRegistry;capacity::Int=256,readers::Int=1,
                    history=256,dir=tempdir(),session=rand(UInt64))
    1 <= capacity <= 2^24 && 1 <= readers <= 256 || throw(ArgumentError("IPC dimensions"))
    map_control(SharedMemoryBus(registry;capacity=history,dir,session),capacity,readers)
end
function attach_control(path,registry,session;capacity::Int=256,readers::Int=1,history=256)
    map_control(attach_bus(path,registry,session;capacity=history),capacity,readers)
end
bus_status(b::ControlBus) = b.closed[] ? DISCONNECTED : bus_status(b.telemetry)
function close!(b::ControlBus)
    Threads.atomic_xchg!(b.closed,true) && return
    if b.telemetry.creator
        for (i,h) in enumerate(b.channels)
            ccall((:srt_retire,LIB),Cvoid,(Ptr{Cvoid},),h)
            rm(control_path(b,i);force=true)
        end
    end
    close!(b.telemetry)
end
telemetry_drops(b::ControlBus) = Tuple(ccall((:srt_dropped,LIB),UInt64,(Ptr{Cvoid},),h)
                                      for h in b.channels)

struct ControlWriter <: AbstractSignalWriter
    bus::ControlBus
    handle::ChannelHandle
    schema::SignalSchema
    group::Int
end
struct ControlReader <: AbstractSignalReader
    bus::ControlBus
    handle::ChannelHandle
    schema::SignalSchema
    group::Int
    max_age::UInt64
    meta::Base.RefValue{NativeMeta}
end
SignalBuffer(h::Union{ControlWriter,ControlReader}) = SignalBuffer(h.schema)
function group_index(b,name)
    bus_status(b) == SNAPSHOT_OK || error("bus unavailable")
    i = findfirst(g -> g.name == name,b.registry.groups)
    isnothing(i) && throw(KeyError(name))
    i
end
function bind_writer(b::ControlBus,name,owner)
    i = group_index(b,name)
    g = b.registry.groups[i]
    g.owner == owner || throw(ArgumentError("wrong owner"))
    h = channel(b,i)
    ccall((:srt_bind_writer,LIB),Cint,(Ptr{Cvoid},),h) == 0 ||
        throw(ArgumentError("control writer unavailable"))
    ControlWriter(b,h,SignalSchema(g),i)
end
function bind_reader(b::ControlBus,name;max_age_ns=typemax(UInt64),reader=1)
    i = group_index(b,name)
    1 <= reader <= b.readers || throw(ArgumentError("reader index"))
    age = UInt64(max_age_ns)
    h = channel(b,i)
    ccall((:srt_bind_reader,LIB),Cint,(Ptr{Cvoid},UInt64),h,reader-1) == 0 ||
        throw(ArgumentError("control reader unavailable"))
    ControlReader(b,h,SignalSchema(b.registry.groups[i]),i,age,Ref(ZERO_META))
end
function check_control_buffer(h,buf)
    length(buf) == length(h.schema.names) &&
        (buf.schema === h.schema || buf.schema.names == h.schema.names) ||
        throw(ArgumentError("schema mismatch"))
end
function publish!(w::ControlWriter,buf::SignalBuffer,step,t;timestamp_ns=monotonic_ns(),valid=true)
    check_control_buffer(w,buf)
    status = bus_status(w.bus)
    status == SNAPSHOT_OK || return status
    step >= 0 && timestamp_ns >= 0 || return INVALID
    ReadStatus(ccall((:srt_publish,LIB),Cint,
        (Ptr{Cvoid},Ptr{Float64},UInt64,Float64,UInt64,Cint),
        w.handle,buf.values,step,t,timestamp_ns,valid))
end
function read_snapshot!(dst,r::ControlReader;now=nothing)
    check_control_buffer(r,dst)
    status = bus_status(r.bus)
    status == SNAPSHOT_OK || return SnapshotResult(status)
    rc = ccall((:srt_read_latest,LIB),Cint,
        (Ptr{Cvoid},Ptr{Float64},Ref{NativeMeta},UInt64,UInt64),
        r.handle,dst.values,r.meta,r.max_age,isnothing(now) ? typemax(UInt64) : UInt64(now))
    seq,step,stamp,t,valid = r.meta[]
    status = ReadStatus(rc)
    status in (NO_DATA,DISCONNECTED) && return SnapshotResult(status)
    SnapshotResult(status,SnapshotMetadata(r.bus.session,seq,step,stamp,t,valid==1))
end

struct Relay
    group::Int
    handle::ChannelHandle
    writer::Writer{SharedMemoryBus,Stream{Guard}}
    buffer::SignalBuffer
    meta::Base.RefValue{NativeMeta}
end
function bind_relays(b)
    map(eachindex(b.channels)) do i
        h = channel(b,i)
        ccall((:srt_bind_relay,LIB),Cint,(Ptr{Cvoid},),h) == 0 ||
            throw(ArgumentError("telemetry consumer unavailable"))
        g = b.registry.groups[i]
        w = bind_writer(b.telemetry,g.name,g.owner)
        Relay(i,h,w,SignalBuffer(w),Ref(ZERO_META))
    end
end

# A bounded pass prevents hot producers from starving quieter groups.
function drain_lane!(lane,limit,observe=nothing)
    for _ in 1:limit
        rc = ccall((:srt_peek,LIB),Cint,(Ptr{Cvoid},Ptr{Float64},Ref{NativeMeta}),
                   lane.handle,lane.buffer.values,lane.meta)
        rc == Int(NO_DATA) && return SNAPSHOT_OK
        rc == 0 || return ReadStatus(rc)
        seq,k,stamp,t,valid = lane.meta[]
        status = publish!(lane.writer,lane.buffer,k,t;timestamp_ns=stamp,valid=valid==1)
        status == SNAPSHOT_OK || return status
        require_ok(ReadStatus(ccall((:srt_consume,LIB),Cint,(Ptr{Cvoid},),lane.handle)))
        isnothing(observe) || observe(lane,seq,k,t,valid==1)
    end
    SNAPSHOT_OK
end

"""Drain every native staging ring into observer history. Start exactly once
per session, in its own process or on a dedicated thread."""
function run_telemetry!(b::ControlBus;stop=()->false,observe=nothing)
    lanes = bind_relays(b)
    while !stop()
        for l in lanes
            status = drain_lane!(l,b.capacity+1,observe)
            status in (SNAPSHOT_OK,BUSY) || return status
        end
        yield()
    end
    result = SNAPSHOT_OK
    for l in lanes
        deadline = monotonic_ns()+10_000_000
        status = drain_lane!(l,b.capacity+1,observe)
        while status == BUSY && monotonic_ns() < deadline
            yield()
            status = drain_lane!(l,b.capacity+1,observe)
        end
        status == SNAPSHOT_OK || (result = status)
    end
    result
end

# Unlike a measurement, a consumed command must never expire a second time.
has_update(r::ControlReader) =
    ccall((:srt_has_update,LIB),Cint,(Ptr{Cvoid},),r.handle) != 0
