using Test, SRTCANGateway, SystemSimulator
import J1939Parser as CP
const message = CP.CanMessage("Torque",CP.CanId(3,0xff,1,0x10),
                             [CP.Signal("Torque",1,1,16,0.01,-200.)])
bus = LocalSignalBus(virtual_registry(SignalRegistry([
    SignalGroup(:controller_command,:model,["torque"],["Nm"])])))
w = bind_writer(bus,:controller_command,:model)
route = Route(bus,:controller_command,[message],Loopback();limits=(-200.,200.),max_age_ns=10)
src = SignalBuffer(w)
src[1] = 10.25
publish!(w,src,0,0.;timestamp_ns=10)
@test transfer!(route;enabled=true,now=20) == SNAPSHOT_OK
@test route.decoded[1] == 10.25
@test SRTCANGateway.encode(route.plans[1],src).data == CP.encode(message,Dict("Torque"=>10.25)).data
@test transfer!(route;enabled=true,now=21) == STALE
@test route.decoded[1] == 0
src[1] = NaN
publish!(w,src,1,0.1)
@test transfer!(route;enabled=true) == INVALID
@test route.decoded[1] == 0

struct MissingFrame end
SRTCANGateway.exchange(::MissingFrame,frame) = nothing
@testset "dropped frame cannot refresh state" begin
    reg = SignalRegistry([SignalGroup(:plant_state,:plant,["torque"],["Nm"])])
    b = LocalSignalBus(virtual_registry(reg))
    output = bind_writer(b,:plant_state,:plant)
    publish!(output,SignalBuffer(output),0,0.;timestamp_ns=1)
    link = Route(b,:plant_state,[message],MissingFrame())
    @test transfer!(link;enabled=true,now=2) == DISCONNECTED
    r = bind_reader(b,:plant_state_rx)
    @test read_snapshot!(SignalBuffer(r),r).status == NO_DATA
end

@testset "bounds and shutdown" begin
    src[1] = 250.
    publish!(w,src,2,0.2;timestamp_ns=monotonic_ns())
    now = monotonic_ns()
    @test transfer!(route;enabled=false,now) == INVALID
    @test all(iszero,route.decoded.values)
    stamp = monotonic_ns()
    publish!(w,src,3,0.3;timestamp_ns=stamp)
    @test transfer!(route;enabled=true,now=stamp) == SNAPSHOT_OK
    @test route.decoded[1] == 200.
    @test zero!(route) == SNAPSHOT_OK
    @test route.decoded[1] == 0.
end

# The device double has no model references and opens no hardware interfaces.
mutable struct TestDevice
    frames::Vector{Any}
end
SRTCANGateway.send_frame!(d::TestDevice,frame) = push!(d.frames,frame)
SRTCANGateway.read_frame!(d::TestDevice) = isempty(d.frames) ? nothing : popfirst!(d.frames)

@testset "independent live routes" begin
    reg = SignalRegistry([SignalGroup(:command,:model,["torque"],["Nm"]),
                          SignalGroup(:received,:gateway,["torque"],["Nm"])])
    b = LocalSignalBus(reg)
    output = bind_writer(b,:command,:model)
    sample = SignalBuffer(output)
    tx = TransmitRoute(b,:command,[message];limits=(-200.,200.),max_age_ns=10)
    rx = ReceiveRoute(b,:received,:gateway,[message];limits=(-200.,200.))
    device = TestDevice(Any[])
    sample[1] = 12.34
    publish!(output,sample,0,0.;timestamp_ns=10)
    @test transmit!(tx,device;now=20) == SNAPSHOT_OK
    @test receive!(rx,popfirst!(device.frames);stamp=20) == SNAPSHOT_OK
    reader = bind_reader(b,:received)
    received = SignalBuffer(reader)
    @test read_snapshot!(received,reader;now=20).status == SNAPSHOT_OK
    @test received[1] ≈ 12.34
    @test transmit!(tx,device;now=20) == UNCHANGED
    @test isempty(device.frames)
    @test transmit!(tx,device;now=21) == STALE
    @test receive!(rx,popfirst!(device.frames);stamp=21) == SNAPSHOT_OK
    @test read_snapshot!(received,reader;now=21).status == SNAPSHOT_OK
    @test received[1] == 0
end

@testset "live receive waits for complete ordered frame sets" begin
    catalog = [message,CP.CanMessage("Position",CP.CanId(3,0xff,2,0x10),
                                     [CP.Signal("Position",1,1,16,0.01,-200.)])]
    groups = [SignalGroup(:output,:model,["torque","position"],["Nm","m"]),
              SignalGroup(:input,:gateway,["torque","position"],["Nm","m"])]
    b = LocalSignalBus(SignalRegistry(groups))
    writer = bind_writer(b,:output,:model)
    sample = SignalBuffer(writer)
    sample[1],sample[2] = 1.,2.
    tx = TransmitRoute(b,:output,catalog;max_age_ns=100)
    rx = ReceiveRoute(b,:input,:gateway,catalog;window_ns=5)
    reader = bind_reader(b,:input)
    output = SignalBuffer(reader)
    device = TestDevice(Any[])
    publish!(writer,sample,0,0.;timestamp_ns=100)
    @test transmit!(tx,device;now=100) == SNAPSHOT_OK
    first_frame,second_frame = device.frames
    @test receive!(rx,first_frame;stamp=100) == NO_DATA
    @test read_snapshot!(output,reader;now=100).status == NO_DATA
    @test receive!(rx,second_frame;stamp=106) == STALE
    @test receive!(rx,second_frame;stamp=107) == NO_DATA
    @test read_snapshot!(output,reader;now=107).status == NO_DATA
    @test receive!(rx,first_frame;stamp=110) == NO_DATA
    @test receive!(rx,second_frame;stamp=114) == SNAPSHOT_OK
    result = read_snapshot!(output,reader;now=114)
    @test result.status == SNAPSHOT_OK
    @test result.metadata.timestamp_ns == 110
    @test output.values == [1.,2.]
end

@testset "SocketCAN extended data filter" begin
    f = SRTCANGateway.data_filter(UInt32(0x0cff0110))
    @test f.can_id == 0x8cff0110
    @test f.can_mask == 0xdfffffff
    @test f.can_mask & 0x20000000 == 0
end
