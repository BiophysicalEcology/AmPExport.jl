# Normal forms of predictions, as polynomials over hashed factors.
#
# A value is a sum of terms, each a coefficient times factors with exponents.
# Sums, products, quotients and numeric powers are normalised algebraically:
# operands are merged and sorted, like terms combine and exponents add.
# Anything else, e.g. a call, an index or a comparison, is an opaque factor:
# the hash of its parts. Local variables stand for their definitions, and each
# unit's value is computed once, so shared subexpressions cost nothing extra.

struct Term
    coef::Float64
    factors::Vector{Tuple{UInt64,Float64}}   # (factor hash, exponent), sorted by hash
end
const Poly = Vector{Term}                    # sorted by the hash of the factors

factorkey(t::Term) = hash(t.factors)
const_poly(c) = Poly([Term(Float64(c), Tuple{UInt64,Float64}[])])
factor_poly(h::UInt64) = Poly([Term(1.0, [(h, 1.0)])])
isconst(p::Poly) = length(p) == 1 && isempty(p[1].factors)
roundc(c) = c == 0 ? 0.0 : round(c; sigdigits=10)

function phash(p::Poly)
    h = hash(:poly)
    for t in p
        h = hash(roundc(t.coef), hash(t.factors, h))
    end
    return h
end

# The poly as one term: itself, or an opaque factor of the sum
asterm(p::Poly) = length(p) == 1 ? p[1] : Term(1.0, [(phash(p), 1.0)])

function padd(a::Poly, b::Poly, sign=1.0)
    out = Poly()
    sizehint!(out, length(a) + length(b))
    for t in a
        push!(out, t)
    end
    for t in b
        push!(out, Term(sign * t.coef, t.factors))
    end
    return merge_terms!(out)
end
function merge_terms!(ts::Poly)
    sort!(ts; by=factorkey)
    out = Poly()
    for t in ts
        if !isempty(out) && factorkey(out[end]) == factorkey(t)
            out[end] = Term(out[end].coef + t.coef, t.factors)
        else
            push!(out, t)
        end
    end
    filter!(t -> abs(t.coef) > 1e-12, out)
    isempty(out) && push!(out, Term(0.0, Tuple{UInt64,Float64}[]))
    return out
end

function tmul(a::Term, b::Term, power=1.0)
    fs = copy(a.factors)
    for (h, x) in b.factors
        i = findfirst(f -> f[1] == h, fs)
        if isnothing(i)
            push!(fs, (h, power * x))
        else
            x1 = round(fs[i][2] + power * x; digits=10)
            x1 == 0 ? deleteat!(fs, i) : (fs[i] = (h, x1))
        end
    end
    sort!(fs; by=first)
    return Term(a.coef * (power == 1 ? b.coef : b.coef^power), fs)
end
function pmul(a::Poly, b::Poly)
    isconst(a) && return merge_terms!(Poly([Term(a[1].coef * t.coef, t.factors) for t in b]))
    isconst(b) && return pmul(b, a)
    return Poly([tmul(asterm(a), asterm(b))])
end
function ppow(p::Poly, n::Float64)
    t = asterm(p)
    # A negative coefficient to a fractional power stays opaque
    t.coef < 0 && !isinteger(n) && (t = Term(1.0, [(phash(p), 1.0)]))
    return Poly([Term(t.coef^n, sort!([(h, round(x * n; digits=10)) for (h, x) in t.factors]; by=first))])
end
pdiv(a::Poly, b::Poly) = pmul(a, ppow(b, -1.0))

# ---------------------------------------------------------------------------
# Context: how names that are not local variables are read

struct Context
    data::Symbol                      # the data set being predicted, abstracted as $D
    datasets::Set{Symbol}             # other data sets, abstracted as $O
    params::Dict{Symbol,Int}          # parameters of a local function, by position
    locals::Dict{Symbol,UInt64}       # local functions, by the hash of their normal form
    compound::Dict{Symbol,Poly}       # compound parameters in primary parameters
    structparams::Symbol              # p in p.z, read as z (in parscomp_st)
    temperatures::Set{Symbol}         # data sets whose temperature corrects the value, e.g. am in temp.am
    names::Dict{UInt64,Symbol}        # free names by the hash of their factor
end
Context(; data=NOSYM, datasets=Set{Symbol}(), params=Dict{Symbol,Int}(), locals=Dict{Symbol,UInt64}(),
    compound=Dict{Symbol,Poly}(), structparams=NOSYM) =
    Context(data, datasets, params, locals, compound, structparams, Set{Symbol}(), Dict{UInt64,Symbol}())

const ALIASES = Dict(:w => :ome)
const D = Symbol("\$D")
const O = Symbol("\$O")

