using Test, SystemSimulator
const registry = SignalRegistry([SignalGroup(:state,:plant,["x","v"],["m","m/s"])])
function exchange(w,r,b,d)
    publish!(w,b,3,0.1)
    read_snapshot!(d,r)
    nothing
end
function suite(bus)
    r = bind_reader(bus,:state; max_age_ns=10)
    h = bind_reader(bus,:state)
    @test_throws ArgumentError bind_writer(bus,:state,:bad)
    w = bind_writer(bus,:state,:plant)
    @test_throws ArgumentError bind_writer(bus,:state,:plant)
    b,d = SignalBuffer(w),SignalBuffer(r)
    @test read_snapshot!(d,r).status == NO_DATA
    @test_throws ArgumentError publish!(w,SignalBuffer(["v","x"]),0,0)
    for k in 1:3
        b[1] = k
        @test publish!(w,b,k,k;timestamp_ns=k) == SNAPSHOT_OK
    end
    @test read_history!(d,h).dropped == 1
    @test d[1] == 2
    @test read_snapshot!(d,r;now=13).status == SNAPSHOT_OK
    @test d[1] == 3
    @test read_snapshot!(d,r;now=13).status == UNCHANGED
    @test read_snapshot!(d,r;now=14).status == STALE
    b[1] = NaN
    publish!(w,b,3,3)
    @test read_snapshot!(d,r).status == INVALID
    @test d[1] == 3
    b[1] = 4
    exchange(w,h,b,d)
    @test (@allocated exchange(w,h,b,d)) == 0
    close!(bus)
    @test read_snapshot!(d,r).status == DISCONNECTED
end
