# Purge test: a printable project that shows how much purge each colour change really
# needs on your printer, printed the normal way.
"""
One small square tube is printed in bands, one band per colour change, with the normal
wipe tower beside it. Nothing about the print is special: every colour change is
PrusaSlicer's own wipe-tower tool change (temperature drop, ramming, cooling moves, tip,
load), with your printer, filament and print settings. The only differences from a
normal print are the purge, which is set to the filament's minimum so the tower purges
almost nothing, and MMU Auto-Tune, which is switched off (its tip and wall settings
are kept).

So the old colour is still in the nozzle when the tube's band starts, and fades out as
the band grows. Purge is counted the way PrusaSlicer counts it, from the start of the
purge after the load: tower and tube, layer by layer. Raised stripes on both ends of
the tube mark every 100 mm3 (the first stripe is 100-200, the second 300-400, ...).
Where a band stops showing the old colour is the purge that change needs.

    python -I tools/purge_test.py TEMPLATE.3mf --slots 1234           # all changes among slots 1-4
    python -I tools/purge_test.py TEMPLATE.3mf --pairs 12,32,42       # only these changes
    python -I tools/purge_test.py TEMPLATE.3mf --slots 1234 -o out/purge_test.3mf -r out/purge_test.html

TEMPLATE is any PrusaSlicer 3.0 project for the printer, with the slot colours and
filaments you print with: its printer, filament and print settings are kept, its
objects are replaced. Needs lupa (the goal's colour model, for comparison) and
PrusaSlicer 3.0 (auto-detected, or --slicer PATH / $PRUSASLICER).
"""
import argparse
import html
import json
import math
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_gcode  # noqa: E402
import matrix as mx  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
PROJECT_JSON = "Metadata/PrusaSlicer3_project.json"

LAYER = 0.2          # layer height, first layer included
SIDE = 16.0          # tube outside (mm), square
BASE_LAYERS = 10     # first band, before any change: solid bottom, brim
STEP = 100           # mm3 per stripe
MIN_SCALE = 600      # every band is read up to at least this
TAIL = 200           # mm3 printed past the scale: what clean looks like
END_LAYERS = 3       # last band, after one more change: the tower stops at the last change,
                     # so this keeps the tower under every band that is read
STRIPE = 0.3         # how far a stripe stands out from the tube's end faces (mm)
WALLS = ("Perimeter", "External perimeter", "Overhang perimeter")
PURGE_KEYS = (mx.MIN_PURGE, "filament_purge_multiplier")
PARAM_RE = re.compile(r" ([XYZEF])(-?[\d.]+)")


# --- geometry ---------------------------------------------------------------------

def box(x0, y0, x1, y1, z0, z1):
    v = [(x0, y0, z0), (x1, y0, z0), (x1, y1, z0), (x0, y1, z0),
         (x0, y0, z1), (x1, y0, z1), (x1, y1, z1), (x0, y1, z1)]
    t = [(0, 2, 1), (0, 3, 2), (4, 5, 6), (4, 6, 7), (0, 1, 5), (0, 5, 4),
         (1, 2, 6), (1, 6, 5), (2, 3, 7), (2, 7, 6), (3, 0, 4), (3, 4, 7)]
    return v, t


def euler_order(pairs):
    """Order the changes so each one starts from the colour the previous one ended in."""
    out = {}
    for a, b in pairs:
        out.setdefault(a, []).append(b)
    for a in out:
        out[a].sort(reverse=True)
    deg_in = {}
    for _, b in pairs:
        deg_in[b] = deg_in.get(b, 0) + 1
    starts = sorted(out)
    start = next((a for a in starts if len(out[a]) > deg_in.get(a, 0)), starts[0])
    stack, path = [start], []
    while stack:
        v = stack[-1]
        if out.get(v):
            stack.append(out[v].pop())
        else:
            path.append(stack.pop())
    path.reverse()
    chain = list(zip(path, path[1:]))
    if sorted(chain) != sorted(pairs):
        sys.exit("these changes can't be chained (each colour must be left as often as it is entered, "
                 "give or take one); use --slots, or add the missing changes to --pairs")
    return chain


def scale_for(model_need):
    """Each band is read up to 600 mm3, or half again past the colour model if that is more."""
    return int(max(MIN_SCALE, math.ceil(model_need * 1.5 / STEP) * STEP))


