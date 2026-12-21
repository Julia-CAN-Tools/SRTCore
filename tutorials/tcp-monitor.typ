#set document(title: "Understanding TCP in SRTCore", author: "SRTCore tutorial")
#set page(paper: "a4", margin: (x: 22mm, y: 20mm), numbering: "1")
#set text(font: "DejaVu Sans", size: 10.5pt)
#set par(justify: true, leading: 0.7em)
#set heading(numbering: "1.1")
#show raw.where(block: true): it => block(breakable: false, it)
#show table: it => block(breakable: false, it)
#show raw: set text(font: "DejaVu Sans Mono", size: 8pt)
#show link: set text(fill: rgb("1b5e8c"))

#align(center)[
  #text(size: 22pt, weight: "bold")[Understanding TCP in SRTCore]
  #v(5mm)
  #text(size: 12pt)[A networking-first guide to the simulator monitor and UI client]
]

#v(8mm)

This tutorial is for readers who know basic programming but have not studied
computer networking. It explains the ideas behind TCP before connecting them to
the implementation in `SystemSimulator.jl` and `SRTBonito.jl`. By the end, you
should be able to trace a signal from a simulator control step to the UI, trace a
parameter update in the opposite direction, and understand the binary bytes sent
over each connection.

Both examples use SRT2, the only supported monitor protocol. The first
traces a gain update. The second follows an ordered reset command and
a stream of 20-sample batches.

The examples use only the local computer. They do not require CAN hardware or a
physical controller.

#outline(title: [Contents], depth: 2)

= The problem TCP solves

Programs frequently need to exchange information while running. The two programs
may be on different computers, or—as in the simplest SRTCore setup—on the same
computer. Either way, each program needs a standard way to identify the other
program and move bytes between them.

TCP, the *Transmission Control Protocol*, provides a reliable, ordered stream of
bytes between two endpoints. Three properties matter here:

- *Reliable:* TCP retries lost network packets and reports a broken connection
  rather than silently accepting missing bytes.
- *Ordered:* if a sender writes byte A before byte B, the receiver observes A
  before B.
- *Stream-oriented:* TCP carries a continuous sequence of bytes. It does not
  preserve application-level message boundaries.

The last point is easy to miss. If one program writes 40 bytes, the other program
might receive them as 16 bytes followed by 24 bytes. TCP promises the same bytes
in the same order, not that one `write` corresponds to one `read`. SRTCore must
therefore know how many bytes make a complete application-level frame and keep
reading until all of them arrive.

== Addresses, ports, servers, and clients

An *IP address* identifies a network interface on a computer. The special IPv4
address `127.0.0.1`, commonly called `localhost` or the *loopback address*, always
refers to the current computer. Traffic sent there never needs to enter the
physical network.

A *port* identifies a particular network service on that computer. It is an
integer from 0 to 65535. An IP address is therefore like a building address, and
a port is like a room number. SRTCore commonly uses adjacent ports such as 9100
and 9101 for two different data flows.

The *server* creates a listening socket at an address and port. A listening
socket waits for connection requests; it does not itself carry the application
data. When the server accepts a request, the operating system creates a new
connected socket for communication with that client. The *client* initiates the
connection by naming the server's host and port.

#figure(
  table(
    columns: (1fr, 0.9fr, 1.3fr),
    align: (left, center, left),
    inset: 7pt,
    stroke: 0.6pt,
    [*SRTBonito client*], [*TCP connection*], [*SystemSimulator server*],
    [receives signal frames], [`stream_port` →], [sends snapshots],
    [sends parameter frames], [`param_port` →], [receives updates],
  ),
  caption: [SRTCore uses two TCP connections, each with one primary data direction.]
)

SRTCore is the server because the simulator owns the data and runs independently
of any UI. SRTBonito is the client because it attaches to an already-running
simulator. The two-port design separates continuous output traffic from
occasional parameter updates. A slow plot reader therefore does not mix its
bytes with parameter commands.

== Binding addresses safely

The server's configured `host` controls which local interfaces accept
connections. `127.0.0.1` accepts clients only on the same computer and is the
safest default for learning. `0.0.0.0` means “all local IPv4 interfaces,” which
can expose the service to other computers allowed by the host firewall.

The monitor protocol has no authentication or encryption. Do not expose it to
an untrusted network. Parameter updates can change a running control system, so
network reachability is part of the system's safety boundary.

