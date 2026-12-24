# SRTCore

[First closed loop](SystemSimulator.jl/tutorials/first-loop/guide.pdf) · [Quarto documentation](docs/index.qmd) · [Architecture](docs/architecture.qmd) · [Verification](docs/verification.qmd)

Run `quarto preview docs` from this repository to browse the documentation and search the package and module pages. Run `quarto render docs` to build the static site in `docs/_site/`.

The Phase 4 runtime runs models against a signal bus. Keep the unregistered
SRTCore, DroneExample and AcrobotExample checkouts side by side. Use matching
branches and Julia 1.13 for the checked-in manifests.

| Project | Purpose |
| --- | --- |
| SystemSimulator.jl/src/Signals | Ordered Float64 signals, groups, local snapshots, history and control messages |
| SystemSimulator.jl/src/Communication | Native triple buffers, staging rings and guarded history on little-endian 64-bit Linux |
| [SystemSimulator.jl](SystemSimulator.jl/README.md) | Model ticks, parameter validation and lifecycle |
| SRTExperiments.jl | Asynchronous simulation, process startup, deadlines and optional telemetry |
| IO/CAN/SRTCANGateway.jl | Prebound J1939 encoding, decoding and virtual links |
| IO/TCP/SRTMonitor.jl | V2 server, snapshot streaming and command forwarding |
| IO/File/SRTLogger.jl | CSV history and sequence index |
| UI/SRTBonito.jl | TCP dashboard |

## Offline checks

Run from SRTCore. The shared-memory helper needs a C11 compiler and pthreads.
Build it once per checkout and rebuild after native source changes. MIL also uses the native helper. Install a C++17 compiler for the driver test. The complete script includes localhost TCP,
process-death tests, both examples and a same-process exchange microbenchmark.

```bash
julia SystemSimulator.jl/deps/build.jl
./check-phase4.sh
```

Use `julia --project=PROJECT -e 'using Pkg; Pkg.instantiate()'` for each
project whose dependencies are missing. No plotting backend is needed for
trajectory comparisons. The suite includes independent direct-integration trajectory checks.

## Execution contracts

Model-in-the-loop (MIL) runs both models locally. Software-in-the-loop (SIL)
starts a child Julia controller with trusted startup data on stdin. Each release consumes the freshest valid input.
The controller captures its input and output together. The relay publishes
those pairs into history. Independent schedules can produce different
trajectories on successive runs. Use the release indices and drop counts
to interpret measurements. The [control API](SystemSimulator.jl/README.md)
also supports C++ endpoints on the same host.

A group has one declared writer and a fixed order of names and units. A
registry mismatch prevents attachment. Readers bind private scratch buffers
and cursors. Each publication atomically commits one whole group. Readers
must check status before using a buffer. Unchanged samples retain their
acquisition time. Maximum age is inclusive. Invalid and stale snapshots
cannot authorize a command. History readers have separate cursors and count
overwrites. Size a stream for its rate times the maximum reader delay.

The observer history region is a private temporary file with a versioned header,
descriptors, one mutex per group and a ring of fixed-width records. The
creator unlinks it on close. Participants only detach. A process dying with
a lock held poisons the session on the next acquisition. Restart from fresh
initial conditions. Only trusted same-host participants may map the file.
The schema identifier checks layout compatibility and provides no authentication.

Independent live execution uses `SystemSimulator.run!(runtime; stop)` for
one model per process. The runtime reads its inputs, steps the model, and
publishes outputs every release; it imports no transport or observation
services. CAN TX/RX use `SRTCANGateway.run_gateway!`; observers use
`SRTLogger.run_logger!` and `SRTMonitor.run_monitor!`. Model and gateway use private reader lanes. The session process relays data
to observer history. The application defines ownership.

The example projects provide role-specific session, model, gateway, logger and
monitor commands in `examples/deploy.jl`. Virtual and physical CAN use these
independent processes; offline CAN exercises the same frame codec in memory. The live model uses a 50 ms input age limit and the gateway uses a
100 Hz TX period. Hardware operation requires a prepared interface and explicit
physical opt-in. These paths require separate verification under real transport
load. See [AGENTS.md](AGENTS.md) for the hardware boundary.

See the [Phase 4 validation record](validation-phase4.md) for measured results and open release gates.

`SRTExperiments.jl` assembles offline experiments, paired telemetry and deployment services with application-supplied models, catalogs, limits and timing.
