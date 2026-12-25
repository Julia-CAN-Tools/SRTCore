# This fixture owns only an in-memory first order simulation. It has no
# upstream socket and cannot forward operations to an experiment.
Base.@kwdef mutable struct Fixture
    token::String = string(uuid4())
    owner::String = ""
    expires::Float64 = 0.0
    gain::Float64 = 1
    running::Bool = false
    value::Float64 = 0
    requests::Set{String} = Set{String}()
end
function fixture!(h,f)
    signals = [(;name,id=i,unit="1") for (i,name) in enumerate(["response","gain","running"])]
    reset!(h,uuid4(),1,signals,10,1)
    while !h.stop
        if f.running
            f.value += .01*(f.gain-f.value)
        end
        appendrow!(h,Row(h.count,h.count/100,Float64[f.value,f.gain,f.running]))
        sleep(.01)
    end
end
# The sample callback owns a local model. Index zero reconstructs initial state.
Base.@kwdef mutable struct LocalSimulation{F}
    sample::F
    signals::Vector
    steps::Int
    period_ms::Int = 10
    token::String = string(uuid4())
    owner::String = ""
    expires::Float64 = 0.0
    requests::Set{String} = Set{String}()
end

function initialize!(h,f)
    values = f.sample(0)
    length(values)==length(f.signals) || error("invalid simulation row")
    reset!(h,uuid4(),_schema_id(codeunits(JSON.json(f.signals))),f.signals,f.period_ms,1)
    h.playback = "Stopped"
    appendrow!(h,Row(0,0.,values))
end

function simulate!(h,f)
    try
        initialize!(h,f)
        deadline = time_ns()
        period = UInt64(f.period_ms)*1_000_000
        while !h.stop
            if h.playback=="Running"
                k = h.count
                values = f.sample(k)
                appendrow!(h,Row(k,k*f.period_ms/1000,values))
                k==f.steps && (h.playback="Complete")
                deadline = max(deadline+period,time_ns())
                sleep(max(0.,(Int(deadline)-Int(time_ns()))/1e9))
            else
                sleep(.02)
                deadline = time_ns()
            end
        end
    finally
        h.connected=false
    end
end

function perform!(h,f::LocalSimulation,op,d)
    if op=="start" && h.playback=="Stopped"
        h.playback="Running"
    elseif op=="stop" && h.playback=="Running"
        h.playback="Stopped"
    elseif op=="reset" && h.playback in ("Stopped","Complete")
        initialize!(h,f)
    else
        return false
    end
    true
end

function apply!(h,f,d)
    f === nothing && return 403
    h.schema === nothing && return 409
    get(d,"token","") == f.token && get(d,"session","") == h.schema.session || return 403
    h.connected && (h.playback in ("Stopped","Complete") || something(age(h),Inf)<500) || return 409
    id = get(d,"id","")
    owner = get(d,"owner","")
    all(x->x isa String && !isnothing(tryparse(UUID,x)),(id,owner)) || return 400
    id in f.requests && return 409
    length(f.requests) < 10000 || return 429
    f.owner != owner && time()<f.expires && return 409
    op = get(d,"op","")
    perform!(h,f,op,d) || return 422
    f.owner = owner
    f.expires = time()+10
    push!(f.requests,id)
    @info "Simulator applied" id op
    200
end

function perform!(h,f::Fixture,op,d)
    v = get(d,"value",nothing)
    if op=="gain" && v isa Union{Int,Float64} && isfinite(v) && 0<=v<=5 && get(d,"unit","")=="1"
        f.gain = v
    elseif op=="start" && !f.running
        f.running = true
    elseif op=="stop" && f.running
        f.running = false
    elseif op=="reset" && !f.running
        f.value = 0
    else
        return false
    end
    true
end
