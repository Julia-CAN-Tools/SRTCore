using Test
using SRTBonito
import Sockets
using Observables

@testset "SRTBonito" begin
    @testset "Config types" begin
        t = TraceDef(signal="sig.A", label="A")
        @test t.signal == "sig.A"
        @test t.mode == :lines

        p = ParamDef(key="gain", label="Gain", min=0.0, max=10.0, step=0.1, default=1.0)
        @test p.default == 1.0
        @test p.kind == :slider

        pd = PlotDef(graph_id="g1", title="Plot 1", traces=[t])
        @test pd.x_signal == "Time"
        @test pd.user_selectable == true
    end

    @testset "TcpClient construction" begin
        c = TcpClient(; stream_port=9999, param_port=9998)
        @test c.host == "localhost"
        @test isempty(c.signal_names)
        @test c.maxlen == 3000
        @test !c.running
    end

    @testset "Shared dashboard primitives" begin
        client = TcpClient(; stream_port=1, param_port=2)
        client.history["a"] = SRTBonito.HistoryBuffer(3)
        client.history["b"] = SRTBonito.HistoryBuffer(3)
        push!(client.history["a"], 1.0, 2.0)
        push!(client.history["b"], 3.0)

        a = Observable(Float64[])
        b = Observable(Float64[])
        @test fetch_histories!([a, b], client, ["a", "b"])
        @test a[] == [1.0]
        @test b[] == [3.0]
        @test_throws DimensionMismatch fetch_histories!([a], client, ["a", "b"])
        status = Observable("")
        status_class = Observable("")
        for (name, value) in
            (("running", 1.0), ("elapsed", 2.5), ("duration", 30.0))
            client.history[name] = SRTBonito.HistoryBuffer(3)
            push!(client.history[name], value)
        end
        update_status_obs!(client, status, status_class)
        @test startswith(status[], "Running: 2.5")
        @test status_class[] == "srt-status srt-status-running"
    end

    @testset "Ring history and incremental updates" begin
        client = TcpClient(; stream_port=1, param_port=2, maxlen=3)
        history = SRTBonito.HistoryBuffer(3)
        client.history["signal"] = history
        push!(history, 1.0, 2.0, 3.0, 4.0)

        @test get_history(client, "signal") == [2.0, 3.0, 4.0]
        samples, cursor = get_history_since(client, "signal", UInt64(0))
        @test samples == [2.0, 3.0, 4.0]
        @test cursor == 4

        observable = Observable(Float64[])
        cursor_ref = Ref(UInt64(0))
        @test append_histories!([observable], client, ["signal"], cursor_ref; maxlen=2)
        @test observable[] == [3.0, 4.0]
        push!(history, 5.0)
        @test append_histories!([observable], client, ["signal"], cursor_ref; maxlen=2)
        @test observable[] == [4.0, 5.0]
        @test !append_histories!([observable], client, ["signal"], cursor_ref; maxlen=2)
    end

end

function mock_schema(peer, names; control=false)
    signals = [(id=SRTBonito._signal_id(name), name=name, unit="", group="",
                writable=control, min=nothing, max=nothing, command="", average=false)
               for name in names]
    metadata = SRTBonito.Bonito.JSON.json((period_ms=1,stride=1,batch=1,signals=signals))
    SRTBonito._write_v2_header(peer, control ? 1 : 2, 7, length(names), Vector{UInt8}(metadata))
end

@testset "Invalid monitor schemas" begin
    for names in (["a", "a"], ["μ"^129], [String(UInt8[0xff])], fill("x",10001))
        @test_throws ArgumentError SRTBonito._validate_names(names)
    end
    @test_throws ErrorException SRTBonito._v2_handshake(IOBuffer(zeros(UInt8,4)),false)
end

@testset "Independent telemetry and interrupted handshake" begin
    srv = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    c = TcpClient(host="127.0.0.1", stream_port=Int(Sockets.getsockname(srv)[2]), param_port=0)
    task = @async connect_stream!(c)
    peer = Sockets.accept(srv)
    write(peer, UInt8(1))
    close!(c)
    @test timedwait(() -> istaskdone(task), 3) == :ok
    @test !c.running
    close(peer)

    task = @async connect_stream!(c)
    peer = Sockets.accept(srv)
    mock_schema(peer, ["x"])
    wait(task)
    @test c.running
    buffer = IOBuffer()
    for i in 1:3
        SRTBonito._write_batch(buffer,i,0.001*i,1,htol.([Float64(i)]))
    end
    bytes = take!(buffer)
    write(peer, bytes[1:3])
    write(peer, bytes[4:end-1])
    close(peer)
    @test timedwait(() -> istaskdone(c.reader_task), 3) == :ok
    @test get_history(c, "x") == [1.0, 2.0]
    close!(c)
    close(srv)
