# Run from SRTCore with the SRTBonito project. Uses ephemeral loopback ports.
using Sockets
push!(LOAD_PATH,abspath(joinpath(@__DIR__,"../../../SystemSimulator.jl")))
include("../../../SystemSimulator.jl/examples/tcp_monitor_v2.jl")
include("../../../UI/SRTBonito.jl/examples/tcp_monitor_v2.jl")
function loopback()
    a,b = listen(ip"127.0.0.1",0),listen(ip"127.0.0.1",0)
    ports = Int.(last.(getsockname.((a,b))))
    close(a)
    close(b)
    r = demo_runtime(ports...)
    SS.start!(r)
    try
        exercise_demo(ports...)
        exercise_demo(ports...)
    finally
        SS.stop!(r)
        rm(r.config.logfile; force=true)
    end
end
loopback()
