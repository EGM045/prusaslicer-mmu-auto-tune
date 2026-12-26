# Writes MMU Auto-Tune's purge for every pair of slots into a PrusaSlicer 3.0 project as
# its "Purging volumes" matrix. Print goals cannot set the matrix themselves.
"""
A print goal can only set one purge per loaded slot, so every change into a slot gets the
purge of the worst change into it (white -> black is purged like white -> red). The
project's purge matrix holds one value per pair, and the goal leaves it in charge when it
covers every change (see src/tune.lua).

    python -I tools/matrix.py project.3mf             # writes project-matrix.3mf next to it
    python -I tools/matrix.py project.3mf --slice     # also slices both, compares them and checks
                                                      # every change against its pair's need
    python -I tools/matrix.py project.3mf --in-place  # overwrite the project

Open the written project in PrusaSlicer and slice as usual. Run it again after changing a
slot's colour or the goal's purge strength: the goal raises a slot's purge on its own where
the matrix falls short, but it never lowers a matrix that is too high.

Needs lupa (pip install lupa) to run the plugin's own Lua code. --slice needs PrusaSlicer 3.0
(auto-detected, or --slicer PATH / $PRUSASLICER). Writes out/matrix.html (or -r PATH).
"""
import argparse
import html
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# python -I leaves the script's folder off the import path; purge_check lives next to this file.
sys.path.insert(0, str(Path(__file__).resolve().parent))
SRC = ROOT / "src"
PROJECT_JSON = "Metadata/PrusaSlicer3_project.json"
LOCAL_MEASURED = ROOT / "local/measurements.json"
GOAL_KEY = "io.github.egm045.mmu-auto-tune.mmu_auto_tune"
SECTIONS = ("printer_settings", "print_settings", "filament_settings", "project_settings")
MIN_PURGE = "filament_minimal_purge_on_wipe_tower"
FILAMENT_AREA = 3.14159265 * 0.875 ** 2  # mm2, 1.75 mm filament


def plain(v):
    if isinstance(v, dict) and "value" in v:
        return v["value"]
    if isinstance(v, list):
        return [plain(x) for x in v]
    return v


def flat_config(configuration, container=None):
    """One flat dict of the project's settings. With the config container, also the nozzle
    from the printer's hardware setup (PrusaSlicer 3 keeps nozzle_diameter and
    nozzle_high_flow there and hands them to print goals as per-slot lists)."""
    flat = {}
    for section in SECTIONS:
        flat.update(configuration.get(section, {}))
    flat = {k: plain(v) for k, v in flat.items()}
    if container:
        tools = (((container.get("preset") or {}).get("hw_config") or {}).get("tools") or {})
        tool = tools.get("0") if isinstance(tools, dict) else (tools[0] if tools else None)
        features = (tool or {}).get("features") or {}
        n = len(flat.get("extruder_colour") or []) or 1
        for key in ("nozzle_diameter", "nozzle_high_flow"):
            if key in features and flat.get(key) is None:
                flat[key] = [features[key]] * n
    return flat


