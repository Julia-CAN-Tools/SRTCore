# SystemSimulator

[First closed loop · illustrated guide](tutorials/first-loop/guide.pdf) · [Typst source](tutorials/first-loop/guide.typ) · [Runnable example](tutorials/first-loop/loop.jl)

Use `using SystemSimulator` for the public API. The source is organised
by responsibility into `Signals/`, `Communication/`, `Runtime/`,
`Interfaces/`, `Lifecycle/` and `Experiments/`. All files are included in
the same Julia module. Existing callers of the top-level API require no changes.
Replace former qualified component imports with `using SystemSimulator`.
Rebuild native support
with `julia deps/build.jl` on little-endian 64-bit Linux before shared tests or SIL.
The core uses only Mmap and Serialization. Import SRTCANGateway, SRTMonitor or SRTLogger in separate service processes as
needed. SystemSimulator declares no I/O package extensions.

Applications supply a model implementing AbstractSystem, an ordered tuple of input group names,
an output group owned by the model and a positive sample period in seconds.
SimulationRuntime binds slots once, preallocates input and output storage and
starts inactive. See [the executable gain model](test/runtests.jl).

Each tick consumes at most one queued request. It checks validity, step, age
and inter-group skew before calling control_step!. Use expected=nothing
only for free-running consumers with explicit age limits. A rejected input
publishes an invalid zero result. Consumers must still enforce their own
safe output policy. A failed model callback latches a fault. Create a new
runtime and session after a fault. inhibit! is independent of queue capacity.

For continuously running systems, call `run!(rt; stop=()->false)` on a fresh
runtime with a queued start request. It executes a single model against the
latest inputs, using `expected=nothing`. The scheduler returns missed-release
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
