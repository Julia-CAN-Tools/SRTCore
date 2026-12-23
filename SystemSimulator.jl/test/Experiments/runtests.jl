using Test, SystemSimulator
@testset "coordinator" begin
    seen = UInt64[]
    run_periodic!(() -> length(seen)==3,UInt64(100_000)) do k,now
        push!(seen,k)
    end
    @test all(diff(seen) .> 0)
    b = LocalSignalBus(SignalRegistry([SignalGroup(:x,:a,["x"],["m"])]))
    r = bind_reader(b,:x)
    x = SignalBuffer(r)
    @test_throws ErrorException SystemSimulator.await_step!(x,r,0,0.001)
    publish!(bind_writer(b,:x,:a),x,2,0.)
    @test_throws ErrorException SystemSimulator.await_step!(x,r,1,0.01)
    close!(b)
end