class Goal:
    """The plugin's Lua modules from src/, run in lupa."""

    def __init__(self, measured=None, baseline=True):
        """baseline=False: without the built-in readings (src/baseline.lua), the plain colour
        model when nothing is measured; the purge ladder plans its levels from that."""
        try:
            from lupa import LuaRuntime
        except ImportError:
            sys.exit("matrix.py needs lupa to run the plugin's Lua code: pip install lupa")
        self.lua = LuaRuntime(unpack_returned_tuples=True)
        src = str(SRC).replace("\\", "/")
        self.lua.execute(f'package.path = "{src}/?.lua;" .. package.path')
        # require returns the module and its loader data in Lua 5.4+.
        self.tune = self.lua.eval('(require("tune"))')
        self.last_calibration = None
        self.measured = 0
        if not baseline:
            self.lua.execute('(require("measured")).BASELINE = {}')
        if measured:
            data = json.loads(Path(measured).expanduser().read_text())
            entries = data.get("entries", []) if isinstance(data, dict) else data
            self.lua.eval('(require("measured")).set')(self.to_lua_deep(entries))
            self.measured = len(entries)
        self.make_config = self.lua.eval(
            "function(cfg) return {value = function(self, k)"
            " local v = cfg[k]; if v == nil then error('Unknown config key ' .. k) end; return v end} end")

    def to_lua_deep(self, v):
        if isinstance(v, list):
            return self.lua.table_from([self.to_lua_deep(x) for x in v])
        if isinstance(v, dict):
            return self.lua.table_from({k: self.to_lua_deep(x) for k, x in v.items() if x is not None})
        return v

    def to_lua(self, v):
        if isinstance(v, list):
            return self.lua.table_from([self.to_lua(x) for x in v])
        return v

    def config(self, flat):
        return self.make_config(self.lua.table_from({k: self.to_lua(v) for k, v in flat.items() if v is not None}))

    def nozzle(self, flat, params=None):
        """('standard' | 'hf', why): the nozzle the printer profile says."""
        res = self.tune.nozzle_kind(self.config(flat))
        return res[0], res[1]

    def matrix(self, flat, params):
        res = self.tune.matrix(self.config(flat), self.lua.table_from(params))
        flat_list, n = res[0], res[1]
        info = res[2] if len(res) > 2 else None
        self.last_calibration = self.tune.calibration_line(info) if info else None
        return [float(flat_list[i + 1]) for i in range(n * n)], n

    def tips(self, n):
        """The goal's tip setting n: {'number', 'name', 'text', 'values'}."""
        t = self.tune.TIPS[n]
        return {"number": n, "name": t.name, "text": t.text,
                "pla": dict(t["pla"].items()), "other": dict(t["other"].items())}

    def build(self, flat, params):
        what = self.lua.table_from({"purge": True, "tips": True, "safeguards": True})
        out, report, warnings = self.tune.build(self.config(flat), self.lua.table_from(params), what)

        def py(v):
            return {k: py(x) for k, x in v.items()} if hasattr(v, "items") else v

        return py(out), list(py(report).values()), list(py(warnings).values())


# What the goal always runs with (src/tune.lua M.AUTO). Its one switch, No sparse layers, is
# read from the project; settings saved in a project by an older version are ignored.
AUTO = {"strength": 100, "skip": 0, "tip_step": 0, "tower": 1}


def goal_params(configuration):
    layer = configuration.get("macro_overrides", {}).get(GOAL_KEY)
    saved = ((layer or {}).get("params") or {}).get("no_sparse_layers")
    on = (saved.get("value") if isinstance(saved, dict) else saved) == 1
    return (layer or None), dict(AUTO, no_sparse_layers=on)


def apply(project, goal):
    """Write the matrix into every configuration of the project. Returns one summary per configuration."""
    summaries = []
    for container in project["config_containers"]:
        configuration = container["configuration"]
        flat = flat_config(configuration, container)
        layer, params = goal_params(configuration)
        matrix, n = goal.matrix(flat, params)
        old = {"matrix": flat.get("wiping_volumes_matrix"), "custom": flat.get("wiping_volumes_use_custom_matrix"),
               "min_purge": None, "mult": None}
        ps = configuration.setdefault("project_settings", {})
        ps["wiping_volumes_matrix"] = matrix
        ps["wiping_volumes_use_custom_matrix"] = True

        report, warnings = [], []
        if layer:
            so = layer.get("slot_overrides", {})
            old["min_purge"] = plain(so.get(MIN_PURGE))
            old["mult"] = plain(so.get("filament_purge_multiplier"))
            # The GUI runs the goal again when the project opens; the command line slices with
            # the stored result, so store what the goal now returns. A slot the goal leaves
            # alone gets its profile value, which is what the slicer would use.
            flat.update({"wiping_volumes_matrix": matrix, "wiping_volumes_use_custom_matrix": True})
            out, report, warnings = goal.build(flat, params)
            new = out.get(MIN_PURGE, {})
            preset = flat.get(MIN_PURGE) or []
            if MIN_PURGE in so:
                current = so[MIN_PURGE]
                for i in range(len(current)):
                    v = new.get(i + 1, preset[i] if i < len(preset) else None)
                    if v is None:
                        continue
                    if isinstance(current[i], dict):
                        current[i] = dict(current[i], value=float(v))
                    else:
                        current[i] = float(v)
        summaries.append({
            "name": container.get("name") or configuration.get("name") or f"configuration {len(summaries) + 1}",
            "n": n, "matrix": matrix, "old": old, "goal": bool(layer), "params": params,
            "colours": flat.get("extruder_colour") or [], "types": flat.get("filament_type") or [],
            "multimaterial_purging": flat.get("multimaterial_purging") or 80,
            "preset_min": flat.get(MIN_PURGE) or [], "report": report, "warnings": warnings,
            "calibration": goal.last_calibration,
        })
    return summaries


