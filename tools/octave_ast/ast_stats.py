#!/usr/bin/env python3
"""Summarise /home/raf/dev/AmP_entries/ast/*.json: parse failures, unknown and
folded nodes, node type counts."""
import collections
import glob
import json
import sys

ast_dir = sys.argv[1] if len(sys.argv) > 1 else "/home/raf/dev/AmP_entries/ast"
types = collections.Counter()
unknown = collections.Counter()
folded = collections.Counter()
errors = []
kinds = collections.Counter()
bad_json = []
n = 0


def walk(x, where):
    if isinstance(x, dict):
        t = x.get("type")
        if t is not None:
            types[t] += 1
            if t == "unknown":
                unknown[x.get("class", "?")] += 1
        if x.get("kind") == "folded":
            folded[where] += 1
        for v in x.values():
            walk(v, where)
    elif isinstance(x, list):
        for v in x:
            walk(v, where)


for f in sorted(glob.glob(ast_dir + "/*.json")):
    n += 1
    try:
        d = json.load(open(f, encoding="utf-8"))
    except Exception as e:  # noqa: BLE001
        bad_json.append((f, str(e)))
        continue
    for k, v in d["files"].items():
        if "error" in v:
            errors.append((d["species"], k, v["error"]))
        else:
            kinds[(k, v.get("kind"))] += 1
            walk(v, d["species"] + ":" + k)

print("species files:", n)
print("invalid json:", len(bad_json))
for b in bad_json[:20]:
    print("  ", b)
print("file kinds:", dict(kinds))
print("parse failures:", len(errors))
for e in errors:
    print("  ", e)
print("unknown node classes:", dict(unknown))
print("folded constants:", sum(folded.values()), list(folded)[:10])
print("node types:")
for t, c in types.most_common():
    print(f"  {t:20s} {c}")
