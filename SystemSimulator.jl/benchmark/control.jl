# Run with the SystemSimulator project after running deps/build.jl.
using SystemSimulator

struct Probe <: AbstractSystem end
SystemSimulator.parameter_names(::Probe) = ["gain"]
SystemSimulator.initialize_parameters!(::Probe,p) = (p[1] = 1.; nothing)
SystemSimulator.control_step!(::Probe,x,y,p,dt) = (y[1] = x[1]*p[1]; nothing)

function summary_ns(name,x)
    sort!(x)
    stats = [Int(x[clamp(ceil(Int,q*length(x)),1,end)]) for q in (0.5,0.95,0.99,1.)]
    println(name," ns p50/p95/p99/max ",stats)
end

function sample!(rt,client,port,w,x,k)
    t = k*0.01
    publish!(w,x,k,t) == SNAPSHOT_OK || error("input")
    issue!(client,:parameters,(1=>2.,)) == :pending || error("queue")
    remote_tick!(rt,port,k,t) == SNAPSHOT_OK || error("tick")
    poll_ack!(client) == :applied || error("ack")
    nothing
end

function profile_bus(bus)
    try
        rt = SimulationRuntime(Probe(),bus,:model,(:input,),:output,0.01)
        client = CommandClient(bus,:model)
        port = RemoteControl(rt;max_age_ns=typemax(UInt64))
        w = bind_writer(bus,:input,:source)
        x = SignalBuffer(w)
        issue!(client,:start)
        publish!(w,x,0,0.)
        remote_tick!(rt,port,0,0.)
        poll_ack!(client) == :applied || error("startup")
        sample!(rt,client,port,w,x,1)
        times = zeros(UInt64,10000)
        bytes = @allocated for i in eachindex(times)
            start = monotonic_ns()
            sample!(rt,client,port,w,x,i+1)
            times[i] = monotonic_ns()-start
        end
        println(typeof(bus)," steady-state bytes ",bytes)
        summary_ns("input through owner ack",times)
    finally
        close!(bus)
    end
end

function timing(n)
    times = zeros(UInt64,n)
    count = Ref(0)
    period = UInt64(10_000_000)
    epoch = monotonic_ns()+period
    result = run_periodic!(() -> count[] >= n,period;epoch) do k,now
        count[] += 1
        times[count[]] = now-(epoch+k*period)
    end
    n > 1 || return
    summary_ns("scheduler release lateness",times)
    println("skipped periods ",result.missed)
end

registry = SignalRegistry((SignalGroup(:input,:source,["x"],["1"]),
                           SignalGroup(:output,:model,["y"],["1"]),
                           command_groups(:model,["gain"])...))
# Include staging for start, warmup and the timed requests.
profile_bus(ControlBus(registry;capacity=10_002))
timing(1)
timing(200)
