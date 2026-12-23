#!/bin/bash
# Download remaining AmP entry zips one at a time, slowly; back off while the server is unreachable
B=https://www.bio.vu.nl/thb/deb/deblab/add_my_pet/entries_zip
cd /home/raf/dev/AmP_entries/amp_zips
for f in $(grep -v -x -F -f <(ls) ../amp_zips.txt); do
  until curl -s -f --max-time 120 -o "$f.part" "$B/$f"; do
    rc=$?
    rm -f "$f.part"
    [ $rc -eq 22 ] && { echo "FAILED $f"; continue 2; }
    echo "$(date +%T) unreachable ($rc), waiting 10 min"
    sleep 600
  done
  mv "$f.part" "$f"
  echo "$(date +%T) got $f ($(ls *.zip | wc -l))"
  sleep 4
done
echo DONE $(ls *.zip | wc -l)