# A name as written in the data, abstracted: the data set, other data sets,
# food and shape parameters of single data sets, aliases
function abstract_name(c::Context, v::Symbol)
    v == c.data && return D
    v in c.datasets && return O
    s = string(v)
    if c.data != NOSYM
        m = match(r"^(\w+?)_(\w+)$", s)
        !isnothing(m) && Symbol(m[2]) == c.data && (s = m[1] * "_\$D")
    end
    startswith(s, "f_") && return :f_data
    startswith(s, "del_") && s != "del_M" && return :del_data
    return get(ALIASES, Symbol(s), Symbol(s))
end

# Scaled maturities at level X, e.g. v_Hp from E_Hp, set by parscomp_st in a loop
function maturity(c::Context, v::Symbol)
    m = match(r"^([MUVvu])_H(\w+)$", string(v))
    (isnothing(m) || !haskey(c.compound, :p_Am)) && return nothing
    E = factor_poly(hash(Symbol("E_H", m[2])))
    m[1] == "M" && return pdiv(E, factor_poly(hash(:mu_E)))
    U = pdiv(E, c.compound[:p_Am])
    V = pdiv(U, padd(const_poly(1), factor_poly(hash(:kap)), -1.0))
    scaling = pdiv(pmul(ppow(c.compound[:g], 2.0), ppow(c.compound[:k_M], 3.0)), ppow(factor_poly(hash(:v)), 2.0))
    m[1] == "U" && return U
    m[1] == "V" && return V
    return pmul(m[1] == "v" ? V : U, scaling)
end

function free_value(c::Context, v::Symbol)
    haskey(c.params, v) && return factor_poly(hash((:param, c.params[v])))
    a = abstract_name(c, v)
    haskey(c.compound, a) && return c.compound[a]
    mat = maturity(c, a)
    isnothing(mat) || return mat
    h = hash(a)
    c.names[h] = a
    return factor_poly(h)
end

# ---------------------------------------------------------------------------
# Values of expressions and units

struct Normal
    p::Program
    c::Context
    memo::Dict{Int,Poly}         # value of each unit's right-hand side
end
Normal(p::Program, c::Context) = Normal(p, c, Dict{Int,Poly}())

const ELEMENTWISE = Dict(Symbol(".*") => :*, Symbol("./") => :/, Symbol(".^") => :^, Symbol(".+") => :+, Symbol(".-") => :-)
const MINUS = Symbol("-")
const TRANSPOSE = (Symbol("'"), Symbol(".'"))

# Value of variable v as used in unit i
function variable(n::Normal, i, v::Symbol)
    haskey(n.c.params, v) && return factor_poly(hash((:param, n.c.params[v])))
    defs = reaching!(Int32[], n.p.units, i, v)
    isempty(defs) && return free_value(n.c, v)
    return unit_value(n, defs[1], v)
end

# Value that unit j gives variable v
function unit_value(n::Normal, j, v::Symbol)
    t, u = n.p.tree, n.p.units[j]
    s = u.node
    k = kind(t, s)
    val = if k == MultiAssign
        h = phash(rhs_value(n, j, child(t, s, 1)))
        pos = findfirst(l -> first(target(t, l)) == v, children(t, s)[2:end])
        factor_poly(hash((:out, h, pos)))
    elseif k == For || k == ComplexFor
        factor_poly(hash((:loopvar, phash(expr_value(n, j, child(t, s, 2))))))
    elseif k == Assign
        lhs = child(t, s, 1)
        r = rhs_value(n, j, child(t, s, 2))
        op = sym(t, s)
        prev = u.partial || op != EQ ? variable(n, j, v) : Poly()
        op != EQ && (r = binary(Symbol(string(op)[1:end-1]), prev, r))
        u.partial ? factor_poly(hash((:set, phash(prev), steps_hash(n, j, lhs), phash(r)))) : r
    else
        factor_poly(hash((:unknown_def, v)))
    end
    isempty(u.control) && return val
    # A definition under conditions depends on them
    h = hash(:cond)
    for cv in u.control
        h = hash(phash(variable(n, j, cv)), h)
    end
    return factor_poly(hash((h, phash(val))))
end
rhs_value(n::Normal, j, node) = get!(() -> expr_value(n, j, node), n.memo, j)

function binary(op::Symbol, a::Poly, b::Poly)
    op = get(ELEMENTWISE, op, op)
    op == :+ && return padd(a, b)
    op == MINUS && return padd(a, b, -1.0)
    op == :* && return pmul(a, b)
    op == :/ && return pdiv(a, b)
    op == :^ && isconst(b) && return ppow(a, b[1].coef)
    return factor_poly(hash((op, phash(a), phash(b))))
end

function steps_hash(n::Normal, j, node)
    t = n.p.tree
    h = hash(:steps)
    for s in @view children(t, node)[2:end]
        h = hash(step_hash(n, j, s), h)
    end
    return h
