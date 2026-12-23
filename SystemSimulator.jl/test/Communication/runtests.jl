using SystemSimulator
include("../Signals/conformance.jl")
suite(SharedMemoryBus(registry;capacity=2))
b = SharedMemoryBus(registry)
try
    @test_throws ErrorException attach_bus(b.path,registry,b.session+1)
    peer = attach_bus(b.path,registry,b.session)
    child = """
    using SystemSimulator
    r = SignalRegistry([SignalGroup(:state,:plant,["x","v"],["m","m/s"])])
    bus = attach_bus(ARGS[1],r,parse(UInt64,ARGS[2]))
    w = bind_writer(bus,:state,:plant)
    x = SignalBuffer(w)
    x[1] = 42
    publish!(w,x,1,1)
    """
    project = dirname(Base.active_project())
    run(`$(Base.julia_cmd()) --project=$project -e $child $(b.path) $(b.session)`)
    r = bind_reader(peer,:state)
    dst = SignalBuffer(r)
    @test read_snapshot!(dst,r).status == SNAPSHOT_OK
    @test dst[1] == 42
    @test_throws ArgumentError bind_writer(b,:state,:plant)
    close!(b)
    @test bus_status(peer) == DISCONNECTED
    @test !isfile(b.path)
finally
    close!(b)
end

@testset "owner death poisons the entire session" begin
    bus = SharedMemoryBus(registry)
    try
        project = dirname(Base.active_project())
        program = """
        using SystemSimulator
        r = SignalRegistry([SignalGroup(:state,:plant,["x","v"],["m","m/s"])])
        b = attach_bus(ARGS[1],r,parse(UInt64,ARGS[2]))
        w = bind_writer(b,:state,:plant)
        SystemSimulator.acquire(w.stream.guard) == SNAPSHOT_OK || error("guard")
        ccall(:_exit,Cvoid,(Cint,),0)
        """
        run(`$(Base.julia_cmd()) --project=$project -e $program $(bus.path) $(bus.session)`)
        r = bind_reader(bus,:state)
        @test read_snapshot!(SignalBuffer(r),r).status == DISCONNECTED
        @test bus_status(bus) == DISCONNECTED
    finally
        close!(bus)
    end
end

@testset "contention and stale session" begin
    bus = SharedMemoryBus(registry)
    try
        peer = attach_bus(bus.path,registry,bus.session)
        reader = bind_reader(peer,:state)
        dst = SignalBuffer(reader)
        guard = first(bus.streams).guard
        @test SystemSimulator.acquire(guard) == SNAPSHOT_OK
        try
            @test read_snapshot!(dst,reader).status == BUSY
        finally
            SystemSimulator.release(guard)
        end
        # Simulate a changed header while no other process is attached.
        first(bus.streams).words[4] = bus.session+1
        @test read_snapshot!(dst,reader).status == SESSION_CHANGED
        close!(peer)
        @test isfile(bus.path)
    finally
        close!(bus)
    end
end

@testset "worker failure closes its region" begin
    registry = SignalRegistry([SignalGroup(:plant_state,:plant,["x"],["m"]),
                               SignalGroup(:controller_command,:model,["u"],["N"])])
    path = Ref("")
    function prepare(bus,settings)
        path[] = bus.path
        w = bind_writer(bus,:plant_state,:plant)
        publish!(w,SignalBuffer(w),0,0.)
        nothing
    end
    @test_throws ErrorException lockstep(registry,[0.],nothing,prepare,nothing,"exit(1)";
                                         mode=:sil,timeout=10.)
    @test !isempty(path[]) && !isfile(path[])
end