= The SRTCore architecture

There are two cooperating packages:

- `SystemSimulator.jl` owns `TcpMonitor`, listens on the configured ports,
  publishes runtime snapshots, and applies incoming parameters.
- `SRTBonito.jl` owns `TcpClient`, connects to both ports, stores received signal
  history, and sends parameter values from the UI.

The TCP monitor is optional. The configuration type documents both ports in
`SystemSimulator.jl/src/Runtime/Configuration.jl`:

```julia
struct MonitorConfig
    host::String
    in_port::Int64
    out_port::Int64
    publish_period_ms::Int64
    batch_size::Int
    queue_capacity::Int
    command_capacity::Int
    metadata::Dict{String,NamedTuple}

    function MonitorConfig(host::AbstractString, in_port::Integer, out_port::Integer;
                           publish_period_ms::Integer=0,
                           batch_size::Int=1, queue_capacity::Int=max(256,batch_size),
                           command_capacity::Int=32, metadata=Dict{String,NamedTuple}())
        1 <= batch_size <= queue_capacity <= 65536 || throw(ArgumentError("invalid queue size"))
        1 <= command_capacity <= 1024 || throw(ArgumentError("invalid command capacity"))
        publish_period_ms >= 0 || throw(ArgumentError("publish_period_ms must be >= 0"))
        in_port >= 0 || throw(ArgumentError("in_port must be >= 0"))
        out_port >= 0 || throw(ArgumentError("out_port must be >= 0"))
        in_port > 0 || out_port > 0 || throw(ArgumentError("At least one port must be > 0"))
        return new(String(host), Int(in_port), Int(out_port), Int(publish_period_ms),
                   batch_size, queue_capacity, command_capacity, metadata)
    end
end
```

`in_port` is named from the simulator's perspective: data comes *into* the
simulator there. `out_port` carries data *out of* the simulator. A value of zero
disables that side. The validation rejects negative ports and also rejects a
monitor with both directions disabled.

The runnable example configures the monitor as part of `SystemConfig`. This
excerpt is from `SystemSimulator.jl/examples/tcp_monitor.jl`:

```julia
cfg = SS.SystemConfig(
    100,   # 100 ms control period
    [SS.IOConfig(:virtual, VirtualIO(), 16, SS.IO_MODE_READONLY)],
    joinpath(@__DIR__, "tcp_log.csv"),
    SS.MonitorConfig("0.0.0.0", 9000, 9001; batch_size=2),   # param_port, stream_port
)
```

With one control step every 100 ms, the model produces ten samples per
second. The example groups pairs of samples into one *batch*, a message
containing consecutive rows. A connected viewer should therefore expect
roughly five complete batches per second. A batch size of one instead
selects the most recent available sample for each write.

For a local-only experiment, change `"0.0.0.0"` to `"127.0.0.1"`. The UI client
can then connect to `localhost` using ports 9001 and 9000.

= From configuration to listening sockets

The `TcpMonitor` constructor turns the configuration into listening sockets.
This simplified excerpt from `SRTCore/IO/TCP/SRTMonitorServer.jl` omits schema
checks and shows the two port decisions separately. If the second listen fails,
the constructor closes the first listener before propagating the error.

```julia
h = String(host)
in_srv = in_port > 0 ?
    Sockets.listen(Sockets.getaddrinfo(h), UInt16(in_port)) : nothing
out_srv = out_port > 0 ?
    Sockets.listen(Sockets.getaddrinfo(h), UInt16(out_port)) : nothing
```

`Sockets.getaddrinfo(h)` resolves a host string to an address understood by the
operating system. `Sockets.listen(address, port)` asks the OS to reserve the port
and queue incoming connection attempts. Converting to `UInt16` matches the
16-bit range used for TCP port numbers. A disabled port produces `nothing`
instead of a server socket.

The accept loop in the same file waits for a connection. This excerpt ends
before registration of the pending socket and transmission of the handshake.

```julia
new_sock = try
    Sockets.accept(server)
catch
    mon.closed[] && return nothing
    sleep(0.01)
    continue
end
```

`accept` normally blocks: the task pauses without repeatedly consuming CPU until
a client connects. After connection, `new_sock` is the data-carrying socket. The
server immediately sends a header so the client learns the frame layout. If the
handshake fails, that client socket is closed and the server returns to accepting
connections.

