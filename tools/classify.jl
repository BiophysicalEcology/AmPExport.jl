# Classify every AmP data set by kind: what each column measures, at or between which
# events, for which sex and under which conditions. Data sets with a kind are written to
# self-describing JSON that any tool can load; data sets without one have no defined
# meaning, so they are only listed in the TSV with the reason.
#
# 1. describe: parse name, units and labels into a structured descriptor
# 2. kind: turn the descriptor plus predict context into a kind, or an unsupported reason
#
# Usage: julia classify.jl json_dir data_meaning.tsv model_components.tsv out.tsv out_json_dir

using JSON3, TOML, OrderedCollections
include(joinpath(@__DIR__, "format_json.jl"))
include(joinpath(@__DIR__, "model_section.jl"))

json_dir, meaning_tsv, components_tsv, out, out_json_dir = ARGS
const entries_dir = joinpath(dirname(json_dir), "entries")
const COMPONENTS = read_components(components_tsv)
# Data sets with errors in the AmP entry, as (species, data) => reason
const EXCLUDED = Dict((s, k) => r for (s, ds) in TOML.parsefile(joinpath(@__DIR__, "exclude.toml")) for (k, r) in ds)
# Label typos per species, corrected before parsing
const TYPOS = TOML.parsefile(joinpath(@__DIR__, "typos.toml"))
fix_typos(s, label::AbstractString) = foldl((l, (t, c)) -> replace(l, Regex("\\b$t\\b", "i") => c), get(TYPOS, s, Dict()); init=String(label))
fix_typos(s, labels) = map(l -> fix_typos(s, l), labels)

# Unit typos per species and data set, corrected before parsing
const UNIT_TYPOS = TOML.parsefile(joinpath(@__DIR__, "units.toml"))
function fix_units(s, name, v)
    fixes = get(get(UNIT_TYPOS, s, Dict()), name, nothing)
    isnothing(fixes) && return v
    fix(u) = get(fixes, u, u)
    raw = ordered(v)
    haskey(raw, "units") && (raw["units"] = fix(raw["units"]))
    haskey(raw, "columns") && foreach(c -> c["units"] = fix(c["units"]), raw["columns"])
    return JSON3.read(JSON3.write(raw))
end
# Parameters are listed as "par.<name>"
function fix_parameter_units(s, name, p)
    fixes = get(get(UNIT_TYPOS, s, Dict()), "par." * name, nothing)
    isnothing(fixes) || (p["units"] = get(fixes, p["units"], p["units"]))
    return p
end
# Conditions that vary over time but are hard-coded in predict files, per species and data set
const FORCING = TOML.parsefile(joinpath(@__DIR__, "forcing.toml"))
forcing(s, name) = get(get(FORCING, s, Dict()), name, nothing)
quantity_or_parameter(x::AbstractString, units) = Kind("parameter" => x)
quantity_or_parameter(x, units) = Kind("value" => x, "units" => units)
function forcing_condition(f)
    t = f["temperature"]
    haskey(t, "series") && return Kind("temperature" => Kind("series" => Kind("auxiliary" => t["series"])))
    s = t["seasonal"]
    return Kind("temperature" => Kind("seasonal" => Kind(
        "mean" => quantity_or_parameter(s["mean"], "°C"),
        "amplitude" => quantity_or_parameter(s["amplitude"], "K"),
        "phase" => quantity_or_parameter(s["phase"], "d"),
        "period" => quantity_or_parameter(get(s, "period", 365), "d"))))
end
forcing_parameters(f) = [v for v in values(get(f["temperature"], "seasonal", Dict())) if v isa AbstractString]
# Some entries use old Mac line endings
predict_source(s) = replace(read(joinpath(entries_dir, s, "predict_$s.m"), String), "\r\n" => "\n", "\r" => "\n")
# The definition of the variable predicted for data set `name`
function predicted_definition(s, name)
    src = predict_source(s)
    m = match(Regex("prdData\\.$name\\s*=\\s*([A-Za-z_]\\w*)"), src)
    isnothing(m) && return nothing
    d = match(Regex("^\\s*$(m[1])\\s*=([^\\n]*)", "m"), src)
    return isnothing(d) ? nothing : d[1]
end
# GSI from the reproduction buffer accumulated over a year at ultimate size
standard_gsi(s) = occursin(r"GSI *= *TC\w* *\* *365 *\* *k_M", predict_source(s))
# The prediction is a yearly reproduction rate, e.g. EN = TC * 365 * reprod_rate_j(LN(:,1)*del_M, f, pars_R)
function yearly_reproduction_rate(s, name)
    d = predicted_definition(s, name)
    return !isnothing(d) && occursin(r"365", d) && occursin(r"reprod_rate", d)
end
# The prediction is a fixed parameter, e.g. prdData.tR = t_R
function echoes_fixed_parameter(st, j)
    m = match(r"^parameter (\w+)$", st.y)
    isnothing(m) && return false
    p = get(j.parameters, Symbol(m[1]), nothing)
    return !isnothing(p) && p.free == 0
end

# ---------------------------------------------------------------------------
# Vocabulary, matched against lowercase labels

