# Program slices of AmP predict files, from the Octave ASTs in ast/.
#
# For each data set X, the slice of predict_<species> is every statement that
# prdData.X depends on, traced back through variable definitions, enclosing
# conditions and loops, and the local functions it calls. Slices are normalised:
# local variables are renamed in order of definition, the data set's own names
# (X, temp.X, f_X) are abstracted, and parameters and library functions keep
# their names. Identical normalised slices are computed the same way.
#
# Usage: julia slices.jl ast_dir json_dir out_dir [species...]
# Writes out_dir/slices.tsv (one row per data set) and out_dir/clusters.tsv.

using JSON3

ast_dir, json_dir, out_dir = ARGS[1:3]
only_species = ARGS[4:end]

# ---------------------------------------------------------------------------
# Normal form of expressions, as text

struct Names
    rename::Dict{String,String}   # local variables to canonical names
    data::String                  # the data set being sliced
    datasets::Set{String}         # all data set names of the entry
    locals::Dict{String,String}   # local functions to their canonical text keys
end

function freename(n::String, ns::Names)
    haskey(ns.rename, n) && return ns.rename[n]
    n == ns.data && return "\$D"
    m = match(r"^(\w+?)_(\w+)$", n)
    !isnothing(m) && m[2] == ns.data && return m[1] * "_\$D"
    n in ns.datasets && return "\$O"
    haskey(ns.locals, n) && return "local:" * ns.locals[n]
    return n
end
fcnname(n::String, ns::Names) = haskey(ns.locals, n) ? "local:" * ns.locals[n] : n
fieldname(n::String, ns::Names) =n == ns.data ? "\$D" : n in ns.datasets ? "\$O" : n

nf(x, ns) = "?"
nf(::Nothing, ns) = "_"
function nf(x::JSON3.Object, ns::Names)
    t = x.type
    t == "identifier" && return freename(String(x.name), ns)
    t == "constant" && return nfconst(x)
    if t == "index"
        # A call of a function, not an indexed variable, keeps the function's name
        call = x.expr.type == "identifier" && !haskey(ns.rename, String(x.expr.name)) && first(x.chain).type == "paren"
        head = call ? fcnname(String(x.expr.name), ns) : nf(x.expr, ns)
        return head * join(nfstep(s, ns) for s in x.chain)
    end
    t in ("binary", "boolean") && return "($(x.op) $(nf(x.lhs, ns)) $(nf(x.rhs, ns)))"
    t == "compound_binary" && return "($(x.op) $(nf(x.lhs, ns)) $(nf(x.rhs, ns)))"
    t == "prefix" && return "($(x.op)pre $(nf(x.operand, ns)))"
    t == "postfix" && return "($(x.op)post $(nf(x.operand, ns)))"
    t in ("matrix", "cell") && return (t == "matrix" ? "[" : "{") *
        join((join((nf(e, ns) for e in row), " ") for row in x.rows), "; ") * (t == "matrix" ? "]" : "}")
    t == "assign" && return "$(nf(x.lhs, ns)) $(x.op) $(nf(x.rhs, ns))"
    t == "multi_assign" && return "[$(join((nf(l, ns) for l in x.lhs), ","))] $(x.op) $(nf(x.rhs, ns))"
    t == "for" && return "for $(nf(x.var, ns)) = $(nf(x.expr, ns))"
    t == "complex_for" && return "for [$(join((nf(v, ns) for v in x.vars), ","))] = $(nf(x.expr, ns))"
    t == "colon" && return "(: $(nf(x.base, ns)) $(nf(x.increment, ns)) $(nf(x.limit, ns)))"
    t == "end" && return "end"
    t == "magic_colon" && return ":"
    t == "black_hole" && return "~"
    t == "fcn_handle" && return "@" * fcnname(String(x.name), ns)
    if t == "anon_fcn_handle"
        inner = Names(copy(ns.rename), ns.data, ns.datasets, ns.locals)
        ps = [String(p.name) for p in x.params if p.type == "identifier"]
        for (i, p) in enumerate(ps)
            inner.rename[p] = "a$i"
        end
        return "(@($(join(("a$i" for i in eachindex(ps)), ","))) $(nf(x.body, inner)))"
    end
    return "?$t"
