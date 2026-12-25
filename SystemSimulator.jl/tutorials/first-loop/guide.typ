#set document(title: "SystemSimulator.jl • Your first closed loop")
#let ink = rgb("#17334a")
#let sea = rgb("#006e68")
#set page(paper: "a4", margin: (x: 19mm, y: 21mm),
  header: text(size: 9pt, fill: sea)[SYSTEM SIMULATOR  /  IMPLEMENTATION GUIDE],
  footer: context [#text(size: 9pt, fill: ink)[SRTCore   /   Julia 1.13] #h(1fr) #counter(page).display()])
#set text(size: 11pt, fill: ink)
#set par(leading: .65em)
#set heading(numbering: "1.")
#show heading.where(level: 1): set text(size: 21pt, fill: sea)
#show heading.where(level: 2): set text(size: 14pt)
#show raw: set text(size: 8.2pt)
#show raw.where(block: true): it => block(width: 100%, fill: rgb("#eff5f6"), inset: 8pt, radius: 3pt, breakable: false, it)
#let source(path) = block(below: 2pt, sticky: true, text(size: 9pt, fill: sea, path))
#let check(body) = block(width: 100%, inset: 10pt, stroke: (left: 2pt + sea), fill: rgb("#e5f6ee"), body)
#let next() = pagebreak(weak: true)

#text(size: 33pt, weight: "bold")[Your first closed loop]
#v(4pt)
#text(size: 16pt, fill: sea)[From a Julia function to independent model and I/O processes]
#v(7pt)
Imagine a cart one metre from the origin. A controller reads its position and commands a velocity toward zero. A *plant* is the thing being controlled. Here it is an equation describing the cart. Feeding its new position back to the controller closes the loop. You will build both halves, move one into a separate process and check that the answer survives the move. Then you will follow the drone application from an offline trajectory to a deployment with independent model, gateway, logger and monitor processes.

#figure(table(columns: (1fr,1fr,1fr), inset: 8pt, stroke: .4pt + sea,
  [*Measure* \ position $x_k$], [*Decide* \ velocity $v_k$], [*Advance* \ position $x_(k+1)$]),
  caption: [Read left to right, then feed the last cell back to the first.])

*Model-in-the-loop (MIL)* runs both mathematical models in one process. A process is a running program with its own memory. *Software-in-the-loop (SIL)* here launches the controller in a second Julia process. This tests the exchange protocol and process failures. The same controller function runs in both modes.

*Hardware-in-the-loop (HIL)* connects real equipment, often a controller, to a simulated counterpart. Real equipment keeps moving through time when software stalls. The drone chapters use in-memory CAN frames and a separate-process exercise without devices. They also explain how deployment entrypoints would be composed with a prepared CAN bus. These exercises cannot establish physical timing or safety.

#check[*Scope.* All exercises run offline. No device, CAN interface or dashboard is required. Never connect an actuator for this tutorial. Passing the checks gives no authorization for physical testing.]

*Prerequisites.* Basic functions, arrays and loops in Julia are enough. Use Julia 1.13 with this checkout. Start shell blocks in `SRTCore/SystemSimulator.jl` unless a block explicitly changes the working directory. Paths for code excerpts are relative to this directory. Build the native library before either cart run. The interoperability test also needs a C++17 compiler. For the drone chapters, keep the matching DroneExample repository alongside SRTCore and instantiate its project. The shared exercises require little-endian 64-bit Linux, a C11 compiler named `cc` and robust process-shared pthread mutexes.

#next()
#outline(title: [Reading map], depth: 1)
#v(10pt)
#check[*How to work through the guide.* Run the cart first. Rebuild it in a scratch file as you read the next chapters. For each transport, predict which step, sequence and timestamp a reader should see before you run a check. Source fragments are consecutive lines from the files shown above them. Shell blocks are instructions. The first half develops the bus and runtime from first principles. The latter half applies those contracts to the drone, including a worked process launch and a complete signal journey.]
#next()
= Orient yourself in the architecture
Before starting the cart, establish which part of the framework is responsible for each decision. A mathematical plant describes how a state evolves when an input is applied. A controller computes an input from a measurement and reference. A runtime interprets a schedule, checks the incoming sample, calls one model, and publishes its result. The bus stores samples and gives readers and writers a common interface. An application decides which models, groups, timings and service processes to assemble.

#figure(grid(columns: (1fr, 1fr), gutter: 8pt,
  grid.cell(colspan: 2, block(width: 100%, fill: rgb("#d9eee9"), inset: 10pt)[*Application configuration* \ Model choice • signal ownership • periods • process arrangement]),
  block(fill: rgb("#eff5f6"), inset: 10pt)[*Model* \ State and equations \ #v(4pt) Input → step → output],
  block(fill: rgb("#eff5f6"), inset: 10pt)[*Runtime* \ Bind and validate buffers \ #v(4pt) Schedule → call → publish],
  grid.cell(colspan: 2, block(width: 100%, inset: 10pt, fill: rgb("#d9eee9"))[*Signal bus* \ Common contracts for publishing, latest snapshots and history]),
  block(fill: rgb("#eff5f6"), inset: 10pt)[*Local bus* \ Ordinary Julia memory],
  block(fill: rgb("#eff5f6"), inset: 10pt)[*Shared memory* \ Local machine, multiple processes],
  grid.cell(colspan: 2, block(width: 100%, fill: rgb("#eff5f6"), inset: 10pt)[*Independent services* \ CAN gateway • logger • TCP monitor])),
  caption: [Responsibilities are separate even when an experiment runs several components in one process.])

SystemSimulator is one Julia module. Each source directory contains files that serve a particular purpose, and the main module includes them in dependency order. The signal and communication functions provide storage before the runtime constructs any bindings. Model interfaces precede the runtime, and the experiment coordinator uses those definitions. The application calls the top-level API using `using SystemSimulator`.

#table(columns: (1.5fr, 3fr), inset: 6pt, stroke: .4pt + sea,
 [*Directory*], [*Question answered*],
 [Signals/], [What is the shape of a sample, who owns it, and how is it read?],
 [Communication/], [How can independent processes reach the same bytes?],
 [Interfaces/ and Lifecycle/], [What may a model do, and is execution authorized?],
 [Runtime/], [How does one model execute safely at a boundary?],
 [SRTExperiments.jl], [How does a finite run collect pairs from independent models?])

A runtime can execute a plant or controller without knowing its peer's identity or transport. During independent deployment, each process uses the runtime loop and communicates through the bus. No live coordinator needs to invoke both model ticks. Whenever a loop appears in the source, ask whether it schedules a model, performs an I/O service, or orchestrates a finite experiment.

#next()
= Predict the motion and run the cart
The controller requests velocity $v = -2 x$. The minus sign steers the cart toward zero. Starting at $x=1$ metre gives $v=-2$ metres per second. Over one 20 ms plant step, holding that command moves the cart to $1 - 2 times 0.02 = 0.96$ metres. If the controller has yet to run again, a second plant step using the same command gives $0.92$ metres. A newly computed command might instead give $0.9216$ metres. Both results are consistent with the equations. The release order determines which command was available.

#source("Shell · from SystemSimulator.jl")
```bash
julia deps/build.jl
julia --threads=4 --project=. tutorials/first-loop/loop.jl --sil
```

The program runs a local controller and then a separate Julia controller. Expect two final positions closer to the origin than the initial position. Each run verifies 25 successful commands against their actual inputs. Elapsed wall time includes compilation and startup. Comparing two final positions for exact equality would mistake scheduler timing for a numerical invariant.

#check[*Predict a failure.* If the controller never publishes, the plant holds still with zero velocity. The count or position assertion must then fail. The timeout prevents an endless wait.]

#next()
= Define who owns each value <signal-contract>
A bus is a shared exchange point. Think of a named group as a row with ordered columns that must be read together. The registry describes those rows before storage is allocated. A writer publishes a complete row. Readers copy it into private buffers, so later changes to a producer's workspace cannot rewrite an earlier sample.

#source("tutorials/first-loop/loop.jl")
```julia
using SystemSimulator

const registry = SignalRegistry([
    SignalGroup(:plant_state, :plant, ["x"], ["m"]),
    SignalGroup(:controller_command, :controller, ["v"], ["m/s"])
])
```

The group name is the address, the next symbol identifies the permitted writer, and the two lists pair field names with units. The two runtime constructors use these group names. A field name does not convert units. Sending centimetres here would multiply the apparent distance by 100.

The constructor below makes a group into an ordered, immutable description. Julia's inner constructor uses `new` only after validating the inputs.
#source("src/Signals/Signals.jl")
```julia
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
```

The registry rejects duplicate group names. It computes a repeatable 64-bit identifier by processing the storage version, group names, owners, widths, field names and units in order. Each byte is combined by exclusive OR and multiplication with wraparound. A zero byte separates fields, explaining the ban on embedded zeros. Processes can check agreement before copying a value. The identifier detects layout mistakes and supplies no access control.

#check[*Small experiment.* Try declaring two names with only one unit. Construction must fail before a bus or child exists. A wrong owner instead fails when a writer binds. Keeping those checks separate allows several readers to share one description.]

#next()
== How processes agree on the contract

Two processes cannot rely on Julia object identity to determine whether their signal layouts match. A vector of six Float64 values might describe six positions, or three positions followed by three velocities. Knowing its length is insufficient. The receiving participant has to share the same interpretation of the values and their order.

The registry computes an identifier from the contract. Both sides can calculate it independently, and the creator records it in the shared-memory header.
#source("src/Signals/Signals.jl")
```julia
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
```

The constructor turns the collection of groups into a tuple. A registry describes one fixed layout for its lifetime. The input guard rejects an empty list of groups and repeated group names. Then it folds the strings that describe each group into a 64-bit value using FNV-1a. FNV-1a gradually combines bytes by XOR and multiplication. The result is a stable fingerprint, independent of the random hash seed of a Julia process.

The prefix `v1:Float64` identifies the storage convention. A zero byte separates fields so that two short names cannot be confused with one concatenated name. The count of signals contributes to the fingerprint, as do the names and their order, units, group ownership and group order. A consumer that reverses two signals normally calculates a different identifier. The fingerprint is a practical compatibility check; collisions are theoretically possible.

#next()
== Check compatibility at setup

Consider several distinct changes to a signal contract. The table predicts which changes affect the registry identifier. A fingerprint comparison is useful because a long list of names, units and owners may be tedious to compare manually across every process.

#table(columns: (2fr, 1fr, 2.3fr), stroke: .4pt + sea, inset: 6pt,
 [*Change*], [*Identifier*], [*Reason*],
 [Change x from metres to centimetres], [Changes], [Units are part of the interpretation],
 [Rename a writer], [Changes], [Group ownership changes],
 [Reverse group order], [Changes], [Memory offsets and meaning may change],
 [Choose a new run with the same groups], [Same], [Contract stays fixed; session changes],
 [Increase history capacity], [Same], [Capacity is checked separately in the header])

These checks are complementary. The schema identifier describes the structure of the data, the session identifier identifies a particular experiment, and size and capacity describe the allocated storage. A caller needs all of them to attach to the intended mapping. The identifiers do not authenticate a process. A group owner symbol identifies the logical writer in the API. Shared memory is intended for trusted participants on one host.

The header comparison also checks values that the fingerprint deliberately excludes. Suppose a process reconstructs exactly the correct group names but uses a ring capacity of 256 instead of 1024. Its layout calculation gives a smaller region. The file-size test fails before it uses any record offsets. If a previous experiment used the same capacity and registry, the expected session identifier still distinguishes the intended fresh run from the old one.

Keep a useful diagnostic distinction between a schema mismatch at attachment and a model binding error after attachment. A registry mismatch means the whole region is incompatible with the participant's expectations. A missing group or wrong owner during binding can occur even if attachment itself succeeded, because that code attempted to bind a group or claim a logical owner that the valid region does not provide. Fix the contract, role or binding that caused the error before starting a writer.

#check[*Reasoning exercise.* Imagine the controller expects position as the first value while the plant writes velocity first. Even if both publish a two-element array, their ordered field lists yield different schema identifiers. Attachment fails before the controller interprets those bytes.]

#next()
= Turn names into storage
Julia can look up a string in a dictionary, but repeating that work for every sample makes timing harder to predict. A schema pairs a name list with a dictionary of integer positions. A buffer carries that schema and an array of values in the same order.
#source("src/Signals/SignalBuffer.jl")
```julia
mutable struct SignalBuffer
    schema::SignalSchema
    values::Vector{Float64}
end
```

The following local and history bindings use a guard. The critical control channels use exclusive slots, as the cart implementation below shows.

A *binding* is the handle obtained when a participant chooses a group. At setup, resolve the name once, check authority, and claim its first storage word. Two tasks could both see an empty claim unless the check and write take place under the same guard. A guard permits one participant at a time to enter this section.
#source("src/Signals/Signals.jl")
```julia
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
```

The `finally` block runs even when the duplicate check throws. Releasing the guard lets other operations proceed. The claim stays set for the stream's lifetime. Create a new session for a different writer. A session identifies one run, even when another run has an identical registry.

A local bus allocates a vector of 64-bit words and a Julia spin lock per group. A spin lock normally waits by repeatedly checking a flag. Here a failed local try-lock returns `BUSY`. The stream's type parameter lets the same code work with a different guard in another process.
#source("src/Signals/Signals.jl")
```julia
struct Stream{L}
    words::Vector{UInt64}
    base::Int
    width::Int
    capacity::Int
    guard::L
end
```

The base is the index of the claim, followed by the sequence counter. Width counts values per record. Capacity counts records. With two values and capacity three, reserve $2 + 3 (4 + 2) = 20$ words. The next chapter accounts for the four extra words per record.

#next()
== Understand a binding and its private buffers

A schema describes names and integer positions. A stream identifies where records live and how they are guarded. A buffer is the private vector into which a participant writes values or copies an incoming record. This separation allows the runtime to resolve field names once and then use array indexing during every model update. The group definition from @signal-contract also determines the width of each binding.

Here are the handles returned when reader and writer bindings are created.

#source("src/Signals/Signals.jl")
```julia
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
```

A reader stores a bus and a particular stream, its schema, a cursor and its maximum permitted age in nanoseconds. A writer stores the same stream and schema without a read cursor. These bindings are handles to a region that already exists, so they do not allocate a new history ring. Calling `SignalBuffer(reader)` does allocate a private vector of the corresponding width. It starts with zeros; a status from a subsequent read tells the participant whether those zeros have been replaced with a valid publication.

Consider a controller that requires one group with positions and another with references. Its bindings each describe a separate stream. Each gets a separate scratch sample because one read can succeed while the other is unavailable. When the next tick runs, an unchanged result for the first binding leaves its previously copied values available. The combined runtime input is updated only after both bindings pass validation. This gives the model a well-defined ordered input vector even when two publications arrive at different moments.

The stream's guard belongs to the shared underlying record storage. It is the same logical guard for every participant attached to that group, while each local handle stores its own reference to it. This makes it possible for a plant writer, controller reader and logger reader to cooperate without direct knowledge of the other processes.

#next()
== Keep workspaces and cursors private

