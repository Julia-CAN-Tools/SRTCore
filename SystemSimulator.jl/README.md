# SystemSimulator.jl

`SystemSimulator.jl` is a deterministic multi-threaded runtime for control loops over
multiple bidirectional IO transports such as CAN.

The runtime is now schema-driven and performance-oriented:

- systems operate on dense `SignalBuffer` storage
- signal names are resolved to integer slots during `bind!`
- the steady-state control path uses `control_step!`
- runtime-owned parameters replace the old `Dict`-based callback contract

## Package Layout

- `src/Interfaces/` defines the `AbstractSystem` and `AbstractIO` contracts.
- `src/Runtime/` owns configuration, runtime state, data flow, and execution loops.
- `src/Signals/` contains schema-driven signal storage.
- `src/Concurrency/` contains the stop signal and single-producer/single-consumer queue.
- `src/Lifecycle/` contains the reusable system lifecycle helper.

Concrete CAN, TCP monitor, and CSV logging implementations live under the shared
`SRTCore/IO/` hierarchy.

## Running

```bash
cd SystemSimulator.jl
julia --threads=auto --project=. test/runtests.jl
```

## Core API

Define a system by implementing these hooks on your `AbstractSystem` subtype:

```julia
import SystemSimulator as SS

mutable struct MySystem <: SS.AbstractSystem
    input_slot::Int
    output_slot::Int
    gain_slot::Int
end

MySystem() = MySystem(0, 0, 0)

SS.parameter_names(::MySystem) = ["gain"]

function SS.initialize_parameters!(sys::MySystem, params)
    params["gain"] = 1.0
    return nothing
end

function SS.bind!(sys::MySystem, runtime)
    sys.input_slot = SS.signal_slot(runtime.inputs, "can_rx.EngineSpeed")
    sys.output_slot = SS.signal_slot(runtime.outputs, "can_tx.DesiredTorque")
    sys.gain_slot = SS.signal_slot(runtime.params, "gain")
    return nothing
end

function SS.control_step!(sys::MySystem, inputs, outputs, params, dt)
    outputs[sys.output_slot] = params[sys.gain_slot] * inputs[sys.input_slot]
    return nothing
end
```

Build the runtime and start it:

```julia
rx_io = SS.CanIO(driver_rx, rx_messages, typeof(rx_messages[1])[])
tx_io = SS.CanIO(driver_tx, typeof(tx_messages[1])[], tx_messages)

cfg = SS.SystemConfig(
    10,
    [
        SS.IOConfig(:can_rx, rx_io, 256, SS.IO_MODE_READONLY),
        SS.IOConfig(:can_tx, tx_io, 256, SS.IO_MODE_WRITEONLY),
    ],
    "log.csv",
)

runtime = SS.SystemRuntime(cfg, SS.StopSignal(), MySystem())
SS.start!(runtime)
sleep(5.0)
SS.request_stop!(runtime.stop_signal)
SS.stop!(runtime)
```

## Signal Access

Use names only during setup:

```julia
slot = SS.signal_slot(runtime.inputs, "can_rx.EngineSpeed")
```

Use integer slots inside `control_step!`:

```julia
value = inputs[slot]
outputs[out_slot] = value
```

`SignalBuffer` still supports name-based access for setup, tests, and debugging:

```julia
runtime.params["gain"] = 2.0
```

## Parameters and Monitor Input

Parameters live in `runtime.params`. Systems can opt into monitor input by overriding:

```julia
SS.monitor_parameter_names(::MySystem) = ["gain"]
```

If not overridden, monitor input uses `parameter_names(system)`.

## Lifecycle Helper

`SystemLifecycle` is still available, but the fast path uses cached lifecycle slots:

```julia
mutable struct MyTimedSystem <: SS.AbstractSystem
    lifecycle::SS.SystemLifecycle
    lifecycle_slots::Union{SS.LifecycleSlots,Nothing}
end

function SS.bind!(sys::MyTimedSystem, runtime)
    sys.lifecycle_slots = SS.bind_lifecycle(runtime.params)
end

function SS.control_step!(sys::MyTimedSystem, inputs, outputs, params, dt)
    event = SS.update_lifecycle!(sys.lifecycle, params, sys.lifecycle_slots, dt)
    return nothing
end
```

## IO Interface

Custom IO types subtype `AbstractIO` and implement:

- `read_raw`
- `decode_raw!`
- `encode_and_write!` or `encode_raw` + `write_raw`
- `input_signal_names`
- `output_signal_names`

The runtime passes named adapters at the IO boundary, so custom backends can still decode
and encode by signal name without changing the hot system API.

## TcpMonitor

`TcpMonitor` is configured through `MonitorConfig` on `SystemConfig`.

- input port: accepts indexed parameter patches and lifecycle commands, then replies with a status
- output port: streams `Time`, inputs, outputs, and params in logger-column order

See [examples/tcp_monitor.jl](examples/tcp_monitor.jl) for a minimal runnable example.

## Monitor handoff and timing

Only the control loop produces telemetry and only the TCP writer consumes it.
In latest-value mode, three preallocated vectors start in slots 1 (producer), 2 (middle), and 3
(writer). The middle slot index and a fresh bit share one atomic word. A
producer finishes writing before exchanging its slot for the middle slot,
setting fresh. A writer that sees fresh exchanges its previous slot for the
middle slot, clearing fresh. Only the writer can clear fresh, so a concurrent
publish between its check and exchange simply supplies a newer sample.
Each atomic exchange has acquire/release ordering. It publishes completed
stores and acquires exclusive use of the returned slot. Neither side uses its
former slot after exchange. The writer keeps ownership through the synchronous
socket write. No retry or reader acknowledgement is needed. Wakeups can
coalesce because the atomic word retains freshness independently.

