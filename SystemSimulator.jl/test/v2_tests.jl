mutable struct V2Probe <: SS.AbstractSystem
    resets::Int
    gain_at_reset::Float64
end
SS.parameter_names(::V2Probe) = ["gain","offset","start_cmd","stop_cmd","reset","mode"]
SS.valid_monitor_parameters(::V2Probe,p) = p.values[1] + p.values[2] <= 10
function SS.control_step!(p::V2Probe,inputs,outputs,params,dt)
    if params.values[5] == 1
        p.resets += 1
        p.gain_at_reset = params.values[1]
    end
end

function v2_runtime(; batch=20, capacity=40, stride=1)
    a = listen(ip"127.0.0.1",0)
    b = listen(ip"127.0.0.1",0)
    ports = Int.(last.(getsockname.((a,b))))
    close(a)
    close(b)
    cfg = SS.MonitorConfig("127.0.0.1",ports...;
        batch_size=batch, queue_capacity=capacity, command_capacity=2,
        publish_period_ms=stride, metadata=Dict("gain"=>(min=0.0,max=10.0,average=true),
                                               "mode"=>(min=0,max=2)))
    io = SS.IOConfig(:io,MockIO(["x"],["y"]),16)
    return SS.SystemRuntime(SS.SystemConfig(1,[io],tempname(),cfg),SS.StopSignal(),V2Probe(0,0))
end

function cleanup_v2(r)
    SS.close_monitor!(r.monitor)
    close(r.logger.filehandle)
    rm(r.config.logfile)
end

function sample_v2!(r,i)
    r.step_count[] = i
    r.timestamp = i / 1000
    r.params.values[1] = i
    SS.publish_monitor_snapshot!(r)
end

@testset "v2 batching, stride, saturation and gaps" begin
    @test SS.MonitorConfig(out_port=1,batch_size=2).batch_size == 2
    @test_throws ArgumentError SS.MonitorConfig(out_port=1,batch_size=3,queue_capacity=2)
    r = v2_runtime()
    m = r.monitor
    v = m.v2
    m.session[] = 1
    n = length(m.out_names)
    payload = zeros(n*20)
    try
        sample_v2!(r,0)
        @test (@allocated sample_v2!(r,1)) == 0
        for i in 2:44
            sample_v2!(r,i)
        end
        @test SS.monitor_stats(m).dropped == 5
        for i in (0,20)
            @test SS._collect_batch!(v,1,1,payload) == (i,i/1000,20)
            @test payload[1:n:end] ≈ collect(i:i+19) ./ 1000
        end
        for i in 45:54
            sample_v2!(r,i)
        end
        for i in 60:79
            sample_v2!(r,i)
        end
        @test SS._collect_batch!(v,1,1,payload) == (45,0.045,10)
        @test SS._collect_batch!(v,1,1,payload) == (60,0.060,20)
        @test SS._collect_batch!(v,1,1,payload) === nothing
    finally
        cleanup_v2(r)
    end
    r = v2_runtime(batch=1,stride=3)
    m = r.monitor
    m.session[] = 1
    try
        for i in 0:3
            sample_v2!(r,i)
        end
        @test SS._take_frame!(m)
        @test m.v2.steps[m.consumer] == 3
        @test m.frames[m.consumer][findfirst(==("gain"),m.out_names)] == 2
        @test SS.monitor_stats(m).decimated == 2
    finally
        cleanup_v2(r)
    end
end

function v2_connect(server, direction, v)
    peer = connect(getsockname(server)...)
    @assert SS._le(peer,UInt32) == SS._V2_MAGIC
    @assert read(peer,UInt8) == 2 && read(peer,UInt8) == direction
    @assert SS._le(peer,UInt64) == v.schema
    session = SS._le(peer,UInt64)
    @assert SS._le(peer,UInt32) == length(v.fields)
    @assert SS._le(peer,UInt32) == length(v.metadata)
    @assert read(peer,length(v.metadata)) == v.metadata
    return peer, session
end

function v2_cycle!(r)
    SS.apply_monitor_params!(r)
    SS.control_step!(r.system,r.inputs,r.outputs,r.params,r.dt_seconds)
    SS._finish_request!(r,0x01)
    return nothing
end