end

@testset "Changed parameter schema and stale sessions" begin
    srv = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    c = TcpClient(host="127.0.0.1", stream_port=0, param_port=Int(Sockets.getsockname(srv)[2]))
    function attach(names)
        connected = @async connect_params!(c)
        peer = Sockets.accept(srv)
        mock_schema(peer,names; control=true)
        wait(connected)
        return peer
    end
    first = attach(["gain"])
    old = c.param_sock
    close(first)
    @test timedwait(() -> istaskdone(c.param_task), 3) == :ok
    second = attach(["offset", "gain"])
    update = Dict("gain" => 3.0, "offset" => 0.0)
    @test !send_params!(c, update; session=old)
    @test !send_params!(c, Dict("unknown" => 1.0))
    @test !send_params!(c, Dict("gain" => Inf))
    expected = IOBuffer()
    SRTBonito._write_request(expected,c.control.schema,7,1,0,
        [SRTBonito._signal_id("offset")=>0.0,SRTBonito._signal_id("gain")=>3.0])
    responder = @async begin
        bytes = read(second,position(expected))
        SRTBonito._write_reply(second,7,1,1)
        bytes
    end
    @test send_params!(c, update)
    close!(c)
    @test fetch(responder) == take!(expected)
    close(second)
    close(srv)
end

@testset "Obsolete stream cannot publish or detach a replacement" begin
    srv = Sockets.listen(Sockets.IPv4("127.0.0.1"), 0)
    c = TcpClient(host="127.0.0.1", stream_port=Int(Sockets.getsockname(srv)[2]), param_port=0)
    active = @async connect_stream!(c)
    peer = Sockets.accept(srv)
    mock_schema(peer, ["x"])
    wait(active)
    obsolete = Sockets.connect(Sockets.getsockname(srv)...)
    old_peer = Sockets.accept(srv)
    SRTBonito._write_batch(old_peer,0,0.,1,htol.([99.0]))
    SRTBonito._reader_loop!(c, obsolete, c.telemetry)
    @test c.running && isempty(get_history(c, "x"))
    SRTBonito._write_batch(peer,0,0.,1,htol.([2.0]))
    @test timedwait(() -> get_latest(c, "x") == 2.0, 3) == :ok
    close!(c)
    foreach(close, (peer, old_peer, srv))
end

@testset "v2 cross-language fixtures and bounded reads" begin
    fixture = joinpath(@__DIR__,"../../../IO/TCP/fixtures/v2.hex")
    stream, patch, ack = hex2bytes.(readlines(fixture))
    io = IOBuffer(stream)
    v = SRTBonito._v2_handshake(io,false)
    @test v.names == ["μ"]
    frame = zeros(2)
    @test SRTBonito._read_batch!(io,v,frame) == (100,0.1,2)
    @test ltoh.(frame) == [1.0,2.0]
    buf = IOBuffer()
    SRTBonito._write_request(buf,v.schema,v.session,1,0,[SRTBonito._signal_id("μ")=>1.5])
    @test take!(buf) == patch
    SRTBonito._write_reply(buf,v.session,1,1)
    @test take!(buf) == ack
    @test_throws ErrorException SRTBonito._v2_handshake(IOBuffer(stream),true)
    bad = copy(stream)
    bad[27:30] .= 0xff
    @test_throws ErrorException SRTBonito._v2_handshake(IOBuffer(bad),false)
    bad = copy(stream)
    bad[end-19:end-16] .= 0xff
    io = IOBuffer(bad)
    SRTBonito._v2_handshake(io,false)
    @test_throws ErrorException SRTBonito._read_batch!(io,v,frame)
    @test_throws EOFError SRTBonito._read_batch!(IOBuffer(stream[end-39:end-1]),v,frame)
end