# Events, most specific first
const EVENTS = [
    r"\binstar\b" => "Instar",
    r"\binitial\b|\begg\b|\bfertili[sz]ation\b" => "Fertilization",
    r"\b(birth|born)\b" => "Birth",
    r"\bhatch" => "Hatch",
    r"\bpuberty\b" => "Puberty",
    r"\b(weaning|fledg)" => "Weaning",
    r"\bmetam" => "Metamorphosis",
    r"\bend (of )?\w+ stage\b" => "EndOfNamedStage",
    r"\bsettle" => "Settlement",
    r"\b(pupation|pupa)\b" => "Pupation",
    r"\b(emergence|imago)\b" => "Emergence",
    r"\b(1st|first) (brood|egg|clutch|litter)" => "FirstBrood",
    r"\b(ultimate|at death|maximum length|max length)\b" => "Ultimate",
]
# Neutral names of the events in the output
const EVENT_NAMES = Dict("Fertilization" => "fertilization", "Hatch" => "hatch", "Birth" => "birth",
    "Weaning" => "weaning", "Puberty" => "puberty", "Ultimate" => "ultimate", "Metamorphosis" => "metamorphosis",
    "Settlement" => "settlement", "Pupation" => "pupation", "Emergence" => "emergence",
    "Onset{Metamorphosis}" => "start of metamorphosis")
const SUPPORTED_EVENTS = Set(keys(EVENT_NAMES))
eventname(e) = EVENT_NAMES[e]
moultname(k) = k == 0 ? "birth" : "moult $k"

# Length measures that need their own shape coefficient
const LENGTH_MEASURES = [r"\btotal length\b" => "total", r"\bstandard length\b" => "standard",
    r"\bfork length\b" => "fork", r"\bsvl\b|snout.vent" => "SVL", r"\bmantle\b" => "mantle",
    r"\bshell\b" => "shell", r"\bcarapace\b" => "carapace", r"\bdisc\b|\bdisk\b" => "disc",
    r"\bplastron\b" => "plastron", r"\bbell\b" => "bell", r"\bhead\b" => "head",
    r"\blength\b" => "length"]

firstmatch(pairs, s) = (i = findfirst(p -> occursin(first(p), s), pairs); isnothing(i) ? nothing : last(pairs[i]))

# Quantity of one column from its units and label
function quantity(unit, label)
    u, l = lowercase(strip(unit)), lowercase(label)
    occursin("gestation", l) && return "GestationTime"
    occursin(r"life ?span|longevity|age at death", l) && return "LifeSpan"
    if u in ("d", "yr", "h", "min", "s", "wk", "mnth")
        occursin("age", l) && return "Age"
        occursin(r"post (oviposition|fertili[sz]ation|spawning)", l) && return "Age"
        m = match(r"time since (\d+(?:st|nd|rd|th) (?:larval )?instar|\w+)", l)
        !isnothing(m) && occursin("instar", m.captures[1]) && return "TimeSince:Instar"
        isnothing(m) || return "TimeSince:" * something(firstmatch(EVENTS, m.captures[1]), m.captures[1])
        occursin(r"^time\b|\btime\b", l) && return "Time"
        return "Duration"
    end
    u in ("k", "c", "°c") && return "Temperature"
    occursin(r"ash.free", l) && return "AshFreeDryWeight"
    occursin(r"dry weight|dry mass", l) && return "DryWeight"
    u in ("g", "kg", "mg", "µg", "ug") && return occursin(r"wet|weight|mass", l) ? "WetWeight" : "Weight?"
    occursin(r"length|svl|diameter|height|width", l) && u in ("cm", "mm", "m", "µm", "um") && return "Length"
    u in ("#/d", "#/yr") && return "ReproductionRate"
    u == "#" && occursin(r"fecundity|clutch|cum reprod|eggs|litter", l) && return "CumulativeReproduction"
    # Respiration per unit body mass, e.g. ml/h.g, is mass-specific
    occursin(r"o2|respiration|bmr|rmr|metabolic", l) && return occursin(r"[/.](g|kg|mg)\b", u) ? "SpecificRespiration" : "Respiration"
    u == "g/g" && occursin("gonado", l) && return "GonadoSomaticIndex"
    u == "-" && occursin(r"surviv", l) && return "Survival"
    return "Other($unit)"
end

# Events and sex in AmP data names, e.g. Lp, Wwim, ab: a quantity prefix, an event suffix and m for males.
# j is the end of acceleration, which depends on the model.
const NAME_PATTERN = r"^(?:L|Ww|Wd|a|t)([0hbxjpie])([mf]?)$"
const NAME_EVENTS = Dict("0" => "Fertilization", "h" => "Hatch", "b" => "Birth", "x" => "Weaning",
    "j" => "EndOfAcceleration", "p" => "Puberty", "i" => "Ultimate", "e" => "Emergence")
const NAME_SEXES = Dict("m" => "male", "f" => "female", "" => nothing)
const END_OF_ACCELERATION = Dict("hep" => "Emergence", "hax" => "Pupation", "hex" => "Pupation")
name_event(name) = (m = match(NAME_PATTERN, name); isnothing(m) ? nothing : NAME_EVENTS[m.captures[1]])
name_sex(name) = (m = match(NAME_PATTERN, name); isnothing(m) ? nothing : NAME_SEXES[m.captures[2]])

