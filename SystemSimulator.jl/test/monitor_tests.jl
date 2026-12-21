@testset "Monitor ownership and atomic publication" begin
    addr = ip"127.0.0.1"
    listener = listen(addr, 0)
    port = Int(getsockname(listener)[2])
    close(listener)
    @test_throws Base.IOError SS.TcpMonitor("127.0.0.1", port, port, ["gain"], ["gain"])
    mon = SS.TcpMonitor("127.0.0.1", port, 0, ["gain"], ["gain"])
    mon.out_server = listen(addr, 0)
    stop = SS.StopSignal()
    for side in (:in, :out)
        push!(mon.tasks, Threads.@spawn SS._monitor_accept_loop!(mon, side))
    end
    push!(mon.tasks, Threads.@spawn SS.monitor_reader_loop(mon, stop))
    push!(mon.tasks, Threads.@spawn SS.monitor_writer_loop(mon, stop))
    peers = TCPSocket[]
    try
        for side in (:in, :out)
            server = side === :in ? mon.in_server : mon.out_server
            active() = side === :in ? (@lock mon.in_lock mon.in_client) :
                                      (@lock mon.out_lock mon.out_client)
            old = nothing
            for _ in 1:2
                peer = connect(getsockname(server)...)
                push!(peers, peer)
                schema,session,_,_ = SS._read_v2_header(peer,side === :in)
                @test wait_until(() -> active() !== nothing && active() !== old)
                if old !== nothing
                    replacement = active()
                    SS._monitor_disconnect!(mon, side, old)
                    @test active() === replacement
                    if side === :in
                        SS._write_request(peer,schema,session,1,0,[SS._signal_id("gain")=>1.0])
                        @test wait_until(() -> mon.v2.requests.head[] != mon.v2.requests.tail[])
                        req = SS.try_pop!(mon.v2.requests)
                        @test req.session == session
                        @test req.entries == [1=>1.0]
                        write(peer, UInt8(1)) # partial frame at shutdown
                    else
                        mon.frames[mon.producer][1] = 3.0
                        SS._publish_frame!(mon, mon.session[])
                        frame = @async begin
                            read!(peer,zeros(UInt8,24))
                            read(peer, Float64)
                        end
                        @test timedwait(() -> istaskdone(frame), 3) == :ok
                        istaskdone(frame) && @test ltoh(fetch(frame)) == 3.0
                    end
                end
                old = active()
            end
        end
    finally
        shutdown = @async SS.close_monitor!(mon)
        @test timedwait(() -> istaskdone(shutdown), 3) == :ok
        foreach(close, peers)
        wait(shutdown)
        @test all(istaskdone, mon.tasks)
        close(listen(addr, port))
    end
end

@testset "Shutdown interrupts a stalled TCP write (pending=$pending)" for pending in (true, false)
    mon = SS.TcpMonitor("127.0.0.1", 0, 0, String[], ["x"])
    mon.out_server = listen(ip"127.0.0.1", 0)
    peer = connect(getsockname(mon.out_server)...)
    sock = accept(mon.out_server)
    if pending
        mon.pending_out = sock
    else
        mon.out_client = sock
    end
    started = Base.Event()
    writer = @async begin
        bytes = zeros(UInt8, 32 * 1024 * 1024)
        notify(started)
        try
            write(sock, bytes)
        catch err
            err isa Base.IOError || rethrow()
        end
    end
    push!(mon.tasks, writer)
    wait(started)
    @test !istaskdone(writer)
    shutdown = @async SS.close_monitor!(mon)
    @test timedwait(() -> istaskdone(shutdown), 3) == :ok
    close(peer)
    wait(shutdown)
end

mutable struct ParameterProbe <: SS.AbstractSystem
    calls::Int
    fail::Bool
end
SS.parameter_names(::ParameterProbe) = ["gain", "offset"]
function SS.parameters_updated!(p::ParameterProbe, params)
    p.calls += 1
    p.fail && error("injected callback failure")
    return nothing
end

function exercise_handoff!(r)
    SS.apply_monitor_params!(r)
    SS._finish_request!(r,0x01)
    SS.publish_monitor_snapshot!(r)
    SS._take_frame!(r.monitor)
    return nothing
end