The reader queues bounded requests. The control loop processes at most one
per step and validates the entire proposed change before applying it.
A throwing callback may have mutated model state, so the runtime requests
stop and propagates the error. The owner must still call `stop!` for cleanup.
Callbacks run on the control thread and must fit the remaining cycle budget.
Use the logger for full-rate data. Telemetry has no delivery acknowledgement.

Set the optional interval with
`MonitorConfig("127.0.0.1", 9100, 9101; publish_period_ms=20)`. The default
of zero publishes every eligible step. Other values round up to a whole
number of simulation steps. A new viewer receives the next eligible sample
immediately. Logging cadence and input processing are independent.

Call `monitor_stats(runtime.monitor)` outside the control loop when a monitor
is configured. The cumulative counters are read independently.

| Counter | Meaning |
| --- | --- |
| `published` | Samples published to the middle slot or batch ring |
| `overwritten` | Unclaimed frames replaced by newer publications |
| `disconnected` | Steps skipped while a configured output has no active viewer |
| `decimated` | Steps skipped to respect the requested interval |
| `sent` | Samples written locally, without confirmation from the peer |
| `dropped` | Samples discarded because the batch ring was full |
| `queue_full` | Requests rejected because the control queue was full |

A frame being written, a disconnect, or a session change can leave a difference
between publication and send counts. An input-only monitor can still report control queue saturation.

Run `julia --threads=4 --project=. benchmark/monitor.jl` from this package
for a synthetic loopback comparison. The four values in each timing tuple
are the median, p99, p99.9 and maximum. Cycle work includes mock signal
processing and logger submission. Jitter is the absolute deviation of adjacent
start times from one millisecond. The threaded allocation counter includes
other tasks. The isolated handoff tests check the control path separately.

## Protocol v2 telemetry and commands

See the [wire specification](../IO/TCP/V2.md) for framing and limits. Start
the synthetic loopback example from the SRTCore root with four threads.
The integrated test uses ephemeral ports and opens two consecutive sessions.

```bash
python3 IO/TCP/fixtures/decode.py
julia --threads=4 --project=UI/SRTBonito.jl IO/TCP/fixtures/loopback.jl
```

For two terminals, run the server first and start the client within 60 seconds.

```bash
julia --threads=4 --project=SystemSimulator.jl SystemSimulator.jl/examples/tcp_monitor_v2.jl
julia --project=UI/SRTBonito.jl UI/SRTBonito.jl/examples/tcp_monitor_v2.jl
```

Upgrade both endpoints together. Only protocol 2 is supported. Remove the
version keyword from MonitorConfig, TcpClient and AppConfig. The demo uses
9400 for control and 9401 for telemetry. Reconnect
both peers after schema changes. V2 adds no authentication or encryption.

- Leave `batch_size=1` for latest-value output. Set `publish_period_ms` to
  decimate. A per-signal `average=true` applies a block mean before sampling.
  This simple filter has limited alias rejection. Use an appropriate upstream
  low-pass filter for demanding waveform measurements.
- Use `batch_size=20` at a 1 ms period for 20 contiguous samples per full
  frame. The bounded ring holds `queue_capacity` samples. On overflow the
  newest is discarded. Read `monitor_stats(mon).dropped` and
  `stream_info(client).gaps` outside the loop. Gaps count discontinuities.
  Logging still receives every control step.
- Define `monitor_parameter_names` to restrict writable slots. Optional
  `metadata=Dict("gain" => (min=0.0,max=10.0,unit="V",group="Inputs"))`
  sets inclusive limits. Unspecified limits are open. Validate combined
  constraints in the bounded, side-effect-free `valid_monitor_parameters`
  hook. V2 checks a scratch copy of the latest runtime values on the control
  task so consecutive partial edits compose. Never perform I/O in this hook.
- Use `send_params!(client, Dict("gain"=>2.0))` for a patch. The reserved
  parameter names `start_cmd`, `stop_cmd`, `reset` and `mode` enable
  `send_command!(client, :start)`, `:stop`, `:reset` and `:mode` with a
  numeric argument. Models consume those slots in their normal control step.
  Buttons issue commands independently of sliders. A mode widget uses key
  `mode`. A custom builder must produce writable numeric fields.
- Commands and patches share a FIFO of `command_capacity` entries. At most
  one executes per cycle. Monitor `queue_full` for rejected requests. The
  client waits up to five seconds for an acknowledgement after writing.
  A false result can mean rejection or an unknown outcome after transport
  failure. Check state before retrying. The stop command is cooperative.
  Independent emergency stopping is required for physical systems.

## Optional coordinated lifecycle

Use `SystemLifecycle(coordinated=true)` and call `bind_experiment!(lc, runtime)`
during binding. Alongside the usual start and stop counters, duration, running
and elapsed fields, declare `reset`, `requested_id`, `experiment_id`, `ready`,
`faulted` and `experiment_state`. Expose only the command fields, duration
and requested ID for lifecycle writes. A reset latches the requested ID and
returns `:prepared`. Restore model state and safe outputs in this same step,
before the monitor publishes readiness. Start requires a positive matching
ID. Call `fault_lifecycle!` and set safe outputs on model faults. A lost
control session also ends the run once the monitor detects the disconnect.
State codes are Idle (0), Ready (1), Running (2), Finished (3), Faulted (4).