end
function step_hash(n::Normal, j, s)
    t = n.p.tree
    k = kind(t, s)
    k == Field && return hash((:field, abstract_name(n.c, sym(t, s))))
    h = hash(k)
    for a in children(t, s)
        h = hash(phash(expr_value(n, j, a)), h)
    end
    return h
end

function expr_value(n::Normal, j, node)
    t = n.p.tree
    k = kind(t, node)
    k == NumberConst && return const_poly(num(t, node))
    k == Identifier && return variable(n, j, sym(t, node))
    if k == Binary
        return binary(sym(t, node), expr_value(n, j, child(t, node, 1)), expr_value(n, j, child(t, node, 2)))
    elseif k == Prefix
        x = expr_value(n, j, child(t, node, 1))
        sym(t, node) == MINUS && return pmul(const_poly(-1), x)
        sym(t, node) == :+ && return x
        return factor_poly(hash((sym(t, node), phash(x))))
    elseif k == Postfix
        x = expr_value(n, j, child(t, node, 1))
        return factor_poly(hash((sym(t, node) in TRANSPOSE ? :transpose : sym(t, node), phash(x))))
    elseif k == Index
        h = child(t, node, 1)
        if kind(t, h) == Identifier && !(sym(t, h) in n.p.defined)
            name = sym(t, h)
            # p.z in parscomp_st is the parameter z
            if name == n.c.structparams && nkids(t, node) == 2 && kind(t, child(t, node, 2)) == Field
                return free_value(n.c, sym(t, child(t, node, 2)))
            end
            # A call of a local function is its normal form
            haskey(n.c.locals, name) && return factor_poly(hash((:local, n.c.locals[name], steps_hash(n, j, node))))
            # The temperature a value is corrected to is a condition, not part of the value
            name == :tempcorr && (x = temperature(n, j, node); isnothing(x) || return x)
        end
        base = kind(t, h) == Identifier && !(sym(t, h) in n.p.defined) && !(sym(t, h) in n.c.datasets) &&
            sym(t, h) != n.c.data ? hash((:name, abstract_name(n.c, sym(t, h)))) : phash(expr_value(n, j, h))
        return factor_poly(hash((:index, base, steps_hash(n, j, node))))
    elseif k == MatrixLit || k == CellArray
        rows = children(t, node)
        # A row or a column of elements is one vector
        vector = length(rows) == 1 || all(r -> nkids(t, r) == 1, rows)
        h = hash(vector ? :vector : k)
        for r in rows
            vector || (h = hash(:row, h))
            for e in children(t, r)
                # Numbers in literals are data, e.g. food schedules
                h = hash(kind(t, e) == NumberConst ? hash(:num) : phash(expr_value(n, j, e)), h)
            end
        end
        return factor_poly(h)
    elseif k == FcnHandle
        name = sym(t, node)
        return factor_poly(haskey(n.c.locals, name) ? hash((:handle, n.c.locals[name])) : hash((:handle, name)))
    elseif k == AnonFcn
        return factor_poly(hash((:anon, nkids(t, child(t, node, 1)), anon_body_hash(n, j, node))))
    elseif k == StringConst
        return factor_poly(hash((:string, sym(t, node))))
    elseif k == Range
        hs = map(c -> kind(t, c) == None ? hash(:none) : phash(expr_value(n, j, c)), children(t, node))
        return factor_poly(hash((:range, hs...)))
    end
    return factor_poly(hash((k, sym(t, node))))
end

# tempcorr(temp.X, ...): records X, and is the correction without it
function temperature(n::Normal, j, node)
    t = n.p.tree
    (nkids(t, node) == 2 && kind(t, child(t, node, 2)) == Paren) || return nothing
    args = children(t, child(t, node, 2))
    isempty(args) && return nothing
    a = first(args)
    (kind(t, a) == Index && nkids(t, a) == 2 && kind(t, child(t, a, 1)) == Identifier &&
        sym(t, child(t, a, 1)) == :temp && kind(t, child(t, a, 2)) == Field) || return nothing
    push!(n.c.temperatures, sym(t, child(t, a, 2)))
    h = hash(:tempcorr)
    for b in @view args[2:end]
        h = hash(phash(expr_value(n, j, b)), h)
    end
    return factor_poly(h)
end

# Anonymous function bodies with parameters by position
function anon_body_hash(n::Normal, j, node)
    t = n.p.tree
    params = Dict(sym(t, p) => k for (k, p) in enumerate(children(t, child(t, node, 1))))
    c = n.c
    inner = Context(c.data, c.datasets, merge(c.params, params), c.locals, c.compound, c.structparams, c.temperatures, c.names)
    # Parameters shadow variables of the enclosing function
    shadowed = Program(n.p.tree, n.p.func, n.p.units, n.p.deps, setdiff(n.p.defined, keys(params)))
    return phash(_anon_value(Normal(shadowed, inner), j, child(t, node, 2), params))
