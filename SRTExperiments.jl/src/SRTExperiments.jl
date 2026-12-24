module SRTExperiments
using SystemSimulator
import SRTLogger, SRTMonitor, SRTCANGateway
export with_telemetry, offline_can, experiment_clock, run_experiment
include("Telemetry.jl")
include("OfflineCAN.jl")
include("Deployment.jl")

"""
    experiment_clock(duration, dt; policy)

Build simulation times in seconds from zero using positive finite duration and dt.
Use :range for Julia endpoint-range semantics, or :floor for exactly
floor(Int, duration/dt)+1 samples. The last time need not equal duration when the
interval is not divisible by dt. Reject unknown policies with ArgumentError.
"""
function experiment_clock(duration, dt; policy)
    isfinite(duration) && duration > 0 && isfinite(dt) && dt > 0 || throw(ArgumentError("time"))
    policy == :range && return collect(0.:Float64(dt):Float64(duration))
    policy == :floor && return collect(range(0.;step=Float64(dt),length=floor(Int,duration/dt)+1))
    throw(ArgumentError("clock policy must be :range or :floor"))
end

"""
Dispatch a configured finite experiment to MIL, SIL or offline CAN with optional telemetry.
Pass explicit clock, timestep, CAN catalogs and limits; return the underlying runner result
and reject live deployment modes.
"""
function run_experiment(registry, clock, settings, make_plant, make_controller, entry;
                        mode, dt, logdir, state_catalog, command_catalog, limits, can_dt,
                        timeout=60., logfile=nothing, monitor_port=0)
    mode in (:mil,:sil,:offline_can) || throw(ArgumentError("expected :mil, :sil or :offline_can; use independent deployment for live CAN"))
    with_telemetry(registry,clock,dt,logdir;logfile,monitor_port) do telemetry
        if mode == :offline_can
            return offline_can(registry,clock,settings,make_plant,make_controller,
                               state_catalog,command_catalog,limits;can_dt,telemetry)
        end
        lockstep(registry,clock,settings,make_plant,make_controller,entry;mode,timeout,telemetry)
    end
end
end
