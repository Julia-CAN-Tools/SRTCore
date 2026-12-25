using SRTGateway, SRTGateway.Profiles, JSON
Base.exit_on_sigint(false)
d = Dashboard("bench","Response bench",Dict("gain"=>"1","response"=>"1","running"=>"1"),[
    Metric("output","Response","response"), Series("plot","Step response","response","gain"),
    Parameter("gain","Gain","gain",0,5)])
SRTGateway.serve(JSON.parse(JSON.json(d);dicttype=Dict{String,Any});fixture=true,port=8072)
