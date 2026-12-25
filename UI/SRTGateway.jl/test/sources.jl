# Local integration fixture. Both endpoints expose z, with different values.
using SRTGateway, Sockets, JSON
const G = SRTGateway
function producer(listener,z)
    sock=accept(listener)
    names=["elapsed","y","z","theta","vy","vz","omega","T1","T2","z_ref","running","duration"]
    fields=[(;name,id=G._signal_id(name),unit,group="",average=false,writable=false,
        command="",min=nothing,max=nothing) for (name,unit) in zip(names,
        ["s","m","m","rad","m/s","m/s","rad/s","N","N","m","1","s"])]
    raw=collect(codeunits(JSON.json((;signals=fields,period_ms=10,stride=1,batch=5))))
    G._write_v2_header(sock,2,1,length(names),raw)
    k=0
    try
        while isopen(sock)
            rows=reduce(vcat,([i/100,1.,z,0.,0.,0.,0.,4.,4.,5.,1.,120.] for i in k:k+4))
            G._write_batch(sock,k,k/100,5,rows)
            k+=5
            sleep(.05)
        end
    finally
        close(sock)
    end
end
function main()
    p,a=listenany(ip"127.0.0.1",0)
    q,b=listenany(ip"127.0.0.1",0)
    @async producer(a,2.)
    @async producer(b,3.)
    profile=JSON.parsefile(joinpath(@__DIR__,"../../../..","DroneExample/DroneExperiment.jl/examples/studio.json");dicttype=Dict{String,Any})
    G.serve(profile;monitor=p,additional=Dict("second"=>(q,profile)))
end
main()
