const DIST = normpath(joinpath(@__DIR__,"../../SRTStudio/dist"))
function respond(io,status,body="",mime="text/plain")
    HTTP.setstatus(io,status)
    HTTP.setheader(io,"Content-Type"=>mime)
    HTTP.setheader(io,"Cache-Control"=>"no-store")
    HTTP.startwrite(io)
    write(io,body)
end
function route(io,h,cfg,port,f)
    req = io.message
    host = "127.0.0.1:$port"
    HTTP.header(req,"Host")==host || return respond(io,403)
    origin = HTTP.header(req,"Origin")
    path = first(split(req.target,'?'))
    if req.method=="POST" && path=="/api/v1/command"
        f === nothing && return respond(io,403)
        origin=="http://$host" && HTTP.header(req,"Content-Type")=="application/json" || return respond(io,403)
        0 < something(tryparse(Int,HTTP.header(req,"Content-Length")),0) <= 2048 || return respond(io,413)
        d = try
            JSON.parse(String(read(io));dicttype=Dict{String,Any})
        catch
            return respond(io,400)
        end
        d isa Dict || return respond(io,400)
        code = apply!(h,f,d)
        return respond(io,code,JSON.json((;id=get(d,"id",nothing),applied=code==200)),"application/json")
    end
    req.method=="GET" || return respond(io,405)
    if path=="/api/v1/config"
        return respond(io,200,JSON.json(cfg),"application/json")
    elseif path=="/api/v1/stream" && HTTP.WebSockets.isupgrade(req)
        origin=="http://$host" || return respond(io,403)
        return HTTP.WebSockets.upgrade(io) do ws
            try
                stream(h,ws)
            catch e
                e isa Base.IOError || @debug "stream ended" exception=e
            end
        end
    end
    path=="/" && (path="/index.html")
    occursin(r"^/(index\.html|assets/[a-zA-Z0-9_.-]+)$",path) || return respond(io,404)
    file = DIST*path
    isfile(file) || return respond(io,404)
    mime = endswith(path,"js") ? "text/javascript" : endswith(path,"css") ? "text/css" : "text/html"
    respond(io,200,read(file),mime)
end
# Endpoint IDs select only the readers supplied by the local launcher.
# Each profile scopes all of its panel signal names to a single clock.
function dispatch(io,entries,port,f)
    req = io.message
    parts = split(req.target,'?';limit=2)
    id = length(parts)==2 && startswith(parts[2],"source=") ? parts[2][8:end] : "main"
    haskey(entries,id) || return respond(io,404)
    h,cfg = entries[id]
    route(io,h,cfg,port,f)
end

function serve(config;port=8071,monitor=9101,fixture=false,simulation::Union{Nothing,LocalSimulation}=nothing,additional=Dict())
    writable = fixture || simulation !== nothing
    writable && !isempty(additional) && error("fixture must be isolated")
    f = fixture ? Fixture() : simulation
    sources = merge(Dict("main"=>(monitor,config)),additional)
    length(sources)==1+length(additional) <= 16 || error("invalid endpoint count")
    allunique(first(v) for v in values(sources)) || error("duplicate monitor port")
    ids = sort!(collect(keys(sources)))
    entries = Dict{String,Tuple{Hub,Dict{String,Any}}}()
    for (id,(tcp,profile)) in sources
        occursin(r"^[A-Za-z0-9_-]{1,48}$",id) && 0<tcp<=65535 || error("invalid source")
        cfg = merge(profile,Dict("writable"=>writable,"token"=>writable ? f.token : "",
            "mode"=>fixture ? "fixture" : writable ? "simulator" : "live","endpoint"=>id,"endpoints"=>ids))
        entries[id] = (Hub(endpoint=id),cfg)
    end
    server = HTTP.listen!(ip"127.0.0.1",port) do io
        dispatch(io,entries,port,f)
    end
    tasks = Task[]
    for (id,(h,_)) in entries
        push!(tasks,@async fixture ? fixture!(h,f) : writable ? simulate!(h,f) : upstream(h,sources[id][1]))
    end
    try
        @info "Studio" url="http://127.0.0.1:$port"
        wait(server)
    finally
        for (h,_) in values(entries)
            h.stop = true
            isnothing(h.socket) || close(h.socket)
        end
        HTTP.forceclose(server)
        foreach(wait,tasks)
    end
end
