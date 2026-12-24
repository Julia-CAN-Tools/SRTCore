# SystemSimulator

[First closed loop · illustrated guide](tutorials/first-loop/guide.pdf) · [Typst source](tutorials/first-loop/guide.typ) · [Runnable example](tutorials/first-loop/loop.jl)

Use `using SystemSimulator` for the public API. The source is organised
by responsibility into `Signals/`, `Communication/`, `Runtime/`,
`Interfaces/` and `Lifecycle/`. All files are included in
the same Julia module.
Replace former qualified component imports with `using SystemSimulator`.
Rebuild native support
with `julia deps/build.jl` on little-endian 64-bit Linux before running control channels.
The core uses only Mmap and Serialization. Import SRTCANGateway, SRTMonitor or SRTLogger in separate service processes as
needed. SystemSimulator declares no I/O package extensions.

Applications supply a model implementing AbstractSystem, an ordered tuple of input group names,
an output group owned by the model and a positive sample period in seconds.
SimulationRuntime binds slots once, preallocates input and output storage and
starts inactive. See [the executable gain model](test/runtests.jl).

Each tick consumes at most one queued request. It checks validity, age
and inter-group skew before calling control_step!. Set explicit age limits. A rejected input
publishes an invalid zero result. Consumers must still enforce their own
safe output policy. A failed model callback latches a fault. Create a new
runtime and session after a fault. inhibit! is independent of queue capacity.

For continuously running systems, call `run!(rt; stop=()->false)` on a fresh
runtime with a queued start request. It executes a single model against the
latest fresh inputs. The scheduler returns missed-release
counts and worst lateness. A model advances one fixed step per completed tick;
skipped releases are not silently integrated. The caller owns the bus and
session lifetime. On exit the runtime inhibits itself and attempts to publish
invalid zero. Independent gateways enforce their own command age and shutdown.
Simulated plants can opt into `fallback_inputs!` to use zero actuation if their
peer is unavailable; controllers reject missing inputs by default.

Use submit! for a single local producer. The request carries the session,
target and an increasing positive ID. Keep the request immutable after
submission. The model validates the entire candidate before the update
hook runs. The last result is retained for a retry of the same request.
Older IDs expire. A reset while inactive requires a model-specific
SystemSimulator.reset_model! method, which must return true after resetting
the full model. The default rejects reset.

For a remote owner, append command_groups(target,parameter_names) to the
registry. Bind one CommandClient at the coordinator and one RemoteControl
at the model. Use remote_tick! in place of tick! and keep the local request
queue unused. issue! permits one outstanding request. poll_ack! or wait_ack!
matches the result by ID. Timeout leaves the request outstanding. Never
automatically replay it. The monitor's forward! method can bridge a validated
V2 request to that client when writable slots follow the same parameter order.

Run the tests from this directory with
`julia --threads=4 --project=. test/runtests.jl`.

## Guide maintenance

Run `julia --project=. tutorials/first-loop/check.jl` from this package
to verify source excerpts against the checkout. Recompile with
`typst compile tutorials/first-loop/guide.typ` after editing the guide.
The offline migration suite runs the excerpt checks and the cart in both modes.

## Native control channels

Build with `julia deps/build.jl` on little-endian 64-bit Linux. The build
requires C11, lock-free aligned 64-bit atomics and process-shared robust
pthread mutexes for history. The interoperability test also uses C++17.

Create `ControlBus(registry; capacity=256, history=256, readers=1)`.
Share its path, session, registry and dimensions with trusted local peers.
Use `attach_control(path,registry,session;capacity,history,readers)` for
control and `attach_bus(path,registry,session;capacity=history)` for observers.
Run `run_telemetry!(bus)` once in the session process. It drains staging in
order into the history mapping. Close the creator last. Closing an attachment
does not free its claims. Restart failed sessions with fresh mappings.

Each group has one producer. `bind_reader(bus,name;reader=1,max_age_ns=...)`
claims a dedicated triple buffer. Each additional critical reader needs a
different index. The producer copies to all configured lanes, so budget for
that cost. A reader may skip publications. An unchanged read retains the
previous destination and its original acquisition time. Only use fresh,
valid data and define a safe response to loss of a peer.

Each producer also writes one bounded staging ring. On supporting Linux
kernels the binding step requests `MADV_POPULATE_WRITE` to move initial
page faults out of publication. Budget for the full mapping at startup.
This hint does not pin memory or guarantee a latency bound. When full, the producer
counts a dropped observation and continues. An extra slot is reserved for
an invalidation. Check `telemetry_drops(bus)` in registry order. Staging
losses and history overwrites are separate. A history sequence counts
relayed records, so history alone cannot establish capture completeness.

### C and C++ drivers

Include `deps/srt_ipc.h` and link the built `deps/libguard.so`. The
[executable C++ peer](test/Communication/peer.cpp) and
[Julia harness](test/Communication/control.jl) exercise both directions.
Use the path from `control_path(bus,i)` and pass session, schema ID,
one-based group number, payload width, staging capacity, reader count and
`create=0` to `srt_channel_open`. Open a distinct handle per endpoint.
Reader indices in C start at zero. Never share a claimed handle between
concurrent callers. The payload is exactly the group's ordered doubles.
Use `srt_now_ns()` for acquisition, apply a finite age limit, and close
handles after the last call. Use only trusted participants. A schema ID is
a compatibility check, and native peers can write mapped memory.

For parallel CAN and driver consumers, allocate two readers. The gateway
takes Julia reader 1 and the driver takes C reader 1 (the second lane).
For an inline driver, add a group owned by the driver for processed data.
Bind the downstream input to that group and distribute the same extended
registry to all peers. Two writers must never compete for a command group.

## Threaded pair

For two local models use `run_pair!(plant,controller;stop)` with state and
command as groups one and two. This runner supplies its own relay. Queue
a start request on both runtimes, set finite age bounds and provide a
startup policy for missing input. Call from the main thread with at least
three default Julia threads. The stop predicate must be thread-safe.
Independent scheduling does not guarantee hard real-time deadlines.