def rewrite(src, dst, fn):
    data_in = {}
    with zipfile.ZipFile(src) as zi:
        infos = zi.infolist()
        for it in infos:
            data_in[it.filename] = zi.read(it.filename)
    project = json.loads(data_in[PROJECT_JSON])
    result = fn(project)
    data_in[PROJECT_JSON] = json.dumps(project).encode()
    tmp = Path(str(dst) + ".tmp")
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as zo:
        for it in infos:
            zo.writestr(it, data_in[it.filename])
    os.replace(tmp, dst)
    return result


# --- optional slicing ---------------------------------------------------------------

def find_slicer(given=None):
    for cand in (given, os.environ.get("PRUSASLICER")):
        if cand:
            return Path(cand).expanduser()
    for app in sorted(Path("/Applications").glob("PrusaSlicer*3.*.app"), reverse=True):
        exe = app / "Contents/MacOS/PrusaSlicer"
        if exe.exists():
            return exe
    found = shutil.which("prusa-slicer") or shutil.which("PrusaSlicer")
    return Path(found) if found else None


def slice_stats(slicer, project_path, workdir, label):
    text_copy = workdir / f"{label}.3mf"

    def text_gcode(project):
        for container in project["config_containers"]:
            container["configuration"].setdefault("printer_settings", {})["binary_gcode"] = False

    rewrite(project_path, text_copy, text_gcode)
    gcode = workdir / f"{label}.gcode"
    r = subprocess.run([str(slicer), "--export-gcode", "-o", str(gcode), str(text_copy)],
                       capture_output=True, text=True)
    if r.returncode != 0 or not gcode.exists():
        sys.exit(f"slicing {label} failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    text = gcode.read_text(errors="replace")
    lines = text.split("\n")
    import purge_check  # imports this module, so not at the top
    chs = purge_check.changes(text)
    # Purge before the part: purge lines plus the tower lines the new filament prints
    # right after the change (PrusaSlicer counts both).
    purge = sum(c["wipe_mm3"] + c["after_mm3"] for c in chs) / FILAMENT_AREA
    changes = len(chs)
    tools = set()
    for line in lines:
        m = re.match(r"T(\d+)\s*(;|$)", line)
        if m:
            tools.add(int(m.group(1)) + 1)

    def meta(key):
        for line in lines:
            if line.startswith(f"; {key} ="):
                return line.split("=", 1)[1].strip()
        return "?"

    return {"time": meta("estimated printing time (normal mode)"), "grams": meta("total filament used [g]"),
            "purge_mm3": purge * FILAMENT_AREA, "changes": changes, "slots": sorted(tools)}


# --- report -------------------------------------------------------------------------

def report_html(path, project_path, out_path, summaries, stats):
    esc = html.escape
    parts = []
    for s in summaries:
        n, m, cols = s["n"], s["matrix"], s["colours"]

        def swatch(i):
            c = cols[i] if i < len(cols) and cols[i] else "#888888"
            t = s["types"][i] if i < len(s["types"]) else ""
            return f'<span class="sw" style="background:{esc(c)}"></span>{i + 1} <small>{esc(str(t))}</small>'

        top = max(max(m), 1)
        rows = []
        for a in range(n):
            cells = []
            for b in range(n):
                v = m[a * n + b]
                if a == b:
                    cells.append('<td class="diag">-</td>')
                else:
                    pct = int(round(100 * v / top))
                    cells.append(f'<td style="--p:{pct}%">{v:.0f}</td>')
            rows.append(f"<tr><th>{swatch(a)}</th>{''.join(cells)}</tr>")
        head = "".join(f"<th>{swatch(b)}</th>" for b in range(n))
        before = ""
        if s["old"]["min_purge"] and not s["old"]["custom"]:
            base = float(s["multimaterial_purging"])
            mult = s["old"]["mult"] or [100] * n
            per = []
            for b in range(n):
                mp = s["old"]["min_purge"][b] if b < len(s["old"]["min_purge"]) else None
                mu = mult[b] if b < len(mult) else None
                if mp is None and mu is None:
                    continue
                per.append((b, max(float(mp or 0), float(mu if mu is not None else 100) / 100 * base)))
            before = ("<p>Before, every change into a slot got one purge: "
                      + ", ".join(f"slot {b + 1} {v:.0f}" for b, v in per) + " mm³.</p>")
        notes = "".join(f"<li>{esc(x)}</li>" for x in s["report"] if "purge" in x)
        warns = "".join(f'<li class="warn">{esc(x)}</li>' for x in s["warnings"])
        goal = "MMU Auto-Tune is on in this project." if s["goal"] else \
            "MMU Auto-Tune is not on in this project: the matrix is written, the rest of the profile is unchanged."
        parts.append(f"""
<section><h2>{esc(s['name'])}</h2><p>{esc(goal)}</p>
<table class="m"><tr><th>from \\ to</th>{head}</tr>{''.join(rows)}</table>
<p class="note">Purge in mm³ for each change, row = slot it changes from, column = slot it changes to.</p>
{before}<ul>{notes}{warns}</ul></section>""")
    if stats:
        b, a = stats["before"], stats["after"]
        try:
            dg = f"{float(a['grams']) - float(b['grams']):+.1f} g"
        except ValueError:
            dg = ""
        parts.append(f"""
<section><h2>Sliced</h2><table class="s">
<tr><th></th><th>Print time</th><th>Filament</th><th>Purge</th><th>Changes</th><th>Slots used</th></tr>
<tr><th>Before</th><td>{esc(b['time'])}</td><td>{esc(b['grams'])} g</td><td>{b['purge_mm3'] / 1000:.1f} cm³</td><td>{b['changes']}</td><td>{', '.join(map(str, b['slots']))}</td></tr>
<tr><th>After</th><td>{esc(a['time'])}</td><td>{esc(a['grams'])} g</td><td>{a['purge_mm3'] / 1000:.1f} cm³</td><td>{a['changes']}</td><td>{', '.join(map(str, a['slots']))}</td></tr>
</table><p>{esc(dg)}</p><p>{esc(stats.get('slot_order_text', ''))}</p></section>""")
    page = f"""<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Purge Matrix</title><style>
:root{{--bg:#fff;--fg:#1d1d1f;--mute:#666;--line:#ddd;--hi:#c7d7f5;--warn:#9a5b00}}
@media (prefers-color-scheme:dark){{:root{{--bg:#151517;--fg:#ececee;--mute:#a0a0a6;--line:#333;--hi:#2c4a7a;--warn:#f0b35a}}}}
body{{background:var(--bg);color:var(--fg);font:15px/1.5 -apple-system,system-ui,sans-serif;margin:0 auto;max-width:860px;padding:24px 16px}}
h1{{font-size:22px;margin:0 0 4px}}h2{{font-size:17px;margin:28px 0 8px}}p,.note{{color:var(--mute)}}
table{{border-collapse:collapse;margin:8px 0;font-variant-numeric:tabular-nums;max-width:100%;display:block;overflow-x:auto}}
th,td{{border:1px solid var(--line);padding:6px 10px;text-align:right;white-space:nowrap}}th{{font-weight:600;text-align:left}}
.m td{{background:linear-gradient(to right,var(--hi) var(--p),transparent var(--p))}}.diag{{color:var(--mute);text-align:center}}
.sw{{display:inline-block;width:12px;height:12px;border-radius:3px;border:1px solid var(--line);margin-right:6px;vertical-align:-1px}}
small{{color:var(--mute)}}.warn{{color:var(--warn)}}
</style></head><body><h1>Purge matrix</h1>
<p>{esc(str(project_path))} &rarr; {esc(str(out_path))}</p>{''.join(parts)}</body></html>"""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(page)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("project", help="PrusaSlicer 3.0 project (.3mf)")
    ap.add_argument("-o", "--output", help="project to write (default: <name>-matrix.3mf next to it)")
    ap.add_argument("--in-place", action="store_true", help="overwrite the project")
    ap.add_argument("--slice", action="store_true", help="slice before and after and compare")
    ap.add_argument("--slicer", help="PrusaSlicer 3.0 executable for --slice")
    ap.add_argument("-r", "--report", default=str(ROOT / "out/matrix.html"), help="HTML report path")
    ap.add_argument("--measured", metavar="JSON",
                    help="purge test measurements to calibrate with (default: local/measurements.json if it exists)")
    ap.add_argument("--no-measured", action="store_true", help="colour model only, ignore measurements")
    a = ap.parse_args()
    measured = None if a.no_measured else a.measured or (LOCAL_MEASURED if LOCAL_MEASURED.exists() else None)

    src = Path(a.project).expanduser().resolve()
    if not src.exists():
        sys.exit(f"no such project: {src}")
    dst = src if a.in_place else Path(a.output).expanduser().resolve() if a.output else \
        src.with_name(src.stem + "-matrix.3mf")

    goal = Goal(measured)
    if measured:
        print(f"calibrating with {goal.measured} purge test measurements from {measured}")
    stats = None
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        before = None
        if a.slice:
            slicer = find_slicer(a.slicer)
            if not slicer:
                sys.exit("PrusaSlicer 3.0 not found: pass --slicer PATH or set $PRUSASLICER.")
            before = slice_stats(slicer, src, work, "before")
        summaries = rewrite(src, dst, lambda p: apply(p, goal))
        if a.slice:
            stats = {"before": before, "after": slice_stats(slicer, dst, work, "after")}
            import purge_check  # imports this module, so not at the top
            stats["check"] = purge_check.check_project(dst, gcode=work / "after.gcode", measured=measured)
            import slot_order
            with zipfile.ZipFile(dst) as z:
                _, _, _, pair_purge = purge_check.settings(json.loads(z.read(PROJECT_JSON)))
            stats["slot_order"] = slot_order.best((work / "after.gcode").read_text(errors="replace"), pair_purge)
            stats["slot_order_text"] = slot_order.describe(stats["slot_order"])

    for s in summaries:
        n, m = s["n"], s["matrix"]
        print(f"{s['name']}: {n} slots, goal {'on' if s['goal'] else 'off'}")
        for row in range(n):
            print("  from", row + 1, " ".join(f"{v:5.0f}" for v in m[row * n:(row + 1) * n]))
        if s.get("calibration"):
            print("  " + s["calibration"])
        for w in s["warnings"]:
            print("  warning:", w)
    if stats:
        for k in ("before", "after"):
            st = stats[k]
            print(f"{k:6}  {st['time']}  {st['grams']} g  purge {st['purge_mm3'] / 1000:.1f} cm3  "
                  f"{st['changes']} changes  slots {st['slots']}")
        chk = stats["check"]
        unused = [i for i in range(1, chk["loaded"] + 1) if i not in chk["used"]]
        if unused:
            print(f"loaded but unused: slots {unused} (with the matrix their pairs never occur and cost nothing)")
        short = sum(k for _, k, _, _ in chk["short"])
        print(f"check: {chk['changes']} changes, {short} below their pair's need"
              + ("" if not short else " - DO NOT PRINT, see tools/purge_check.py"))
        print(stats["slot_order_text"])
    report = Path(a.report).expanduser()
    report_html(report, src, dst, summaries, stats)
    print("wrote", dst)
    print("report", report)
    if stats and stats["check"]["short"]:
        sys.exit(1)


if __name__ == "__main__":
    main()
