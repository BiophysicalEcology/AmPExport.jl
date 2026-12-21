# Model components each predict file uses, per species.
#
# Usage: julia model_components.jl ast_dir json_dir lib_dir out_dir
# Writes out_dir/model_components.tsv: species, component, value. Components:
#   unused     a parameter of the entry predict never uses
#   tempcorr   the parameters of a temperature correction
#   library    a DEBtool_M function predict calls
#   local      a local function predict defines
#   ode        a local function solved with an ODE solver
#   tempcorr in   a local function with a temperature correction
#   food series   a DEBtool_M function given food levels at times
#   threshold  a maturity threshold predict uses
#   male       a male parameter predict uses
#   moult      the number k of a moult length ratio s_k predict uses
#   ode start  where the initial state and times of an ODE solve come from
#   forcing    an input of a local function interpolated from a table, or periodic
#   branch     a definition in a local function under a condition on time or state

include(joinpath(@__DIR__, "AmP_AST.jl"))
using .AmP_AST
using .AmP_AST: Identifier, Index, Paren, FcnHandle, Field, MatrixLit, Postfix, Assign, NumberConst, Row, kind, sym, child, children, nkids, uses!, function_body, function_params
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

# Names of the parameters and of the data sets of an entry
function entry_names(s)
    f = joinpath(json_dir, "$s.json")
    isfile(f) || return Set{Symbol}(), Set{Symbol}()
    j = JSON3.read(read(f, String))
    return Set(Symbol.(keys(j.parameters))), Set(Symbol.(keys(j.data)))
end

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

const INTERPOLATE = Set([:spline1, :spline, :interp1, :interp1q])
const PERIODIC = Set([:sin, :cos])

# Calls in the subtree of node, and whether they are inside the arguments of a tempcorr call
function each_call_tc(f, p::Program, node, intc=false)
    t = p.tree
    if kind(t, node) == Index && kind(t, child(t, node, 1)) == Identifier && nkids(t, node) >= 2 &&
            kind(t, child(t, node, 2)) == Paren && !(sym(t, child(t, node, 1)) in p.defined)
        name = sym(t, child(t, node, 1))
        f(name, children(t, child(t, node, 2)), intc)
        intc |= name == :tempcorr
    end
    for c in children(t, node)
        each_call_tc(f, p, c, intc)
    end
end

# What a varying input of a unit drives: temperature, food, or the variables it defines
function driven(u, intc, tempvars)
    intc && return "temperature"
    any(d -> d in tempvars, u.defs) && return "temperature"
    any(d -> startswith(string(d), "TC") || startswith(string(d), "kT"), u.defs) && return "temperature correction"
    any(d -> startswith(string(d), "f"), u.defs) && return "food"
    return "other " * join(u.defs, ",")
end

# What a table in ODE function p comes from: a parameter of the function is what
# its solves pass in that position, ode45(f, times, y0, options, extra...)
function table_source(p, ps, node, solves, datasets)
    t = p.tree
    names = closure!(Set{Symbol}(), p, node)
    k = findfirst(q -> kind(t, q) == Identifier && sym(t, q) in names, ps)
    if !isnothing(k) && k >= 3
        for (caller, args) in solves
            length(args) >= k + 2 && union!(names, closure!(Set{Symbol}(), caller, args[k+2]))
        end
    end
    :tempcorr in names && return "temperature corrections"
    :temp in names && return "temperatures"
    ds = intersect(names, datasets)
    isempty(ds) || return "data " * join(sort!(collect(ds)), ",")
    return "values"
end

"""
    ode_components(t, f, solves, datasets)

Forcing and branches of local ODE function `f`: inputs interpolated from tables or
periodic in its first argument, and definitions under conditions on its arguments.
The source of a table is what the `solves` of `f` pass for it.
"""
function ode_components(t, f, solves, datasets)
    out = Tuple{String,String}[]
    name = string(sym(t, f))
    ps = function_params(t, f)
    isempty(ps) && return out
    indep = sym(t, first(ps))
    p = Program(t, f)
    # Variables a temperature correction depends on
    tempvars = Set{Symbol}()
    for u in p.units
        each_call_tc(p, u.node) do c, args, _
            c == :tempcorr && !isempty(args) && closure!(tempvars, p, args[1])
        end
    end
    for u in p.units
        each_call_tc(p, u.node) do c, args, intc
            if c in INTERPOLATE && !isempty(args)
                a = args[1]
                periodic = kind(t, a) == Index && kind(t, child(t, a, 1)) == Identifier && sym(t, child(t, a, 1)) == :mod
                axis = indep in uses!(Symbol[], t, a) ? "time" : "state"
                src = length(args) >= 2 ? table_source(p, ps, args[2], solves, datasets) : "unknown"
                push!(out, ("forcing", "$name $(driven(u, intc, tempvars)) series over $axis" *
                    (periodic ? " periodic" : "") * " of $src"))
            elseif c in PERIODIC
                push!(out, ("forcing", "$name $(driven(u, intc, tempvars)) sine"))
            end
        end
        if !isempty(u.control)
            axis = indep in u.control ? "time" : "state " * join(sort!(unique(u.control)), ",")
            push!(out, ("branch", "$name on $axis sets " * join(u.defs, ",")))
        end
    end
    return out