end
function nfconst(x)
    k = x.kind
    k == "number" && return string(something(get(x, :value, nothing), get(x, :value_nonfinite, "NaN")))
    k == "string" && return repr(String(x.value))
    k == "complex" && return "$(x.re)+$(x.im)i"
    return String(k)
end
function nfstep(s, ns)
    t = s.type
    t == "paren" && return "(" * join((nf(a, ns) for a in s.args), ",") * ")"
    t == "brace" && return "{" * join((nf(a, ns) for a in s.args), ",") * "}"
    t == "field" && return "." * fieldname(String(s.name), ns)
    t == "dynfield" && return ".(" * nf(s.expr, ns) * ")"
    return "?$t"
end

# ---------------------------------------------------------------------------
# Identifiers used and defined

uses!(acc, x) = acc
function uses!(acc, x::JSON3.Object)
    t = get(x, :type, "")
    if t == "identifier"
        push!(acc, String(x.name))
    elseif t == "fcn_handle"
        push!(acc, String(x.name))
    elseif t == "anon_fcn_handle"
        inner = Set{String}()
        uses!(inner, x.body)
        ps = Set(String(p.name) for p in x.params if p.type == "identifier")
        union!(acc, setdiff(inner, ps))
    else
        for (k, v) in pairs(x)
            k in (:type, :line, :col, :name, :op, :kind, :value, :text, :quote) && continue
            uses!(acc, v)
        end
    end
    return acc
end
uses!(acc, xs::JSON3.Array) = (foreach(x -> uses!(acc, x), xs); acc)

# The variable an assignment target defines, and whether it is only part of it, e.g. x(2) or s.f
function target(x)
    x.type == "identifier" && return (String(x.name), false)
    x.type == "index" && x.expr.type == "identifier" && return (String(x.expr.name), true)
    return (nothing, false)
end

# ---------------------------------------------------------------------------
# Statements as units of definitions and uses, with control dependencies

struct Unit
    pos::Int
    node::JSON3.Object
    defs::Vector{String}
    partial::Bool
    uses::Set{String}
    control::Set{String}      # identifiers of enclosing conditions and loop ranges
    prd::Union{Nothing,String} # the prdData field it assigns
    dynamic::Bool              # assigns prdData.(expr)
end

function units!(us, stmts, control)
    for s in stmts
        s.type == "statement" || continue
        n = s.node
        t = n.type
        if t == "if"
            c = copy(control)
            for cl in n.clauses
                haskey(cl, :cond) && !isnothing(cl.cond) && uses!(c, cl.cond)
                units!(us, cl.body, c)
            end
        elseif t == "switch"
            c = uses!(copy(control), n.value)
            for cs in n.cases
                units!(us, cs.body, c)
            end
        elseif t in ("for", "complex_for")
            c = uses!(copy(control), n.expr)
            vars = t == "for" ? [n.var] : n.vars
            for v in vars
                d, _ = target(v)
                isnothing(d) || push!(us, Unit(length(us) + 1, n, [d], false, uses!(Set{String}(), n.expr), copy(control), nothing, false))
            end
            units!(us, n.body, c)
        elseif t in ("while", "do_until")
            c = uses!(copy(control), n.cond)
            units!(us, n.body, c)
        elseif t == "try"
            units!(us, n.body, control)
            units!(us, n.catch, control)
        elseif t == "unwind_protect"
            units!(us, n.body, control)
            units!(us, n.cleanup, control)
        elseif t == "assign"
            d, partial = target(n.lhs)
            u = uses!(Set{String}(), n.rhs)
            # Indices of a partial target are uses too
            n.lhs.type == "index" && foreach(st -> st.type == "field" || uses!(u, st), n.lhs.chain)
            prd, dyn = nothing, false
            if d == "prdData" && n.lhs.type == "index"
                st = first(n.lhs.chain)
                st.type == "field" && (prd = String(st.name))
                st.type == "dynfield" && (dyn = true)
            end
            # Partial assignments also depend on the earlier value, except prdData fields
            partial && isnothing(prd) && push!(u, d)
            n.op != "=" && push!(u, d)
            push!(us, Unit(length(us) + 1, n, isnothing(d) ? String[] : [d], partial, u, copy(control), prd, dyn))
        elseif t == "multi_assign"
            ds = String[]
            u = uses!(Set{String}(), n.rhs)
            partial = false
            for l in n.lhs
                d, p = target(l)
                isnothing(d) || push!(ds, d)
                partial |= p
                l.type == "index" && foreach(st -> st.type == "field" || uses!(u, st), l.chain)
            end
            push!(us, Unit(length(us) + 1, n, ds, partial, u, copy(control), nothing, false))
        else
            # Expression statements, e.g. vars_pull(par) or a bare call
            push!(us, Unit(length(us) + 1, n, String[], false, uses!(Set{String}(), n), copy(control), nothing, false))
        end
    end
    return us