@testset "v2 telemetry gap and partial tail" begin
    fixture = joinpath(@__DIR__,"../../../IO/TCP/fixtures/v2.hex")
    data = hex2bytes(readline(fixture))
    server = Sockets.listen(Sockets.IPv4("127.0.0.1"),0)
    client = TcpClient(host="127.0.0.1",stream_port=Int(Sockets.getsockname(server)[2]),
                       param_port=0)
    task = @async connect_stream!(client)
    peer = Sockets.accept(server)
    try
        write(peer,data)
        wait(task)
        SRTBonito._write_batch(peer,105,0.105,2,htol.([3.0,4.0]))
        write(peer,data[end-39:end-30])
        close(peer)
        @test timedwait(() -> istaskdone(client.reader_task),3) == :ok
        @test get_history(client,"μ") == [1.,2.,3.,4.]
        info = stream_info(client)
        @test info.gaps == 1
        @test info.next_step == 107
        @test info.last_time ≈ 0.106
    finally
        close!(client)
        close(peer)
        close(server)
    end
end

@testset "v2 sidebar sends writable fields without command counters" begin
    fixture = joinpath(@__DIR__,"../../../IO/TCP/fixtures/v2.hex")
    stream, patch, reply = hex2bytes.(readlines(fixture))
    header = stream[1:end-40]
    header[6] = 1
    server = Sockets.listen(Sockets.IPv4("127.0.0.1"),0)
    c = TcpClient(host="127.0.0.1",stream_port=0,param_port=Int(Sockets.getsockname(server)[2]))
    task = @async connect_params!(c)
    peer = Sockets.accept(server)
    try
        write(peer,header)
        wait(task)
        params = [ParamDef(key="μ",label="Test",max=2.0,default=1.5)]
        build_sidebar("Offline",params,c;include_reset=true)
        received = @async read(peer,length(patch))
        @test timedwait(() -> istaskdone(received),5) == :ok
        if istaskdone(received)
            @test fetch(received) == patch
            write(peer,reply)
            @test timedwait(() -> !islocked(c.send_lock),5) == :ok
        end
    finally
        close!(c)
        close(peer)
        close(server)
    end
end

@testset "Named endpoints and independent trace clocks" begin
    a = EndpointConfig(name=:a,param_port=12000,stream_port=12001)
    b = EndpointConfig(name=:b,param_port=12002,stream_port=12003)
    @test_throws ArgumentError ExperimentCoordinator([a,a])
    @test_throws ArgumentError ExperimentCoordinator([a,b],ExperimentConfig(duration=NaN))
    co = ExperimentCoordinator([a,b])
    @test !connection_health(co.clients[:a]).fresh
    traces = [TraceDef(endpoint=e.name,signal="value",label=string(e.name)) for e in (a,b)]
    plot = PlotDef(graph_id="test",title="Test",traces=traces,x_signal="elapsed")
    panel = SRTBonito.PlotlyPanelState(plot,zeros(UInt64,2),0,Observable{Any}(nothing))
    for (i,name) in enumerate((:a,:b))
        c = co.clients[name]
        for key in ("elapsed","value")
            c.history[key] = SRTBonito.HistoryBuffer(5)
        end
        for j in 1:i
            push!(c.history["elapsed"],j*0.1)
            push!(c.history["value"],Float64(j+i))
        end
    end
    @test SRTBonito.update_plotly_panel!(panel,co)
    @test panel.updates[]["x"] == [[0.1],[0.1,0.2]]
    @test panel.updates[]["y"] == [[2.0],[3.0,4.0]]
    @test !SRTBonito.update_plotly_panel!(panel,co)
    push!(co.clients[:a].history["elapsed"],0.2)
    push!(co.clients[:a].history["value"],3.0)
    @test SRTBonito.update_plotly_panel!(panel,co)
    @test panel.updates[]["indices"] == [0]
    co.generation += 1
    @test SRTBonito.update_plotly_panel!(panel,co)
    @test panel.updates[]["clear"]
    params = [ParamDef(endpoint=e.name,key="gain",label=string(e.name)) for e in (a,b)]
    _,label,css = build_sidebar("Test",params,co;include_reset=true)
    update_status_obs!(co,label,css)
    @test occursin("a offline",label[]) && occursin("b offline",label[])
    close!(co)
end
