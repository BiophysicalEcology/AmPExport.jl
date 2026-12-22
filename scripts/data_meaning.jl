# What each AmP prediction is, from the code that computes it: a quantity, the events it
# is at or between, its length measure and sex, and for data with columns, what the
# independent variable is.
#
# Values are interpreted abstractly. Library functions give scaled times, lengths and rates
# at the events of the maturity thresholds in their parameter vector, e.g. tau_b of get_tp
# is the scaled age at the threshold v_Hb. Arithmetic transforms them: dividing a scaled
# time by a rate gives a time, multiplying a scaled length by a parameter a structural
# length, dividing that by a shape coefficient del_* a physical length, its cube times a
# parameter a weight. The independent variable is the first column of the data set, known
# by where it goes, e.g. into the times of get_tp as time since birth.
#
# Usage: julia data_meaning.jl ast_dir json_dir out_dir
# Writes out_dir/data_meaning.tsv: species, data, independent variable, dependent variable,
# the names the prediction uses that predict does not define, the functions and the
# local functions it calls

using AmPExport
using AmPExport: NOSYM, Identifier, NumberConst, Binary, Prefix, Postfix, Index, Paren, MatrixLit, Row,
    MultiAssign, Assign, MagicColon, kind, sym, num, child, children, nkids, reaching!, target
using JSON3

ast_dir, json_dir, out_dir = ARGS

# A meaning. q is the quantity:
#   param   parameters, numbers and food, combined
#   x       the first column of the data set
#   table   the (n,4) times, maturities, reserve densities and lengths of a library function
#   time, length, volume, wet, dry, energy, rate (of reproduction), cumulative (reproduction)
#   decay   exp(-rate * time), ldiff a difference of lengths, ldecay their product
#   unknown with the reason in name
struct M
    q::Symbol
    scale::Symbol    # time: scaled or real; length: scaled, structural or physical
    since::Symbol    # start event of a time
    at::Symbol       # event of a size, or end event of a time
    measure::Symbol  # shape coefficient of a physical length, or sphere
    male::Bool
    flags::UInt8     # parameters: d_V or d_E (dry), w_E (mass of reserve), pi
    along::Bool      # varies along the independent variable
    name::Symbol     # a single parameter, or why a value is unknown
    coef::Float64    # constant factor, e.g. 365 in 365 * reprod_rate, or the value of a number
    time::Float64    # a fixed time a value is at, e.g. 200 in cum_reprod(200, ...), or NaN
end
M(q; scale=NOSYM, since=NOSYM, at=NOSYM, measure=NOSYM, male=false, flags=0x00, along=false, name=NOSYM, coef=1.0, time=NaN) =
    M(q, scale, since, at, measure, male, flags, along, name, coef, time)
unknown(why) = M(:unknown; name=Symbol(why))
with(m::M; q=m.q, scale=m.scale, since=m.since, at=m.at, measure=m.measure, male=m.male, flags=m.flags, along=m.along,
    name=m.name, coef=m.coef, time=m.time) = M(q, scale, since, at, measure, male, flags, along, name, coef, time)
number(x) = M(:param; coef=x)
isnumber(m::M) = m.q == :param && m.flags & NAMED == 0
# Parameter flags: d_V or d_E, w_E, pi, and any named parameter (not only numbers)
const DRY, MASS, PI, NAMED = 0x01, 0x02, 0x04, 0x08
isparam(m::M) = m.q == :param

mutable struct Interp
    p::Program
    data::Symbol
    datasets::Set{Symbol}
    males::Set{Symbol}
    memo::Dict{Tuple{Int,Symbol},M}
    x::M                     # the independent variable, as far as known
end

# Events of maturity thresholds, e.g. v_Hb, E_Hpm. E_Hs names a different event per model,
# so it stays the threshold for classify to resolve with the model's life cycle.
const EVENTS = Dict("b" => :birth, "h" => :hatch, "x" => :weaning, "j" => :metamorphosis, "p" => :puberty,
    "s" => :E_Hs, "e" => :emergence)
