# Jam guard: checks that every MMU colour change in a G-code forms a tip first.
"""
The printer forms no tip of its own when it changes filament: it expects the slicer's
wipe-tower tool change (temperature drop, ramming, retract into the cooling zone,
cooling moves) to have shaped the tip before the T command. A T without that block
leaves a tip formed at full temperature, which strings, blobs and jams the MMU.

For every colour change after the start G-code this checks:
  - the T sits inside PrusaSlicer's wipe-tower tool change (CP TOOLCHANGE block);
  - the tip was rammed before the retract;
  - the filament was pulled back into the cooling zone (at least 40 mm) before the T;
  - at least one cooling move ran;
  - the nozzle target never dropped below the extrusion limit while forming it (170 C,
    or what the start G-code sets with M302 S: Prusa's Core One start G-code sets 155).

    python -I tools/check_gcode.py print.gcode       # a plain-text G-code
    python -I tools/check_gcode.py project.3mf       # slice the project first (needs PrusaSlicer 3.0)

Binary G-code (.bgcode) can't be read: export plain G-code, or pass the project.
Exit code 0 when every change passes.
"""
import argparse
import math
import re
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

MIN_TEMP = 170          # EXTRUDE_MINTEMP, Prusa-Firmware-Buddy include/marlin/Configuration_COREONE.h
                        # (M302 Snnn changes it: lib/Marlin/Marlin/src/gcode/config/M302.cpp)
MIN_PARK = 40.0         # mm pulled back before the T (Core One MMU3 parks at 84)
MIN_RAM = 5.0           # mm of filament rammed before the retract (Core One PLA: about 21)
BIG_RETRACT = 5.0       # a retract at least this long starts the cooling-zone pull
PARAM_RE = re.compile(r"([XYZEFS])(-?[\d.]+)")
T_RE = re.compile(r"^T(\d+)\b")
TEMP_RE = re.compile(r"^M10[49]\b.*?\bS(\d+)")
LIMIT_RE = re.compile(r"^M302\b.*?\bS(\d+)")


def params(line):
    return {k: float(v) for k, v in PARAM_RE.findall(line.split(";")[0][2:])}


def changes(lines):
    """One record per T after the start G-code, with how its tip was formed."""
    out, layer, target, rel, limit = [], 0, None, True, MIN_TEMP
    block = None        # the open CP TOOLCHANGE block
    prev_tool = None
    for n, raw in enumerate(lines, 1):
        line = raw.strip()
        if line.startswith(";LAYER_CHANGE"):
            layer += 1
        elif line.startswith("; CP TOOLCHANGE START"):
            block = {"start": n, "ram": 0.0, "park": 0.0, "cooling": 0, "min_temp": target,
                     "retracting": False, "done": False, "pushes": [], "deepest": None}
        elif line.startswith("; CP TOOLCHANGE END"):
            block = None
        elif line.startswith("M82"):
            rel = False
        elif line.startswith("M83"):
            rel = True
        elif LIMIT_RE.match(line.split(";")[0]):
            limit = int(LIMIT_RE.match(line.split(";")[0]).group(1))
        elif TEMP_RE.match(line):
            target = int(TEMP_RE.match(line).group(1))
            if block and not block["done"]:
                block["min_temp"] = target if block["min_temp"] is None else min(block["min_temp"], target)
        elif T_RE.match(line):
            tool = int(T_RE.match(line).group(1)) + 1
            if layer > 0:
                rec = {"line": n, "layer": layer, "from": prev_tool, "to": tool, "relative": rel, "limit": limit}
                if block and not block["done"]:
                    rec.update(in_tower=True, ram=block["ram"], park=-block["park"], cooling=block["cooling"],
                               min_temp=block["min_temp"], pushes=block["pushes"], deepest=block["deepest"])
                    block["done"] = True
                else:
                    rec.update(in_tower=False, ram=0.0, park=0.0, cooling=0, min_temp=target, pushes=[], deepest=None)
                out.append(rec)
            prev_tool = tool
        elif block and not block["done"] and line.startswith("G1"):
            p = params(line)
            e = p.get("E")
            if e is None:
                continue
            moving = "X" in p or "Y" in p
            if not block["retracting"]:
                if e <= -BIG_RETRACT:
                    block["retracting"] = True
                    block["park"] += e
                elif e > 0 and moving:
                    block["ram"] += e
            else:
                block["park"] += e
                if e > 0:
                    block["pushes"].append(round(e, 4))
                    # how far the tip comes back toward the nozzle, from where the ramming left it (0)
                    block["deepest"] = block["park"] if block["deepest"] is None else max(block["deepest"], block["park"])
                if e >= BIG_RETRACT and moving:
                    block["cooling"] += 1
    return out


def check(lines):
    """[(name, ok, detail)] for a G-code, plus the per-change records."""
    recs = changes(lines)
    res = []

    def add(name, bad, fmt):
        res.append((name, not bad, "; ".join(fmt(r) for r in bad[:4]) if bad else f"{len(recs)} changes"))

    def where(r):
        return f"line {r['line']}, layer {r['layer']}, slot {r['from']}>{r['to']}"

    add("every colour change is a wipe-tower tool change (no bare T)",
        [r for r in recs if not r["in_tower"]], where)
    add(f"tip rammed before unloading (at least {MIN_RAM:.0f} mm)",
        [r for r in recs if r["ram"] < MIN_RAM], lambda r: f"{where(r)}: {r['ram']:.1f} mm")
    add(f"filament pulled back into the cooling zone before T (at least {MIN_PARK:.0f} mm)",
        [r for r in recs if r["park"] < MIN_PARK], lambda r: f"{where(r)}: {r['park']:.1f} mm")
    add("at least one cooling move", [r for r in recs if r["cooling"] < 1], where)
    add("nozzle target never below the extrusion limit while forming the tip",
        [r for r in recs if r["min_temp"] is not None and r["min_temp"] < r["limit"]],
        lambda r: f"{where(r)}: {r['min_temp']} C, limit {r['limit']} C")
    add("relative extrusion (M83) at every change", [r for r in recs if not r["relative"]], where)
    return res, recs


def read(path, slicer=None):
    path = Path(path)
    head = path.read_bytes()[:4]
    if head == b"GCDE":
        sys.exit(f"{path.name} is binary G-code; export plain G-code, or pass the .3mf project")
    if path.suffix.lower() == ".3mf":
        import matrix as mx
        import purge_test
        exe = mx.find_slicer(slicer)
        if not exe or not Path(exe).exists():
            sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH or set $PRUSASLICER")
        with tempfile.TemporaryDirectory() as d:
            return purge_test.slice_project(exe, path, Path(d))
    return path.read_text(errors="replace").split("\n")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("file", help="plain-text .gcode, or a .3mf project to slice")
    ap.add_argument("--slicer", help="PrusaSlicer 3.0 executable (for a .3mf)")
    ap.add_argument("-v", "--verbose", action="store_true", help="list every change")
    a = ap.parse_args()
    res, recs = check(read(a.file, a.slicer))
    if a.verbose:
        for r in recs:
            print(f"  line {r['line']:>7}  layer {r['layer']:>4}  {r['from']}>{r['to']}  "
                  f"{'tower' if r['in_tower'] else 'BARE '}  ram {r['ram']:5.1f} mm  park {r['park']:5.1f} mm  "
                  f"cooling {r['cooling']}  min {r['min_temp']} C (limit {r['limit']} C)")
    if not recs:
        print("no colour changes after the start G-code")
    for name, ok, detail in res:
        print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    sys.exit(0 if all(ok for _, ok, _ in res) else 1)


if __name__ == "__main__":
    main()
