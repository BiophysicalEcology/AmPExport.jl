# Model components each predict file uses, as features per species.
#
# Usage: julia features.jl ast_dir json_dir lib_dir out_dir
# Writes out_dir/features.tsv: species, feature, value. Features:
#   unused     a parameter of the entry predict never uses
#   tempcorr   the parameters of a temperature correction
#   library    a DEBtool_M function predict calls
#   local      a local function predict defines
#   ode        a local function solved with an ODE solver
#   tempcorr in   a local function with a temperature correction
#   food series   a DEBtool_M function given food levels at times
#   threshold  a maturity threshold predict uses
#   male       a male parameter predict uses

include(joinpath(@__DIR__, "AmP_AST.jl"))
using .AmP_AST
using .AmP_AST: Identifier, Index, Paren, FcnHandle, Field, MatrixLit, Postfix, Assign, kind, sym, child, children, nkids, uses!, function_body
using JSON3

ast_dir, json_dir, lib_dir, out_dir = ARGS

const LIBRARY = Set(Symbol(first(splitext(f))) for (_, _, fs) in walkdir(lib_dir) for f in fs if endswith(f, ".m"))
# Names each compound parameter of parscomp_st is computed from, p.z read as z
function compound_names(t)
    p = Program(t)
    out = Dict{Symbol,Vector{Symbol}}()
    for u in p.units
        names = copy(u.uses)
        fields!(names, t, u.node)
        for d in u.defs
            append!(get!(out, d, Symbol[]), names)
        end
    end
    return out
end
function fields!(acc, t, node)
    kind(t, node) == Field && push!(acc, sym(t, node))
    for c in children(t, node)
        fields!(acc, t, c)
    end
    return acc
end
const COMPOUND = compound_names(load_tree(JSON3.read(read(joinpath(dirname(normpath(ast_dir)), "ast_lib", "parscomp_st.json"), String))))
const SOLVERS = Set([:ode45, :ode23, :ode15s, :ode23s, :ode113])

parameters(s) = (f = joinpath(json_dir, "$s.json");
    isfile(f) ? Set(Symbol.(keys(JSON3.read(read(f, String)).parameters))) : Set{Symbol}())

# Names node depends on, following the definitions of variables in p
closure!(acc::Set{Symbol}, p::Program, node) = closure!(acc, p, uses!(Symbol[], p.tree, node))
function closure!(acc::Set{Symbol}, p::Program, todo::Vector{Symbol})
    while !isempty(todo)
        v = pop!(todo)
        v in acc && continue
        push!(acc, v)
        v in p.defined || continue
        for u in p.units
            v in u.defs && append!(todo, u.uses)
        end
    end
    return acc
end

# Calls in the subtree of node: f(...) with f not a variable
function each_call(f, p::Program, node)
    t = p.tree
    if kind(t, node) == Index && kind(t, child(t, node, 1)) == Identifier && nkids(t, node) >= 2 &&
            kind(t, child(t, node, 2)) == Paren && !(sym(t, child(t, node, 1)) in p.defined)
        f(sym(t, child(t, node, 1)), children(t, child(t, node, 2)))
    end
    for c in children(t, node)
        each_call(f, p, c)
    end
end

# A matrix of two rows or two columns, e.g. food levels at times
function is_table(t, n)
    kind(t, n) == Postfix && (n = child(t, n, 1))
    kind(t, n) == MatrixLit || return false
    rows = children(t, n)
    return length(rows) == 2 || (length(rows) > 1 && all(r -> nkids(t, r) == 2, rows))
end
# A variable defined as a table
is_table(p::Program, n) = kind(p.tree, n) == Identifier && any(p.units) do u
    kind(p.tree, u.node) == Assign && u.defs == [sym(p.tree, n)] && !u.partial && is_table(p.tree, child(p.tree, u.node, 2))
end

# Male parameters: z_m or E_Hpm for z or E_Hp
male(v::Symbol, pars) = (s = string(v);
    (endswith(s, "_m") && Symbol(s[1:end-2]) in pars) || (endswith(s, "m") && startswith(s, "E_H") && Symbol(s[1:end-1]) in pars))

function features(s, t)
    out = Tuple{String,String}[]
    pars = parameters(s)
    used = Set{Symbol}()
    locals = Set(sym(t, f) for f in t.functions)
    for f in t.functions
        p = Program(t, f)
        for u in p.units
            union!(used, u.uses)
        end
        each_call(p, function_body(t, f)) do name, args
            if name == :tempcorr && length(args) >= 3
                ns = closure!(Set{Symbol}(), p, args[3])
                push!(out, ("tempcorr", join(sort!(collect(intersect(ns, pars))), ",")))
                # Corrections inside local functions may vary in time
                f == first(t.functions) || push!(out, ("tempcorr in", string(sym(t, f))))
            elseif name in SOLVERS && !isempty(args)
                a = args[1]
                kind(t, a) == FcnHandle && push!(out, ("ode", string(sym(t, a))))
            elseif name in LIBRARY && !(name in locals)
                push!(out, ("library", string(name)))
                length(args) >= 2 && is_table(p, args[2]) && push!(out, ("food series", string(name)))
            end
        end
    end
    # Fields read as parameters, e.g. par.T_A
    for i in eachindex(t.kind)
        kind(t, i) == Field && push!(used, sym(t, i))
    end
    for f in t.functions[2:end]
        push!(out, ("local", string(sym(t, f))))
    end
    # Compound parameters stand for the parameters they are computed from
    todo = collect(used)
    while !isempty(todo)
        x = pop!(todo)
        # Scaled maturities, e.g. v_Hp from E_Hp, are set in a loop of parscomp_st
        m = match(r"^[MUVvu]_H(\w+)$", string(x))
        isnothing(m) || (e = Symbol("E_H", m[1]); e in used || (push!(used, e); push!(todo, e)))
        for v in get(COMPOUND, x, Symbol[])
            v in used || (push!(used, v); push!(todo, v))
        end
    end
    for v in sort!(collect(setdiff(pars, used)))
        push!(out, ("unused", string(v)))
    end
    for v in sort!(collect(intersect(pars, used)))
        startswith(string(v), "E_H") && push!(out, ("threshold", string(v)))
        male(v, pars) && push!(out, ("male", string(v)))
    end
    return unique!(out)
end

function main()
    trees = load_trees(ast_dir)
    mkpath(out_dir)
    open(joinpath(out_dir, "features.tsv"), "w") do io
        println(io, "species\tfeature\tvalue")
        for s in sort!(collect(keys(trees)))
            t = trees[s]
            isnothing(t) && continue
            for (k, v) in features(s, t)
                println(io, s, '\t', k, '\t', v)
            end
        end
    end
end
main()
