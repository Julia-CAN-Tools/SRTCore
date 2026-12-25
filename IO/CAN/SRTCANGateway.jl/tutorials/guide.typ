#import "/tutorials/style.typ": tutorial, excerpt
#show: tutorial.with("SRTCANGateway.jl · Moving complete samples through CAN")
#let src = "CAN/SRTCANGateway.jl/src/"

= Introduction

A simulator publishes named engineering values into a signal bus. CAN carries byte payloads with numeric identifiers. The gateway bridges these representations. It binds a source reader or destination writer once, then works with reusable buffers. The model owns its published signals. The gateway owns the received group it publishes. Keeping those roles explicit lets a model and a gateway run on separate schedules.

= Prerequisites and safety

Use Julia with the checkout's gateway project. A signal group has an ordered schema of names and units, a writer owner, and readers that retrieve samples. A sample contains a group of values with metadata such as a step number, simulation time, and acquisition timestamp. Start with the in-memory test transport. Live routes use an existing Linux SocketCAN interface or a caller-supplied transport. Verify that a virtual interface really is kernel `vcan` and UP before virtual transmission. Physical CAN, HIL startup and actuation require explicit authorization and prepared hardware. A software zero is an encoded command value. Independent hardware safety controls and peer behavior determine whether a bench is safe.

= Prepare a route

`virtual_registry` adds `plant_state_rx` or `controller_command_rx` for the matching source group when present. The received copies use the same order and units with `:gateway` as owner. A `Route` binds the original reader and received-copy writer. Its counterpart for live use is a split `TransmitRoute` and `ReceiveRoute`, each with an independently bound group.

#excerpt(src + "SRTCANGateway.jl", "function frame_plans(")

A catalog is the ordered collection of message definitions. For each message, the route builds a `FramePlan` containing the identifier and the buffer index of each field. Names are matched case-insensitively during setup. Coverage must include each schema slot exactly once, frame IDs must be unique, and signal widths must fit the gateway's supported range of 1 through 32 bits. Validate payload layout and units when authoring the catalog. The gateway checks positive scaling and finite offsets. When command limits are provided, they must include zero and be representable in every encoded field. These setup checks allow the runtime to use indexes rather than looking up names for every frame.

= Make one offline round trip

#excerpt(src + "SRTCANGateway.jl", "function transfer!(")

Transfer reads a snapshot, clamps enabled command values to configured limits, exchanges each encoded frame, and publishes only after the complete exchange succeeds. The result comes from the bus or the exchange. The received group's timestamp comes from the source, so a successful exchange does not restart the source sample's freshness window. The route accepts `UNCHANGED` for an enabled offline transfer. Stale or invalid command inputs can drive the zero path, which updates scratch values but bypasses publication.

#excerpt("CAN/SRTCANGateway.jl/test/runtests.jl", "const message",
  until: "\nstruct MissingFrame", suffix: "")

The test binds a simulated torque group, publishes 10.25 at timestamp 10, and transfers at time 20. The sample is exactly ten nanoseconds old, the test's configured maximum. The harness uses deliberately small synthetic timestamps so the boundary is deterministic. Transfer at time 21 reports `STALE`. The package checks its bytes against the J1939 encoder. In general, the gateway rounds a scaled field and clamps it into the available unsigned representation, so decoded values may differ by a fraction of a raw step.

= Split live transmission and reception

#excerpt(src + "LiveGateway.jl", "function transmit!(")
#excerpt(src + "LiveGateway.jl", "function receive!(")

A live transmitter sends only a new valid snapshot or the command fallback when required. The receive path can see unrelated traffic, gaps or duplicates. The first expected ID opens an assembly window and replaces any partial set. Each subsequent expected ID fills scratch slots. An unrelated identifier can be ignored while the set is still within its window. An out-of-order catalog identifier can invalidate the partial set. Only the last expected frame makes the resulting group available to readers. Since the payload carries no sender timestamp or sequence, the receiver uses its own increasing sequence and local acquisition time of the first frame.

`run_gateway!` polls receive work with a per-release frame budget and schedules transmission independently. If a release is late, it advances the next transmit time past missed periods. It attempts command zero on exit. Device ownership stays with the caller, who closes the device after stopping the loop. The SocketCAN receive adapter accepts full eight-byte extended data frames, and route filters select exact identifiers before those frames arrive at Julia.

= A related include-time adapter

#excerpt("CAN/SRTCanAdapter.jl", "function decode_raw!(")

`SRTCanAdapter.jl` is a standalone include-time implementation for a host defining `AbstractIO` and the module aliases `CI` and `CU`. Its `CanIO` pairs a driver with separate receive and transmit catalogs. It indexes receive definitions by their protocol match key and decodes into a named dictionary. The example above shows where it rejects a short frame before constructing a `CanFrame`. `encode_raw` returns frames for a caller to handle. `encode_and_write!` sends them through the wrapped driver. The gateway package uses its own route implementations and differs in how it validates complete bus samples.

= Verification

```bash
julia --project=IO/CAN/SRTCANGateway.jl \
  IO/CAN/SRTCANGateway.jl/test/runtests.jl
```

Run from `SRTCore`. The tests use a loopback and an in-memory device. Look for assertions about a dropped frame leaving the destination empty, a stale command encoding zero, and a two-frame sample becoming visible only after the second frame arrives within its window.

= Recap

Compile field mappings at startup. Exchange complete frame sets, retain timing information appropriate to the route, and publish only when a complete sample is available.
