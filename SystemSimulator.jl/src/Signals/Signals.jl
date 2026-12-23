export SignalSchema, SignalBuffer, signal_names, signal_slot, try_signal_slot,
       SignalGroup, SignalRegistry, AbstractSignalBus, AbstractSignalReader,
       AbstractSignalWriter, LocalSignalBus, SnapshotMetadata, SnapshotResult,
       ReadStatus, SNAPSHOT_OK, NO_DATA, BUSY, UNCHANGED, STALE, INVALID,
       SESSION_CHANGED, DISCONNECTED, bind_reader, bind_writer, publish!,
       read_snapshot!, read_history!, bus_status, close!, monotonic_ns

struct SignalGroup
    name::Symbol
    owner::Symbol
    names::Tuple
    units::Tuple
    function SignalGroup(name::Symbol, owner::Symbol, names, units)
        length(names) == length(units) > 0 || throw(ArgumentError("group dimensions"))
        allunique(names) || throw(ArgumentError("duplicate signal"))
        fields = (string(name), string(owner), names..., units...)
        all(s -> s isa String && !isempty(s) && !occursin('\0', s), fields) ||
            throw(ArgumentError("invalid group field"))
        new(name, owner, Tuple(names), Tuple(units))
    end
end
SignalSchema(g::SignalGroup) = SignalSchema(collect(g.names))
SignalBuffer(g::SignalGroup) = SignalBuffer(SignalSchema(g))

struct SignalRegistry
    groups::Tuple
    schema_id::UInt64
    function SignalRegistry(groups)
        gs = Tuple(groups)
        !isempty(gs) && allunique(g.name for g in gs) ||
            throw(ArgumentError("empty or duplicate groups"))
        # Stable FNV-1a over NUL-delimited fields, independent of Julia's hash seed.
        h = 0xcbf29ce484222325
        for g in gs
            for s in ("v1:Float64", string(g.name), string(g.owner),
                      string(length(g.names)), g.names..., g.units...)
                for b in codeunits(s)
                    h = (h ⊻ b) * 0x00000100000001b3
                end
                h *= 0x00000100000001b3
            end
        end
        new(gs, h)
    end
end

abstract type AbstractSignalBus end
abstract type AbstractSignalReader end
abstract type AbstractSignalWriter end

@enum ReadStatus SNAPSHOT_OK NO_DATA UNCHANGED STALE INVALID BUSY SESSION_CHANGED DISCONNECTED
struct SnapshotMetadata
    session_id::UInt64
    sequence::UInt64
    step::UInt64
    timestamp_ns::UInt64
    simulation_time::Float64
    valid::Bool
end
struct SnapshotResult
    status::ReadStatus
    metadata::SnapshotMetadata
    dropped::UInt64
end
const EMPTY = SnapshotMetadata(0,0,0,0,0,false)
SnapshotResult(status, meta=EMPTY) = SnapshotResult(status, meta, 0)

# Linux monotonic clock shares an epoch between Julia processes.
monotonic_ns() = time_ns()

# Record layout in native 64-bit words. Group header is writer claim, sequence.
# Each record stores step, acquisition time, simulation time, validity, payload.
struct Stream{L}
    words::Vector{UInt64}
    base::Int
    width::Int
    capacity::Int
    guard::L
end
mutable struct LocalSignalBus <: AbstractSignalBus
    registry::SignalRegistry
    session::UInt64
    streams::Vector{Stream{Threads.SpinLock}}
    closed::Threads.Atomic{Bool}
end
function LocalSignalBus(registry; session=rand(UInt64), capacity=1)
    session > 0 && capacity > 0 || throw(ArgumentError("session or capacity"))
    streams = map(registry.groups) do g
        n = length(g.names)
        Stream(zeros(UInt64, 2 + capacity*(4+n)), 1, n, capacity, Threads.SpinLock())
    end
    LocalSignalBus(registry, session, collect(streams), Threads.Atomic{Bool}(false))
end
bus_status(b::LocalSignalBus) = b.closed[] ? DISCONNECTED : SNAPSHOT_OK
close!(b::LocalSignalBus) = (b.closed[] = true; nothing)
acquire(l::Threads.SpinLock) = trylock(l) ? SNAPSHOT_OK : BUSY
release(l::Threads.SpinLock) = unlock(l)

mutable struct Reader{B,S} <: AbstractSignalReader
    bus::B
    stream::S
    schema::SignalSchema
    cursor::UInt64
    max_age::UInt64
end
struct Writer{B,S} <: AbstractSignalWriter
    bus::B
    stream::S
    schema::SignalSchema
