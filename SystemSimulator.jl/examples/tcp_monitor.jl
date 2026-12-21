"""
Synthetic TCP monitor demo. From SystemSimulator.jl run
    julia --threads=4 --project=. examples/tcp_monitor.jl
Then run the client in a second terminal within 60 seconds
    python3 examples/tcp_monitor.py

Two 100 ms samples travel in each full batch on 9001. Port 9000 accepts
acknowledged patches to Kp and setpoint. The listener binds all interfaces.
Use only on an isolated trusted network.
"""


import SystemSimulator as SS

# ---------------------------------------------------------------------------
# A minimal "virtual" IO (no real CAN needed for this demo)
# ---------------------------------------------------------------------------
mutable struct VirtualIO <: SS.AbstractIO
    closed::Bool
end
VirtualIO() = VirtualIO(false)
SS.read_raw(io::VirtualIO) = (io.closed ? nothing : (sleep(0.01); nothing))
SS.decode_raw!(::VirtualIO, _, ::AbstractDict{String,Float64})::Bool = false
SS.encode_raw(::VirtualIO, ::AbstractDict{String,<:Real})::Vector{Any} = Any[]
SS.write_raw(::VirtualIO, _)::Nothing = nothing
SS.input_signal_names(::VirtualIO)::Vector{String} = String[]
SS.output_signal_names(::VirtualIO)::Vector{String} = String[]
Base.close(io::VirtualIO)::Nothing = (io.closed = true; nothing)

# ---------------------------------------------------------------------------
# System — params are tunable from GUI via TcpMonitor
# ---------------------------------------------------------------------------
mutable struct DemoSystem <: SS.AbstractSystem
    param_names::Vector{String}
    initial_values::Dict{String,Float64}
    time::Float64
end

DemoSystem() = DemoSystem(
    ["Kp", "setpoint"],
    Dict{String,Float64}("Kp" => 1.0, "setpoint" => 0.0),
    0.0,
)

SS.parameter_names(ctrl::DemoSystem) = copy(ctrl.param_names)
SS.monitor_parameter_names(ctrl::DemoSystem) = copy(ctrl.param_names)

function SS.initialize_parameters!(ctrl::DemoSystem, params)
    for name in ctrl.param_names
        params[name] = ctrl.initial_values[name]
    end
    return nothing
end

function SS.control_step!(ctrl::DemoSystem, _inputs, _outputs, _params, dt)
    ctrl.time += dt
    return nothing
end

# ---------------------------------------------------------------------------
# System configuration — MonitorConfig is part of SystemConfig (like logfile)
# ---------------------------------------------------------------------------
cfg = SS.SystemConfig(
    100,   # 100 ms control period
    [SS.IOConfig(:virtual, VirtualIO(), 16, SS.IO_MODE_READONLY)],
    joinpath(@__DIR__, "tcp_log.csv"),
    SS.MonitorConfig("0.0.0.0", 9000, 9001; batch_size=2),   # param_port, stream_port
)

# ---------------------------------------------------------------------------
# Run — monitor starts/stops with the runtime (like the logger)
# ---------------------------------------------------------------------------
sf = SS.StopSignal()
ctrl = DemoSystem()
runtime = SS.SystemRuntime(cfg, sf, ctrl)

@info "Starting TCP monitor example" param_port = 9000 stream_port = 9001
@info "Params the GUI can tune:" keys = SS.signal_names(runtime.params)
@info "Signals streamed to GUI:" keys = runtime.monitor.out_names

SS.start!(runtime)

RUN_SECONDS = 60.0
@info "Running for $(RUN_SECONDS)s — press Ctrl+C to stop early"
try
    sleep(RUN_SECONDS)
catch e
    e isa InterruptException || rethrow(e)
end

@info "Stopping" steps = runtime.step_count[] timestamp = runtime.timestamp
SS.request_stop!(runtime.stop_signal)
SS.stop!(runtime)
