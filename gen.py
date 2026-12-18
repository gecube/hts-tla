#!/usr/bin/env python3
"""cases.txt and cases.d/*.txt -> mc/NAME.tla + mc/NAME.cfg (TLC's cfg cannot hold tuples, so each case is a small module).

A line: NAME MODULE PROPS | CONST=VALUE ... ; PROPS is a comma list of invariants, and "T" adds the
Terminates property. Values are TLA+ expressions as written."""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parent
mc = root / "mc"
mc.mkdir(exist_ok=True)
names = []
sources = [root / "cases.txt"] + sorted((root / "cases.d").glob("*.txt"))
lines = [l for f in sources for l in f.read_text().splitlines()]
def write(path, text):   # only when changed, and atomically: several TLC runs may read mc/ meanwhile
    if path.exists() and path.read_text() == text:
        return
    tmp = path.with_suffix(path.suffix + ".tmp"); tmp.write_text(text); tmp.replace(path)
for line in lines:
    line = line.split("#", 1)[0].strip()
    if not line:
        continue
    head, consts = line.split("|", 1)
    name, module, props = head.split()
    pairs = [c.strip().split("=", 1) for c in consts.split(";") if c.strip()]
    defs = "\n".join(f"mc_{k.strip()} == {v.strip()}" for k, v in pairs)
    write(mc / f"{name}.tla", f"---- MODULE {name} ----\nEXTENDS {module}\n{defs}\n====\n")
    inv = [p for p in props.split(",") if p != "T"]
    cfg = "\n".join(f"CONSTANT {k.strip()} <- mc_{k.strip()}" for k, _ in pairs)
    cfg += "\nSPECIFICATION Spec\n" + "".join(f"INVARIANT {i}\n" for i in inv)
    if "T" in props.split(","):
        cfg += "PROPERTY Terminates\n"
    write(mc / f"{name}.cfg", cfg)
    names.append(name)
print("\n".join(names))