end

# Backward slice: the units that the units in `seeds` depend on
function slice(us, seeds)
    keep = Set{Int}(seeds)
    work = collect(seeds)
    while !isempty(work)
        i = pop!(work)
        u = us[i]
        for v in union(u.uses, u.control)
            # Reaching definitions: the last full definition before i, and partial ones after it
            for j in i-1:-1:1
                w = us[j]
                v in w.defs || continue
                j in keep || (push!(keep, j); push!(work, j))
                w.partial || break
            end
        end
    end
    return sort!(collect(keep))
end

# ---------------------------------------------------------------------------
# Local functions, normalised by renaming their parameters and variables

function local_keys(fs, data, datasets)
    keys = Dict{String,String}()
    texts = Dict{String,String}()
    names = Set(String(f.name) for f in fs)
    # Canonical text of each local function, with local calls by name first
    for f in fs
        rename = Dict{String,String}()
        k = 0
        for p in vcat(collect(f.params), collect(f.returns))
            p.type == "identifier" && !haskey(rename, String(p.name)) && (rename[String(p.name)] = "p$(k += 1)")
        end
        us = units!(Unit[], f.body, Set{String}())
        for u in us, d in u.defs
            haskey(rename, d) || (rename[d] = "l$(k += 1)")
        end
        ns = Names(rename, data, datasets, Dict(n => n for n in names))
        texts[String(f.name)] = join((nf(u.node, ns) for u in us), " ;; ")
    end
    # Keys stand for the text with the text of the local functions it calls
    for n in names
        seen = Set([n])
        todo = [n]
        parts = String[]
        while !isempty(todo)
            m = popfirst!(todo)
            push!(parts, "function $m: " * texts[m])
            for c in names
                c in seen && continue
                occursin(Regex("local:$c\\b"), texts[m]) && (push!(seen, c); push!(todo, c))
            end
        end
        keys[n] = string(hash(join(parts, " | ")); base=62)
        texts["#" * keys[n]] = join(parts, " | ")
    end
    return keys, texts
end

# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Inlined normal form: the prediction as one expression tree of the free names,
# with every local variable replaced by its definition. Calls with several outputs
# are nodes, and outputs are picked by position: Expr(:out, call, k).

# Names for the same quantity
const ALIASES = Dict(:w => :ome)
const COMMUTATIVE = (:+, :*, :.*)

# Food levels and shape coefficients of single data sets, named after the data set or its source
function alias(s::Symbol)
    n = string(s)
    startswith(n, "f_") && return :f_data
    startswith(n, "del_") && n != "del_M" && return :del_data
    return get(ALIASES, s, s)
end
# Elementwise operators are the scalar ones for scalars
const ELEMENTWISE = Dict(Symbol(".*") => :*, Symbol("./") => :/, Symbol(".^") => :^, Symbol(".+") => :+, Symbol(".-") => :-)
# Sorted, flattened operands of commutative operators
function op(o::Symbol, a, b)
    o = get(ELEMENTWISE, o, o)
    o in COMMUTATIVE || return Expr(:call, o, a, b)
    args = []
    for x in (a, b)
        x isa Expr && x.head == :call && x.args[1] == o ? append!(args, x.args[2:end]) : push!(args, x)
    end
    return Expr(:call, o, sort!(args; by=string)...)
