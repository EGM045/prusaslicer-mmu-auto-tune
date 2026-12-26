# Goal inspector: slices a PrusaSlicer 3.0 project with its print goals off and on and
# writes one self-contained HTML page showing every setting the goals change and what it costs.
"""
Usage:
    python3 -I tools/inspect.py                 # newest autosave in PrusaSlicer3-dev/backup_projects
    python3 -I tools/inspect.py project.3mf     # a saved project
    python3 -I tools/inspect.py --no-slice      # settings only, skip the two test slices
Writes out/inspect.html (or -o PATH). Needs PrusaSlicer 3.0 for slicing (auto-detected,
or pass --slicer PATH / set $PRUSASLICER).
"""
import argparse
import html
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def config_dir():
    if sys.platform == "darwin":
        return Path.home() / "Library/Application Support/PrusaSlicer3-dev"
    if sys.platform.startswith("win"):
        return Path(os.environ.get("APPDATA", Path.home())) / "PrusaSlicer3-dev"
    return Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "PrusaSlicer3-dev"


BACKUPS = config_dir() / "backup_projects"


def find_slicer(given=None):
    """PrusaSlicer 3.0 executable: --slicer, $PRUSASLICER, or the newest 3.0 app in /Applications."""
    for cand in (given, os.environ.get("PRUSASLICER")):
        if cand:
            return Path(cand).expanduser()
    apps = sorted(Path("/Applications").glob("PrusaSlicer*3.*.app"), reverse=True)
    for app in apps:
        exe = app / "Contents/MacOS/PrusaSlicer"
        if exe.exists():
            return exe
    found = shutil.which("prusa-slicer") or shutil.which("PrusaSlicer")
    return Path(found) if found else None

PROJECT_JSON = "Metadata/PrusaSlicer3_project.json"

# Friendly names and one-line explanations for settings a goal may touch.
LABELS = {
    "purge_into": ("Purge into this colour", "mm³", "What the slicer actually purges when switching TO this slot: the larger of multiplier × base purge and the minimum."),
    "filament_minimal_purge_on_wipe_tower": ("Minimum purge", "mm³", "Floor for every swap into this slot."),
    "filament_purge_multiplier": ("Purge multiplier", "", "Percent of the printer's base purge."),
    "temperature": ("Nozzle temperature", "°C", "Printing temperature after the first layer."),
    "first_layer_temperature": ("First layer temperature", "°C", ""),
    "filament_max_volumetric_speed": ("Max flow", "mm³/s", "Speed cap for this filament."),
    "perimeters": ("Walls", "", "More walls stop dark infill showing through light colours."),
    "external_perimeters_first": ("Outer wall first", "", "Off = outer wall printed last, for a cleaner surface."),
    "filament_cooling_moves": ("Tip cooling moves", "", "Tips setting: in-and-out moves in the cooling tube before unloading."),
    "filament_stamping_distance": ("Tip stamping", "mm", "Tips setting: how far the tip is pushed back toward the nozzle between cooling moves."),
    "filament_ramming_initial_delay": ("Pause before ramming", "s", "Tips setting 2: lets the nozzle cool before the tip forms."),
    "filament_ramming_temperature_delta": ("Ramming temperature change", "°C", ""),
    "wipe_tower_no_sparse_layers": ("Skip empty tower layers", "", "The goal's No sparse layers switch. Off = full-height tower, so the nozzle never drops onto a short tower."),
}


def newest_backup():
    files = sorted(BACKUPS.glob("*.3mf"), key=lambda p: p.stat().st_mtime, reverse=True)
    files = [f for f in files if f.stat().st_size > 0]
    if not files:
        sys.exit(f"No autosave found in {BACKUPS}. Open a project in PrusaSlicer 3.0 first.")
    return files[0]


def show(v):
    if isinstance(v, dict) and "value" in v:
        return f"{v['value']:g}%" if v.get("is_percent") else f"{v['value']:g}"
    if isinstance(v, bool):
        return "on" if v else "off"
    if isinstance(v, float):
        return f"{v:g}"
    return "–" if v is None else str(v)


def pct(v, base):
    if isinstance(v, dict):
        return v["value"] / 100 * base if v.get("is_percent") else float(v["value"])
    return float(v)


