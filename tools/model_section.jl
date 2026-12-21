# The model section of an entry: its typified model, life cycle, temperature response,
# sexes and development delay, from the components predict uses (model_components.tsv).
#
# Life cycles follow the DEBtool_J model constructors (src/animals/modes.jl), with the
# transitions an entry adds where DEBtool_J adds them (add_transition and split_stage).

using OrderedCollections: OrderedDict

const Section = OrderedDict{String,Any}

stage(name; kw...) = Section("stage" => name, (string(k) => v for (k, v) in kw)...)
# Keyword names with spaces
withkey(d, k, v) = (d[k] = v; d)

embryo() = stage("embryo"; feeds=false)
juvenile(; kw...) = stage("juvenile"; growth="isomorph", feeds=true, allocation="maturing", kw...)
adult(; kw...) = stage("adult"; growth="isomorph", feeds=true, allocation="reproducing", kw...)
instar(n; kw...) = stage("instar"; number=n, feeds=true, kw...)
reproducing(s, threshold) = withkey(s, "buffer threshold", threshold)

# The stages of each typified model, each with the transition that ends it, nothing for death.
# Written as transitions and stages alternating.
function life_cycle(model)
    acc = (; accelerated=true)
    model == "std" && return [embryo() => "birth", juvenile() => "puberty", adult() => nothing]
    model == "stf" && return [stage("foetus"; feeds=true) => "birth", juvenile() => "puberty", adult() => nothing]
    model == "stx" && return [stage("foetus"; feeds=true) => "birth", stage("baby"; growth="isomorph", feeds=true, allocation="maturing") => "weaning",
        juvenile() => "puberty", adult() => nothing]
    model == "ssj" && return [embryo() => "birth", stage("larva"; growth="isomorph", feeds=true, allocation="maturing") => "start of metamorphosis",
        stage("metamorphosis"; growth="isomorph", feeds=false, allocation="maturing") => "metamorphosis", juvenile() => "puberty", adult() => nothing]
    model == "sbp" && return [embryo() => "birth", juvenile() => "puberty", adult(; growth="none") => nothing]
    model == "abj" && return [embryo() => "birth", juvenile(; growth="V1-morph") => "metamorphosis",
        juvenile(; acc...) => "puberty", adult(; acc...) => nothing]
    model == "abp" && return [embryo() => "birth", juvenile(; growth="V1-morph") => "puberty", adult(; growth="none", acc...) => nothing]
    model == "asj" && return [embryo() => "birth", juvenile() => "start of metamorphosis", juvenile(; growth="V1-morph") => "metamorphosis",
        juvenile(; acc...) => "puberty", adult(; acc...) => nothing]
    model == "hep" && return [embryo() => "birth", instar(1; growth="V1-morph", allocation="maturing") => "puberty",
        reproducing(instar(2; growth="isomorph", accelerated=true, allocation="reproducing"), "density") => "emergence",
        stage("imago"; growth="none", accelerated=true, feeds=false) => nothing]
    model == "hax" && return [embryo() => "birth", instar(1; growth="V1-morph", allocation="maturing") => "puberty",
        reproducing(instar(2; growth="isomorph", accelerated=true, allocation="reproducing"), "density") => "pupation",
        stage("pupa"; growth="isomorph", accelerated=true, feeds=false) => "emergence",
        stage("imago"; growth="none", accelerated=true, feeds=false) => nothing]
    model == "hex" && return [embryo() => "birth",
        reproducing(instar(1; growth="V1-morph", allocation="reproducing"), "maximum fraction") => "pupation",
        stage("pupa"; growth="isomorph", accelerated=true, feeds=false) => "emergence",
        stage("imago"; growth="none", accelerated=true, feeds=false) => nothing]
    return nothing
end

# Maturity thresholds of transitions
const THRESHOLDS = Dict("birth" => "E_Hb", "hatch" => "E_Hh", "start of metamorphosis" => "E_Hs", "weaning" => "E_Hx",
    "metamorphosis" => "E_Hj", "puberty" => "E_Hp", "emergence" => "E_He")