function threshold(v::Symbol)
    m = match(r"^[vVUuEM]_H([a-z])(m?)$", string(v))
    isnothing(m) && return (:unknown, false)
    return (get(EVENTS, m[1], :unknown), m[2] == "m")
end

# Library functions: their outputs, with the position of the threshold in the parameter
# vector whose event each is at. Outputs move one on when the times tau are given, the
# table coming first.
#   (:time, k) scaled age at threshold k, (:length, k) scaled length at threshold k,
#   (:time, :death) scaled mean life span, (:length, :ultimate) ultimate scaled length
const LIBRARY = Dict(
    :get_tp => [(:time, 5), (:time, 4), (:length, 5), (:length, 4)],
    :get_tpm => [(:time, 5), (:time, 4), (:length, 5), (:length, 4)],
    :get_tp_foetus => [(:time, 5), (:time, 4), (:length, 5), (:length, 4)],
    :get_tj => [(:time, 5), (:time, 6), (:time, 4), (:length, 5), (:length, 6), (:length, 4), (:length, :ultimate)],
    :get_tx => [(:time, 6), (:time, 5), (:time, 4), (:length, 6), (:length, 5), (:length, 4)],
    :get_tb => [(:time, 3), (:length, 3)],
    :get_lb => [(:length, 3)],
    :get_lp => [(:length, 5), (:length, 4)],
    :get_tm_s => [(:time, :death)],
    :get_tm_j => [(:time, :death)],
    :get_tm => [(:time, :death)],
)
# Functions with times tau as fourth argument, as scaled time since birth
const TABLES = Set([:get_tp, :get_tpm, :get_tj, :get_tx])
const REPRODUCTION = Set([:reprod_rate, :reprod_rate_j, :reprod_rate_foetus, :reprod_rate_s])
const CUMULATIVE = Set([:cum_reprod, :cum_reprod_j, :cum_reprod_s])
const PASS = Set([:tempcorr, :C2K, :sqrt, :abs, :real, :max, :min, :log, :log10])

# The names in a parameter vector, e.g. pars_tp = [g; k; l_T; v_Hb; v_Hp], and whether
# any element is male, e.g. g_m computed from z_m
function vector_names(I::Interp, i, node)
    t = I.p.tree
    if kind(t, node) == Identifier
        defs = reaching!(Int32[], I.p.units, i, sym(t, node))
        isempty(defs) && return Symbol[], false
        u = I.p.units[defs[1]]
        (kind(t, u.node) == Assign && !u.partial) || return Symbol[], false
        return vector_names(I, defs[1], child(t, u.node, 2))
    end
    kind(t, node) == MatrixLit || return Symbol[], false
    out = Symbol[]
    male = false
    for r in children(t, node), e in children(t, r)
        push!(out, kind(t, e) == Identifier ? sym(t, e) : NOSYM)
        male |= value(I, i, e).male
    end
    return out, male
end

function event_at(names, k)
    k isa Symbol && return (k, false)
    k <= length(names) || return (:unknown, false)
    return threshold(names[k])
end

# Output pos of a call of library function name with arguments args, in unit i
function library_output(I::Interp, i, name::Symbol, args, pos)
    t = I.p.tree
    if name in REPRODUCTION
        pos == 1 || return unknown("$name output $pos")
        L = value(I, i, args[1])
        L.q == :x && (I.x = M(:length; scale=:structural); L = M(:length; scale=:structural, along=true))
        L.q == :length || return unknown("$name of $(L.q)")
        male = length(args) >= 3 && vector_names(I, i, args[3])[2]
        return M(:rate; at=L.at, along=L.along, male=L.male || male)
    end
    if name in CUMULATIVE
        pos == 1 || return unknown("$name output $pos")
        T = value(I, i, args[1])
        T.q == :x && (I.x = M(:time; scale=:real, since=:birth); T = M(:time; scale=:real, since=:birth, along=true))
        # Up to a fixed time since birth, e.g. cum_reprod_j(200, ...)
        isnumber(T) && return M(:cumulative; since=:birth, time=T.coef)
        T.q == :time || return unknown("$name of $(T.q)")
        return M(:cumulative; since=:birth, at=T.at, along=T.along)
    end
    if name == :initial_scaled_reserve
        pos == 1 || return unknown("$name output $pos")
        return M(:energy; scale=:scaled, at=:fertilization)
    end
    outs = get(LIBRARY, name, nothing)
    isnothing(outs) && return unknown("call $name")
    names, male = isempty(args) ? (Symbol[], false) : vector_names(I, i, args[1])
    if name in TABLES && length(args) >= 4
        if pos == 1
            tau = value(I, i, args[4])
            # tau is scaled time since birth
            b, _ = event_at(names, 4)
            tau.along && tau.q == :time && I.x.q == :time && (I.x = with(I.x; since=b))
            return M(:table; along=tau.along, male, name)
        end
        pos -= 1
    end
    pos <= length(outs) || return unknown("$name output $pos")
    q, k = outs[pos]
    e, m = event_at(names, k)
    male |= m
    return q == :time ? M(:time; scale=:scaled, since=:fertilization, at=e, male) : M(:length; scale=:scaled, at=e, male)
