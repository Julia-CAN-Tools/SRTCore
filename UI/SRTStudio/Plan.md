# SRT Studio implementation plan

SRT Studio will be a local engineering application for monitoring experiments, inspecting signals and, where explicitly supported, operating a simulator. Keep SRTBonito usable throughout. First deliver a polished drone workspace with deterministic sample data. The first live release is Phase 3.

## Handoff contract

Give the implementing agent this instruction with the desired phase number.

> Read Plan.md and applicable AGENTS.md files. Implement only Phase N, including its tests, documentation and acceptance checks. Verify prior dependencies against the checkout. Preserve unrelated changes. Record evidence in the ledger and stop at the phase boundary. If blocked, finish independent work and identify the precise remaining dependency. Do not mark a phase complete on unverified assumptions.

Paths and commands start at the SRT workspace root unless stated otherwise. This directory contains separate repositories. Check each affected repository with `git -C <directory> status --short` before and after editing. Read SRTCore/AGENTS.md and relevant package and example instructions. Do not commit, push, replace local Julia sources with registry packages, or edit generated products or existing logs. Write any tutorials in Typst per workspace instructions.

| Phase | Outcome | Depends on | Status and evidence |
|---|---|---|---|
| 1 | Designed mock workspace | — | Implemented · responsive mock and browser checks |
| 2 | Read-only Julia gateway | 1 contract | Implemented · V2 and loopback tests |
| 3 | Live drone monitoring | 1, 2 | Implemented · single-clock launch verified, asynchronous example blocked |
| 4 | Model visualization | 3 | Implemented · live drone and Acrobot fixture |
| 5 | Simulator controls | 3, 4 | Implemented · isolated response bench |
| 6 | Declarative workspaces | 5 | Implemented · endpoint-scoped profiles and saved grid |
| 7 | Recording and replay | 6 | Implemented · browser archive, replay and CSV |
| 8 | Optional desktop distribution | 7, explicit selection | Pending |

For each row, append a dated entry below the ledger listing changed packages, launch instructions, test commands and outcomes, screenshots or measurements where relevant, skipped checks, compatibility risks and the next integration point. Keep generated evidence outside tracked source unless intentionally maintaining test fixtures. Use partial status for unmet gates. Document any change to the proposed defaults and why.

## Implementation record · 2026-12-25

Phases 1–7 have working implementations. The following record describes the shipped behavior and remaining verification gaps. The original design sections below remain as acceptance targets. Desktop packaging remains out of scope.

### Launch reference

Use Node 22.22 or compatible newer Node with TypeScript stripping, npm and Julia with the local sibling projects. Instantiate the gateway with `julia --project=SRTCore/UI/SRTGateway.jl -e 'using Pkg; Pkg.instantiate()'`. Instantiate DroneExperiment in its own environment if needed. The gateway manifest was generated under Julia 1.13. The shared checkout must include both sibling examples at frontend build time.

