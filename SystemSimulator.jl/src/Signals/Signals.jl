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
    """
    Construct an owned, ordered signal group with matching nonempty names and units. Reject
    duplicate names, empty fields and embedded NUL characters.
    """
    function SignalGroup(name::Symbol, owner::Symbol, names, units)
        length(names) == length(units) > 0 || throw(ArgumentError("group dimensions"))
        allunique(names) || throw(ArgumentError("duplicate signal"))
        fields = (string(name), string(owner), names..., units...)
        all(s -> s isa String && !isempty(s) && !occursin('\0', s), fields) ||
            throw(ArgumentError("invalid group field"))
        new(name, owner, Tuple(names), Tuple(units))
    end
end
"""
Return the schema of an existing buffer or construct an ordered name-to-slot schema. Name-
vector construction warns and keeps the first occurrence of duplicate names.
"""
SignalSchema(g::SignalGroup) = SignalSchema(collect(g.names))
"""
Allocate zeroed Float64 signal storage using the supplied schema, names, group or bus
handle. The schema fixes slot ordering.
"""
SignalBuffer(g::SignalGroup) = SignalBuffer(SignalSchema(g))

struct SignalRegistry
    groups::Tuple
    schema_id::UInt64
    """
    Validate unique nonempty groups and compute a deterministic schema ID from their ordered
    names, owners and units.
    """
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

"""
Transport for named signal groups. Bind endpoints at setup to resolve the
group and schema once, then pass preallocated buffers to reads and writes.
"""
abstract type AbstractSignalBus end
"""
Bound endpoint for reading a group's snapshots. Reader state can include a
cursor and a freshness limit. Give each consumer its own endpoint.
"""
abstract type AbstractSignalReader end
"""
Bound endpoint that owns publication for one group. The group's registry
owner authorizes the writer claim at setup.
"""
abstract type AbstractSignalWriter end

"""
Outcome of a bus operation. `SNAPSHOT_OK` means success, and `UNCHANGED`
means no new record was copied. `NO_DATA` means no record is available,
`BUSY` indicates contention, and `STALE` or `INVALID` means a sample
failed a usability check. `SESSION_CHANGED` and `DISCONNECTED` signal
an unavailable session.
"""
@enum ReadStatus SNAPSHOT_OK NO_DATA UNCHANGED STALE INVALID BUSY SESSION_CHANGED DISCONNECTED
"""
Identify a published record by session and stream sequence. `step` and
`simulation_time` come from the producer. `timestamp_ns` is the monotonic
acquisition time used for freshness and skew checks.
"""
struct SnapshotMetadata
    session_id::UInt64
    sequence::UInt64
    step::UInt64
    timestamp_ns::UInt64
    simulation_time::Float64
    valid::Bool
end
"""
Pair a read status with any available record metadata. History reads
use `dropped` to count records overwritten before this reader could consume
them. The status determines whether the destination was refreshed.
"""
struct SnapshotResult
    status::ReadStatus
    metadata::SnapshotMetadata
    dropped::UInt64
end
const EMPTY = SnapshotMetadata(0,0,0,0,0,false)
"""
Construct a read result with optional metadata and zero dropped records.
"""
SnapshotResult(status, meta=EMPTY) = SnapshotResult(status, meta, 0)

# Linux monotonic clock shares an epoch between Julia processes.
"""
Return monotonic time in nanoseconds for age checks and deadlines; this is not simulation
time or wall-clock time.
"""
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
"""
Allocate in-process streams with a positive session ID and history capacity per group. Each
stream permits one writer and independent reader cursors.
"""
function LocalSignalBus(registry; session=rand(UInt64), capacity=1)
    session > 0 && capacity > 0 || throw(ArgumentError("session or capacity"))
    streams = map(registry.groups) do g
        n = length(g.names)
        Stream(zeros(UInt64, 2 + capacity*(4+n)), 1, n, capacity, Threads.SpinLock())
    end
    LocalSignalBus(registry, session, collect(streams), Threads.Atomic{Bool}(false))