end

# Columns of a library table: scaled time since birth, maturity, reserve density, scaled length
function table_column(tab::M, k)
    k == 4 && return M(:length; scale=:scaled, along=tab.along, male=tab.male)
    k == 1 && return M(:time; scale=:scaled, since=:birth, along=tab.along, male=tab.male)
    return unknown("table column $k")
end

function param(I::Interp, v::Symbol)
    s = string(v)
    flags = NAMED | (v in (:d_V, :d_E) ? DRY : 0x00) | (v == :w_E ? MASS : 0x00) | (v == :pi ? PI : 0x00)
    m = threshold(v)[2]
    return M(:param; male=v in I.males || m, flags, name=v)
end

function combine_params(a::M, b::M)
    M(:param; male=a.male || b.male, flags=a.flags | b.flags)
end

isdel(m::M) = isparam(m) && startswith(string(m.name), "del_")
isfood(m::M) = isparam(m) && (m.name == :f || startswith(string(m.name), "f_"))

# The constant factor of a op b: products and quotients multiply, sums of numbers add,
# a sum with a parameter has none, and an observable plus a parameter keeps its own
coef_of(op, a::M, b::M) = op == :* ? a.coef * b.coef : op == :/ ? a.coef / b.coef :
    op == :^ ? (isnumber(b) ? a.coef^b.coef : 1.0) :
    isnumber(a) && isnumber(b) ? (op == :+ ? a.coef + b.coef : op == MINUS ? a.coef - b.coef : 1.0) :
    isparam(a) ? (isparam(b) ? 1.0 : b.coef) : a.coef
const MINUS = Symbol("-")

# Parameters, or the maximum length, which is a parameter in formulas of parameters
paramlike(m::M) = isparam(m) || (m.q == :length && m.at == :maximum)

function binop(I::Interp, op::Symbol, a::M, b::M)
    op = Symbol(replace(string(op), "." => ""))
    r = _binop(I, op, a, b)
    r.q == :unknown && return r
    return with(r; coef=coef_of(op, a, b))
end