A binding connects the group to its private workspace. The following code is executed whenever a new component binds its reader, whether the bus is local or file-mapped. Different consumers can configure different freshness requirements even when they read the same stored record.

The reader creation is short.

#source("src/Signals/Signals.jl")
```julia
function bind_reader(b::AbstractSignalBus, name; max_age_ns=typemax(UInt64))
    g,s = lookup(b,name)
    Reader(b,s,SignalSchema(g),UInt64(0),UInt64(max_age_ns))
end
```

The lookup finds the group descriptor and the stream at the same index. It also checks that the bus is available. The default age is the maximum representable UInt64, convenient for deterministic simulation. A real-time consumer explicitly configures a bound. The cursor starts at zero, before the first sequence.

#figure(grid(columns: (1fr, 1fr, 1fr), gutter: 6pt,
  block(fill: rgb("#eff5f6"), inset: 8pt)[*Writer* \ Private output vector \ publishes ↓],
  block(fill: rgb("#eff5f6"), inset: 8pt)[*Reader A* \ Private input vector \ reads latest ↑],
  block(fill: rgb("#eff5f6"), inset: 8pt)[*Reader B* \ Private history sample \ reads next ↑],
  grid.cell(colspan: 3, block(width: 100%, inset: 10pt, fill: rgb("#d9eee9"))[One shared stream \ Mutex • writer claim • sequence • retained records])),
  caption: [The buffers and reader cursors belong to their participants. The record storage belongs to the stream.])

Imagine the plant has just published position 0.8 and immediately changes its working vector during the next integration. Previously published bytes are unaffected because publication copied the value into a record. A controller computes at its own pace after copying a complete snapshot from its private slot. It never receives a pointer into a mutable live model object.

A logger creates another reader for the same group. Sharing the model's reader would advance the model's cursor and could make subsequent logic see an unchanged sample unexpectedly. Creating an independent binding avoids this interference.

The runtime creates these handles in its constructor. Setup can afford to allocate a dictionary and discover positions. The repeated execution path operates on the preallocated arrays. Keep that pattern when adding another system or service.

#next()
= Publish one coherent history sample
The next sections follow the observer history path. A separate native channel supplies each critical reader. We will trace that path after building the models.

A ring buffer reuses a fixed number of slots. Sequence numbers begin at one. Subtract one, take the remainder after dividing by capacity, then multiply by record length. Add the two stream header words and the base. With capacity two, sequences 1 and 3 use the same slot.

#figure(table(columns: (1fr,1.4fr,1fr,1fr,1fr), stroke: .4pt + sea, inset: 6pt,
 [Step], [Acquired (ns)], [Sim. time], [Valid], [Values …]),
 caption: [A record stores four words of metadata before the payload.])

A publication first checks buffer layout, time, bus state and lock acquisition. Inside the guard, earlier steps and earlier acquisition times are refused. This is the final part of `publish!`, with `seq` holding the previous publication count.
#source("src/Signals/Signals.jl")
```julia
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
```

The data vector holds unsigned integers. Reinterpreting a floating-point value preserves its exact bit pattern, including a negative sign or fractional part. A numeric conversion to an integer would destroy information. The validity word records whether the producer authorized the sample and all numbers are finite.

Commit the sequence last. A reader checking the counter can now see that work is available. It must still take the guard to copy the record because the next publication could reuse the same slot.

#check[*A subtle result.* A writer can successfully publish an invalid record. The write succeeded, but its consumer will see `INVALID`. This distinction prevents an old command from appearing current after a failed computation.]

#next()
= Read the right record
A reader maintains a private cursor, the sequence it consumed. A dashboard wants the latest value. A logger needs each retained value in order. Give each its own reader so that refreshing a plot cannot advance the logger. Both paths share this part of `read_record!` under the guard.
#source("src/Signals/Signals.jl")
```julia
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
```

A snapshot chooses the newest sequence. A history read chooses the greater of the next desired sequence and the earliest still present. If the cursor is 1, capacity is 2 and the latest sequence is 5, only 4 and 5 remain. The first history read returns 4 and reports two drops. History advances past invalid entries so one bad entry cannot trap the logger.

*Three notions of time.* The step identifies a model update, simulation time gives its position in the mathematical experiment, and a monotonic timestamp measures elapsed host time. A measurement acquired at 100 ns and read at 111 ns is stale for a 10 ns limit. At 110 ns it still qualifies. A repeated read checks age before testing the cursor.

#check[*Preserve the destination.* No failed read copies data. `UNCHANGED` means the previous snapshot is still current for that reader. `NO_DATA` means nothing has been published. `STALE` forbids using old bytes even if they still look plausible. Pair a reader with its own persistent destination.]

#next()
== Reason about a ring over several updates

Consider a plant with a ring capacity of four. Each slot stores an entire record, including step, timestamp, validity and all values. The positions of those records are determined solely by the sequence counter. A read does not remove or reserve a slot.

#table(columns: 5, stroke: .4pt + sea, inset: 7pt,
 [*Latest sequence*], [*Slot 1*], [*Slot 2*], [*Slot 3*], [*Slot 4*],
 [1], [1], [—], [—], [—],
 [2], [1], [2], [—], [—],
 [3], [1], [2], [3], [—],
 [4], [1], [2], [3], [4],
 [5], [5], [2], [3], [4],
 [6], [5], [6], [3], [4])

At publication six the earliest available record is sequence three. A fresh latest-value reader obtains sequence six. A history reader whose cursor was one obtains sequence three and reports one dropped publication, namely sequence two. A history reader whose cursor was two obtains the same sequence three without reporting loss. These outcomes differ because both readers have their own cursor, even though they see the same memory.

The code uses remainder arithmetic to locate a record. For a record width of $w$ signals, each record occupies $4+w$ words. At capacity $C$ and one-based sequence $q$, the word index of the record is
$ i = b + 2 + ((q-1) mod C) (4+w). $
Here $b$ is the stream base, the word index of the writer claim. The following word holds the published sequence. Nothing needs to move when the ring wraps. Only the chosen record slot is replaced.

For the plant's six-value state group, set $w=6$ and suppose its stream begins at word $b=25$. At capacity four, the first record starts at word 27. The next record starts at 37. Sequence four begins at 57, and sequence five wraps to word 27. The sequence counter in the stream header is still five; it does not reset when the record position wraps. Keeping an ever-increasing sequence makes it possible to distinguish a new record in an old slot from an earlier publication.

A reader retains its received values in private memory. If it copied sequence four and the publisher wraps and overwrites slot four later, the copied sample remains unchanged. Before using that sample in an independent model update, however, the runtime still checks whether the acquisition timestamp meets the freshness requirement.

#next()
== Respond to each read status

The table explains the outcomes of `read_snapshot!` and the cases an application considers when choosing whether to call its model. In independent execution the runtime examines the latest record at every release. It can use unchanged data if the record remains young enough and belongs to that reader's buffer, or invoke the model's explicitly defined fallback.

#table(columns: (1.45fr, 2.3fr, 2.4fr), stroke: .4pt + sea, inset: 6pt,
 [*Read result*], [*Meaning*], [*Typical response*],
 [SNAPSHOT_OK], [Valid new record copied], [Use values and metadata],
 [UNCHANGED], [Same acceptable snapshot as before], [Reuse the reader's existing buffer if valid for the application],
 [NO_DATA], [No publication exists yet], [Wait, or use defined startup behavior],
 [STALE], [Latest acquisition age exceeds the bound], [Reject; apply missing-input policy],
 [INVALID], [Producer marked sample invalid or time is impossible], [Reject even if the old buffer is finite],
 [BUSY], [Guard could not be acquired immediately], [Retry within a deadline or use fallback],
 [DISCONNECTED], [Region or guard unavailable], [Stop using that session],
 [SESSION_CHANGED], [Header session mismatches handle], [Retire the handle and attach to the intended fresh session])

`SnapshotResult` reports a status, metadata and the count of lost records. A rejected snapshot does not copy data into the destination. A history read advances its cursor past an invalid record so subsequent valid publications remain accessible. The logger records the invalid sequence in its index without writing a data row.

#check[*Capacity design.* At 100 publications per second a capacity of 1024 retains approximately 10.24 seconds. If a logger is paused for 12 seconds, it cannot recover overwritten records unless they were stored elsewhere. Capacity determines a bounded recovery window; the bus is temporary storage.]

#next()
= Implement the two models
The controller has no internal state. Its first input slot is the measured position. Its output is a velocity that the plant will hold until another acceptable value arrives.

#source("tutorials/first-loop/loop.jl")
```julia
struct Feedback <: AbstractSystem end
function SystemSimulator.control_step!(::Feedback, x, v, p, dt)
    v[1] = -2 * x[1]
    nothing
end
```

The plant stores position between calls. At startup it has no command. A simulated stationary cart can safely use zero velocity for missing input. The fallback also applies when an old command exceeds the permitted age.

#source("tutorials/first-loop/loop.jl")
```julia
mutable struct Cart <: AbstractSystem
    position::Float64
end
function SystemSimulator.fallback_inputs!(::Cart, v)
    v[1] = 0.0
    true
end
function SystemSimulator.control_step!(cart::Cart, v, x, p, dt)
    cart.position += dt * v[1]
    x[1] = cart.position
    nothing
end
```

The addition implements $x_(k+1) = x_k + Delta t v$. Each successful step copies the new position into the output buffer. Changing the model field alone would leave the controller reading an old value.

The runtime factory binds both directions before scheduling and requests activation. Its 100 ms age limit is five nominal periods. A slow reader can reuse a value while it remains fresh.

#source("tutorials/first-loop/loop.jl")
```julia
function started(model, bus, owner, input, output)
    rt = SimulationRuntime(model, bus, owner, (input,), output, 0.02;
                           max_age_ns=100_000_000)
    start = Request(bus.session, owner, 1, :start)
    @assert submit!(rt, start) == :pending
    rt
end
```

The request belongs to this session and owner. A pending result means the request entered the queue. Only the next tick can apply it. That distinction matters when we look at failure handling.

#next()
= Follow a tick through failure
A tick is one attempt to execute the model. The owner services at most one queued change first. For each input, `gather!` reads into scratch, and accepts new or unchanged data within the age limit. It compares the newest and oldest acquisition timestamps across groups before copying any group into the combined input.
#source("src/Runtime/SimulationRuntime.jl")
```julia
function tick!(rt::SimulationRuntime,k,t;allow_missing=false)
    service!(rt,k,t)
    status = rt.active && !rt.inhibited[] && !rt.fault ? gather!(rt) : INVALID
    try
        # Only an active, healthy model can opt into a missing-input fallback.
        if allow_missing && rt.active && !rt.fault && !rt.inhibited[] &&
           status in (NO_DATA, STALE, INVALID, BUSY) && !isempty(rt.bindings)
            fallback_inputs!(rt.system, rt.inputs) && (status = SNAPSHOT_OK)
        end
        if status == SNAPSHOT_OK
            control_step!(rt.system,rt.inputs,rt.outputs,rt.params,rt.dt)
            all(isfinite,rt.outputs.values) || error("non-finite output")
        end
    catch exception
        exception isa InterruptException && rethrow()
        rt.fault = true
        rt.active = false
        status = INVALID
    end
    rt.inhibited[] && (status = INVALID)
    status == SNAPSHOT_OK || fill!(rt.outputs,0)
    result = publish!(rt.writer,rt.outputs,k,t;valid=status==SNAPSHOT_OK)
    result == SNAPSHOT_OK ? status : result
end
```

A skew limit bounds how far apart inputs were acquired. Two readings can both be young enough yet too far apart to describe the same situation. Configure explicit age and skew limits. The defaults are effectively unlimited.

An invalid input normally suppresses one execution. Free-running simulated plants may explicitly opt into safe replacement inputs through `fallback_inputs!`. The controller keeps the default invalid-zero behavior. A throwing callback or a nonfinite output latches a fault and deactivates the model. An independent inhibit flag is checked again after computation. The output is cleared and marked invalid on failure. If publication itself fails, its error takes precedence. A consumer still needs a timeout because a failed publication may leave the old record in storage.

#check[*Design check.* A command from an earlier release can still be fresh. A repeated read must keep the original timestamp so that a stalled producer cannot extend the command lifetime.]

#next()
== Connect the input and output contracts to a model tick

A `SimulationRuntime` owns one model instance, its input bindings, its output writer and its parameter state. It also holds the input and output scratch arrays reused at every tick. The model's `control_step!` accepts arrays and writes into an output buffer.

The gather operation illustrates how multiple groups become a coherent set of model inputs.

#source("src/Runtime/SimulationRuntime.jl")
```julia
function gather!(rt)
    lo,hi = typemax(UInt64),UInt64(0)
    for binding in rt.bindings
        result = read_snapshot!(binding.scratch,binding.reader)
        result.status in (SNAPSHOT_OK,UNCHANGED) || return result.status
        m = result.metadata
        lo,hi = min(lo,m.timestamp_ns),max(hi,m.timestamp_ns)
    end
    !isempty(rt.bindings) && hi-lo > rt.max_skew_ns && return STALE
    for binding in rt.bindings
        copy_by_pairs!(rt.inputs.values,binding.scratch.values,binding.pairs)
    end
    SNAPSHOT_OK
end
```

The first loop reads each group into its own scratch buffer. A successful read copies values and metadata. An unchanged read retains the values already held in that binding's buffer. The age check is performed on every read, so unchanged data is never automatically considered indefinitely usable.

The minimum and maximum acquisition timestamps indicate how far apart the input groups were obtained. They allow an application to reject measurements whose time difference is too large even when each lies within its own age bound.

Only after the first loop accepts all groups does the second loop copy each precomputed set of field pairs into the combined input. For instance, a drone controller may read a six-value state group and a two-value reference group. It gathers eight ordered values. The mapping between source positions and combined positions is calculated once, at construction. The control law reads those positions directly.

The model's internal state changes only when its step callback runs. A stale or invalid record normally prevents the callback from executing. For a simulated plant, the application may explicitly define `fallback_inputs!`; the drone uses zero thrust when its peer is missing. This policy is model-specific because a fallback that is reasonable for a simulated plant may be unsafe for a physical controller.

Output publication is separate from calculation. A model may compute successfully, yet publishing its output could fail because the bus became unavailable or a guard was busy. A downstream reader cannot assume a new output exists just because a step was scheduled. It checks the publication it actually sees.

#check[*Trace one tick.* Begin with the controller inactive, submit a start request, and publish a valid position. The next tick processes the start, gathers the position, computes a velocity and publishes it. Now inhibit the runtime before another tick. That invocation attempts to publish an invalid zero, regardless of the input. The consumer's safety decision depends on the invalid flag and freshness limit as well as the zero value.]

#next()
= Exchange the latest value without waiting
Every critical reader owns a *triple buffer*, three complete records with mutually exclusive roles. The writer fills its private back slot, the reader copies from its private front slot, and an atomic exchange hands off ownership through a middle slot. Atomic means another participant cannot observe half an index change. All three slots reside in mapped memory. Only their indices cross the ownership boundary.