def flat_config(cfg):
    out = {}
    for section in ("printer_settings", "print_settings", "filament_settings", "project_settings"):
        out.update(cfg.get(section, {}))
    return out


def slot_base(flat, key, n):
    v = flat.get(key)
    if isinstance(v, list):
        return (v + [None] * n)[:n]
    return [v] * n


def effective_purge(flat, n, slot_over=None):
    base = float(flat.get("multimaterial_purging", 80))
    mult = slot_base(flat, "filament_purge_multiplier", n)
    mini = slot_base(flat, "filament_minimal_purge_on_wipe_tower", n)
    if slot_over:
        for key, arr in (("filament_purge_multiplier", mult), ("filament_minimal_purge_on_wipe_tower", mini)):
            for i, v in enumerate(slot_over.get(key) or []):
                if v is not None and i < n:
                    arr[i] = v
    return [max(pct(m, base), float(mn or 0)) for m, mn in zip(mult, mini)]


def write_variant(src, dst, keep_goals):
    with zipfile.ZipFile(src) as zin, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
        for item in zin.infolist():
            data = zin.read(item.filename)
            if item.filename == PROJECT_JSON:
                d = json.loads(data)
                cfg = d["config_containers"][0]["configuration"]
                cfg.setdefault("printer_settings", {})["binary_gcode"] = False
                if not keep_goals:
                    cfg.pop("macro_overrides", None)
                data = json.dumps(d).encode()
            zout.writestr(item, data)


def slice_gcode(project, workdir, keep_goals, slicer):
    tag = "on" if keep_goals else "off"
    proj = workdir / f"{tag}.3mf"
    out = workdir / f"{tag}.gcode"
    write_variant(project, proj, keep_goals)
    r = subprocess.run([str(slicer), "--export-gcode", "-o", str(out), str(proj)],
                       capture_output=True, text=True, timeout=600)
    if not out.exists():
        sys.exit(f"Slicing ({tag}) failed:\n{r.stdout[-1500:]}\n{r.stderr[-1500:]}")
    return out


def header_list(text, key, cast=float):
    m = re.search(r"^; " + re.escape(key) + r" = (.*)$", text, re.M)
    if not m:
        return []
    return [cast(x) for x in re.split(r"[,;]\s*", m.group(1).strip()) if x != ""]


