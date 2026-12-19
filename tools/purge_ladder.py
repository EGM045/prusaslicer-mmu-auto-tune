# Purge ladder: a few short prints that find the smallest purge each colour change needs,
# each change purged on the wipe tower exactly as in a normal print.
"""
Every print is one small square tube beside the normal wipe tower, one band per colour
change. Each change is purged on the tower with a real purge from the purge matrix, then
the band prints, exactly as a normal print would. The prints differ only in how much they
purge: by default 100 %, 75 % and 50 % of the colour model.

Reading it is pass or fail. Look at the bottom of each band, just above the seam:
  sharp  the band is its own colour right from the seam
  tint   the first layers show any of the old colour
Every band runs on well past its purge, so its top is the clean colour to compare with.
The smallest purge that printed sharp (and stayed sharp at every bigger purge) is what that
change needs. tools/calibrate.py records it.

    python3 -I tools/purge_ladder.py TEMPLATE.3mf --slots 1234
    python3 -I tools/purge_ladder.py TEMPLATE.3mf --slots 1234 --levels 100,75,50
    python3 -I tools/purge_ladder.py TEMPLATE.3mf --pairs 12,21 --levels 150,125   # follow-up on changes that tinted
    python3 -I tools/purge_ladder.py TEMPLATE.3mf --slots 12345 --above 130 --levels 100,80,60   # only changes with purge to save
    python3 -I tools/purge_ladder.py TEMPLATE.3mf --slots 1234 --fixed 65      # one print, 65 mm3 on every change
                                                                               # (Prusa's own Core One PLA purge)

Writes out/purge_ladder-<level>.3mf for every level, out/purge_ladder.json (for
tools/calibrate.py) and the reading sheet out/purge_ladder.html. The base of each tube
carries 1, 2, 3 ... raised marks on its ends: the print's number on the sheet.

TEMPLATE is any PrusaSlicer 3.0 project for the printer, with the slot colours and
filaments you print with: its printer, filament and print settings are kept, its objects
are replaced. MMU Auto-Tune is off in the test files (it would change the purge); its
other settings (outer wall last, tips, temperatures) are kept as plain settings.
Needs lupa and PrusaSlicer 3.0 (auto-detected, or --slicer PATH / $PRUSASLICER).
"""
import argparse
import datetime
import html
import json
import math
import os
import re
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_gcode  # noqa: E402
import matrix as mx  # noqa: E402
import purge_test as pt  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
MIN_BAND = 10         # layers per band at least (2 mm: easy to see the seam and the clean top)
CLEAN_PAST = 150      # mm3 each band runs past its purge at least ...
CLEAN_MODEL = 1.5     # ... and past 1.5 x the colour model ...
CLEAN_MIN = 350       # ... and past 350 mm3: its top is the clean colour to compare with
MARK_LAYERS = (3, 5, 7, 9)   # base layers (from 0) that stand out to number the print
MAX_LEVELS = len(MARK_LAYERS)
# Tips: the goal's own tip settings (src/tune.lua M.TIPS), applied as the goal would.
TIP_KEYS = ("filament_cooling_moves", "filament_stamping_distance", "filament_ramming_initial_delay")
ROUNDING = 8.0        # mm3: PrusaSlicer purges in whole wipe-tower lines, so a change purges its
                      # matrix value give or take a few mm3, in this test and in every normal print


ABOVE = 130.0   # mm3: below this a change is near the measured floor (95) and has little to save


def current_project():
    """The project open in PrusaSlicer 3.0 (its newest autosave) and the printer profile selected."""
    homes = [Path.home() / "Library/Application Support", Path.home() / ".config",
             Path(os.environ.get("APPDATA", str(Path.home() / "AppData/Roaming")))]
    saves = [f for h in homes for d in h.glob("PrusaSlicer3*") for f in (d / "backup_projects").glob("*.3mf")]
    if not saves:
        return None
    save = max(saves, key=lambda f: f.stat().st_mtime)
    profile = None
    try:
        sel = json.loads((save.parent.parent / "presets/preset-last-selection.json").read_text())
        profile = sel.get("hw_config", {}).get("config_name")
    except (OSError, ValueError, AttributeError):
        pass
    return save, profile


def default_slots(types):
    """Every slot of the most common filament type (a ladder mixing PLA and PETG tests bonding, not purge)."""
    common = max(types, key=lambda x: (types.count(x), -types.index(x)))
    return [i + 1 for i, x in enumerate(types) if x == common]