== Why `TcpMonitor` has both server and client sockets

The names in `TcpMonitor` can initially look as though the monitor acts as both a
TCP server and a TCP client. It does not. The fields represent two different
*kinds of socket* needed by a TCP server:

#table(
  columns: (1fr, 1.1fr, 1.9fr),
  inset: 6pt,
  stroke: 0.6pt,
  [*Fields*], [*Socket role*], [*What they do*],
  [`in_server`, `out_server`], [Listening sockets],
  [Reserve a port and wait for connection requests. They do not carry parameter or signal frames.],
  [`in_client`, `out_client`], [Connected sockets],
  [Carry bytes between `TcpMonitor` and the currently connected remote client.],
)

The lifecycle is:

#table(
  columns: (auto, 1.1fr, 1.7fr),
  inset: 5pt,
  stroke: 0.6pt,
  [*Step*], [*Operation*], [*Result*],
  [`1`], [`Sockets.listen(...)`], [Create the persistent listening socket.],
  [`2`], [`Sockets.accept(server)`], [Wait for a remote client to connect.],
  [`3`], [`new_sock`], [Use the returned connected socket to exchange data.],
)

Calling `accept` does not transform or consume the listening socket. It returns
a new connected socket. The original listening socket stays open so the server
can accept a replacement connection later. This is why both objects must be
stored at the same time.

The word `client` in a field such as `out_client` means “the connected socket for
the remote client.” It does *not* mean that `TcpMonitor` initiated the connection.
`TcpMonitor` remains the TCP server; SRTBonito remains the program that calls
`connect` and is therefore the TCP client.

SRTCore needs one listening and one connected socket for each direction:

#table(
  columns: (1fr, 1fr, 1.5fr),
  inset: 6pt,
  stroke: 0.6pt,
  [*Listening field*], [*Connected field*], [*Application purpose*],
  [`in_server`], [`in_client`], [Receive parameter frames from SRTBonito.],
  [`out_server`], [`out_client`], [Send simulator snapshot frames to SRTBonito.],
)

For example, the accept loop starts with `out_server`, calls
`Sockets.accept(out_server)`, and stores the result in `out_client`. The monitor
writer sends frames through `out_client`; it never writes application data to
`out_server`.

The omitted installation code is protected by a `ReentrantLock`. Only one client
per side is active. When another client connects, the monitor replaces and
closes the old socket. The lock prevents the accept, reader/writer, and shutdown
tasks from changing the same socket reference simultaneously.

Keeping the listening socket alive is also what makes reconnection possible. If
the UI exits, only its connected socket is lost. The simulator can close that
socket, continue listening, and accept a new SRTBonito connection without
restarting the simulation. When the monitor itself shuts down, it closes both
the connected sockets and the listening sockets.

= The application protocol on top of TCP

A handshake is the first message on a connection. The server describes
the layout of the data before sending any samples or reading any commands.
The layout is called a *schema*. Both sockets describe the same schema but
have separate session IDs. Reconnecting creates a new session.

#table(
  columns: (auto, 1fr, 2fr),
  inset: 5pt,
  [*Bytes*], [*Field*], [*Meaning*],
  [4], [Magic], [ASCII SRT2 identifies the monitor.],
  [1 + 1], [Version and direction], [Version 2, then 1 for control or 2 for telemetry.],
  [8 + 8], [Schema and session IDs], [Identify the layout and connection.],
  [4 + 4], [Counts], [Number of fields and size of the JSON in bytes.],
  [Variable], [UTF-8 JSON], [Signal definitions, sample period, stride and batch capacity.],
)

== Sending the handshake

In `IO/TCP/V2Protocol.jl`, the server writes a 30-byte prefix and the
metadata once. The schema ID is computed from the exact metadata bytes.

```julia
function _write_v2_header(io, direction, session, n, metadata)
    write(io, htol(_V2_MAGIC), 0x02, UInt8(direction), htol(_schema_id(metadata)),
          htol(UInt64(session)), htol(UInt32(n)), htol(UInt32(length(metadata))), metadata)
    flush(io)
end
```

All multi-byte values use little-endian order, which sends the least
significant byte first. The sender uses `htol` to convert from host order.
The receiver reverses this with `ltoh` inside `_le`. A matching fingerprint
can detect accidental changes. It cannot authenticate the sender.