def parse_gcode(path):
    text = path.read_text(errors="ignore")
    diam = header_list(text, "filament_diameter") or [1.75]
    dens = header_list(text, "filament_density") or [1.24]
    grams = header_list(text, "filament used [g]")
    m_tot = re.search(r"^; total filament used \[g\] = ([\d.]+)", text, re.M)
    m_tow = re.search(r"^; total filament used for wipe tower \[g\] = ([\d.]+)", text, re.M)
    m_time = re.search(r"^; estimated printing time \(normal mode\) = (.*)$", text, re.M)

    def area(t):
        d = diam[t] if t < len(diam) else diam[0]
        return math.pi * d * d / 4

    def dens_of(t):
        return dens[t] if t < len(dens) else dens[0]

    changes, cur, z, state, chg = [], None, 0.0, None, None
    # After END the new filament prints the layer's own tower lines before the part;
    # PrusaSlicer counts them as purge (WipeTower save_on_last_wipe / generate), so they
    # are added to the change's purge until the first line of another type.
    tail, tail_type = None, None
    e_re = re.compile(r"\bE(-?[\d.]+)")
    for line in text.splitlines():
        if tail is not None:
            if line.startswith(";TYPE:"):
                tail_type = line[6:].strip()
                if tail_type not in ("Wipe tower", "Custom"):
                    tail = None
            elif line.startswith("; CP TOOLCHANGE START"):
                tail = None
            elif tail_type == "Wipe tower" and line.startswith("G1"):
                m = e_re.search(line)
                if m and float(m.group(1)) > 0:
                    tail["tower_mm"] += float(m.group(1))
        if line.startswith(";Z:"):
            z = float(line[3:])
        elif line.startswith("; CP TOOLCHANGE START"):
            chg = {"from": cur, "to": None, "z": z, "ram_mm": 0.0, "load_mm": 0.0, "purge_mm": 0.0,
                   "tower_mm": 0.0, "retracted": False}
            state = None
        elif chg is not None and line.startswith("; CP TOOLCHANGE UNLOAD"):
            state = "unload"
        elif chg is not None and line.startswith("; CP TOOLCHANGE LOAD"):
            state = "load"
        elif chg is not None and line.startswith("; CP TOOLCHANGE WIPE"):
            state = "wipe"
        elif chg is not None and line.startswith("; CP TOOLCHANGE END"):
            if chg["to"] is not None:
                changes.append(chg)
                tail, tail_type = chg, None
            chg, state = None, None
        elif re.match(r"^T\d+\s*$", line):
            t = int(line[1:])
            if chg is not None:
                chg["to"] = t
                state = None
            cur = t
        elif chg is not None and state and line.startswith("G1"):
            m = e_re.search(line)
            if not m:
                continue
            e = float(m.group(1))
            if state == "unload":
                # Ramming = extrusion before the first retraction; the in-and-out
                # cooling moves after it stay inside the cooling tube.
                if e < 0:
                    chg["retracted"] = True
                elif not chg["retracted"]:
                    chg["ram_mm"] += e
            elif state == "load" and e > 0:
                chg["load_mm"] += e
            elif state == "wipe" and e > 0:
                chg["purge_mm"] += e
    for c in changes:
        old = c["from"] if c["from"] is not None else c["to"]
        c["ram_mm3"] = c["ram_mm"] * area(old)
        c["load_mm3"] = c["load_mm"] * area(c["to"])
        # Purge before the part: purge lines plus the tower lines right after END.
        c["purge_mm3"] = (c["purge_mm"] + c["tower_mm"]) * area(c["to"])
        c["purge_g"] = c["purge_mm3"] / 1000 * dens_of(c["to"])
        c["load_g"] = c["load_mm3"] / 1000 * dens_of(c["to"])
        c["ram_g"] = c["ram_mm3"] / 1000 * dens_of(old)
    return {
        "grams": grams,
        "total_g": float(m_tot.group(1)) if m_tot else None,
        "tower_g": float(m_tow.group(1)) if m_tow else None,
        "time": m_time.group(1).strip() if m_time else "?",
        "changes": changes,
    }


def time_minutes(s):
    mins = 0
    for val, unit in re.findall(r"(\d+)([dhms])", s or ""):
        mins += int(val) * {"d": 1440, "h": 60, "m": 1, "s": 1 / 60}[unit]
    return mins


# ---------------------------------------------------------------- HTML
CSS = """
:root{color-scheme:light;--bg:#fcfcfb;--card:#ffffff;--line:#e4e3df;--ink:#0b0b0b;--ink2:#52514e;--ink3:#8a8984;
--off:#a3a29c;--on:#2a78d6;--hi:#e8f1fc;--swatch-ring:#0b0b0b33}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){color-scheme:dark;--bg:#1a1a19;--card:#232322;--line:#3a3936;
--ink:#f0efec;--ink2:#c3c2b7;--ink3:#8f8e86;--off:#6f6e68;--on:#3987e5;--hi:#1f3350;--swatch-ring:#ffffff40}}
:root[data-theme="dark"]{color-scheme:dark;--bg:#1a1a19;--card:#232322;--line:#3a3936;--ink:#f0efec;--ink2:#c3c2b7;--ink3:#8f8e86;
--off:#6f6e68;--on:#3987e5;--hi:#1f3350;--swatch-ring:#ffffff40}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
main{max-width:1000px;margin:0 auto;padding:24px 16px 64px}
h1{font-size:24px;margin:0 0 4px}h2{font-size:18px;margin:32px 0 6px}p.sub{color:var(--ink2);margin:0 0 4px}
.note{color:var(--ink2);font-size:14px;margin:4px 0 12px}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:12px;margin-top:20px}
.tile{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:12px 14px}
.tile .k{color:var(--ink2);font-size:13px}.tile .v{font-size:22px;font-weight:600;margin-top:2px}
.tile .d{font-size:13px;color:var(--ink2)}
.wrap{overflow-x:auto;background:var(--card);border:1px solid var(--line);border-radius:10px}
table{border-collapse:collapse;width:100%;font-size:14px}
th,td{padding:8px 10px;border-bottom:1px solid var(--line);text-align:left;vertical-align:top;white-space:nowrap}
th{color:var(--ink2);font-weight:600}tr:last-child td{border-bottom:none}
td.why{white-space:normal;color:var(--ink2);font-size:13px;min-width:220px}
td.chg{background:var(--hi);font-weight:600}td.same{color:var(--ink3)}
.arrow{color:var(--ink3);font-weight:400;margin:0 4px}
.sw{display:inline-block;width:12px;height:12px;border-radius:3px;box-shadow:0 0 0 1px var(--swatch-ring);vertical-align:-1px;margin-right:6px}
.legend{display:flex;gap:16px;font-size:13px;color:var(--ink2);margin:6px 0}
.legend i{display:inline-block;width:12px;height:12px;border-radius:3px;margin-right:6px;vertical-align:-1px}
.chart{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:8px 8px 4px;position:relative}
svg text{fill:var(--ink2);font-size:11px}svg .grid{stroke:var(--line)}
#tip{position:fixed;pointer-events:none;background:var(--card);border:1px solid var(--line);border-radius:8px;padding:6px 9px;
font-size:13px;box-shadow:0 4px 14px #0003;display:none;z-index:5;color:var(--ink)}
.params{display:flex;flex-wrap:wrap;gap:8px;margin-top:8px}
.chip{border:1px solid var(--line);background:var(--card);border-radius:99px;padding:2px 10px;font-size:13px;color:var(--ink2)}
.chip b{color:var(--ink)}
"""