#figure(table(columns:(2fr,1fr,1fr,1fr),inset:7pt,stroke:.4pt+sea,
 [*Action*],[*Front*],[*Middle*],[*Back*],
 [Start],[0],[1],[2],
 [Publish A],[0],[2 • A],[1],
 [Publish B],[0],[1 • B],[2],
 [Read B],[1 • B],[0],[2]),
 caption:[A slow reader skips A. Slot zero remains private until the reader releases it.])

The writer repeats the following exchange for each configured reader. The dirty bit indicates a new publication. The low two bits encode the index. Release ordering makes the completed record visible before ownership transfers. Acquire ordering protects the slot returned for reuse.

#source("deps/srt_ipc.c")
```c
    for (size_t i = 0; i < c->readers; i++) {
        lane *reader_lane = &c->lanes[i];
        if (reader_lane->back > 2) {
            return SRT_INVALID;
        }
        size_t slot = 3 * i + reader_lane->back;
        store_frame(c->frames + slot * c->stride, &m, x, c->width);
        /* Release the completed slot and acquire the returned spare.
         * Only this producer can mark the middle slot dirty.
         */
        uint64_t middle = atomic_exchange_explicit(&reader_lane->middle,
                                                   reader_lane->back | DIRTY,
                                                   memory_order_acq_rel);
        reader_lane->back = middle & SLOT_MASK;
    }
```

On the other side the native reader exchanges its old front slot only when a publication is pending. It reads metadata from the slot it owns. The writer cannot take that slot until the reader's next exchange.

#source("deps/srt_ipc.c")
```c
    lane *reader_lane = &c->lanes[c->index];
    /* Return the old front and acquire the latest published middle in one
     * exchange. A racing writer may replace the dirty middle with an even
     * newer frame. With a clean middle, keep ownership of the current front.
     */
    if (reader_lane->middle & DIRTY) {
        uint64_t middle = atomic_exchange_explicit(&reader_lane->middle, c->front,
                                                   memory_order_acq_rel);
        c->front = middle & SLOT_MASK;
    }
    if (c->front > 2) {
        return SRT_INVALID;
    }
    size_t slot = 3 * c->index + c->front;
    const char *src = c->frames + slot * c->stride;
    memcpy(m, src, sizeof *m);
    if (!m->sequence) {
        return SRT_EMPTY;
    }
    if (now == UINT64_MAX) {
        now = srt_now_ns();
    }
```

An unchanged value can still become stale because the acquisition timestamp stays fixed. A second consumer needs its own lane. Sharing the same index would let one consumer release a slot while another is still copying it.

#next()
== Stage history for the relay
A *single-producer, single-consumer ring* has exactly one writer advancing its head and one relay advancing its tail. The producer stores the same metadata and payload it gave the control reader. This happens after publication to all critical lanes.

#source("deps/srt_ipc.c")
```c
    size_t head = c->h->head;
    size_t tail = c->h->tail;
    if (head >= c->slots || tail >= c->slots) {
        return SRT_INVALID;
    }
    size_t next = (head + 1) % c->slots;
    if (next == tail || (valid && (next + 1) % c->slots == tail)) {
        c->h->dropped++;
    } else {
        store_frame(c->ring + head * c->stride, &m, x, c->width);
        atomic_store_explicit(&c->h->head, next, memory_order_release);
    }
```

One unused slot distinguishes full and empty. Another reserves room for an invalidation when ordinary traffic fills staging. A full ring loses a telemetry sample and increments the drop count. The next control publication can still proceed. A relay that encounters a busy history mutex retries the same tail before consuming a later record.

The cart wires two periodic workers and a telemetry relay together. In the split case the second worker supervises a separate controller process. The predicate checks the common deadline. Either endpoint finishing asks the other to stop.

#source("tutorials/first-loop/loop.jl")
```julia
function experiment(split)
    bus = ControlBus(registry)
    try
        cart = Cart(1.0)
        plant = started(cart, bus, :plant, :controller_command, :plant_state)
        deadline = monotonic_ns() + 30_000_000_000
        entry = "include(" * repr(@__FILE__) * "); child()"
        function controller(done)
            split || return feedback(bus, done)
            SystemSimulator.run_endpoint(entry, (bus.path, bus.session), done)
        end
        stats = run_control_workers!(bus, done -> SystemSimulator.run!(plant; stop=done),
                                     controller; stop=() -> monotonic_ns() > deadline)
        require_ok(stats.telemetry)
        @assert !plant.fault && abs(cart.position) < 1
        @assert all(iszero, stats.dropped)
        println("Final position (m) = ", cart.position)
    finally
        close!(bus)
    end
end
```

The result reports telemetry status and drops. The owner closes the mappings even on a failed assertion. Next we examine the separate file containing observer history.

#next()
= Understand shared history memory
Two Julia processes have separate address spaces. Each can have a vector at the same numerical address containing different data. Sending a pointer to the second process would tell it where to look in its own address space. The first process's Julia objects also depend on a garbage collector the second process cannot see.

A *mapping* asks the operating system to associate a range of addresses with bytes in a file. Two shared mappings of the same file can refer to the same underlying pages of memory at different virtual addresses. Both programs use their own array object to reach the same bytes. No per-step file open, text formatting or deserialization is required.

#figure(grid(columns: (1fr,1fr), gutter: 9pt,
  block(fill: rgb("#eff5f6"), inset: 9pt)[*Relay* \ Staged samples \ Local array view ↓],
  block(fill: rgb("#eff5f6"), inset: 9pt)[*Logger* \ Private read buffer \ Local array view ↓],
  grid.cell(colspan: 2, block(width: 100%, inset: 10pt, fill: rgb("#d9eee9"))[Shared file pages \ Header + descriptors + guarded state and command streams])),
  caption: [Only the fixed-format words cross the process boundary.])

A mapping solves *visibility*. It does not make a whole sample appear in a single operation. Imagine one writer replacing position and velocity while another process reads them. A new position paired with the old velocity is a plausible but impossible state. A mutex, a lock shared by readers and writers, makes each copy indivisible to other cooperating participants.

Use offsets in words relative to the start of the mapping. Each process computes where those offsets land locally. Keep object references, functions, dictionaries and private cursors outside the file. The logger sees its own registry and recomputes the same layout.

#check[*Where copies remain.* The plant copies its private buffer into shared storage. The controller copies a validated record into scratch space, retains its private slot, then calculates. Holding the lock during model execution would stall every other reader of that group.]

#next()
= Lay out the file by hand <memory-layout>
A word is eight bytes here. Start with eight header words, reserve four words per group descriptor, then append one guarded stream per group. The formula below uses Julia's one-based indexing. Checked arithmetic throws on overflow instead of wrapping a large size into a small allocation.
#source("src/Communication/SharedMemoryBus.jl")
```julia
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
```

For our two groups and capacity one the first stream starts at $9 + 4 times 2 = 17$. Each stream needs eight words for the native mutex, two for claim and sequence, and five for the record. The total is $8 + 8 + 2 times 15 = 46$ words, or 368 bytes.

#table(columns: (1fr, 2.2fr, 3fr), inset: 6pt, stroke: .4pt + sea,
 [*Words*], [*Purpose*], [*Cart interpretation*],
 [1–8], [Session header], [Ready, format, schema, session, size, capacity, count, reserved],
 [9–16], [Two descriptors], [Index, guard start, width, capacity for each group],
 [17–24], [State mutex], [Guards position and metadata],
 [25–26], [State header], [Claim and latest sequence],
 [27–31], [State record], [Step, timestamp, time, validity, x],
 [32–46], [Command stream], [Same pattern, with v at word 46])

The end of the allocation is one word before the next free index. The first stream's base is $17 + 8 = 25$. At sequence one the offset function skips two header words to reach word 27. Byte addresses start at zero, so the first byte of word 27 is at offset 208.

#check[*Check your layout.* Increase capacity to two. Each stream grows by five words. The second guard moves to word 37 and the total becomes 448 bytes. Both processes must agree on capacity even though the signal names are unchanged.]

#next()
= Create and attach safely
The creator obtains a temporary file with automatic deletion disabled. It owns cleanup. An attaching process opens that path for reading and writing because even a reader modifies a mutex. Both call the same `map_bus` function. After platform and library checks the code branches on ownership.
#source("src/Communication/SharedMemoryBus.jl")
```julia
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
```

Only the creator sizes the file. An attaching process checks the size before mapping. The magic constant marks the format version. The same layout from a previous run is still rejected if its session differs. These checks catch accidental mismatches. Use trusted processes and keep the temporary region private.

Next, build the descriptors. The expected offsets came from local arithmetic. A corrupted descriptor cannot redirect a participant to a different position.
#source("src/Communication/SharedMemoryBus.jl")
```julia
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
```

Only the creator initializes locks. Each stream keeps the array alive and records the local offset of its guard. The ready word is published after every descriptor and lock exists. Closing the file handle after mapping leaves the array usable. Closing a peer marks that handle closed. Closing the creator clears readiness and unlinks the path. An abnormal creator exit can leave a file behind. Never reuse it for another run.

#next()
= Synchronize across processes
A process-local lock cannot protect a second program. The C helper configures a pthread mutex for access by processes sharing its memory. Robust mode lets another participant detect an owner that exited inside the critical section. The build checks size and alignment against the reserved space.
#source("deps/guard.c")
```c
int init_guard(pthread_mutex_t *mutex) {
    pthread_mutexattr_t attributes;
    int rc = pthread_mutexattr_init(&attributes);
    if (rc) {
        return rc;
    }

    rc = pthread_mutexattr_setpshared(&attributes, PTHREAD_PROCESS_SHARED);
    if (!rc) {
        rc = pthread_mutexattr_setrobust(&attributes, PTHREAD_MUTEX_ROBUST);
    }
    if (!rc) {
        rc = pthread_mutex_init(mutex, &attributes);
    }
    pthread_mutexattr_destroy(&attributes);
    return rc;
}
```

The creation result is checked before any stream becomes ready. For the single readiness word, a release store orders initialization before publication. An acquire load observing that store sees the preceding initialization. The same helper operations publish and poll a sequence counter.
#source("deps/guard.c")
```c
void set_ready(_Atomic uint64_t *flag, uint64_t value) {
    atomic_store_explicit(flag, value, memory_order_release);
}

/**
 * Return the current readiness or sequence value from a shared atomic word.
 * Acquire ordering pairs with publication by set_ready. The result is a
 * snapshot, and a sequence hint still requires guarded access to the record.
 */
uint64_t ready(_Atomic uint64_t *flag) {
    return atomic_load_explicit(flag, memory_order_acquire);
}
```

Here the argument to the C helper is the address of the sequence word. Julia's `GC.@preserve` keeps the backing array alive while the pointer is in use.
#source("src/Communication/SharedMemoryBus.jl")
```julia
function commit_sequence!(s::Stream{Guard},seq)
    a = s.words
    GC.@preserve a set_ready(pointer(a,s.base+1),seq)
end
"""
Return a readiness hint for a reader. The shared-memory specialization compares the
committed sequence; a true hint never replaces guarded reading.
"""
function has_update(r::Reader{SharedMemoryBus})
    a = r.stream.words
    seq = GC.@preserve a ready(pointer(a,r.stream.base+1))
    seq != r.cursor
end
```

The reader compares the latest sequence with its private cursor. Matching numbers let a waiter yield without competing for the lock. A difference is only a hint. The guarded read still checks readiness, validity and time. A producer could already have begun another write.

#check[*Implementation order.* Build and test a single local stream first. Substitute the mapped word array and native guard while keeping the record algorithm identical. The shared conformance tests should observe the same statuses and values.]

#next()
= Distinguish delay from data loss
An ordinary lock wait could hang an experiment if the owner stopped making progress. The helper tries once, then at most 128 additional times while busy. The caller decides whether there is time for another attempt. This excerpt covers the retry and lock-error paths. On success the helper checks session readiness again before returning with the lock held.
#source("deps/guard.c")
```c
    int rc = pthread_mutex_trylock(mutex);
    for (int i = 0; rc == EBUSY && i < 128; i++) {
        rc = pthread_mutex_trylock(mutex);
    }
    if (rc == EBUSY) {
        return 1;
    }
    if (rc) {
        /* A dead owner may have left a partially written record. Retire
         * the entire session before giving up the inconsistent mutex.
         * EOWNERDEAD grants ownership even though trylock reports an error.
         * Unlock without marking it consistent so it cannot be reused.
         */
        set_ready(flag, 0);
        if (rc == EOWNERDEAD) {
            pthread_mutex_unlock(mutex);
        }
        return 2;
    }

```

A return of zero gives ownership. One signals contention. Two means the session cannot be trusted. On owner death the acquiring thread may now hold a lock protecting a partly replaced record. Clearing the session flag prevents subsequent operations across all groups from trusting it. The code deliberately abandons the session. A second readiness test catches shutdown while acquiring the lock.

The Julia wrapper translates native return values and supplies the region's first word as the readiness flag.
#source("src/Communication/SharedMemoryBus.jl")
```julia
function acquire(g::Guard)
    a = g.words
    rc = GC.@preserve a ccall((:take_guard,LIB), Cint,
        (Ptr{UInt64},Ptr{UInt64}), pointer(a,g.index),a)
    rc == 0 ? SNAPSHOT_OK : rc == 1 ? BUSY : DISCONNECTED
end
```

*Different failure, different detector.* A process that exits outside the critical section leaves no abandoned mutex. An existing record could look perfectly coherent. The supervisor checks process exit and deadlines. A free-running consumer must also bound acquisition age. No amount of locking establishes that a sensor is still alive.

#check[*Fault drill.* The communication tests terminate a disposable Julia child while it owns the guard. The next read and bus status must both indicate disconnection. Use the supplied test on a fresh offline session only.]

#next()
= Start a separate controller <sil-worker>
The parent sends only startup configuration through the trusted child process input. The cart passes a history path and session ID. Each process loads the same registry. A channel filename appends the one-based group number to the path. An incompatible session or channel shape fails before the endpoint can bind.

#source("tutorials/first-loop/loop.jl")
```julia
function child()
    path, session = SystemSimulator.endpoint_config()
    bus = attach_control(path, registry, session)
    try
        feedback(bus, () -> false)
    finally
        close!(bus)
    end
end
```

The child releases its attachment on return. The creator remains responsible for retirement. The same feedback loop runs with a local handle or an attached handle.

#source("tutorials/first-loop/loop.jl")
```julia
function feedback(bus, done)
    rt = started(Feedback(), bus, :controller, :plant_state, :controller_command)
    count = Ref(0)
    function verify(rt, step, t)
        @assert rt.outputs[1] == -2 * rt.inputs[1]
        count[] += 1
    end
    SystemSimulator.run!(rt; stop=() -> done() || count[] == 25, on_sample=verify)
    @assert count[] == 25
end
```

The verification callback runs immediately after a successful command. Reading the state again at that point could observe a later measurement. Checking the controller's own input buffer makes the comparison meaningful even if the plant advances several times during one release.

#check[*Process failure.* A dead writer cannot refresh its timestamp. Set a finite age limit and keep supervision active. Recreate the session after a participant fails. Reusing an ownership claim could allow two writers to modify a slot.]

