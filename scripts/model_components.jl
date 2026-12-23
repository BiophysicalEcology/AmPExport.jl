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

using AmPExport
using AmPExport: Identifier, Index, Paren, FcnHandle, Field, MatrixLit, Postfix, Assign, NumberConst, Row, EmptyMatrix, reaching!, kind, sym, child, children, nkids, uses!, function_body, function_params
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
const COMPOUND = compound_names(load_tree(JSON3.read(read(joinpath(dirname(normpath(ast_dir)), "octave_ast_lib", "parscomp_st.json"), String))))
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

# Names node in unit i depends on, following only the definitions that reach each use
function reaching_closure(p::Program, i, node)
    acc = Set{Symbol}()
    seen = Set{Tuple{Int,Symbol}}()
    todo = [(Int(i), v) for v in uses!(Symbol[], p.tree, node)]
    while !isempty(todo)
        j, v = pop!(todo)
        (j, v) in seen && continue
        push!(seen, (j, v))
        push!(acc, v)
        for d in reaching!(Int32[], p.units, j, v)
            append!(todo, ((Int(d), w) for w in p.units[d].uses))
        end
    end
    return acc
end

"""
    live_code(t)

The code whose results reach a prediction: in predict, the units of the slices of the
prdData outputs; in local functions, all units of those that live code calls or passes as a handle.
A Dict of function => (program, live unit indices).
"""
function live_code(t)
    main = first(t.functions)
    p = Program(t, main)
    units = sort!(unique!(reduce(vcat, (slice(p, x) for x in outputs(p)); init=Int[])))
    live = Dict{Int32,Tuple{Program,Vector{Int}}}(main => (p, units))
    byname = Dict(sym(t, f) => f for f in t.functions[2:end])
    todo = [main]
    while !isempty(todo)
        q, us = live[pop!(todo)]
        for i in us, v in q.units[i].uses
            f = get(byname, v, nothing)
            (isnothing(f) || haskey(live, f)) && continue
            pf = Program(t, f)
            live[f] = (pf, collect(eachindex(pf.units)))
            push!(todo, f)
        end
    end
    return live
end

# The calls in the subtree of node, as (name, arguments)
function calls_in(p::Program, node)
    out = Tuple{Symbol,Vector{Int32}}[]
    each_call((name, args) -> push!(out, (name, collect(args))), p, node)
    return out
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

# DEBtool_M functions whose optional third argument is the state at birth, e.g. get_tp(p, f, tel_b)
const BIRTH_STATE_ARGUMENT = Set([:get_tp, :get_tpm, :get_tj, :get_tx, :get_ts, :get_lp, :get_lj, :get_tm_s])

const INTERPOLATE =Set([:spline1, :spline, :interp1, :interp1q])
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

# The scaled forms of a maturity E_Hx that parscomp_st sets in a loop: M_Hx, U_Hx, V_Hx, v_Hx, u_Hx
scaled_maturities(e::Symbol) = (s = string(e); startswith(s, "E_H") ? [Symbol(c, s[2:end]) for c in "MUVvu"] : Symbol[])

function components(s, t)
    out = Tuple{String,String}[]
    pars, datasets = entry_names(s)
    males = Set(v for v in pars if male(v, pars))
    union!(males, Iterators.flatmap(scaled_maturities, collect(males)))
    used = Set{Symbol}()
    locals = Set(sym(t, f) for f in t.functions)
    # The programs and arguments of the ODE solves of each local function
    solves = Dict{Symbol,Vector{Tuple{Program,Vector{Int32}}}}()
    live = live_code(t)
    for f in t.functions
        haskey(live, f) || continue
        p, units = live[f]
        for i in units
            union!(used, p.units[i].uses)
            fields!(used, t, p.units[i].node)
        end
        # The parameters of each temperature correction, following the definitions that reach it,
        # and the data set whose temperature it corrects to, temp.X
        for i in units
            u = p.units[i]
            each_call(p, u.node) do name, args
                (name == :tempcorr && length(args) >= 3) || return
                ps = join(sort!(collect(intersect(reaching_closure(p, i, args[3]), pars))), ",")
                push!(out, ("tempcorr", ps))
                a = args[1]
                if kind(t, a) == Index && nkids(t, a) == 2 && kind(t, child(t, a, 1)) == Identifier &&
                        sym(t, child(t, a, 1)) == :temp && kind(t, child(t, a, 2)) == Field
                    push!(out, ("tempcorr data", "$(sym(t, child(t, a, 2))) $ps"))
                end
            end
        end
        for i in units, (name, args) in calls_in(p, p.units[i].node)
            if name == :tempcorr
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
                # A call for males: its own birth, or the birth state given as third argument without male parameters
                ns = Set{Symbol}()
                foreach(a -> closure!(ns, p, a), args)
                if !isempty(intersect(ns, males)) && name in BIRTH_STATE_ARGUMENT
                    # [] is no birth state: the call computes birth
                    shared = length(args) >= 3 && kind(t, args[3]) != EmptyMatrix &&
                        isempty(intersect(closure!(Set{Symbol}(), p, args[3]), males))
                    push!(out, ("male call", "$name birth " * (shared ? "shared" : "own")))
                end
            end
        end
    end
    for f in t.functions[2:end]
        haskey(live, f) || continue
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
        # Stage durations: t_sj, the non-feeding larva of ssj
        v == :t_sj && push!(out, ("duration", string(v)))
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