sexof(label) = occursin(r"\bmales?\b", lowercase(label)) ? "male" :
    occursin(r"\bfemales?\b", lowercase(label)) ? "female" : nothing

function describe(name, v, s)
    if haskey(v, :value)
        shape = "zero"
        units = [string(v.units)]
        labels = fix_typos(s, [string(v.label)])
        treatments = [nothing]
        notes = String[]
    else
        cols = v.columns
        shape = length(cols) == 2 ? "uni" : "multi"
        units = [string(c.units) for c in cols]
        labels = fix_typos(s, [string(c.label) for c in cols])
        treatments = [haskey(c, :treatment) ? string(c.treatment) : nothing for c in cols]
        notes = fix_typos(s, haskey(v, :notes) ? [string(n) for n in v.notes] : String[])
    end
    label = join(unique(vcat(labels, notes)), " / ")
    quantities = [quantity(u, l) for (u, l) in zip(units, labels)]
    # "time since birth at puberty": the reference after "since" is not the event
    event = shape == "zero" ? firstmatch(EVENTS, replace(lowercase(label), r"\b(since|after|from) (the )?\w+" => "")) : nothing
    # Data named at birth (ab, Lb, Wwb) but labelled hatching: hatching is the start of feeding
    event == "Hatch" && occursin(r"^[A-Za-z]+b(_|$)", name) && (event = "Birth")
    # Maximum respiration and gonado-somatic index are at ultimate size, the i in JOi
    if shape == "zero" && isnothing(event) && (occursin(r"i$|_i$", name) || name == "GSI" || occursin(r"\b(max|maximum)\b", lowercase(label)))
        event = "Ultimate"
    end
    # A single observation at a given time or size, e.g. "length at 30 d"
    point = nothing
    if shape == "zero" && isnothing(event)
        m = match(r"(at|=)\D*?([0-9]+\.?[0-9]*)\s*\.?\s*(cm|mm|m|d|yr|wk|mnth|g)\b", lowercase(label))
        # also "at day 28" style, with the unit before the number
        isnothing(m) && (m = match(r"\bat (day|week|month|year) ([0-9]+\.?[0-9]*)()", lowercase(label)))
        if !isnothing(m)
            u = isempty(m.captures[3]) ? "d" : m.captures[3]
            x = u in ("cm", "mm", "m") ? "Length" : u == "g" ? "WetWeight" : "TimeSince:Birth"
            point = (; value=parse(Float64, m.captures[2]), units=u)
            shape = "uni"
            quantities = [x, only(quantities)]
            treatments = [nothing, nothing]
        end
    end
    # The name gives the event and sex when the label doesn't
    shape == "zero" && isnothing(event) && (event = name_event(name))
    measure = any(==("Length"), quantities) ? firstmatch(LENGTH_MEASURES, lowercase(label)) : nothing
    sexes = [isnothing(t) ? nothing : sexof(t) for t in treatments]
    sex = something(sexof(label), shape == "zero" ? name_sex(name) : nothing, Some(nothing))
    return (; name, shape, quantities, event, sex, sexes, measure, label, point)
end

# ---------------------------------------------------------------------------
# Context from the static predict trace and the entry's parameters and auxiliary data

# What each prediction is from its code (AmP_AST/data_meaning.jl), with the names it uses
# that predict does not define, and the library and local functions it calls
nonempty(s) = filter(!isempty, split(s, ','))
structure = Dict{Tuple{String,String},NamedTuple}()
for l in Iterators.drop(eachline(meaning_tsv), 1)
    s, f, x, y, names, fns, locals = split(l, '\t')
    structure[(s, f)] = (; x, y, fns=nonempty(fns), inputs=nonempty(names), locals=nonempty(locals))
end

# A meaning, e.g. "time since=birth until=puberty male", as its quantity, events and flags
function parse_meaning(s)
    (isempty(s) || startswith(s, "unknown") || startswith(s, "param")) && return nothing
    q = String[]
    out = Dict{String,String}()
    flags = Set{String}()
    for w in split(s)
        if occursin('=', w)
            k, v = split(w, '='; limit=2)
            out[k] = v
        elseif w in ("male", "along", "scaled", "physical", "structural")
            push!(flags, w)
        else
            push!(q, w)
        end
    end
    # Events with spaces are joined by underscores, e.g. start_of_metamorphosis
    ev(k) = haskey(out, k) ? replace(out[k], '_' => ' ') : nothing
    return (; q=join(q, ' '), since=ev("since"), until=ev("until"),
        at=ev("at"), measure=get(out, "measure", nothing), male="male" in flags,
        along="along" in flags, scaled="scaled" in flags)
end

# t_0 has no fixed meaning: a development delay, or a time offset of data
function t0_meaning(j)
    p = get(j.parameters, :t_0, nothing)
    label = isnothing(p) ? "" : lowercase(string(p.label))
    occursin(r"start dev", label) || return "time offset"
    # A delay "at T" is at the data temperature; "at 20 C" is at a reference temperature
    return occursin(r"at 20", label) ? "delay at T_ref" : "delay"
end

auxiliary(v, a) = haskey(v, :auxiliary) && haskey(v.auxiliary, a) ? v.auxiliary[a] : nothing

