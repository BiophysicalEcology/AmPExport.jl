#!/bin/bash
# Unzip downloaded entries and export each through Octave to octave_mydata_pars_json/<species>.json, 8 at a time
R=/home/raf/dev/AmP_entries
DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p $R/amp_entries $R/octave_mydata_pars_json
cd $R/amp_zips
for z in *.zip; do
  s=${z%_*}
  [ -d "$R/amp_entries/$s" ] || unzip -q -o "$z" -d $R/amp_entries
done
cd $R/amp_entries
ls | while read s; do
  [ -e "$R/octave_mydata_pars_json/$s.json" ] || [ -e "$R/octave_mydata_pars_json/$s.json.err" ] || echo $s
done | xargs -P 8 -I{} sh -c "timeout 600 nice $DIR/run_one.sh '$R/amp_entries/{}' '{}' '$R/octave_mydata_pars_json/{}.json' > /dev/null 2>&1; [ -e '$R/octave_mydata_pars_json/{}.json' ] || [ -e '$R/octave_mydata_pars_json/{}.json.err' ] || echo 'timeout or crash' > '$R/octave_mydata_pars_json/{}.json.err'"
echo "exported $(ls $R/octave_mydata_pars_json/*.json 2>/dev/null | wc -l), errors $(ls $R/octave_mydata_pars_json/*.err 2>/dev/null | wc -l)"
