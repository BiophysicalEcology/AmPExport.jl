# Time loading every predict file into a Tree
include(joinpath(@__DIR__, "AmP_AST.jl")); using .AmP_AST: load_predict, Unknown
ast_dir = ARGS[1]
files = sort(filter(f -> endswith(f, ".json"), readdir(ast_dir)))
load_predict(ast_dir, files[1][1:end-5])
nodes = Ref(0); failed = Ref(0); unknown = Dict{Symbol,Int}()
t = @elapsed for f in files
    tr = load_predict(ast_dir, f[1:end-5])
    isnothing(tr) && (failed[] += 1; continue)
    nodes[] += length(tr.kind)
    for (k, s) in zip(tr.kind, tr.sym)
        k == Unknown && (unknown[s] = get(unknown, s, 0) + 1)
    end
end
println("files ", length(files), ", failed ", failed[], ", nodes ", nodes[], ", ", round(t; digits=1), " s; unknown ", unknown)
