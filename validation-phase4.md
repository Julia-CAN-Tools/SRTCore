# Phase 4 validation record (historical, before legacy removal)

Measured on the development host on 2026-12-22 with Julia 1.13.0, Linux
x86-64 and four Julia threads for the package suites. The source was the
uncommitted feature/phase4-signal-bus workspace based on SRTCore 8705cef,
DroneExample a88be9e and AcrobotExample cfd59fa.

## Reproduce

Run the following from SRTCore with both example repositories checked out
next to it. The tests need localhost sockets and a C11 compiler. They do
not start CAN devices.

```bash
./check-phase4.sh
julia --threads=4 --project=../DroneExample/DroneExperiment.jl SystemSimulator.jl/benchmark/control.jl
julia --compiled-modules=no --threads=4 --project=UI/SRTBonito.jl UI/SRTBonito.jl/test/runtests.jl
```

The dashboard commands bypass a dependency's expired TLS certificate in its
precompile workload. No certificate or authentication setting was changed.

## Outcomes

- The offline migration script passed. Both applications compared every
  state and command against the existing simulation functions at 1 and 10 ms.
  The drone cases varied reference and initial state. Acrobot varied torque
  saturation. The direct reference code was loaded without plotting imports.
- An early SIL run lost its controller at step 62. Polling now observes the
  shared publication counter before locking the payload. Three consecutive
  2,001-sample SIL traces per application matched local execution exactly.
  These tests do not establish worst-case scheduling bounds.
- Additional fault tests passed for an exited worker, death with a mutex
  held, busy guards, session changes, failed parameter application, history
  wrap, missing CAN frames, output limits and shutdown zero. The four
  reference HIL adapter unit suites passed offline.
- The standalone V2 service passed TCP telemetry and request/reply tests.
  The reference runtime passed 159 checks. SRTBonito unit tests and the V2
  loopback fixture passed with compiled modules disabled. The updated TCP
  tutorial compiled and all 15 pages were inspected.

### Observed timings in nanoseconds

These are individual development-host runs. The six-value exchange benchmark
uses 100,000 warmed operations in one process. The owner test uses 10,000
synthetic input, parameter request, model tick and acknowledgement cycles.
It excludes sockets, model solvers and cross-process scheduling.

| Operation | Median | p95 | p99 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Local publish | 98 | 99 | 99 | 5,343 |
| Local read | 109 | 111 | 129 | 5,500 |
| Shared publish | 126 | 141 | 197 | 12,471 |
| Shared read | 122 | 139 | 186 | 12,436 |
| Local owner cycle | 875 | 905 | 909 | 8,687 |
| Shared owner cycle | 823 | 908 | 942 | 13,170 |
| 100 Hz scheduler release lateness | 436 | 814 | 7,099 | 1,310,732 |

The warmed exchange and owner loops each allocated zero Julia heap bytes.
The scheduler probe skipped zero periods across 200 releases. These results
are separate from a loaded HIL deadline test.

## Remaining release gates

- Neither vcan0 nor vcan2 exists on this host. Both launcher checks stopped
  there. No physical transmission, replay, interface setup or actuation was
  performed. The 100 Hz virtual configuration, shutdown frame reception and
  behavior under real transport load still need verification.
- The new examples expose read-only telemetry and deferred CSV writing.
  Writable control transactions and V2 forwarding are tested separately.
  The existing dashboard-controlled HIL launchers use SRTReferenceRuntime.
  Full independent gateway, logger and dashboard process supervision, live
  coordinated restart and failover are outside the current example runners.
- The original plotting-heavy MIL suites failed on this host. Julia reported
  a missing Zstd_jll precompile image. Alternate loading exposed a Makie
  ComputePipeline error for DroneMIL and no usable X display for AcrobotMIL.
- CPU utilization, long-duration timing under load, stalled disk recovery
  and side-by-side real-time reference comparisons remain unmeasured.
  Keep the new execution modes opt-in pending this evidence.
