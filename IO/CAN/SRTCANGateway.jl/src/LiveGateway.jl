export TransmitRoute, ReceiveRoute, transmit!, receive!, run_gateway!, open_can, close_can

# A live gateway has separate TX and RX bindings. It never owns a model.
# Device methods are also usable with an in-memory test transport.
"""
Write one extended CAN frame without waiting for socket write readiness. Propagate driver
errors to the service caller.
"""
send_frame!(device::CI.SocketCanDriver, frame) = CI.write(device, frame.canid, frame.data;
nonblocking=true)
"""
Poll a CAN device once and return a full extended data frame or nothing. Ignore short,
remote-request and error frames.
"""
function read_frame!(device::CI.SocketCanDriver)
    raw = CI.read(device; timeout_ms=0)
    isnothing(raw) && return nothing
    # Accept only full extended data frames. RTR/error flags are invalid.
    raw.can_dlc == 8 && raw.can_id & ~CI.CAN_EFF_MASK == CI.CAN_EFF_FLAG ||
        return nothing
    CU.CanFrame(raw.can_id & CI.CAN_EFF_MASK, raw.data)
end

"""Open a prepared Linux CAN interface. Physical use requires explicit opt-in."""
function open_can(interface::AbstractString; physical=false)
    details = read(`ip -details link show dev $interface`, String)
    occursin(r"<[^>]*\bUP\b", details) || error("CAN interface is down")
    virtual = occursin(r"(?m)^\s*vcan(?:\s|$)", details)
    physical || virtual || error("physical CAN requires physical=true")
    virtual || occursin(r"(?m)^\s*can(?:\s|$)", details) || error("expected SocketCAN interface")
    CI.SocketCanDriver(String(interface))
end

"""
Close the owned SocketCAN driver using its idempotent close operation.
"""
close_can(device::CI.SocketCanDriver) = CI.close(device)

"""
Source reader, reusable sample, compiled frame plans and optional command
limits. Treat the route as single-owner state. Transmitting consumes a new bus
snapshot and sends one frame per plan through the separately supplied device.
"""
struct TransmitRoute{R}
    reader::R
    sample::SignalBuffer
    plans::Vector{FramePlan}
    low::Float64
    high::Float64
    command::Bool
end

"""
Bind a source reader and compile frame plans before live transmission. max_age_ns sets
freshness; supplying limits identifies a command route.
"""
function TransmitRoute(bus, group, catalog; max_age_ns=50_000_000, limits=nothing)
    reader = bind_reader(bus, group; max_age_ns)
    sample = SignalBuffer(reader)
    plans, low, high = frame_plans(sample, catalog, limits)
    TransmitRoute(reader, sample, plans, low, high, limits !== nothing)
end

"""
Encode and send every frame from the route's current sample. Return SNAPSHOT_OK after all
sends; driver failures propagate.
"""
function send_sample!(route::TransmitRoute, device)
    for plan in route.plans
        send_frame!(device, encode(plan, route.sample))
    end
    SNAPSHOT_OK
end

"""
Send zero through a command route. Throw for a non-command route; this does not publish a
fresh received bus sample.
"""
function zero!(route::TransmitRoute, device)
    route.command || throw(ArgumentError("not a command route"))
    fill!(route.sample, 0.0)
    send_sample!(route, device)
end

"""
    transmit!(route::TransmitRoute, device; now=nothing)

Send a complete frame set for a new valid snapshot. Values on command routes
are clamped before encoding. Return UNCHANGED without writing when the reader
has already seen the valid sample. For other read statuses, command routes
attempt to send zero before returning the original status. Driver errors
propagate, so a send can fail after earlier frames have already gone out.
"""
function transmit!(route::TransmitRoute, device; now=nothing)
    result = read_snapshot!(route.sample, route.reader; now)
    if result.status == SNAPSHOT_OK
        # Clamp engineering values before quantization into payload bits.
        if route.command
            for i in eachindex(route.sample.values)
                route.sample[i] = clamp(route.sample[i], route.low, route.high)
            end
        end
        return send_sample!(route, device)
    elseif result.status == UNCHANGED
        return UNCHANGED
    end
    route.command && zero!(route, device)
    result.status
end

"""
Destination writer and scratch state for a partial ordered frame set. The
first frame establishes the acquisition timestamp. The route publishes with
a local sequence only after every frame in the set has arrived.
"""
mutable struct ReceiveRoute{W}
    writer::W
    sample::SignalBuffer
    plans::Vector{FramePlan}
    low::Float64
    high::Float64
    window_ns::UInt64
    next_frame::Int
    first_stamp::UInt64
    sequence::UInt64
    epoch::UInt64
end

