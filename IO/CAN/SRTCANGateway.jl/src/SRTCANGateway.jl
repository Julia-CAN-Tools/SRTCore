"""
SRTCANGateway

Service boundary between SystemSimulator signal groups and classic CAN frames.
Bind bus groups and compile a message catalog at setup. Then exchange samples
through an in-memory Route or independent transmit and receive routes. Live
routes leave device ownership with their caller.
"""
module SRTCANGateway
using SystemSimulator
import CANInterface as CI
import CANUtils as CU
import J1939Parser as CP
export Route, Loopback, transfer!, zero!, virtual_registry

"""
Loopback()

In-memory device for Route. Exchange returns the encoded frame itself, so a
test can exercise conversion and bus publication without opening a socket.
"""
struct Loopback end
"""
Return the frame unchanged for the in-memory Loopback transport.
"""
exchange(::Loopback,frame) = frame
"""
Extend a registry with gateway-owned received copies of plant_state and controller_command,
preserving signal order and units.
"""
function virtual_registry(registry)
    groups = SignalGroup[registry.groups...]
    for g in registry.groups
        g.name in (:plant_state,:controller_command) || continue
        push!(groups,SignalGroup(Symbol(g.name,:_rx),:gateway,g.names,g.units))
    end
    SignalRegistry(groups)
end

"""
Precomputed mapping from a frame identifier to (buffer slot, signal layout)
pairs. Runtime conversion can index a SignalBuffer directly instead of
resolving string names for each sample.
"""
struct FramePlan
    id::UInt32
    fields::Vector{Tuple{Int,CU.Signal}}
end
"""
Bound state for an explicit round trip from a source group to its received
copy. Reuses separate input and decoded buffers. A successful complete
exchange publishes the decoded buffer with the source sample's metadata.
"""
struct Route{R,W,D}
    reader::R
    writer::W
    input::SignalBuffer
    decoded::SignalBuffer
    plans::Vector{FramePlan}
    device::D
    low::Float64
    high::Float64
    actuator::Bool
end
"""
Bind an offline route's source reader and received-copy writer, compiling catalog fields to
slots. Require matching schemas and representable command limits.
"""
function Route(bus,name,catalog,device;max_age_ns=50_000_000,limits=nothing)
    reader = bind_reader(bus,name;max_age_ns)
    writer = bind_writer(bus,Symbol(name,:_rx),:gateway)
    src = SignalBuffer(reader)
    dst = SignalBuffer(writer)
    src.schema.names == dst.schema.names || throw(ArgumentError("route schema"))
    plans, low, high = frame_plans(src,catalog,limits)
    Route(reader,writer,src,dst,plans,device,Float64(low),Float64(high),!isnothing(limits))
end

# Compile the catalog into slot indices once. Both offline and live routes
# use the same validation, bit layout, scaling and command limits.
"""
Validate full, unambiguous catalog coverage and compile signals to buffer slots. Return
plans and numeric limits; command limits must contain zero and fit each encoded field.
"""
function frame_plans(src,catalog,limits)
    slots = Dict(lowercase(n)=>i for (i,n) in enumerate(signal_names(src)))
    plans = FramePlan[]
    used = Int[]
    for msg in catalog
        fields = Tuple{Int,CU.Signal}[]
        for sig in msg.signals
            isfinite(sig.scaling) && sig.scaling > 0 && isfinite(sig.offset) &&
                0 < sig.length <= 32 || throw(ArgumentError("invalid field"))
            slot = slots[lowercase(sig.name)]
            push!(used,slot)
            push!(fields,(slot,sig))
        end
        push!(plans,FramePlan(CP.encode_can_id(msg.canid),fields))
    end
    # A publish represents the full group, so every slot must appear exactly once.
    sort(used) == collect(1:length(src)) && allunique(p.id for p in plans) ||
        throw(ArgumentError("incomplete or ambiguous catalog"))
    low,high = isnothing(limits) ? (-Inf,Inf) : limits
    if !isnothing(limits)
        isfinite(low) && isfinite(high) && low <= 0 <= high || throw(ArgumentError("limits"))
        for plan in plans, (_,s) in plan.fields
            s.offset <= low && high <= s.offset+s.scaling*((1<<s.length)-1) ||
                throw(ArgumentError("limits exceed encoding range"))
        end
    end
    plans, Float64(low), Float64(high)
end

"""
Encode a compiled frame plan from signal values, applying offset/scaling, rounding and
representation clamping. Return an eight-byte CAN frame.
"""
function encode(plan,src)
    bits = UInt64(0)
    for (slot,s) in plan.fields
        raw = clamp((src[slot]-s.offset)/s.scaling,0.,Float64((1<<s.length)-1))
        bits = CU.add_signal(bits,round(UInt64,raw),s)
    end
    CU.CanFrame(plan.id,CU.uint_to_payload(bits))
end
"""
Exchange each planned frame and decode it into route scratch storage. Return DISCONNECTED or
INVALID on transport/ID failure; partial scratch changes are not published here.
"""
function send_frames!(route)
    for plan in route.plans
        frame = exchange(route.device,encode(plan,route.input))
        isnothing(frame) && return DISCONNECTED
        frame.canid == plan.id || return INVALID
        bits = CU.data_to_int(frame.data)
        for (slot,s) in plan.fields
            value = CU.extract_signal(bits,s)*s.scaling+s.offset
            route.decoded[slot] = clamp(value,route.low,route.high)
        end
    end
    SNAPSHOT_OK
end
"""
Send zero through a command route. Throw for a non-command route; this does not publish a
fresh received bus sample.
"""
function zero!(route)
    route.actuator || throw(ArgumentError("not a command route"))
    fill!(route.input,0.)
    send_frames!(route)
end

"""
    transfer!(route; enabled=false, now=nothing)

Read an offline route's source group and exchange its compiled frames. When
enabled, accept a valid new or unchanged snapshot, clamp command values and
publish the decoded group only after all frames succeed. Retain the source
step, simulation time and timestamp. For a disabled or failed read, attempt
zero on command routes and return a failure status without publishing.
"""
function transfer!(route;enabled=false,now=nothing)
    result = read_snapshot!(route.input,route.reader;now)
    m = result.metadata
    valid = enabled && result.status in (SNAPSHOT_OK,UNCHANGED)
    if !valid
        route.actuator && zero!(route) != SNAPSHOT_OK && return DISCONNECTED
        return enabled ? result.status : INVALID
    end
    if route.actuator
        for i in eachindex(route.input.values)
            route.input[i] = clamp(route.input[i],route.low,route.high)
        end
    end
    status = send_frames!(route)
    status == SNAPSHOT_OK || return status
    # Keep the source timestamp so loopback does not extend sample freshness.
    publish!(route.writer,route.decoded,m.step,m.simulation_time;timestamp_ns=m.timestamp_ns)
end
include("LiveGateway.jl")
end
