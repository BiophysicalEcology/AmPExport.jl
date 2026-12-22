"""
    AmPExport

Export of add-my-pet entries to declarative JSON: structural analysis of their predict
files from Octave ASTs (typed trees, definitions, slices, calls and normal forms), the
model section of an entry, and JSON output. The scripts in `scripts/` use it.
"""
module AmPExport

include("ast.jl")
include("program.jl")
include("normal.jl")
include("model_section.jl")
include("format_json.jl")

export Tree, Program, load_predict, load_tree, load_trees, outputs, slice, calls, call_args, definition,
    Context, Normal, output_value, phash, scale, offset, local_hashes, compound_parameters,
    model_section, threshold_transition, read_components, write_json

end