def stripe(reading, scale):
    """True where the tube stands out: 100-200, 300-400, ... up to the scale."""
    return reading < scale and int(reading // STEP) % 2 == 1


# --- project ----------------------------------------------------------------------

def find_section(configuration, key):
    for s in mx.SECTIONS:
        if key in configuration.get(s, {}):
            return s
    return None


def write_project(template, dst, bands, rect, offset, matrix=None, name="purge test", filament=None):
    """bands: [(slot, first_layer, [stripe flag per layer])], layers numbered from 1.

    matrix: the purge matrix to print with (flattened, row = old slot); default all 0, so the
    tower purges only each filament's minimum.
    filament: {setting: {slot: value}} filament settings to change for some slots (e.g. tips)."""
    with zipfile.ZipFile(template) as zi:
        proj = json.loads(zi.read(PROJECT_JSON))
        rels, types = zi.read("_rels/.rels"), zi.read("[Content_Types].xml")
    x0, y0, x1, y1 = rect
    res, comps, vols, nid = [], [], [], 1
    for slot, first, flags in bands:
        for a, b, out in runs(flags):
            d = STRIPE if out else 0.0
            V, T = box(x0 - d, y0, x1 + d, y1, (first - 1 + a) * LAYER, (first - 1 + b) * LAYER)
            res.append(f'<object id="{nid}" type="model"><mesh><vertices>'
                       + "".join(f'<vertex x="{x + offset[0]:.4f}" y="{y + offset[1]:.4f}" z="{z:.4f}"/>'
                                 for x, y, z in V)
                       + "</vertices><triangles>"
                       + "".join(f'<triangle v1="{p}" v2="{q}" v3="{r}"/>' for p, q, r in T)
                       + "</triangles></mesh></object>")
            res.append(f'<object id="{nid + 1}" type="model"><components>'
                       f'<component objectid="{nid}"/></components></object>')
            comps.append(f'<component objectid="{nid + 1}"/>')
            vs = {"extruder": slot, "bottom_solid_layers": 3 if first == 1 else 0}
            vols.append({"id": nid + 1, "type": "ModelPart", "volume_settings": vs})
            nid += 2
    res.append(f'<object id="{nid}" name="{html.escape(name)}" type="model"><components>{"".join(comps)}</components></object>')
    model = ('<?xml version="1.0" encoding="UTF-8"?>\n<model unit="millimeter" xml:lang="en-US" '
             'xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" '
             'xmlns:slic3rpe="http://schemas.slic3r.org/3mf/2017/06">'
             '<metadata name="Application">PrusaSlicer-3.0.0-alpha15</metadata><resources>'
             + "".join(res) + f'</resources><build><item objectid="{nid}" '
             'transform="1 0 0 0 1 0 0 0 1 0 0 0"/></build></model>')
    proj["objects"] = [{"id": nid, "volumes": vols, "object_settings": {
        "extruder": bands[0][0], "wipe_into_objects": False, "perimeters": 2,
        "fill_density": {"is_percent": True, "value": 0}, "top_solid_layers": 0, "bottom_solid_layers": 0,
        "brim_type": "outer_only", "brim_width": 3.0}}]
    for c in proj["config_containers"]:
        conf = c["configuration"]
        # MMU Auto-Tune off, but everything it sets except the purge kept as plain settings.
        layer = conf.get("macro_overrides", {}).get(mx.GOAL_KEY) or {}
        for key, value in (layer.get("overrides") or {}).items():
            conf.setdefault(find_section(conf, key) or "print_settings", {})[key] = value
        for key, value in (layer.get("slot_overrides") or {}).items():
            if key not in PURGE_KEYS:
                conf.setdefault(find_section(conf, key) or "filament_settings", {})[key] = value
        conf["macro_overrides"] = {}
        ps = conf.setdefault("print_settings", {})
        ps.update({"wipe_tower": True, "complete_objects": False, "wipe_tower_no_sparse_layers": False,
                   "layer_height": LAYER, "first_layer_height": {"is_percent": False, "value": LAYER}})
        pj = conf.setdefault("project_settings", {})
        n = len(pj.get("extruder_colour") or []) or 5
        pj["wiping_volumes_matrix"] = [float(v) for v in matrix] if matrix else [0.0] * (n * n)
        pj["wiping_volumes_use_custom_matrix"] = True
        fs = conf.setdefault("filament_settings", {})
        if "filament_purge_multiplier" in fs:
            fs["filament_purge_multiplier"] = [{"is_percent": True, "value": 100.0}] * n
        for key, per_slot in (filament or {}).items():
            values = list(fs[key])
            for slot, value in per_slot.items():
                values[slot - 1] = value
            fs[key] = values
        for bed in c.get("beds", []):
            bed.pop("wipe_tower", None)   # tower at PrusaSlicer's default place
    tmp = Path(str(dst) + ".tmp")
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as zo:
        zo.writestr("_rels/.rels", rels)
        zo.writestr("[Content_Types].xml", types)
        zo.writestr("3D/3dmodel.model", model)
        zo.writestr(PROJECT_JSON, json.dumps(proj))
    tmp.replace(dst)


def slice_project(slicer, project, workdir):
    text = workdir / "text.3mf"

    def no_binary(p):
        for c in p["config_containers"]:
            c["configuration"].setdefault("printer_settings", {})["binary_gcode"] = False

    mx.rewrite(project, text, no_binary)
    gcode = workdir / "test.gcode"
    gcode.unlink(missing_ok=True)
    r = subprocess.run([str(slicer), "--export-gcode", "-o", str(gcode), str(text)], capture_output=True, text=True)
    if r.returncode != 0 or not gcode.exists():
        sys.exit(f"slicing failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    return gcode.read_text(errors="replace").split("\n")


# --- reading the G-code -----------------------------------------------------------

def read_gcode(lines, areas):
    """Every move in order, plus tool changes and purge starts.

    moves: (layer, type, tool, mm3, x0, y0, x1, y1). mm3 is net filament (retracts negative).
    """
    moves, changes, wipes, stray = [], [], [], []
    layer, typ, tool, x, y, rel, cp = 0, None, None, 0.0, 0.0, True, None
    for n, raw in enumerate(lines):
        line = raw.strip()
        if line.startswith(";LAYER_CHANGE"):
            layer += 1
        elif line.startswith(";TYPE:"):
            typ = line[6:]
        elif line.startswith("; CP TOOLCHANGE START"):
            cp = "start"
        elif line.startswith("; CP TOOLCHANGE WIPE"):
            cp = "wipe"
            wipes.append((len(moves), layer))
        elif line.startswith("; CP TOOLCHANGE END"):
            cp = None
        elif line.startswith("M82"):
            rel = False
        elif line.startswith("M83"):
            rel = True
        elif re.match(r"^T\d+\b", line):
            new = int(line[1:].split()[0]) + 1
            if layer > 0:
                changes.append({"layer": layer, "from": tool, "to": new, "in_tower": cp is not None,
                                "move": len(moves), "line": n + 1})
            tool = new
        elif line.startswith(("G1 ", "G0 ")):
            p = {k: float(v) for k, v in PARAM_RE.findall(" " + line.split(";")[0][3:])}
            nx, ny = p.get("X", x), p.get("Y", y)
            if "E" in p:
                if not rel:
                    stray.append(n + 1)
                area = areas[tool - 1] if tool and tool - 1 < len(areas) else areas[0]
                moves.append((layer, typ, tool, p["E"] * area, x, y, nx, ny))
            elif layer > 0 and (nx != x or ny != y):
                moves.append((layer, typ, tool, 0.0, x, y, nx, ny))
            x, y = nx, ny
    return moves, changes, wipes, stray


def in_rect(x, y, r, pad=0.0):
    return r[0] - pad <= x <= r[2] + pad and r[1] - pad <= y <= r[3] + pad


def band_readings(moves, changes, wipes, rect):
    """For each change: purge so far at the middle of the tube's outer wall, per layer.

    Counted from the start of the purge after the load, every bit of filament through the
    nozzle in order, tower and tube, until the next change. Also returns per layer how far
    the outer wall reaches past the tube's end faces.
    """
    out = []
    for k, ch in enumerate(changes):
        start = next((m for m, lay in wipes if m >= ch["move"]), None)
        end = changes[k + 1]["move"] if k + 1 < len(changes) else len(moves)
        if start is None or start > end:
            out.append({"change": ch, "layers": []})
            continue
        total, per = 0.0, {}
        for i in range(start, end):
            layer, typ, tool, v, x0, y0, x1, y1 = moves[i]
            if typ == "External perimeter" and v > 0 and in_rect(x1, y1, rect, STRIPE + 1):
                d = per.setdefault(layer, {"from": total, "vol": 0.0, "reach": -9.0})
                d["vol"] += v
                d["reach"] = max(d["reach"], x0 - rect[2], x1 - rect[2], rect[0] - x0, rect[0] - x1)
            total += v
        layers = [{"layer": lay, "reading": d["from"] + d["vol"] / 2, "reach": d["reach"]}
                  for lay, d in sorted(per.items())]
        out.append({"change": ch, "layers": layers, "total": total})
    return out


def wipe_volumes(lines, areas):
    """Filament in each CP TOOLCHANGE WIPE section (the purge PrusaSlicer was asked for)."""
    vols, cur, tool = [], None, 1
    for raw in lines:
        line = raw.strip()
        if re.match(r"^T\d+\b", line):
            tool = int(line[1:].split()[0]) + 1
        elif line.startswith("; CP TOOLCHANGE WIPE"):
            cur = 0.0
        elif line.startswith("; CP TOOLCHANGE END") and cur is not None:
            vols.append(cur)
            cur = None
        elif cur is not None and line.startswith("G1 "):
            p = {k: float(v) for k, v in PARAM_RE.findall(" " + line.split(";")[0][3:])}
            cur += p.get("E", 0.0) * areas[tool - 1]
    return vols


# --- plan -------------------------------------------------------------------------

def plan(blocks, per_layer, first_reading):
    """Layer count and stripe flags per band, from measured readings where there are some."""
    bands = []
    for b in blocks:
        readings = list(b.get("readings") or [])
        need = b["scale"] + TAIL
        if not readings:
            readings = [first_reading]
        step = readings[-1] - readings[-2] if len(readings) > 1 else per_layer
        while readings[-1] < need:
            readings.append(readings[-1] + step)
        n = next(i for i, r in enumerate(readings) if r >= need) + 1
        bands.append((n, [stripe(r, b["scale"]) for r in readings[:n]]))
    return bands


def layout_bands(chain, bands):
    out, layer = [(chain[0][0], 1, [False] * BASE_LAYERS)], BASE_LAYERS + 1
    for (a, b), (n, flags) in zip(chain, bands):
        out.append((b, layer, flags))
        layer += n
    out.append((chain[-1][0], layer, [False] * END_LAYERS))
    return out


# --- main -------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("template", help="PrusaSlicer 3.0 project to take the printer, filaments and slot colours from")
    ap.add_argument("--slots", help="test every change among these slots, e.g. 1234")
    ap.add_argument("--pairs", help="test these changes, e.g. 12,32,42 (from slot, to slot)")
    ap.add_argument("-o", "--output", default=str(ROOT / "out/purge_test.3mf"))
    ap.add_argument("-r", "--report", default=str(ROOT / "out/purge_test.html"))
    ap.add_argument("--slicer", help="PrusaSlicer 3.0 executable")
    args = ap.parse_args()

    if args.pairs:
        pairs = [(int(p.strip()[0]), int(p.strip()[1])) for p in args.pairs.split(",") if len(p.strip()) == 2]
    elif args.slots:
        s = [int(c) for c in args.slots]
        pairs = [(a, b) for a in s for b in s if a != b]
    else:
        sys.exit("give --slots or --pairs")
    if not pairs or any(a == b for a, b in pairs):
        sys.exit("no valid changes to test")
    chain = euler_order(pairs)

    slicer = mx.find_slicer(args.slicer)
    if not slicer or not Path(slicer).exists():
        sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH or set $PRUSASLICER")

    with zipfile.ZipFile(args.template) as zi:
        proj = json.loads(zi.read(PROJECT_JSON))
    container = proj["config_containers"][0]
    template_conf = container["configuration"]
    flat = mx.flat_config(template_conf, container)
    _, params = mx.goal_params(template_conf)
    model, n = mx.Goal(baseline=False).matrix(flat, params)
    colours = flat.get("extruder_colour") or []
    types = flat.get("filament_type") or []
    for a, b in chain:
        if max(a, b) > n:
            sys.exit(f"slot {max(a, b)} is not in this project ({n} slots)")
        if types and types[a - 1] != types[b - 1]:
            print(f"warning: change {a}>{b} is {types[a - 1]} -> {types[b - 1]}; the test is meant for one material")
    dia = flat.get("filament_diameter") or [1.75] * n
    areas = [math.pi * (d / 2) ** 2 for d in dia]
    bed_pts = flat.get("bed_shape") or [[0, 0], [250, 0], [250, 220], [0, 220]]
    bed = (min(p[0] for p in bed_pts), min(p[1] for p in bed_pts),
           max(p[0] for p in bed_pts), max(p[1] for p in bed_pts))
    beds = container.get("beds") or [{}]
    offset = (beds[0].get("position_x", 0.0), beds[0].get("position_y", 0.0))
    cx, cy = (bed[0] + bed[2]) / 2, (bed[1] + bed[3]) / 2
    rect = (cx - SIDE / 2, cy - SIDE / 2, cx + SIDE / 2, cy + SIDE / 2)

    blocks = [{"pair": (a, b), "model": model[(a - 1) * n + (b - 1)],
               "scale": scale_for(model[(a - 1) * n + (b - 1)])} for a, b in chain]
    out = Path(args.output)
    out.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as d:
        d = Path(d)
        per_layer, first_reading, prev = 38.0, 30.0, None
        for attempt in range(6):
            bands = plan(blocks, per_layer, first_reading)
            layout = layout_bands(chain, bands)
            if layout == prev:
                break
            write_project(args.template, out, layout, rect, offset)
            lines = slice_project(slicer, out, d)
            moves, changes, wipes, stray = read_gcode(lines, areas)
            readings = band_readings(moves, changes, wipes, rect)
            if len(readings) != len(blocks) + 1:
                sys.exit(f"expected {len(blocks) + 1} colour changes in the slice, found {len(readings)}")
            readings = readings[:len(blocks)]
            steps = []
            for b, r in zip(blocks, readings):
                b["readings"] = [x["reading"] for x in r["layers"]]
                steps += [q - p for p, q in zip(b["readings"], b["readings"][1:])]
            per_layer = sorted(steps)[len(steps) // 2] if steps else per_layer
            first_reading = min(b["readings"][0] for b in blocks if b["readings"])
            prev = layout
        else:
            sys.exit("the band heights did not settle; this needs a look")

    checks, info = verify(out, args.template, lines, moves, changes, wipes, stray, readings, blocks, chain,
                          layout, rect, bed, areas, flat)
    sidecar = out.with_suffix(".json")
    model100, _ = mx.Goal(baseline=False).matrix(flat, dict(params, strength=100))
    write_sidecar(sidecar, Path(args.template), flat, blocks, readings, info, [model100[(a - 1) * n + (b - 1)] for a, b in chain],
                  mx.Goal().nozzle(flat, params)[0])
    report(Path(args.report), out, blocks, chain, layout, readings, colours, types, checks, info, sidecar)
    print(f"wrote {out}\nreport {args.report}\nreadings {sidecar} (for tools/calibrate.py)")
    print(f"{info['height']:.1f} mm tall, {info['time']}, {info['grams']}")
    for name, ok, detail in checks:
        print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    sys.exit(0 if all(ok for _, ok, _ in checks) else 1)


# --- readings for tools/calibrate.py ------------------------------------------------

HEX_RE = re.compile(r"^#?[0-9A-Fa-f]{6}$")


def slot_filaments(flat):
    """Per slot: colour (slot colour first, preset colour second, as the goal reads it), type, vendor."""
    ext, fil = flat.get("extruder_colour") or [], flat.get("filament_colour") or []
    types, vendors = flat.get("filament_type") or [], flat.get("filament_vendor") or []
    n = max(len(ext), len(fil), len(types))

    def at(xs, i):
        return xs[i] if i < len(xs) and isinstance(xs[i], str) else ""

    out = {}
    for i in range(n):
        colour = at(ext, i) if HEX_RE.match(at(ext, i)) else at(fil, i) if HEX_RE.match(at(fil, i)) else ""
        out[str(i + 1)] = {"colour": colour.upper(), "type": (at(types, i) or "PLA").upper(), "vendor": at(vendors, i)}
    return out


def write_sidecar(path, template, flat, blocks, readings, info, model100, nozzle="standard"):
    data = {
        "version": 1,
        "template": template.name,
        "printer": flat.get("printer_model") or "",
        "purging": flat.get("multimaterial_purging") or 80,
        "nozzle": nozzle, "diameter": (flat.get("nozzle_diameter") or [None])[0],
        "step": round(info["per_layer"], 1),
        "slots": slot_filaments(flat),
        "bands": [{"pair": list(b["pair"]), "model": m, "scale": b["scale"],
                   "readings": [round(x["reading"], 1) for x in r["layers"]]}
                  for b, r, m in zip(blocks, readings, model100)],
    }
    path.write_text(json.dumps(data, indent=1) + "\n")


# --- checks -----------------------------------------------------------------------

def verify(out, template, lines, moves, changes, wipes, stray, readings, blocks, chain, layout, rect, bed, areas, flat):
    checks = []

    def check(name, ok, detail=""):
        checks.append((name, bool(ok), detail))

    with zipfile.ZipFile(out) as zi:
        conf = json.loads(zi.read(PROJECT_JSON))["config_containers"][0]["configuration"]
    with zipfile.ZipFile(template) as zi:
        tconf = json.loads(zi.read(PROJECT_JSON))["config_containers"][0]["configuration"]
    ps, pr = conf.get("print_settings", {}), conf.get("printer_settings", {})
    tpr = tconf.get("printer_settings", {})
    same_tc = all(pr.get(k) == tpr.get(k) for k in ("toolchange_gcode", "start_filament_gcode", "end_filament_gcode",
                                                    "start_gcode", "end_gcode", "layer_gcode"))
    check("normal print: wipe tower on every layer setting, objects printed together, goal off, printer G-code as in the template",
          ps.get("wipe_tower") is True and ps.get("complete_objects") is False
          and ps.get("wipe_tower_no_sparse_layers") is False and conf.get("macro_overrides") == {} and same_tc)
    check("relative extrusion throughout", not stray, f"absolute E at lines {stray[:5]}" if stray else "")

    tower_changes = [c for c in changes if c["layer"] > 0]
    outside = [c["line"] for c in tower_changes if not c["in_tower"]]
    check("every colour change is a wipe-tower tool change", not outside,
          f"T outside a tower tool change at lines {outside[:5]}" if outside else f"{len(tower_changes)} changes")
    tips, _ = check_gcode.check(lines)
    bad_tips = [f"{name}: {detail}" for name, ok, detail in tips if not ok]
    check("jam guard: every change rams, cools and parks its tip (tools/check_gcode.py)", not bad_tips,
          "; ".join(bad_tips) if bad_tips else tips[0][2])

    want = [(a, b, first) for (a, b), (_, first, _) in zip(chain + [(chain[-1][1], chain[-1][0])], layout[1:])]
    got = [(c["from"], c["to"], c["layer"]) for c in tower_changes]
    check("changes in the planned order, each on its band's first layer", got == want,
          "" if got == want else f"got {got[:4]}..., want {want[:4]}...")

    # Which band each layer belongs to.
    slot_at = {}
    for slot, first, flags in layout:
        for i in range(len(flags)):
            slot_at[first + i] = slot
    top = max(slot_at)
    wrong_slot, wrong_type = set(), set()
    for layer, typ, tool, v, x0, y0, x1, y1 in moves:
        if v > 0 and typ not in ("Wipe tower", "Custom", None) and in_rect(x1, y1, rect, STRIPE + 6):
            if slot_at.get(layer) != tool:
                wrong_slot.add(layer)
            if layer > BASE_LAYERS and typ not in WALLS:
                wrong_type.add((layer, typ))
    check("tube: every layer in its band's slot", not wrong_slot, f"layers {sorted(wrong_slot)[:6]}" if wrong_slot else f"{top} layers")
    check("tube: walls only above the base (no infill, no top or bottom layers)", not wrong_type,
          f"{sorted(wrong_type)[:4]}" if wrong_type else "")

    tower_layers = {m[0] for m in moves if m[1] == "Wipe tower" and m[3] > 0}
    last_change = layout[-1][1]
    missing = [i for i in range(1, last_change + 1) if i not in tower_layers]
    check("wipe tower printed on every layer up to the last change", not missing, f"missing on {missing[:6]}" if missing else "")

    minimum = flat.get(mx.MIN_PURGE) or []
    wv = wipe_volumes(lines, areas)
    lim = [minimum[c["to"] - 1] if c["to"] - 1 < len(minimum) else 15 for c in tower_changes]
    over = [(i + 1, round(v, 1)) for i, (v, m) in enumerate(zip(wv, lim)) if v > m + 1.0]
    check("tower purge is only the filament minimum", len(wv) == len(tower_changes) and not over,
          f"{min(wv):.1f}-{max(wv):.1f} mm3 per change" if wv and not over else f"{over[:4]} ({len(wv)} purges)")

    bad_marks, short = [], []
    plain = min((x["reach"] for r in readings for x in r["layers"]), default=0.0)
    for k, (b, r) in enumerate(zip(blocks, readings)):
        _, first, flags = layout[k + 1]
        lay = r["layers"]
        if len(lay) != len(flags) or [x["layer"] for x in lay] != list(range(first, first + len(flags))):
            bad_marks.append((k + 1, "layers"))
            continue
        for x, flag in zip(lay, flags):
            want_flag = stripe(x["reading"], b["scale"])
            stands_out = x["reach"] - plain > STRIPE / 2
            if want_flag != flag or stands_out != flag:
                bad_marks.append((k + 1, x["layer"]))
        if lay[-1]["reading"] < b["scale"] + TAIL * 0.8:
            short.append((k + 1, round(lay[-1]["reading"])))
    check("stripes exactly where the purge crosses each 100 mm3 (checked on the sliced outer wall)", not bad_marks,
          f"{bad_marks[:5]}" if bad_marks else "")
    check(f"every band runs at least {int(TAIL * 0.8)} mm3 past its scale", not short, f"{short}" if short else "")

    off = [(round(x1, 1), round(y1, 1)) for layer, typ, tool, v, x0, y0, x1, y1 in moves
           if layer > 0 and v > 0 and not in_rect(x1, y1, bed)]
    check("everything printed on the bed", not off, f"{off[:4]}" if off else "")

    tower = [m for m in moves if m[1] == "Wipe tower" and m[3] > 0 and m[0] > 1 and (m[4], m[5]) != (m[6], m[7])]
    if tower:
        tx0 = min(min(m[4], m[6]) for m in tower)
        ty0 = min(min(m[5], m[7]) for m in tower)
        tx1 = max(max(m[4], m[6]) for m in tower)
        ty1 = max(max(m[5], m[7]) for m in tower)
        gap = max(tx0 - (rect[2] + STRIPE), rect[0] - STRIPE - tx1, ty0 - rect[3], rect[1] - ty1)
        check("tube well clear of the tower", gap > 10, f"{gap:.0f} mm")

    info = {"height": top * LAYER, "time": "", "grams": ""}
    for raw in lines[-400:]:
        if raw.startswith("; estimated printing time (normal mode)"):
            info["time"] = raw.split("=", 1)[1].strip()
        elif raw.startswith("; total filament used [g]"):
            info["grams"] = raw.split("=", 1)[1].strip() + " g"
    info["wipes"] = wv
    steps = [q["reading"] - p["reading"] for r in readings for p, q in zip(r["layers"][1:], r["layers"][2:])]
    info["per_layer"] = sorted(steps)[len(steps) // 2] if steps else 0.0
    return checks, info


# --- report -----------------------------------------------------------------------

def runs(flags):
    out, start = [], 0
    for i in range(1, len(flags) + 1):
        if i == len(flags) or flags[i] != flags[start]:
            out.append((start, i, flags[start]))
            start = i
    return out


def side_view(layout, blocks, colours):
    """SVG of the tube seen from the front, bands in slot colours, in print order."""
    top = sum(len(f) for _, _, f in layout)
    s = 4.0                         # px per mm
    w, gutter = SIDE + 2 * STRIPE, 70
    W, H = (w + 4) * s + gutter, top * LAYER * s + 16
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W:.0f} {H:.0f}" class="side" '
             f'role="img" aria-label="The tube from the front, bottom band first">']
    for k, (slot, first, flags) in enumerate(layout):
        c = colours[slot - 1] if slot - 1 < len(colours) else "#888"
        for a, b, out in runs(flags):
            d = STRIPE if out else 0
            y = H - 5 - (first - 1 + b) * LAYER * s
            parts.append(f'<rect x="{(2 + STRIPE - d) * s:.2f}" y="{y:.2f}" width="{(SIDE + 2 * d) * s:.2f}" '
                         f'height="{(b - a) * LAYER * s + 0.3:.2f}" fill="{html.escape(c)}"/>')
        if k:
            label = (f"#{k}  {blocks[k - 1]['pair'][0]}&#8594;{blocks[k - 1]['pair'][1]}"
                     if k <= len(blocks) else "end (not read)")
            y0 = H - 5 - (first - 1) * LAYER * s
            ym = y0 - len(flags) * LAYER * s / 2
            parts.append(f'<line x1="{2 * s:.1f}" x2="{(w + 3) * s:.1f}" y1="{y0:.1f}" y2="{y0:.1f}" class="seam"/>'
                         f'<text x="{(w + 5) * s:.1f}" y="{ym + 3:.1f}" class="lbl">{label}</text>')
    parts.append(f'<rect x="{(2 + STRIPE) * s:.2f}" y="{H - 5 - top * LAYER * s:.2f}" width="{SIDE * s:.2f}" '
                 f'height="{top * LAYER * s:.2f}" class="edge"/></svg>')
    return "".join(parts)


def band_view(block, reading, flags, colours):
    """One band, enlarged: where the stripes are and what they mean."""
    a, t = block["pair"]
    old = colours[a - 1] if a - 1 < len(colours) else "#888"
    new = colours[t - 1] if t - 1 < len(colours) else "#888"
    n = len(flags)
    s = 14.0
    w = SIDE * s * 0.6                           # end of the tube, drawn shortened
    zs = 14.0                                     # px per layer
    x0, W, H = 30, 380, n * zs + 40
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H:.0f}" class="band" role="img" '
             f'aria-label="One band enlarged, with its stripes labelled">',
             '<defs><linearGradient id="fade" x1="0" y1="1" x2="0" y2="0">'
             f'<stop offset="0" stop-color="{html.escape(old)}"/><stop offset="0.45" stop-color="{html.escape(new)}"/>'
             '</linearGradient></defs>']
    base = H - 20
    parts.append(f'<rect x="{x0}" y="{base:.1f}" width="{w:.1f}" height="14" fill="{html.escape(old)}" class="edge"/>')
    for lo, hi, out in runs(flags):
        d = STRIPE * s * 1.5 if out else 0
        y = base - hi * zs
        parts.append(f'<rect x="{x0 + w - 1:.1f}" y="{y:.1f}" width="{d + 1:.1f}" height="{(hi - lo) * zs:.1f}" '
                     f'fill="{html.escape(new)}" class="edge"/>' if out else "")
    parts.append(f'<rect x="{x0}" y="{base - n * zs:.1f}" width="{w:.1f}" height="{n * zs:.1f}" fill="url(#fade)" class="edge"/>')
    for v in range(STEP, block["scale"] + 1, STEP):
        i = next((j for j, r in enumerate(reading) if r >= v), None)
        if i is None:
            continue
        y = base - i * zs
        parts.append(f'<line x1="{x0 + w + 8:.1f}" x2="{x0 + w + 18:.1f}" y1="{y:.1f}" y2="{y:.1f}" class="tick"/>'
                     f'<text x="{x0 + w + 22:.1f}" y="{y + 4:.1f}" class="lbl">{v} mm&#179;</text>')
    parts.append(f'<text x="{x0 + w + 22:.1f}" y="{base + 4:.1f}" class="lbl">seam: 0</text>'
                 f'<text x="{x0 + w + 110:.1f}" y="{base - n * zs + 12:.1f}" class="lbl muted2">clean part</text>'
                 f'<text x="{x0 + w + 110:.1f}" y="{base - 10:.1f}" class="lbl muted2">old colour fading</text></svg>')
    return "".join(parts)


