# Definitions, slices and calls of one function in a Tree.
#
# Statements are units of the variables they define and use, with the
# variables of enclosing conditions and loop ranges as control uses.
# Each unit's dependencies, the units with the reaching definitions of
# what it uses, are found once per program.

struct Unit
    node::Int32              # Assign, MultiAssign, For or an expression statement
    defs::Vector{Symbol}
    partial::Bool            # defines part of a variable, e.g. x(2) = ... or s.f = ...
    uses::Vector{Symbol}
    control::Vector{Symbol}
    output::Symbol           # the field X of prdData.X it assigns, or NOSYM
end

struct Program
    tree::Tree
    func::Int32
    units::Vector{Unit}
    deps::Vector{Vector{Int32}}
    defined::Set{Symbol}
end

# Identifiers used by node i
function uses!(acc::Vector{Symbol}, t::Tree, i)
    k = kind(t, i)
    if k == Identifier || k == FcnHandle
        push!(acc, sym(t, i))
    elseif k == AnonFcn
        # Parameters of the anonymous function are not uses
        n = length(acc)
        uses!(acc, t, child(t, i, 2))
        params = children(t, child(t, i, 1))
        j = n + 1
        while j <= length(acc)
            isparam = any(p -> kind(t, p) == Identifier && sym(t, p) == acc[j], params)
            isparam ? deleteat!(acc, j) : (j += 1)
        end
    elseif k != Field
        for c in children(t, i)
            uses!(acc, t, c)
        end
    end
    return acc
end

# The variable an assignment target defines, and whether only part of it
function target(t::Tree, i)
    k = kind(t, i)
    k == Identifier && return (sym(t, i), false)
    k == Index && kind(t, child(t, i, 1)) == Identifier && return (sym(t, child(t, i, 1)), true)
    return (NOSYM, false)
end
# Uses in the indices of an indexed target, e.g. i in x(i) = ...
function target_uses!(acc, t::Tree, i)
    kind(t, i) == Index || return acc
    for s in @view children(t, i)[2:end]
        kind(t, s) == Field || uses!(acc, t, s)
    end
    return acc
end

const EQ = Symbol("=")
const PRDDATA = :prdData

function units!(us::Vector{Unit}, t::Tree, block, control::Vector{Symbol})
    for s in children(t, block)
        k = kind(t, s)
        if k == If
            c = copy(control)
            for cl in children(t, s)
                if kind(t, cl) == IfClause
                    uses!(c, t, child(t, cl, 1))
                    units!(us, t, child(t, cl, 2), c)
                else
                    units!(us, t, child(t, cl, 1), c)
                end
            end
        elseif k == Switch
            c = uses!(copy(control), t, child(t, s, 1))
            for cs in @view children(t, s)[2:end]
                units!(us, t, child(t, cs, nkids(t, cs)), c)
            end
        elseif k == For || k == ComplexFor
            expr = child(t, s, 2)
            vars = k == For ? (child(t, s, 1),) : Tuple(children(t, child(t, s, 1)))
            defs = Symbol[first(target(t, v)) for v in vars]
            push!(us, Unit(s, defs, false, uses!(Symbol[], t, expr), copy(control), NOSYM))
            units!(us, t, child(t, s, 3), uses!(copy(control), t, expr))
        elseif k == While || k == DoUntil
            units!(us, t, child(t, s, 2), uses!(copy(control), t, child(t, s, 1)))
        elseif k == Try || k == UnwindProtect
            units!(us, t, child(t, s, 1), control)
            units!(us, t, child(t, s, 2), control)
        elseif k == Assign
            lhs, rhs = child(t, s, 1), child(t, s, 2)
            d, partial = target(t, lhs)
            u = target_uses!(uses!(Symbol[], t, rhs), t, lhs)
            out = NOSYM
            if d == PRDDATA && kind(t, lhs) == Index
                st = child(t, lhs, 2)
                kind(t, st) == Field && (out = sym(t, st))
            end
            partial && out == NOSYM && push!(u, d)
            sym(t, s) != EQ && push!(u, d)
            push!(us, Unit(s, d == NOSYM ? Symbol[] : [d], partial, u, copy(control), out))
        elseif k == MultiAssign
            u = uses!(Symbol[], t, child(t, s, 1))
            defs = Symbol[]
            partial = false
            for l in @view children(t, s)[2:end]
                d, p = target(t, l)
                d == NOSYM || push!(defs, d)
                partial |= p
                target_uses!(u, t, l)
            end
            push!(us, Unit(s, defs, partial, u, copy(control), NOSYM))
        elseif k in (Break, Continue, Return, NoOp, Decl)
            continue
        else
            push!(us, Unit(s, Symbol[], false, uses!(Symbol[], t, s), copy(control), NOSYM))
        end
    end
    return us
