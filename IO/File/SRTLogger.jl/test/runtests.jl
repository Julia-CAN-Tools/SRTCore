using Test,SRTLogger,SystemSimulator
bus = LocalSignalBus(SignalRegistry([SignalGroup(:x,:a,["x"],["m"])]);capacity=2)
w = bind_writer(bus,:x,:a)
b = SignalBuffer(w)
for i in 1:4
    b[1] = i
    publish!(w,b,i,i)
end
mktempdir() do dir
    path = joinpath(dir,"test.csv")
    result = record_history!(bind_reader(bus,:x),path,4)
    @test !result.complete && result.dropped == 2 && result.rows == 2
    @test readlines(path) == ["x","3.0","4.0"]
end

@testset "independent history service" begin
    bbus = LocalSignalBus(SignalRegistry([SignalGroup(:x,:model,["x"],["m"])]);capacity=8)
    writer = bind_writer(bbus,:x,:model)
    sample = SignalBuffer(writer)
    stop = Ref(false)
    mktempdir() do dir
        path = joinpath(dir,"live.csv")
        task = @async run_logger!(bind_reader(bbus,:x),path;stop=()->stop[])
        try
            for k in 1:3
                sample[1] = k
                publish!(writer,sample,k,0.01k)
                yield()
            end
        finally
            stop[] = true
        end
        @test fetch(task).complete
        @test readlines(path) == ["x","1.0","2.0","3.0"]
    end
end