end
"""
Return the current bus health status. Shared mappings also check creator readiness and
session identity.
"""
bus_status(b::LocalSignalBus) = b.closed[] ? DISCONNECTED : SNAPSHOT_OK
"""
Close this bus attachment or client and release its owned resources. Shared-bus creators
invalidate and unlink their region; attachments do not retire the creator.
"""
close!(b::LocalSignalBus) = (b.closed[] = true; nothing)
"""
Attempt to acquire the stream guard without waiting. Return SNAPSHOT_OK, BUSY, or a
disconnection status for an unusable shared guard.
"""
acquire(l::Threads.SpinLock) = trylock(l) ? SNAPSHOT_OK : BUSY
"""
Release an acquired stream guard. Shared mutex unlock failures throw an error.
"""
release(l::Threads.SpinLock) = unlock(l)

"""
Read endpoint for a local or shared history stream. Its cursor records
the last consumed sequence. Snapshot and history reads share that cursor,
so bind separate readers for independently consuming both views.
"""
mutable struct Reader{B,S} <: AbstractSignalReader
    bus::B
    stream::S
    schema::SignalSchema
    cursor::UInt64
    max_age::UInt64
end
"""
Write endpoint for a local or shared history stream. Bind once to claim
the group, then reuse its ordered schema to allocate a publication buffer.
"""
struct Writer{B,S} <: AbstractSignalWriter
    bus::B
    stream::S
    schema::SignalSchema
end
"""
Allocate zeroed Float64 signal storage using the supplied schema, names, group or bus
handle. The schema fixes slot ordering.
"""
SignalBuffer(h::Union{Reader,Writer}) = SignalBuffer(h.schema)

"""
Resolve a named group and its stream on an available bus. Throw for an unavailable bus or
missing group.
"""
function lookup(b, name)
    bus_status(b) == SNAPSHOT_OK || error("bus unavailable")
    i = findfirst(g -> g.name == name, b.registry.groups)
    isnothing(i) && throw(KeyError(name))
    b.registry.groups[i], b.streams[i]
end
"""
Bind an independent reader cursor to a named group. max_age_ns limits snapshot age in
monotonic nanoseconds; binding does not claim writer ownership.
"""
function bind_reader(b::AbstractSignalBus, name; max_age_ns=typemax(UInt64))
    g,s = lookup(b,name)
    Reader(b,s,SignalSchema(g),UInt64(0),UInt64(max_age_ns))
end
"""
Claim the single writer for a named group and owner. Throw on owner mismatch, an existing
claim, or guard contention during setup.
"""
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

"""
Require the buffer width and ordered schema names to match the bound stream; throw on mismatch.
"""
function check_buffer(h, buf)
    length(buf) == h.stream.width && (buf.schema === h.schema ||
        buf.schema.names == h.schema.names) || throw(ArgumentError("schema mismatch"))
end
"""
Return the native-word offset of sequence seq in a stream's circular history storage.
Sequence numbering starts at one.
"""
offset(s, seq) = s.base + 2 + Int((seq-1) % UInt64(s.capacity)) * (4+s.width)

# An optional readiness hint lets command readers avoid contending with a producer.
# The data copy still requires the guard, even after observing a new sequence.
"""
Return a readiness hint for a reader. The shared-memory specialization compares the
committed sequence; a true hint never replaces guarded reading.
"""
has_update(r::Reader) = true
"""
Publish the completed record sequence after payload writes. Shared streams use the native
release-store helper for cross-process visibility.
"""
commit_sequence!(s,seq) = (s.words[s.base+1] = seq)

"""
Publish one buffer with logical step, simulation time in seconds and monotonic timestamp in
nanoseconds. Return a bus status without waiting for a busy guard; reject backwards
step/time stamps and mark nonfinite payloads invalid.
"""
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
        # Readers may observe the new sequence only after every payload word is stored.
        commit_sequence!(s,seq+1)
        return SNAPSHOT_OK
    finally
        release(s.guard)
    end
end

"""
Copy the newest valid fresh record into dst and advance the reader cursor. Return
SnapshotResult; UNCHANGED, stale or invalid reads do not refresh dst.
"""
read_snapshot!(dst, r::Reader; now=nothing) = read_record!(dst,r,false,now)
"""
Consume the next retained record in sequence order, reporting overwritten records in
result.dropped. Invalid records advance the history cursor without copying their payload.
"""
read_history!(dst, r::Reader) = read_record!(dst,r,true,nothing)

"""
Implement guarded snapshot or history reads. Validate bus, age and validity before copying
payload; history consumption reports gaps and skips invalid payloads.
"""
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
        # Consume invalid history too, so a logger cannot stall forever on one bad record.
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