def sw(colour):
    return f'<span class="sw" style="background:{html.escape(colour)}"></span>'


def slot_label(i, colours, types):
    c = colours[i] if i < len(colours) else "#888"
    t = types[i] if i < len(types) else ""
    return f"{sw(c)}Slot {i + 1} <span style='color:var(--ink3)'>{html.escape(str(t))}</span>"


def chart_changes(off, on, colours):
    """Grouped bars: purge per colour change, Prusa default vs goal."""
    n = max(len(off), len(on))
    if n == 0:
        return "<p class='note'>No colour changes in this print.</p>"
    vmax = max([c["purge_mm3"] for c in off + on] + [1])
    step = 50 if vmax <= 400 else 100
    top = math.ceil(vmax / step) * step
    W, H, L, B, T = max(640, 34 * n + 60), 260, 48, 46, 12
    pw, ph = W - L - 8, H - B - T
    gw = pw / n
    bw = min(12, gw / 2 - 3)
    parts = [f'<svg viewBox="0 0 {W} {H}" width="100%" role="img" aria-label="Purge per colour change">']
    for v in range(0, top + 1, step):
        y = T + ph - v / top * ph
        parts.append(f'<line class="grid" x1="{L}" x2="{W - 8}" y1="{y:.1f}" y2="{y:.1f}"/>')
        parts.append(f'<text x="{L - 6}" y="{y + 4:.1f}" text-anchor="end">{v}</text>')
    parts.append(f'<text x="12" y="{T + ph / 2}" transform="rotate(-90 12 {T + ph / 2})" text-anchor="middle">mm³</text>')
    for i in range(n):
        cx = L + gw * i + gw / 2
        ref = on[i] if i < len(on) else off[i]
        for k, (series, cls) in enumerate(((off, "off"), (on, "on"))):
            if i >= len(series):
                continue
            c = series[i]
            h = c["purge_mm3"] / top * ph
            x = cx - bw - 1 if k == 0 else cx + 1
            y = T + ph - h
            r = min(4, bw / 2, h)
            # bar with rounded top, square base
            d = (f"M{x:.1f},{T + ph:.1f} V{y + r:.1f} Q{x:.1f},{y:.1f} {x + r:.1f},{y:.1f} "
                 f"H{x + bw - r:.1f} Q{x + bw:.1f},{y:.1f} {x + bw:.1f},{y + r:.1f} V{T + ph:.1f} Z")
            tip = (f"Change {i + 1} at Z {c['z']:g} mm: slot {c['from'] + 1 if c['from'] is not None else '?'} → slot {c['to'] + 1}<br>"
                   f"{'Prusa default' if cls == 'off' else 'With goal'}: <b>{c['purge_mm3']:.0f} mm³</b> purge ({c['purge_g']:.2f} g)"
                   )
            parts.append(f'<path d="{d}" fill="var(--{cls})" data-tip="{html.escape(tip)}"/>')
        # from -> to swatches under the group
        fy = T + ph + 8
        fc = colours[ref["from"]] if ref["from"] is not None and ref["from"] < len(colours) else "#888"
        tc = colours[ref["to"]] if ref["to"] < len(colours) else "#888"
        parts.append(f'<rect x="{cx - 9:.1f}" y="{fy}" width="8" height="8" rx="2" fill="{fc}" stroke="var(--swatch-ring)"/>')
        parts.append(f'<rect x="{cx + 1:.1f}" y="{fy}" width="8" height="8" rx="2" fill="{tc}" stroke="var(--swatch-ring)"/>')
        parts.append(f'<text x="{cx:.1f}" y="{fy + 22}" text-anchor="middle">{i + 1}</text>')
    parts.append("</svg>")
    return "".join(parts)