@testset "Control handoff, cadence and failure" begin
    @test_throws ArgumentError SS.MonitorConfig(out_port=1, publish_period_ms=-1)
    listener = listen(ip"127.0.0.1", 0)
    port = Int(getsockname(listener)[2])
    close(listener)
    mc = SS.MonitorConfig("127.0.0.1", 0, port; publish_period_ms=5)
    cfg = SS.SystemConfig(2, [SS.IOConfig(:io, MockIO(["x"], ["y"]), 16)], tempname(), mc)
    probe = ParameterProbe(0, false)
    r = SS.SystemRuntime(cfg, SS.StopSignal(), probe)
    mon = r.monitor
    try
        @test probe.calls == 1 # initialization
        mon.v2.session[] = 1
        function submit(id)
            req = SS.V2Request(1,id,0,[1=>3.0,2=>4.0],Threads.Atomic{UInt8}(0))
            @test SS.try_push!(mon.v2.requests,req)
            return req
        end
        req = submit(1)
        @test SS.apply_monitor_params!(r)
        @test r.params.values == [3.0,4.0]
        @test req.status[] == 0
        SS._finish_request!(r,0x01)
        @test req.status[] == 1
        @test !SS.apply_monitor_params!(r)
        @test probe.calls == 2

        SS.publish_monitor_snapshot!(r)
        @test SS.monitor_stats(mon).disconnected == 1
        mon.session[] = 1
        for i in 1:5
            r.timestamp = i
            SS.publish_monitor_snapshot!(r)
        end
        @test SS.monitor_stats(mon) == (published=2, overwritten=1, disconnected=1,
                                        decimated=3, sent=0, dropped=0, queue_full=0)
        @test SS._take_frame!(mon)
        @test mon.frames[mon.consumer][r._monitor_time_idx] == 4.0
        @test !SS._take_frame!(mon)
        mon.session[] = 2
        SS.publish_monitor_snapshot!(r)
        @test SS._take_frame!(mon) # new session publishes immediately
        mon.stride = 1
        mon.countdown = 0
        exercise_handoff!(r)
        @test (@allocated exercise_handoff!(r)) == 0
        @test (@allocated SS.apply_monitor_params!(r)) == 0
        probe.fail = true
        req = submit(2)
        @test_throws ErrorException SS.apply_monitor_params!(r)
        @test SS.stop_requested(r.stop_signal)
        @test !SS.apply_monitor_params!(r)
        SS._finish_request!(r,0x06)
        @test req.status[] == 6
    finally
        SS.close_monitor!(mon)
        close(r.logger.filehandle)
        rm(cfg.logfile)
    end
end

@testset "Concurrent snapshots stay coherent during backpressure" begin
    mon = SS.TcpMonitor("127.0.0.1", 0, 0, String[], string.(1:8192))
    mon.out_server = listen(ip"127.0.0.1", 0)
    peer = connect(getsockname(mon.out_server)...)
    mon.out_client = accept(mon.out_server)
    mon.session[] = 1
    stop = SS.StopSignal()
    push!(mon.tasks, Threads.@spawn SS.monitor_writer_loop(mon, stop))
    function publish(i)
        fill!(mon.frames[mon.producer], Float64(i))
        SS._publish_frame!(mon, 1)
    end
    try
        # Leave the peer unread until a real write is blocked.
        for i in 1:512
            publish(i)
            timedwait(() -> mon.sent[] == i, 0.05; pollint=0.001) == :ok || break
        end
        @test mon.sent[] < mon.published[]
        producer = Threads.@spawn begin
            for i in 513:4096
                publish(i)
            end
        end
        @test timedwait(() -> istaskdone(producer), 3) == :ok
        @test mon.overwritten[] > 0
        @test mon.published[] > 3500
        reader = Threads.@spawn begin
            frame = zeros(8192)
            header = zeros(UInt8,24)
            last = 0.0
            while last < 8192
                read!(peer, header)
                read!(peer, frame)
                frame .= ltoh.(frame)
                first(frame) > last && all(==(first(frame)), frame) || return false
                last = first(frame)
            end
            return true
        end
        wait(producer)
        for i in 4097:8192
            publish(i)
            i % 64 == 0 && yield()
        end
        @test timedwait(() -> istaskdone(reader), 5) == :ok
        istaskdone(reader) && @test fetch(reader)
        @test wait_until(() -> mon.sent[] + mon.overwritten[] == mon.published[])
    finally
        SS.close_monitor!(mon)
        close(peer)
    end
end


@testset "Input-only monitor skips publication" begin
    listener = listen(ip"127.0.0.1", 0)
    port = Int(getsockname(listener)[2])
    close(listener)
    mc = SS.MonitorConfig(host="127.0.0.1", in_port=port)
    cfg = SS.SystemConfig(1, [SS.IOConfig(:io, MockIO(["Speed"], ["Command"]), 16)], tempname(), mc)
    r = SS.SystemRuntime(cfg, SS.StopSignal(), EchoSystem())
    try
        @test r.monitor.stride == 1
        SS.publish_monitor_snapshot!(r)
        @test SS.monitor_stats(r.monitor) == (published=0, overwritten=0, disconnected=0,
                                               decimated=0, sent=0, dropped=0, queue_full=0)
    finally
        SS.close_monitor!(r.monitor)
        close(r.logger.filehandle)
        rm(cfg.logfile)
    end
end
