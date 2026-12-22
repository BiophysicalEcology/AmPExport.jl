# Validate entry JSON files against schema/entry.schema.json and count the failures by where they are.
#
# Usage: julia validate_entries.jl schema.json json_dir [out.tsv]
# Writes out.tsv: species, path of the failing value, reason.

using JSON, JSONSchema

schema_file, json_dir = ARGS[1], ARGS[2]
out = length(ARGS) >= 3 ? ARGS[3] : nothing
schema = Schema(JSON.parsefile(schema_file))

# The innermost failing path, without array indices and data set names, to group failures
function location(x)
    path = string(x.path)
    p = replace(path, r"\[\d+\]" => "[]")
    return replace(p, r"^\$\.data\.[^.\[]+" => "\$.data.*")
end

failures = Tuple{String,String,String}[]
files = filter(f -> endswith(f, ".json"), readdir(json_dir; join=true))
for f in files
    r = validate(schema, JSON.parsefile(f))
    isnothing(r) && continue
    push!(failures, (first(splitext(basename(f))), string(r.path), first(split(string(r.reason), '\n'))))
end
println("entries: ", length(files), ", invalid: ", length(failures))
counts = Dict{String,Int}()
for (_, p, _) in failures
    k = replace(replace(p, r"\[\d+\]" => "[]"), r"^\$\.data\.[^.\[]+" => "\$.data.*")
    counts[k] = get(counts, k, 0) + 1
end
for (k, n) in sort(collect(counts); by=last, rev=true)[1:min(25, end)]
    println(lpad(n, 6), "  ", k)
end
isnothing(out) || open(out, "w") do io
    println(io, "species\tpath\treason")
    for (s, p, r) in failures
        println(io, s, '\t', p, '\t', r)
    end
end