#next()
= Change parameters at a boundary
A user might tune a controller while the model runs. If two fields are changed independently, a tick could use half the edit. Instead, one producer queues a request and the model owner applies it between ticks. The single-producer, single-consumer queue reserves one extra slot. Equal indices mean empty. Advancing the write index into the read index would mean full.
#source("src/Signals/SPSCQueue.jl")
```julia
function try_push!(queue::SpscQueue{T}, value::T)::Bool where {T}
    queue.closed[] && return false
    head = queue.head[]
    next = _queue_next(queue, head)
    if next == queue.tail[]
        queue.dropped[] += 1
        return false
    end
    @inbounds queue.storage[head] = value
    # Publish the initialized slot last; the single consumer observes head before reading.
    queue.head[] = next
    return true
end
```

Storage is filled before the atomic head update announces a new item. The consumer clears its slot and advances the tail. A full queue returns failure. The runtime marks that request `:full`. Do not mutate an enqueued request or send from multiple producers.

For a parameter operation, `apply!` stages changes in a second buffer. This branch runs on the owner.
#source("src/Runtime/SimulationRuntime.jl")
```julia
    elseif req.operation == :parameters
        isempty(req.entries) && return :rejected
        # Stage the entire patch: one invalid entry must not partly update live parameters.
        sync_values!(rt.candidate,rt.params)
        for (i,v) in req.entries
            1 <= i <= length(rt.params) && isfinite(v) || return :rejected
            rt.candidate[i] = v
        end
        valid_monitor_parameters(rt.system,rt.candidate) || return :rejected
        parameters_updated!(rt.system,rt.candidate)
        sync_values!(rt.params,rt.candidate)
        if rt.parameter_writer !== nothing
            publish!(rt.parameter_writer,rt.params,k,t) == SNAPSHOT_OK || error("parameter publication failed")
        end
        return :applied
```

First copy the accepted values, then patch finite entries by slot and validate the whole candidate without side effects. Only a valid candidate reaches the model hook. A throwing hook can have changed model internals, so a fault latches. Do not assume rollback of arbitrary model code. A publication failure can also occur after the parameter copy.

The owner remembers the last request ID and result. A repeated ID receives that result without reapplying a change. Older IDs expire. Use strictly increasing positive IDs in one session. A stop can be accepted while faulted. A reset requires an inactive, healthy runtime and an explicit model reset implementation.

#next()
= Send a request across the bus
A local queue contains Julia objects. A remote editor instead writes a numeric group declared by `command_groups`. One field encodes the operation, followed by a set flag and value per parameter. A separate flag allows an intentional zero. The record step carries the request ID. Only one request may be outstanding because a newer snapshot could overwrite a pending one.

Here the test creates a client after binding the owner and publishing the initial input. It tries to start twice before the first response.
#source("test/runtests.jl")
```julia
    client = CommandClient(b,:control)
    @test issue!(client,:start) == :pending
    @test issue!(client,:start) == :full
    remote_tick!(rt,port,0,0.)
    @test poll_ack!(client) == :applied && rt.active
    @test issue!(client,:parameters,[1=>3.]) == :pending
    publish!(w,x,1,0.01)
    remote_tick!(rt,port,1,0.01)
    @test wait_ack!(client,1.) == :applied && rt.params[1] == 3
```

The owner uses `remote_tick!` in place of `tick!` with the local queue unused. It decodes a request into reusable storage, processes the request and evaluates the tick before publishing a result.
#source("src/Runtime/RemoteControl.jl")
```julia
function remote_tick!(rt,port,k,t;kwargs...)
    received = receive_request!(rt,port,k,t)
    result = tick!(rt,k,t;kwargs...)
    if received
        status = acknowledge(port.request)
        if status == :applied && (rt.fault || (rt.active && result != SNAPSHOT_OK))
            status = :fault
            inhibit!(rt)
        end
        port.status[1] = something(findfirst(==(status),RESULTS),3)
        port.pending = true
    end
    # Retain a busy acknowledgement; reapplying its request would duplicate model changes.
    if port.pending
        status = publish!(port.replies,port.status,port.request.id,t)
        status == SNAPSHOT_OK && (port.pending = false)
        status in (SNAPSHOT_OK,BUSY) || inhibit!(rt)
    end
    result
end
```

A failed active tick can turn an applied request into a fault. A busy acknowledgement remains pending. The receiver will withhold new work and retry publication without reapplying the model change. The client checks both the ID and the numeric result code. A wait timeout is ambiguous because execution may already have occurred. Drain the response or retire the session. Never blindly issue a second action.

#next()
= Separate lifecycle from scheduling
*Lifecycle* describes whether an experiment is idle, ready, running, finished or faulted. A scheduler decides when to call a function. A scheduled call alone does not authorize motion. The cart uses the runtime's active flag. Coordinated applications can also bind lifecycle fields and call the lifecycle helper explicitly.
#source("src/Lifecycle/SystemLifecycle.jl")
```julia
function _advance!(lc, start, stop, duration, dt, reset, requested)
    starting = start > lc.prev_start_cmd
    stopping = stop > lc.prev_stop_cmd
    lc.prev_start_cmd = start
    lc.prev_stop_cmd = stop
    if reset
        lc.active = false
        lc.elapsed = 0.0
        lc.experiment_id = requested
        lc.owner = isnothing(lc.session) ? 0 : lc.session[]
        lc.state = Ready
        return :prepared
    end
    if lc.state in (Ready,Running) && lc.owner != 0 && lc.session[] != lc.owner
        lc.active = false
        lc.state = Faulted
        return :stopped
    end
    lc.state == Faulted && return :idle
```

An edge means a rise relative to the last command value. Holding a command high cannot repeatedly start a run. A reset records the requested ID, clears elapsed time, remembers the session owner and prepares the run. A changed owner can invalidate a prepared or running experiment. In coordinated mode, starting requires a matching positive ID while ready. Stop or reaching the configured duration ends activity.

The buffer wrapper uses cached slot indices. The caller binds these once with `bind_lifecycle`. Here is the connection between a numeric control panel and the state machine.
#source("src/Lifecycle/SystemLifecycle.jl")
```julia
function update_lifecycle!(lc::SystemLifecycle, p::SignalBuffer, s::LifecycleSlots, dt::Float64)
    extended = s.requested_id != 0
    reset = extended && lc.coordinated && p[s.reset] >= 1
    event = _advance!(lc,p[s.start_cmd],p[s.stop_cmd],p[s.duration],dt,reset,
                      extended ? p[s.requested_id] : 0.0)
    reset && (p[s.reset] = 0.0)
    _publish_lifecycle!(lc,p,s)
    return event
end
```

The short layout has start, stop, running, elapsed and duration fields. A requested ID selects the extended layout. In coordinated mode the wrapper consumes a reset once by clearing its field. The returned symbol describes the transition while the published fields describe the current state.

#check[*Predict the transition.* Prepare ID 7 with start low. Raise start with ID 8. The mismatch leaves the system ready. Return start to zero before raising it again with ID 7. The rising edge now starts the run. A model should gate its output on the resulting active state.]

#next()
= Schedule against a real clock <periodic-scheduler>
A 100 Hz controller has a 10 millisecond period. Sleeping ten milliseconds after each computation adds computation time to every cycle. Instead, `run_periodic!` measures from one fixed epoch. The scheduler accepts a callback, a stop predicate and an unsigned period in nanoseconds. The default epoch is the current reading of a monotonic clock, which measures elapsed time independently of calendar adjustments.
#source("src/Runtime/Periodic.jl")
```julia
function run_periodic!(tick,stop,period_ns::UInt64;epoch=monotonic_ns())
    period_ns > 0 || throw(ArgumentError("period"))
    k = missed = worst = UInt64(0)
    while !stop()
        due = epoch+k*period_ns
        now = monotonic_ns()
        if now < due
            yield()
            continue
        end
        skip = (now-due) ÷ period_ns
        missed += skip
        k += skip
        worst = max(worst,now-due)
        tick(k,now)
        k += 1
    end
    (;missed,worst)
end
```

At 36 ms with the next release due at 10 ms, the delay is 26 ms. Two full periods have passed. The callback receives index 3 and the scheduler next targets 40 ms. The reported worst delay includes the skipped periods. Yielding while early lets other tasks run but provides no hard real-time guarantee.

#table(columns: 4, stroke: .4pt + sea, inset: 6pt,
 [*Next index*],[*Due*],[*Observed*],[*Decision*],
 [0],[0 ms],[0 ms],[Run tick 0],
 [1],[10 ms],[36 ms],[Skip ticks 1 and 2, run 3],
 [4],[40 ms],[38 ms],[Yield and recheck],
 [4],[40 ms],[40 ms],[Run tick 4])

Skipping a callback matters for integration. A model that always advances one fixed step per invocation falls behind after a skip. Check release counters when comparing runs. The standalone runtime reports skipped releases and advances the model by its configured fixed step only on completed calls.

#check[*Measure separately.* Record the scheduled release, actual entry and completion of each callback in preallocated arrays. Entry minus scheduled release measures lateness. Completion minus entry measures execution time. Place reporting after the loop so printing does not become part of the measurement.]

#next()
== Follow the consequences of independent scheduling

For a controller running at 100 Hz, the nominal period is 10 ms. A gap in release numbers indicates a missed deadline. The simulated integration interval stays constant.

An independent runtime continues on its own clock, reads the latest acceptable input and publishes whenever its release is due. The transport service can poll for incoming data more frequently than the model is scheduled. There is no requirement for plant and controller step labels to match. This allows the same control law to run on a separate host whose monotonic epoch differs.

#figure(table(columns: 5, stroke: .4pt + sea, inset: 6pt,
  [*Host time*], [*0 ms*], [*5 ms*], [*10 ms*], [*15 ms*],
  [Plant], [Publish X0], [—], [Publish X1], [—],
  [Controller], [—], [Compute U0], [—], [Compute U1],
  [TX service], [Check latest], [—], [Send U0], [—],
  [RX service], [Poll], [Poll], [Poll], [Poll]),
  caption: [Illustrative schedules with different phase offsets. Actual release times and transport delays depend on the host.])

The controller runs five milliseconds after the plant. It can use the plant's latest state if it arrives before that release. Its output then waits for the gateway's next transmission opportunity. The plant may see that command at its next release, or later if the CAN frame arrives after the read. Input data age can therefore include publication, transmission, reception and the next model release.

The periods of the individual services matter because delays affect the closed-loop controller. Delay introduces phase lag, which can reduce stability margins. Choosing a 100 Hz plant and controller does not establish that measured end-to-end delay is below one period. A 100 Hz gateway transmit loop can contribute almost one additional period of waiting, and the receiving-side model can add another. The transport and scheduler contribute further jitter.

The runtime uses a fixed integration step. If the scheduler skips releases, the model still advances one nominal step per successful model call. The step in the publication describes the scheduled release index; simulation time derived from that index can get ahead of the actual integrated state after missed releases. Treat substantial misses as an experiment-quality problem. The scheduler counts them and resumes at the next release.

#check[*What to measure.* Observe departure time from the plant, gateway send and receive times, controller input age, and the time a command is used. The exchange benchmark isolates memory-copy cost but does not measure these quantities through a device. Independent services give the model timing isolation from slow disk and network operations, at the cost of asynchronous data arrival and additional coordination.]

#next()
= Keep observation outside the model
The controller records a pair using the inputs it actually consumed. The trace has its own staging ring. The model does not wait for a second state to align with the command.

#source("../SRTExperiments.jl/src/SRTExperiments.jl")
```julia
    function record(runtime,k,t)
        x,u = runtime.inputs.values,runtime.outputs.values
        sample[1] = count[]*dt
        copyto!(sample.values,2,x,1,length(x))
        copyto!(sample.values,2+length(x),u,1,length(u))
        require_ok(publish!(w,sample,k,sample[1]))
        count[] += 1
    end
```

The first slot stores controller integration time. The release number can skip when a deadline is missed. The sample count advances once per successful update. A finite run refuses an incomplete trace. A deployment logger must also inspect staging losses and any overwrites in the separate history ring.

#next()
= Put a message boundary in the loop
Controller Area Network (CAN) carries small messages called frames. A frame has an identifier and payload bytes. A catalog tells both sides which bits encode each measurement, its scale and its offset. The gateway prepares a list of slot and field pairs once per frame. The following functions belong to the optional adapter.
#source("../IO/CAN/SRTCANGateway.jl/src/SRTCANGateway.jl")
```julia
function encode(plan,src)
    bits = UInt64(0)
    for (slot,s) in plan.fields
        raw = clamp((src[slot]-s.offset)/s.scaling,0.,Float64((1<<s.length)-1))
        bits = CU.add_signal(bits,round(UInt64,raw),s)
    end
    CU.CanFrame(plan.id,CU.uint_to_payload(bits))
end
"""
Exchange each planned frame and decode it into route scratch storage. Return DISCONNECTED or
INVALID on transport/ID failure; partial scratch changes are not published here.
"""
function send_frames!(route)
    for plan in route.plans
        frame = exchange(route.device,encode(plan,route.input))
        isnothing(frame) && return DISCONNECTED
        frame.canid == plan.id || return INVALID
        bits = CU.data_to_int(frame.data)
        for (slot,s) in plan.fields
            value = CU.extract_signal(bits,s)*s.scaling+s.offset
            route.decoded[slot] = clamp(value,route.low,route.high)
        end
    end
    SNAPSHOT_OK
```

For a hypothetical field with scale 0.1 and offset −5, 1.23 becomes 62.3 counts, rounded to 62 and decoded as 1.2. Representable range and command limits are distinct. Saturation clips a value to the available range. Within range, rounding alone can change a trajectory. Check the catalog and physical limits before interpreting differences.

#figure(block(inset: 8pt, fill: rgb("#eff5f6"))[
  State → encode → exchange → decode → received state → controller \
  Command → encode → exchange → decode → received command → plant
], caption: [Both directions use the codec, including offline loopback.])

The offline route publishes its received group only after all required frames arrive with expected identifiers. It keeps the original acquisition timestamp. Repeating an old command must never make it younger. A failed transfer cannot certify a safe physical state.

#next()
= Verify the drone offline
The drone uses six measured state values and two commands. The controller and plant have separate periodic schedules in every mode. MIL uses Julia threads. SIL moves the controller to a process. Offline CAN wraps each model with an in-memory frame conversion.

#source("../SRTExperiments.jl/src/OfflineCAN.jl")
```julia
function SystemSimulator.control_step!(m::EncodedModel,x,y,p,dt)
    r = m.route
    control_step!(m.model,x,r.input,p,dt)
    for i in eachindex(r.input.values)
        isfinite(r.input[i]) || error("invalid CAN sample")
        r.input[i] = clamp(r.input[i],r.low,r.high)
    end
    require_ok(SRTCANGateway.send_frames!(r))
    copyto!(y.values,r.decoded.values)
    nothing
end
```

The adapter bounds the output, exercises the encoder and decoder, then copies the decoded values to the outgoing group. This checks quantization without opening an interface. The two application test suites exercise all three modes. The finite plant holds its initial state until a first command arrives, so loading the controller cannot cause free fall during startup.

#source("Shell · from SystemSimulator.jl")
```bash
cd ../../DroneExample/DroneExperiment.jl
julia --threads=4 --project=. test/runtests.jl
```