function context(s, name, v, j)
    species = s
    st = get(structure, (s, name), nothing)
    # A prediction with no traced inputs, e.g. assigned in eval strings, has unknown dependencies
    !isnothing(st) && all(isempty, st.inputs) && all(isempty, st.fns) && (st = nothing)
    aw = auxiliary(v, :weight)
    weight = isnothing(aw) ? nothing : aw.value
    # Or a wet weight given in the comment, e.g. 'based on Ww = 24.1 g'
    comment = haskey(v, :comment) ? string(v.comment) : ""
    m = match(r"\bWw\s*=\s*([\d.]+)\s*g\b", comment)
    isnothing(weight) && !isnothing(m) && (weight = parse(Float64, m[1]))
    interval = auxiliary(v, :time)
    # Hatching and moults that predict uses
    comps = get(COMPONENTS, s, Tuple{String,String}[])
    hatch = ("threshold", "E_Hh") in comps
    instars = ("moult", "1") in comps
    isnothing(st) && return (; species, hatch, weight, interval, echo=false, traced=false, food=nothing, t0=nothing,
        shape=nothing, local_ode=false, fns=String[], time_par=nothing, instars, moults=0, x=nothing, y=nothing)
    pars = st.inputs
    # A prediction that only echoes one fixed parameter carries no information
    echo = echoes_fixed_parameter(st, j)
    food = findfirst(p -> occursin(r"^f_", p), pars)
    # Any shape coefficient other than the default del_M, e.g. del_Mt, del_Y or del_SCL
    shape = findfirst(p -> occursin(r"^del_", p) && p != "del_M", pars)
    time_par = findfirst(p -> occursin(r"^t_", p) && !(p in ("t_0", "t_N")), pars)
    moults = maximum((parse(Int, m[1]) for m in (match(r"^s_(\d+)$", p) for p in pars) if !isnothing(m)); init=0)
    return (; species, hatch, weight, interval, echo, traced=true, food=isnothing(food) ? nothing : pars[food],
        t0="t_0" in pars ? t0_meaning(j) : nothing, shape=isnothing(shape) ? nothing : pars[shape],
        local_ode=!isempty(st.locals), fns=st.fns, time_par=isnothing(time_par) ? nothing : pars[time_par], instars, moults,
        x=parse_meaning(st.x), y=parse_meaning(st.y))
end

# ---------------------------------------------------------------------------
# Kinds

const Kind = OrderedDict{String,Any}
struct Unsupported
    tier::String # next: a general feature to add, last: local ODE or custom data, skip: no information
    reason::String
end
Base.string(u::Unsupported) = "$(u.tier): $(u.reason)"

# One observed variable, e.g. time since birth until puberty, or length at birth
variable(q; kw...) = Kind("quantity" => q, (string(k) => v for (k, v) in kw if !isnothing(v))...)
# A variable observed at a given value of another, e.g. O2 consumption at a wet weight
valued(x::Kind, value, units) = merge(x, Kind("value" => value, "units" => units))

# Variable of a column quantity
function column_variable(q, d, model)
    q == "Length" && return variable("length"; measure=(d.measure in (nothing, "length") ? nothing : d.measure))
    q == "WetWeight" && return variable("wet weight")
    q == "DryWeight" && return variable("dry weight")
    q == "Respiration" && return variable("O2 consumption")
    q == "CumulativeReproduction" && return variable("cumulative reproduction"; since="birth")
    q == "ReproductionRate" && return variable("reproduction rate")
    q == "Temperature" && return variable("temperature")
    q in ("Time", "TimeSince:Birth") && return variable("time"; since="birth")
    q == "Age" && return variable("time"; since="fertilization")
    if startswith(q, "TimeSince:")
        ev = q[11:end]
        ev in ("Settlement", "Hatch", "Puberty", "Weaning", "Pupation", "Emergence", "Metamorphosis") && return variable("time"; since=eventname(ev))
    end
    return nothing
end
const SIZES = ("Length", "WetWeight", "DryWeight")

# Durations of named developmental phases, as the events that start and end them.
# Larva and pupa are delimited by pupation only in models with a pupa.
function phase_period(l, model)
    occursin(r"duration|development|time|period", l) || return nothing
    pupa = model in ("hax", "hex")
    occursin(r"larva\w* to (adult|imago)", l) && pupa && return ("birth", "emergence")
    occursin(r"\begg\b|\bembryo", l) && return ("fertilization", "birth")
    occursin(r"\blarva", l) && pupa && return ("birth", "pupation")
    occursin(r"\bpupa", l) && pupa && return ("pupation", "emergence")
    return nothing
end
# A period between events in a temperature series, e.g. {'temperature', 'time since birth at puberty'}
const PERIOD_EVENTS = Set(["Birth", "Hatch", "Puberty", "Weaning", "Ultimate", "Pupation", "Emergence", "Metamorphosis"])
function temperature_period(label, model)
    # The dependent label is the second, later ones are e.g. sources
    parts = split(label, " / ")
    l = lowercase(length(parts) > 1 ? parts[2] : only(parts))
    phase = phase_period(l, model)
    isnothing(phase) || return variable("time"; since=phase[1], until=phase[2])
    event(s) = (e = firstmatch(EVENTS, s); e in PERIOD_EVENTS ? eventname(e) : nothing)
    m = match(r"since (\w+)", l)
    start = !isnothing(m) ? event(m.captures[1]) : occursin(r"\bage\b|life ?span", l) ? "fertilization" : nothing
    stop = occursin(r"life ?span|death", l) ? "death" : event(replace(l, r"since \w+" => ""))
    (isnothing(start) || isnothing(stop)) && return nothing
    return variable("time"; since=start, until=stop)
