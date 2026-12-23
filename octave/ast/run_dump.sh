#!/bin/sh
# Dump ASTs of AmP entries to /home/raf/dev/AmP_entries/octave_ast/<Species>.json
#
#   run_dump.sh                 all entries
#   run_dump.sh Sp1 Sp2 ...     given species
#
# Runs one octave process with libnofold.so preloaded (see nofold.cc).
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
ENTRIES=/home/raf/dev/AmP_entries/amp_entries
OUT=/home/raf/dev/AmP_entries/octave_ast
mkdir -p "$OUT"
LIST="$OUT/.species_list.txt"
if [ $# -gt 0 ]; then
  printf '%s\n' "$@" > "$LIST"
else
  ls "$ENTRIES" > "$LIST"
fi
LD_PRELOAD="$DIR/libnofold.so" octave --no-gui --norc -q \
  --eval "addpath('$DIR'); nfail = dump_ast('$LIST', '$ENTRIES', '$OUT'); printf('failures: %d\n', nfail);"