end
SignalBuffer(h::Union{Reader,Writer}) = SignalBuffer(h.schema)

function lookup(b, name)
    bus_status(b) == SNAPSHOT_OK || error("bus unavailable")
    i = findfirst(g -> g.name == name, b.registry.groups)
    isnothing(i) && throw(KeyError(name))
    b.registry.groups[i], b.streams[i]
end
function bind_reader(b::AbstractSignalBus, name; max_age_ns=typemax(UInt64))
    g,s = lookup(b,name)
    Reader(b,s,SignalSchema(g),UInt64(0),UInt64(max_age_ns))
end
function bind_writer(b::AbstractSignalBus, name, owner)
    g,s = lookup(b,name)
    owner == g.owner || throw(ArgumentError("wrong owner"))
    acquire(s.guard) == SNAPSHOT_OK || error("writer claim unavailable")
    try
        s.words[s.base] == 0 || throw(ArgumentError("duplicate writer"))
        s.words[s.base] = 1
    finally
        release(s.guard)
    end
    Writer(b,s,SignalSchema(g))
end

function check_buffer(h, buf)
    length(buf) == h.stream.width && (buf.schema === h.schema ||
        buf.schema.names == h.schema.names) || throw(ArgumentError("schema mismatch"))
end
offset(s, seq) = s.base + 2 + Int((seq-1) % UInt64(s.capacity)) * (4+s.width)

# An optional readiness hint lets lockstep waiters avoid contending with a producer.
# The data copy still requires the guard, even after observing a new sequence.
has_update(r::Reader) = true
commit_sequence!(s,seq) = (s.words[s.base+1] = seq)

function publish!(w::Writer, buf::SignalBuffer, step, t; timestamp_ns=monotonic_ns(), valid=true)
    check_buffer(w,buf)
    step >= 0 && isfinite(t) && timestamp_ns >= 0 || return INVALID
    s = w.stream
    status = bus_status(w.bus)
    status == SNAPSHOT_OK || return status
    status = acquire(s.guard)
    status == SNAPSHOT_OK || return status
    try
        a = s.words
        seq = a[s.base+1]
        seq == typemax(UInt64) && return INVALID
        if seq > 0
            last = offset(s,seq)
            (step < a[last] || timestamp_ns < a[last+1]) && return INVALID
        end
        i = offset(s,seq+1)
        a[i] = step
        a[i+1] = timestamp_ns
        a[i+2] = reinterpret(UInt64,Float64(t))
        a[i+3] = valid && all(isfinite,buf.values)
        for j in 1:s.width
            a[i+3+j] = reinterpret(UInt64,buf.values[j])
        end
        commit_sequence!(s,seq+1)
        return SNAPSHOT_OK
    finally
        release(s.guard)
    end
end

read_snapshot!(dst, r::Reader; now=nothing) = read_record!(dst,r,false,now)
read_history!(dst, r::Reader) = read_record!(dst,r,true,nothing)

function read_record!(dst, r, history, now)
    check_buffer(r,dst)
    s = r.stream
    status = bus_status(r.bus)
    status == SNAPSHOT_OK || return SnapshotResult(status)
    status = acquire(s.guard)
    status == SNAPSHOT_OK || return SnapshotResult(status)
    try
        a = s.words
        latest = a[s.base+1]
        latest == 0 && return SnapshotResult(NO_DATA)
        history && latest == r.cursor && return SnapshotResult(UNCHANGED)
        first = latest > s.capacity ? latest-UInt64(s.capacity)+1 : UInt64(1)
        seq = history ? max(first,r.cursor+1) : latest
        i = offset(s,seq)
        m = SnapshotMetadata(r.bus.session,seq,a[i],a[i+1],reinterpret(Float64,a[i+2]),a[i+3]==1)
        clock = isnothing(now) ? monotonic_ns() : UInt64(now)
        lost = history ? seq-r.cursor-1 : UInt64(0)
        history && (r.cursor = seq)
        (!m.valid || m.timestamp_ns > clock) && return SnapshotResult(INVALID,m,lost)
        if !history
            clock-m.timestamp_ns > r.max_age && return SnapshotResult(STALE,m)
            seq == r.cursor && return SnapshotResult(UNCHANGED,m)
        end
        for j in 1:s.width
            dst.values[j] = reinterpret(Float64,a[i+3+j])
        end
        r.cursor = seq
        return SnapshotResult(SNAPSHOT_OK,m,lost)
    finally
        release(s.guard)
    end
end
