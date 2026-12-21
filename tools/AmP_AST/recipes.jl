# Group AmP data sets by the normal form of their prediction.
#
# Usage: julia recipes.jl ast_dir json_dir entries_dir out_dir
# Writes out_dir/recipes.tsv (species, data set, recipe, scale, temperatures, offset) and
# out_dir/recipe_groups.tsv (recipe, data sets, species, example, its source lines).

include(joinpath(@__DIR__, "AmP_AST.jl"))
using .AmP_AST
using .AmP_AST: NOSYM
using JSON3

ast_dir, json_dir, entries_dir, out_dir = ARGS

datasets(s) = (f = joinpath(json_dir, "$s.json"); isfile(f) ? Set(Symbol.(keys(JSON3.read(read(f, String)).data))) : Set{Symbol}())

# Source lines of the units an output depends on
function source(s, p::Program, x)
    lines = readlines(joinpath(entries_dir, s, "predict_$s.m"))
    ls = sort!(unique(p.tree.line[p.units[i].node] for i in slice(p, x)))
    return join((strip(replace(lines[l], '\t' => ' ')) for l in ls if 0 < l <= length(lines)), " ⏎ ")
end

function main()
    trees = load_trees(ast_dir)
    lib = JSON3.read(read(joinpath(dirname(normpath(ast_dir)), "ast_lib", "parscomp_st.json"), String))
    compound = compound_parameters(load_tree(lib))
    rows = Tuple{String,Symbol,UInt64,Float64,String,Symbol}[]
    groups = Dict{UInt64,Vector{Tuple{String,Symbol}}}()
    programs = Dict{String,Program}()
    elapsed = @elapsed for s in sort(collect(keys(trees)))
        t = trees[s]
        isnothing(t) && continue
        ds = datasets(s)
        p = Program(t)
        programs[s] = p
        locals = local_hashes(t, Context(; datasets=ds, compound))
        for x in outputs(p)
            n = Normal(p, Context(; data=x, datasets=ds, locals, compound))
            shift, value = offset(output_value(n, x), n.c.names)
            factor, core = scale(value)
            h = phash(core)
            push!(rows, (s, x, h, factor, join(sort!(collect(n.c.temperatures)), ","), shift))
            push!(get!(groups, h, Tuple{String,Symbol}[]), (s, x))
        end
    end
    ids = Dict(h => i for (i, h) in enumerate(sort!(collect(keys(groups)); by=h -> -length(groups[h]))))
    mkpath(out_dir)
    open(joinpath(out_dir, "recipes.tsv"), "w") do io
        println(io, "species\tdata\trecipe\tscale\ttemperature\toffset")
        for (s, x, h, f, T, o) in rows
            println(io, s, '\t', x, '\t', ids[h], '\t', f, '\t', T, '\t', o == NOSYM ? "" : o)
        end
    end
    open(joinpath(out_dir, "recipe_groups.tsv"), "w") do io
        println(io, "recipe\tdata_sets\tspecies\texample\tsource")
        for (h, i) in sort!(collect(ids); by=last)
            m = groups[h]
            s, x = first(m)
            println(io, i, '\t', length(m), '\t', length(unique(first.(m))), '\t', "$s:$x", '\t', source(s, programs[s], x))
        end
    end
    sizes = [length(m) for m in values(groups)]
    println("data sets ", length(rows), ", recipes ", length(groups), ", normal forms in ", round(elapsed; digits=1), " s")
    for (lo, hi) in ((100, typemax(Int)), (10, 99), (2, 9), (1, 1))
        sel = filter(n -> lo <= n <= hi, sizes)
        println(hi == typemax(Int) ? "$lo+" : "$lo-$hi", ": ", length(sel), " recipes, ", sum(sel; init=0), " data sets")
    end
end
main()
