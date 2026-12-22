#!/bin/bash
# Run one entry through Octave: run_one.sh entry_dir species out_file
DIR="$(cd "$(dirname "$0")" && pwd)"
DEBTOOL=/home/raf/dev/DEBtool_M
octave-cli --no-gui --eval "warning('off','all'); addpath(genpath('$DEBTOOL/lib')); addpath('$DEBTOOL/animal'); addpath('$DIR/compat'); addpath('$DIR'); export_entry('$1', '$2', '$3')" 2>&1 | grep -v "^warning"
# Indent, with arrays of scalars on one line
[ -e "$3" ] && julia --project="$DIR/.." -e 'using AmPExport, JSON3; write_json(ARGS[1], JSON3.read(read(ARGS[1], String)))' "$3"