function _binop(I::Interp, op::Symbol, a::M, b::M)
    a.q == :unknown && return a
    b.q == :unknown && return b
    along = a.along || b.along
    male = a.male || b.male
    if isparam(a) && isparam(b)
        # Ultimate scaled length l_i = f - l_T
        op == :- && isfood(a) && b.name == :l_T && return M(:length; scale=:scaled, at=:ultimate)
        return combine_params(a, b)
    end
    # The independent variable scaled by a parameter
    if a.q == :x && isparam(b) || b.q == :x && isparam(a)
        p = isparam(a) ? a : b
        op in (:+, :-) && return M(:x)
        # A number, e.g. a unit conversion
        p.flags & NAMED == 0 && return M(:x)
        if isdel(p) && op == :*
            I.x = M(:length; scale=:physical, measure=p.name)
            return M(:length; scale=:structural, along=true)
        end
        I.x = M(:time; scale=:real)
        return M(:time; scale=:scaled, along=true)
    end
    # Times
    if a.q == :time && isparam(b)
        op == :/ && return with(a; scale=:real, male)
        op == :* && return with(a; male)
        op in (:+, :-) && return a
    end
    isparam(a) && b.q == :time && op in (:*, :+) && return binop(I, op, b, a)
    if a.q == :time && b.q == :time && op == :-
        a.since == b.since && return M(:time; scale=a.scale, since=b.at, at=a.at, male, along)
        return unknown("time difference")
    end
    # Lengths. A scaled length times the maximum is structural, food times the maximum ultimate
    if a.q == :length && b.q == :length && op == :*
        a.at == :maximum && return binop(I, op, b, a)
        b.at == :maximum && a.scale == :scaled && return with(a; scale=:structural, male)
    end
    if a.q == :length && a.at == :maximum && isfood(b) && op == :*
        return with(a; at=:ultimate, male)
    end
    isfood(a) && b.q == :length && b.at == :maximum && op == :* && return binop(I, op, b, a)
    if a.q == :length && isparam(b)
        if op == :*
            isdel(b) && a.scale == :physical && return with(a; scale=:structural, measure=NOSYM, male)
            a.scale == :scaled && return with(a; scale=:structural, male)
            return with(a; male)
        elseif op == :/
            isdel(b) && a.scale == :structural && return with(a; scale=:physical, measure=b.name, male)
            b.flags & PI != 0 && return a
            return with(a; male)
        elseif op == :^ && isnumber(b) && b.coef == 3
            return with(a; q=:volume, male)
        elseif op in (:+, :-)
            return a
        end
    end
    isparam(a) && b.q == :length && op == :* && return binop(I, op, b, a)
    if a.q == :length && b.q == :length && op == :-
        return M(:ldiff; since=b.at, along, male)
    end
    a.q == :ldiff && b.q == :decay && op == :* && return M(:ldecay; since=a.since, along=true, male)
    if a.q == :length && b.q == :ldecay && op == :-
        I.x.q == :time && (I.x = with(I.x; since=b.since))
        return with(a; at=NOSYM, since=b.since, along=true, male)
    end
    # Volumes and weights: structural volume times a parameter is a wet weight, or a dry one with d_V
    if a.q == :volume && isparam(b) && op == :*
        return M(b.flags & DRY != 0 ? :dry : :wet; at=a.at, along, male)
    end
    isparam(a) && b.q in (:volume, :energy, :wet, :dry) && op == :* && return binop(I, op, b, a)
    if a.q in (:wet, :dry) && isparam(b)
        op == :/ && a.q == :dry && b.flags & DRY != 0 && return with(a; q=:wet, male)
        op == :* && a.q == :wet && b.flags & DRY != 0 && return with(a; q=:dry, male)
        # The cube root of a volume, e.g. an egg diameter (6 V/ pi)^(1/3) as a sphere
        op == :^ && return M(:length; scale=:structural, at=a.at, along, male, measure=(a.flags | b.flags) & PI != 0 ? :sphere : NOSYM)
        op in (:*, :/) && return with(a; male, flags=a.flags | (b.flags & PI))
    end
    # Reserve to weight: E_0 w_E/ mu_E is a dry weight
    if a.q == :energy && isparam(b)
        op == :* && b.flags & MASS != 0 && return M(:dry; at=a.at, male)
        op in (:*, :/) && return with(a; scale=:real, male)
    end
    a.q in (:rate, :cumulative) && isparam(b) && op in (:*, :/) && return with(a; male)
    isparam(a) && b.q in (:rate, :cumulative) && op == :* && return with(b; male)
    # Ratios of like quantities, e.g. the acceleration s_M = l_j/ l_b, are numbers
    op == :/ && a.q == b.q && a.q in (:length, :time, :wet, :dry) && return M(:param; male, flags=NAMED)
    paramlike(a) && paramlike(b) && return combine_params(a, b)
    return unknown("$(a.q) $op $(b.q)")
end

