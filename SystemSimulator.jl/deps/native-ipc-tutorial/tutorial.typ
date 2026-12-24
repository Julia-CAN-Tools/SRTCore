#set page(paper: "a4", margin: (x: 19mm, y: 17mm), numbering: "1")
#set text(size: 10.5pt)
#set par(justify: true, leading: 0.62em)
#set heading(numbering: "1.")
#show raw.where(block: true): it => block(
  width: 100%, fill: rgb("#f1f4f7"), inset: 8pt, radius: 3pt,
  text(size: 8.4pt, it),
)
#let source(path) = text(size: 9pt, fill: rgb("#364c60"), raw(path))

#align(center)[
  #text(size: 25pt, weight: "bold")[Native IPC in SystemSimulator] \
  #text(size: 13pt)[Follow one sample from a writer to control and history]
]

A simulated plant publishes a measurement every step. The controller needs the
most recent coherent measurement, while an observer needs measurements in
order. If the observer falls behind, the controller still needs to advance.
SystemSimulator uses two shared-memory paths to give each reader the data it
needs. This tutorial follows a group named `x` with one `Float64` value.

= Prerequisites

You should be able to read a C function and a Julia function call. To run the
example, use little-endian 64-bit Linux with lock-free 64-bit atomics, Julia
with the package environment available, and C11 and C++17 compilers
(`cc` and `c++`). Typst is needed to render this tutorial. The checks are
offline and use local files and child processes. For hardware-in-the-loop
(HIL) work, the physical CAN interface and equipment must be identified and
the physical run explicitly approved before transmission or actuation.
Passing these checks does not authorize HIL.

= Two paths through one Julia API <paths>

*Interprocess communication* (IPC) lets separate processes exchange data.
Here, each process maps a file into its address space. A *shared mapping*
makes those processes see the same underlying bytes, even when the mapping
starts at a different address in each process.

#figure(
  table(columns: (1fr, 1.65fr, 1.15fr), inset: 7pt, align: left,
    table.header([Producer], [Native transport], [Consumer]),
    [Plant writes `x`], [Latest-value lane per reader], [Controller reads `x`],
    [Same publication], [Ordered ring → relay → guarded history], [Observer reads history],
  ),
  caption: [One publish feeds both paths. The relay transfers queued records into a separate mapping.],
) <flow>

`ControlBus.jl` opens one native channel file per signal group and calls the
C library through Julia's `ccall`. The native frame holds a sequence number,
a model step, a monotonic timestamp, simulation time and a validity flag,
followed by the group's doubles. A sequence is assigned by the writer on
each publication. A step comes from the model and can repeat. A monotonic
timestamp measures elapsed time on the running host. Simulation time belongs
to the model and can progress at a different rate.

#pagebreak()
= Open and claim the channel <setup>

A channel's *contract* identifies its format, session, schema, group, payload
width, relay capacity and reader count. A session is one lifetime of the
channel. Julia's creator passes the dimensions and identifiers below.
The C pointer is opaque to Julia, which can pass the pointer back to C without knowing the structure layout. Julia wraps it in a handle and arranges
for its finalizer to call `srt_close`.

#source("../src/Communication/ControlBus.jl")
```julia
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
```

`srt_channel_open` validates the dimensions, opens the file exclusively
when creating, and requires a regular file of the expected size. The
creator sizes the file before mapping it. Every participant computes offsets
locally. With `R` readers and relay capacity `C`, there are `3R` control
slots and `C + 2` relay slots. A stride is the number of bytes from one
slot to the next. The following excerpt uses the checked dimensions and an
open descriptor to establish the shared layout.

#source("srt_ipc.c · srt_channel_open")
```c
    header *h = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (h == MAP_FAILED) {
        goto fail;
    }

    /* These addresses stay valid after closing the file descriptor. */
    c->h = h;
    c->bytes = bytes;
    c->creator = create;
    c->width = width;
    c->readers = readers;
    c->stride = stride;
    c->slots = capacity + 2;
    c->lanes = (lane *)(h + 1);
    c->frames = (char *)(c->lanes + readers);
    c->ring = c->frames + 3 * readers * stride;
```

The creator initializes the contract and each lane's middle and back slots,
then publishes `active = 1` with a release store. A release orders earlier
writes before publication. An acquiring load that sees the publication
makes those writes visible before the attacher checks the contract. An
attach that arrives too soon or specifies a different contract fails,
and Julia surfaces the null pointer as an error.

#pagebreak()
== Give every endpoint a single owner

A handle keeps local state such as its assigned role, its reader's front
slot and its last successfully returned sequence. Access the handle from
one calling thread. Julia checks that the producer has the right signal
group owner before it calls `srt_bind_writer`. For readers, Julia translates
its one-based reader number to the C lane index by subtracting one.

