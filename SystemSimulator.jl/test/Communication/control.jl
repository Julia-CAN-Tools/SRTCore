function exchange_control!(w,r,x,y)
    publish!(w,x,3,0.)
    read_snapshot!(y,r)
    nothing
end

@testset "control isolation and telemetry overflow" begin
    bus = ControlBus(registry;history=8,capacity=2)
    b = bus.telemetry
    w = bind_writer(bus,:x,:source)
    r = bind_reader(bus,:x;max_age_ns=10)
    @test_throws ArgumentError bind_reader(bus,:x)
    @test_throws ArgumentError bind_writer(bus,:x,:source)
    x,y = SignalBuffer(w),SignalBuffer(r)
    history = bind_reader(b,:x)
    @test read_snapshot!(y,r).status == NO_DATA
    for k in 1:3
        x[1] = k
        @test publish!(w,x,k,k/10;timestamp_ns=k) == SNAPSHOT_OK
    end
    @test read_snapshot!(y,history).status == NO_DATA
    @test read_snapshot!(y,r;now=3).status == SNAPSHOT_OK && y[1] == 3
    @test read_snapshot!(y,r;now=4).status == UNCHANGED
    @test read_snapshot!(y,r;now=14).status == STALE
    @test telemetry_drops(bus) == (1,0,0)
    exchange_control!(w,r,x,y)
    @test (@allocated exchange_control!(w,r,x,y)) == 0
    publish!(w,x,4,0.;valid=false)
    @test read_snapshot!(y,r).status == INVALID
    @test run_telemetry!(bus;stop=()->true) == SNAPSHOT_OK
    for k in 1:2
        m = read_history!(y,history).metadata
        @test m.timestamp_ns == k && m.simulation_time == k/10 && y[1] == k
    end
    @test read_history!(y,history).status == INVALID
    close!(bus)
end

struct LoopSource <: AbstractSystem
    count::Threads.Atomic{Int}
end
SystemSimulator.fallback_inputs!(::LoopSource,x) = (fill!(x,0.); true)
SystemSimulator.control_step!(s::LoopSource,x,y,p,dt) = (y[1]=x[1]+1; s.count[]+=1; nothing)

if Threads.nthreads(:default) >= 3
    @testset "asynchronous control pair" begin
        bus = ControlBus(registry;history=128)
        b = bus.telemetry
        try
            source = LoopSource(Threads.Atomic{Int}(0))
            plant = SimulationRuntime(source,bus,:source,(:u,),:x,0.001)
            controller = SimulationRuntime(Gain(),bus,:control,(:x,),:u,0.002)
            for rt in (plant,controller)
                submit!(rt,Request(bus.session,rt.target,1,:start))
            end
            limit = monotonic_ns()+20_000_000_000
            stats = run_pair!(plant,controller;stop=()->source.count[] >= 50 || monotonic_ns()>limit)
            @test stats.telemetry == SNAPSHOT_OK
            @test source.count[] >= 50
            for name in (:x,:u)
                reader = bind_reader(b,name)
                y = SignalBuffer(reader)
                @test read_snapshot!(y,reader).status == INVALID
                feedback = false
                for _ in 1:128
                    result = read_history!(y,reader)
                    result.status == UNCHANGED && break
                    feedback |= result.status == SNAPSHOT_OK && y[1] > 1
                end
                @test feedback
            end
        finally
            close!(bus)
        end
    end
end

@testset "concurrent snapshot ownership" begin
    names = string.(1:64)
    reg = SignalRegistry([SignalGroup(:wide,:producer,names,fill("m",64)),registry.groups[2]])
    bus = ControlBus(reg;capacity=1)
    w = bind_writer(bus,:wide,:producer)
    r = bind_reader(bus,:wide)
    x,y = SignalBuffer(w),SignalBuffer(r)
    producer = Threads.@spawn begin
        for k in 1:50_000
            fill!(x,k)
            publish!(w,x,k,k)
            k % 256 == 0 && yield()
        end
    end
    coherent = true
    previous = UInt64(0)
    while !istaskdone(producer)
        result = read_snapshot!(y,r)
        if result.status == SNAPSHOT_OK
            k = result.metadata.step
            coherent &= k > previous && all(==(k),y.values)
            previous = k
        end
        yield()
    end
    fetch(producer)
    @test coherent
    @test read_snapshot!(y,r).metadata.step == 50_000
    @test all(==(50_000),y.values)
    @test telemetry_drops(bus) == (49_999,0)
    close!(bus)
