# Run from the sibling checkout so the optional gateway source is present.
using Test
guide = read(joinpath(@__DIR__, "guide.typ"), String)
root = joinpath(@__DIR__, "..", "..")
@testset "Guide excerpts match their sources" begin
    excerpts = eachmatch(r"#source\(\"([^\"\n]+)\"\)\n```(?:julia|toml|cpp|c)\n(.*?)\n```"s, guide)
    checked = 0
    for excerpt in excerpts
        path, code = excerpt.captures
        @test occursin(code, read(joinpath(root, path), String))
        checked += 1
    end
    @test checked == count(r"^```(?:julia|toml|cpp|c)$"m, guide) > 0
end
