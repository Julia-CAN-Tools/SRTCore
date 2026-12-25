using Test, JSON, UUIDs, SRTGateway, SRTGateway.Profiles
const G=SRTGateway
const example=JSON.parsefile(joinpath(@__DIR__,"../../SRTStudio/contracts/v1/example.json"))
@testset "contract and snapshots" begin
    h=G.Hub()
    G.reset!(h,typemax(UInt64),24,example.schema.signals,10,2)
    for (k,t,z) in [(1,0.,3.),(3,.02,NaN),(9,.08,4.)]
        G.appendrow!(h,G.Row(k,t,[z,5.]))
    end
    p,i=G.packet(h,1,3,false)
    @test i==2
    @test JSON.parse(JSON.json(p))==example.batch
    @test G.packet(h,3,3,true)[1].first=="9"
    for k in 10:13000
        G.appendrow!(h,G.Row(k,k/100,[4.,5.]))
    end
    @test length(h.rows)==12500 && G.row(h,h.count).step==13000
end
@testset "V2 decoding and gap accounting" begin
    io=IOBuffer()
    fields=[(;name="z",id=G._signal_id("z"),unit="m",group="",average=false,writable=false,
        command="",min=nothing,max=nothing)]
    raw=collect(codeunits(JSON.json((;signals=fields,stride=2,batch=2,period_ms=10))))
    G._write_v2_header(io,2,5,1,raw)
    G._write_batch(io,1,0.,2,[1.,2.])
    G._write_batch(io,3,.02,1,[2.])
    G._write_batch(io,7,.06,1,[3.])
    seekstart(io)
    h=G.Hub()
    @test_throws EOFError G.ingest!(h,io)
    @test h.count==3 && h.gaps==1
    @test G.row(h,2).time==.02
    @test_throws ErrorException G.ingest!(h,IOBuffer(zeros(UInt8,64)))
end
@testset "fixture only" begin
    f=G.Fixture()
    h=G.Hub()
    G.reset!(h,42,5,[1],10,1)
    h.received=time_ns()
    d=Dict{String,Any}("op"=>"gain","value"=>3.0,"unit"=>"1","id"=>string(uuid4()),
        "owner"=>string(uuid4()),"session"=>"42","token"=>f.token)
    @test G.apply!(h,nothing,d)==403
    @test G.apply!(h,f,merge(d,Dict("session"=>"2")))==403
    @test G.apply!(h,f,merge(d,Dict("token"=>"")))==403
    h.received=time_ns()
    @test G.apply!(h,f,merge(d,Dict("value"=>6.)))==422
    @test G.apply!(h,f,d)==200 && f.gain==3
    @test G.apply!(h,f,d)==409
    @test G.apply!(h,f,merge(d,Dict("owner"=>string(uuid4()),"id"=>string(uuid4()))))==409
    h.connected=false
    @test G.apply!(h,f,d)==409
end
@testset "profiles" begin
    p=Metric("m","Height","z")
    @test_throws ErrorException Dashboard("a","b",Dict("z"=>"m"),[p,p])
    @test_throws ErrorException Dashboard("a","b",Dict("z"=>"m","v"=>"m/s"),[Series("a","mixed","z","v")])
    @test_throws ErrorException Dashboard("a","b",Dict("z"=>"m"),[Parameter("a","bad","z",5,1)])
end

@testset "local simulator lifecycle" begin
    h=G.Hub()
    sim=G.LocalSimulation(sample=k->[Float64(k)],signals=[(;name="z",unit="m")],steps=100)
    G.initialize!(h,sim)
    session=h.schema.session
    @test h.playback=="Stopped" && h.count==1
    @test G.perform!(h,sim,"start",nothing)
    @test !G.perform!(h,sim,"reset",nothing)
    G.appendrow!(h,G.Row(1,.01,[1.]))
    @test G.perform!(h,sim,"stop",nothing)
    @test G.perform!(h,sim,"start",nothing) && h.count==2
    @test G.perform!(h,sim,"stop",nothing)
    @test G.perform!(h,sim,"reset",nothing)
    @test h.schema.session!=session && h.count==1 && G.row(h,1).time==0
    @test !G.perform!(h,sim,"gain",nothing)
end
