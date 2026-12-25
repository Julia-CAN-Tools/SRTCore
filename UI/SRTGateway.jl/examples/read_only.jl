using SRTGateway, JSON
Base.exit_on_sigint(false)
args = Dict(ARGS[i]=>ARGS[i+1] for i in 1:2:length(ARGS))
get(args,"--host","127.0.0.1")=="127.0.0.1" || error("loopback only")
additional = Dict{String,Any}()
for (key,path) in args
    startswith(key,"--source-") || continue
    id = key[10:end]
    tcp = parse(Int,args["--port-"*id])
    additional[id] = (tcp,JSON.parsefile(path;dicttype=Dict{String,Any}))
end
SRTGateway.serve(JSON.parsefile(args["--config"];dicttype=Dict{String,Any});
    additional,port=parse(Int,get(args,"--http-port","8071")),monitor=parse(Int,get(args,"--port","9101")))
