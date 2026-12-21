@testset "TcpMonitor streaming and param updates" begin
    io = MockIO(["Speed"], ["Command"])
    logfile = tempname() * ".csv"
    mcfg = SS.MonitorConfig("127.0.0.1", 19200, 19201)
    cfg = SS.SystemConfig(20, [SS.IOConfig(:io, io, 32)], logfile, mcfg)
    runtime = try
        SS.SystemRuntime(cfg, SS.StopSignal(), EchoSystem(gain=1.0))
    catch err
        if err isa Base.IOError
            @test_skip "TCP listen blocked in sandbox"
            rm(logfile; force=true)
            return
        end
        rethrow(err)
    end
    SS.start!(runtime)
    sleep(0.2)

    out_sock = Sockets.connect("127.0.0.1", 19201)
    schema,_,num_sigs,metadata = SS._read_v2_header(out_sock,false)
    @test metadata == runtime.monitor.v2.metadata
    sig_names = runtime.monitor.out_names
    @test all(in(sig_names), ["Time","io.Speed","io.Command","gain"])
    in_sock = Sockets.connect("127.0.0.1", 19200)
    control_schema,session,_,_ = SS._read_v2_header(in_sock,true)
    @test control_schema == schema
    SS._write_request(in_sock,schema,session,1,0,[SS._signal_id("gain")=>3.0])
    ack = @async (SS._le(in_sock,UInt64), SS._le(in_sock,UInt64), read(in_sock,UInt8))
    @test timedwait(() -> istaskdone(ack),3) == :ok
    istaskdone(ack) && @test fetch(ack) == (session,1,1)
    @test runtime.params["gain"] == 3.0

    inject_mock_frame!(io, Dict("Speed" => 7.0))
    matched = @async begin
        frame = zeros(num_sigs)
        while true
            read!(out_sock,Vector{UInt8}(undef,24))
            read!(out_sock,frame)
            if ltoh(frame[findfirst(==("io.Command"),sig_names)]) == 21.0
                return true
            end
        end
    end
    @test timedwait(() -> istaskdone(matched),3) == :ok
    istaskdone(matched) && @test fetch(matched)

    close(in_sock)
    close(out_sock)
    SS.stop!(runtime)
    rm(logfile; force=true)
end

@testset "Coordinated lifecycle and legacy dictionary" begin
    lc = SS.SystemLifecycle(coordinated=true)
    p = Dict("duration"=>0.02, "start_cmd"=>1.0, "requested_id"=>11.0)
    @test SS.update_lifecycle!(lc,p,0.01) == :idle
    @test lc.state == SS.Idle
    p["reset"] = 1
    @test SS.update_lifecycle!(lc,p,0.01) == :prepared
    @test lc.state == SS.Ready && p["experiment_id"] == 11
    p["start_cmd"] += 1
    @test SS.update_lifecycle!(lc,p,0.01) == :started
    @test lc.state == SS.Running
    @test SS.update_lifecycle!(lc,p,0.01) == :stopped
    @test lc.state == SS.Finished && p["running"] == 0
    legacy = Dict("start_cmd"=>1.0)
    @test SS.update_lifecycle!(SS.SystemLifecycle(),legacy,0.01) == :started
    @test !haskey(legacy,"experiment_state")
end