# A transition splits the first stage it falls in, as DEBtool_J's split_stage
function split_stage(transition, s)
    name = s["stage"]
    transition == "hatch" && name == "embryo" && return stage("embryo"; feeds=false), stage("free embryo"; feeds=false)
    transition == "weaning" && name == "juvenile" && return stage("baby"; growth=s["growth"], feeds=true, allocation="maturing"), s
    transition == "metamorphosis" && name == "juvenile" &&
        return stage("larva"; growth=s["growth"], feeds=true, allocation="maturing"), s
    if startswith(transition, "moult ")
        k = parse(Int, transition[7:end])
        # The first instar of hep and hax matures as one stage
        k == 1 && name == "instar" && s["number"] == 1 && get(s, "allocation", "") == "maturing" && return nothing
        k == 1 && name == "juvenile" && get(s, "growth", "") == "V1-morph" &&
            return instar(1; growth="V1-morph", allocation="maturing"), instar(2; growth="V1-morph", allocation="maturing")
        name == "instar" && s["number"] == k && get(s, "growth", "") == "V1-morph" &&
            return s, merge(s, Section("number" => k + 1))
    end
    return nothing
end

# Add a transition the life cycle does not have, splitting the first stage it falls in
function add_transition(lc, transition)
    any(t -> t == transition, last.(lc)) && return lc
    for (i, (s, t)) in enumerate(lc)
        sp = split_stage(transition, s)
        isnothing(sp) && continue
        return [lc[1:i-1]; sp[1] => transition; sp[2] => t; lc[i+1:end]]
    end
    return lc
end

const OPTIONAL_TRANSITIONS = ("hatch", "weaning", "metamorphosis")

function model_life_cycle(model, comps)
    lc = life_cycle(model)
    isnothing(lc) && return nothing
    used = Set(v for (k, v) in comps if k == "threshold")
    for t in OPTIONAL_TRANSITIONS
        THRESHOLDS[t] in used && (lc = add_transition(lc, t))
    end
    moults = sort!([parse(Int, v) for (k, v) in comps if k == "moult"])
    for k in moults
        lc = add_transition(lc, "moult $k")
    end
    # Transitions and stages alternating, from fertilization to death
    transition(t) = Section("transition" => t)
    out = Any[transition("fertilization")]
    for (s, t) in lc
        push!(out, s, transition(something(t, "death")))
    end
    return out
end

# Temperature response from the parameters of the entry's temperature corrections.
# The most complete set, as corrections in different places use subsets of it.
function temperature_response(comps)
    sets = [split(v, ',') for (k, v) in comps if k == "tempcorr" && !isempty(v)]
    isempty(sets) && return nothing
    ps = sets[argmax(length.(sets))]
    p(x) = Section("parameter" => x)
    out = Section("reference" => Section("value" => 293.15, "units" => "K"))
    arr = filter(x -> occursin(r"^T_A\w*$", x) && !(x in ("T_AL", "T_AH")), ps)
    length(arr) == 1 || return nothing
    out["arrhenius"] = p(only(arr))
    "T_L" in ps && "T_AL" in ps && (out["low"] = Section("temperature" => p("T_L"), "arrhenius" => p("T_AL")))
    "T_H" in ps && "T_AH" in ps && (out["high"] = Section("temperature" => p("T_H"), "arrhenius" => p("T_AH")))
    return out
end

# Male parameters by the parameter each replaces: z_m for z, E_Hpm for E_Hp
function sexes(comps)
    males = [v for (k, v) in comps if k == "male"]
    isempty(males) && return nothing
    female(v) = endswith(v, "_m") ? v[1:end-2] : v[1:end-1]
    return Section("male" => Section("parameters" => Section(female(v) => v for v in sort(males))))
end

function model_section(model, comps, delay)
    lc = model_life_cycle(model, comps)
    isnothing(lc) && return nothing
    out = Section("type" => model, "life cycle" => lc)
    tr = temperature_response(comps)
    isnothing(tr) || (out["temperature response"] = tr)
    sx = sexes(comps)
    isnothing(sx) || (out["sexes"] = sx)
    delay && (out["development delay"] = Section("parameter" => "t_0"))
    return out
end

# Components per species from model_components.tsv
function read_components(file)
    out = Dict{String,Vector{Tuple{String,String}}}()
    for l in Iterators.drop(eachline(file), 1)
        s, k, v = split(l, '\t')
        push!(get!(out, s, Tuple{String,String}[]), (k, v))
    end
    return out
end
