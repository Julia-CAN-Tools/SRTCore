#import "/tutorials/style.typ": tutorial, excerpt
#show: tutorial.with("SRTMonitor.jl · Telemetry and commands over TCP")
#let src = "TCP/SRTMonitor.jl/src/"

= Introduction

A model can publish signals faster than a viewer can draw them. SRTMonitor reads one SystemSimulator signal group and makes selected snapshots available over TCP. It can also accept control requests on a separate port and forward them to the owner of runtime commands. Telemetry is the stream of observed values. A control request asks the runtime to perform an operation. Keeping the two directions on separate sockets allows a slow viewer or delayed command acknowledgement to affect its own path.

= Prerequisites

Use Julia and the monitor's local project. A TCP listener accepts connections on a host address and port. The example uses the local loopback address, `127.0.0.1`, and a local signal bus. A signal group has ordered names, and its reader copies values into a reusable `SignalBuffer`. The monitor's V2 TCP protocol sends schema and session information in addition to values. Its identifiers and schema checks serve framing and consistency. Restrict control listeners to an appropriately trusted environment.

= Start the service and understand the greeting

`serve` builds the schema from the reader and opens the requested ports. Zero disables a direction. Each side has an accept task. Telemetry has a writer task and control has a reader task. One connection per direction is active at a time. The accept task sends the new client's greeting before making the socket active, then retires the previous connection. Each direction has its own session state. Telemetry uses an internal generation to keep queued rows from crossing a connection change.

#excerpt(src + "SRTMonitor.jl", "function serve(")
#excerpt("TCP/V2Protocol.jl", "function _write_v2_header(")

TCP delivers an ordered stream of bytes. Fields and batches need explicit lengths because socket read boundaries need not coincide with application writes. The greeting begins with the magic bytes for V2, a version byte and a direction byte, then includes a deterministic schema ID, a nonzero session ID, a field count, and a byte count for the JSON metadata. The metadata records ordered names, unit information when available, writable fields, and sampling options. The shared protocol code supplies the byte layouts for both this server and the viewer in SRTBonito. Multi-byte values use little-endian order, which puts the least significant byte first.

= Poll the latest snapshot

#excerpt(src + "SRTMonitor.jl", "function stream!(")

A caller can use `stream!` with a single producer or let `run_monitor!` poll periodically. The read goes through only when there is an active telemetry client. A new valid snapshot supplies the row and its step and simulation time. An unchanged snapshot does not offer another row. A reconnect clears the old averaging window. The stride determines how many successfully read snapshots separate eligible emissions. Metadata can mark particular fields for averaging in this window. Other fields use the latest value. The poll interval can itself skip values if the bus publishes more frequently, since the service reads snapshots rather than draining history.

#excerpt(src + "SRTMonitorServer.jl", "function _publish_frame!(")

With a batch size of one, producer, middle and consumer each have a slot. The producer finishes its slot before exchanging it with the middle slot. The writer takes a fresh slot and keeps ownership while sending it. The freshness bit tells whether an unread middle frame was replaced. This design can overwrite an unsent frame under load. With larger batches, a bounded ring stores rows and drops an incoming row if the ring is full. The writer groups rows from the same session whose steps follow the configured stride. A discontinuity can shorten a batch. Use `monitor_stats` to observe publications, overwrites, sends and ring or request-queue drops.

#excerpt("TCP/V2Protocol.jl", "function _write_batch(")

The batch header gives its first step and simulation time, the sample count and payload size. Each sample contributes the schema's number of `Float64` values, so a one-signal, one-sample batch has eight payload bytes. The writer stages batch data before releasing ring slots. Network writes can block the writer independently of the poller.

= Forward a command and acknowledge the result

The control header identifies the control session and the same field schema. A request repeats the schema and session identifiers and supplies an increasing request ID, an operation byte, and field ID/value pairs. The reader checks session and schema, order, bounded size, field permissions, value bounds and operation-specific rules before offering it to a bounded queue. A full queue produces a status so the sender can see the failure. The runtime owner determines whether the requested action is applied.

#excerpt(src + "SRTMonitor.jl", "function forward!(client::CommandClient")

`CommandClient` publishes model requests and waits for the corresponding acknowledgement when required. The monitor translates the runtime outcome into a V2 reply status. The socket reply task writes the session, request ID and status in order. A separate forwarding task in `run_monitor!` keeps the acknowledgement wait off the snapshot polling path. On shutdown, stop and join the service poller, then use `close_monitor!` to retire listeners and interrupt active or pending sockets. The close routine joins its service tasks.

= Verify against a local client

#excerpt("TCP/SRTMonitor.jl/test/runtests.jl", "bus = LocalSignalBus",
  until: "\n@testset", suffix: "")

The test publishes value 4 at step 2 and simulation time 0.2. It reads the greeting, waits for the server to install the connection, offers the sample, and checks every field of its single-sample batch. The fixture reads scalar values directly on a little-endian host. Protocol readers that support both byte orders use `ltoh` on multi-byte primitives. An additional test uses a local command owner to verify that a parameter patch produces an acknowledgement carrying the matching session and request IDs.

```bash
julia --project=IO/TCP/SRTMonitor.jl \
  IO/TCP/SRTMonitor.jl/test/runtests.jl
```

Run from `SRTCore` in an environment that allows listening on loopback. On success the tests cover a telemetry frame, a control round trip, and independent polling.

= Recap

Separate reading model state, writing sockets, and applying commands. The schema describes byte interpretation, session tracking keeps data tied to the appropriate connection, and bounded buffers define which work can survive a slow peer.
