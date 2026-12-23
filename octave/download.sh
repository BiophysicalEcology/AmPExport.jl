#!/bin/bash
# Download all AmP entry zips, 4 at a time, skipping existing ones
B=https://www.bio.vu.nl/thb/deb/deblab/add_my_pet/entries_zip
cd /home/raf/dev/AmP_entries/amp_zips
grep -v -x -F -f <(ls) ../amp_zips.txt | xargs -P 4 -I{} sh -c "curl -s -f -o '{}.part' '$B/{}' && mv '{}.part' '{}' || echo 'FAILED {}'"
echo DONE $(ls *.zip | wc -l)
