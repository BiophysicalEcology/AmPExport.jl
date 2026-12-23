# Typed ASTs of MATLAB files, loaded once from the JSON written by octave_ast/ast_json.
#
# A file is a flat arena: node i has a kind, a symbol (name, operator or string),
# a number, a line, and its children as a range of `kids`. Analyses use
# `children(t, i)`, a view, so walking a tree allocates nothing.

using JSON3

@enum Kind::UInt8 begin
    None
    Identifier
    NumberConst
    StringConst
    LogicalConst
    EmptyMatrix
    EmptyCell
    Assign        # [lhs, rhs], sym = operator
    MultiAssign   # [rhs, lhs...], sym = operator
    Binary        # [lhs, rhs], sym = operator
    Prefix        # [operand], sym = operator
    Postfix       # [operand], sym = operator
    Index         # [expr, steps...]
    Paren         # [args...]
    Brace         # [args...]
    Field         # sym = name
    DynField      # [expr]
    MatrixLit     # [rows...]
    CellArray     # [rows...]
    Row           # [elements...]
    Range         # [base, increment or None, limit]
    End
    MagicColon
    BlackHole
    FcnHandle     # sym = name
    AnonFcn       # [Row(params), body]
    Block         # [statements...]
    If            # [clauses...]
    IfClause      # [cond, Block]
    Else          # [Block]
    Switch        # [value, cases...]
    Case          # [label, Block]
    Otherwise     # [Block]
    For           # [var, expr, Block]
    ComplexFor    # [Row(vars), expr, Block]
    While         # [cond, Block]
    DoUntil       # [cond, Block]
    Try           # [Block, Block]
    UnwindProtect # [Block, Block]
    Break
    Continue
    Return
    Decl
    NoOp
    FunctionDef   # [Row(params), Row(returns), Block], sym = name
    Unknown
end

struct Tree
    kind::Vector{Kind}
    sym::Vector{Symbol}
    num::Vector{Float64}
    line::Vector{Int32}
    first::Vector{Int32}
    nkids::Vector{Int32}
    kids::Vector{Int32}
    functions::Vector{Int32}   # main function first, then subfunctions
end
Tree() = Tree(Kind[], Symbol[], Float64[], Int32[], Int32[], Int32[], Int32[], Int32[])

const NOSYM = Symbol("")

kind(t::Tree, i) = @inbounds t.kind[i]
sym(t::Tree, i) = @inbounds t.sym[i]
num(t::Tree, i) = @inbounds t.num[i]
children(t::Tree, i) = @inbounds view(t.kids, t.first[i]:t.first[i]+t.nkids[i]-1)
child(t::Tree, i, k) = @inbounds t.kids[t.first[i]+k-1]
nkids(t::Tree, i) = @inbounds Int(t.nkids[i])

# Add a node with n child slots to fill, returning its index
function node!(t::Tree, k::Kind, s::Symbol, x::Float64, line::Int32, n::Int)
    push!(t.kind, k); push!(t.sym, s); push!(t.num, x); push!(t.line, line)
    push!(t.first, length(t.kids) + 1); push!(t.nkids, n)
    resize!(t.kids, length(t.kids) + n)
    return Int32(length(t.kind))
end
setkid!(t::Tree, i, k, c) = (@inbounds t.kids[t.first[i]+k-1] = c; nothing)

# ---------------------------------------------------------------------------
# Loading from JSON: the only place with untyped values

line(x) = Int32(get(x, :line, 0))
leaf!(t, k, x; s=NOSYM, v=0.0) = node!(t, k, s, v, line(x), 0)

function many!(t, k, x, items; s=NOSYM)
    i = node!(t, k, s, 0.0, line(x), length(items))
    for (j, c) in enumerate(items)
        setkid!(t, i, j, build!(t, c))
    end
    return i
end
function block!(t, stmts)
    stmts = isnothing(stmts) ? () : [s.node for s in stmts if s.type == "statement"]
    i = node!(t, Block, NOSYM, 0.0, Int32(0), length(stmts))
    for (j, s) in enumerate(stmts)
        setkid!(t, i, j, build!(t, s))
    end
    return i
end
function fixed!(t, k, x, parts...; s=NOSYM)
    i = node!(t, k, s, 0.0, line(x), length(parts))
    for (j, p) in enumerate(parts)
        setkid!(t, i, j, p isa Function ? p() : build!(t, p))
    end
    return i
end
rows!(t, k, x) = begin
    i = node!(t, k, NOSYM, 0.0, line(x), length(x.rows))
    for (j, r) in enumerate(x.rows)
        setkid!(t, i, j, many!(t, Row, x, r))
    end
    i
end