end
function _anon_value(n::Normal, j, node, params)
    t = n.p.tree
    kind(t, node) == Identifier && haskey(params, sym(t, node)) && return factor_poly(hash((:param, params[sym(t, node)])))
    return expr_value(n, j, node)
end

"""
    output_value(n::Normal, output)

The normal form of prdData.`output`.
"""
function output_value(n::Normal, output::Symbol)
    t = n.p.tree
    val = nothing
    for (i, u) in enumerate(n.p.units)
        u.output == output || continue
        lhs = child(t, u.node, 1)
        r = rhs_value(n, i, child(t, u.node, 2))
        val = nkids(t, lhs) == 2 || isnothing(val) ? r :
            factor_poly(hash((:set, phash(val), steps_hash(n, i, lhs), phash(r))))
    end
    return something(val, const_poly(NaN))
end

"""
    scale(p::Poly)

A constant factor of the whole value, e.g. 1000 from g to mg, and the value without it.
"""
scale(p::Poly) = length(p) == 1 && !isempty(p[1].factors) && p[1].coef != 1 ?
    (p[1].coef, Poly([Term(1.0, p[1].factors)])) : (1.0, p)

"""
    offset(p::Poly, names)

A single free name added to the value, e.g. t_0 in t_0 + a, and the value without it.
"""
function offset(p::Poly, names::Dict{UInt64,Symbol})
    length(p) > 1 || return (NOSYM, p)
    single(tm) = tm.coef == 1 && length(tm.factors) == 1 && tm.factors[1][2] == 1 &&
        get(names, tm.factors[1][1], D) ∉ (D, O, :f_data)
    count(single, p) == 1 || return (NOSYM, p)
    i = findfirst(single, p)
    return names[p[i].factors[1][1]], deleteat!(copy(p), i)
end

# ---------------------------------------------------------------------------
# Local functions and compound parameters

"""
    local_hashes(t::Tree, c::Context)

Hashes of the normal forms of the subfunctions of `t`: the values of their returns,
with parameters by position. Local functions they call are included.
"""
function local_hashes(t::Tree, c::Context)
    out = Dict{Symbol,UInt64}()
    subs = t.functions[2:end]
    pending = Set(sym(t, f) for f in subs)
    for _ in 1:length(subs)
        for f in subs
            name = sym(t, f)
            name in pending || continue
            p = Program(t, f)
            # Calls of local functions not yet hashed wait for them
            any(u -> any(v -> v in pending && v != name, u.uses), p.units) && length(pending) > 1 && continue
            params = Dict(sym(t, q) => k for (k, q) in enumerate(function_params(t, f)) if kind(t, q) == Identifier)
            ci = Context(c.data, c.datasets, params, out, c.compound, c.structparams, Set{Symbol}(), Dict{UInt64,Symbol}())
            nf = Normal(p, ci)
            h = hash(:function)
            for r in function_returns(t, f)
                h = hash(phash(variable(nf, length(p.units) + 1, sym(t, r))), h)
            end
            out[name] = h
            delete!(pending, name)
        end
    end
    for name in pending
        out[name] = hash((:recursive, name))
    end
    return out
end

# Definitions from matrices, or of names defined from them, stay names, e.g. w_E = w_O(3)
function from_matrix(t::Tree, node, kept)
    k = kind(t, node)
    (k == MatrixLit || (k == Postfix && sym(t, node) in TRANSPOSE)) && return true
    k == Identifier && sym(t, node) in kept && return true
    k == Index && kind(t, child(t, node, 1)) == Identifier && sym(t, child(t, node, 1)) in kept && return true
    return any(c -> from_matrix(t, c, kept), children(t, node))
end

"""
    compound_parameters(t::Tree)

Compound parameters of DEBtool_M's parscomp_st in primary parameters: the first
definition of each name, which is the one for entries without their own p_Am.
"""
function compound_parameters(t::Tree)
    p = Program(t)
    compound = Dict{Symbol,Poly}()
    kept = Set{Symbol}()
    c = Context(; compound, structparams=:p)
    # Values use the definitions so far by name: no local variables
    free = Normal(Program(t, p.func, Unit[], Vector{Int32}[], Set{Symbol}()), c)
    for (i, u) in enumerate(p.units)
        (kind(t, u.node) == Assign && length(u.defs) == 1 && !u.partial) || continue
        d = only(u.defs)
        (haskey(compound, d) || d in kept) && continue
        rhs = child(t, u.node, 2)
        if from_matrix(t, rhs, kept)
            push!(kept, d)
        else
            compound[d] = expr_value(free, i, rhs)
        end
    end
    return compound
end
