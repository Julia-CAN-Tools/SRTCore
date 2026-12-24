using Test, SRTMonitor, SystemSimulator, Sockets
bus = LocalSignalBus(SignalRegistry([SignalGroup(:x,:a,["x"],["m"])]))
r = bind_reader(bus,:x)
w = bind_writer(bus,:x,:a)
b = SignalBuffer(w)
b[1] = 4
publish!(w,b,2,0.2)
port,server = listenany(ip"127.0.0.1",0)
close(server)
mon = serve(r;out_port=port)
try
    sock = connect(ip"127.0.0.1",port)
    _,_,n,_ = SRTMonitor._read_v2_header(sock,false)
    @test n == 1
    @test timedwait(() -> mon.session[] != 0,2) == :ok
    @test stream!(mon,r,SignalBuffer(r)) == SNAPSHOT_OK
    @test read(sock,UInt64) == 2
    @test read(sock,Float64) == 0.2
    @test read(sock,UInt32) == 1
    @test read(sock,UInt32) == 8
    @test read(sock,Float64) == 4
    close(sock)
finally
    close_monitor!(mon)
end

@testset "wire request and owner response" begin
    registry = SignalRegistry((SignalGroup(:view,:model,["gain"],["1"]),command_groups(:model,["gain"])...))
    bbus = LocalSignalBus(registry)
    reader = bind_reader(bbus,:view)
    client = CommandClient(bbus,:model)
    requests = bind_reader(bbus,:model_request)
    replies = bind_writer(bbus,:model_ack,:model)
    input_port,listener = listenany(ip"127.0.0.1",0)
    close(listener)
    server = serve(reader;in_port=input_port,out_port=0,parameters=["gain"])
    try
        socket = connect(ip"127.0.0.1",input_port)
        schema,session,_,_ = SRTMonitor._read_v2_header(socket,true)
        SRTMonitor._write_request(socket,schema,session,1,0,[SRTMonitor._signal_id("gain")=>2.])
        payload,reply = SignalBuffer(requests),SignalBuffer(replies)
        reply[1] = 1
        owner = @async begin
            @test timedwait(() -> read_snapshot!(payload,requests).status == SNAPSHOT_OK,3) == :ok
            @test payload.values == [1.,1.,2.]
            publish!(replies,reply,1,0.)
        end
        @test timedwait(() -> forward!(client,server;timeout=3.),5) == :ok
        wait(owner)
        @test read(socket,UInt64) == session
        @test read(socket,UInt64) == 1
        @test read(socket,UInt8) == 1
        close(socket)
    finally
        close_monitor!(server)
    end
end

@testset "independent monitor loop" begin
    port, listener = listenany(ip"127.0.0.1", 0)
    close(listener)
    reader = bind_reader(bus,:x)
    server = serve(reader;out_port=port,period_ms=10,batch_size=1,metadata=Dict("x"=>(unit="m",)))
    try
        socket = connect(ip"127.0.0.1",port)
        _,_,_,metadata = SRTMonitor._read_v2_header(socket,false)
        @test occursin("\"unit\":\"m\"",String(metadata))
        @test timedwait(() -> server.session[] != 0,2) == :ok
        stop = Ref(false)
        task = @async run_monitor!(server,reader;stop=()->stop[],period_ns=UInt64(1_000_000))
        try
            @test read(socket,UInt64) == 2
            @test read(socket,Float64) == 0.2
            @test read(socket,UInt32) == 1
            @test read(socket,UInt32) == 8
            @test read(socket,Float64) == 4
        finally
            stop[] = true
            wait(task)
            close(socket)
        end
    finally
        close_monitor!(server)
    end
end