Look for the trajectory, offline CAN and gateway checks. A 0.2 second trace with 10 ms controller steps contains 21 pairs including the first observation at time zero. The plant's integration count depends on scheduling.

#next()
= Design the deployment across two hosts
A process has its own virtual address space, so a file mapping on the Raspberry Pi cannot directly share memory with a file mapping on the Linux PC. The two machines need their own session owners, registries and shared regions. The CAN bus transports signals between the two local gateways, which convert from the wire representation back into local Float64 records.

#figure(grid(columns: (1fr, 1fr), gutter: 8pt,
  block(width: 100%, inset: 8pt, fill: rgb("#eff5f6"))[*Raspberry Pi* \ Controller model (100 Hz) \ ↓ command, ↑ state],
  block(width: 100%, inset: 8pt, fill: rgb("#eff5f6"))[*Linux PC* \ Plant model (100 Hz) \ ↓ state, ↑ command],
  block(width: 100%, inset: 9pt, fill: rgb("#d9eee9"))[*Shared memory A* \ controller_command \ plant_state_rx],
  block(width: 100%, inset: 9pt, fill: rgb("#d9eee9"))[*Shared memory B* \ plant_state \ controller_command_rx],
  block(width: 100%, inset: 8pt, fill: rgb("#eff5f6"))[↓ TX, ↑ RX \ *Controller CAN gateway* \ Logger and monitor attach to A],
  block(width: 100%, inset: 8pt, fill: rgb("#eff5f6"))[↓ TX, ↑ RX \ *Plant CAN gateway* \ Logger and monitor attach to B],
  grid.cell(colspan: 2, block(width: 100%, inset: 10pt, stroke: .8pt + sea, fill: rgb("#eff5f6"))[Controller thrust → CAN bus → plant \ Controller ← CAN bus ← plant state])),
  caption: [Each host has its own session and two local groups. CAN carries commands toward the plant and measurements toward the controller.])

The local model and CAN gateway execute independent loops. The model publishes its computed output to the shared region. The gateway reads that output whenever a transmit release occurs, and writes decoded information when frames arrive. The model reads that received group during its next scheduled update.

#table(columns: (1.3fr, 2.5fr, 2fr), stroke: .4pt + sea, inset: 6pt,
 [*Process*], [*Responsibility*], [*Uses*],
 [Session owner], [Allocate mappings and relay staging to history], [Registry, native mapping],
 [Model], [Read inputs, step one mathematical model and publish outputs], [SystemSimulator and model adapters],
 [CAN gateway], [Encode and transmit local output; decode and publish received input], [Catalog and bus handles],
 [Logger], [Drain retained records and write a file and index], [History reader],
 [Monitor], [Poll latest records and publish V2 TCP telemetry], [Snapshot reader])

The deployment does not require a process to hold a reference to another process's Julia model object. A gateway can be launched separately from the model, and an observer can attach later. All participants must use the role's contract, path and session identifier. If the gateway becomes slow, the model still has its own schedule and freshness checks. If the logger becomes slow, data can be overwritten in its bounded history while computation continues.

The trade-off is coordination at startup and shutdown. The operator starts each session owner, then attaches the required services and model. Currently the command-line script does not supervise all services as a single process tree. This arrangement is explained in detail in the next chapters.

#next()
= Define the drone signal contract <drone-contract>
The registry is the most important application-level agreement for the local participants. Every local process uses the same source file, `SignalContract.jl`. It identifies signal groups, their logical owners and the order and units of the values. The plant state contains the lateral position $y$, altitude $z$, angle $theta$, lateral and vertical velocities, and angular velocity. The control outputs are the two rotor thrusts.

#source("../../DroneExample/DroneExperiment.jl/src/SignalContract.jl")
```julia
const REGISTRY = SignalRegistry([
    SignalGroup(:plant_state,:plant,["y","z","theta","vy","vz","omega"],
                ["m","m","rad","m/s","m/s","rad/s"]),
    SignalGroup(:controller_command,:controller,["T1","T2"],["N","N"])
])
```

The state is a six-element Float64 buffer. A controller receiving that buffer reads position at slots 1 and 2, angle at slot 3, velocity at slots 4 and 5 and angular velocity at slot 6. The two-value command group contains $T_1$ and $T_2$ in newtons. The group name identifies what record is meant; the owner identifies which code is permitted to bind its writer.

The controller receives its constant reference at construction. All six input slots therefore come from the measured state. Both finite and deployed controllers use this arrangement.

The logical names for the local output and the received input depend on which role is being launched.

#source("../../DroneExample/DroneExperiment.jl/src/SignalContract.jl")
```julia
function role_groups(role)
    role == :plant && return (:plant_state, :controller_command_rx)
    role == :controller && return (:controller_command, :plant_state_rx)
    throw(ArgumentError("role must be :plant or :controller"))
end
```

The first tuple member is the group's exact output name; the second is the exact input name expected on that host. The command-line role selects one of these two configurations. An unsupported role causes an argument error before the mapped session is constructed. Specifying the controller role for a plant session produces a different expected registry.

#table(columns: (1fr, 2fr, 2fr), stroke: .4pt + sea, inset: 6pt,
 [*Role*], [*Model output*], [*Model input*],
 [plant], [`plant_state`], [`controller_command_rx`],
 [controller], [`controller_command`], [`plant_state_rx`])

The `_rx` naming convention makes direction visible in code. A received group has the same ordered values as the remote output group, but it is a local publication produced by the gateway. This separates the transport boundary from the computation, and makes it possible to observe the raw local output and the decoded received group independently.

#next()
== Generate the two role-specific registries

The registry generation uses the common signal definitions to construct the two groups for a particular host. The input group's owner is the local gateway, because that process is responsible for publishing decoded samples into the shared-memory region.

#source("../../DroneExample/DroneExperiment.jl/src/SignalContract.jl")
```julia
function deployment_registry(role)
    output, input = role_groups(role)
    remote = role == :plant ? :controller_command : :plant_state
    local_group = only(g for g in REGISTRY.groups if g.name == output)
    remote_group = only(g for g in REGISTRY.groups if g.name == remote)
    received = SignalGroup(input, :gateway, remote_group.names, remote_group.units)
    SignalRegistry([local_group, received])
end
```

The function begins by resolving the output and input names. The remote variable refers to the group in the original registry that the opposite model writes. The two expressions with `only` search the immutable group definitions and return the unique match. During setup, a missing or ambiguous group triggers an error. The received group is reconstructed with a new name and owner while reusing its original names and units.

The result's group order is local output followed by received input. The runtime uses the registry to bind groups by name, and the shared-memory constructor uses the same group order to compute byte offsets.

#table(columns: (1.2fr, 2.2fr, 1.1fr, 2fr), stroke: .4pt + sea, inset: 6pt,
 [*Host*], [*Group name*], [*Owner*], [*Readers*],
 [PC], [`plant_state`], [plant], [Gateway TX, logger, monitor],
 [PC], [`controller_command_rx`], [gateway], [Plant, logger, monitor],
 [RPi], [`controller_command`], [controller], [Gateway TX, logger, monitor],
 [RPi], [`plant_state_rx`], [gateway], [Controller, logger, monitor])

The owner is associated with each group in the registry. The model role uses its own owner symbol when binding the output. The receive route binds its output using `:gateway`. The transmit route needs a reader and therefore makes no writer claim. Logger and monitor also bind readers, and each maintains its own cursor.

There are two separate agreements to check. On the PC, the session owner, plant runtime, gateway and observers each calculate the same plant registry identifier from identical ordered definitions. The Raspberry Pi participants calculate the same controller registry identifier among themselves. The two identifiers are generally different from each other because the group names, owners and ordering differ across roles. They do not have to match between machines. Cross-host compatibility depends on the CAN catalogs that define how values are transported.

#check[*Compatibility mistake.* If the plant side expects six state values but a logger is started with the controller role and the plant's mapping path, attachment is rejected by the schema check even though the two layouts have the same total memory size. A registry can also have the correct names but different units. The fingerprint rejects that local mismatch. The CAN catalogs are a separate contract that must be verified on both hosts.]

#next()
= Calculate the drone history layout <drone-memory>
In @memory-layout we calculated a hypothetical 368-byte history region for the cart's two one-value streams with capacity one. The drone's role-specific layout uses two groups with widths six and two, and a capacity of 1024 records per group.

#source("../../DroneExample/DroneExperiment.jl/src/SignalContract.jl")
```julia
const DEPLOYMENT_CAPACITY = 1024
```

Both the creator and every attaching participant use this capacity. When calculating the layout, remember that the global header has eight words, each group descriptor has four, and each stream begins with eight words reserved for a native mutex and two for the writer claim and sequence. A sample of width $w$ occupies $4+w$ words.

For the plant session the global overhead is $8+4 times 2=16$ words. The plant state stream occupies $10+1024 times (4+6)=10250$ words. The received command stream occupies $10+1024 times (4+2)=6154$ words. Adding them gives 16420 words, or 131360 bytes (approximately 128.3 KiB).

#table(columns: (1.45fr, 2.5fr, 1.3fr), stroke: .4pt + sea, inset: 6pt,
 [*Word indices*], [*Plant-session region*], [*Words*],
 [1–8], [Header], [8],
 [9–12], [Plant state descriptor], [4],
 [13–16], [Received command descriptor], [4],
 [17–24], [Plant state mutex], [8],
 [25–26], [Plant state claim and sequence], [2],
 [27–10266], [1024 state records × 10 words], [10240],
 [10267–10274], [Received command mutex], [8],
 [10275–10276], [Command claim and sequence], [2],
 [10277–16420], [1024 command records × 6 words], [6144])

For the controller role the smaller command stream comes first, the received state stream second. Widths and history sizes are the same, so both regions occupy the same number of bytes, although the stream offsets and schema identifiers differ.

Each record has four metadata words. A state record at the beginning of the plant stream stores its step in word 27, acquisition time in word 28, simulation time in word 29, validity in word 30 and the six state values in words 31 through 36. The angular measurement `theta` is the third state value, stored in word 33 of this first record. The reader normally uses the binding and record index to find these locations; a model should not hard-code global word offsets.

At 100 Hz, a 1024-record ring has a nominal history duration of 10.24 seconds. A logger can read through the ring independently of the controller's latest-value reads. The ring remains this size whether the experiment lasts two seconds or two hours. Permanent recording is delegated to the logger.

#check[*Verify the number.* The session owner creates a history file of exactly 131360 bytes for either role. A read-only inspection of that file's size during the device-free exercise should agree with the calculation. The complete disk file is the mapped region, not a CSV log.]

#next()
= Create a role session and attach other processes
The role registry fixes the group order. The session process allocates the history file and one native channel per group. The model and gateway use endpoint one in opposite directions. A second endpoint allows a C++ driver to consume the same publications concurrently.

#source("../../DroneExample/DroneExperiment.jl/src/SignalContract.jl")
```julia
const DEPLOYMENT_CAPACITY = 1024

# Endpoint 1 is the model or gateway. Endpoint 2 is reserved for an
# independent driver. Observers consume history without claiming either.
const CONTROL_READERS = 2
create_session(role) = ControlBus(deployment_registry(role); readers=CONTROL_READERS,
    capacity=DEPLOYMENT_CAPACITY,history=DEPLOYMENT_CAPACITY)
attach_session(role,path,session) = attach_control(path,deployment_registry(role),session;
    readers=CONTROL_READERS,capacity=DEPLOYMENT_CAPACITY,history=DEPLOYMENT_CAPACITY)
attach_history(role,path,session) =
    attach_bus(path,deployment_registry(role),session;capacity=DEPLOYMENT_CAPACITY)
```

The channel paths add `.ipc.1` and `.ipc.2` to the history path. The two capacities serve different delays. Staging covers relay delays. History covers logger delays. Each reader lane has three slots regardless of these capacities. A slow driver skips intermediate measurements independently of the CAN gateway.

The entrypoint selects the correct attachment before dispatching to a service.

#source("../../DroneExample/DroneExperiment.jl/examples/deploy.jl")
```julia
    attach = service in ("logger","monitor") ? App.attach_history : App.attach_session
    bus = attach(role,args[3],parse(UInt64,args[4]))
    try
        if service == "model"
            length(args) == 4 || error("usage: model ROLE PATH SESSION")
            App.run_model!(bus,role)
```

A logger attaches to history and never claims a control lane. The model binds a writer for its output and a reader for its received input. It runs against the same registry as the gateway, so a different field order would fail the schema check.

#next()
== Add a C++ participant
A driver links to the C library and includes its header. Open a separate handle for each endpoint. The executable interoperability test uses a one-value measurement and a one-value command. The group numbers begin at one. Reader indices in the C interface begin at zero.

#source("test/Communication/peer.cpp")
```cpp
int main(int argc, char **argv) {
    assert(argc == 5);
    auto session = std::strtoull(argv[3],nullptr,10);
    auto schema = std::strtoull(argv[4],nullptr,10);
    auto *state = srt_channel_open(argv[1],session,schema,1,1,4,2,0);
    auto *command = srt_channel_open(argv[2],session,schema,2,1,4,2,0);
    assert(state && command);
    assert(srt_bind_reader(state,1)==SRT_OK && srt_bind_writer(command)==SRT_OK);
    srt_meta m{};
    double x;
    assert(srt_read_latest(state,&x,&m,UINT64_MAX,UINT64_MAX)==SRT_OK);
    assert(x==21 && m.step==7 && m.valid);
    x*=2;
    assert(srt_publish(command,&x,m.step,m.simulation_time,srt_now_ns(),1)==SRT_OK);
    srt_close(command);
    srt_close(state);
}
```

Reader index one is the second consumer. The first Julia reader still owns its own front slot. The test receives 21 and publishes 42 in an independent group. Its unlimited age and hard-coded values are only for this device-free test. A production driver must reject stale or invalid inputs, match the exact payload width and use a separate group for its own output when another writer already owns the command.

Run the core tests in @verification to compile and run the driver. The setup passes the session, schema and channel paths directly. No Julia object layout enters the C++ program.

#next()
== Read the plant and controller adapters

The model-specific step functions explain why the same runtime can handle a plant and controller. The controller state and output are ordered signal buffers. The control law lives in DroneController, whereas the adapter translates slots into the interface expected by the control law.

#source("../../DroneExample/DroneExperiment.jl/src/Models.jl")
```julia
struct Controller <: AbstractSystem
    command::DC.ThrustCommand
    reference::DC.DroneReference
    params::DC.DroneControllerParams
end
function SystemSimulator.control_step!(c::Controller,x,u,params,dt)
    state = (y=x[1],z=x[2],theta=x[3],vy=x[4],vz=x[5],omega=x[6])
    DC.control!(c.command,state,c.reference,c.params)
    u[1],u[2] = c.command.T1,c.command.T2
    nothing
end
```

The state named tuple gives each of the six numeric slots a meaningful name. The field order corresponds exactly to `plant_state` or `plant_state_rx` in the contract. The controller uses its configured target in all modes. The controller updates its reusable thrust command and copies the two outputs into the runtime's output buffer. The runtime publishes these values to the controller-owned group.