end

function ex(x, env, ns)
    isnothing(x) && return :_
    t = x.type
    if t == "identifier"
        n = String(x.name)
        haskey(env, n) && return env[n]
        return alias(Symbol(freename(n, ns)))
    end
    t == "constant" && return x.kind == "number" ? something(get(x, :value, nothing), Inf) :
        x.kind == "string" ? String(x.value) : Symbol(x.kind)
    if t == "index"
        e = x.expr
        n = e.type == "identifier" ? String(e.name) : ""
        local_var = haskey(env, n) || haskey(ns.rename, n) || n in ns.datasets
        call = e.type == "identifier" && !local_var && first(x.chain).type == "paren"
        base = call ? Symbol(fcnname(n, ns)) : ex(e, env, ns)
        for (k, s) in enumerate(x.chain)
            if s.type == "paren"
                args = [ex(a, env, ns) for a in s.args]
                base = (call && k == 1) ? Expr(:call, base, args...) : Expr(:ref, base, args...)
            elseif s.type == "brace"
                base = Expr(:curly, base, (ex(a, env, ns) for a in s.args)...)
            elseif s.type == "field"
                base = Expr(:., base, QuoteNode(alias(Symbol(fieldname(String(s.name), ns)))))
            else
                base = Expr(:., base, ex(s.expr, env, ns))
            end
        end
        return base
    end
    t in ("binary", "boolean", "compound_binary") && return op(Symbol(x.op), ex(x.lhs, env, ns), ex(x.rhs, env, ns))
    t == "prefix" && return Expr(:call, Symbol(x.op, "pre"), ex(x.operand, env, ns))
    t == "postfix" && return Expr(:call, Symbol(x.op, "post"), ex(x.operand, env, ns))
    if t == "matrix"
        rows = [[ex(e, env, ns) for e in r] for r in x.rows]
        # A row or a column of elements is one vector
        (length(rows) == 1 || all(r -> length(r) == 1, rows)) && return Expr(:vect, reduce(vcat, rows; init=[])...)
        return Expr(:vcat, (Expr(:row, r...) for r in rows)...)
    end
    t == "cell" && return Expr(:cell, (Expr(:row, (ex(e, env, ns) for e in r)...) for r in x.rows)...)
    t == "colon" && return Expr(:call, :(:), ex(x.base, env, ns), ex(x.increment, env, ns), ex(x.limit, env, ns))
    t == "end" && return :end
    t == "magic_colon" && return :(:)
    t == "black_hole" && return :~
    t == "fcn_handle" && return Symbol("@", fcnname(String(x.name), ns))
    if t == "anon_fcn_handle"
        inner = copy(env)
        ps = [String(p.name) for p in x.params if p.type == "identifier"]
        for (i, p) in enumerate(ps)
            inner[p] = Symbol("a$i")
        end
        return Expr(:->, Expr(:tuple, (Symbol("a$i") for i in eachindex(ps))...), ex(x.body, inner, ns))
    end
    return Symbol("?", t)
end

# Conditions a definition depends on, as expressions
controls(u, env, ns) = [haskey(env, c) ? env[c] : alias(Symbol(freename(c, ns))) for c in sort!(collect(u.control))]

function inlined(us, idx, ns, x)
    env = Dict{String,Any}()
    out = nothing
    for i in idx
        u = us[i]
        n = u.node
        t = n.type
        wrap(v) = isempty(u.control) ? v : Expr(:cond, controls(u, env, ns)..., v)
        if u.prd == x
            v = ex(n.rhs, env, ns)
            steps = n.lhs.chain[2:end]
            out = isempty(steps) ? wrap(v) : Expr(:set, out, (nfstep(s, ns) for s in steps)..., wrap(v))
        elseif t == "assign"
            d, partial = target(n.lhs)
            isnothing(d) && continue
            v = ex(n.rhs, env, ns)
            old = get(env, d, Symbol(d))
            n.op != "=" && (v = op(Symbol(n.op[1:end-1]), old, v))
            partial && (v = Expr(:set, old, (nfstep(s, ns) for s in n.lhs.chain)..., v))
            env[d] = wrap(v)
        elseif t == "multi_assign"
            r = ex(n.rhs, env, ns)
            for (k, l) in enumerate(n.lhs)
                d, _ = target(l)
                isnothing(d) || (env[d] = wrap(Expr(:out, r, k)))
            end
        elseif t in ("for", "complex_for")
            for d in u.defs
                env[d] = Expr(:loopvar, ex(n.expr, env, ns))
            end
        end
    end
    return out
