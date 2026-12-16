# Checks a sliced PrusaSlicer 3.0 project: every colour change gets at least the purge
# its colour pair needs, and (with --compare) how much purge two G-codes do before the
# first wall of each change.
"""
    python -I tools/purge_check.py project.3mf              # slice it and check every change
    python -I tools/purge_check.py project.3mf --gcode G    # check an already sliced G-code
    python -I tools/purge_check.py --compare base.gcode candidate.gcode

The per-pair check reads what the slicer purges for each change from the project's
settings, the way PrusaSlicer computes it (WipeTower::extract_wipe_volumes):

    purge(from, to) = max(custom matrix[from][to]  or  purge multiplier[to] x base,
                          minimal purge[to])

with the goal's stored values on top of the profile's. It compares that with the colour
model's need for the same pair (the plugin's own Lua, via tools/matrix.py, with no slot
ignored, so a slot wrongly listed as unused is caught). Exit code 1 if any change that
the print really makes is below its need.

--compare measures, per change, the purge done before the first wall: the purge lines
after "; CP TOOLCHANGE WIPE" plus the tower lines the new filament prints right after
"; CP TOOLCHANGE END" (the layer's own tower walls and infill, which PrusaSlicer counts
as purge: WipeTower::save_on_last_wipe and generate()), plus any infill printed before
the first wall when wipe into infill is on. Both G-codes must be the same print.
"""
import argparse
import json
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import matrix as mx  # noqa: E402

FILAMENT_AREA = 3.14159265 * 0.875 ** 2  # mm2, 1.75 mm filament
# Line types that show on the part: purge must be done before the first of these.
VISIBLE = ("Perimeter", "External perimeter", "Overhang perimeter", "Top solid infill",
           "Solid infill", "Internal solid infill", "Bridge infill", "Gap fill", "Ironing")
E_RE = re.compile(r" E(-?[\d.]+)")


def changes(text):
    """Every tool change in a plain-text G-code: from/to slot (1-based), z, the purge-line
    volume (mm3, from the WIPE marker) and the volume printed after END before the first
    visible line (tower lines and purge infill)."""
    lines = text.split("\n")
    out, cur, z, i = [], None, 0.0, 0
    while i < len(lines):
        line = lines[i]
        if line.startswith(";Z:"):
            z = float(line[3:])
        if not line.startswith("; CP TOOLCHANGE START"):
            m = re.match(r"T(\d+)\s*(;|$)", line)
            if m:
                cur = int(m.group(1)) + 1
            i += 1
            continue
        c = {"from": cur, "to": None, "z": z, "wipe_mm3": 0.0, "after_mm3": 0.0}
        wipe = False
        i += 1
        while i < len(lines) and not lines[i].startswith("; CP TOOLCHANGE END"):
            line = lines[i]
            m = re.match(r"T(\d+)\s*(;|$)", line)
            if m:
                c["to"] = cur = int(m.group(1)) + 1
            elif line.startswith("; CP TOOLCHANGE WIPE"):
                wipe = True
            elif wipe and line.startswith("G1"):
                m = E_RE.search(line)
                if m and float(m.group(1)) > 0:
                    c["wipe_mm3"] += float(m.group(1)) * FILAMENT_AREA
            i += 1
        kind = None
        i += 1
        while i < len(lines) and not lines[i].startswith("; CP TOOLCHANGE START"):
            line = lines[i]
            m = re.match(r";TYPE:(.*)", line)
            if m:
                kind = m.group(1).strip()
                if kind in VISIBLE:
                    break
            elif line.startswith(";Z:"):
                z = float(line[3:])
            elif kind in ("Wipe tower", "Internal infill") and line.startswith("G1"):
                m = E_RE.search(line)
                if m and float(m.group(1)) > 0:
                    c["after_mm3"] += float(m.group(1)) * FILAMENT_AREA
            i += 1
        if c["to"] is not None and c["from"] is not None and c["from"] != c["to"]:
            out.append(c)
    return out


def compare(base_text, cand_text, tolerance=3.0):
    """Changes where the candidate purges less before the first wall than the base."""
    a, b = changes(base_text), changes(cand_text)
    if len(a) != len(b) or any((x["from"], x["to"]) != (y["from"], y["to"]) for x, y in zip(a, b)):
        raise ValueError(f"not the same print: {len(a)} vs {len(b)} changes")
    short = []
    for x, y in zip(a, b):
        before, after = x["wipe_mm3"] + x["after_mm3"], y["wipe_mm3"] + y["after_mm3"]
        if after < before - tolerance:
            short.append({"from": x["from"], "to": x["to"], "z": x["z"], "base": before, "candidate": after})
    return a, b, short


def percent(v):
    v = mx.plain(v)
    if isinstance(v, str):
        v = v.strip().rstrip("%")
    return float(v)