build!(t::Tree, ::Nothing) = node!(t, None, NOSYM, 0.0, Int32(0), 0)
function build!(t::Tree, x)
    ty = x.type
    ty == "identifier" && return leaf!(t, Identifier, x; s=Symbol(x.name))
    if ty == "constant"
        k = x.kind
        k == "number" && return leaf!(t, NumberConst, x; v=isnothing(x.value) ? (x.value_nonfinite == "NaN" ? NaN : x.value_nonfinite == "-Inf" ? -Inf : Inf) : Float64(x.value))
        k == "string" && return leaf!(t, StringConst, x; s=Symbol(x.value))
        k == "logical" && return leaf!(t, LogicalConst, x; v=Float64(x.value))
        k == "empty_matrix" && return leaf!(t, EmptyMatrix, x)
        k == "empty_cell" && return leaf!(t, EmptyCell, x)
        return leaf!(t, Unknown, x; s=Symbol(k))
    end
    ty == "assign" && return fixed!(t, Assign, x, x.lhs, x.rhs; s=Symbol(x.op))
    ty == "multi_assign" && return many!(t, MultiAssign, x, [x.rhs; collect(x.lhs)]; s=Symbol(x.op))
    ty in ("binary", "boolean", "compound_binary") && return fixed!(t, Binary, x, x.lhs, x.rhs; s=Symbol(x.op))
    ty == "prefix" && return fixed!(t, Prefix, x, x.operand; s=Symbol(x.op))
    ty == "postfix" && return fixed!(t, Postfix, x, x.operand; s=Symbol(x.op))
    ty == "index" && return many!(t, Index, x, [x.expr; collect(x.chain)])
    ty == "paren" && return many!(t, Paren, x, x.args)
    ty == "brace" && return many!(t, Brace, x, x.args)
    ty == "field" && return leaf!(t, Field, x; s=Symbol(x.name))
    ty == "dynfield" && return fixed!(t, DynField, x, x.expr)
    ty == "matrix" && return rows!(t, MatrixLit, x)
    ty == "cell" && return rows!(t, CellArray, x)
    ty == "colon" && return fixed!(t, Range, x, x.base, x.increment, x.limit)
    ty == "end" && return leaf!(t, End, x)
    ty == "magic_colon" && return leaf!(t, MagicColon, x)
    ty == "black_hole" && return leaf!(t, BlackHole, x)
    ty == "fcn_handle" && return leaf!(t, FcnHandle, x; s=Symbol(x.name))
    ty == "anon_fcn_handle" && return fixed!(t, AnonFcn, x, () -> many!(t, Row, x, x.params), x.body)
    ty == "if" && return many!(t, If, x, x.clauses)
    ty == "if_clause" && return fixed!(t, IfClause, x, x.cond, () -> block!(t, x.body))
    ty == "else" && return fixed!(t, Else, x, () -> block!(t, x.body))
    ty == "switch" && return many!(t, Switch, x, [x.value; collect(x.cases)])
    ty == "case" && return fixed!(t, Case, x, x.label, () -> block!(t, x.body))
    ty == "otherwise" && return fixed!(t, Otherwise, x, () -> block!(t, x.body))
    ty == "for" && return fixed!(t, For, x, x.var, x.expr, () -> block!(t, x.body))
    ty == "complex_for" && return fixed!(t, ComplexFor, x, () -> many!(t, Row, x, x.vars), x.expr, () -> block!(t, x.body))
    ty == "while" && return fixed!(t, While, x, x.cond, () -> block!(t, x.body))
    ty == "do_until" && return fixed!(t, DoUntil, x, x.cond, () -> block!(t, x.body))
    ty == "try" && return fixed!(t, Try, x, () -> block!(t, x.body), () -> block!(t, x.catch))
    ty == "unwind_protect" && return fixed!(t, UnwindProtect, x, () -> block!(t, x.body), () -> block!(t, x.cleanup))
    ty == "break" && return leaf!(t, Break, x)
    ty == "continue" && return leaf!(t, Continue, x)
    ty == "return" && return leaf!(t, Return, x)
    ty == "decl" && return leaf!(t, Decl, x)
    ty == "no_op" && return leaf!(t, NoOp, x)
    return leaf!(t, Unknown, x; s=Symbol(ty))
end

function function!(t::Tree, f)
    i = fixed!(t, FunctionDef, f, () -> many!(t, Row, f, f.params), () -> many!(t, Row, f, f.returns),
        () -> block!(t, f.body); s=Symbol(f.name))
    push!(t.functions, i)
    return i
end

"""
    load_tree(file_ast)

The `Tree` of one file's AST object, e.g. `ast.files.predict`, or `nothing` if it failed to parse.
"""
function load_tree(f)
    (f isa JSON3.Object && haskey(f, :functions)) || return nothing
    t = Tree()
    sizehint!(t.kind, 4096); sizehint!(t.kids, 4096)
    foreach(fn -> function!(t, fn), f.functions)
    return t
end

"""
    load_predict(ast_dir, species)

The `Tree` of the predict file of `species`.
"""
load_predict(ast_dir, species) =
    load_tree(JSON3.read(read(joinpath(ast_dir, "$species.json"), String)).files.predict)

# Parts of nodes by kind
function_name(t::Tree, f) = sym(t, f)
function_params(t::Tree, f) = children(t, child(t, f, 1))
function_returns(t::Tree, f) = children(t, child(t, f, 2))
function_body(t::Tree, f) = child(t, f, 3)

# ---------------------------------------------------------------------------
# A binary cache of the trees of one file kind, e.g. :predict, for all species

using Serialization

"""
    load_trees(ast_dir, file=:predict; cache=joinpath(dirname(ast_dir), "octave_ast_cache"))

Trees of `file` for every species in `ast_dir`, as a `Dict` of species to `Tree`
(`nothing` for files that failed to parse). Cached in `cache`, rebuilt when missing.
"""
function load_trees(ast_dir, file::Symbol=:predict; cache=joinpath(dirname(normpath(ast_dir)), "octave_ast_cache"))
    path = joinpath(cache, "$file.jls")
    isfile(path) && return deserialize(path)::Dict{Base.String,Union{Nothing,Tree}}
    trees = Dict{Base.String,Union{Nothing,Tree}}()
    for f in readdir(ast_dir)
        endswith(f, ".json") || continue
        trees[f[1:end-5]] = load_tree(JSON3.read(read(joinpath(ast_dir, f), Base.String)).files[file])
    end
    mkpath(cache)
    serialize(path, trees)
    return trees
end