"""
Claim a received group's writer and allocate ordered frame assembly state. Require a
positive window_ns and a complete catalog; limits clamp decoded values.
"""
function ReceiveRoute(bus, group, owner, catalog; limits=nothing, window_ns=5_000_000)
    window_ns > 0 || throw(ArgumentError("receive window"))
    writer = bind_writer(bus, group, owner)
    sample = SignalBuffer(writer)
    plans, low, high = frame_plans(sample, catalog, limits)
    ReceiveRoute(writer, sample, plans, low, high, UInt64(window_ns), 1, UInt64(0), UInt64(0), UInt64(0))
end

"""
    receive!(route::ReceiveRoute, frame; stamp=monotonic_ns())

Decode one frame into scratch storage and publish only after the ordered
catalog is complete. For a partial set or an unexpected ID, return NO_DATA.
For an expired window or a timestamp that goes backwards, reset assembly and
return STALE. On publication, use the first frame's local acquisition time
and the receiver's own sequence. Supply timestamps from one monotonic clock.
"""
function receive!(route::ReceiveRoute, frame; stamp=monotonic_ns())
    # A first frame always starts a fresh set. Do not combine fragments across
    # a timeout, duplicate first frame, or unexpected ordering.
    if frame.canid == first(route.plans).id
        route.next_frame = 1
        route.first_stamp = stamp
    elseif route.next_frame == 1
        return NO_DATA
    end
    if stamp < route.first_stamp || stamp - route.first_stamp > route.window_ns
        route.next_frame = 1
        return STALE
    end
    plan = route.plans[route.next_frame]
    if frame.canid != plan.id
        # Ignore traffic for unrelated identifiers; discard out-of-order
        # fragments belonging to this catalog.
        if any(p -> p.id == frame.canid, route.plans)
            route.next_frame = 1
        end
        return NO_DATA
    end
    bits = CU.data_to_int(frame.data)
    for (slot, signal) in plan.fields
        value = CU.extract_signal(bits, signal) * signal.scaling + signal.offset
        route.sample[slot] = clamp(value, route.low, route.high)
    end
    # Scratch changes become visible only after the final expected frame.
    route.next_frame += 1
    route.next_frame <= length(route.plans) && return NO_DATA
    route.next_frame = 1
    route.sequence == 0 && (route.epoch = route.first_stamp)
    route.sequence += 1
    # The existing protocol carries no sender timestamp or sequence. Use
    # local acquisition time and the receiver's own monotonically increasing
    # sample number; model ticks never compare a remote step number.
    publish!(route.writer, route.sample, route.sequence, (route.first_stamp-route.epoch)/1e9;
             timestamp_ns=route.first_stamp)
end

"""
Configure exact extended-ID SocketCAN filters for a route. The generic transport hook is a
no-op for in-memory devices.
"""
configure_rx!(device, route) = nothing
# CAN_ERR_FLAG in a SocketCAN filter mask selects error traffic. Match
# extended data frames by identifier, EFF and RTR only.
const CAN_RTR_FLAG = UInt32(0x40000000)
data_filter(id) = CI.CanFilter(id | CI.CAN_EFF_FLAG,
                              CI.CAN_EFF_MASK | CI.CAN_EFF_FLAG | CAN_RTR_FLAG)

function configure_rx!(device::CI.SocketCanDriver, route)
    filters = [data_filter(plan.id) for plan in route.plans]
    CI.set_filters!(device, filters)
end

"""
Run only CAN I/O. Poll RX independently of the model and transmit at the
configured release period. All useful state is exchanged through the bus.
The caller owns the device and can run this function in a separate process.
"""
function run_gateway!(tx::TransmitRoute, rx::ReceiveRoute, tx_device, rx_device=tx_device;
                      stop=()->false, period_ns=UInt64(10_000_000),
                      poll_ns=UInt64(1_000_000), max_frames=64)
    period_ns > 0 && poll_ns > 0 && max_frames > 0 || throw(ArgumentError("gateway timing"))
    next_tx = Ref{UInt64}(monotonic_ns())
    try
        configure_rx!(rx_device, rx)
        run_periodic!(() -> stop() || bus_status(tx.reader.bus) != SNAPSHOT_OK,
                      UInt64(poll_ns)) do _, now
            # Bound the per-release work. A flood cannot starve transmission.
            for _ in 1:max_frames
                frame = read_frame!(rx_device)
                isnothing(frame) && break
                receive!(rx, frame; stamp=monotonic_ns())
            end
            if now >= next_tx[]
                transmit!(tx, tx_device)
                next_tx[] += ((now-next_tx[]) ÷ period_ns + 1) * period_ns
            end
        end
    finally
        tx.command && zero!(tx, tx_device)
    end
end