def report(path, project, blocks, chain, layout, readings, colours, types, checks, info, sidecar=None):
    def sw(slot):
        c = colours[slot - 1] if slot - 1 < len(colours) else "#888888"
        return (f'<span class="sw" style="background:{html.escape(c)}"></span>slot {slot} '
                f'<span class="muted">{html.escape(types[slot - 1] if slot - 1 < len(types) else "")}</span>')

    rows, details = [], []
    for k, (b, r) in enumerate(zip(blocks, readings)):
        a, t = b["pair"]
        stripes = ", ".join(f"{v}-{v + STEP}" for v in range(STEP, b["scale"], 2 * STEP))
        rows.append(f"<tr><td>{k + 1}</td><td>{sw(a)}</td><td>{sw(t)}</td><td class='n'>{b['model']:.0f}</td>"
                    f"<td class='n'>{b['scale']}</td><td class='muted'>{stripes}</td><td class='fill'></td></tr>")
        cells = "".join(f"<td class='n'>{x['reading']:.0f}</td>" for x in r["layers"])
        idx = "".join(f"<td class='n muted'>{i + 1}</td>" for i in range(len(r["layers"])))
        details.append(f"<tr><th>#{k + 1} {a}&#8594;{t}</th>{cells}</tr><tr><td class='muted'>layer</td>{idx}</tr>")
    chk = "".join(f"<li class='{'ok' if ok else 'bad'}'>{'PASS' if ok else 'FAIL'} {html.escape(nm)}"
                  f"{(' <span class=muted>(' + html.escape(d) + ')</span>') if d else ''}</li>" for nm, ok, d in checks)
    page = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Purge Test</title><style>
