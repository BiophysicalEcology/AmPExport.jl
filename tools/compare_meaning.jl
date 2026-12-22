# Where the meaning of a prediction from its code (data_meaning.tsv) and the kind
# classify gives from labels (classified.tsv) disagree: quantity, events and sex.
#
# Usage: julia compare_meaning.jl data_meaning.tsv classified.tsv out.tsv

using JSON3

meaning_tsv, classified_tsv, out = ARGS

# "time since=birth until=puberty male" as quantity, events and sex
function from_meaning(s)
    (isempty(s) || startswith(s, "unknown") || startswith(s, "param")) && return nothing
    words = split(s)
    q = String[]
    ev = Dict{String,String}()
    male = false
    for w in words
        if occursin('=', w)
            k, v = split(w, '='; limit=2)
            k in ("since", "until", "at") && (ev[k] = v)
        elseif w == "male"
            male = true
        elseif !(w in ("along", "scaled", "physical", "structural"))
            push!(q, w)
        end
    end
    return (; q=join(q, ' '), since=get(ev, "since", ""), until=get(ev, "until", get(ev, "at", "")), male)
end

str(x) = x isa AbstractString ? String(x) : ""
function from_kind(v)
    q = str(get(v, :quantity, ""))
    since = str(get(v, :since, ""))
    until = str(get(v, :until, "")) * str(get(v, :at, ""))
    return (; q, since, until, male=get(v, :sex, "") == "male")
end

meanings = Dict{Tuple{String,String},Tuple{String,String}}()
for l in Iterators.drop(eachline(meaning_tsv), 1)
    s, d, x, y = split(l, '\t')
    meanings[(s, d)] = (x, y)
end

# Compare one variable: only what both say
function differs(a, b)
    a.q != b.q && return "quantity $(b.q) vs $(a.q)"
    !isempty(a.since) && !isempty(b.since) && a.since != b.since && return "since $(b.since) vs $(a.since)"
    !isempty(a.until) && !isempty(b.until) && a.until != b.until && return "event $(b.until) vs $(a.until)"
    # Males may be predicted with female parameters, but male parameters predict males
    a.male && !b.male && return "male parameters for data not labelled male"
    return nothing
end

rows = Tuple{String,String,String,String,String}[]
counts = Dict{String,Int}()
for l in Iterators.drop(eachline(classified_tsv), 1)
    f = split(l, '\t')
    s, d, shape, k = f[1], f[3], f[4], f[10]
    startswith(k, '{') || continue
    m = get(meanings, (s, d), nothing)
    isnothing(m) && continue
    kind = JSON3.read(k)
    vars = kind.variables
    ys = shape == "zero" ? [from_meaning(m[2])] : [from_meaning(m[1]), from_meaning(m[2])]
    any(isnothing, ys) && continue
    sex = get(kind, :sex, nothing)
    ks = [from_kind(v) for v in vars][1:min(end, length(ys))]
    # A data set's sex is the sex of its observed variable
    sex == "male" && (ks[end] = merge(ks[end], (; male=true)))
    for (a, b) in zip(ys, ks)
        r = differs(a, b)
        isnothing(r) && continue
        push!(rows, (s, d, r, k, join(m, " | ")))
        key = replace(r, r"\b(birth|puberty|weaning|metamorphosis|ultimate|fertilization|death|hatch|emergence|pupation)\b" => s -> s)
        counts[key] = get(counts, key, 0) + 1
        break
    end
end
open(out, "w") do io
    println(io, "species\tdata\tdifference (labels vs code)\tclassify\tcode")
    for r in rows
        println(io, join(r, '\t'))
    end
end
println("differences: ", length(rows))
for (k, n) in sort!(collect(counts); by=last, rev=true)[1:min(30, end)]
    println(lpad(n, 6), "  ", k)
end
