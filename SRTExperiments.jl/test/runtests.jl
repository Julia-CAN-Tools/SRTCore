using Test, SRTExperiments
@testset "explicit clock policies" begin
    @test experiment_clock(0.25,0.1;policy=:range) == collect(0.:0.1:0.25)
    @test experiment_clock(0.25,0.1;policy=:floor) == collect(range(0.;step=0.1,length=3))
    @test_throws ArgumentError experiment_clock(1.,0.;policy=:range)
    @test_throws ArgumentError experiment_clock(1.,0.1;policy=:unknown)
end
