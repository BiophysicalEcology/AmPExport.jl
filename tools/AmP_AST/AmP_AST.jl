"""
    AmP_AST

Structural analysis of AmP predict files from their Octave ASTs:
typed trees, definitions, slices, calls and normal forms.
"""
module AmP_AST

include("ast.jl")
include("program.jl")
include("normal.jl")

export Tree, Program, load_predict, load_tree, load_trees, outputs, slice, calls, call_args, definition,
    Context, Normal, output_value, phash, scale, offset, local_hashes, compound_parameters

end