end

# ---------------------------------------------------------------------------
# Compound parameters in primary parameters, from DEBtool_M's parscomp_st.
# The first definition of each name is used: the one for entries without their own p_Am.
# Definitions from matrices, e.g. w_E from the chemical indices, stay names.

# p.z is the primary parameter z
primary(e) = e
primary(e::Expr) = e.head == :. && e.args[1] == :p && e.args[2] isa QuoteNode ? alias(e.args[2].value) :
    Expr(e.head, map(primary, e.args)...)
# Definitions from matrices or from names defined by them, e.g. w_E = w_O(3)
from_matrix(e, kept) = false
from_matrix(s::Symbol, kept) = s in kept
from_matrix(e::Expr, kept) = e.head in (:vect, :vcat, :ref) || isop(e, Symbol("'post")) || any(a -> from_matrix(a, kept), e.args)
function compound_definitions(file)
    f = first(JSON3.read(read(file, String)).functions)
    us = units!(Unit[], f.body, Set{String}())
    ns = Names(Dict{String,String}(), "", Set{String}(), Dict{String,String}())
    defs = Dict{Symbol,Any}()
    kept = Set{Symbol}()
    for u in us
        u.node.type == "assign" && length(u.defs) == 1 && !u.partial || continue
        d = Symbol(only(u.defs))
        (haskey(defs, d) || d in kept) && continue
        e = primary(expand(ex(u.node.rhs, Dict{String,Any}(), ns), defs))
        from_matrix(e, kept) ? push!(kept, d) : (defs[d] = e)
    end
    return defs
end
expand(e, defs) = e
expand(s::Symbol, defs) = get(defs, s, s)
expand(e::Expr, defs) = e.head == :. ? Expr(:., expand(e.args[1], defs), e.args[2]) : Expr(e.head, map(a -> expand(a, defs), e.args)...)

# Scaled maturities at level X, e.g. v_Hp from E_Hp, as parscomp_st sets them in a loop
function expand_maturity(s::Symbol, defs)
    m = match(r"^([MUVvu])_H(\w+)$", string(s))
    isnothing(m) && return s
    E = Symbol("E_H", m[2])
    U = Expr(:call, :/, E, defs[:p_Am])
    V = Expr(:call, :/, U, Expr(:call, :-, 1, :kap))
    scaling = Expr(:call, :/, Expr(:call, :*, Expr(:call, :^, defs[:g], 2), Expr(:call, :^, defs[:k_M], 3)), Expr(:call, :^, :v, 2))
    m[1] == "M" && return Expr(:call, :/, E, :mu_E)
    m[1] == "U" && return U
    m[1] == "V" && return V
    m[1] == "v" && return Expr(:call, :*, V, scaling)
    return Expr(:call, :*, U, scaling)
end
expand_all(e, defs) = e
expand_all(s::Symbol, defs) = haskey(defs, s) ? defs[s] : expand_maturity(s, defs)
expand_all(e::Expr, defs) = e.head == :. ? Expr(:., expand_all(e.args[1], defs), e.args[2]) :
    Expr(e.head, map(a -> expand_all(a, defs), e.args)...)


# ---------------------------------------------------------------------------
# Algebraic normal form: products as a coefficient times sorted factors with
# exponents, sums as sorted terms with like terms merged.

const NEG = Symbol("-pre")
isop(e, o) = e isa Expr && e.head == :call && e.args[1] == o