== Reading and validating the handshake

The receiver in the same file checks the expected direction and limits
before reserving space for the JSON. The count must be between 1 and
10,000 and the metadata must fit within 8 MiB.

```julia
function _read_v2_header(io, parameters)
    _le(io,UInt32) == _V2_MAGIC || error("bad v2 magic")
    read(io,UInt8) == 2 || error("unsupported version")
    read(io,UInt8) == (parameters ? 1 : 2) || error("wrong monitor direction")
    schema, session = _le(io,UInt64), _le(io,UInt64)
    session != 0 || error("invalid session")
    n, size = Int(_le(io,UInt32)), Int(_le(io,UInt32))
    1 <= n <= _MAX_SIGNAL_COUNT && 1 <= size <= _MAX_META || error("oversized header")
    raw = read!(io,Vector{UInt8}(undef,size))
    _schema_id(raw) == schema || error("schema mismatch")
    return schema,session,n,raw
end
```

A truncated field causes a read failure. The Bonito client then parses
the JSON and rejects duplicate names or IDs, unsupported commands and
invalid bounds. Each signal has a stable numeric ID derived from its name.
Telemetry follows the advertised order. Control requests identify fields by ID.

For example, one row for `Time`, `Kp` and `setpoint` takes 24 bytes.
The example sends two rows, so the payload has 48 bytes. A separate 24-byte
header identifies the first step, first time, row count and payload length.
The JSON does not repeat in each batch.

= Streaming simulator data to the UI

A snapshot is a set of values from one control step. Imagine that the
simulator has already computed the next step while the TCP writer is
still sending the previous one. Reusing the writer's vector would mix
values from different times. Waiting for it could delay control.

== Choosing when to publish

The following excerpt from `SystemSimulator.jl/src/Runtime/DataFlow.jl`
shows the beginning of publication. A session is one connection with a
particular client. Session zero means there is no connected viewer.

```julia
function publish_monitor_snapshot!(runtime::SystemRuntime)
    mon = runtime.monitor
    mon === nothing && return nothing

    mon.out_server === nothing && return nothing
    session = mon.session[]
    if session == 0
        mon.disconnected[] += 1
        return nothing
    end
    v = mon.v2
    eligible = session != mon.last_session || mon.countdown == 0
    if !eligible
        mon.countdown -= 1
        mon.decimated[] += 1
        isempty(v.averages) && return nothing
    else
        if mon.last_session != session
            fill!(v.sums,0.0)
            v.accumulated = 0
        end
        mon.last_session = session
        mon.countdown = mon.stride - 1
    end
    frame = mon.frames[mon.producer]
```

An input-only monitor has no output listener. A disconnected monitor counts
a skipped step and returns before copying any values. A new connection gets
the next available sample immediately. After that, `countdown` determines
how many control steps to skip. In `Runtime/Runtime.jl`, setup rounds
`publish_period_ms` up to the next whole number of control periods.
For example, a 5 ms request at a 2 ms step produces samples every 6 ms.
The default zero keeps every cycle eligible. For v2 signals with
averaging enabled, the skipped steps still contribute to the next mean.

The function fills the selected vector in handshake order using precomputed
indices. This is the end of that same function.

```julia
    fill!(frame, 0.0)
    copy_by_pairs!(frame, runtime.inputs.values, runtime._monitor_input_pairs)
    copy_by_pairs!(frame, runtime.outputs.values, runtime._monitor_output_pairs)
    copy_by_pairs!(frame, runtime.params.values, runtime._monitor_param_pairs)
    runtime._monitor_time_idx > 0 && (@inbounds frame[runtime._monitor_time_idx] = runtime.timestamp)
    _publish_v2!(mon,v,frame,session,UInt64(runtime.step_count[]),runtime.timestamp,eligible)
    return nothing
end
```

== How the three buffers move

For latest-value output there are three roles. The producer fills one vector, the writer owns
another, and a middle slot holds the latest published vector. The middle
slot has a flag called *fresh* that records whether the writer has claimed
the sample. A single atomic exchange replaces the index and flag together.
Only one task can take the old value from each exchange.