end

# Egg diameter from egg volume, with a shape coefficient (del_Y) or as a sphere (pi in the
# predicted variable's definition), but not both
function egg_length(c, name)
    def = predicted_definition(c.species, name)
    sphere = !isnothing(def) && occursin(r"\bpi\b", def)
    sphere && !isnothing(c.shape) && return Unsupported("next", "egg as a sphere with a shape coefficient")
    sphere && return Kind("variables" => [variable("length"; at="fertilization")],
        "conditions" => Kind("shape coefficient" => Kind("value" => cbrt(π / 6), "of" => "sphere")))
    isnothing(c.shape) && return Unsupported("next", "egg diameter without shape")
    return Kind("variables" => [variable("length"; at="fertilization")])
end

# Instar number in a label, e.g. "duration of instar 2" or "2nd larval instar"
function instar_number(label)
    m = match(r"instar (\d+)|(\d+)(?:st|nd|rd|th) (?:larval )?instar", lowercase(label))
    return isnothing(m) ? nothing : parse(Int, something(m[1], m[2]))
end
# Instar numbering differs between entries, but moult ratios s_k are always L_k^2/L_(k-1)^2:
# sizes and times at an instar are at moult k for the highest s_k used to predict them.
# Durations of instar N run from birth (N = 1) or moult N-1 to the end of the instar.
function instar_variable(q, d, c)
    c.instars || return Unsupported("next", "instar without moult ratios")
    if q == "Duration"
        n = instar_number(d.label)
        return isnothing(n) ? Unsupported("next", "instar duration without number") : variable("time"; stage="instar $n")
    end
    c.moults == 0 && return Unsupported("next", "instar data without moult ratio")
    at = moultname(c.moults)
    q == "Length" && return variable("length"; at)
    q == "WetWeight" && return variable("wet weight"; at)
    q == "DryWeight" && return variable("dry weight"; at)
    q == "TimeSince:Birth" && return variable("time"; since="birth", until=at)
    q == "TimeSince:Instar" && return variable("time"; since=moultname(c.moults - 1), until=at)
    return Unsupported("next", "instar $q")
end

# The interval after which the dependent variable was observed: auxiliary data, or in the label
function interval(d, c)
    isnothing(c.interval) || return Kind("auxiliary" => "time")
    m = match(r"after (\d+\.?\d*) ?(d|days?|wk|weeks?|mnth|months?|yr|years?)\b", lowercase(d.label))
    isnothing(m) && return nothing
    u = Dict("day" => "d", "days" => "d", "week" => "wk", "weeks" => "wk", "month" => "mnth", "months" => "mnth", "year" => "yr", "years" => "yr")
    return Kind("value" => parse(Float64, m[1]), "units" => get(u, m[2], m[2]))
end

function kind(d, c, model)
    haskey(EXCLUDED, (c.species, d.name)) && return Unsupported("skip", "excluded ($(EXCLUDED[(c.species, d.name)]))")
    c.traced || return Unsupported("last", "custom data (not predicted by name)")
    c.echo && return Unsupported("skip", "echoes a fixed parameter")
    # A local ODE that only implements a listed forcing is the standard model
    f = forcing(c.species, d.name)
    isnothing(f) && c.local_ode && return Unsupported("last", "local ODE")
    c.t0 == "delay at T_ref" && return Unsupported("next", "temperature corrected development delay")
    conditions = isnothing(f) ? Kind() : forcing_condition(f)
    # Times since an unmodelled event, at a time-since-birth parameter, e.g. t_0 or t_tW,
    # unless t_0 is the phase of a forcing
    c.t0 == "time offset" && !(!isnothing(f) && "t_0" in forcing_parameters(f)) &&
        (conditions["time offset"] = Kind("parameter" => "t_0"))
    # What the code predicts, or else what the labels say
    k = meaning_kind(d, c)
    if isnothing(k)
        any(q -> startswith(q, "Other") || endswith(q, "?"), d.quantities) && return Unsupported("last", "custom data ($(join(d.quantities, '-')))")
        if d.shape != "zero" && startswith(d.quantities[1], "TimeSince:") && isnothing(column_variable(d.quantities[1], d, model)) && !isnothing(c.time_par)
            conditions["time offset"] = Kind("parameter" => c.time_par)
            d = merge(d, (; quantities=["Time"; d.quantities[2:end]]))
        end
        k = _kind(d, c, model)
        k isa Unsupported && return k
    end
    # Data the labels don't give a sex, predicted with male parameters
    isnothing(d.sex) && !isnothing(c.y) && c.y.male && (d = merge(d, (; sex="male")))
    # Data set specific food level and shape coefficient parameters
    isnothing(c.food) || (conditions["food"] = Kind("parameter" => c.food))
    isnothing(c.shape) || (conditions["shape coefficient"] = Kind("parameter" => c.shape))
    isempty(conditions) || (k["conditions"] = merge(conditions, get(k, "conditions", Kind())))
    isnothing(d.sex) || (k["sex"] = d.sex)
    return k