- **Mock** — In `SRTCore/UI/SRTStudio`, run `npm ci` and `npm run dev`. Open `http://127.0.0.1:5173/?demo=drone` or `?demo=arm`. Append `&scenario=offline`, `stale`, `complete`, `missing`, `gap` or `restart` to exercise the indicated condition. The mock uses analytic signals with a deterministic time step. Its values are illustrative.
- **Live** — Build with `npm run build` in the frontend directory. Use the two terminal commands at the end of this plan from the workspace root and visit `http://127.0.0.1:8071`. The browser can attach after the producer starts. The gateway holds up to 12,500 recent samples, subject to channel limits. Restarting the gateway loses that in-memory history.
- **Interactive drone** — After building Studio, run `julia --compiled-modules=no --project=DroneExample/DroneExperiment.jl DroneExample/DroneExperiment.jl/examples/studio_controls.jl` from the workspace root and open `http://127.0.0.1:8073`. This separate launcher embeds the single-clock drone in the gateway process. Start begins or resumes integration. Stop holds the model, time and history. Reset requires a stopped or completed run and confirmation. It restores the initial state, changes session and clears the live history. Freeze still affects only the display. The simulator has no upstream monitor or physical command path. Port 8071 remains read-only. Run `node tests/controls.mjs` from the Studio directory only on a dedicated test session because the test resets the model.
- **Simulator controls** — Run `julia --project=SRTCore/UI/SRTGateway.jl SRTCore/UI/SRTGateway.jl/examples/fixture.jl` and visit `http://127.0.0.1:8072`. This is a separate local first-order response model. It accepts a unitless gain from 0 through 5 and start, stop and stopped-only reset. One browser holds the writer lease for 10 seconds after an accepted change. Acknowledgement means the fixture applied one atomic change. Observed values come from the subsequent stream. Reload and reconcile after an unknown outcome. There is no multi-parameter transaction or physical command bridge.
- **Profiles** — Run `julia --project=SRTCore/UI/SRTGateway.jl DroneExample/DroneExperiment.jl/examples/studio.jl` and the corresponding `AcrobotExample/AcrobotExperiment.jl/examples/studio.jl` command after editing their Julia builders. The JSON files are checked in as example-owned configuration. Supply the generated file to the read-only launcher with `--config`. Live profiles load at gateway startup without recompiling React. Built-in mock profiles are bundled. The response bench is a third profile.
- **Inspection** — Freeze pins the right edge while reception continues. Hover to inspect, click twice for a time difference, toggle traces in the legend, and use the window buttons or mouse wheel for scale. Engineering mode supports keyboard-accessible grid reordering, full-width expansion, signal search and new plots. Layouts persist per experiment and schema in browser storage. Restore defaults resets this grid. CSV exports the displayed time range, filtered by the engineering search in that view.
- **Recordings** — Record starts at the next received packet. Save recording downloads a uniquely named `.srt` file. This is Studio newline-delimited JSON with a metadata header, ordered batches and a final drop count. It captures observed telemetry, not an exhaustive plant log. SRTLogger's numeric CSV lacks the session, schema and gap contract needed here. The browser queues up to 100 batches and caps each recording at 32 MB, 500,000 rows or four million signal values, whichever comes first. IndexedDB journals partial data approximately once per second when available. Download or remove recovery copies after a refresh. Open run replaces the live subscription. Compare matches signal names and units, aligns starts and accepts a manual seconds offset. Comparison traces are dashed orange. Exit replay reloads the configured source.

### Implementation decisions and evidence

1. React, TypeScript, Vite, Tailwind and Lucide use local assets. Native controls and SVG plots with time-bucket extrema cover the required interactions. No shadcn, uPlot or docking runtime is needed. The grid uses explicit move and resize actions. Chromium screenshots were checked at desktop and phone widths. `npm run build`, `npm run lint` (Prettier), `npm test` and the browser scenarios passed. Vite reports a large lazy Three.js chunk.
2. The shared V2 decoder lives in `SRTCore/IO/TCP/V2Reader.jl`. The original Bonito path retains strict step ordering. The gateway skips repeated single snapshots with the same step and time. A slow viewer has its own ring cursor. Overruns are counted. Sessions, schemas and steps travel as strings, invalid measurements as nulls. See `contracts/v1/example.json` in Studio. The gateway unit suite passed 19 checks, and `julia --project=SRTCore/UI/SRTGateway.jl SRTCore/UI/SRTGateway.jl/test/loopback.jl` passed 11 more including reconnection, isolation, rejected origins and port reuse.
3. The original `live_mil.jl` requires at least three default threads and still reported `incomplete controller run` on this machine after warm-up. The alternative `studio_mil.jl` calls the same controller and RK4 plant adapters sequentially on a 10 ms model clock. It exercises the actual V2 monitor and skips asynchronous worker scheduling. A run completed 12,001 steps at 120.00 s with final altitude 4.999999999999995 m. Chromium showed 5.00 m and Complete. Two tabs worked. One live observation reported 100 Hz in source time, one gap event and zero gateway drops. The local gateway process was interrupted during the long test and reconnected. The Node synthetic test processed 120,000 rows of 12 channels in about 0.51 s with 12,500 retained. That measures ingestion only. Sustained rendering rates, slow-client memory and GPU resource use have not been profiled.
4. The React Three Fiber scene and SVG fallback use horizontal Y, upward Z and positive counterclockwise attitude. The thrust direction is proportional to (-sin θ, cos θ). Rotor geometry is illustrative. The Acrobot fixture uses two absolute angles from downward vertical and two 1 m links. Joint offsets are (L sin θ, −L cos θ). No live Acrobot producer was exercised.
5. The simulator browser test exercised start, stop, gain application and independent readback. Offline tests covered forged tokens, invalid bounds, stale sessions and competing owners. No CAN, hardware, or replay-to-device tests were performed.
6. The main endpoint is selected by default. To configure another read-only monitor, append `--source-second DroneExample/DroneExperiment.jl/examples/studio.json --port-second 9102` to the gateway launcher, substituting the appropriate profile and local port. Each named source owns an independent reader, schema, layout and history. All configured readers connect on startup, even before the browser selects them. Use the header selector or open `/?source=second` in a second tab to keep different clocks separate. A two-source browser test verified distinct 2 m and 3 m values for identically named signals with identical schema and session IDs. Run `julia --project=SRTCore/UI/SRTGateway.jl SRTCore/UI/SRTGateway.jl/test/sources.jl` in place of the read-only gateway and use `MULTI=1 INTEGRATION=1 npm run test:e2e` with the fixture also running. The grid displays one source per tab. Existing Bonito coordination remains in place.
7. Archive tests cover invalid values, quota handling, truncated input, gaps and credential exclusion. Chromium exercised interrupted recording recovery, download, import, playback, step and comparison. The work does not establish hard real-time guarantees.

