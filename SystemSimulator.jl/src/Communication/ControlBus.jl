export ControlBus, attach_control, telemetry_drops, run_telemetry!, control_path

# Match srt_meta in deps/srt_ipc.h. The Ref output lets C fill reusable storage.
const NativeMeta = Tuple{UInt64,UInt64,UInt64,Float64,UInt64}
const ZERO_META = (UInt64(0),UInt64(0),UInt64(0),0.,UInt64(0))

"""
Own an opaque native channel pointer. Julia's C conversion passes the pointer
while retaining the wrapper for the duration of a native call. The finalizer
registered by `channel` releases the mapping when the handle is collected.
"""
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
"""
control_path(bus, i)

Return the native channel file path for the one-based registry group index
`i`. Pass this path and the session contract to a trusted native peer.
"""
control_path(b::ControlBus,i::Integer) = string(b.path,".ipc.",i)

"""
Open one native handle for registry group `i`. The native code checks the
session, schema, payload width and channel dimensions when attaching.
Set `create=true` only when creating the session's channels. A null result
means the channel could not be opened with the supplied contract.
"""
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

"""
Open one channel per history group using the same registry order. The
history bus determines whether to create or attach the native files.
On partial setup failure, close the bus before propagating the error.
"""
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

"""
ControlBus(registry; capacity=256, readers=1, history=256, dir=tempdir(),
               session=rand(UInt64))

Create a Linux IPC session with one native channel per signal group.
Each channel supplies `readers` independent latest-snapshot lanes and a
staging ring of depth `capacity`. A separate shared-memory bus retains
`history` relayed records per group. Set up the relay and endpoint claims
before starting the models. The creator owns retirement of the session.
"""
function ControlBus(registry::SignalRegistry;capacity::Int=256,readers::Int=1,
                    history=256,dir=tempdir(),session=rand(UInt64))
    1 <= capacity <= 2^24 && 1 <= readers <= 256 || throw(ArgumentError("IPC dimensions"))
    map_control(SharedMemoryBus(registry;capacity=history,dir,session),capacity,readers)
end
"""
attach_control(path, registry, session; capacity=256, readers=1, history=256)

Attach to a live control session at its history path. Supply the creator's
registry in the same order and all three matching dimensions. This opens
the mappings. Bind a reader or writer separately to claim its role.
"""
function attach_control(path,registry,session;capacity::Int=256,readers::Int=1,history=256)
    map_control(attach_bus(path,registry,session;capacity=history),capacity,readers)
end
"""
Report whether this attachment is closed or its shared history session is
unavailable. Individual native calls also report channel-specific failures.
"""
bus_status(b::ControlBus) = b.closed[] ? DISCONNECTED : bus_status(b.telemetry)
"""
Close this control attachment. The creator also retires and unlinks the native
channels and the history bus. Stop workers and the relay before closing the
creator. Use a fresh session to replace failed or abandoned claims.
"""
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
"""
Return cumulative native staging drops as a tuple in registry order. A
full staging ring can lose observations while the critical readers continue
receiving snapshots. History readers report their own overwrite losses.
"""
telemetry_drops(b::ControlBus) = Tuple(ccall((:srt_dropped,LIB),UInt64,(Ptr{Cvoid},),h)
                                      for h in b.channels)

"""
Bound producer for one native channel. Its schema describes the exact
payload order and its handle carries the native writer claim.
"""
struct ControlWriter <: AbstractSignalWriter
    bus::ControlBus
    handle::ChannelHandle
    schema::SignalSchema
    group::Int
end
"""
Bound consumer of one native latest-value lane. Reuse its metadata reference
and a matching destination buffer across reads. Give each concurrent consumer
its own reader handle and lane.
"""
struct ControlReader <: AbstractSignalReader
    bus::ControlBus
    handle::ChannelHandle
    schema::SignalSchema
    group::Int
    max_age::UInt64
    meta::Base.RefValue{NativeMeta}
end
"""
Allocate a zeroed buffer with the exact ordered schema of a native endpoint.
"""
SignalBuffer(h::Union{ControlWriter,ControlReader}) = SignalBuffer(h.schema)
"""
Resolve a group name to its one-based channel index at setup. Throw if
the session is unavailable or the registry has no such group.
"""
function group_index(b,name)
    bus_status(b) == SNAPSHOT_OK || error("bus unavailable")
    i = findfirst(g -> g.name == name,b.registry.groups)
    isnothing(i) && throw(KeyError(name))
    i