def settings(project_json, container_index=0):
    """flat config, goal params and the per-pair purge the slicer will use (dict)."""
    container = project_json["config_containers"][container_index]
    configuration = container["configuration"]
    flat = mx.flat_config(configuration, container)
    layer, params = mx.goal_params(configuration)
    n = len(flat.get("extruder_colour") or flat.get("filament_type") or [])
    floor = [float(x) for x in (flat.get(mx.MIN_PURGE) or [0] * n)]
    mult = [percent(x) for x in (flat.get("filament_purge_multiplier") or [100] * n)]
    if layer:
        so = layer.get("slot_overrides") or {}
        for key, target, conv in ((mx.MIN_PURGE, floor, float), ("filament_purge_multiplier", mult, percent)):
            for i, v in enumerate(so.get(key) or []):
                if v is not None and i < n:
                    target[i] = conv(v)
    base = float(flat.get("multimaterial_purging") or 80)
    custom = bool(flat.get("wiping_volumes_use_custom_matrix"))
    matrix = [float(x) for x in (flat.get("wiping_volumes_matrix") or [])]
    purge = {}
    for f in range(1, n + 1):
        for t in range(1, n + 1):
            if f == t:
                continue
            v = matrix[(f - 1) * n + (t - 1)] if custom and len(matrix) == n * n else mult[t - 1] / 100 * base
            purge[(f, t)] = max(v, floor[t - 1])
    return flat, params, n, purge


def need(goal, flat, params, n):
    """The colour model's need per pair, every slot counted (Unused slots ignored)."""
    p = dict(params, skip=0)
    m, size = goal.matrix(dict(flat, wiping_volumes_use_custom_matrix=False), p)
    return {(f, t): m[(f - 1) * size + (t - 1)] for f in range(1, size + 1) for t in range(1, size + 1) if f != t}


def check_project(project, gcode=None, slicer=None, measured=None):
    project = Path(project).expanduser().resolve()
    with zipfile.ZipFile(project) as z:
        pj = json.loads(z.read(mx.PROJECT_JSON))
    flat, params, n, purge = settings(pj)
    goal = mx.Goal(measured)
    needs = need(goal, flat, params, n)
    if gcode:
        text = Path(gcode).read_text(errors="replace")
    else:
        slicer = mx.find_slicer(slicer)
        if not slicer:
            sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH or set $PRUSASLICER, or --gcode")
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            copy = work / "check.3mf"

            def text_gcode(p):
                for c in p["config_containers"]:
                    c["configuration"].setdefault("printer_settings", {})["binary_gcode"] = False

            mx.rewrite(project, copy, text_gcode)
            out = work / "check.gcode"
            r = subprocess.run([str(slicer), "--export-gcode", "-o", str(out), str(copy)], capture_output=True, text=True)
            if r.returncode != 0 or not out.exists():
                sys.exit(f"slicing failed:\n{r.stdout[-1500:]}\n{r.stderr[-1500:]}")
            text = out.read_text(errors="replace")
    chs = changes(text)
    used = sorted({c["to"] for c in chs} | {c["from"] for c in chs})
    counts = {}
    for c in chs:
        counts[(c["from"], c["to"])] = counts.get((c["from"], c["to"]), 0) + 1
    rows, short = [], []
    for pair, k in sorted(counts.items()):
        have, want = purge.get(pair, 0.0), needs.get(pair, 0.0)
        rows.append((pair, k, have, want))
        if have + 0.5 < want:
            short.append((pair, k, have, want))
    return {"changes": len(chs), "used": used, "loaded": n, "rows": rows, "short": short}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("project", nargs="?", help="PrusaSlicer 3.0 project (.3mf)")
    ap.add_argument("--gcode", help="check this plain-text G-code of the project instead of slicing it")
    ap.add_argument("--slicer", help="PrusaSlicer 3.0 executable")
    ap.add_argument("--measured", metavar="JSON", help="purge test measurements the goal calibrates with")
    ap.add_argument("--compare", nargs=2, metavar=("BASE", "CANDIDATE"),
                    help="two G-codes of the same print: purge before the first wall, per change")
    a = ap.parse_args()
    if a.compare:
        base, cand = (Path(p).read_text(errors="replace") for p in a.compare)
        x, y, short = compare(base, cand)
        tot = lambda cs: sum(c["wipe_mm3"] + c["after_mm3"] for c in cs)  # noqa: E731
        print(f"{len(x)} changes; purge before the first wall: base {tot(x):.0f} mm3, candidate {tot(y):.0f} mm3")
        print(f"changes where the candidate purges less: {len(short)}")
        for s in short[:20]:
            print(f"  z {s['z']:g}  slot {s['from']} -> {s['to']}: {s['base']:.0f} -> {s['candidate']:.0f} mm3")
        sys.exit(1 if short else 0)
    if not a.project:
        ap.error("give a project, or --compare BASE CANDIDATE")
    res = check_project(a.project, a.gcode, a.slicer, a.measured)
    unused = [i for i in range(1, res["loaded"] + 1) if i not in res["used"]]
    print(f"{res['changes']} changes; slots used {res['used']}"
          + (f"; loaded but unused {unused} (their pairs never occur)" if unused else ""))
    for (f, t), k, have, want in res["rows"]:
        flag = "  SHORT" if have + 0.5 < want else ""
        print(f"  {f} -> {t}  x{k:<4} purge {have:5.0f} mm3, needs {want:5.0f}{flag}")
    print(f"changes below their pair's need: {sum(k for _, k, _, _ in res['short'])}")
    sys.exit(1 if res["short"] else 0)


if __name__ == "__main__":
    main()
