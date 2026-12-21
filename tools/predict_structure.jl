# Static analysis of AmP predict files: for each prdData field, trace the assignments
# it depends on and record the functions called and the data/auxData inputs used.
# Nothing is executed.
#
# Usage: julia predict_structure.jl entries_dir json_dir out.tsv

const IDENT = r"[A-Za-z_]\w*"
const KEYWORDS = Set(["if", "else", "elseif", "end", "for", "while", "function", "return", "switch",
    "case", "otherwise", "break", "continue", "try", "catch", "global", "persistent"])

# Remove comments and line continuations, split into statements
function statements(src)
    lines = String[]
    buf = ""
    for raw in eachline(IOBuffer(src))
        line = replace(raw, r"%.*$" => "")
        if occursin("...", line)
            buf *= replace(line, r"\.\.\..*$" => " ")
            continue
        end
        push!(lines, buf * line)
        buf = ""
    end
    stmts = String[]
    for line in lines
        depth = 0
        start = 1
        for (i, c) in pairs(line)
            c in "([{" && (depth += 1)
            c in ")]}" && (depth -= 1)
            if (c == ';' || c == ',') && depth == 0
                push!(stmts, strip(line[start:prevind(line, i)]))
                start = nextind(line, i)
            end
        end
        push!(stmts, strip(line[start:end]))
    end
    return filter(!isempty, stmts)
end

# Split the main predict function from local subfunctions
function split_functions(src)
    # Leading blank or comment lines would split off the main function itself
    src = replace(src, r"^(\s*%[^\n]*\n|\s*\n)*" => "")
    parts = split(src, r"\n\s*function\s")
    main = parts[1]
    subs = Dict{String,String}()
    for p in parts[2:end]
        m = match(r"^[^=\n]*=?\s*(\w+)\s*\(", p)
        isnothing(m) || (subs[m.captures[1]] = p)
    end
    return main, subs
end

# Assignment targets and the identifiers used on the right-hand side
function parse_assignment(s)
    m = match(r"^\s*(\[[^\]]*\]|[\w\.\(\)\{\}:,\s']+?)\s*=(?!=)\s*(.*)$", s)
    isnothing(m) && return nothing
    lhs, rhs = m.captures
    targets = [x.match for x in eachmatch(r"[A-Za-z_][\w\.]*(\([^)]*\)|\{[^}]*\})?", lhs)]
    return targets, rhs
end

identifiers(rhs) = [x.match for x in eachmatch(r"[A-Za-z_][\w]*(?:\.[A-Za-z_]\w*)*", replace(rhs, r"'[^']*'" => ""))]
# Functions called, or passed as handles like @dget_L
called(rhs) = [something(m.captures...) for m in eachmatch(r"([A-Za-z_]\w*)\s*\(|@([A-Za-z_]\w*)", replace(rhs, r"'[^']*'" => ""))]

function analyse(file, datanames, parnames)
    # Some entries use old Mac line endings
    src = replace(read(file, String), "\r\n" => "\n", "\r" => "\n")
    main, subs = split_functions(src)
    # Closure of each variable at the current point: functions called and inputs used
    env = Dict{String,Tuple{Set{String},Set{String}}}()
    prd = Dict{String,Tuple{Set{String},Set{String}}}()
    function closure(rhs)
        fns = Set{String}(called(rhs))
        inputs = Set{String}()
        for id in identifiers(rhs)
            parts = split(id, '.')
            base = parts[1]
            if base == "temp" && length(parts) > 1
                push!(inputs, "temp." * parts[2])
            elseif haskey(env, base)
                union!(fns, env[base][1]); union!(inputs, env[base][2])
            elseif base in datanames
                push!(inputs, "data." * base)
            elseif base in parnames
                push!(inputs, "par." * base)
            end
        end
        filter!(fn -> !(fn in KEYWORDS) && !haskey(env, fn) && !(fn in datanames) && !(fn in parnames) && fn != "temp", fns)
        return fns, inputs
    end
    for s in statements(main)
        a = parse_assignment(s)
        isnothing(a) && continue
        targets, rhs = a
        c = closure(rhs)
        for t in targets
            if startswith(t, "prdData.")
                f = replace(split(t, '.')[2], r"[\(\{].*" => "")
                old = get(prd, f, (Set{String}(), Set{String}()))
                prd[f] = (union(old[1], c[1]), union(old[2], c[2]))
            else
                base = replace(split(t, '.')[1], r"[\(\{].*" => "")
                # Indexed or field assignment updates rather than replaces
                if occursin(r"[\(\.\{]", t) && haskey(env, base)
                    env[base] = (union(env[base][1], c[1]), union(env[base][2], c[2]))
                else
                    env[base] = c
                end
            end
        end
    end
    result = Dict{String,NamedTuple}()
    for (f, (fns, inputs)) in prd
        result[f] = (; fns=sort(collect(fns)), inputs=sort(collect(inputs)),
            local_fns=sort(filter(fn -> haskey(subs, fn), collect(fns))))
    end
    return result, collect(keys(subs))
end

using JSON3

entries_dir, json_dir, out = ARGS
open(out, "w") do io
    println(io, "species\tfield\tfunctions\tinputs\tlocal_functions")
    for s in sort(readdir(entries_dir))
        file = joinpath(entries_dir, s, "predict_$s.m")
        jfile = joinpath(json_dir, "$s.json")
        (isfile(file) && isfile(jfile)) || continue
        j = JSON3.read(read(jfile, String))
        datanames = Set(string.(keys(j.data)))
        parnames = Set(string.(keys(j.parameters)))
        res, _ = try
            analyse(file, datanames, parnames)
        catch e
            println(stderr, s, ": ", e)
            continue
        end
        for (k, r) in sort(collect(res); by=first)
            println(io, s, '\t', k, '\t', join(r.fns, ','), '\t', join(r.inputs, ','), '\t', join(r.local_fns, ','))
        end
    end
end
