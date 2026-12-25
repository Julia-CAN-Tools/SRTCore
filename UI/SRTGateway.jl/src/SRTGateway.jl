module SRTGateway
using HTTP, JSON, Sockets, UUIDs
include("Profiles.jl")
include("../../../IO/TCP/SRTMonitorProtocol.jl")
include("../../../IO/TCP/V2Protocol.jl")
include("../../../IO/TCP/V2Reader.jl")

struct Row
    step::UInt64
    time::Float64
    values::Vector{Float64}
end

# All mutations run on the same cooperative scheduler. Never yield while
# committing a row or capturing a range for a browser.
Base.@kwdef mutable struct Hub
    endpoint::String = "main"
    schema::Union{Nothing,NamedTuple} = nothing
    rows::Vector{Row} = Row[]
    count::Int = 0
    gaps::Int = 0
    received::UInt64 = 0
    connected::Bool = false
    stop::Bool = false
    socket::Union{Nothing,TCPSocket} = nothing
    playback::String = ""
    problem::String = ""
end
row(h,i) = h.rows[mod1(i,length(h.rows))]
age(h) = h.received == 0 ? nothing : (time_ns()-h.received)/1e6
function reset!(h,session,schema,signals,period_ms,stride)
    n = length(signals)
    1 <= n <= 512 || error("unsupported channel count")
    h.rows = Vector{Row}(undef,min(12500,div(2_000_000,n)))
    h.count = h.gaps = h.received = 0
    h.schema = (;kind="schema",version=1,endpoint=h.endpoint,session=string(session),
        schema=string(schema),signals,period_ms,stride,limit=length(h.rows),epoch=string(uuid4()))
    h.connected = true
    h.problem = ""
end
function appendrow!(h,r)
    h.count += 1
    h.rows[mod1(h.count,length(h.rows))] = r
    h.received = time_ns()
end
function ingest!(h,io)
    v = _v2_handshake(io,false)
    period = Int(v.metadata["period_ms"])
    reset!(h,v.session,v.schema,v.metadata["signals"],period,v.stride)
    n = length(v.names)
    frame = zeros(n*v.batch)
    while !h.stop
        step,t,count = _read_batch!(io,v,frame; repeated_snapshot=true)
        # LocalSignalBus snapshots can recur between releases and after completion.
        !isnothing(v.expected) && step < v.expected && continue
        v.last_time = t+(count-1)*v.stride*period/1000
        !isnothing(v.expected) && step != v.expected && (h.gaps += 1)
        for j in 0:count-1
            appendrow!(h,Row(step+j*v.stride,t+j*v.stride*period/1000,
                ltoh.(view(frame,j*n+1:(j+1)*n))))
        end
        v.expected = step+count*v.stride
        yield()
    end
end
function upstream(h,port)
    delay = 0.2
    while !h.stop
        try
            h.socket = connect(ip"127.0.0.1",port)
            ingest!(h,h.socket)
        catch e
            h.problem = string(typeof(e))
        finally
            h.connected && (delay=0.2)
            h.connected = false
            isnothing(h.socket) || close(h.socket)
        end
        timedwait(()->h.stop,delay;pollint=0.05)
        delay = min(5,delay*2)
    end
end

# Each client consumes the shared ring at its own pace. Split at gaps and
# bound column sizes. No client owns a pending queue of encoded batches.
function packet(h,start,last,snapshot)
    s = h.schema
    n = length(s.signals)
    finish = min(last,start+min(1024,div(20000,n))-1)
    for i in start+1:finish
        if row(h,i).step != row(h,i-1).step+s.stride
            finish = i-1
            break
        end
    end
    rs = [row(h,i) for i in start:finish]
    columns = [[isfinite(r.values[j]) ? r.values[j] : nothing for r in rs] for j in 1:n]
    (;kind=snapshot ? "snapshot" : "batch",session=s.session,schema=s.schema,endpoint=s.endpoint,
        first=string(first(rs).step),stride=s.stride,times=[r.time for r in rs],columns),finish
end
function stream(h,ws)
    seen = nothing
    cursor = drops = watermark = 0
    while !h.stop && !HTTP.WebSockets.isclosed(ws)
        s = h.schema
        if s !== nothing
            if seen !== s
                seen = s
                watermark = h.count
                cursor = max(0,watermark-length(h.rows))
                HTTP.WebSockets.send(ws,JSON.json(s))
                continue
            end
            if cursor < h.count-length(h.rows)
                drops += h.count-length(h.rows)-cursor
                cursor = h.count-length(h.rows)
            end
            if cursor < h.count
                p,cursor = packet(h,cursor+1,cursor<watermark ? watermark : h.count,cursor<watermark)
                HTTP.WebSockets.send(ws,JSON.json(p))
                cursor < watermark && continue
            end
        end
        HTTP.WebSockets.send(ws,JSON.json((;kind="status",connected=h.connected,
            playback=h.playback,age=age(h),gaps=h.gaps,drops,problem=h.problem)))
        sleep(0.04)
    end
end
include("Fixture.jl")
include("Server.jl")
end
