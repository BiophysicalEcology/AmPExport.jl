# Food tables passed to get_* functions: their layout and what their food levels are
include(joinpath(@__DIR__, "AmP_AST.jl")); using .AmP_AST
using .AmP_AST: kind, sym, children, child, nkids, MatrixLit, Postfix, Row, Identifier, NumberConst, NOSYM
using JSON3
ast_dir, json_dir = ARGS
function table(t, n)
    transposed = kind(t, n) == Postfix
    transposed && (n = child(t, n, 1))
    kind(t, n) == MatrixLit || return nothing
    rows = [collect(children(t, r)) for r in children(t, n)]
    transposed ? (length(rows) == 2 ? (rows[1], rows[2]) : nothing) :
        (all(r -> length(r) == 2, rows) ? (first.(rows), last.(rows)) : nothing)
end
element(t, e) = kind(t, e) == Identifier ? "parameter" : kind(t, e) == NumberConst ? "number" : "expression"
counts = Dict{String,Int}(); examples = Dict{String,String}(); species = Set{String}()
el = @elapsed for f in sort(filter(f -> endswith(f, ".json"), readdir(ast_dir)))
    s = f[1:end-5]
    t = load_predict(ast_dir, s)
    isnothing(t) && continue
    jf = joinpath(json_dir, f)
    vars = isfile(jf) ? Set(Symbol.(keys(JSON3.read(read(jf, String)).data))) : Set{Symbol}()
    p = Program(t)
    seen = Set{Int32}()
    for x in outputs(p), (i, c, name) in calls(p, slice(p, x), vars)
        startswith(string(name), "get_") && length(call_args(t, c)) >= 2 || continue
        a = call_args(t, c)[2]
        d, changes = definition(p, i, a)
        d in seen && continue
        push!(seen, d)
        tb = table(t, d)
        isnothing(tb) && continue
        k = join(sort(unique(element.(Ref(t), tb[2]))), "+")
        counts[k] = get(counts, k, 0) + 1
        push!(species, s)
        haskey(examples, k) || (examples[k] = "$s $x $name")
    end
end
write("/home/raf/dev/AmP_entries/slices/tf_ast.txt", join(sort(collect(species)), "\n") * "\n")
println("species with food tables: ", length(species), ", ", round(el; digits=1), " s")
for (k, n) in counts
    println(n, "  ", k, "  e.g. ", examples[k])
end