end

@testset "busy observer cannot block control" begin
    bus = ControlBus(registry;capacity=2,history=4)
    telemetry = bus.telemetry
    lane = first(SystemSimulator.bind_relays(bus))
    w = bind_writer(bus,:x,:source)
    r = bind_reader(bus,:x)
    x,y = SignalBuffer(w),SignalBuffer(r)
    observer = bind_reader(telemetry,:x)
    guard = observer.stream.guard
    SystemSimulator.acquire(guard)
    try
        x[1] = 1
        @test publish!(w,x,1,0.) == SNAPSHOT_OK
        @test SystemSimulator.drain_lane!(lane,3) == BUSY
        x[1] = 2
        @test publish!(w,x,2,0.) == SNAPSHOT_OK
        @test read_snapshot!(y,r).status == SNAPSHOT_OK && y[1] == 2
    finally
        SystemSimulator.release(guard)
    end
    @test SystemSimulator.drain_lane!(lane,3) == SNAPSHOT_OK
    for k in 1:2
        @test read_history!(y,observer).status == SNAPSHOT_OK && y[1] == k
    end
    close!(bus)
end

@testset "Julia and C++ endpoints" begin
    mktempdir() do dir
        b = ControlBus(registry;dir,capacity=4,readers=2)
        peer = attach_control(b.path,registry,b.session;capacity=4,readers=2)
        try
            @test_throws ErrorException attach_control(b.path,registry,b.session;capacity=5,readers=2)
            w = bind_writer(b,:x,:source)
            @test_throws ArgumentError bind_writer(peer,:x,:source)
            r = bind_reader(peer,:x)
            u = bind_reader(b,:u)
            x = SignalBuffer(w)
            x[1] = 21
            @test publish!(w,x,7,0.7) == SNAPSHOT_OK
            deps = normpath(joinpath(@__DIR__,"../../deps"))
            exe = joinpath(dir,"driver")
            src = joinpath(@__DIR__,"peer.cpp")
            run(`c++ -std=c++17 -I$deps $src -L$deps -Wl,-rpath,$deps -lguard -o $exe`)
            run(`$exe $(control_path(b,1)) $(control_path(b,2)) $(b.session) $(registry.schema_id)`)
            @test read_snapshot!(x,r).status == SNAPSHOT_OK && x[1] == 21
            dst = SignalBuffer(u)
            @test read_snapshot!(dst,u).status == SNAPSHOT_OK && dst[1] == 42
            @test run_telemetry!(peer;stop=()->true) == SNAPSHOT_OK
            @test_throws ArgumentError run_telemetry!(b;stop=()->true)
            @test read_history!(dst,bind_reader(b.telemetry,:u)).metadata.step == 7
            close!(b)
            @test read_snapshot!(x,r).status == DISCONNECTED
            @test !ispath(control_path(b,1))
        finally
            close!(peer)
            close!(b)
        end
    end
end

@testset "endpoint failure retires session files" begin
    mktempdir() do dir
        bus = ControlBus(registry;dir)
        try
            @test_throws ErrorException SystemSimulator.run_endpoint("exit(1)",nothing,()->false)
        finally
            close!(bus)
        end
        @test isempty(readdir(dir))
    end
end

@testset "native command request and acknowledgement" begin
    contract = SignalRegistry((registry.groups...,command_groups(:control,["gain"])...))
    b = ControlBus(contract)
    try
        rt = SimulationRuntime(Gain(),b,:control,(:x,),:u,0.01)
        port = RemoteControl(rt;max_age_ns=typemax(UInt64))
        w = bind_writer(b,:x,:source)
        publish!(w,SignalBuffer(w),0,0.)
        client = CommandClient(b,:control)
        @test issue!(client,:start) == :pending
        @test SystemSimulator.has_update(port.requests)
        remote_tick!(rt,port,0,0.)
        @test !SystemSimulator.has_update(port.requests)
        @test poll_ack!(client) == :applied && rt.active
    finally
        close!(b)
    end
end