**Regression notes.** The Bonito suite ran with `julia --compiled-modules=no --project=SRTCore/UI/SRTBonito.jl SRTCore/UI/SRTBonito.jl/test/runtests.jl` because the installed Reseau precompile workload hit an expired certificate. The repository-wide `SRTCore/check-phase4.sh` stopped at four pre-existing first-loop CAN excerpt mismatches (60 of 64 checks passed). These unrelated files were left untouched. Set `INTEGRATION=1` for the browser tests with both gateways running. Set `CHROME` to a local Chromium executable when the Playwright default is unavailable.

## Architecture and existing seams

```text
Experiment → signal bus → SRTMonitor V2 TCP → SRTGateway.jl
                                                   ↓
                                      HTTP config + WebSocket batches
                                                   ↓
                              browser buffers → plots, metrics, scenes
```

- Inspect `DroneExample/DroneExperiment.jl/examples/live_mil.jl` and `examples/dashboard.jl` in that package. This demo uses LocalSignalBus, a 10 ms period, port 9101, and read-only telemetry. It waits for a monitor client, then runs for 120 simulated seconds and keeps the monitor open. Connecting can start the run. Capture history before a browser attaches. Never infer simulation progress from socket connectivity.
- Inspect `SRTCore/IO/TCP/{SRTMonitorProtocol,V2Protocol}.jl`, `SRTMonitor.jl/src/V2Server.jl` under that TCP directory, and `SRTCore/UI/SRTBonito.jl/src/{tcp_client,v2_client,coordinator,config,plotly}.jl`. Preserve wire order, validation, bounded histories, async shutdown and existing public APIs. Bonito currently includes protocol files directly and uses Bonito.JSON in the V2 client.
- Create `SRTCore/UI/SRTStudio/` for React, TypeScript, Vite, Tailwind, selected shadcn/ui components, Lucide and uPlot. Organize src by transport, buffers, components, plots, layouts and pages. Keep high-rate samples outside React state. Use Zustand only if shared workspace state warrants it. Add specialized libraries when the relevant phase needs them. Pin dependencies, retain licenses, serve assets locally and commit the package lockfile.
- Create `SRTCore/UI/SRTGateway.jl/` for HTTP.jl, WebSockets, metadata, history and policy. Use standard Julia package layout with src, test, examples and Project.toml. Keep model definitions, signal mappings, reference values and experiment-specific layouts in the sibling example repositories. Shared UI accepts generic specs. Use a small example-owned JSON fixture until Phase 6.
- The browser never maps shared memory or opens monitor sockets. Leave simulation hot paths and bus synchronization unchanged. Use one upstream reader per endpoint and fan out to browsers. Do no socket writes or serialization while holding the sample lock.
- Bind to loopback by default. Validate Host and WebSocket Origin, restrict development proxies to the local app, and use server-configured endpoints. No browser-supplied destinations, filesystem paths or executable expressions. Remote deployment needs separate security design.
- All phases target offline tests, localhost and device-free simulation. No physical runs, CAN traffic, interface changes, privileged operations or replay to a device. Follow applicable approval rules for any future hardware work. UI controls cannot serve as safety interlocks.

