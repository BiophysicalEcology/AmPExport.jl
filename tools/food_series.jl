# Food arguments of get_* calls in AmP predict files, from the Octave ASTs:
# tables of times and food levels, and what their food levels are.
#
# Usage: julia food_series.jl ast_dir out.tsv

using JSON3

ast_dir, out = ARGS

# Last definition of each variable in a statement list, at any depth
function definitions!(defs, stmts)
    for s in stmts
        s.type == "statement" || continue
        n = s.node
        if n.type == "assign" && n.lhs.type == "identifier"
            defs[String(n.lhs.name)] = n.rhs
        end
        for k in (:body, :clauses, :cases)
            haskey(n, k) || continue
            for c in (k == :body ? [n] : n[k])
                haskey(c, :body) && definitions!(defs, c.body)
            end
        end
    end
    return defs
end

# Second arguments of calls to get_*
food_args!(acc, x) = acc
food_args!(acc, xs::JSON3.Array) = (foreach(x -> food_args!(acc, x), xs); acc)
function food_args!(acc, x::JSON3.Object)
    if get(x, :type, "") == "index" && x.expr.type == "identifier" && startswith(String(x.expr.name), "get_") &&
       first(x.chain).type == "paren" && length(first(x.chain).args) >= 2
        push!(acc, (String(x.expr.name), first(x.chain).args[2]))
    end
    for (k, v) in pairs(x)
        k in (:type, :line, :col, :name, :op, :kind, :value, :text) || food_args!(acc, v)
    end
    return acc
end

# Rows of a table literal, [t f; t f] or [t t; f f]', as (times, levels)
function table(e)
    transposed = e.type == "postfix" && e.op in ("'", ".'")
    transposed && (e = e.operand)
    e.type == "matrix" || return nothing
    rows = [collect(r) for r in e.rows]
    if transposed
        length(rows) == 2 && length(rows[1]) == length(rows[2]) || return nothing
        return rows[1], rows[2]
    end
    all(r -> length(r) == 2, rows) || return nothing
    return first.(rows), last.(rows)
end
element(e) = e.type == "identifier" ? "parameter" : e.type == "constant" ? "number" : "expression"

open(out, "w") do io
    println(io, "species\tfunction\tvariable\trows\tlevels\texample")
    for file in sort(readdir(ast_dir))
        endswith(file, ".json") || continue
        p = JSON3.read(read(joinpath(ast_dir, file), String)).files.predict
        haskey(p, :functions) || continue
        main = first(p.functions)
        defs = definitions!(Dict{String,Any}(), main.body)
        for (fn, arg) in food_args!(Tuple{String,Any}[], main.body)
            name = arg.type == "identifier" ? String(arg.name) : ""
            e = isempty(name) ? arg : get(defs, name, nothing)
            isnothing(e) && continue
            t = table(e)
            isnothing(t) && continue
            times, levels = t
            kinds = unique(element.(levels))
            ex = join((l.type == "identifier" ? String(l.name) : l.type == "constant" ? string(get(l, :value, "")) : "expr" for l in levels), ",")
            println(io, join((file[1:end-5], fn, name, length(times), join(kinds, "+"), ex), '\t'))
        end
    end
end