#table(
  columns: (1.6fr, 1fr, 1.3fr, 1fr),
  inset: 5pt,
  [*Event*], [*Producer*], [*Middle*], [*Writer*],
  [Initial state], [1], [2, empty], [3],
  [Publish A], [2], [1, fresh A], [3],
  [Claim A], [2], [3, empty], [1, sending A],
  [Publish B], [3], [2, fresh B], [1, sending A],
  [Publish C], [2], [3, fresh C], [1, sending A],
  [Claim C], [2], [1, empty], [3, sending C],
)

B was overwritten while A was in flight. This is the intended behavior
for a live display. In `IO/TCP/SRTMonitorServer.jl` the low two bits
select a slot from 1 to 3. The next bit, worth 4, marks a fresh sample.

```julia
function _publish_frame!(mon, session)
    mon.frame_sessions[mon.producer] = session
    old = Threads.atomic_xchg!(mon.middle, mon.producer | _FRESH)
    mon.producer = old & _SLOT
    mon.published[] += 1
    if old & _FRESH == 0
        _wake_writer!(mon)
    else
        mon.overwritten[] += 1
    end
    return nothing
end

function _take_frame!(mon)
    mon.middle[] & _FRESH == 0 && return false
    old = Threads.atomic_xchg!(mon.middle, mon.consumer)
    mon.consumer = old & _SLOT
    return true
end
```

The exchange releases earlier writes and acquires the returned slot.
That ordering makes the completed frame visible to its new owner.
Only the writer clears the flag. If a new publication arrives between
the writer's check and exchange, the exchange returns the newer frame.
No retry loop is needed.

Only the transition from empty to fresh schedules a wakeup. The producer
uses a nonblocking notification through Julia's event loop. If the writer
is already busy, the latest sample stays available. Before sending, the
writer checks that the slot still belongs to the current TCP session.
Here is the send path from the same file.

```julia
frame = mon.frames[mon.consumer]
frame .= htol.(frame)
try
    _write_batch(sock,v.steps[mon.consumer],v.times[mon.consumer],1,frame)
    mon.sent[] += 1
catch
    _monitor_disconnect!(mon, :out, sock)
end
```

The writer owns the frame until the next successful exchange, so it can
convert values to little-endian in place. Julia's `write` holds the vector
through the transfer. The next producer to reclaim the slot fills it
from scratch.

Outside the control loop, `monitor_stats(runtime.monitor)` reports
`published`, `sent`, `overwritten`, `disconnected` and `decimated` counts.
The last two distinguish missing viewers from intentional cadence skips.
A successful send counts a local write. The dashboard may still fall behind.

== Why the client has a read loop

In `UI/SRTBonito.jl/src/tcp_client.jl`, each reader receives its own socket
and ordered names. The following excerpt stops before error cleanup.

```julia
function _reader_loop!(client::TcpClient, sock, v::V2Connection)
    names = v.names
    n = length(names)
    frame = Vector{Float64}(undef, n * v.batch)
    try
        while true
            step, time, count = _read_batch!(sock,v,frame)
            @lock client.lock begin
                client.stream_sock === sock || return
                if !isnothing(v.expected) && step > v.expected
                    v.gaps += 1
                end
                v.last_time = time + (count-1)*v.stride*(v.metadata["period_ms"]/1000)
                v.expected = step + UInt64(count*v.stride)
                for row in 0:count-1, (i,name) in enumerate(names)
                    push!(client.history[name], ltoh(frame[row*n+i]))
                end
            end
        end
```

The first step and the number of samples
determine the next expected step. A larger step in a later frame signals a gap.
The inner loop visits every signal in one row before advancing to the next.
A single vector lasts for the session. A split frame makes `read!` wait.
Two frames arriving together take two iterations. A truncated frame never
reaches history. After the read, the lock protects both the socket identity
check and the append, so an obsolete task cannot add data to a new session.

= Sending parameters to the simulator

A *patch* is a set of changes to selected parameters. To change only
`Kp`, the client sends one ID and one value. The solver keeps its existing
`setpoint`. This avoids sending stale values for other settings.

The request encoder in `IO/TCP/V2Protocol.jl` starts with both identifiers
from the handshake, a strictly increasing request ID, an operation code,
and an entry count. Operation zero means a patch. Each entry then costs
four bytes for its ID and eight for its floating-point value.