@testset "v2 TCP batches and ordered commands" begin
    r = v2_runtime()
    m = r.monitor
    v = m.v2
    peers = TCPSocket[]
    try
        for side in (:in,:out)
            push!(m.tasks,Threads.@spawn SS._monitor_accept_loop!(m,side))
        end
        push!(m.tasks,Threads.@spawn SS.monitor_reader_loop(m,r.stop_signal))
        push!(m.tasks,Threads.@spawn SS.monitor_writer_loop(m,r.stop_signal))
        stream,_ = v2_connect(m.out_server,2,v)
        push!(peers,stream)
        @test wait_until(() -> m.session[] != 0)
        for i in 0:39
            sample_v2!(r,i)
        end
        @test wait_until(() -> m.sent[] == 40)
        n = length(m.out_names)
        for first in (0,20)
            @test SS._le(stream,UInt64) == first
            @test SS._le(stream,Float64) == first/1000
            @test SS._le(stream,UInt32) == 20
            @test SS._le(stream,UInt32) == n*20*8
            @test ltoh.(read!(stream,zeros(n*20)))[1:n:end] ≈ collect(first:first+19) ./ 1000
        end
        r.params.values[1] = 0
        peer,session = v2_connect(m.in_server,1,v)
        push!(peers,peer)
        gain,offset,reset,mode = SS._signal_id.(("gain","offset","reset","mode"))
        send(id,op,entries) = SS._write_request(peer,v.schema,session,id,op,entries)
        function reply(id,status)
            task = @async (SS._le(peer,UInt64),SS._le(peer,UInt64),read(peer,UInt8))
            timedwait(() -> istaskdone(task),3) == :ok || error("missing reply")
            @test fetch(task) == (session,id,status)
        end
        send(1,3,[reset=>1.0])
        send(2,0,[gain=>3.0])
        send(3,4,[mode=>1.0])
        @test wait_until(() -> v.requests.dropped[] == 1)
        v2_cycle!(r)
        @test r.system.resets == 1 && r.system.gain_at_reset == 0
        v2_cycle!(r)
        @test r.params.values[1] == 3 && r.system.resets == 1
        reply(1,1)
        reply(2,1)
        reply(3,5)
        send(3,3,[reset=>1.0])
        reply(3,4)
        for (id,key,value) in ((4,gain,2.),(5,UInt32(0),2.),(6,SS._signal_id("Time"),2.),
                               (7,offset,NaN),(8,reset,1.),(9,offset,Inf))
            send(id,0,[gain=>5.0,key=>value])
            reply(id,2)
        end
        send(10,0,[gain=>11.0])
        reply(10,2)
        send(11,0,[gain=>5.0,offset=>6.0])
        @test wait_until(() -> v.requests.head[] != v.requests.tail[])
        v2_cycle!(r)
        reply(11,2)
        @test r.params.values[1:2] == [3.,0.]
        SS._write_request(peer,v.schema ⊻ 1,session,12,0,[gain=>1.])
        reply(12,3)
        for (id,op,key,value) in ((13,1,"start_cmd",1.),(14,2,"stop_cmd",1.),(15,4,"mode",2.))
            send(id,op,[SS._signal_id(key)=>value])
            @test wait_until(() -> v.requests.head[] != v.requests.tail[])
            v2_cycle!(r)
            reply(id,1)
            @test r.params[key] == value
        end
        send(16,3,[reset=>1.0])
        @test wait_until(() -> v.requests.head[] != v.requests.tail[])
        old = session
        peer,session = v2_connect(m.in_server,1,v)
        push!(peers,peer)
        @test wait_until(() -> v.session[] == session && old != session)
        v2_cycle!(r)
        @test r.system.resets == 1
        SS._write_request(peer,v.schema,old,1,0,[gain=>1.])
        reply(1,3)
        send(1,0,[offset=>2.])
        @test wait_until(() -> v.requests.head[] != v.requests.tail[])
        v2_cycle!(r)
        reply(1,1)
        @test r.params.values[1:2] == [3.,2.]
    finally
        foreach(close,peers)
        cleanup_v2(r)
    end
end

@testset "v2 fixture encoder and warmed control work" begin
    mc = SS.MonitorConfig(out_port=1, batch_size=2,
        metadata=Dict("μ" => (unit="V",group="demo",min=0.0,max=2.0)))
    v = SS._v2_server(mc,1,1,["μ"],["μ"],SS.SignalBuffer(["μ"]))
    io = IOBuffer()
    SS._write_v2_header(io,2,7,1,v.metadata)
    SS._write_batch(io,100,0.1,2,htol.([1.,2.]))
    fixture = joinpath(@__DIR__,"../../IO/TCP/fixtures/v2.hex")
    @test bytes2hex(take!(io)) == readline(fixture)

    r = v2_runtime()
    try
        state = r.monitor.v2
        state.session[] = 123
        for i in 1:2
            req = SS.V2Request(123,i,0,[1=>1.0],Threads.Atomic{UInt8}(0))
            @test SS.try_push!(state.requests,req)
            bytes = @allocated v2_cycle!(r)
            i == 2 && @test bytes == 0
            @test req.status[] == 1
        end
    finally
        cleanup_v2(r)
    end
end

@testset "v2 shutdown releases pending acknowledgements" begin
    r = v2_runtime()
    m = r.monitor
    v = m.v2
    push!(m.tasks,Threads.@spawn SS._monitor_accept_loop!(m,:in))
    push!(m.tasks,Threads.@spawn SS.monitor_reader_loop(m,r.stop_signal))
    peer,session = v2_connect(m.in_server,1,v)
    try
        for i in 1:10
            SS._write_request(peer,v.schema,session,i,3,[SS._signal_id("reset")=>1.0])
        end
        @test wait_until(() -> v.requests.dropped[] > 0)
        shutdown = @async SS.close_monitor!(m)
        @test timedwait(() -> istaskdone(shutdown),3) == :ok
        istaskdone(shutdown) && wait(shutdown)
        @test r.system.resets == 0
    finally
        close(peer)
        close(r.logger.filehandle)
        rm(r.config.logfile)
    end
end