end
"""
Claim the native writer for `name` after verifying its registry owner.
Throw if the claim is unavailable. Reuse the returned writer for publication.
"""
function bind_writer(b::ControlBus,name,owner)
    i = group_index(b,name)
    g = b.registry.groups[i]
    g.owner == owner || throw(ArgumentError("wrong owner"))
    h = channel(b,i)
    ccall((:srt_bind_writer,LIB),Cint,(Ptr{Cvoid},),h) == 0 ||
        throw(ArgumentError("control writer unavailable"))
    ControlWriter(b,h,SignalSchema(g),i)
end
"""
Claim lane `reader` for `name` and cache its age limit in nanoseconds.
Julia lane numbers start at one. The native call receives the corresponding
zero-based index. A second consumer needs a distinct lane.
"""
function bind_reader(b::ControlBus,name;max_age_ns=typemax(UInt64),reader=1)
    i = group_index(b,name)
    1 <= reader <= b.readers || throw(ArgumentError("reader index"))
    age = UInt64(max_age_ns)
    h = channel(b,i)
    ccall((:srt_bind_reader,LIB),Cint,(Ptr{Cvoid},UInt64),h,reader-1) == 0 ||
        throw(ArgumentError("control reader unavailable"))
    ControlReader(b,h,SignalSchema(b.registry.groups[i]),i,age,Ref(ZERO_META))
end
"""
Require matching payload width and ordered names before handing a buffer's
values to C. Buffers allocated from the endpoint share its schema object.
"""
function check_control_buffer(h,buf)
    length(buf) == length(h.schema.names) &&
        (buf.schema === h.schema || buf.schema.names == h.schema.names) ||
        throw(ArgumentError("schema mismatch"))
end
"""
Publish one ordered payload with its logical `step`, simulation time `t`
in seconds and monotonic acquisition timestamp in nanoseconds. Return a
`ReadStatus` from the native channel. Native publication supplies the critical
reader lanes and stages an observation for the relay when space is available.
"""
function publish!(w::ControlWriter,buf::SignalBuffer,step,t;timestamp_ns=monotonic_ns(),valid=true)
    check_control_buffer(w,buf)
    status = bus_status(w.bus)
    status == SNAPSHOT_OK || return status
    step >= 0 && timestamp_ns >= 0 || return INVALID
    ReadStatus(ccall((:srt_publish,LIB),Cint,
        (Ptr{Cvoid},Ptr{Float64},UInt64,Float64,UInt64,Cint),
        w.handle,buf.values,step,t,timestamp_ns,valid))
end
"""
Read the latest native snapshot into a matching destination. An unchanged
read retains the destination and reports the original acquisition time.
The default clock comes from the native library. Supply `now` in monotonic
nanoseconds for a controlled age check. Inspect the result status before
using the payload.
"""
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

"""
Connect one native staging ring to one history writer. The relay reuses
scratch space for the payload and metadata while draining the ring.
"""
struct Relay
    group::Int
    handle::ChannelHandle
    writer::Writer{SharedMemoryBus,Stream{Guard}}
    buffer::SignalBuffer
    meta::Base.RefValue{NativeMeta}
end
"""
Claim one native relay role and one history writer per registry group.
Call once per session before entering the telemetry loop. A failed claim
throws during setup.
"""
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
"""
Forward at most `limit` staged records in order. Peek before publishing
to history and consume the native record only after publication succeeds.
A busy history guard leaves the record available for the next pass.
Call `observe(lane, seq, step, t, valid)` after a successful consume when
an observer callback is supplied.
"""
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
    # Bind once so each pass can reuse the same handles and scratch buffers.
    lanes = bind_relays(b)
    while !stop()
        for l in lanes
            status = drain_lane!(l,b.capacity+1,observe)
            status in (SNAPSHOT_OK,BUSY) || return status
        end
        yield()
    end
    # Give each lane a bounded final chance to deliver staged observations.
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
"""
Return whether the native lane has an unread publication. Remote command
handling uses this hint before applying age checks to a request.
"""
has_update(r::ControlReader) =
    ccall((:srt_has_update,LIB),Cint,(Ptr{Cvoid},),r.handle) != 0