end

variables(vs...) = (u = findfirst(v -> v isa Unsupported, vs); isnothing(u) ? Kind("variables" => collect(vs)) : vs[u])

# A variable from the meaning of code, with the length measure from the labels.
# Scaled times and lengths and unknown events have no observable meaning.
const MEANING_QUANTITIES = Set(["time", "length", "wet weight", "dry weight", "reproduction rate", "cumulative reproduction"])
function meaning_variable(m, d; since=m.since)
    (m.q in MEANING_QUANTITIES && !m.scaled) || return nothing
    any(==("unknown"), (since, m.until, m.at)) && return nothing
    m.q == "time" && isnothing(since) && return nothing
    measure = m.q == "length" && !(d.measure in (nothing, "length")) ? d.measure : nothing
    return variable(m.q; since, until=m.until, at=m.at, measure)
end

# The kind of a data set from what its prediction is: zero-variate data at or between events,
# or a variable along the independent variable
function meaning_kind(d, c)
    y = c.y
    (isnothing(y) || !isnothing(d.point)) && return nothing
    if !y.along
        d.shape == "zero" || return nothing
        v = meaning_variable(y, d)
        return isnothing(v) ? nothing : Kind("variables" => [v])
    end
    (d.shape == "uni" && !isnothing(c.x)) || return nothing
    vx = meaning_variable(c.x, d)
    # The start of the independent time, not of the dependent variable, except for cumulative reproduction
    vy = meaning_variable(y, d; since=y.q == "cumulative reproduction" ? y.since : nothing)
    (isnothing(vx) || isnothing(vy)) && return nothing
    # Counts per year, e.g. 365 * reprod_rate
    vy["quantity"] == "reproduction rate" && yearly_reproduction_rate(c.species, d.name) && (vy["per"] = "yr")
    return Kind("variables" => [vx, vy])
end

function _kind(d, c, model)
    ev = d.event
    ev == "EndOfAcceleration" && (ev = get(END_OF_ACCELERATION, model, "Metamorphosis"))
    # In ssj the end of the larval stage (leptocephalus) is the onset of metamorphosis
    ev == "EndOfNamedStage" && model == "ssj" && (ev = "Onset{Metamorphosis}")
    # First brood is predicted at puberty unless the reproduction buffer is modelled
    ev == "FirstBrood" && "get_tR" in c.fns && return Unsupported("next", "first brood from the reproduction buffer (get_tR)")
    ev == "FirstBrood" && (ev = "Puberty")
    # Without a hatching threshold E_Hh, hatching is birth
    c.hatch || (d = merge(d, (; quantities=replace(d.quantities, "TimeSince:Hatch" => "TimeSince:Birth"))); ev == "Hatch" && (ev = "Birth"))
    if d.shape == "zero"
        q = only(d.quantities)
        if q == "Respiration" && !isnothing(c.weight)
            return variables(variable("O2 consumption"; at=valued(variable("wet weight"), c.weight, "g")))
        end
        if q == "GonadoSomaticIndex"
            standard_gsi(c.species) || return Unsupported("last", "custom data (GonadoSomaticIndex)")
            return variables(variable("gonado-somatic index"; at="ultimate", accumulated=Kind("value" => 365, "units" => "d")))
        end
        q == "CumulativeReproduction" && return cumulative_reproduction(c.species, d.name)
        q == "LifeSpan" && return variables(variable("time"; since="fertilization", until="death"))
        q == "GestationTime" && return variables(variable("time"; since="fertilization", until="birth"))
        q == "ReproductionRate" && return variables(variable("reproduction rate"; at="ultimate"))
        if q == "Duration"
            p = phase_period(lowercase(d.label), model)
            isnothing(p) || return variables(variable("time"; since=p[1], until=p[2]))
        end
        isnothing(ev) && return Unsupported("next", "zero-variate $q without event")
        ev == "Fertilization" && q == "WetWeight" && return variables(variable("wet weight"; at="fertilization"))
        # Egg diameter: the egg volume with an egg shape coefficient, or as a sphere
        ev == "Fertilization" && q == "Length" && return egg_length(c, d.name)
        ev == "Instar" && return variables(instar_variable(q, d, c))
        ev in SUPPORTED_EVENTS || return Unsupported("next", "event $ev")
        e = eventname(ev)
        q == "Age" && return variables(variable("time"; since="fertilization", until=e))
        if startswith(q, "TimeSince:")
            since = q[11:end]
            since in SUPPORTED_EVENTS || return Unsupported("next", "time since $since")
            return variables(variable("time"; since=eventname(since), until=e))
        end
        q == "Length" && return variables(variable("length"; at=e, measure=(d.measure in (nothing, "length") ? nothing : d.measure)))
        q == "WetWeight" && return variables(variable("wet weight"; at=e))
        q == "DryWeight" && return variables(variable("dry weight"; at=e))
        return Unsupported("next", "zero-variate $q")
    end
    k = d.shape == "uni" ? univariate(d, c, model) : multivariate(d, c, model)
    k isa Unsupported && return k
    # A single observation at a value from the label: the dependent at the independent value
    if !isnothing(d.point)
        x, y = k["variables"]
        return variables(merge(y, Kind("at" => valued(x, d.point.value, d.point.units))))
    end
    return k