```julia
function _write_request(io, schema, session, id, op, entries)
    buf = IOBuffer()
    write(buf, htol(UInt64(schema)), htol(UInt64(session)), htol(UInt64(id)),
          UInt8(op), htol(UInt32(length(entries))))
    for (key, value) in entries
        write(buf, htol(UInt32(key)), htol(Float64(value)))
    end
    write(io, take!(buf))
    flush(io)
end
```

The server checks every entry before admitting the request. Missing fields
are allowed. Unknown, duplicate, read-only, non-finite or out-of-range
entries reject the whole patch. The request ID prevents a repeated command
from executing twice within one session. A reconnect changes the session
ID, so inspect the state before retrying an unconfirmed command.

== Applying a pending update

In `SystemSimulator.jl/src/Runtime/DataFlow.jl` the control task attempts
one request per cycle. The request helper merges the changes in scratch
space and validates the combination before changing the live model.

```julia
function apply_monitor_params!(runtime::SystemRuntime)
    mon = runtime.monitor
    mon === nothing && return false
    _apply_request!(runtime,mon.v2) || return false
    # A failed callback may already have mutated the model. Never retry it
    # or run another control step with partially applied state.
    try
        parameters_updated!(runtime.system, runtime.params)
    catch
        request_stop!(runtime.stop_signal)
        rethrow()
    end
    return true
end
```

If the queue is empty or the model rejects the candidate, the function
returns false without running the callback. The callback runs within
the cycle budget. An exception could leave model state partly changed,
so the runtime requests a stop. The owner still calls `stop!` for cleanup.

For a valid request, the model runs a control step and a separate task
returns an acknowledgement. Status one means that step completed.
Network writes alone do not establish acceptance. A reply does not
verify physical actuation.

= Connection lifecycle and failure behavior

In `IO/TCP/SRTMonitorServer.jl`, a replacement socket stays pending until
the server sends its header. An older task may report a failure after the
replacement is active. The cleanup helper compares socket identities before
clearing a slot and releases the lock before interrupting I/O.

```julia
function _monitor_disconnect!(mon::TcpMonitor, side::Symbol, failed)
    lck = side === :in ? mon.in_lock : mon.out_lock
    lock(lck)
    try
        if side === :in
            mon.in_client === failed || return
            mon.in_client = nothing
            mon.v2.session[] = 0
        else
            mon.out_client === failed || return
            mon.out_client = nothing
            mon.session[] = 0
        end
    finally
        unlock(lck)
    end
    if side === :in
        _wake_session!(mon,mon.v2)
    end
    _interrupt_socket!(failed)
end
```

The client uses the same identity check during reader cleanup. A changed
stream schema starts fresh histories. Parameter submissions tied to an old
socket cannot move to its replacement. Set `param_port=0` for telemetry alone.

On shutdown the server marks the monitor closed, wakes the writer, closes
listeners and interrupts both pending and active sockets before waiting for
its tasks. This lets a blocked accept, partial read or stalled write finish
without requiring the remote application to cooperate.

= Run the local example

This experiment exercises the real SystemSimulator server without CAN. From the
workspace root, open a terminal and run:

```bash
cd SRTCore/SystemSimulator.jl
julia --threads=auto --project=. examples/tcp_monitor.jl
```

The example runs for 60 seconds unless interrupted. It listens on parameter port
9000 and stream port 9001. Because the checked-in example binds to `0.0.0.0`, use
it only on a trusted network, or first make a local copy that binds to
`127.0.0.1`.

In a second terminal at the workspace root, run the independent Python
client. It only needs the standard library.

```bash
python3 SRTCore/SystemSimulator.jl/examples/tcp_monitor.py
```

The client prints two consecutive rows, then sends one change to `Kp`.
It prints `Kp applied` only when the reply contains the expected session,
request ID and applied status. The unchanged setpoint remains zero.

For the equivalent operation in Julia, this illustrative client call omits
the optional telemetry connection and assumes the same server is running.

```julia
using SRTBonito
c = TcpClient(host="127.0.0.1", stream_port=0, param_port=9000)
try
    connect_params!(c)
    @assert send_params!(c, Dict("Kp" => 1.5))
finally
    close!(c)
end
```

== Inspect connections without changing them

While the example is running, Linux can show listening and established sockets:

```bash
ss -atnp | grep -E ':9000|:9001'
```