end

# Units with the reaching definitions of v before unit i: the last full one and partial ones after it
function reaching!(acc::Vector{Int32}, us::Vector{Unit}, i, v::Symbol)
    for j in min(i - 1, length(us)):-1:1
        @inbounds u = us[j]
        v in u.defs || continue
        push!(acc, Int32(j))
        u.partial || break
    end
    return acc
end

"""
    Program(t::Tree, f=first(t.functions))

The units and dependencies of function `f` of `t`.
"""
function Program(t::Tree, f=first(t.functions))
    us = units!(Unit[], t, function_body(t, f), Symbol[])
    deps = Vector{Vector{Int32}}(undef, length(us))
    for (i, u) in enumerate(us)
        d = Int32[]
        for v in u.uses
            reaching!(d, us, i, v)
        end
        for v in u.control
            reaching!(d, us, i, v)
        end
        deps[i] = unique!(d)
    end
    defined = Set{Symbol}(d for u in us for d in u.defs)
    return Program(t, f, us, deps, defined)
end

"""
    outputs(p::Program)

The fields of prdData that `p` assigns, in order.
"""
outputs(p::Program) = unique!(Symbol[u.output for u in p.units if u.output != NOSYM])

"""
    slice(p::Program, output::Symbol)

The units that prdData.`output` depends on, as a sorted vector of unit indices.
"""
function slice(p::Program, output::Symbol)
    keep = falses(length(p.units))
    stack = Int32[]
    for (i, u) in enumerate(p.units)
        u.output == output && (keep[i] = true; push!(stack, i))
    end
    while !isempty(stack)
        i = pop!(stack)
        for j in p.deps[i]
            keep[j] || (keep[j] = true; push!(stack, j))
        end
    end
    return findall(keep)
end

"""
    calls(p::Program, units, variables)

Calls of functions in `units`: `(unit, node, name)` for each index expression whose
head is a name that is not a variable, followed by an argument list.
`variables` are names defined outside the program, e.g. data sets from `vars_pull`.
"""
function calls(p::Program, units, variables)
    t = p.tree
    out = Tuple{Int,Int32,Symbol}[]
    for i in units
        _calls!(out, p, i, p.units[i].node, variables)
    end
    return out
end
function _calls!(out, p, i, n, variables)
    t = p.tree
    if kind(t, n) == Index
        h = child(t, n, 1)
        if kind(t, h) == Identifier && nkids(t, n) > 1 && kind(t, child(t, n, 2)) == Paren
            name = sym(t, h)
            name in p.defined || name in variables || push!(out, (i, n, name))
        end
    end
    for c in children(t, n)
        _calls!(out, p, i, c, variables)
    end
    return out
end
call_args(t::Tree, call) = children(t, child(t, call, 2))

"""
    definition(p::Program, i, node)

What `node`, used in unit `i`, stands for: the right-hand side of the full definition
reaching it if it is a variable, with the units that later change part of it.
"""
function definition(p::Program, i, node)
    t = p.tree
    kind(t, node) == Identifier || return (node, Int32[])
    v = sym(t, node)
    defs = reaching!(Int32[], p.units, i, v)
    isempty(defs) && return (node, Int32[])
    full = last(defs)
    u = p.units[full]
    (u.partial || kind(t, u.node) != Assign) && return (node, defs)
    return (child(t, u.node, 2), defs[1:end-1])
end