The simulated plant receives two thrust values and produces six state values after one integration step.

#source("../../DroneExample/DroneExperiment.jl/src/Models.jl")
```julia
struct Plant{I} <: AbstractSystem
    integrator::I
end
function SystemSimulator.control_step!(p::Plant,u,x,params,dt)
    DP.set_thrust!(p.integrator,u[1],u[2])
    DP.step!(p.integrator)
    copyto!(x.values,p.integrator.u)
    nothing
end
```

Observe the different argument names. For the controller, `x` is state input and `u` is command output. For the plant, `u` is command input and `x` is state output. Both have the same generic runtime signature. The plant adapter applies the two thrust inputs through DronePlant, advances the integrator by one configured step and copies the resulting state into the six-value buffer. Neither adapter encodes a CAN frame, opens a file, maps another host's memory, or calls the peer.

The important relationship is mathematical. The controller uses the latest available state to compute thrust. The plant uses the latest available thrust to update state. During independent operation the two computations are scheduled separately and communicate asynchronously through their buses and gateway.

#check[*Understand the boundary.* To reuse this deployment with another controller algorithm, keep the same input and output contract and implement its control step. To use a different measurement transport, implement a gateway that publishes the same received input. The numerical model and its scheduler can remain unchanged when those interfaces match.]

#next()
= Run a device-free deployment exercise <drone-exercise>
Try the session and model entrypoints without opening a virtual or physical CAN device. The simulated plant's fallback behavior permits it to run with zero thrust when no remote input has been published. Its output is still useful for verifying that independent processes attach correctly.

Use the shell blocks below from the SystemSimulator directory. From here, the example project is at `../../DroneExample/DroneExperiment.jl`. The matching environment must be instantiated before the model runs. Build the C helper once per checkout and once per host architecture. Use a fresh shell for each terminal in this example.

#source("Shell · prepare the native helper and example project")
```bash
julia deps/build.jl
julia --project=../../DroneExample/DroneExperiment.jl \
    -e 'using Pkg; Pkg.instantiate()'
```

In terminal A start the session owner with the plant role.

#source("Shell · terminal A — session owner, no CAN device")
```bash
julia --project=../../DroneExample/DroneExperiment.jl \
    ../../DroneExample/DroneExperiment.jl/examples/deploy.jl \
    session plant
```

The program prints a path and a decimal session identifier and remains running. The identifier is randomly generated, so do not copy a value from a previous run. Record the two actual values and keep this terminal open. At this point the memory file exists, but no model has written state records. A reader that attaches now should observe `NO_DATA` for the plant group.

In terminal B, define `BUS` and `SESSION` using the values printed in terminal A. The angle brackets in the example are placeholders inside quoted strings; replace the whole string contents with your own values before running.

#source("Shell · terminal B — model process, no CAN device")
```bash
BUS='<path printed by terminal A>'
SESSION='<session identifier printed by terminal A>'
julia --project=../../DroneExample/DroneExperiment.jl \
    ../../DroneExample/DroneExperiment.jl/examples/deploy.jl \
    model plant "$BUS" "$SESSION"
```

The new process loads the plant and controller adapters, attaches to the plant region and constructs only the plant runtime. It queues its start request and begins scheduled model updates. Compilation can delay the first release. No CAN gateway is running here, so the received-command group remains empty. The simulated plant uses the documented zero-thrust fallback and publishes its evolving state. Do not expect an altitude-holding trajectory in this exercise.

The terminal remains active until interrupted. A separate reader will confirm that the plant is producing valid state records. Note that there are now two distinct operating-system processes: neither required the other to execute its loop, and the session process does not contain the integrator.

#check[*Safety boundary.* This exercise intentionally uses a simulated plant without a gateway. It opens no CAN socket and requests no actuator output. A valid state snapshot here establishes only that the process and mapping work.]

#next()
== Inspect the live mapping from a third process
While terminal A and terminal B are running, create an independent reader in terminal C. The following command includes the same session contract used by the service entrypoint. It attaches to the existing region and polls a plant-state reader until it receives a valid snapshot or a timeout. It then prints the names, sequence, acquisition metadata and values from that snapshot.

Set the two variables again in terminal C. Each shell has its own environment.

#source("Shell · terminal C — inspect a state snapshot")
```bash
BUS='<path printed by terminal A>'
SESSION='<session identifier printed by terminal A>'
julia --project=../../DroneExample/DroneExperiment.jl -e '
    using SystemSimulator
    include("../../DroneExample/DroneExperiment.jl/examples/services.jl")
    bus = DeploymentServices.attach_history(
        :plant, ARGS[1], parse(UInt64, ARGS[2]))
    try
        r = bind_reader(bus, :plant_state)
        sample = SignalBuffer(r)
        result = Ref(SnapshotResult(NO_DATA))
        @assert timedwait(20.0) do
            result[] = read_snapshot!(sample, r)
            result[].status == SNAPSHOT_OK
        end == :ok
        println(signal_names(sample))
        println(result[].metadata)
        println(sample.values)
    finally
        close!(bus)
    end
' "$BUS" "$SESSION"
```

The command should print the six ordered field names, metadata with the active session and a vector of finite state values. The code retains the metadata from the successful poll. A subsequent read might return `UNCHANGED` if the reader observes the same publication. Exact numbers depend on the moment of attachment and the model's release count; there is no fixed predicted vector for this free-running example.

Use `stat` while the session owner remains active to compare the file allocation with the calculation on the previous pages.

#source("Shell · check the local mapped-file size")
```bash
stat --format='%s bytes' "$BUS"
```

The expected size of this deployment's plant history file is 131360 bytes, as calculated in @drone-memory. The observer has an independent reader cursor; exiting it does not stop the model. Its closing call marks its own attachment closed. It is not the creator and cannot unlink the session through `close!`.

When finished, interrupt the model process in terminal B first. The runtime attempts to publish an invalid zero output and closes its attachment when it exits. A reader that attaches while terminal A still owns the bus should see that publication as invalid, unless publication failed. Stop terminal A last. The session owner clears readiness and removes the mapping path. Restarting the exercise creates a new session even if the registry is identical.

#next()
= Configure the gateway and its direction of travel
The exercise in @drone-exercise demonstrates that a model can run without the gateway process. To connect two independent sessions, the gateway uses separate transmit and receive routes. It reads a group published by its local model and writes the received copy of the remote model's output. It does not call either model's step function.

#source("../SRTExperiments.jl/src/Deployment.jl")
```julia
function gateway_routes(bus,role; role_groups, state_catalog, command_catalog, limits)
    output,input = role_groups(role)
    if role == :plant
        tx = SRTCANGateway.TransmitRoute(bus,output,state_catalog)
        rx = SRTCANGateway.ReceiveRoute(bus,input,:gateway,command_catalog;limits)
    else
        tx = SRTCANGateway.TransmitRoute(bus,output,command_catalog;limits)
        rx = SRTCANGateway.ReceiveRoute(bus,input,:gateway,state_catalog)
    end
    tx,rx
end
```

The plant side selects the state catalog for transmission and the thrust catalog for reception. The controller side selects the thrust catalog for transmission and the state catalog for reception. In both cases, `role_groups` chooses the local model's output and the remote input. The RX route binds the input group writer as `:gateway`. The TX route only binds a reader.

The command routes use the configured physical limits. The default limit in the deployment is 0 to 49.05 N per thrust component, corresponding to the nominal parameters in the example. If the application changes the operating limits, both gateways must use a compatible configuration. The representable CAN field range may be much larger. A command that can be encoded into a CAN field is not automatically a permissible command.

#figure(table(columns: (1.35fr, 1.25fr, 1.2fr, 1.3fr), stroke: .4pt + sea, inset: 6pt,
 [*Plant-side group*], [*Plant gateway*], [*Controller gateway*], [*Controller-side group*],
 [Plant state], [Encode →], [Decode →], [Received state],
 [Received command], [← Decode], [← Encode], [Controller thrust]),
 caption: [Each direction uses distinct outbound and received groups.])

The plant's state published locally is a full-precision Float64 vector. The controller's received state is reconstructed from encoded values. It is possible for these two vectors to differ slightly because of quantization, which means conversion of a continuous quantity into discrete representable counts. The same distinction holds between the controller's thrust output and the plant's received thrust. The two gateways enforce matching bit layouts through the catalogs.

#next()
== Understand the CAN catalog and its relationship to the signal schema

The shared-memory signal registry describes the Float64 representation used locally. The CAN catalog describes the messages transmitted across the bus. CAN identifiers distinguish messages; each message has a payload of up to eight bytes in the classical CAN format used here. Scaling describes the physical quantity represented by each increment of a raw integer count, and the offset determines which physical value is represented by count zero.

#source("../../DroneExample/DroneExperiment.jl/src/catalogs.jl")
```julia
const THRUST_CMD_MESSAGES = CP.CanMessage[
    CP.CanMessage(
        "DroneThrustCmd",
        CP.CanId(3, 0xFF, 0x01, 0x10),
        CP.Signal[
            CP.Signal("T1", 1, 1, 16, 0.01, 0.0),
            CP.Signal("T2", 3, 1, 16, 0.01, 0.0),
        ],
    ),
]
```

For each field, denote the physical value by $v$, scaling by $a$ and offset by $b$. The encoder calculates a raw integer by rounding $(v-b)/a$ after limiting it to the available raw range. The decoder computes $a r+b$, where $r$ is the raw count. In the two command fields the offset is zero. Sketch the conversion for a 12.34 N input before reading the explanation below.

The command message contains two 16-bit unsigned fields, each using 0.01 N per count and offset zero. A thrust of 12.34 N is encoded as 1234 counts and decoded back to a value at the catalog's resolution. A value that lies between two counts is rounded within the available field range. The example's command limit is applied separately from this encoding.

Consider a value of 12.344 N. With 0.01 N resolution it becomes 1234 raw counts and is reconstructed as 12.34 N. In the unsaturated region the difference caused by rounding is at most half a count, or about 0.005 N. Saturation can introduce much larger error. A value above the route's 49.05 N default command cap is clipped to that cap before encoding, even though the 16-bit field can represent a larger numeric value. The received copy is what the plant actually uses.

The catalog includes the identifier with its J1939 fields, the payload positions and encoding. The transmitter and receiver need matching message definitions on both hosts. If one endpoint interprets a field as 0.01 per count and the other interprets it as 0.1, decoded thrust is scaled incorrectly. An identical local registry provides no protection against such a wire-level mistake. The shared-memory schema and CAN catalog must be checked as separate contracts.

#next()
== Decode the two state messages

The plant publishes a six-value state group in one shared-memory record. The CAN representation is divided into two frames because a classical frame has an eight-byte payload. The state catalog defines which values each message carries and the physical interpretation of the bits.

#source("../../DroneExample/DroneExperiment.jl/src/catalogs.jl")
```julia
const STATE_OUTPUT_MESSAGES = CP.CanMessage[
    CP.CanMessage(
        "DroneState1",
        CP.CanId(3, 0xFF, 0x02, 0x10),
        CP.Signal[
            CP.Signal("Y", 1, 1, 16, 0.01, -300.0),
            CP.Signal("Z", 3, 1, 16, 0.01, -300.0),
            CP.Signal("Theta", 5, 1, 16, 0.001, -30.0),
            CP.Signal("Vy", 7, 1, 16, 0.01, -300.0),
        ],
    ),
    CP.CanMessage(
        "DroneState2",
        CP.CanId(3, 0xFF, 0x03, 0x10),
        CP.Signal[
            CP.Signal("Vz", 1, 1, 16, 0.01, -300.0),
            CP.Signal("Omega", 3, 1, 16, 0.01, -300.0),
        ],
    ),
]
```

The state is split into two extended-ID CAN frames. The first carries lateral position, altitude, angle and lateral velocity, and the second carries vertical velocity and angular velocity. Each field has its own byte position, bit width, scaling and offset. For example, an angle of 0.2 rad with scaling 0.001 and offset −30 rad corresponds to 30200 raw counts. The gateway decodes by multiplying the count by the scaling and adding the offset.

The names of catalog signals are matched to bound slots case-insensitively. Thus the catalog's `Theta` refers to the slot called `theta` in the shared-memory schema. The setup builds a frame plan, checks that every slot is represented exactly once and that frame IDs are unique, and verifies that configured command limits fit the field ranges. The same plans are reused during execution.

The wire carries only its CAN identifier and payload in the current application protocol. It carries neither the local registry fingerprint nor the sending session or the model's step and timestamp. Consequently both hosts must deliberately use compatible catalogs. A local schema check cannot detect an incompatible remote catalog, a remote session restart, or an old payload delayed in the transport. Verify catalog definitions on both machines before commissioning.

#next()
== Follow the transmit route and its freshness policy

A live transmit route binds a latest-value reader for an outbound group, allocates a private sample buffer and compiles the catalog into a list of frame plans. Each plan contains the CAN identifier and the signal fields associated with input indices. The gateway can repeatedly read and encode the group without resolving names during transmission.

#source("../IO/CAN/SRTCANGateway.jl/src/LiveGateway.jl")
```julia
struct TransmitRoute{R}
    reader::R
    sample::SignalBuffer
    plans::Vector{FramePlan}
    low::Float64
    high::Float64
    command::Bool
end

"""
Bind a source reader and compile frame plans before live transmission. max_age_ns sets
freshness; supplying limits identifies a command route.
"""
function TransmitRoute(bus, group, catalog; max_age_ns=50_000_000, limits=nothing)
    reader = bind_reader(bus, group; max_age_ns)
    sample = SignalBuffer(reader)
    plans, low, high = frame_plans(sample, catalog, limits)
    TransmitRoute(reader, sample, plans, low, high, limits !== nothing)
end
```

The `reader` member refers to the local model output. The route claims its assigned reader once and allocates a sample vector of the correct width. The `plans` array holds precomputed field layouts. `low` and `high` are the range for command limiting; state routes use an unbounded physical range until they reach the representable CAN fields. The Boolean `command` distinguishes a route that must attempt a zero on missing input.

The 50 ms default age bound is a property of the reader handle. Other readers observing the same group may use a different age policy. For example, a historian needs to record older retained samples; a gateway should reject an old command even if an observer would still show it on a graph. Those different policies do not change the original bytes of the published record.

#next()
== Compile CAN fields into slot bindings

At gateway setup, the catalog's textual signal names must be associated with the ordered signal buffer. The same helper is used by the offline route and live TX/RX routes. This is the transport analogue of binding model input fields. The actual code converts names to lower case, validates each field and refuses incomplete or ambiguous catalogs.