function call_value(I::Interp, i, name::Symbol, args, pos=1)
    t = I.p.tree
    if name == :exp && length(args) == 1
        a = value(I, i, args[1])
        a.q == :time && a.along && return M(:decay; along=true)
        isparam(a) && return a
        return unknown("exp of $(a.q)")
    end
    if name in PASS
        isempty(args) && return M(:param)
        name == :tempcorr && return M(:param)
        ms = [value(I, i, a) for a in args]
        all(isparam, ms) && return M(:param)
        return length(ms) == 1 ? ms[1] : unknown("$name of several")
    end
    return library_output(I, i, name, args, pos)
end

function value(I::Interp, i, node)::M
    t = I.p.tree
    k = kind(t, node)
    k == NumberConst && return number(num(t, node))
    if k == Identifier
        v = sym(t, node)
        return variable(I, i, v)
    elseif k == Binary
        return binop(I, sym(t, node), value(I, i, child(t, node, 1)), value(I, i, child(t, node, 2)))
    elseif k == Prefix || k == Postfix
        return value(I, i, child(t, node, 1))
    elseif k == Index
        h = child(t, node, 1)
        steps = @view children(t, node)[2:end]
        if kind(t, h) == Identifier && !(sym(t, h) in I.p.defined)
            name = sym(t, h)
            if name == I.data
                return column(t, steps) == 1 ? M(:x) : unknown("data column")
            end
            name in I.datasets && return unknown("other data")
            length(steps) == 1 && kind(t, steps[1]) == Paren && return call_value(I, i, name, children(t, steps[1]))
            return unknown("index $name")
        end
        base = value(I, i, h)
        if base.q == :table
            c = column(t, steps)
            return isnothing(c) ? unknown("table index") : table_column(base, c)
        end
        return base
    end
    return unknown(string(k))
end

# The column k of an index (:, k), or nothing
function column(t, steps)
    (length(steps) == 1 && kind(t, steps[1]) == Paren) || return nothing
    args = children(t, steps[1])
    (length(args) == 2 && kind(t, args[1]) == MagicColon && kind(t, args[2]) == NumberConst) || return nothing
    return Int(num(t, args[2]))
end

# Meaning of variable v as used in unit i
function variable(I::Interp, i, v::Symbol)
    defs = reaching!(Int32[], I.p.units, i, v)
    if isempty(defs)
        v == I.data && return M(:x)
        v in I.datasets && return unknown("other data")
        return maxlength(v, param(I, v))
    end
    return get!(I.memo, (Int(defs[1]), v)) do
        maxlength(v, unit_value(I, defs[1], v))
    end
end

# The maximum structural length L_m of parscomp_st, or a variant computed in predict, e.g. L_mm for males
maxlength(v::Symbol, m::M) = isparam(m) && (v == :L_m || startswith(string(v), "L_m")) ?
    M(:length; scale=:structural, at=:maximum, male=m.male) : m

function unit_value(I::Interp, j, v::Symbol)
    t = I.p.tree
    u = I.p.units[j]
    u.partial && return unknown("partial definition of $v")
    s = u.node
    if kind(t, s) == MultiAssign
        rhs = child(t, s, 1)
        pos = findfirst(l -> first(target(t, l)) == v, children(t, s)[2:end])
        return call_of(I, j, rhs, pos)
    elseif kind(t, s) == Assign
        rhs = child(t, s, 2)
        return call_of(I, j, rhs, 1)
    end
    return unknown("definition of $v")
end

# A right-hand side: a call with output pos, or an expression
function call_of(I::Interp, j, rhs, pos)
    t = I.p.tree
    if kind(t, rhs) == Index && kind(t, child(t, rhs, 1)) == Identifier && nkids(t, rhs) == 2 &&
            kind(t, child(t, rhs, 2)) == Paren && !(sym(t, child(t, rhs, 1)) in I.p.defined) && sym(t, child(t, rhs, 1)) != I.data
        return call_value(I, j, sym(t, child(t, rhs, 1)), children(t, child(t, rhs, 2)), pos)
    end
    pos == 1 || return unknown("output $pos of an expression")
    return value(I, j, rhs)
end

