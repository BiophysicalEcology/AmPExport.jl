# Rewrite JSON files indented, with arrays of scalars on one line.
# Usage: julia format_json.jl file.json...
using JSON3

isscalar(x) = !(x isa AbstractDict || x isa AbstractVector)

function format(io, x::AbstractDict, indent)
    isempty(x) && return print(io, "{}")
    println(io, "{")
    for (i, (k, v)) in enumerate(pairs(x))
        print(io, " "^(indent + 2), JSON3.write(string(k)), ": ")
        format(io, v, indent + 2)
        println(io, i < length(x) ? "," : "")
    end
    print(io, " "^indent, "}")
end
function format(io, x::AbstractVector, indent)
    if all(isscalar, x)
        print(io, "[", join((JSON3.write(v) for v in x), ", "), "]")
    else
        println(io, "[")
        for (i, v) in enumerate(x)
            print(io, " "^(indent + 2))
            format(io, v, indent + 2)
            println(io, i < length(x) ? "," : "")
        end
        print(io, " "^indent, "]")
    end
end
format(io, x, indent) = print(io, JSON3.write(x))

write_json(f, x) = write(f, sprint(io -> format(io, x, 0)) * "\n")

if abspath(PROGRAM_FILE) == @__FILE__
    for f in ARGS
        write_json(f, JSON3.read(read(f, String)))
    end
end
