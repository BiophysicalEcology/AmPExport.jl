#!/bin/bash
# Unzip downloaded entries and export each through Octave to json/<species>.json, 8 at a time
R=/home/raf/dev/AmP_entries
DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p $R/entries $R/json
cd $R/zip
for z in *.zip; do
  s=${z%_*}
  [ -d "$R/entries/$s" ] || unzip -q -o "$z" -d $R/entries
done
cd $R/entries
ls | while read s; do
  [ -e "$R/json/$s.json" ] || [ -e "$R/json/$s.json.err" ] || echo $s
done | xargs -P 8 -I{} sh -c "timeout 600 nice $DIR/run_one.sh '$R/entries/{}' '{}' '$R/json/{}.json' > /dev/null 2>&1; [ -e '$R/json/{}.json' ] || [ -e '$R/json/{}.json.err' ] || echo 'timeout or crash' > '$R/json/{}.json.err'"
echo "exported $(ls $R/json/*.json 2>/dev/null | wc -l), errors $(ls $R/json/*.err 2>/dev/null | wc -l)"