end

function univariate(d, c, model)
    x, y = d.quantities
    vx, vy = column_variable(x, d, model), column_variable(y, d, model)
    x == "Length" && y in ("WetWeight", "DryWeight", "ReproductionRate") && return variables(vx, vy)
    x == "WetWeight" && y == "DryWeight" && return variables(vx, vy)
    x in ("Length", "WetWeight") && y == "Respiration" && return variables(vx, vy)
    # Size after a growth interval, given initial size
    if x == y == "Length"
        i = interval(d, c)
        isnothing(i) && return Unsupported("next", "length after an unknown interval")
        return variables(vx, variable("length"; after=i, change=(occursin("change", lowercase(d.label)) ? true : nothing)))
    end
    # Counts per year, predicted as yearly reproduction rate
    x in ("Length", "WetWeight") && y == "CumulativeReproduction" && yearly_reproduction_rate(c.species, d.name) &&
        return variables(vx, variable("reproduction rate"; per="yr"))
    if x == "Temperature" && y == "Duration" && c.instars && !isnothing(instar_number(d.label))
        return variables(vx, variable("time"; stage="instar $(instar_number(d.label))"))
    end
    if x == "Temperature"
        p = temperature_period(d.label, model)
        return isnothing(p) ? Unsupported("next", "univariate $x-$y") : variables(vx, p)
    end
    isnothing(vx) && return Unsupported("next", "univariate $x-$y")
    vx["quantity"] == "time" && y in SIZES && return variables(vx, vy)
    vx["quantity"] == "time" && y == "Respiration" && return variables(vx, vy)
    get(vx, "since", nothing) == "birth" && y == "CumulativeReproduction" && return variables(vx, vy)
    return Unsupported("next", "univariate $x-$y")
end

# Columns are usually sexes, e.g. tL_fm, against one independent variable
function multivariate(d, c, model)
    x, ys = d.quantities[1], d.quantities[2:end]
    vx = column_variable(x, d, model)
    ok = !isnothing(vx) && ((vx["quantity"] == "time" && all(in(SIZES), ys)) || (x == "Length" && all(in(("WetWeight", "DryWeight")), ys)))
    ok || return Unsupported("next", "multivariate $(join(d.quantities, '-'))")
    vys = [column_variable(y, d, model) for y in ys]
    for (v, s) in zip(vys, d.sexes[2:end])
        isnothing(s) || (v["sex"] = s)
    end
    return variables(vx, vys...)
end

# Lifetime reproduction cum_reprod(aT_m, ...) or reproduction up to a fixed age cum_reprod(600, ...)
function cumulative_reproduction(s, name)
    def = predicted_definition(s, name)
    m = isnothing(def) ? nothing : match(r"cum_reprod\w*\(\s*([A-Za-z_0-9.]+)\s*,", def)
    isnothing(m) && return Unsupported("last", "custom data (CumulativeReproduction)")
    t = m[1]
    occursin(r"^[0-9.]+$", t) && return variables(variable("cumulative reproduction"; since="birth", until=valued(variable("time"; since="birth"), parse(Float64, t), "d")))
    occursin(r"_m$", t) && return variables(variable("cumulative reproduction"; since="birth", until="death"))
    return Unsupported("last", "custom data (CumulativeReproduction)")
end

# ---------------------------------------------------------------------------
# Output: the data set with its kind, columns annotated with their variables

ordered(x::JSON3.Object) = OrderedDict{String,Any}(string(k) => ordered(v) for (k, v) in pairs(x))
ordered(x::JSON3.Array) = Any[ordered(v) for v in x]
ordered(x) = x

function annotate(v, k::Kind)
    raw = ordered(v)
    out = OrderedDict{String,Any}("label" => raw["label"])
    if haskey(raw, "value")
        merge!(out, only(k["variables"]))
        for f in ("units", "value", "weight")
            out[f] = raw[f]
        end
    else
        # One-row tables are exported as numbers
        asvector(x) = x isa AbstractVector ? x : Any[x]
        out["columns"] = map(raw["columns"], k["variables"]) do col, var
            c = merge(OrderedDict{String,Any}("label" => col["label"]), var,
                OrderedDict(f => (f in ("values", "weight") ? asvector(col[f]) : col[f]) for f in ("units", "values", "weight", "treatment") if haskey(col, f)))
            # An interval per observation, from the auxiliary times
            if get(c, "after", nothing) == Kind("auxiliary" => "time")
                t = raw["auxiliary"]["time"]
                c["after"] = Kind("values" => asvector(t["value"]), "units" => t["units"])
            end
            c
        end
    end
    # The sex of a data set with columns is the sex of each observed column
    if haskey(k, "sex")
        haskey(out, "columns") ? foreach(c -> get!(c, "sex", k["sex"]), out["columns"][2:end]) : (out["sex"] = k["sex"])
    end
    conditions = haskey(k, "conditions") ? copy(k["conditions"]) : Kind()
    temperature!(conditions, out, raw)
    isempty(conditions) || (out["conditions"] = conditions)
    for f in ("bibkey", "comment")
        haskey(raw, f) && (out[f] = raw[f])
    end
    return out
