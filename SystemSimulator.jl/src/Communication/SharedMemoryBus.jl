export SharedMemoryBus, attach_bus

const LIB = joinpath(@__DIR__, "../../deps/libguard.so")
const MAGIC = 0x5352540000000001
struct Guard
    words::Vector{UInt64}
    index::Int
end
function acquire(g::Guard)
    a = g.words
    rc = GC.@preserve a ccall((:take_guard,LIB), Cint,
        (Ptr{UInt64},Ptr{UInt64}), pointer(a,g.index),a)
    rc == 0 ? SNAPSHOT_OK : rc == 1 ? BUSY : DISCONNECTED
end
function release(g::Guard)
    a = g.words
    rc = GC.@preserve a ccall((:drop_guard,LIB), Cint,(Ptr{UInt64},),pointer(a,g.index))
    rc == 0 || error("mutex unlock failed")
end

struct SharedMemoryBus <: AbstractSignalBus
    registry::SignalRegistry
    session::UInt64
    streams::Vector{Stream{Guard}}
    closed::Threads.Atomic{Bool}
    path::String
    creator::Bool
end
set_ready(a,v) = ccall((:set_ready,LIB),Cvoid,(Ptr{UInt64},UInt64),a,v)
ready(a) = ccall((:ready,LIB),UInt64,(Ptr{UInt64},),a)
function commit_sequence!(s::Stream{Guard},seq)
    a = s.words
    GC.@preserve a set_ready(pointer(a,s.base+1),seq)
end
function has_update(r::Reader{SharedMemoryBus})
    a = r.stream.words
    seq = GC.@preserve a ready(pointer(a,r.stream.base+1))
    seq != r.cursor
end

function bus_status(b::SharedMemoryBus)
    a = first(b.streams).words
    b.closed[] || ready(a) != 1 ? DISCONNECTED :
        a[4] != b.session ? SESSION_CHANGED : SNAPSHOT_OK
end
function close!(b::SharedMemoryBus)
    Threads.atomic_xchg!(b.closed,true) && return
    if b.creator
        set_ready(first(b.streams).words,0)
        rm(b.path;force=true)
    end
    nothing
end

# Compute offsets locally. An attaching process never follows a stored offset.
function layout(registry,capacity)
    0 < capacity <= 2^24 || throw(ArgumentError("capacity"))
    start = 9 + 4length(registry.groups)
    offsets = Int[]
    for g in registry.groups
        push!(offsets,start)
        start = Base.checked_add(start,10 + Base.checked_mul(capacity,4+length(g.names)))
    end
    offsets, start-1
end

function map_bus(io,path,registry,session,capacity,creator)
    Sys.islinux() && Sys.WORD_SIZE == 64 && ENDIAN_BOM == 0x04030201 ||
        error("requires little-endian 64-bit Linux")
    isfile(LIB) || error("Run julia SRTCore/SystemSimulator.jl/deps/build.jl first")
    session > 0 || throw(ArgumentError("session"))
    offsets,n = layout(registry,capacity)
    bytes = Base.checked_mul(n,8)
    creator && truncate(io,bytes)
    filesize(io) == bytes || error("incorrect region size")
    a = Mmap.mmap(io,Vector{UInt64},n,0;grow=false,shared=true)
    header = UInt64[MAGIC,registry.schema_id,session,n,capacity,length(offsets),0]
    if creator
        a[2:8] = header
    else
        ready(a) == 1 && a[2:8] == header || error("incompatible or inactive region")
    end
    streams = Stream{Guard}[]
    for (i,j) in enumerate(offsets)
        width = length(registry.groups[i].names)
        desc = UInt64[i,j,width,capacity]
        slots = (4i+5):(4i+8)
        if creator
            a[slots] = desc
            rc = GC.@preserve a ccall((:init_guard,LIB),Cint,(Ptr{UInt64},),pointer(a,j))
            rc == 0 || error("robust shared mutex initialization failed: $rc")
        else
            a[slots] == desc || error("invalid stream descriptor")
        end
        push!(streams,Stream(a,j+8,width,capacity,Guard(a,j)))
    end
    creator && set_ready(a,1)
    SharedMemoryBus(registry,session,streams,Threads.Atomic{Bool}(false),path,creator)
end

function SharedMemoryBus(registry;session=rand(UInt64),capacity=1,dir=tempdir())
    path,io = mktemp(dir;cleanup=false)
    try
        map_bus(io,path,registry,session,capacity,true)
    catch
        rm(path;force=true)
        rethrow()
    finally
        close(io)
    end
end
function attach_bus(path,registry,session;capacity=1)
    open(path,"r+") do io
        map_bus(io,path,registry,session,capacity,false)
    end
end
