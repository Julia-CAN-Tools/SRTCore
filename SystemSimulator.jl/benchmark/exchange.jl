using SystemSimulator

function measure!(pub,rd,w,r,src,dst)
    for k in eachindex(pub)
        t = monotonic_ns()
        publish!(w,src,k,k*0.01) == SNAPSHOT_OK || error("publish")
        mid = monotonic_ns()
        read_snapshot!(dst,r).status == SNAPSHOT_OK || error("read")
        finish = monotonic_ns()
        pub[k],rd[k] = mid-t,finish-mid
    end
end
function report(bus)
    try
        r = bind_reader(bus,:x)
        w = bind_writer(bus,:x,:plant)
        src,dst = SignalBuffer(w),SignalBuffer(r)
        measure!(zeros(UInt64,1),zeros(UInt64,1),w,r,src,dst)
        pub = zeros(UInt64,100000)
        rd = similar(pub)
        bytes = @allocated measure!(pub,rd,w,r,src,dst)
        println(typeof(bus)," allocated bytes = ",bytes)
        for (name,values) in (("publish",pub),("read",rd))
            sort!(values)
            println(name," ns p50/p95/p99/max ",Int.(values[[50000,95000,99000,end]]))
        end
    finally
        close!(bus)
    end
end
registry = SignalRegistry([SignalGroup(:x,:plant,["x$i" for i=1:6],fill("1",6))])
report(LocalSignalBus(registry))
report(SharedMemoryBus(registry))

# Reserve space for warmup and the whole measurement so every publication
# includes the staging copy even without a concurrent telemetry consumer.
pair_registry = SignalRegistry((registry.groups...,SignalGroup(:u,:controller,["u"],["1"])))
report(ControlBus(pair_registry;capacity=100_001))
