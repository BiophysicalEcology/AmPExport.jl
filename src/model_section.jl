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
    model == "ssj" && return [embryo() => "birth", stage("larva"; growth="isomorph", feeds=true, allocation="maturing") => "start of shrinking",
        stage("larva"; growth="isomorph", feeds=false, allocation="maturing") => "metamorphosis", juvenile() => "puberty", adult() => nothing]
    model == "sbp" && return [embryo() => "birth", juvenile() => "puberty", adult(; growth="none") => nothing]
    model == "abj" && return [embryo() => "birth", juvenile(; growth="V1-morph") => "metamorphosis",
        juvenile(; acc...) => "puberty", adult(; acc...) => nothing]
    model == "abp" && return [embryo() => "birth", juvenile(; growth="V1-morph") => "puberty", adult(; growth="none", acc...) => nothing]
    model == "asj" && return [embryo() => "birth", juvenile() => "start of acceleration", juvenile(; growth="V1-morph") => "metamorphosis",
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

# Maturity thresholds of transitions. E_Hs starts acceleration in asj and shrinking in ssj.
const THRESHOLDS = Dict("birth" => "E_Hb", "hatch" => "E_Hh", "start of acceleration" => "E_Hs", "start of shrinking" => "E_Hs",
    "weaning" => "E_Hx", "metamorphosis" => "E_Hj", "puberty" => "E_Hp", "emergence" => "E_He")
# Durations of the stage a transition ends: in ssj, metamorphosis follows t_sj without food
const DURATIONS = Dict("metamorphosis" => "t_sj")

# The transition of a model's life cycle at a maturity threshold: E_Hs starts acceleration in asj and shrinking in ssj
function threshold_transition(model, threshold)
    for (_, t) in something(life_cycle(model), [])
        !isnothing(t) && get(THRESHOLDS, t, nothing) == threshold && return t
    end
    return nothing
end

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
    used = Set(v for (k, v) in comps if k == "threshold" || k == "duration")
    for t in OPTIONAL_TRANSITIONS
        THRESHOLDS[t] in used && (lc = add_transition(lc, t))
    end
    moults = sort!([parse(Int, v) for (k, v) in comps if k == "moult"])
    for k in moults
        lc = add_transition(lc, "moult $k")
    end
    # Transitions and stages alternating, from fertilization to death, each transition with
    # the maturity threshold predict uses for it
    function transition(t)
        tr = Section("transition" => t)
        th = get(THRESHOLDS, t, nothing)
        !isnothing(th) && th in used && (tr["threshold"] = Section("parameter" => th))
        du = get(DURATIONS, t, nothing)
        !isnothing(du) && du in used && (tr["after"] = Section("parameter" => du))
        return tr
    end
    out = Any[transition("fertilization")]
    for (s, t) in lc
        push!(out, s, transition(something(t, "death")))
    end
    return out
end

# Temperature response from the parameters of the entry's temperature corrections, or none
# when predict never corrects for temperature. Of several sets, the most complete one used
# for the most data sets: smaller sets are usually the same response partly applied.
function temperature_response(comps)
    any(((k, _),) -> k == "tempcorr", comps) || return "none"
    sets = unique([v for (k, v) in comps if k == "tempcorr" && !isempty(v)])
    isempty(sets) && return nothing
    uses(set) = count(((k, v),) -> k == "tempcorr data" && last(split(v)) == set, comps)
    best = sort(sets; by=set -> (length(split(set, ',')), uses(set)), rev=true)[1]
    return response(split(best, ','))
end

# A response from its parameter names: T_AL and T_AH the Arrhenius temperatures below and above
# the range, T_L* and T_H* its bounds, and one other T_A* the Arrhenius temperature
function response(ps)
    p(x) = Section("parameter" => x)
    one(f) = (xs = filter(f, ps); length(xs) == 1 ? only(xs) : nothing)
    arr = one(x -> startswith(x, "T_A") && !startswith(x, "T_AL") && !startswith(x, "T_AH"))
    isnothing(arr) && return nothing
    out = Section("reference" => Section("value" => 293.15, "units" => "K"), "arrhenius" => p(arr))
    for (side, t, a) in (("low", "T_L", "T_AL"), ("high", "T_H", "T_AH"))
        bound = one(x -> startswith(x, t))
        arrb = one(x -> startswith(x, a))
        !isnothing(bound) && !isnothing(arrb) && (out[side] = Section("temperature" => p(bound), "arrhenius" => p(arrb)))
    end
    return out
end

# Male parameters by the parameter each replaces: z_m for z, E_Hpm for E_Hp
function sexes(comps)
    males = [v for (k, v) in comps if k == "male"]
    isempty(males) && return nothing
    female(v) = endswith(v, "_m") ? v[1:end-2] : v[1:end-1]
    male = Section("parameters" => Section(female(v) => v for v in sort(males)))
    # Where male calls get their birth state: their own birth, or the female's
    births = Set(last(split(v)) for (k, v) in comps if k == "male call")
    births == Set(["own"]) && (male["diverges at"] = "fertilization")
    births == Set(["shared"]) && (male["diverges at"] = "birth")
    return Section("male" => male)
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
