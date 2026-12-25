module Profiles
using JSON
export Dashboard, Metric, Series, Trajectory, Scene, Parameter, save

struct Panel
    id::String
    kind::String
    title::String
    signals::Vector{String}
    options::NamedTuple
end
Metric(id,title,names...) = Panel(id,"metric",title,collect(names),(;))
Series(id,title,names...) = Panel(id,"series",title,collect(names),(;))
Trajectory(id,title,x,y) = Panel(id,"xy",title,[x,y],(;))
Scene(id,title,names...; geometry...) = Panel(id,"scene",title,collect(names),(;geometry...))
Parameter(id,title,name,lo,hi) = Panel(id,"parameter",title,[name],(;lo,hi))

function Dashboard(id,title,units,panels)
    allunique(p.id for p in panels) || error("duplicate panel")
    for p in panels
        p.kind in ("metric","series","xy","scene","parameter") || error("unknown kind")
        u = [units[n] for n in p.signals]
        isempty(u) && error("missing signals")
        p.kind in ("metric","series") && !allequal(u) && error("mixed units")
        p.kind == "parameter" && !(p.options.lo < p.options.hi) && error("invalid limits")
    end
    (;version=1,id,title,units,panels,endpoint="main",limit=12500,writable=false)
end
save(path,d) = write(path,JSON.json(d; pretty=2)*"\n")
end
