# Survey data names with their units, labels and shapes across exported entries
using JSON3
json_dir = ARGS[1]
seen = Dict{String,Dict{String,Int}}()
for f in readdir(json_dir; join=true)
    endswith(f, ".json") || continue
    j = JSON3.read(read(f, String))
    for (k, v) in pairs(j.data)
        k == :psd && continue
        u = get(j.txtData.units, k, "")
        l = get(j.txtData.label, k, "")
        shape = v isa AbstractVector ? "uni" : "zero"
        key = "$shape $(join(u isa AbstractVector ? u : [u], ',')) | $(join(l isa AbstractVector ? l : [l], " / "))"
        d = get!(seen, string(k), Dict{String,Int}())
        d[key] = get(d, key, 0) + 1
    end
end
for (k, d) in sort(collect(seen); by=x -> -sum(values(x[2])))[1:45]
    println(rpad(k, 6), lpad(sum(values(d)), 4), "  ", join(["$(n)× $(s)" for (s, n) in sort(collect(d); by=last, rev=true)[1:min(3, end)]], "  ;  "))
end