#source("srt_ipc.c · claim")
```c
static int claim(srt_channel *c, word *flag, int role) {
    if (!srt_active(c)) {
        return SRT_DISCONNECTED;
    }
    /* The exchange arbitrates simultaneous claims by separate handles.
     * A load followed by a store could let two callers claim the same role.
     */
    if (c->role || atomic_exchange(flag, 1)) {
        return SRT_BUSY;
    }
    c->role = role;
    return SRT_OK;
}
```

An *atomic exchange* replaces a value and returns the previous value as one
indivisible operation. Two handles racing to claim a role cannot both
observe a previous flag of zero. There is one writer and one relay per
channel, with one independent claim per reader lane. The claims last for
the session so a new handle cannot inherit a previous endpoint's local
state. The writer may request Linux to populate writable pages while
binding, which can move initial page faults out of publishing. This hint
does not pin memory.

Closing an attachment unmaps its local view. Closing the creator also
sets the shared active flag to zero. Julia's bus owner retires the channels
and removes their paths, while each handle is unmapped when finalized.
An existing mapping can survive unlinking, so retirement is how peers learn
the session is disconnected. The active flag is a snapshot rather than
a barrier that waits for in-flight operations to finish.

= Hand the latest frame to control <latest>

Each reader has three slots. Initially front is 0, middle is 1, and back is 2.
Front belongs to the reader and back belongs to the writer. Middle is the
slot either side can take by returning its own slot in the same exchange.
The writer can complete another update while the reader is still using
its front. Copies use ordinary memory because only the owner touches the
slot bytes.

#source("srt_ipc.c · store_frame")
```c
static void store_frame(char *dst, const srt_meta *m, const double *x, size_t width) {
    memcpy(dst, m, sizeof *m);
    memcpy(dst + sizeof *m, x, width * sizeof(double));
}
```

Before the writer calls this helper, `srt_publish` checks the role,
monotonic step and timestamp values, finite simulation time and available
sequence range. It increments the sequence for an accepted sample and
records the step and timestamp for the next call. An invalidation is a
frame whose validity flag is clear. A nonfinite payload also clears
that flag, so the consumer is told when the values cannot be used.

#pagebreak()
== Publish by exchanging ownership

#source("srt_ipc.c · srt_publish")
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

The writer copies into back first. It then releases that slot into middle
with the dirty bit set, and acquires the previous middle as its next back.
The two low bits encode the slot number, while a separate bit means the
middle contains a publication the reader has yet to take. The following trace shows what the slot indices do when the reader waits
for two publications before exchanging.

#figure(
  table(columns: (2.4fr, 1fr, 1fr, 1fr), inset: 6pt,
    table.header([Event], [Front], [Middle], [Back]),
    [Channel created], [0], [1, clean], [2],
    [Publish sequence 1], [0], [2, dirty], [1],
    [Publish sequence 2], [0], [1, dirty], [2],
    [Reader exchanges], [1], [0, clean], [2],
  ),
  caption: [The reader takes slot 1, containing sequence 2. The writer can reuse slot 2, containing the skipped sequence 1.],
)

Try stopping the example after the first publication. The reader would
take slot 2 instead. In either schedule, the producer never copies into the
slot that the reader holds. Later, the relay can still observe intermediate
frames if each was admitted to the ring.

#pagebreak()
== Accept only a fresh, usable snapshot

#source("srt_ipc.c · srt_read_latest")
```c
int srt_read_latest(srt_channel *c, double *out, srt_meta *m, uint64_t age, uint64_t now) {
    if (!srt_active(c)) {
        return SRT_DISCONNECTED;
    }
    if (c->role != READER) {
        return SRT_INVALID;
    }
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
    /* Check a future timestamp before subtraction to avoid unsigned underflow. */
    if (!m->valid || m->timestamp_ns > now) {
        return SRT_INVALID;
    }
    if (now - m->timestamp_ns > age) {
        return SRT_STALE;
    }
    if (c->cursor == m->sequence) {
        return SRT_UNCHANGED;
    }
    memcpy(out, src + sizeof *m, c->width * sizeof(double));
    c->cursor = m->sequence;
    return SRT_OK;
}
```

The reader's exchange acquires the new bytes and releases the old front
for eventual reuse. Once it owns front, metadata copying is coherent.
The sentinel `UINT64_MAX` requests a fresh clock sample after the exchange.
A caller-supplied `now` in the same clock domain lets an offline test check
exact ages. A future timestamp is rejected before subtracting unsigned
values. The age comparison occurs before the cursor comparison, so a
previously read value can become stale. Only success copies values and
advances the cursor. `srt_has_update` hints that middle is dirty, which
helps command readers avoid treating a consumed command as new. Sensor
reads still need the age check even when middle is clean.

#pagebreak()
= Stage ordered records for the relay <relay>

The *ring* is a fixed array whose indices wrap at the end. The producer
owns `head`, the next write position, and the relay owns `tail`, the oldest
unread position. Equal indices signal an empty queue. If the next head
would reach tail, publishing into the ring would make those states
indistinguishable, so one slot stays unused. Ordinary valid frames also
leave space for one additional invalidation. The reserve is finite.