def placeholder_colours():
    """PrusaSlicer's default MMU3 slot colours, as src/tune.lua lists them."""
    m = re.search(r"M\.PLACEHOLDER_COLOURS = \{([^}]*)\}", (ROOT / "src/tune.lua").read_text())
    return {c.upper() for c in re.findall(r'"(#[0-9A-Fa-f]{6})"', m.group(1))}


def purge_line(lines):
    """mm3 of the longest purge line on the tower: PrusaSlicer purges in whole lines, so a change
    purges its matrix value give or take up to this (wider with a bigger nozzle)."""
    best, inside = 0.0, False
    for line in lines:
        if line.startswith("; CP TOOLCHANGE WIPE"):
            inside = True
        elif line.startswith("; CP TOOLCHANGE END"):
            inside = False
        elif inside and line.startswith("G1") and " X" in line:
            m = re.search(r" E(-?[\d.]+)", line)
            if m:
                best = max(best, float(m.group(1)) * math.pi * 0.875 ** 2)   # 1.75 mm filament
    return best


def fillers(pairs, model, n):
    """Changes to add so the tested ones chain (each colour left as often as entered, give or
    take one at the ends): the cheapest by colour model, never one that is tested."""
    tested = set(pairs)
    diff = {}
    for a, b in pairs:
        diff[a] = diff.get(a, 0) + 1
        diff[b] = diff.get(b, 0) - 1
    need_out = sorted(v for v, d in diff.items() if d < 0 for _ in range(-d))   # entered more than left
    need_in = sorted(v for v, d in diff.items() if d > 0 for _ in range(d))     # left more than entered
    cost = lambda a, b: model[(a - 1) * n + b - 1]  # noqa: E731

    def link(a, b):
        if (a, b) not in tested:
            return [(a, b)], cost(a, b)
        best = min(((m, cost(a, m) + cost(m, b)) for m in range(1, n + 1)
                    if m not in (a, b) and (a, m) not in tested and (m, b) not in tested), key=lambda x: x[1], default=None)
        return ([(a, best[0]), (best[0], b)], best[1]) if best else (None, float("inf"))

    best = None
    for i in range(len(need_out)):
        for j in range(len(need_in)):
            outs = need_out[:i] + need_out[i + 1:]   # the chain may end on one of these ...
            ins = need_in[:j] + need_in[j + 1:]      # ... and start on one of these
            added, total = [], 0.0
            for a in outs:
                options = [(link(a, b), b) for b in set(ins)]
                (edges, c), b = min(options, key=lambda x: x[0][1])
                if edges is None:
                    break
                added += edges
                total += c
                ins.remove(b)
            else:
                if best is None or total < best[1]:
                    best = (added, total)
    return best[0] if best else []


def target(model, purge):
    """Reading (mm3) a band must reach at its top layer."""
    return max(CLEAN_MODEL * model, purge + CLEAN_PAST, CLEAN_MIN)


def layers_for(model, purge, first, step):
    """Band layers so the top layer reads at least target(), from the first layer's reading."""
    need = target(model, purge)
    return max(MIN_BAND, 1 + math.ceil(max(0.0, need - first) / step))


def base_flags(number):
    flags = [False] * pt.BASE_LAYERS
    for i in MARK_LAYERS[:number]:
        flags[i] = True
    return flags


def layout_for(chain, heights, number):
    out, layer = [(chain[0][0], 1, base_flags(number))], pt.BASE_LAYERS + 1
    for (a, b), n in zip(chain, heights):
        out.append((b, layer, [False] * n))
        layer += n
    out.append((chain[-1][0], layer, [False] * pt.END_LAYERS))
    return out


def purges(lines, moves, changes, wipes):
    """Per change: filament through the nozzle from the start of its tower purge until the part
    starts (the tower purge plus the tower layer finished in the new filament)."""
    out = []
    for ch in changes:
        start = next((m for m, _ in wipes if m >= ch["move"]), None)
        if start is None:
            out.append(0.0)
            continue
        total = 0.0
        for layer, typ, tool, v, *_ in moves[start:]:
            if typ not in ("Wipe tower", None, "Custom") and v > 0:
                break
            total += v
        out.append(total)
    return out


def slice_level(slicer, template, dst, chain, heights, number, matrix, rect, offset, areas, work, name, filament=None):
    layout = layout_for(chain, heights, number)
    pt.write_project(template, dst, layout, rect, offset, matrix=matrix, name=name, filament=filament)
    lines = pt.slice_project(slicer, dst, work)
    moves, changes, wipes, stray = pt.read_gcode(lines, areas)
    return layout, lines, moves, changes, wipes, stray