function meaning(p::Program, x::Symbol, datasets, males)
    I = Interp(p, x, datasets, males, Dict{Tuple{Int,Symbol},M}(), M(:unknown))
    t = p.tree
    val = nothing
    for (i, u) in enumerate(p.units)
        u.output == x || continue
        val = value(I, i, child(t, u.node, 2))
    end
    return something(val, unknown("no output")), I.x
end

# Words for a meaning
function describe(m::M)
    m.q == :unknown && return "unknown: $(m.name)"
    # Constant factors that mean something: counts per year, accumulation times
    factor = m.q in (:param, :rate, :cumulative) && m.coef != 1 ? " factor=$(round(m.coef; sigdigits=6))" : ""
    m.q == :param && return (m.name == NOSYM ? "parameters" * (m.male ? " male" : "") : "parameter $(m.name)") * factor
    parts = String[]
    q = m.q == :wet ? "wet weight" : m.q == :dry ? "dry weight" : m.q == :rate ? "reproduction rate" :
        m.q == :cumulative ? "cumulative reproduction" : string(m.q)
    push!(parts, q)
    # The maximum length is the ultimate length at f = 1
    m.at == :maximum && (m = with(m; at=:ultimate))
    m.q in (:time, :length, :energy) && m.scale != NOSYM && m.scale != :real && push!(parts, string(m.scale))
    # Events with spaces joined by underscores, e.g. start_of_metamorphosis
    ev(e) = replace(string(e), ' ' => '_')
    m.since != NOSYM && push!(parts, "since=$(ev(m.since))")
    m.at != NOSYM && push!(parts, (m.q in (:time, :cumulative) ? "until=" : "at=") * ev(m.at))
    m.measure != NOSYM && push!(parts, "measure=$(m.measure)")
    isnan(m.time) || push!(parts, "until_time=$(m.time)")
    isempty(factor) || push!(parts, strip(factor))
    m.male && push!(parts, "male")
    m.along && push!(parts, "along")
    return join(parts, ' ')
end

const MALE_SUFFIX = r"^(.+)_m$"
function entry(s)
    f = joinpath(json_dir, "$s.json")
    isfile(f) || return Set{Symbol}(), Set{Symbol}()
    j = JSON3.read(read(f, String))
    pars = Set(Symbol.(keys(j.parameters)))
    males = Set(v for v in pars if (m = match(MALE_SUFFIX, string(v)); !isnothing(m) && Symbol(m[1]) in pars) ||
        (startswith(string(v), "E_H") && endswith(string(v), "m") && Symbol(string(v)[1:end-1]) in pars))
    return Set(Symbol.(keys(j.data))), males
end

function main()
    trees = load_trees(ast_dir)
    mkpath(out_dir)
    counts = Dict{String,Int}()
    open(joinpath(out_dir, "data_meaning.tsv"), "w") do io
        println(io, "species\tdata\tx\ty\tnames\tcalls\tlocals")
        for s in sort!(collect(keys(trees)))
            t = trees[s]
            isnothing(t) && continue
            datasets, males = entry(s)
            p = Program(t)
            locals = Set(sym(t, f) for f in t.functions[2:end])
            for x in outputs(p)
                y, xm = meaning(p, x, datasets, males)
                dx = y.along ? describe(xm) : ""
                dy = describe(y)
                # Names the prediction uses that predict does not define, and the functions it calls
                units = slice(p, x)
                called = sort!(unique!([name for (_, _, name) in calls(p, units, datasets) if !(name in locals)]))
                names = sort!(unique!([v for i in units for v in p.units[i].uses if !(v in p.defined) && !(v in locals) && !(v in called)]))
                local_calls = sort!(unique!([v for i in units for v in p.units[i].uses if v in locals]))
                println(io, s, '\t', x, '\t', dx, '\t', dy, '\t', join(names, ','), '\t', join(called, ','), '\t', join(local_calls, ','))
                key = y.q == :unknown ? dy : "known"
                counts[key] = get(counts, key, 0) + 1
            end
        end
    end
    for (k, n) in sort!(collect(counts); by=last, rev=true)[1:min(40, end)]
        println(lpad(n, 6), "  ", k)
    end
end
main()
