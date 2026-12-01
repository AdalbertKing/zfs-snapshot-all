#!/usr/bin/env python3
"""snaplist-stub.py --spec S --out O: the snapshot list (wt-lib.sh snap_pick, normally tui/tree.py)
answered by the suite's whiptail stub, as the --menu it was before U121: the same title, p0..pN tags and
--default-item, so a suite's answer sequence drives it. Entries: "<CREATION>  @<name>  <USED> <REFER>".
tree.py itself is tested by its own cases (--keys)."""
import json
import os
import subprocess
import sys

a = dict(zip(sys.argv[1::2], sys.argv[2::2]))
s = json.load(open(a["--spec"], encoding="utf-8"))
names = [d["name"] for d in s["datasets"]]
menu = []
for i, d in enumerate(s["datasets"]):
    c = d["cells"]
    menu += ["p%d" % i, "%s  %s  %s %s" % (c[2], d["name"], c[0], c[1])]
cmd = [os.environ["WHIPTAIL"], "--title", s["title"]]
if s.get("roots"):
    cmd += ["--default-item", "p%d" % names.index(s["roots"][0])]
cmd += ["--menu", s.get("legend") or "", "20", "100", "10"] + menu
p = subprocess.run(["bash"] + cmd, stderr=subprocess.PIPE)
tag = p.stderr.decode("utf-8", "replace").strip()
back = p.returncode != 0 or not tag[1:].isdigit() or int(tag[1:]) >= len(names)
json.dump({"action": "back", "roots": []} if back else {"action": "next", "roots": [names[int(tag[1:])]]},
          open(a["--out"], "w", encoding="utf-8"))
sys.exit(1 if back else 0)