`LISTEN` describes the server sockets. `ESTAB` describes connected socket pairs.
The local and peer address columns make the two endpoints visible. This is a
read-only diagnostic command.

= Common mistakes and how to reason about them

#table(
  columns: (1.1fr, 1.9fr),
  inset: 6pt,
  stroke: 0.6pt,
  [*Symptom or mistake*], [*Explanation*],
  [Treating one `read` as one frame],
  [TCP is a byte stream. Accumulate bytes until the known frame size is complete.],
  [Connecting to the wrong port],
  [9001 streams values to the client; 9000 accepts parameters from it in the example.],
  [Skipping the handshake],
  [Without field count and order, a sequence of `Float64` values has no reliable meaning.],
  [Using different byte order],
  [All multi-byte values in this protocol are little-endian. Use `htol` and `ltoh`, or `<` formats in Python.],
  [Binding to `0.0.0.0` casually],
  [This allows connections through any local IPv4 interface. Prefer loopback for local work.],
  [Assuming TCP validates values],
  [TCP delivers bytes reliably; it does not decide whether a gain or setpoint is safe. Application validation is still required.],
)

= What this protocol does—and does not—guarantee

TCP guarantees ordered delivery while a connection remains healthy, but it
cannot guarantee that the remote program used a command. A successful `write`
usually means the local OS accepted the bytes. The peer may disconnect before
processing them.

The monitor supplies framing and acknowledgements. It has no protocol
negotiation, authentication or encryption. Keep independent emergency
stopping available. The ordinary stop command waits in the same queue
as other changes.

= Try a 1 kHz synthetic counter

Imagine sampling every millisecond and drawing a chart every 20 ms. The
latest-value display can skip intermediate samples. A *batch* groups several
consecutive samples into one message so a client can reconstruct those
intermediate values. The same wire format supports both modes. Configure
the batch size on the server and let the client read it from the handshake.

The following function in
`SystemSimulator.jl/examples/tcp_monitor_v2.jl` configures an offline counter.
An empty device list keeps this example independent of CAN. The runtime
still has its ordinary control task, logger, and two monitor connections.

```julia
function demo_runtime(in_port=9400, out_port=9401)
    monitor = SS.MonitorConfig("127.0.0.1",in_port,out_port;
        batch_size=20, queue_capacity=256,
        metadata=Dict("gain" => (min=0.0,max=10.0,group="Counter"),
                      "offset" => (min=-5.0,max=5.0,group="Counter"),
                      "mode" => (min=0,max=1), "elapsed" => (unit="s",)))
    config = SS.SystemConfig(1, SS.IOConfig{NoDevice}[], tempname(), monitor)
    return SS.SystemRuntime(config,SS.StopSignal(),CounterDemo(SS.SystemLifecycle(),nothing))
end
```

The server advertises units, groups, bounds, command roles and writable
fields once as JSON. A signal ID is a stable number derived from its name.
The schema ID identifies the complete metadata, including signal order
and sample timing. Each connection gets a separate session ID. These
identifiers detect mismatches. They do not establish trust.

== Following twenty samples

A single producer writes into a ring, a fixed set of slots reused in
order. The writer frees a slot only after copying its row. At capacity
the producer discards the incoming row and increments the drop counter.
This excerpt from `IO/TCP/V2Server.jl` shows how the writer assembles a
batch without disturbing the control loop.

```julia
function _collect_batch!(v, session, stride, payload)
    r = v.ring
    while r.tail[] != r.head[] && r.sessions[r.tail[]] != session
        r.tail[] = _next_row(r, r.tail[])
    end
    _available(r) >= v.batch || return nothing
    i = r.tail[]
    first_step, first_time = r.steps[i], r.times[i]
    count = 0
    n = length(r.data[i])
    while count < v.batch
        r.sessions[i] == session && r.steps[i] == first_step + count * stride || break
        copyto!(payload, count*n+1, r.data[i], 1, n)
        count += 1
        i = _next_row(r,i)
        r.tail[] = i
    end
    return first_step, first_time, count
end
```

The session check discards leftovers from a replaced connection.
With a stride of one, a batch starting at step 100 contains steps 100
through 119. At a 1 ms period its first time is 0.100 seconds. If the next
step is 125, five samples are missing. A discontinuity inside a batch
ends it early. The next header records the true step so the plot need
not assume those samples were contiguous.

