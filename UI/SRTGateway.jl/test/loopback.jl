using SRTGateway, Sockets, Test, HTTP, JSON
const G = SRTGateway

@testset "loopback retention, reconnect and isolation" begin
    port,listener = listenany(ip"127.0.0.1",0)
    h = G.Hub()
    worker = @async G.upstream(h,port)
    try
        for session in 1:2
            io = accept(listener)
            try
                name = "altitude$session"
                field = (;name,id=G._signal_id(name),unit="m",group="",average=false,
                    writable=false,command="",min=nothing,max=nothing)
                meta = collect(codeunits(JSON.json((;signals=[field],period_ms=10,stride=1,batch=1))))
                G._write_v2_header(io,2,session,1,meta)
                for k in (0,1,1,3)
                    G._write_batch(io,k,k/100,1,[Float64(k)])
                end
                @test timedwait(()->h.count==3 && h.schema.session==string(session),10)==:ok
                @test h.gaps==1 && G.row(h,1).step==0
                @test h.schema.signals[1]["name"]==name
            finally
                close(io)
            end
        end
    finally
        h.stop=true
        close(listener)
        isnothing(h.socket) || close(h.socket)
        @test timedwait(()->istaskdone(worker),5)==:ok
    end
    port2,temp = listenany(ip"127.0.0.1",0)
    close(temp)
    url = "http://127.0.0.1:$port2"
    h.stop=false
    server = HTTP.listen!(ip"127.0.0.1",port2) do io
        G.route(io,h,Dict("version"=>1),port2,nothing)
    end
    try
        @test HTTP.post(url*"/api/v1/command";status_exception=false).status==403
        @test HTTP.get(url*"/api/v1/config",["Host"=>"untrusted"];status_exception=false).status==403
        headers=["Upgrade"=>"websocket","Connection"=>"Upgrade","Sec-WebSocket-Version"=>"13",
            "Sec-WebSocket-Key"=>"dGhlIHNhbXBsZSBub25jZQ==","Origin"=>"http://untrusted"]
        @test HTTP.get(url*"/api/v1/stream",headers;status_exception=false).status==403
        @test HTTP.get(url*"/api/v1/config").status==200
    finally
        HTTP.forceclose(server)
    end
    close(listen(ip"127.0.0.1",port2))
end
