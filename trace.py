#!/usr/bin/env python3
"""out/NAME.txt -> the counterexample as steps: the action, then only the variables it changed."""
import re, sys, pathlib
text = pathlib.Path(sys.argv[1]).read_text()
for line in text.splitlines():
    if line.startswith("Error:") and "behavior" not in line:
        print(line)
blocks = re.split(r"^State (\d+): ", text, flags=re.M)
prev = {}
for i in range(1, len(blocks), 2):
    n, body = blocks[i], blocks[i + 1]
    head, *rest = body.split("\n")
    act = re.sub(r" line \d+.*", "", head).strip("<> ")
    cur = {}
    for l in rest:
        m = re.match(r"^/\\ (\w+) = (.*)$", l)
        if m:
            cur[m[1]] = m[2]
        elif l.strip() == "" or l.startswith(("Error", "Finished", "The number", "Back to state", "Progress", "Checking", "Model", "Starting", "Running", "Parsing", "Semantic", "Implied", "Computing", "Computed", "Finished", "TLC", "Back")):
            if cur and l.startswith(("Back to state",)):
                pass
    diff = {k: v for k, v in cur.items() if prev.get(k) != v}
    print(f"{n:>3} {act}: " + ", ".join(f"{k}={v}" for k, v in sorted(diff.items())))
    prev = cur
m = re.search(r"^\d+: Back to state: (.*)$|^Back to state (\d+)", text, flags=re.M)
if m: print("    (loops back to state", m.group(1) or m.group(2), ")")