# (coefficient, factors) of a product, factors keyed by their text
function product(e)
    e isa Number && return (Float64(e), Dict{String,Tuple{Any,Float64}}())
    if isop(e, :*)
        c, fs = 1.0, Dict{String,Tuple{Any,Float64}}()
        for a in e.args[2:end]
            c2, f2 = product(a)
            c *= c2
            mergefactors!(fs, f2, 1.0)
        end
        return (c, fs)
    elseif isop(e, :/)
        c1, f1 = product(e.args[2])
        c2, f2 = product(e.args[3])
        mergefactors!(f1, f2, -1.0)
        return (c1 / c2, f1)
    elseif isop(e, :^) && e.args[3] isa Number
        c, fs = product(e.args[2])
        n = Float64(e.args[3])
        # A negative coefficient to a fractional power stays a factor
        c < 0 && !isinteger(n) && return (1.0, Dict{String,Tuple{Any,Float64}}(string(canon(e)) => (canon(e), 1.0)))
        return (c^n, Dict{String,Tuple{Any,Float64}}(k => (b, round(x * n; digits=10)) for (k, (b, x)) in fs))
    elseif isop(e, NEG)
        c, fs = product(e.args[2])
        return (-c, fs)
    end
    b = canon_factor(e)
    b isa Number && return (Float64(b), Dict{String,Tuple{Any,Float64}}())
    return (1.0, Dict{String,Tuple{Any,Float64}}(string(b) => (b, 1.0)))
end
function mergefactors!(fs, f2, sign)
    for (k, (b, x)) in f2
        _, x0 = get(fs, k, (b, 0.0))
        x1 = round(x0 + sign * x; digits=10)
        x1 == 0 ? delete!(fs, k) : (fs[k] = (b, x1))
    end
    return fs
end
function build_product(c, fs)
    factors = [x == 1 ? b : Expr(:call, :^, b, x) for (_, (b, x)) in sort!(collect(fs); by=first)]
    isempty(factors) && return c
    c == 1 && return length(factors) == 1 ? only(factors) : Expr(:call, :*, factors...)
    return Expr(:call, :*, round(c; sigdigits=12), factors...)
end

# Terms of a sum as (coefficient, factors)
terms(e) = isop(e, :+) ? reduce(vcat, (terms(a) for a in e.args[2:end])) :
    isop(e, :-) ? vcat(terms(e.args[2]), [(-c, f) for (c, f) in terms(e.args[3])]) :
    isop(e, NEG) ? [(-c, f) for (c, f) in terms(e.args[2])] : [product(e)]
function build_sum(ts)
    merged = Dict{String,Tuple{Float64,Any}}()
    for (c, fs) in ts
        k = string(build_product(1.0, fs))
        c0, _ = get(merged, k, (0.0, fs))
        merged[k] = (c0 + c, fs)
    end
    parts = [build_product(c, fs) for (_, (c, fs)) in sort!(collect(merged); by=first) if abs(c) > 1e-12]
    isempty(parts) && return 0.0
    return length(parts) == 1 ? only(parts) : Expr(:call, :+, parts...)
end

canon(e) = e
canon(e::Expr) = e.head == :call && (isop(e, :+) || isop(e, :-) || isop(e, :*) || isop(e, :/) || isop(e, NEG) || (isop(e, :^) && e.args[3] isa Number)) ?
    build_sum(terms(e)) : Expr(e.head, map(canon, e.args)...)
# A factor that is not a product: a sum in its normal form, or another expression
canon_factor(e) = (isop(e, :+) || isop(e, :-)) ? build_sum(terms(e)) : canon(e)

const COMPOUND = compound_definitions(joinpath(dirname(ast_dir), "ast_lib", "parscomp_st.json"))

# A constant factor of the whole prediction, e.g. 1000 from g to mg, and the rest
scale(e) = (1.0, e)
function scale(e::Expr)
    if e.head == :call && e.args[1] == :*
        nums = filter(a -> a isa Number, e.args[2:end])
        rest = filter(a -> !(a isa Number), e.args[2:end])
        (isempty(nums) || isempty(rest)) && return (1.0, e)
        s, core = scale(length(rest) == 1 ? only(rest) : Expr(:call, :*, rest...))
        return (s * prod(nums), core)
    elseif e.head == :call && e.args[1] == :/ && e.args[3] isa Number
        s, core = scale(e.args[2])
        return (s / e.args[3], core)
    end
    return (1.0, e)