#source("../IO/CAN/SRTCANGateway.jl/src/SRTCANGateway.jl")
```julia
function frame_plans(src,catalog,limits)
    slots = Dict(lowercase(n)=>i for (i,n) in enumerate(signal_names(src)))
    plans = FramePlan[]
    used = Int[]
    for msg in catalog
        fields = Tuple{Int,CU.Signal}[]
        for sig in msg.signals
            isfinite(sig.scaling) && sig.scaling > 0 && isfinite(sig.offset) &&
                0 < sig.length <= 32 || throw(ArgumentError("invalid field"))
            slot = slots[lowercase(sig.name)]
            push!(used,slot)
            push!(fields,(slot,sig))
        end
        push!(plans,FramePlan(CP.encode_can_id(msg.canid),fields))
    end
    # A publish represents the full group, so every slot must appear exactly once.
    sort(used) == collect(1:length(src)) && allunique(p.id for p in plans) ||
        throw(ArgumentError("incomplete or ambiguous catalog"))
    low,high = isnothing(limits) ? (-Inf,Inf) : limits
    if !isnothing(limits)
        isfinite(low) && isfinite(high) && low <= 0 <= high || throw(ArgumentError("limits"))
        for plan in plans, (_,s) in plan.fields
            s.offset <= low && high <= s.offset+s.scaling*((1<<s.length)-1) ||
                throw(ArgumentError("limits exceed encoding range"))
        end
    end
    plans, Float64(low), Float64(high)
end
```

The dictionary maps normalized names to slot indices, and the outer loop builds one `FramePlan` for each message. Its field pairs hold the index in the local signal buffer and a CAN signal descriptor. The gateway validates scaling, field length and offset before attempting to encode a model value. The `used` list must contain each local slot exactly once, and message identifiers must be distinct. The final limit checks prevent a configured command bound from exceeding the representable field range.

For example, the plant group places `theta` at slot 3. The catalog uses `Theta` in the first state message. Setup normalizes the two names, finds index 3, and records the pair with the corresponding 16-bit signal descriptor. The encoder later accesses the value by that integer index and uses scaling 0.001 and offset −30. The receiver builds the same association against its own received-state group.

This contributes to both clarity and predictable execution. A missing field or a configuration error is detected once while the component starts. The repeated frame processing path operates on the compiled list of indices rather than repeatedly searching a dictionary for field names.

#next()
== Transmit the latest valid command

Once the route is constructed, its reader, buffer, field plans and limits remain the same for successive publications. The gateway invokes the following function at each transmit opportunity. Since CAN timing can differ from the local model's release timing, the returned snapshot status determines its response.

The input to `transmit!` is the route and a device used to send encoded frames. The route's reader remembers the sequence consumed and the maximum input age. A model publishes a new sample whenever its own scheduled step completes. The gateway can poll between model publications, so the status decides what, if anything, should be sent.

#source("../IO/CAN/SRTCANGateway.jl/src/LiveGateway.jl")
```julia
function transmit!(route::TransmitRoute, device; now=nothing)
    result = read_snapshot!(route.sample, route.reader; now)
    if result.status == SNAPSHOT_OK
        # Clamp engineering values before quantization into payload bits.
        if route.command
            for i in eachindex(route.sample.values)
                route.sample[i] = clamp(route.sample[i], route.low, route.high)
            end
        end
        return send_sample!(route, device)
    elseif result.status == UNCHANGED
        return UNCHANGED
    end
    route.command && zero!(route, device)
    result.status
end
```

When a new valid sample is available, the route optionally clamps the command values to its configured range, encodes the frames and invokes its device method. An unchanged valid snapshot is skipped. If no new sample exists and the old one remains fresh, the TX route does not send a duplicate copy under a new timestamp.

An invalid or stale snapshot follows a different policy. A state route does not send an invalid state. A command route attempts to send an encoded zero command. This becomes particularly important when the controller process stops publishing or the input writer fails. The default maximum age is 50 ms, which corresponds to five nominal 10 ms model periods. If the gateway repeatedly observes unavailable or stale commands, it can repeatedly attempt zero frames at its TX releases.

The gateway copies from its dedicated slot and performs device I/O using its private buffer. A slow transmitter may skip intermediate publications. Nonblocking writes can fail, so the receiver must enforce its own freshness limit even if a final zero never arrives.

The zero frame is an attempt to communicate a safe command. A closed socket, lost connection or powered-down remote host can prevent a frame from arriving. This is why the receiving model must also check the freshness of its local received group. A transmitter alone cannot ensure that another machine applies zero thrust.

#next()
== Follow the receive route and its publication policy
The receive route is a writer rather than a reader. It binds the gateway-owned input group and builds a sample buffer from the expected catalog. The state vector spans two frames, so the route assembles them into one coherent sample before publishing.

The code first checks the expected frame sequence and assembly window.

#source("../IO/CAN/SRTCANGateway.jl/src/LiveGateway.jl")
```julia
function receive!(route::ReceiveRoute, frame; stamp=monotonic_ns())
    # A first frame always starts a fresh set. Do not combine fragments across
    # a timeout, duplicate first frame, or unexpected ordering.
    if frame.canid == first(route.plans).id
        route.next_frame = 1
        route.first_stamp = stamp
    elseif route.next_frame == 1
        return NO_DATA
    end
    if stamp < route.first_stamp || stamp - route.first_stamp > route.window_ns
        route.next_frame = 1
        return STALE
    end
    plan = route.plans[route.next_frame]
    if frame.canid != plan.id
        # Ignore traffic for unrelated identifiers; discard out-of-order
        # fragments belonging to this catalog.
        if any(p -> p.id == frame.canid, route.plans)
            route.next_frame = 1
        end
        return NO_DATA
    end
```

A frame with the first expected identifier always starts a new set. A later frame is ignored until a first frame is present. If the elapsed time since the beginning exceeds the configured window (5 ms by default), the partial set is discarded. Frames from unrelated identifiers are ignored. Out-of-order fragments belonging to the same catalog reset the assembly state.

#next()
== Publish the assembled receive snapshot

The first stage identifies the expected frame and validates its order and local time. The second stage extracts the numeric fields from the frame payload. The information accumulated from one completed set is sufficient to create one shared-memory record, so a model cannot read a position from one completed set and angular velocity from a different partially assembled set.

The rest of the function decodes the fields and publishes only a complete set.

#source("../IO/CAN/SRTCANGateway.jl/src/LiveGateway.jl")
```julia
    bits = CU.data_to_int(frame.data)
    for (slot, signal) in plan.fields
        value = CU.extract_signal(bits, signal) * signal.scaling + signal.offset
        route.sample[slot] = clamp(value, route.low, route.high)
    end
    # Scratch changes become visible only after the final expected frame.
    route.next_frame += 1
    route.next_frame <= length(route.plans) && return NO_DATA
    route.next_frame = 1
    route.sequence == 0 && (route.epoch = route.first_stamp)
    route.sequence += 1
    # The existing protocol carries no sender timestamp or sequence. Use
    # local acquisition time and the receiver's own monotonically increasing
    # sample number; model ticks never compare a remote step number.
    publish!(route.writer, route.sample, route.sequence, (route.first_stamp-route.epoch)/1e9;
             timestamp_ns=route.first_stamp)
end
```

The decoded values are placed at the planned signal slots. A command receiver applies its configured command bounds, independently of what the transmitter applied. After the last required frame, the receiver allocates a new local sequence and publishes the record. Its timestamp is the acquisition time of the first observed frame in that set. The simulation-time field is relative to the receiver's first complete set.

If the required second frame never arrives, the gateway never publishes that state set. The previous complete snapshot remains in memory with its original timestamp, and eventually the controller rejects it as stale. A lost frame therefore cannot directly refresh that record with a recent timestamp.

For example, suppose the gateway observes the first state frame at local time 100 ms and the second at 103 ms. Both arrive within the default 5 ms window, so the second observation completes the set and the timestamp recorded for the publication is 100 ms. If the second arrives at 106 ms instead, the set is discarded and the previous complete sample retains its old timestamp. A later first frame can start another set.

The existing payload has no sender sequence or acquisition time, so the receive window and frame order establish local observation behavior rather than the exact remote model tick that produced the set. For example, queueing delay before the gateway reads the socket is not represented in its locally assigned acquisition timestamp. A stronger end-to-end freshness guarantee would require a compatible sender sequence or timestamp protocol and additional validation. Preserve the current protocol contract and measure transport behavior before treating the age checks as a physical safety guarantee.

#next()
== Schedule the gateway independently of the model
A live gateway has a transmit route and a receive route, and optionally different devices for the two directions. It calls the transport-independent scheduler from @periodic-scheduler. Its callback performs I/O and signal exchange. Its release interval is the receive polling interval, while a separate deadline determines when to transmit.

#source("../IO/CAN/SRTCANGateway.jl/src/LiveGateway.jl")
```julia
function run_gateway!(tx::TransmitRoute, rx::ReceiveRoute, tx_device, rx_device=tx_device;
                      stop=()->false, period_ns=UInt64(10_000_000),
                      poll_ns=UInt64(1_000_000), max_frames=64)
    period_ns > 0 && poll_ns > 0 && max_frames > 0 || throw(ArgumentError("gateway timing"))
    next_tx = Ref{UInt64}(monotonic_ns())
    try
        configure_rx!(rx_device, rx)
        run_periodic!(() -> stop() || bus_status(tx.reader.bus) != SNAPSHOT_OK,
                      UInt64(poll_ns)) do _, now
            # Bound the per-release work. A flood cannot starve transmission.
            for _ in 1:max_frames
                frame = read_frame!(rx_device)
                isnothing(frame) && break
                receive!(rx, frame; stamp=monotonic_ns())
            end
            if now >= next_tx[]
                transmit!(tx, tx_device)
                next_tx[] += ((now-next_tx[]) ÷ period_ns + 1) * period_ns
            end
        end
    finally
        tx.command && zero!(tx, tx_device)
    end
end
```

The function validates timing arguments and stores a next-transmit deadline. The scheduler checks the local bus status and caller's stop predicate. Each callback attempts to read at most 64 available frames by default. If no frame is ready, the receive loop ends immediately. The bound prevents a continuously active bus from indefinitely delaying the transmit check. After receive processing, the gateway checks whether its TX release is due.

The two default periods are 1 ms for RX polling and 10 ms for TX. The expression that updates `next_tx` advances the deadline by enough whole transmit periods to get ahead of the current release time. As with model scheduling, a delayed callback skips releases instead of issuing a burst of old messages. The route's snapshot reader chooses the most recent available output.

These are nominal periods. The time taken to decode, publish, encode and send a frame affects how late the next release occurs. A separate gateway process prevents its device work from becoming part of the model callback. The shared-memory guards still permit short contention while both participants copy records.

The `finally` clause attempts zero only on a command TX route, regardless of whether the loop ended normally or with an exception. The application closes its device after that cleanup. The receiving plant remains responsible for detecting an unavailable or stale command if the zero frame cannot be delivered.

#next()
= Trace the complete independent closed loop <drone-loop>
With the model adapters and the transmit and receive routes understood, consider a single change in the drone state. The host PC is running the simulated plant, and the Raspberry Pi is running the controller.

#table(columns: (0.5fr, 1.3fr, 3.9fr), stroke: .4pt + sea, inset: 7pt,
 [*No.*], [*Process*], [*Operation*],
 [1], [Plant], [Read the latest command from `controller_command_rx` and advance the integrator by 10 ms. Publish the six values in `plant_state`.],
 [2], [PC gateway], [Read a new plant-state snapshot. Encode the two state messages and transmit them on CAN.],
 [3], [RPi gateway], [Receive the required messages, decode six slots and publish a complete `plant_state_rx`.],
 [4], [Controller], [Read the received state when its scheduled release occurs. Compute two thrust commands using the configured reference. Publish `controller_command`.],
 [5], [RPi gateway], [Read the new command, apply command limits, encode and transmit one thrust message.],
 [6], [PC gateway], [Decode the thrust message, apply limits and publish `controller_command_rx` with a local acquisition timestamp.],
 [7], [Plant], [At its next release, read the latest received input and advance its model. The cycle continues.] )

The sequence describes causality, not a globally scheduled seven-operation transaction. Each process has its own schedule. The plant may execute another tick while a state frame is in transit. The controller may use a still-valid earlier state if a new one has not arrived. The gateways may transmit only the latest unconsumed publication and skip older records if they were not scheduled in between.

The gateway loop polls at a nominal 1 ms interval and attempts TX at 10 ms intervals. It bounds how many frames it processes per poll, so continuous receive traffic cannot indefinitely starve the transmit check. The model step period and TX period both default to 10 ms. Loggers drain history continuously and monitors poll local snapshots. No model execution waits for a disk write or network client.

#figure(table(columns: (1.4fr, 1.4fr, 1.4fr, 1.4fr), stroke: .4pt + sea, inset: 7pt,
 [Model publication], [TX release], [Complete RX set], [Next model release],
 [State stored locally], [Frame encoding and send], [Received state stored], [State used by controller]),
 caption: [Each arrow through this path can introduce a wait determined by local scheduling and communication.])

A received group's publication sequence is local and increases whenever a complete frame set is accepted. Its age comes from local acquisition. The remote model's integration step label does not cross CAN in the current design. The runtime checks freshness and validity using local acquisition time.

The groups defined in @drone-contract are the addresses for this exchange. The state and command values along this journey also undergo quantization, clipping to representable fields and command bounds. A logger on both hosts helps reveal such differences. Correlating them precisely in time across hosts requires an appropriate clock-synchronization or timestamping strategy in the application and protocol.

#next()
= Attach independent observation services
A reader can attach to an active session without changing the model or gateway's ownership. The two observation services use the same attachment mechanism, then bind one of the local signal groups. Different readers can examine the same stream concurrently because the read cursor belongs to the binding.

In `deploy.jl` the branches for logging and monitoring differ in which service is started after attachment.

#source("../../DroneExample/DroneExperiment.jl/examples/deploy.jl")
```julia
        elseif service == "logger"
            length(args) == 6 || error("usage: logger ROLE PATH SESSION GROUP FILE.csv")
            basename(args[6]) == args[6] && endswith(args[6],".csv") || error("expected a CSV basename")
            logdir = normpath(joinpath(@__DIR__,"../../logs"))
            mkpath(logdir)
            path = joinpath(logdir,args[6])
            any(ispath,(path,path*".index")) && error("log exists")
            println(SRTLogger.run_logger!(bind_reader(bus,Symbol(args[5])),path))
        elseif service == "monitor"
            length(args) == 6 || error("usage: monitor ROLE PATH SESSION GROUP PORT")
            reader = bind_reader(bus,Symbol(args[5]))
            mon = SRTMonitor.serve(reader;out_port=parse(Int,args[6]),period_ms=10,batch_size=1)
            try
                SRTMonitor.run_monitor!(mon,reader)
            finally
                SRTMonitor.close_monitor!(mon)
            end
```

The logger takes an explicit group name and a new CSV basename. It binds a history reader whose cursor initially precedes any publication. If the ring still contains the beginning of the run it can drain that history; if the ring has wrapped it starts with the earliest retained sequence and reports the overwritten records. The test and deployment code retain a separate index containing session, sequence, step, time, validity and the number of dropped records. A CSV data row is written only for a valid sample.

The monitor takes a group name and TCP port, binds a latest-value reader, and starts a V2 telemetry server on loopback by default. The current drone deployment CLI is read-only. The monitor polls at 10 ms, sends newly observed valid snapshots to connected clients and does not advance model or gateway state. A subscriber can connect or disconnect without acquiring writer ownership.

For the device-free exercise, the session and plant model are sufficient to attach observers. A logger may be launched in a new terminal using the same BUS and SESSION variables and a filename that does not already exist.

