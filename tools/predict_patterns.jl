# Group predict_structure.tsv rows into prediction patterns:
# data kind, DEBtool functions used, local subfunctions, and entry-specific parameters.
#
# Usage: julia predict_patterns.jl predict_structure.tsv json_dir

using JSON3

tsv, json_dir = ARGS

# Elementary functions that say nothing about the prediction pattern
const NOISE = Set(split("tempcorr parscomp_st vars_pull length size exp log log10 sqrt max min sum abs ones zeros " *
    "repmat mean cumsum cumprod floor ceil round isempty numel find any all reshape linspace interp1 spline " *
    "real imag isreal isnan isinf disp fprintf sprintf num2str strcmp error warning struct fieldnames cat horzcat " *
    "vertcat diff prod sort unique trapz polyval nargin exist min max odeset beta gamma erf expint"))

rows = [split(l, '\t') for l in Iterators.drop(eachline(tsv), 1)]
species = unique(first.(rows))

# Parameter names used by many entries are standard; the rest are entry specific
parcount = Dict{String,Int}()
kinds = Dict{Tuple{String,String},String}()
for s in species
    j = JSON3.read(read(joinpath(json_dir, "$s.json"), String))
    for k in keys(j.par)
        parcount[string(k)] = get(parcount, string(k), 0) + 1
    end
    for (k, v) in pairs(j.data)
        kinds[(s, string(k))] = v isa AbstractVector ? "uni" : (v isa JSON3.Object ? "struct" : "zero")
    end
end
standard = Set(k for (k, n) in parcount if n > 0.2 * length(species))

pattern(r) = begin
    s, field, fns, inputs, locals = r
    kind = get(kinds, (s, field), "?")
    f = sort(filter(x -> !isempty(x) && !(x in NOISE) && !(x in split(locals, ',')), split(fns, ',')))
    extra = sort([replace(x, "par." => "") for x in split(inputs, ',') if startswith(x, "par.") && !(replace(x, "par." => "") in standard)])
    # Generalise entry-specific parameter names like f_tL1 to f_*
    extra = unique(replace.(extra, r"^(f|t|del_M|T)_?.*$" => s"\1_*"))
    l = isempty(locals) ? "" : " +local"
    "$kind | $(join(f, ','))$l | $(join(extra, ','))"
end

counts = Dict{String,Int}()
examples = Dict{String,String}()
for r in rows
    p = pattern(r)
    counts[p] = get(counts, p, 0) + 1
    haskey(examples, p) || (examples[p] = "$(r[1]).$(r[2])")
end
println("entries: ", length(species), ", predicted data sets: ", length(rows), ", patterns: ", length(counts))
println("standard parameters: ", join(sort(collect(standard)), ' '))
cum = 0
for (p, n) in sort(collect(counts); by=last, rev=true)[1:min(60, end)]
    global cum += n
    println(lpad(n, 5), lpad(round(100cum / length(rows); digits=1), 6), "%  ", p, "   e.g. ", examples[p])
end