end

# Where each element of a value comes from: "data", "parameter z", "number" or "computed",
# following the definitions of variables and the elements of vectors
function origins!(acc::Set{String}, p::Program, node, pars, datasets, depth=0)
    t = p.tree
    k = kind(t, node)
    if k == NumberConst
        push!(acc, "number")
    elseif k == MatrixLit || k == Row
        foreach(c -> origins!(acc, p, c, pars, datasets, depth), children(t, node))
    elseif k == Postfix
        origins!(acc, p, child(t, node, 1), pars, datasets, depth)
    elseif k == Index && kind(t, child(t, node, 1)) == Identifier && (sym(t, child(t, node, 1)) in datasets ||
            sym(t, child(t, node, 1)) == :data)
        # tL(1,2) or data.tL(1,2)
        push!(acc, "data")
    elseif k == Identifier
        v = sym(t, node)
        if v in pars
            push!(acc, "parameter $v")
        elseif v in datasets
            push!(acc, "data")
        else
            # Follow copies and vectors, a computed variable is named, e.g. computed L_b
            i = findlast(u -> kind(t, u.node) == Assign && u.defs == [v] && !u.partial, p.units)
            rhs = isnothing(i) ? nothing : child(t, p.units[i].node, 2)
            if isnothing(rhs) || depth > 5 || !(kind(t, rhs) in (Identifier, MatrixLit, NumberConst, Postfix, Index))
                push!(acc, "computed $v")
            else
                origins!(acc, p, rhs, pars, datasets, depth + 1)
            end
        end
    else
        push!(acc, "computed")
    end
    return acc
end
origins(p, node, pars, datasets) = join(sort!(collect(origins!(Set{String}(), p, node, pars, datasets))), "+")

# Where the initial state and the times of an ODE solve come from
function ode_start(p, args, pars, datasets)
    length(args) >= 3 || return "unknown"
    times = isempty(intersect(closure!(Set{Symbol}(), p, args[2]), datasets)) ? "other times" : "data times"
    return "initial " * origins(p, args[3], pars, datasets) * ", " * times
end

# Male parameters: z_m or E_Hpm for z or E_Hp
male(v::Symbol, pars) = (s = string(v);
    (endswith(s, "_m") && Symbol(s[1:end-2]) in pars) || (endswith(s, "m") && startswith(s, "E_H") && Symbol(s[1:end-1]) in pars))

function components(s, t)
    out = Tuple{String,String}[]
    pars, datasets = entry_names(s)
    used = Set{Symbol}()
    locals = Set(sym(t, f) for f in t.functions)
    # The programs and arguments of the ODE solves of each local function
    solves = Dict{Symbol,Vector{Tuple{Program,Vector{Int32}}}}()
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
                if kind(t, a) == FcnHandle
                    push!(get!(solves, sym(t, a), Tuple{Program,Vector{Int32}}[]), (p, collect(args)))
                    push!(out, ("ode", string(sym(t, a))))
                    push!(out, ("ode start", string(sym(t, a), " ", ode_start(p, args, pars, datasets))))
                end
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
        append!(out, ode_components(t, f, get(solves, sym(t, f), Tuple{Program,Vector{Int32}}[]), datasets))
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
        # Length ratios at moults, s_1, s_2, ...
        occursin(r"^s_\d+$", string(v)) && push!(out, ("moult", string(v)[3:end]))
    end
    return unique!(out)
end

function main()
    trees = load_trees(ast_dir)
    mkpath(out_dir)
    open(joinpath(out_dir, "model_components.tsv"), "w") do io
        println(io, "species\tcomponent\tvalue")
        for s in sort!(collect(keys(trees)))
            t = trees[s]
            isnothing(t) && continue
            for (k, v) in components(s, t)
                println(io, s, '\t', k, '\t', v)
            end
        end
    end
end
main()