#source("srt_ipc.c · srt_publish")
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

For capacity two, start with four physical slots and both indices at zero.
Two valid frames occupy slots 0 and 1. The third valid frame would consume
the reserve, so the drop counter increases while the latest lane still
receives the third frame. An invalidation can occupy slot 2. With tail
still at zero the next enqueue then encounters a full ring.

The producer's tail load observes slots the relay has released for reuse,
and the head release publishes the bytes of an admitted record.
`srt_peek` acquires head while testing for emptiness, copies metadata and
values, and leaves tail unchanged. `srt_consume` releases tail after the
relay delivers that frame. The caller coordinates retirement, since consume
checks the relay role and ring emptiness but does not check `active`.

#source("../src/Communication/ControlBus.jl · drain_lane!")
```julia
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
```

History receives the original step, timestamp, simulation time and validity.
If history is busy, the return before `srt_consume` leaves the frame queued.
The next pass retries it ahead of later records. @paths shows why that
backlog can affect history while the controller can still take the latest
snapshot.

#pagebreak()
= Guard the observer history <history>

History is a separate mapped file managed by `SharedMemoryBus.jl`.
Each stream reserves eight `UInt64` words for a native mutex, a lock that
grants one thread exclusive access to the stream's records. `init_guard`
sets `PTHREAD_PROCESS_SHARED` because peers in different processes share
the lock, and `PTHREAD_MUTEX_ROBUST` so a peer can detect a dead owner.
The creator initializes each lock before calling `set_ready` to publish
session readiness. Julia also uses `set_ready` to publish a committed
record sequence, and `ready` to acquire-load readiness or a sequence hint.
A sequence hint never substitutes for locking while accessing records.

#source("guard.c · take_guard")
```c
int take_guard(pthread_mutex_t *mutex, _Atomic uint64_t *flag) {
    /* One initial attempt plus at most 128 retries. This bounds the number
     * of lock attempts, without sleeping or promising a wall-clock deadline.
     */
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

    /* The session may have retired before we acquired this stream lock. */
    if (ready(flag) != 1) {
        pthread_mutex_unlock(mutex);
        return 2;
    }
    return 0;
}
```

A return of `0` grants access to the caller until `drop_guard` unlocks.
Persistent contention returns `1` after at most 129 attempts. Julia maps
that to `BUSY`, which is how the relay learns to retain tail. A lock error
clears the session-wide flag and returns `2`, which Julia maps to
`DISCONNECTED`. With `EOWNERDEAD`, the current thread acquired an
inconsistent mutex. The code unlocks it without declaring it consistent,
because the dead owner might have stopped in the middle of writing.
A lock acquired after retirement is also released before returning `2`.
This separates ordinary scheduling contention from a session whose
record integrity can no longer be trusted.

#pagebreak()
= Verify the worked example

From the `SystemSimulator.jl` package directory, build the shared library
and run the offline tests.

```bash
julia --project=. deps/build.jl
julia --threads=auto --project=. test/runtests.jl
```

The build combines `guard.c` and `srt_ipc.c` into `deps/libguard.so`,
which is the path used by Julia. The tests cover both paths with real
mappings. First, predict which records survive when a producer writes
three valid values with relay capacity two and no active relay. Then
follow the actual assertions below.

#source("../test/Communication/control.jl · control isolation and telemetry overflow")
```julia
    @test read_snapshot!(y,r).status == NO_DATA
    for k in 1:3
        x[1] = k
        @test publish!(w,x,k,k/10;timestamp_ns=k) == SNAPSHOT_OK
    end
    @test read_snapshot!(y,history).status == NO_DATA
    @test read_snapshot!(y,r;now=3).status == SNAPSHOT_OK && y[1] == 3
    @test read_snapshot!(y,r;now=4).status == UNCHANGED
    @test read_snapshot!(y,r;now=14).status == STALE
    @test telemetry_drops(bus) == (1,0,0)
```

The first read has no data. After the three publishes, history is still
empty while the control lane returns value 3. At time 4 the same sample is
unchanged. At time 14 its age is 11, greater than the configured limit of
10, so it is stale. Exactly one relay frame has been dropped at this point.
Later assertions in the same test verify that a validity-clear frame uses
the reserved position and that history receives the first two records in
order followed by the invalidation.

The test named `busy observer cannot block control` holds a history guard
while the relay tries to deliver, then checks that control reaches the
second sample and history catches up in order after the guard is released.
`owner death poisons the entire session` exits a child while it holds a
guard and checks for disconnection. `Julia and C++ endpoints` checks that
a C++ peer attaches, reads 21, and publishes 42 back to Julia.

= Recap

The mapping contract lets peers agree on which bytes to access. Slot
ownership allows the controller to obtain coherent latest values, with
freshness checked separately from arrival. The ordered ring lets the
relay retry history delivery after contention, and the robust guard
lets observers distinguish a busy stream from one whose session has
become unusable.