def build_html(project, d, slices):
    cfg = d["config_containers"][0]["configuration"]
    flat = flat_config(cfg)
    colours = flat.get("extruder_colour") or []
    n = len(colours)
    types = slot_base(flat, "filament_type", n)
    goals = cfg.get("macro_overrides") or {}
    names = [Path(v.get("source", {}).get("filepath", "")).name for o in d.get("objects", []) for v in o.get("volumes", [])]
    title = ", ".join(x for x in names if x) or project.name

    off, on = (slices or {}).get("off"), (slices or {}).get("on")
    used = list(range(n))
    if on and on["grams"]:
        used = [i for i, g in enumerate(on["grams"]) if g > 0] or used

    out = [f"<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
           f"<title>Goal Inspector</title><style>{CSS}</style></head><body><main>"]
    out.append(f"<h1>Goal Inspector</h1><p class='sub'>{html.escape(title)}</p>")
    out.append(f"<p class='note'>Project: {html.escape(str(project))}</p>")
    if not goals:
        out.append("<p class='note'><b>No print goal is switched on in this project.</b> Turn one on in Print Goals and run this again.</p>")

    # ---- summary tiles
    if off and on:
        def tile(k, a, b, unit, fmt="{:.2f}"):
            delta = b - a
            sign = "+" if delta >= 0 else "−"
            return (f"<div class='tile'><div class='k'>{k}</div><div class='v'>{fmt.format(b)} {unit}</div>"
                    f"<div class='d'>Prusa default {fmt.format(a)} {unit} · {sign}{fmt.format(abs(delta))}</div></div>")
        out.append("<div class='tiles'>")
        out.append(tile("Wipe tower", off["tower_g"] or 0, on["tower_g"] or 0, "g"))
        out.append(tile("Total filament", off["total_g"] or 0, on["total_g"] or 0, "g"))
        tm_off, tm_on = time_minutes(off["time"]), time_minutes(on["time"])
        out.append(f"<div class='tile'><div class='k'>Print time</div><div class='v'>{html.escape(on['time'])}</div>"
                   f"<div class='d'>Prusa default {html.escape(off['time'])} · {'+' if tm_on >= tm_off else '−'}{abs(tm_on - tm_off):.0f} min</div></div>")
        out.append(f"<div class='tile'><div class='k'>Colour changes</div><div class='v'>{len(on['changes'])}</div>"
                   f"<div class='d'>Prusa default {len(off['changes'])}</div></div>")
        out.append("</div>")
        out.append("<p class='note'>Both numbers come from slicing this exact project twice with the PrusaSlicer 3.0 engine: once with the goals removed (Prusa default) and once as you have it.</p>")

    # ---- per goal: params + settings table
    for gid, g in goals.items():
        out.append(f"<h2>{html.escape(g.get('name', gid))}: what it changes</h2>")
        params = g.get("params") or {}
        if params:
            out.append("<div class='params'>" + "".join(
                f"<span class='chip'>{html.escape(p.get('label', k))}: <b>{html.escape(show(p.get('value')))}</b></span>"
                for k, p in params.items()) + "</div>")
        so = g.get("slot_overrides") or {}
        rows = []
        if "filament_purge_multiplier" in so or "filament_minimal_purge_on_wipe_tower" in so:
            rows.append(("purge_into", effective_purge(flat, n), effective_purge(flat, n, so)))
        for key, vals in so.items():
            base = slot_base(flat, key, n)
            goal = [(vals[i] if i < len(vals) else None) for i in range(n)]
            rows.append((key, base, [goal[i] if goal[i] is not None else None for i in range(n)]))
        order = list(LABELS)
        rows.sort(key=lambda r: order.index(r[0]) if r[0] in order else len(order))
        out.append("<div class='legend'><span><i style='background:var(--hi)'></i>changed by the goal</span><span>grey = left as your profile has it</span></div>")
        out.append("<div class='wrap'><table><thead><tr><th>Setting</th>" +
                   "".join(f"<th>{slot_label(i, colours, types)}</th>" for i in used) + "<th>Why</th></tr></thead><tbody>")
        for key, base, goal in rows:
            label, unit, why = LABELS.get(key, (key, "", ""))
            cells = []
            for i in used:
                b, gv = base[i], goal[i]
                if key == "purge_into":
                    same = abs(b - gv) < 0.5
                    txt = f"{b:.0f}<span class='arrow'>→</span>{gv:.0f}" if not same else f"{b:.0f}"
                else:
                    same = gv is None or show(gv) == show(b)
                    txt = show(b) if same else f"{html.escape(show(b))}<span class='arrow'>→</span>{html.escape(show(gv))}"
                cells.append(f"<td class='{'same' if same else 'chg'}'>{txt}</td>")
            out.append(f"<tr><td>{html.escape(label)}{(' (' + unit + ')') if unit else ''}</td>{''.join(cells)}<td class='why'>{html.escape(why)}</td></tr>")
        for key, v in (g.get("overrides") or {}).items():
            label, unit, why = LABELS.get(key, (key, "", ""))
            b = flat.get(key)
            same = show(b) == show(v)
            txt = show(v) if same else f"{html.escape(show(b))}<span class='arrow'>→</span>{html.escape(show(v))}"
            out.append(f"<tr><td>{html.escape(label)}</td><td colspan='{len(used)}' class='{'same' if same else 'chg'}'>{txt} (whole print)</td>"
                       f"<td class='why'>{html.escape(why)}</td></tr>")
        out.append("</tbody></table></div>")
        unused = [i for i in range(n) if i not in used]
        if unused:
            out.append("<p class='note'>Not used in this print: " + ", ".join(slot_label(i, colours, types) for i in unused) + ".</p>")

    # ---- purge per change chart
    if off and on:
        out.append("<h2>Purge at each colour change</h2>")
        out.append("<p class='note'>Measured from the sliced G-code: the purge the tower prints after each swap to clear the old colour. "
                   "Loading the new filament and forming the old tip happen at every swap too, but the goal doesn't change them. "
                   "Swatches under each pair show from → to. Hover a bar for details. "
                   "Measured purge can differ a little from the setting above, because the tower fills whole lines.</p>")
        out.append("<div class='legend'><span><i style='background:var(--off)'></i>Prusa default</span><span><i style='background:var(--on)'></i>With goal</span></div>")
        out.append(f"<div class='chart'>{chart_changes(off['changes'], on['changes'], colours)}</div>")

        # ---- pair table
        pairs = {}
        for tag, s in (("off", off), ("on", on)):
            for c in s["changes"]:
                p = pairs.setdefault((c["from"], c["to"]), {"off": [], "on": []})
                p[tag].append(c)
        out.append("<h2>By colour pair</h2><div class='wrap'><table><thead><tr><th>From → to</th><th>Times</th>"
                   "<th>Purge each, Prusa default</th><th>Purge each, with goal</th><th>Extra for this pair</th></tr></thead><tbody>")
        for (a, b), p in sorted(pairs.items(), key=lambda kv: -sum(c["purge_g"] for c in kv[1]["on"])):
            def avg(lst, k):
                return sum(c[k] for c in lst) / len(lst) if lst else 0
            extra = sum(c["purge_g"] for c in p["on"]) - sum(c["purge_g"] for c in p["off"])
            out.append(f"<tr><td>{sw(colours[a]) if a is not None else ''}{'?' if a is None else a + 1} → {sw(colours[b])}{b + 1}</td>"
                       f"<td>{max(len(p['on']), len(p['off']))}</td><td>{avg(p['off'], 'purge_mm3'):.0f} mm³</td>"
                       f"<td>{avg(p['on'], 'purge_mm3'):.0f} mm³</td><td>{'+' if extra >= 0 else '−'}{abs(extra):.2f} g</td></tr>")
        out.append("</tbody></table></div>")

        # ---- where the tower goes
        po = sum(c["purge_g"] for c in off["changes"])
        pn = sum(c["purge_g"] for c in on["changes"])
        ro, rn = max(0.0, (off["tower_g"] or 0) - po), max(0.0, (on["tower_g"] or 0) - pn)
        out.append("<h2>Where the tower filament goes</h2><div class='wrap'><table><thead><tr><th></th><th>Prusa default</th><th>With goal</th><th>What it is</th></tr></thead><tbody>"
                   f"<tr><td>Purge after swaps</td><td>{po:.2f} g</td><td>{pn:.2f} g</td><td class='why'>Clears the old colour out of the nozzle. This is the part the goal tunes.</td></tr>"
                   f"<tr><td>Everything else on the tower</td><td>{ro:.2f} g</td><td>{rn:.2f} g</td><td class='why'>Loading, tip forming, tower walls and the full-height layers. "
                   "Grows a little with the goal because a deeper tower has more wall per layer.</td></tr>"
                   f"<tr><td><b>Tower total</b></td><td><b>{off['tower_g'] or 0:.2f} g</b></td><td><b>{on['tower_g'] or 0:.2f} g</b></td><td class='why'>From the slicer's own G-code totals.</td></tr>"
                   "</tbody></table></div>")

    out.append("<div id='tip'></div><script>"
               "const t=document.getElementById('tip');"
               "document.querySelectorAll('[data-tip]').forEach(el=>{"
               "el.addEventListener('mousemove',e=>{t.innerHTML=el.dataset.tip;t.style.display='block';"
               "const x=Math.min(e.clientX+14,innerWidth-t.offsetWidth-8);t.style.left=x+'px';t.style.top=(e.clientY+14)+'px'});"
               "el.addEventListener('mouseleave',()=>t.style.display='none')});"
               "</script></main></body></html>")
    return "".join(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("project", nargs="?", help="project .3mf (default: newest PrusaSlicer 3.0 autosave)")
    ap.add_argument("-o", "--output", default=str(ROOT / "out" / "inspect.html"))
    ap.add_argument("--no-slice", action="store_true", help="skip the two test slices")
    ap.add_argument("--json", help="also write the parsed numbers here")
    ap.add_argument("--slicer", help="path to the PrusaSlicer 3.0 executable (default: auto-detect or $PRUSASLICER)")
    a = ap.parse_args()

    project = Path(a.project).expanduser() if a.project else newest_backup()
    with zipfile.ZipFile(project) as z:
        d = json.loads(z.read(PROJECT_JSON))

    slices = None
    if not a.no_slice:
        slicer = find_slicer(a.slicer)
        if not slicer or not slicer.exists():
            sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH, set $PRUSASLICER, or use --no-slice.")
        work = Path(tempfile.mkdtemp(prefix="goal-inspect-"))
        try:
            snap = work / "project.3mf"
            shutil.copy2(project, snap)  # the autosave can change while we slice
            slices = {tag: parse_gcode(slice_gcode(snap, work, tag == "on", slicer)) for tag in ("off", "on")}
        finally:
            shutil.rmtree(work, ignore_errors=True)

    out = Path(a.output)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(build_html(project, d, slices))
    if a.json and slices:
        Path(a.json).write_text(json.dumps(slices, indent=1))
    print(f"wrote {out}")
    if slices:
        for tag in ("off", "on"):
            s = slices[tag]
            print(f"  {tag}: tower {s['tower_g']} g, total {s['total_g']} g, {s['time']}, {len(s['changes'])} changes")


if __name__ == "__main__":
    main()
