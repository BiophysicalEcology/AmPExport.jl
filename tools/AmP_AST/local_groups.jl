# Groups of local functions in predict files by the hash of their normal form.
# Usage: julia local_groups.jl ast_dir
include(joinpath(@__DIR__, "AmP_AST.jl"))
using .AmP_AST, JSON3

ast_dir = ARGS[1]
trees = load_trees(ast_dir)
lib = JSON3.read(read(joinpath(dirname(normpath(ast_dir)), "ast_lib", "parscomp_st.json"), String))
compound = compound_parameters(load_tree(lib))
groups = Dict{UInt64,Vector{Tuple{String,Symbol}}}()
custom = 0
for (s, t) in trees
    (isnothing(t) || length(t.functions) < 2) && continue
    global custom += 1
    for (name, h) in local_hashes(t, Context(; compound))
        push!(get!(groups, h, Tuple{String,Symbol}[]), (s, name))
    end
end
sizes = sort!([length(unique(first.(m))) for m in values(groups)]; rev=true)
println("species with local functions: ", custom, ", local functions: ", sum(length, values(groups)), ", distinct: ", length(groups))
println("shared by 2+ species: ", count(>=(2), sizes), " (", sum(filter(>=(2), sizes)), " uses), singletons: ", count(==(1), sizes))
for (h, m) in first(sort!(collect(groups); by=x -> -length(x[2])), 25)
    names = unique(last.(m))
    println(length(unique(first.(m))), "\t", join(first(names, 4), ","), length(names) > 4 ? ",…" : "")
end