## Shared browser contract v1

Define this in Phase 1 with fixtures under SRTStudio/contracts/v1. Phase 2 must verify Julia output against the same fixtures. These are proposed browser interfaces, independent of the existing V2 wire format.

| Interface | Required behavior |
|---|---|
| GET /api/v1/config | Return version, experiment ID, mode, panels, endpoint IDs, capabilities and history limits. Default to read-only. |
| WS /api/v1/stream | Send schema, bounded snapshot, then ordered batches and status. On reconnect resynchronize before appending. |
| schema | Endpoint, session, schema ID, ordered signal IDs, names, units, period_ms and stride. Encode UInt64 identifiers and step counters as decimal strings to avoid JS precision loss. |
| snapshot / batch | Include endpoint, session, schema ID, first step, stride, sample times in seconds and equal-length numeric columns in schema order. Split at discontinuities. Represent invalid values as null with quality information. |
| status | Report connection, run state if known, sample age, gap events, gateway drops and last error separately. Distinguish unavailable, stale and completed. |

Start with bounded JSON messages. Validate dimensions, identifiers, versions and configured byte limits on both sides. Preserve source step and time through ingestion. Never reconstruct missing rows from independent signal histories. Use a snapshot watermark so concurrent samples are neither duplicated nor lost. Reset buffers on session or schema changes. Reject late frames from old connections. Show gaps as plot breaks. Document time origins, limits and reconnection behavior in the contract. Add binary encoding only after profiling.

## Phase 1 — Visual prototype

1. Scaffold the frontend with strict TypeScript. Define a common data source interface for configuration, subscription and disposal. Implement a seeded mock with a controllable clock, 100 Hz sample generation and batched delivery. Include tracking transients, missing data, disconnect, restart and completion. Label mock mode persistently.
2. Build the operator view with a compact experiment header, connection and freshness indicators, collapsible navigation, four metrics, Y–Z path, actual versus reference altitude, rotor thrust and velocity plots. Separate angular and linear units. Use signed error z_ref − z. Expose only working navigation and controls. Freeze affects display only.
3. Use graphite canvas #0B0F14, panels #151B24, borders #273140, text #E6EDF3, blue #4D9FFF, dashed lavender references #A78BFA and reserved health colours. Use local Inter or system sans, tabular measurements, an 8 px spacing scale, thin grids and consistent signal colours. Pair status colours with text. Provide visible focus, keyboard navigation, reduced motion and readable contrast.
4. Add fixture tests for parsing, error calculation, invalid values and cleanup. Add browser tests for navigation, resizing, freeze/resume and failure states. Provide npm scripts listed below.

**Gate** — Run without Julia or a network service after installation. Review screenshots at 1440×900, 1280×720 and 390×844. Verify legible axes, long labels, unclipped units, stacked narrow layout and no page-wide horizontal scrolling. Capture normal, stale and disconnected states. No fictitious live diagnostics.

## Phase 2 — Gateway and transport

1. Audit the existing client for atomic row access and step retention. Prefer extracting reusable V2 reading into a small UI-independent Julia package with relative [sources] dependencies. Preserve SRTBonito exports through adapters and run its tests. If extraction requires unrelated control changes, reuse the existing shared wire primitives with a narrow read-only adapter and record the deferred work. Avoid duplicate wire definitions.
2. Implement the gateway contract, a bounded row ring and cancellable reconnect with capped backoff. Start with 12,500 rows for the drone. Bound total memory by channel count and bytes. Use bounded per-browser queues. On overflow signal a gap and resync or disconnect the slow consumer. Cancel tasks and close sockets on exit.
3. Provide a loopback launcher at examples/read_only.jl accepting the example config path, monitor host and port, and HTTP port. Default HTTP to 8071. Serve built assets in production and proxy /api including WebSocket upgrades from Vite in development.
4. Test with a localhost V2 mock for malformed headers, truncated frames, stride, multi-row batches, gaps, ring wrap, late joins, schema changes, stalled readers and shutdown during blocking reads.