:root{{--bg:#fff;--fg:#1d1d1f;--muted:#6e6e73;--line:#d2d2d7;--ok:#1a7f37;--bad:#c62828}}
@media (prefers-color-scheme:dark){{:root{{--bg:#151517;--fg:#ececee;--muted:#a0a0a6;--line:#3a3a3e;--ok:#4cc26b;--bad:#ff6b6b}}}}
body{{background:var(--bg);color:var(--fg);font:15px/1.5 -apple-system,system-ui,sans-serif;max-width:900px;margin:0 auto;padding:16px}}
table{{border-collapse:collapse;width:100%}}td,th{{border-bottom:1px solid var(--line);padding:6px 8px;text-align:left}}
.n{{text-align:right;font-variant-numeric:tabular-nums}}.muted{{color:var(--muted);font-size:13px}}
.sw{{display:inline-block;width:12px;height:12px;border:1px solid var(--line);border-radius:3px;margin-right:6px;vertical-align:-1px}}
.fill{{min-width:110px}}.ok{{color:var(--ok)}}.bad{{color:var(--bad)}}ul{{padding-left:18px}}
.wrap{{display:flex;gap:24px;flex-wrap:wrap;align-items:flex-start}}.side{{width:220px;height:auto;flex:none}}
.side .seam{{stroke:var(--fg);stroke-width:.6;stroke-dasharray:2 2}}.lbl{{fill:var(--fg);font-size:9px}}
.edge{{fill-opacity:1;stroke:var(--muted);stroke-width:.5}}.side rect.edge{{fill:none}}
.band{{width:100%;max-width:420px;height:auto;display:block}}.band .lbl{{font-size:12px}}.band .muted2{{fill:var(--muted)}}.tick{{stroke:var(--fg);stroke-width:1}}
.scroll{{overflow-x:auto}}.scroll table{{width:auto}}.scroll td,.scroll th{{padding:3px 6px;white-space:nowrap}}
</style></head><body>
<h1>Purge test</h1>
<p class="muted">{html.escape(project.name)} &middot; {len(blocks)} colour changes &middot; {info['height']:.1f} mm tall &middot; {html.escape(info['time'])} &middot; {html.escape(info['grams'])}</p>
<div class="wrap">{side_view(layout, blocks, colours)}
<div style="flex:1;min-width:260px">
<h2>What it is</h2>
<p>A small square tube with the normal wipe tower beside it. Each band of the tube is one colour change, bottom to top in the order on the left. Every change is PrusaSlicer's own wipe-tower tool change, exactly as in a normal print. Only the purge is set low, so the old colour runs into the band and fades out as it grows.</p>
<h2>How to read it</h2>
<ul>
<li>Each band starts at a colour seam. Its <b>first raised stripe</b> on the tube's ends is 100&ndash;200&nbsp;mm&sup3; of purge, the second 300&ndash;400, the third 500&ndash;600. Between stripes: 0&ndash;100, 200&ndash;300, 400&ndash;500.</li>
<li>Above the last stripe the band runs on for at least {int(TAIL * 0.8)} more: that's what clean looks like.</li>
<li>Look at the flat front and back faces in daylight. Find where the band first looks exactly like its clean top, and write that purge in the last column. One layer is about {info['per_layer']:.0f}&nbsp;mm&sup3;; the table at the bottom has every layer.</li>
<li>Print it with MMU Auto-Tune turned off; the file already has it off and sets its own purge.</li>
<li>Record what you read, as from-slot and to-slot digits = clean from (mm&sup3;), or <code>&gt;</code> when a band never looks clean:<br><code>python3 -I tools/calibrate.py {html.escape(str(sidecar or "out/purge_test.json"))} --clean {",".join(f"{a}{b}={v}" for (a, b), v in zip(chain[:2], ("250", "&gt;")))}</code><br>MMU Auto-Tune's matrix then uses your numbers plus one layer. See the README.</li>
</ul>
<h2>One band, enlarged</h2><p class="muted">Change #1 as printed, seen from the front; stripes stand out {STRIPE} mm from both ends of the tube.</p>
{band_view(blocks[0], [x['reading'] for x in readings[0]['layers']], layout[1][2], colours)}
</div></div>
<h2>Changes</h2>
<table><tr><th>#</th><th>From</th><th>To</th><th class="n">Model now (mm&sup3;)</th><th class="n">Scale</th><th>Stripes</th><th>Clean from</th></tr>{"".join(rows)}</table>
<h2>Purge at every layer</h2><p class="muted">mm&sup3; through the nozzle since the purge after the load started, at the middle of each layer's outer wall. Layer 1 is the band's first layer.</p>
<div class="scroll"><table>{"".join(details)}</table></div>
<h2>Checks on the sliced G-code</h2><ul>{chk}</ul>
<p class="muted">Purge is counted from the G-code the way PrusaSlicer counts it on a wipe tower: from the start of the purge after the load, every bit of filament through the nozzle in order (tower and tube, retractions netted out). The tower's own purge here is only each filament's minimum ({min(info['wipes']):.0f}&ndash;{max(info['wipes']):.0f} mm&sup3;). In a normal print the purge runs on the tower at tower speed before the object; here the same volume is split between tower and tube layers, so the reading is close to, not exactly, what a tower purge of that size gives.</p>
</body></html>"""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(page)


if __name__ == "__main__":
    main()
