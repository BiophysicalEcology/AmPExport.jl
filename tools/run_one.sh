#!/bin/bash
# Run one entry through Octave: run_one.sh entry_dir species out_file
octave-cli --no-gui --eval "warning('off','all'); addpath(genpath('/home/raf/dev/DEBtool_M/lib')); addpath('/home/raf/dev/DEBtool_M/animal'); addpath('/home/raf/dev/AmP_entries/tools/octave_compat'); addpath('/home/raf/dev/AmP_entries/tools'); export_entry('$1', '$2', '$3')" 2>&1 | grep -v "^warning"
# Indent, with arrays of scalars on one line
[ -e "$3" ] && julia --project=/home/raf/.julia/dev/DEBtool_J/.scratch/env /home/raf/dev/AmP_entries/tools/format_json.jl "$3"