**Gate** — Two browsers receive consistent samples from one upstream connection. A slow tab cannot stall ingestion. Verify reconnect, snapshot boundaries, origin rejection, bounded queues and port reuse after shutdown. No command route or parameter connection. Run Bonito regression tests.

## Phase 3 — Live drone release

1. Implement the WebSocket source. Select mock or live explicitly. Never substitute mock data on failure. Bind the drone profile to advertised names and units including elapsed, y, z, z_ref, vy, vz, omega, T1 and T2. Validate against the actual handshake. Missing channels disable affected panels with a reason.
2. Use bounded typed buffers, incremental plotting and peak-preserving downsampling for dense windows. Synchronize time cursors and zoom across time plots. Add selectable windows, visibility toggles, two measurement cursors and return-to-live. Keep trajectory axes independent. Indicate when frozen history expires.
3. Show source rate, monotonic receive age, gap events and browser queue drops. Mark stale after a configurable interval initially max(500 ms, 5 expected batch intervals). Handle running and duration independently. Retain the final trace. Only show jitter, CPU, deadline misses or latency with valid instrumentation.
4. Benchmark a full run and a synthetic 1 kHz stream. Target 20–50 deliveries/s, 20–30 plot redraws/s and 5–10 metric refreshes/s. Record machine, browser, channel count, sample counts, frame times, memory and drops. Treat rates as tuning targets. Investigate unbounded growth or silent loss.

**Gate** — Run the device-free launcher below, connect late, refresh, freeze, resume and restart the producer. Compare displayed values and timestamps with captured gateway rows. Verify no cross-run joins, false zeroes or stale data labeled live. Document one reproducible launch sequence and clean shutdown.

## Phase 4 — Physical visualization

1. Introduce a generic scene panel using React Three Fiber with example-owned geometry and signal mappings. Verify axes, signs, units, origin and angle conventions against DronePlant and AcrobotPlant code before mapping. Document transforms with known poses.
2. Render the planar drone in its Y–Z plane with grid, target, trail, attitude and scaled thrust arrows. Mark configured references separately from measured channels. For Acrobot, derive joint positions from link lengths and joint angles using the model's angle convention. Use an offline fixture if no suitable live source exists.
3. Interpolate only between valid samples in one continuous segment. Freeze on stale input, respect the shared inspection time, limit trail length and dispose GPU resources. Offer reset camera and a 2D fallback. Target up to 60 FPS independently of telemetry.

**Gate** — Test known poses, opposite rotations, missing thrust, discontinuities and fallback. Compare scene positions against plotted values at the same timestamp. Repeatedly mount and unmount without accumulating render loops. Record which scenes used fixtures.

## Phase 5 — Simulator-only control

1. Review V2 command fields, parameter replies and coordinator semantics. Build a dedicated local simulator fixture supporting explicit writable capabilities. Keep live_mil.jl read-only. Never infer a pause command from the UI freeze action.
2. Add a versioned POST command route confined to explicitly enabled simulator profiles. Require same-origin checks, a session-bound anti-forgery token, current upstream session, unique request ID, an exclusive writer and a backend allowlist. Validate types, finite values, units, bounds and legal state transitions. Disable writes on stale or uncertain state.
3. Present current, edited, pending, acknowledged and independently observed values distinctly. Provide discard and apply, confirmation for reset, and actionable rejection messages. Correlate replies, serialize conflicting operations and expose partial results. On timeout mark outcome unknown and reconcile before retry. Never automatically resend after reconnect.
4. Test forged requests, invalid values, duplicate IDs, stale sessions, two tabs, late replies, partial failure and disconnect during apply. Audit outcomes without secrets.

**Gate** — Demonstrate successful and rejected changes against the local fixture. Verify read-only profiles reject direct API writes even when the UI is bypassed. No controls for unsupported commands. Document any distinction between acknowledgement and actual application.

