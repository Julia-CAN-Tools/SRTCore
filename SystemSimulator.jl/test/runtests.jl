using Test, SystemSimulator

struct Gain <: AbstractSystem end
SystemSimulator.parameter_names(::Gain) = ["gain"]
SystemSimulator.initialize_parameters!(::Gain,p) = (p[1]=1.; nothing)
SystemSimulator.valid_monitor_parameters(::Gain,p) = p[1] > 0
SystemSimulator.parameters_updated!(::Gain,p) = p[1] == 13 ? error("apply failure") : nothing
SystemSimulator.control_step!(::Gain,x,y,p,dt) = (y[1]=x[1]*p[1]; nothing)
const registry = SignalRegistry([SignalGroup(:x,:source,["x"],["m"]),
    SignalGroup(:u,:control,["u"],["N"]),SignalGroup(:p,:control,["gain"],["N/m"])])
function cycle(rt)
    tick!(rt,0,0.)
    nothing
end

@testset "tick boundaries" begin
    b = LocalSignalBus(registry)
    w = bind_writer(b,:x,:source)
    x = SignalBuffer(w)
    x[1] = 3
    publish!(w,x,0,0.)
    rt = SimulationRuntime(Gain(),b,:control,(:x,),:u,0.01;parameter_group=:p,capacity=1)
    @test tick!(rt,0,0.) == INVALID
    start = Request(b.session,:control,1,:start)
    submit!(rt,start)
    @test submit!(rt,Request(b.session,:control,2,:stop)) == :full
    @test tick!(rt,0,0.) == SNAPSHOT_OK
    @test acknowledge(start) == :applied
    @test rt.outputs[1] == 3
    cycle(rt)
    @test (@allocated cycle(rt)) == 0
    @test submit!(rt,Request(b.session+1,:control,2,:stop)) == :rejected
    for (id,gain,status) in ((2,-1.,:rejected),(3,2.,:applied),(3,5.,:applied))
        req = Request(b.session,:control,id,:parameters,[1=>gain])
        submit!(rt,req)
        @test tick!(rt,0,0.) == SNAPSHOT_OK
        @test acknowledge(req) == status
        @test rt.outputs[1] == (id == 2 ? 3 : 6)
    end
    # A fresh sample survives a different release number. Once its age
    # exceeds the limit the runtime must stop using it, even if unchanged.
    @test tick!(rt,1,0.01) == SNAPSHOT_OK
    first(rt.bindings).reader.max_age = UInt64(0)
    @test tick!(rt,2,0.02) == STALE
    @test rt.outputs[1] == 0
    bad = Request(b.session,:control,4,:parameters,[1=>13.])
    submit!(rt,bad)
    @test tick!(rt,3,0.03) == INVALID
    @test acknowledge(bad) == :fault && rt.fault
    @test rt.params[1] == 2
end

@testset "ordered command and acknowledgement" begin
    b = LocalSignalBus(SignalRegistry((registry.groups...,command_groups(:control,["gain"])...)))
    rt = SimulationRuntime(Gain(),b,:control,(:x,),:u,0.01;parameter_group=:p)
    port = RemoteControl(rt;max_age_ns=typemax(UInt64))
    w = bind_writer(b,:x,:source)
    x = SignalBuffer(w)
    publish!(w,x,0,0.)
    client = CommandClient(b,:control)
    @test issue!(client,:start) == :pending
    @test issue!(client,:start) == :full
    remote_tick!(rt,port,0,0.)
    @test poll_ack!(client) == :applied && rt.active
    @test issue!(client,:parameters,[1=>3.]) == :pending
    publish!(w,x,1,0.01)
    remote_tick!(rt,port,1,0.01)
    @test wait_ack!(client,1.) == :applied && rt.params[1] == 3
    @test issue!(client,:stop) == :pending
    remote_tick!(rt,port,2,0.02)
    @test poll_ack!(client) == :applied && !rt.active
end

module LocalTests
include("Signals/runtests.jl")
end
@testset "periodic releases" begin
    seen = UInt64[]
    run_periodic!(() -> length(seen)==3,UInt64(100_000)) do k,now
        push!(seen,k)
    end
    @test all(diff(seen) .> 0)
end

module SharedTests
if Sys.islinux() && Sys.WORD_SIZE == 64 && ENDIAN_BOM == 0x04030201
    include("Communication/runtests.jl")
end
end

@testset "independent model loop" begin
    bus = LocalSignalBus(registry;capacity=16)
    output = bind_writer(bus,:x,:source)
    input = SignalBuffer(output)
    input[1] = 4.0
    # The source step deliberately differs from the model release index.
    publish!(output,input,99,0.)
    rt = SimulationRuntime(Gain(),bus,:control,(:x,),:u,0.001)
    submit!(rt,Request(bus.session,:control,1,:start))
    reader = bind_reader(bus,:u)
    sample = SignalBuffer(reader)
    reads = Ref(0)
    function done()
        result = read_snapshot!(sample,reader)
        if result.status == SNAPSHOT_OK
            @test sample[1] == 4.0
            reads[] += 1
        end
        reads[] >= 3
    end
    SystemSimulator.run!(rt;stop=done)
    @test reads[] == 3
    @test read_snapshot!(sample,reader).status == INVALID
    @test !rt.active
end
if Sys.islinux() && Sys.WORD_SIZE == 64 && ENDIAN_BOM == 0x04030201
    include("Communication/control.jl")
end