Rows travel in sample order. For 12 signals and 20 samples, the payload
contains $12 times 20 times 8 = 1920$ bytes. The first step, time,
sample count and byte count occupy another 24 bytes. In
`UI/SRTBonito.jl/src/v2_client.jl` the client checks the announced size
before reading into storage allocated for the negotiated maximum.

```julia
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
```

For a lower sample rate, set `publish_period_ms`. The stride counts
simulation steps between retained rows. For an analog signal, the metadata
option `average=true` averages that block before reducing the sample rate.
A block mean provides limited suppression of high frequencies. Apply a
suitable low-pass filter upstream for measurements requiring better fidelity.
Avoid averaging event flags or counters. The logger sees the original values.

== Why reset and gain share a queue

The counter exposes a gain, an offset, start and stop counters, a reset
pulse and a mode. The remaining slots are read-only. The network reader
checks each request against its session, schema, signal IDs and declared
limits. A patch cannot change a command field. An invalid request leaves
all settings unchanged. Accepted requests enter one bounded queue in arrival
order. The oldest entry is the first one removed.

The following function in `IO/TCP/V2Server.jl` runs once per control
cycle. It merges a patch with current values in scratch storage. This
lets the model validate constraints involving more than one setting.

```julia
function _apply_request!(runtime, v)
    request = try_pop!(v.requests)
    isnothing(request) && return false
    if request.session != v.session[]
        request.status[] = 3
        return false
    end
    v.current = request
    candidate = v.candidate
    params = runtime.params
    copyto!(candidate.values, params.values)
    for (slot,value) in request.entries
        candidate.values[slot] = request.op in (1,2) ? params.values[slot] + 1.0 : value
    end
    if !valid_monitor_parameters(runtime.system,candidate)
        _finish_request!(runtime,0x02)
        return false
    end
    for (slot,_) in request.entries
        params.values[slot] = candidate.values[slot]
    end
    return true
end
```

A reset occupies one complete step. The subsequent gain patch can only
run in a later step. After the model returns, the runtime clears the pulse
and reports the result to a separate reply task. A full queue rejects the
new request. A repeated request ID cannot apply twice in the same session.
If the connection fails, inspect the simulator state before deciding whether
to retry. The result may be unknown.

In `UI/SRTBonito.jl/examples/tcp_monitor_v2.jl` the client checks both
successful requests and a rejected combination. This excerpt omits
connection setup, telemetry checks and cleanup.

```julia
@assert send_command!(client,:start)
@assert send_command!(client,:reset)
@assert send_params!(client,Dict("gain"=>2.0))
@assert !send_params!(client,Dict("gain"=>9.0,"offset"=>2.0))
@assert send_command!(client,:mode,1)
@assert send_command!(client,:stop)
```

The pair 9 and 2 passes the individual limits but exceeds the model's
combined limit of 10. The client checks that the gain remains 2, the offset
remains zero and the reset count rises exactly once. From the SRTCore root,
run these checks on a host that permits localhost sockets.

```bash
python3 IO/TCP/fixtures/decode.py
julia --threads=4 --compiled-modules=existing --project=UI/SRTBonito.jl \
    IO/TCP/fixtures/loopback.jl
```

The Python decoder checks fixed bytes independently. The Julia test opens
two consecutive sessions and prints the next expected step for each. An
intentional rejection appears once per session. Exact step values vary.
An applied response confirms a simulator step only. Keep emergency stopping
independent. This offline exercise never authorizes a physical run.

= Recap: trace both directions

For simulator-to-UI data:

1. `SystemSimulator` binds and listens on `out_port`.
2. `SRTBonito` connects to `stream_port`.
3. The server accepts the connection and sends ordered signal names.
4. Each eligible step publishes a consistent snapshot for the connected viewer.
5. The monitor task encodes its `Float64` values and writes a bounded batch.
6. The client accumulates a complete frame and appends values to named histories.

For UI-to-simulator requests:

1. The client learns the writable fields and command roles.
2. It sends an identified patch or command on the control connection.
3. The server validates and queues the request or rejects it.
4. The control loop processes at most one request per step.
5. The client checks the status and request ID in the acknowledgement.

Use latest-value mode for a responsive display and batches for consecutive
samples. Check gap counters for missing data and retain the simulator log
for full-rate records.