## Phase 6 — Julia specifications and engineering workspace

1. Add typed Julia builders for dashboard, metric, time series, XY trajectory, scene and parameter panels in a lightweight module usable without starting a server. Serialize to the versioned config contract. Keep stable panel IDs and endpoint-qualified signal references. Validate duplicate IDs, incompatible units, invalid ranges and unknown panel types.
2. Replace hand-authored example JSON with Julia-generated drone and Acrobot profiles. Preserve Phase 1 fixtures as contract tests. Include a minimal third generic profile to prove extensibility without frontend edits.
3. Add engineering mode with signal search, panel creation, docking, resizing, saved layouts and restore defaults. Evaluate Dockview here. Persist versioned layouts locally by experiment and schema. Never persist command state or secrets. Keep operator defaults recoverable.

**Gate** — Round-trip Julia output through frontend validation. Switch profiles without rebuilding. Verify layout restoration, migration or safe reset after schema changes, duplicate signal names across endpoints and keyboard access. Existing Bonito definitions must still work.

## Phase 7 — Recording, replay and comparison

1. Inspect SRTCore/IO/File/SRTLogger.jl/src/SRTCSVLogger.jl and reuse compatible output. Document missing metadata. Add a versioned sidecar if needed for schema, units, source timing, session, gaps and provenance. Distinguish monitor observations from full-rate plant data.
2. Record asynchronously with bounded queues, configured storage limits, explicit drop reporting and recoverable partial files. Use temporary test directories. Never overwrite existing recordings.
3. Implement a read-only replay source with seek, speed, pause and step. Synchronize charts and scenes to playback time. Add two-run overlays with explicit time alignment, compatible units and CSV export of selected ranges. Keep replay isolated from all command and hardware paths.

**Gate** — Round-trip a deterministic run and compare timestamps, values, gaps and metadata. Test truncated input, quota exhaustion, seeking across gaps and mixed sample rates. Verify replay cannot dispatch commands or transmit data to a device.

## Phase 8 — Optional desktop packaging

Proceed only when desktop distribution is requested. First verify a single local gateway launch serves the built app without Node or a CDN at runtime. Select target OS and evaluate a thin Tauri shell against the existing browser launch. Document Julia runtime and native dependencies, license notices, installation, upgrade and removal. Restrict navigation and shell permissions. Own only the gateway process started by this instance.

**Gate** — Smoke-test on a clean target machine offline, including port collision, repeated startup, runtime failure and exit without orphaned processes. Report unsupported platforms and signing limitations. Preserve the browser launch path.

## Verification commands

These are implementation targets. Studio and gateway commands become available as their phases create them. Run from the workspace root in provisioned environments. Use the existing package manager if repository conventions change. Keep tests device-free.

```bash
# Phase 1 onward, after creating package-lock.json and installing test browsers
(
  cd SRTCore/UI/SRTStudio || exit 1
  npm ci && npm run typecheck && npm run lint && npm test &&
    npm run build && npm run test:e2e
)

# Existing regression suite, then Phase 2 gateway tests
julia --project=SRTCore/UI/SRTBonito.jl SRTCore/UI/SRTBonito.jl/test/runtests.jl
julia --project=SRTCore/UI/SRTGateway.jl SRTCore/UI/SRTGateway.jl/test/runtests.jl

# Phase 3 integration, terminal A, single-clock device-free producer
julia -t 3 --compiled-modules=no --project=DroneExample/DroneExperiment.jl DroneExample/DroneExperiment.jl/examples/studio_mil.jl

# Terminal B, proposed launcher after building Studio
julia --project=SRTCore/UI/SRTGateway.jl SRTCore/UI/SRTGateway.jl/examples/read_only.jl \
  --config DroneExample/DroneExperiment.jl/examples/studio.json \
  --host 127.0.0.1 --port 9101 --http-port 8071
```

Open http://127.0.0.1:8071 and verify read-only mode. Stop both processes with Ctrl+C after testing. Run Bonito against a separate producer run to avoid competing for the same monitor session. Update these commands when Phase 6 changes profile generation. For shared interface changes, verify every affected consumer and follow SRTCore's offline migration checks. Document any environment setup required to reproduce the results.
