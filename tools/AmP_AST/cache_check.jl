include(joinpath(@__DIR__, "AmP_AST.jl")); using .AmP_AST
t1 = @elapsed trees = load_trees(ARGS[1])
t2 = @elapsed trees = load_trees(ARGS[1])
println(length(trees), " trees; build ", round(t1; digits=1), " s, cached load ", round(t2; digits=2), " s")
