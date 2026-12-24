# The finite CAN mode exercises the same frame plans and codec as live routes.
# Each producer owns its scratch buffers. No device or peer barrier is involved.
struct EncodedModel{M,R} <: AbstractSystem
    model::M
    route::R
end
function encoded(model,group,catalog,limits)
    input = SignalBuffer(group)
    plans,low,high = SRTCANGateway.frame_plans(input,catalog,limits)
    route = (;input,decoded=SignalBuffer(group),plans,low,high,device=SRTCANGateway.Loopback())
    EncodedModel(model,route)
end
SystemSimulator.fallback_inputs!(m::EncodedModel,x) = fallback_inputs!(m.model,x)
function SystemSimulator.control_step!(m::EncodedModel,x,y,p,dt)
    r = m.route
    control_step!(m.model,x,r.input,p,dt)
    for i in eachindex(r.input.values)
        isfinite(r.input[i]) || error("invalid CAN sample")
        r.input[i] = clamp(r.input[i],r.low,r.high)
    end
    require_ok(SRTCANGateway.send_frames!(r))
    copyto!(y.values,r.decoded.values)
    nothing
end
