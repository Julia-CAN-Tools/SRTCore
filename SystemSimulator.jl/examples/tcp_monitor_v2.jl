# Local synthetic system. No CAN devices, drivers or actuators.
import SystemSimulator as SS

struct NoDevice <: SS.AbstractIO end
mutable struct CounterDemo <: SS.AbstractSystem
    lifecycle::SS.SystemLifecycle
    slots::Union{Nothing,SS.LifecycleSlots}
end

SS.parameter_names(::CounterDemo) = ["gain","offset","start_cmd","stop_cmd","reset",
    "mode","running","elapsed","duration","count","resets"]
SS.monitor_parameter_names(s::CounterDemo) = SS.parameter_names(s)[1:6]
function SS.initialize_parameters!(::CounterDemo,p)
    p["gain"] = 1.0
    p["duration"] = 60.0
end
function SS.bind!(s::CounterDemo,r)
    s.slots = SS.bind_lifecycle(r.params)
end
SS.valid_monitor_parameters(::CounterDemo,p) = p.values[1] + p.values[2] <= 10
function SS.control_step!(s::CounterDemo,inputs,outputs,p,dt)
    SS.update_lifecycle!(s.lifecycle,p,s.slots,dt)
    if p.values[5] == 1
        p.values[10] = 0
        p.values[11] += 1
    elseif s.lifecycle.active
        direction = p.values[6] == 0 ? 1 : -1
        p.values[10] += direction * p.values[1] + p.values[2]
    end
    return nothing
end

function demo_runtime(in_port=9400, out_port=9401)
    monitor = SS.MonitorConfig("127.0.0.1",in_port,out_port;
        batch_size=20, queue_capacity=256,
        metadata=Dict("gain" => (min=0.0,max=10.0,group="Counter"),
                      "offset" => (min=-5.0,max=5.0,group="Counter"),
                      "mode" => (min=0,max=1), "elapsed" => (unit="s",)))
    config = SS.SystemConfig(1, SS.IOConfig{NoDevice}[], tempname(), monitor)
    return SS.SystemRuntime(config,SS.StopSignal(),CounterDemo(SS.SystemLifecycle(),nothing))
end

if abspath(PROGRAM_FILE) == @__FILE__
    runtime = demo_runtime()
    SS.start!(runtime)
    try
        sleep(60)
    finally
        SS.stop!(runtime)
        println(SS.monitor_stats(runtime.monitor))
        rm(runtime.config.logfile; force=true)
    end
end
