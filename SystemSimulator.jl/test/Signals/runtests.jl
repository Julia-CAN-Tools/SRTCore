include("conformance.jl")
@test_throws ArgumentError SignalGroup(:g,:a,["x","x"],["1","1"])
@test_throws ArgumentError SignalRegistry([registry.groups...,registry.groups...])
suite(LocalSignalBus(registry;capacity=2))