end

# The structure without the numbers in matrix literals, e.g. food schedules.
# Other numbers, e.g. output positions, column indices and exponents, are structure.
pattern(e) = e
pattern(e::Expr) = Expr(e.head, map(a -> e.head in (:vect, :row) && a isa Number ? :num : pattern(a), e.args)...)

const CLUSTERS = Dict{String,Vector{Tuple{String,String}}}()  # text => (species, data set)
const LOCAL_TEXTS = Dict{String,String}()
rows = []

files = isempty(only_species) ? sort(readdir(ast_dir)) : ["$s.json" for s in only_species]
for file in files
    endswith(file, ".json") || continue
    s = file[1:end-5]
    a = JSON3.read(read(joinpath(ast_dir, file), String))
    p = a.files.predict
    if haskey(p, :error) || p == "missing" || !haskey(p, :functions)
        push!(rows, (s, "", "", "predict: $(get(p, :error, "missing"))", "", "", "", ""))
        continue
    end
    jf = joinpath(json_dir, file)
    j = isfile(jf) ? JSON3.read(read(jf, String)) : nothing
    model = isnothing(j) ? "" : String(j.model)
    datasets = isnothing(j) ? Set{String}() : Set(String(k) for k in keys(j.data))
    main, subs = first(p.functions), p.functions[2:end]
    us = units!(Unit[], main.body, Set{String}())
    any(u -> u.dynamic, us) && push!(rows, (s, "", model, "dynamic prdData fields", "", "", "", ""))
    fields = unique(u.prd for u in us if !isnothing(u.prd))
    defined = Set(d for u in us for d in u.defs)
    for x in fields
        keys_, texts = local_keys(subs, x, datasets)
        for (k, v) in texts
            startswith(k, "#") && (LOCAL_TEXTS[k[2:end]] = v)
        end
        idx = slice(us, [u.pos for u in us if u.prd == x])
        # Rename local variables in order of definition in the slice
        rename = Dict{String,String}()
        for i in idx, d in us[i].defs
            d == "prdData" && continue
            haskey(rename, d) || (rename[d] = "v$(length(rename) + 1)")
        end
        ns = Names(rename, x, datasets, keys_)
        factor, core = scale(canon(expand_all(inlined(us, idx, ns, x), COMPOUND)))
        text = string(pattern(core))
        push!(get!(CLUSTERS, text, Tuple{String,String}[]), (s, x))
        used = Set(v for i in idx for v in union(us[i].uses, us[i].control))
        free = sort!([v for v in used if !(v in defined) && !haskey(keys_, v)])
        locals = sort!([v for v in used if haskey(keys_, v)])
        push!(rows, (s, x, model, string(length(idx)), join(free, ","), join(locals, ","), text, string(factor)))
    end
end

mkpath(out_dir)
ids = Dict(t => i for (i, t) in enumerate(sort(collect(keys(CLUSTERS)); by=t -> -length(CLUSTERS[t]))))
open(joinpath(out_dir, "slices.tsv"), "w") do io
    println(io, "species\tdata\tmodel\tstatements\tfree\tlocal_functions\tcluster\tscale")
    for r in rows
        println(io, join((r[1], r[2], r[3], r[4], r[5], r[6], isempty(r[7]) ? "" : string(ids[r[7]]), r[8]), '\t'))
    end
end
open(joinpath(out_dir, "clusters.tsv"), "w") do io
    println(io, "cluster\tdata_sets\tspecies\texample\ttext")
    for (t, i) in sort(collect(ids); by=last)
        m = CLUSTERS[t]
        println(io, join((i, length(m), length(unique(first.(m))), "$(m[1][1]):$(m[1][2])", t), '\t'))
    end
end
open(joinpath(out_dir, "local_functions.tsv"), "w") do io
    println(io, "key\ttext")
    for (k, v) in LOCAL_TEXTS
        println(io, k, '\t', v)
    end
end
println("data sets: ", count(r -> !isempty(r[2]), rows), ", clusters: ", length(CLUSTERS))