end

# Temperature from the auxiliary data of AmP: one value, a table of times and temperatures,
# a temperature per observed column, or a temperature per data point at the data times.
# A series named in forcing.toml is the auxiliary table.
function temperature!(conditions, out, raw)
    aux = get(raw, "auxiliary", nothing)
    t = isnothing(aux) ? nothing : get(aux, "temp", nothing)
    tc = get(conditions, "temperature", nothing)
    !isnothing(tc) && !haskey(tc, "series") && return conditions
    isnothing(t) && (delete!(conditions, "temperature"); return conditions)
    val = t["value"]
    units = t["units"]
    tunits = units isa AbstractVector ? last(units) : units
    cols = get(out, "columns", nothing)
    since = isnothing(cols) ? nothing : get(cols[1], "since", nothing)
    timecol(values, u) = (c = Kind("quantity" => "time"); isnothing(since) || (c["since"] = since); c["units"] = u; c["values"] = values; c)
    series(times, u, temps) = Kind("series" => Kind("columns" => [timecol(times, u),
        Kind("quantity" => "temperature", "units" => tunits, "values" => temps)]))
    if val isa Number
        conditions["temperature"] = Kind("value" => val, "units" => tunits)
    elseif all(x -> x isa AbstractVector && length(x) == 2, val)
        conditions["temperature"] = series(first.(val), units isa AbstractVector ? first(units) : cols[1]["units"], last.(val))
    elseif !isnothing(cols) && length(val) == length(cols) - 1
        delete!(conditions, "temperature")
        for (c, x) in zip(cols[2:end], val)
            c["conditions"] = Kind("temperature" => Kind("value" => x, "units" => tunits))
        end
    elseif !isnothing(cols) && get(cols[1], "quantity", "") == "time" && length(val) == length(cols[1]["values"])
        conditions["temperature"] = series(cols[1]["values"], cols[1]["units"], val)
    else
        error("temperature of $(length(val)) values for $(isnothing(cols) ? 1 : length(cols)) columns")
    end
    return conditions
end

mkpath(out_json_dir)
rows = []
for f in sort(readdir(json_dir; join=true))
    endswith(f, ".json") || continue
    j = JSON3.read(read(f, String))
    s = string(j.species)
    model = string(j.model)
    data = OrderedDict{String,Any}()
    for (key, v) in pairs(j.data)
        name = string(key)
        v = fix_units(s, name, v)
        d = describe(name, v, s)
        c = context(s, name, v, j)
        k = kind(d, c, model)
        push!(rows, (; s, model, d, c, k))
        k isa Kind && (data[name] = annotate(v, k))
    end
    isempty(data) && continue
    # t_0 as a delay before development starts, not temperature corrected
    delay = t0_meaning(j) == "delay" && haskey(j.parameters, :t_0)
    section = model_section(model, get(COMPONENTS, s, Tuple{String,String}[]), delay)
    isnothing(section) && continue
    entry = OrderedDict{String,Any}("species" => s, "model" => section)
    entry["parameters"] = OrderedDict(k => fix_parameter_units(s, k, p) for (k, p) in ordered(j.parameters))
    # Pseudodata without excluded ones, listed as psd.<name>
    haskey(j, :pseudodata) && (entry["pseudodata"] = filter(((k, _),) -> !haskey(EXCLUDED, (s, "psd." * k)), ordered(j.pseudodata)))
    entry["data"] = data
    entry["metaData"] = ordered(j.metaData)
    write_json(joinpath(out_json_dir, "$s.json"), entry)
end

target(k::Kind) = JSON3.write(k)
target(k::Unsupported) = string(k)
open(out, "w") do io
    println(io, "species\tmodel\tname\tshape\tquantities\tevent\tsex\tmeasure\tfood\tkind")
    for r in rows
        println(io, join([r.s, r.model, r.d.name, r.d.shape, join(r.d.quantities, ','), something(r.d.event, ""),
            something(r.d.sex, ""), something(r.d.measure, ""), something(r.c.food, ""), target(r.k)], '\t'))
    end
end

# Summary: supported data sets, fully supported entries, ranked unsupported reasons
supported(r) = r.k isa Kind || r.k.tier == "skip"
ns = length(unique(r.s for r in rows))
full = count(s -> all(supported, filter(r -> r.s == s, rows)), unique(r.s for r in rows))
println("data sets: ", length(rows), ", supported now: ", count(supported, rows),
    " (", round(100count(supported, rows) / length(rows); digits=1), "%)")
println("entries: ", ns, ", fully supported now: ", full, " (", round(100full / ns; digits=1), "%)")
reasons = Dict{String,Int}()
for r in rows
    supported(r) && continue
    reasons[string(r.k)] = get(reasons, string(r.k), 0) + 1
end
println("\nunsupported reasons:")
for (k, n) in sort(collect(reasons); by=last, rev=true)[1:min(30, end)]
    println(lpad(n, 5), "  ", k)
end