def verify(out, template, lines, moves, changes, wipes, stray, layout, chain, bands, number, rect, bed):
    checks = []

    def check(name, ok, detail=""):
        checks.append((name, bool(ok), detail))

    with zipfile.ZipFile(out) as zi:
        conf = json.loads(zi.read(pt.PROJECT_JSON))["config_containers"][0]["configuration"]
    with zipfile.ZipFile(template) as zi:
        tconf = json.loads(zi.read(pt.PROJECT_JSON))["config_containers"][0]["configuration"]
    ps, pr, tpr = conf.get("print_settings", {}), conf.get("printer_settings", {}), tconf.get("printer_settings", {})
    same = all(pr.get(k) == tpr.get(k) for k in ("toolchange_gcode", "start_filament_gcode", "end_filament_gcode",
                                                  "start_gcode", "end_gcode", "layer_gcode"))
    check("normal print: wipe tower on every layer, objects printed together, printer G-code as in the template",
          ps.get("wipe_tower") is True and ps.get("complete_objects") is False
          and ps.get("wipe_tower_no_sparse_layers") is False and same)
    check("relative extrusion throughout", not stray, f"absolute E at lines {stray[:5]}" if stray else "")

    tips, _ = check_gcode.check(lines)
    bad = [f"{name}: {detail}" for name, ok, detail in tips if not ok]
    check("jam guard: every change is a wipe-tower tool change that rams, cools and parks its tip", not bad,
          "; ".join(bad) if bad else tips[0][2])

    # every tip formed with the old filament's own cooling moves and stamping, as PrusaSlicer's
    # WipeTower.cpp does them: cooling moves of the cooling tube length, a stamp before every
    # cooling move after the first (stamping distance + half the tube, as -5 then 5)
    fs = conf.get("filament_settings", {})
    tube = float(pr.get("cooling_tube_length", 20.0))
    wrong, seen = [], set()
    for r in check_gcode.changes(lines):
        k = r["from"] - 1
        n_cool, dist = int(fs["filament_cooling_moves"][k]), float(fs["filament_stamping_distance"][k])
        stamp = dist + tube / 2
        want = [tube]
        for _ in range(n_cool - 1):
            want += ([stamp - 5, 5.0] if stamp > 5 else [stamp]) if dist else []
            want.append(tube)
        if [round(x, 3) for x in r["pushes"]] != [round(x, 3) for x in want]:
            wrong.append(f"{r['from']}>{r['to']}: {r['pushes']}")
        seen.add((r["from"], n_cool, dist, round(r["deepest"] or 0.0, 2)))
    detail = "; ".join(f"slot {a}: {m} cooling moves, stamping {d:g}, tip back to {x:+g} mm of where ramming left it"
                       for a, m, d, x in sorted(seen))
    check("tips formed with each filament's cooling moves and stamping", not wrong,
          "; ".join(wrong[:3]) if wrong else detail)

    want = [(a, b, first) for (a, b), (_, first, _) in zip(chain + [(chain[-1][1], chain[-1][0])], layout[1:])]
    got = [(c["from"], c["to"], c["layer"]) for c in changes]
    check("changes in the planned order, each on its band's first layer", got == want,
          "" if got == want else f"got {got[:4]}..., want {want[:4]}...")

    real = purges(lines, moves, changes, wipes)
    tol = max(ROUNDING, purge_line(lines))
    # Less than planned would test a smaller purge than the sheet says: a failure. More than planned
    # happens when the ladder asks for less than PrusaSlicer's wipe can do (it always finishes the tower
    # line it is on); that band then tests what was really purged, which the readings record.
    off = [(f"{b['pair'][0]}>{b['pair'][1]}", b["purge"], round(r, 1))
           for b, r in zip(bands, real) if r < b["purge"] - tol]
    least = [(f"{b['pair'][0]}>{b['pair'][1]}", b["purge"], round(r, 1))
             for b, r in zip(bands, real) if r > b["purge"] + tol]
    for b, r in zip(bands, real):
        b["least"] = r > b["purge"] + tol
    diff = [r - b["purge"] for b, r in zip(bands, real) if abs(r - b["purge"]) <= tol]
    detail = f"{min(diff):+.1f} to {max(diff):+.1f} mm3" if diff else ""
    if least:
        detail += ("; " if detail else "") + "below PrusaSlicer's least purge, so these test what it purged: " + \
            ", ".join(f"{p} {r:g} (asked {a:g})" for p, a, r in least)
    check(f"every change purged on the tower at least its ladder purge before the band starts (within one tower "
          f"purge line, {tol:.0f} mm3: PrusaSlicer rounds to whole lines; the readings use what was really purged)",
          not off, f"{off[:4]}" if off else detail)

    readings = pt.band_readings(moves, changes, wipes, rect)[:len(bands)]
    thin = [(f"{b['pair'][0]}>{b['pair'][1]}", round(r["layers"][-1]["reading"]), round(target(b["model"], b["purge"])))
            for b, r in zip(bands, readings) if not r["layers"] or r["layers"][-1]["reading"] < target(b["model"], b["purge"]) - 1]
    check("every band runs past 1.5 x the model and 150 mm3 past its purge, so its top is clean", not thin,
          f"{thin[:4]}" if thin else "")

    slot_at = {}
    for slot, first, flags in layout:
        for i in range(len(flags)):
            slot_at[first + i] = slot
    wrong = {lay for lay, typ, tool, v, x0, y0, x1, y1 in moves
             if v > 0 and typ not in ("Wipe tower", "Custom", None) and pt.in_rect(x1, y1, rect, pt.STRIPE + 6)
             and slot_at.get(lay) != tool}
    check("tube: every layer in its band's slot", not wrong, f"layers {sorted(wrong)[:6]}" if wrong else f"{max(slot_at)} layers")

    reach = {}
    for lay, typ, tool, v, x0, y0, x1, y1 in moves:
        if typ == "External perimeter" and v > 0 and lay <= pt.BASE_LAYERS and pt.in_rect(x1, y1, rect, pt.STRIPE + 1):
            reach[lay] = max(reach.get(lay, -9.0), x1 - rect[2], rect[0] - x1)
    body = sorted(r for lay, r in reach.items() if lay > 1)   # layer 1 prints narrower (first-layer compensation)
    plain = body[len(body) // 2] if body else 0.0
    marks = sorted(lay for lay, r in reach.items() if lay > 1 and r - plain > pt.STRIPE / 2)
    check(f"base carries {number} raised mark{'s' if number > 1 else ''} (print {number})",
          marks == [i + 1 for i in MARK_LAYERS[:number]], f"marks on base layers {marks}")

    tower_layers = {m[0] for m in moves if m[1] == "Wipe tower" and m[3] > 0}
    missing = [i for i in range(1, layout[-1][1] + 1) if i not in tower_layers]
    check("wipe tower printed on every layer up to the last change", not missing, f"missing on {missing[:6]}" if missing else "")
    off = [(round(x1, 1), round(y1, 1)) for lay, typ, tool, v, x0, y0, x1, y1 in moves
           if lay > 0 and v > 0 and not pt.in_rect(x1, y1, bed)]
    check("everything printed on the bed", not off, f"{off[:4]}" if off else "")

    info = {"time": "", "grams": "", "height": max(slot_at) * pt.LAYER, "real": real, "readings": readings}
    for raw in lines[-400:]:
        if raw.startswith("; estimated printing time (normal mode)"):
            info["time"] = raw.split("=", 1)[1].strip()
        elif raw.startswith("; total filament used [g]"):
            info["grams"] = raw.split("=", 1)[1].strip() + " g"
    return checks, info


# --- reading sheet ------------------------------------------------------------------

def shown_purge(band):
    """Purge to print on the sheet for a band, and a note when PrusaSlicer purged more than asked
    (the ladder asked for less than its wipe can do), since the band then tests what was purged."""
    v = band["purge"]
    got = band.get("printed") or 0
    if band.get("least") and got > v:
        return got, f"<div class='muted'>asked {v:.0f}, PrusaSlicer's least</div>"
    return v, ""


def sheet(path, prints, chain, colours, types, data_path, stamp, tips=None):
    def sw(slot):
        c = colours[slot - 1] if slot - 1 < len(colours) else "#888888"
        return (f'<span class="sw" style="background:{html.escape(c)}"></span>{slot}'
                f'<span class="muted"> {html.escape(types[slot - 1] if slot - 1 < len(types) else "")}</span>')

    head = "".join(f"<th>Print {p['number']}<br><span class='muted'>{html.escape(p['label'])}</span></th>" for p in prints)
    rows = []
    for k, (a, b) in enumerate(chain):
        cells = []
        for p in prints:
            v, note = shown_purge(p["bands"][k])
            name = f"r{p['key']}_{a}{b}"
            if p["bands"][k].get("filler"):
                cells.append(f"<td><div class='v'>{v:.0f} mm&sup3;</div><div class='muted'>filler, not read</div></td>")
                continue
            cells.append(f"<td><div class='v'>{v:.0f} mm&sup3;</div>{note}<div class='pick' data-level='{p['key']}' data-pair='{a}{b}'>"
                         f"<label><input type='radio' name='{name}' value='sharp'> sharp</label>"
                         f"<label><input type='radio' name='{name}' value='tint'> tint</label></div></td>")
        rows.append(f"<tr><td class='n'>{k + 1}</td><td>{sw(a)} &#8594; {sw(b)}</td>"
                    f"<td class='n muted'>{prints[0]['bands'][k]['model']:.0f}</td>{''.join(cells)}</tr>")
    views = "".join(f"<figure><figcaption>Print {p['number']}: {html.escape(p['label'])} &middot; {html.escape(p['file'])}<br>"
                    f"<span class='muted'>{html.escape(p['info']['time'])} &middot; {html.escape(p['info']['grams'])} "
                    f"&middot; {p['number']} mark{'s' if p['number'] > 1 else ''} on the base</span></figcaption>"
                    f"{pt.side_view(p['layout'], p['bands'], colours)}</figure>" for p in prints)
    checks = "".join(
        f"<li>{'&#10003;' if ok else '&#10007; FAIL'} Print {p['number']}: {html.escape(name)}"
        f"{' <span class=muted>(' + html.escape(d) + ')</span>' if d else ''}</li>"
        for p in prints for name, ok, d in p["checks"])
    page = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Purge ladder</title>
<style>
:root{{--bg:#fff;--fg:#1b1b1b;--muted:#666;--line:#ddd;--accent:#e05a00;--card:#f6f6f4}}
@media (prefers-color-scheme:dark){{:root{{--bg:#151515;--fg:#eee;--muted:#9a9a9a;--line:#333;--accent:#ff8a3d;--card:#1f1f1f}}}}
body{{background:var(--bg);color:var(--fg);font:15px/1.5 -apple-system,system-ui,sans-serif;margin:0 auto;max-width:1000px;padding:16px}}
h1{{margin:.2em 0}} h2{{margin-top:1.6em}} .muted{{color:var(--muted)}}
table{{border-collapse:collapse;width:100%}} td,th{{border-bottom:1px solid var(--line);padding:6px 8px;text-align:left;vertical-align:top}}
.n{{text-align:right;font-variant-numeric:tabular-nums}} .v{{font-variant-numeric:tabular-nums;font-weight:600}}
.pick label{{margin-right:10px;white-space:nowrap}} .sw{{display:inline-block;width:14px;height:14px;border:1px solid var(--line);border-radius:3px;margin-right:4px;vertical-align:-2px}}
.views{{display:flex;flex-wrap:wrap;gap:16px}} figure{{margin:0;background:var(--card);padding:10px;border-radius:8px}}
.side .seam{{stroke:var(--fg);stroke-width:.6;stroke-dasharray:2 2}} .side .lbl{{fill:var(--fg);font-size:10px}} .side .edge{{fill:none;stroke:var(--line)}}
pre{{background:var(--card);padding:10px;border-radius:8px;white-space:pre-wrap;word-break:break-all}}
.scroll{{overflow-x:auto}} button{{font:inherit;padding:4px 12px}}
</style></head><body>
<h1>Purge ladder{f" &middot; tips {tips['number']} ({html.escape(tips['name'])})" if tips else ""}</h1>
<p class="muted">{len(prints)} prints &middot; {len(chain)} colour changes each &middot; same bands in the same order in every print</p>
{f"<p><b>Tips:</b> MMU Auto-Tune tip setting {tips['number']} ({html.escape(tips['name'])}): {html.escape(tips['text'])}, on every slot tested. Its readings hold for prints with these tips.</p>" if tips else ""}
<h2>How to read it</h2>
<ol>
<li>Each tube's base has 1, 2 or 3 raised marks on its ends: that's its print number below.</li>
<li>Bands go bottom to top in the order of the table. Every change was purged on the tower exactly as in a normal print, with the purge shown.</li>
<li>Look at the bottom of each band, just above the seam, in daylight. <b>Sharp</b>: its own colour right from the seam, same as the band's top. <b>Tint</b>: any of the old colour in the first layers, however faint.</li>
<li>Mark every band below. The command at the bottom fills in as you go; run it (or send it to me) to record the results.</li>
</ol>
<div class="scroll"><table><tr><th class="n">#</th><th>Change (slot &#8594; slot)</th><th class="n">Model</th>{head}</tr>{"".join(rows)}</table></div>
<h2>Record the results</h2>
<p id="left" class="muted"></p>
<pre id="cmd"></pre><button id="copy" type="button">Copy</button>
<h2>The prints</h2><div class="views">{views}</div>
<h2>Checks on the sliced G-code</h2><ul>{checks}</ul>
<p class="muted">Purge per change is counted from the G-code: from the start of the tower purge after the load until the tube starts, which includes the tower layer finished in the new colour, as in any print.</p>
<script>
const KEY = "purge-ladder-" + {json.dumps(stamp)};
const picks = [...document.querySelectorAll(".pick")];
function load() {{ try {{ return JSON.parse(localStorage.getItem(KEY) || "{{}}"); }} catch (e) {{ return {{}}; }} }}
function save(s) {{ try {{ localStorage.setItem(KEY, JSON.stringify(s)); }} catch (e) {{}} }}
function update() {{
  const s = {{}}, sharp = {{}}, tint = {{}}; let left = 0;
  for (const p of picks) {{
    const r = p.querySelector("input:checked"), lv = p.dataset.level, pr = p.dataset.pair;
    if (!r) {{ left++; continue; }}
    s[lv + "_" + pr] = r.value;
    (r.value === "sharp" ? sharp : tint)[lv] = ((r.value === "sharp" ? sharp : tint)[lv] || []).concat(pr);
  }}
  save(s);
  let cmd = "python3 -I tools/calibrate.py " + {json.dumps(str(data_path))};
  for (const lv of Object.keys(sharp)) cmd += " --sharp " + lv + "=" + sharp[lv].join(",");
  for (const lv of Object.keys(tint)) cmd += " --tint " + lv + "=" + tint[lv].join(",");
  document.getElementById("cmd").textContent = cmd;
  document.getElementById("left").textContent = left ? left + " bands not marked yet (a print you haven't read can stay blank)" : "Every band marked.";
}}
const saved = load();
for (const p of picks) {{
  const v = saved[p.dataset.level + "_" + p.dataset.pair];
  if (v) {{ const r = p.querySelector("input[value=" + v + "]"); if (r) r.checked = true; }}
  p.addEventListener("change", update);
}}
document.getElementById("copy").addEventListener("click", () => {{
  try {{ navigator.clipboard.writeText(document.getElementById("cmd").textContent); }} catch (e) {{}}
}});
update();
</script>
</body></html>"""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(page)


# --- main ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("template", nargs="?",
                    help="PrusaSlicer 3.0 project to take the printer, filaments and slot colours from "
                         "(default: the project open in PrusaSlicer, from its autosave)")
    ap.add_argument("--slots", help="test every change among these slots, e.g. 1234 (default: every slot "
                                    "of the most common filament type)")
    ap.add_argument("--pairs", help="test these changes, e.g. 12,32,42 (from slot, to slot)")
    ap.add_argument("--levels", default="100,80,60", help="purge per print, %% of the colour model (default 100,80,60)")
    ap.add_argument("--above", type=float, metavar="MM3",
                    help=f"test only the changes whose colour-model purge is above this (default {ABOVE:g} unless "
                         "--pairs or --fixed is given: the changes near the measured floor of 95 have little to "
                         "save; 0 tests them all)")
    ap.add_argument("--fixed", type=int, metavar="MM3",
                    help="instead: one print with this purge on every change (65 = Prusa's own Core One PLA purge)")
    ap.add_argument("--name", help="file name start (default purge_ladder, with _tips<N> for --tips N; "
                                   "purge_fixed<MM3> with --fixed)")
    ap.add_argument("--tips", type=int, choices=range(4), default=0,
                    help="MMU Auto-Tune tip setting for the slots tested: 0 community (default), 1 Prusa, "
                         "2 community + 5 s cool-down, 3 community with stamping 45")
    ap.add_argument("-d", "--out-dir", default=str(ROOT / "out"))
    ap.add_argument("--slicer", help="PrusaSlicer 3.0 executable")
    args = ap.parse_args()

    try:
        levels = [int(x) for x in args.levels.split(",") if x.strip()]
    except ValueError:
        sys.exit("--levels: whole percentages, e.g. 100,75,50")
    if not levels or len(levels) > MAX_LEVELS or len(set(levels)) != len(levels) or min(levels) < 10 or max(levels) > 300:
        sys.exit(f"--levels: 1 to {MAX_LEVELS} different values from 10 to 300")
    if args.fixed is not None:
        if not 15 <= args.fixed <= 1000:
            sys.exit("--fixed: a purge from 15 to 1000 mm3")
        specs = [{"key": f"{args.fixed}mm3", "label": f"{args.fixed} mm³ every change", "level": None, "fixed": args.fixed}]
    else:
        specs = [{"key": str(lv), "label": f"{lv} %", "level": lv, "fixed": None} for lv in levels]

    slicer = mx.find_slicer(args.slicer)
    if not slicer or not Path(slicer).exists():
        sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH or set $PRUSASLICER")
    if args.template:
        template = Path(args.template)
    else:
        found = current_project()
        if not found:
            sys.exit("no PrusaSlicer 3.0 autosave found: open your project in PrusaSlicer, or give the project file")
        src, profile = found
        template = Path(tempfile.mkdtemp(prefix="ladder_")) / "current_project.3mf"
        shutil.copy2(src, template)   # a copy, so an autosave during the run can't change it
        print(f"project open in PrusaSlicer: {src.name}, saved {datetime.datetime.fromtimestamp(src.stat().st_mtime):%Y-%m-%d %H:%M}"
              + (f" (printer selected: {profile})" if profile else ""))
    with zipfile.ZipFile(template) as zi:
        proj = json.loads(zi.read(pt.PROJECT_JSON))
    container = proj["config_containers"][0]
    flat = mx.flat_config(container["configuration"], container)
    _, params = mx.goal_params(container["configuration"])
    goal = mx.Goal(baseline=False)  # levels are shares of the colour model
    nozzle, nozzle_why = goal.nozzle(flat, params)
    dia = float((flat.get("nozzle_diameter") or [0.4])[0])
    print(f"nozzle: {nozzle} {dia:g} mm ({nozzle_why})")
    model, n = goal.matrix(flat, dict(params, strength=100))
    colours = [str(c).upper() for c in (flat.get("extruder_colour") or [])]
    types = [str(x) for x in (flat.get("filament_type") or [])]
    if args.pairs:
        pairs = [(int(p.strip()[0]), int(p.strip()[1])) for p in args.pairs.split(",") if len(p.strip()) == 2]
    else:
        if args.slots:
            s = [int(c) for c in args.slots]
        else:
            s = default_slots(types[:n])
            print(f"slots: {''.join(map(str, s))} (every {types[s[0] - 1]} slot; --slots to choose)")
        pairs = [(a, b) for a in s for b in s if a != b]
    if not pairs or any(a == b for a, b in pairs):
        sys.exit("no valid changes to test")
    tested = sorted({x for pr in pairs for x in pr})
    defaults = [x for x in tested if x - 1 < len(colours) and colours[x - 1] in placeholder_colours()]
    if len(defaults) >= 2:
        sys.exit(f"slots {', '.join(map(str, defaults))} still have PrusaSlicer's default colours: the ladder tests the "
                 "colours you set, so set each slot's colour to the filament loaded in PrusaSlicer, then run this again")
    prefix = args.name or (f"purge_fixed{args.fixed}" if args.fixed is not None else
                           "purge_ladder" + (f"_tips{args.tips}" if args.tips else ""))
    for a, b in pairs:
        if max(a, b) > n:
            sys.exit(f"slot {max(a, b)} is not in this project ({n} slots)")
    if args.above is None:
        args.above = 0.0 if args.pairs or args.fixed is not None else ABOVE
    if args.above:
        kept = [(a, b) for a, b in pairs if model[(a - 1) * n + b - 1] > args.above]
        print(f"--above {args.above:g}: testing {len(kept)} of {len(pairs)} changes "
              f"({', '.join(f'{a}{b}' for a, b in pairs if (a, b) not in kept) or 'none'} left out)")
        pairs = kept
        if not pairs:
            sys.exit("no change is above that purge")
    fill = fillers(pairs, model, n) if args.above else []
    if fill:
        print(f"filler changes to chain them, purged at the full colour model in every print and not read: "
              f"{', '.join(f'{a}{b}' for a, b in fill)}")
    tested_set = set(pairs)
    chain = pt.euler_order(pairs + fill)
    colours, types = flat.get("extruder_colour") or [], flat.get("filament_type") or []
    for a, b in chain:
        if max(a, b) > n:
            sys.exit(f"slot {max(a, b)} is not in this project ({n} slots)")
        if types and types[a - 1] != types[b - 1]:
            print(f"warning: change {a}>{b} is {types[a - 1]} -> {types[b - 1]}; the ladder is meant for one material")
    tested = sorted({x for pair in chain for x in pair})
    tips = goal.tips(args.tips)
    built, _, _ = goal.build(flat, dict(params, tip_step=args.tips))
    filament = {key: {slot: v for slot, v in built[key].items() if slot in tested}
                for key in TIP_KEYS if key in built}
    filament = {k: v for k, v in filament.items() if v}
    print(f"tips {tips['number']} ({tips['name']}): {tips['text']}")
    minimum = flat.get(mx.MIN_PURGE) or []
    dia = flat.get("filament_diameter") or [1.75] * n
    areas = [math.pi * (d / 2) ** 2 for d in dia]
    bed_pts = flat.get("bed_shape") or [[0, 0], [250, 0], [250, 220], [0, 220]]
    bed = (min(p[0] for p in bed_pts), min(p[1] for p in bed_pts), max(p[0] for p in bed_pts), max(p[1] for p in bed_pts))
    beds = container.get("beds") or [{}]
    offset = (beds[0].get("position_x", 0.0), beds[0].get("position_y", 0.0))
    cx, cy = (bed[0] + bed[2]) / 2, (bed[1] + bed[3]) / 2
    rect = (cx - pt.SIDE / 2, cy - pt.SIDE / 2, cx + pt.SIDE / 2, cy + pt.SIDE / 2)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    prints, ok_all = [], True
    for number, spec in enumerate(specs, 1):
        level = spec["level"]
        matrix = []
        for a in range(1, n + 1):
            for b in range(1, n + 1):
                v = 0.0 if a == b else (float(spec["fixed"]) if spec["fixed"] is not None
                                        else math.ceil(model[(a - 1) * n + b - 1] * level / 100 - 1e-9))
                if a != b and fill and (a, b) not in tested_set:
                    v = math.ceil(model[(a - 1) * n + b - 1] - 1e-9)   # filler: full model, never read
                if a != b and b - 1 < len(minimum) and minimum[b - 1]:
                    v = max(v, math.ceil(minimum[b - 1]))   # the slicer never purges less than this
                matrix.append(v)
        bands = [dict({"pair": [a, b], "model": model[(a - 1) * n + b - 1], "purge": matrix[(a - 1) * n + b - 1]},
                      **({"filler": True} if (a, b) not in tested_set else {})) for a, b in chain]
        out = out_dir / (f"{prefix}.3mf" if len(specs) == 1 and spec["fixed"] is not None else f"{prefix}-{spec['key']}.3mf")
        name = f"{prefix.replace('_', ' ')} {spec['label']} (print {number})"
        first, step, heights, prev = None, 38.0, None, None
        with tempfile.TemporaryDirectory() as work:
            work = Path(work)
            for _ in range(6):
                heights = [layers_for(b["model"], b["purge"], b["purge"] + 30 if first is None else first[k], step)
                           for k, b in enumerate(bands)]
                if heights == prev:
                    break
                layout, lines, moves, changes, wipes, stray = slice_level(
                    slicer, template, out, chain, heights, number, matrix, rect, offset, areas, work, name, filament)
                readings = pt.band_readings(moves, changes, wipes, rect)[:len(bands)]
                if len(readings) != len(bands) or any(not r["layers"] for r in readings):
                    sys.exit(f"print {number}: expected {len(bands)} read bands in the slice")
                first = [r["layers"][0]["reading"] for r in readings]
                steps = [q["reading"] - p["reading"] for r in readings for p, q in zip(r["layers"][1:], r["layers"][2:])]
                step = sorted(steps)[len(steps) // 2] if steps else step
                prev = heights
            else:
                sys.exit(f"print {number}: band heights did not settle")
        checks, info = verify(out, template, lines, moves, changes, wipes, stray, layout, chain, bands, number, rect, bed)
        for b, r, rd in zip(bands, info["real"], info["readings"]):
            b["printed"] = round(r, 1)
            b["layers"] = len(rd["layers"])
            b["top"] = round(rd["layers"][-1]["reading"], 1)
        prints.append({"number": number, "key": spec["key"], "label": spec["label"], "level": level,
                       "fixed": spec["fixed"], "file": out.name, "layout": layout, "bands": bands,
                       "checks": checks, "info": info})
        ok_all &= all(ok for _, ok, _ in checks)
        print(f"print {number}: {out}  {spec['label']}  {info['height']:.1f} mm tall, {info['time']}, {info['grams']}")
        for name_, ok, detail in checks:
            print(("  PASS " if ok else "  FAIL ") + name_ + (f"  ({detail})" if detail else ""))

    data_path = out_dir / f"{prefix}.json"
    data = {"version": 1, "ladder": True, "made": datetime.datetime.now().isoformat(timespec="seconds"),
            "template": template.name, "tips": tips, "nozzle": nozzle,
            "diameter": (flat.get("nozzle_diameter") or [None])[0],
            "printer": flat.get("printer_model") or "", "purging": flat.get("multimaterial_purging") or 80,
            "slots": pt.slot_filaments(flat),
            "prints": [{"number": p["number"], "key": p["key"], "label": p["label"], "level": p["level"],
                        "fixed": p["fixed"], "file": p["file"], "time": p["info"]["time"],
                        "grams": p["info"]["grams"], "bands": p["bands"]} for p in prints]}
    data_path.write_text(json.dumps(data, indent=1) + "\n")
    sheet(out_dir / f"{prefix}.html", prints, chain, colours, types, data_path, data["made"], tips)
    print(f"readings {data_path}\nsheet {out_dir / (prefix + '.html')}")
    sys.exit(0 if ok_all else 1)


if __name__ == "__main__":
    main()