#source("Shell · optional offline logger process")
```bash
julia --project=../../DroneExample/DroneExperiment.jl \
    ../../DroneExample/DroneExperiment.jl/examples/deploy.jl \
    logger plant "$BUS" "$SESSION" guide-trial.csv
```

The corresponding monitor command is `monitor plant "$BUS" "$SESSION" plant_state 9101` with the same Julia project and entrypoint. It requires a free local port. The logger produces its files inside the example repository's logs directory. Stop these optional processes before terminating the session owner. If you run the logger again, choose a new filename so the previous evidence is preserved.

For finite runs, observation is handled differently. The application builds a combined trace with controller time, the input state and the resulting command. It can defer writing that trace to CSV until the simulation ends. Live model and gateway output sequences need not match, so independent history files preserve their own metadata rather than claiming every pair represents a synchronized step.

#next()
== Compare historical logging and latest-value telemetry

The history service does not need to know which numerical model produced the samples. Its input is a reader bound to one group. The shared record includes enough metadata to track what happened even if some values were never recorded on disk.

#source("../IO/File/SRTLogger.jl/src/SRTLogger.jl")
```julia
            while (last_sequence === nothing || reader.cursor < last_sequence) &&
                  monotonic_ns()-start < timeout*1e9
                result = read_history!(sample,reader)
                if result.status in (NO_DATA,UNCHANGED,BUSY)
                    # Drain everything already available before honoring stop.
                    stop() && break
                    sleep(0.001)
                    continue
                end
                result.status in (SNAPSHOT_OK,INVALID) || break
                m = result.metadata
                dropped += result.dropped
                valid = result.status == SNAPSHOT_OK
                # Index invalid records too so the numeric CSV can omit their values.
                println(index,join((m.session_id,m.sequence,m.step,m.simulation_time,valid,result.dropped),","))
                if valid
                    writerow(logger,sample.values)
                    rows += 1
                else
                    invalid += 1
                end
            end
```

The logger's polling loop yields with a small sleep when no history record is ready or the data is busy. An invalid record advances the history cursor and appears in the index, but does not produce a numeric CSV row. The `dropped` counter is accumulated from the history read's loss estimate. If the ring wraps several times while disk work is delayed, the index contains the resulting sequence gap. These decisions are made in the logger process.

A live observer expecting a continuous history should inspect both the CSV and its `.index` companion. The CSV contains the signal columns, while the index retains the sample's session, step, time, validity and drop count. An apparent row number in the CSV is therefore not necessarily a model step. Invalid and overwritten publications are accounted for in the index, which helps distinguish a recording gap from a change in the numerical trajectory.

In contrast, the monitor's latest-value reader intentionally skips intermediate publications if it polls more slowly than the producer. Its purpose is communicating current values to another application such as a desktop plot or dashboard. A new client connection receives its own TCP session metadata describing the stream schema. The bus session identifies the local shared region, while the monitor session identifies a client's current network connection.

If a monitor disconnects, the underlying producer continues to publish. A process that attaches a new monitor to the same shared region obtains its own cursor, and it can subscribe to current values. The logger's cursor remains independent of that monitor. This is the same multiple-reader property used by the controller and worker readiness probe in the cart.

With the current deployment command, the monitor exposes an output port and reads telemetry only. SystemSimulator also offers request/acknowledgement signal groups and SRTMonitor can forward requests through a command client. Exposing writable remote parameters would require defining those additional groups, binding the model's remote-control port and selecting that configuration in the application.

#next()
= Verify independent service interaction without devices
The drone test suite includes a device-free integration case. It creates one shared-memory session for each role on the same host, attaches model and gateway handles to each, and uses in-memory channels as a substitute for the CAN wire. The numerical models and live gateway routes are the same implementations described in the previous chapters.

#source("../../DroneExample/DroneExperiment.jl/test/runtests.jl")
```julia
struct TestWire
    incoming::Channel{Any}
    outgoing::Channel{Any}
end
SRTCANGateway.send_frame!(device::TestWire,frame) = put!(device.outgoing,frame)
SRTCANGateway.read_frame!(device::TestWire) = isready(device.incoming) ? take!(device.incoming) : nothing
```

The small test type has an incoming channel and an outgoing channel. One endpoint's outgoing channel is the other's incoming channel. Its methods implement the same device operations the gateway calls during its execution loop: `send_frame!` puts an encoded frame into the outgoing channel, and `read_frame!` returns an available incoming frame without requiring a SocketCAN interface.

The test constructs separate model and gateway bindings to both regions, warms the model ticks, and then starts four independent Julia tasks. This excerpt shows the key scheduling and result assertion.

#source("../../DroneExample/DroneExperiment.jl/test/runtests.jl")
```julia
        push!(tasks,@async SRTCANGateway.run_gateway!(plant_tx,plant_rx,plant_wire;stop=()->stop[]))
        push!(tasks,@async SRTCANGateway.run_gateway!(controller_tx,controller_rx,controller_wire;stop=()->stop[]))
        push!(tasks,@async SystemSimulator.run!(plant;stop=()->stop[]))
        push!(tasks,@async SystemSimulator.run!(controller;stop=()->stop[]))
        for session in (plant_bus,controller_bus)
            push!(tasks,@async run_telemetry!(session;stop=()->stop[]))
        end
        reader = bind_reader(plant_bus.telemetry,:controller_command_rx)
        sample = SignalBuffer(reader)
        @test timedwait(10.;pollint=0.01) do
            status = read_snapshot!(sample,reader).status
            status in (SNAPSHOT_OK,UNCHANGED) && any(>(0),sample.values)
        end == :ok
```

The result reader belongs to the plant session. It reads the gateway-owned received-command group and waits until it receives an acceptable sample with positive thrust. That observation is evidence of a complete path: plant state publication, state encoding and frame delivery, remote state decoding, controller calculation, thrust encoding, reverse delivery, and publication into the plant's command group.

The test uses separate shared-memory attachments and independent tasks within one operating-system process. It complements the device-free deployment exercise, which launches an actual session and model in separate processes. It still does not establish loaded SocketCAN timing, physical bus arbitration or behavior of a Raspberry Pi under real scheduling load.

#next()
== Interpret the independent regression test

The integration case complements the explicit schema, ring-buffer and failure tests earlier in the guide. Its positive command observation requires several components to make progress across two mapped regions. Here is how to interpret the combined checks.

#table(columns: (1.6fr, 3.2fr), stroke: .4pt + sea, inset: 6pt,
 [*Test set*], [*Property exercised*],
 [Drone trajectory], [Commands match the state the controller consumed. Release numbers increase in each mode],
 [Offline CAN], [In-memory encode/decode produces finite values and the expected sample count],
 [Independent model and gateway services], [Separate runtime and route tasks communicate through two session mappings and a simulated wire],
 [Application paired history], [Offline telemetry records time, state and command together])

#source("Shell · run the drone's complete offline regression tests")
```bash
julia --threads=4 --project=../../DroneExample/DroneExperiment.jl \
    ../../DroneExample/DroneExperiment.jl/test/runtests.jl
```

Expect the trajectory, offline CAN, independent model and gateway services, and application paired history test sets to pass. They cover both controller input coherence and the asynchronous device-free route. For a failure, start with the first assertion that fails instead of assuming a model or gateway is at fault. Check registry and session compatibility, group owners, successful model activation, frame order, receive window and freshness. These tests are designed to remain independent of a configured CAN interface.

The independent test case also has explicit cleanup: it asks the model, gateway and relay tasks to stop, waits for their completion, closes all the attaching handles and closes the two creator sessions. This exercises the lifetime of model and gateway bindings under one test supervisor. The device-free terminal exercise shows the corresponding operating-system process boundary. Compare the two when diagnosing a fault: a task can share a Julia object with another task in the same process, whereas the independent deployment processes exchange their signal samples only through the mapped records.

To establish actual transport performance, an additional authorized test would use prepared virtual interfaces or a reviewed physical setup, measure end-to-end latency and check that missing frames, stale inputs, shutdown and reconnection produce the intended behavior. The offline tests are useful preparation for that work.

#next()
= Plan a two-host configuration and shutdown
The entrypoint accepts the service and role, followed by path and session for any attaching process. The gateway additionally accepts a transmit interface and an optional receive interface. With one interface specified, it uses the same device for both directions. This is typical for a two-host physical CAN arrangement. Two virtual interfaces can represent independent state and command routes during a separately authorized virtual test.

The table is a deployment reference. The guide's executable exercise remains device-free. Do not run these gateway commands merely because the offline tests pass.

#table(columns: (1.2fr, 1.9fr, 2fr), stroke: .4pt + sea, inset: 7pt,
 [*Process*], [*Prepared virtual setup*], [*Prepared physical setup*],
 [Plant gateway], [`gateway plant PATH SESSION vcan2 vcan0`], [`gateway plant PATH SESSION can0 --physical`],
 [Controller gateway], [`gateway controller PATH SESSION vcan0 vcan2`], [`gateway controller PATH SESSION can0 --physical`],
 [Plant model], [`model plant PATH SESSION`], [Same role and local session arguments],
 [Controller model], [`model controller PATH SESSION`], [Same role and local session arguments])

PATH and SESSION are placeholders for the values printed by that role's local session owner. In a physical arrangement, the CAN devices must already be configured with matching bit rates, compatible transceivers, correct wiring and termination. The first interface is TX and the second, if present, is RX. The gateway checks the specified interfaces and requires an explicit physical option for a non-virtual device. That option does not establish operational permission or physical safety.

For a reviewed, isolated live configuration, the intended order is to create the two sessions, attach the two gateways, start the controller model and then start the simulated plant model. Attaching observers is independent. Starting the plant before a ready controller could allow the simulated drone to evolve with zero thrust for a long time, which can produce an undesirable initial trajectory. This example has no automatic start synchronization across hosts.

#next()
== Shut down each process in order

The lifecycle of a session must be longer than that of its attaching participants. The session owner maintains the shared-memory region while any model, gateway or reader still depends on it. When shutting down a closed loop, communicate the stop from the controller side while the plant can still receive the result.

The inverse order is important at shutdown. Stop the controller model first; then allow the controller gateway to attempt zero thrust and stop it before retiring the plant. Stop the plant model and gateway, then observers and finally the session owners. The Ctrl-C path enables Julia cleanup on interruption. The runtime's shutdown publishes an invalid zero result, and command TX attempts a zero frame while its device is still open. If the link is unavailable, the frame may not reach the receiver.

When a session owner closes normally, the implementation invalidates the entire region and removes its path.

#source("src/Communication/SharedMemoryBus.jl")
```julia
function close!(b::SharedMemoryBus)
    Threads.atomic_xchg!(b.closed,true) && return
    if b.creator
        set_ready(first(b.streams).words,0)
        rm(b.path;force=true)
    end
    nothing
end
```

Closing an attached process marks only its own handle closed. The writer claim is not released for a replacement process to acquire. If the model or gateway faults or dies, create a new session after stopping the relevant participants. A robust mutex detects a process that dies while holding it. Death outside the mutex may leave a valid-looking old record or mapping behind, so freshness and process supervision remain necessary. An independent launcher that automatically restarts all participants must handle these session boundaries explicitly.

#next()
= Understand the HIL boundary
A virtual CAN interface is a Linux software device. It exercises socket transport without a physical bus. For live operation, each host has its own shared-memory region. The model and gateway attach separately. The model loop uses the latest valid input instead of waiting for an identical peer step.
#source("src/Runtime/Periodic.jl")
```julia
        run_periodic!(() -> stop() || runtime.fault || runtime.inhibited[] ||
                           bus_status(runtime.bus) != SNAPSHOT_OK, period_ns; epoch) do step, _
            time = Float64(step) * runtime.dt
            last_step[] = step
            last_time[] = time
            # There is no peer-step barrier in a free-running model.
            status = if remote === nothing
                tick!(runtime, step, time; allow_missing=true)
            else
                remote_tick!(runtime, remote, step, time; allow_missing=true)
            end
            if on_sample !== nothing && status == SNAPSHOT_OK
                on_sample(runtime,step,time)
            end
        end
```

The runtime checks input age and model state. It never calls a CAN, TCP or disk operation. The gateway separately polls received frames and transmits newly published output. On a stale command it sends zero. A lost connection can still prevent delivery. The receiver must implement its own stale-input policy; the simulated plant uses zero actuation, and controllers reject stale state. CAN frame catalogs carry no sender timestamp, so receive age measures local acquisition only.

*Before any virtual transmission*, an authorized operator must inspect both exact interfaces and verify each is an isolated, UP kernel `vcan` device. Names alone prove nothing. The following commands only read interface information.
#source("Shell · optional read-only inspection on a prepared Linux host")
```bash
ip -details link show dev vcan2
ip -details link show dev vcan0
```
If either device is absent, down, physical or ambiguous, stop at offline loopback. This guide does not configure interfaces or launch a device run.

#check[*Physical HIL requires a separate review.* Identify the real and simulated components, independently validate wiring, isolation, scaling, command bounds, watchdogs, emergency stop and loss-of-power behavior. Obtain explicit approval immediately before any physical transmission or actuation. Physical use requires an explicit interface opt-in and separate commissioning.]

#next()
= Rebuild and verify independently <verification>
Start with a paper trace, then implement one contract at a time. Make a regression test fail deliberately on a scratch copy to confirm it detects the error you care about.

#table(columns: (1.2fr,2fr,2fr), stroke: .4pt + sea, inset: 6pt,
 [*Layer*],[*Change or fault*],[*Expected evidence*],
 [Schema],[Bind a second writer],[Claim rejected before a tick],
 [Ring],[Write four times at capacity two],[First history read reports two losses],
 [Runtime],[Return a nonfinite command],[Fault latched, invalid zero record],
 [Mapping],[Attach with the wrong session],[Rejected before access],
 [Controller],[Exit before publishing],[Parent aborts and unlinks region],
 [Clock],[Miss a release],[A gap in release indices and an incremented miss counter],
 [Transport],[Lose a required frame],[No fresh received state])

#source("Shell · core tests, then the complete sibling regression suite")
```bash
julia deps/build.jl
julia --threads=4 --project=. test/runtests.jl
julia --project=. benchmark/exchange.jl
../check-phase4.sh
```

The core tests exercise request ordering, native interoperability, lock contention and owner death. The benchmark reports allocations and timing percentiles for each bus within one process. Warm up before measuring. A zero allocation count says nothing about operating system scheduling or a hardware deadline. The full suite needs both examples and localhost sockets.

*Diagnose from the first failure.* A missing guard points to the build step. An incompatible mapping calls for matching registries, capacity and a new session. For a timeout check the child project, the initial state publication, step labels and worker errors in that order. A discrepancy at the first CAN sample often points to field order, units or scaling.

*Recap.* The model defines the equation. The registry fixes meaning and ownership. The bus moves coherent records. The runtime validates inputs and applies changes at a boundary. The controller records the input used for each decision. Changing the transport is straightforward to investigate offline because each contract has a separately observable result. In independent drone deployment, the local shared-memory session defines ownership and the CAN gateway relates it to the remote session. The model process retains the same adapter and execution contract, independent of logging, monitoring and wire format.
