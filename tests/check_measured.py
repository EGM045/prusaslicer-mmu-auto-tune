# Offline checks for the calibration loop: purge test measurements (tools/calibrate.py) feeding
# the purge matrix and the goal (src/measured.lua). Expected values are worked out here in
# Python from the rules, not taken from the Lua code.
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/check_measured.py
"""
import contextlib
import io
import json
import math
import sys
import tempfile
from pathlib import Path

from lupa import LuaRuntime

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import build  # noqa: E402
import calibrate  # noqa: E402
import run_modes  # noqa: E402
from matrix import Goal  # noqa: E402

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(name)


CONFIG = dict(run_modes.CONFIG, printer_model="COREONEMMU3", wiping_volumes_use_custom_matrix=False)
N = 5
SLOT = {i + 1: {"colour": CONFIG["extruder_colour"][i], "type": "PLA", "vendor": CONFIG["filament_vendor"][i]}
        for i in range(N)}


def entry(a, b, clean=None, above=None, margin=38.5, model=None, **kw):
    e = {"printer": "COREONEMMU3", "purging": 80, "from": dict(SLOT[a]), "to": dict(SLOT[b]),
         "clean": clean, "above": above, "margin": margin, "model": model}
    e.update(kw)
    return e


tmp = Path(tempfile.mkdtemp())


def goal_with(entries):
    path = tmp / f"m{len(list(tmp.iterdir()))}.json"
    path.write_text(json.dumps({"version": 1, "entries": entries}))
    return Goal(path)


def quiet(fn, *a):
    with contextlib.redirect_stdout(io.StringIO()):
        return fn(*a)


model, n = Goal().matrix(CONFIG, {})
M = lambda a, b: model[(a - 1) * n + (b - 1)]  # noqa: E731

# --- nothing measured: unchanged ------------------------------------------------------
g0 = goal_with([])
m0, _ = g0.matrix(CONFIG, {})
check("no measurements: matrix is the colour model's", m0 == model)
check("no measurements: goal output unchanged", quiet(g0.build, CONFIG, {}) == quiet(Goal().build, CONFIG, {}))
other = goal_with([entry(2, 1, clean=34.0, model=M(2, 1), printer="MK4MMU3")])
check("a measurement from another printer is ignored", other.matrix(CONFIG, {})[0] == model)
hf = goal_with([entry(2, 1, clean=34.0, model=M(2, 1), purging=240)])
check("a measurement with another nozzle (HF, purging 240) is ignored", hf.matrix(CONFIG, {})[0] == model)

# --- measured, clean ------------------------------------------------------------------
# black (slot 2) -> white (slot 1): read clean at 231.8 mm3, margin 38.5 -> 270.3, model is higher
e21 = entry(2, 1, clean=231.8, model=M(2, 1))
g = goal_with([e21])
cal, _ = g.matrix(CONFIG, {})
C = lambda a, b: cal[(a - 1) * n + (b - 1)]  # noqa: E731
check("measured change gets clean + margin, rounded up", C(2, 1) == math.ceil(231.8 + 38.5),
      f"{C(2, 1):.0f} (model {M(2, 1):.0f})")
check("measured below the model: unmeasured changes keep the model (scale 1)",
      all(C(a, b) == M(a, b) for a in range(1, 6) for b in range(1, 6) if (a, b) != (2, 1)))
check("calibration is reported", g.last_calibration and "1 change measured" in g.last_calibration, g.last_calibration)
cal80, _ = g.matrix(CONFIG, {"strength": 80})
check("strength 80 never lowers a measured change", cal80[(2 - 1) * n] == C(2, 1))
cal150, _ = g.matrix(CONFIG, {"strength": 150})
check("strength 150 raises a measured change by 1.5", cal150[(2 - 1) * n] == math.ceil((231.8 + 38.5) * 1.5))

# --- the model short on a measured change: everything unmeasured is raised -------------
# white (1) -> black (2): model is the floor; read clean at 112.6 -> 151.1 mm3
e12 = entry(1, 2, clean=112.6, model=M(1, 2))
k = (112.6 + 38.5) / M(1, 2)
g = goal_with([e21, e12])
cal, _ = g.matrix(CONFIG, {})
check("scale = worst measured / model", abs(k - 151.1 / M(1, 2)) < 1e-9 and k > 1, f"k {k:.3f}")
raised = [(a, b) for a in range(1, 6) for b in range(1, 6) if a != b and (a, b) not in ((2, 1), (1, 2))]
check("every unmeasured change = model x scale, rounded up",
      all(C(a, b) == math.ceil(M(a, b) * k - 1e-6) for a, b in raised),
      f"e.g. 3>1 {M(3, 1):.0f} -> {C(3, 1):.0f}")
check("no unmeasured change goes below the model", all(C(a, b) >= M(a, b) for a, b in raised))
check("measured changes keep their own value", C(2, 1) == math.ceil(270.3) and C(1, 2) == math.ceil(151.1))

# --- never clean: lower bound on its own change only -----------------------------------
e34 = entry(3, 4, above=819.1, model=M(3, 4))
g = goal_with([e34])
cal, _ = g.matrix(CONFIG, {})
check("never clean: that change gets at least band top + margin", C(3, 4) == math.ceil(819.1 + 38.5))
check("never clean does not raise the other changes",
      all(C(a, b) == M(a, b) for a in range(1, 6) for b in range(1, 6) if (a, b) != (3, 4)))

# --- matching the filament --------------------------------------------------------------
lower = entry(2, 1, clean=231.8, model=M(2, 1))
lower["from"]["colour"] = "000000"
lower["to"]["colour"] = SLOT[1]["colour"].lower()
check("colour match ignores case and '#'", goal_with([lower]).matrix(CONFIG, {})[0][(2 - 1) * n] == math.ceil(270.3))
nov = entry(2, 1, clean=231.8, model=M(2, 1))
nov["from"]["vendor"] = ""
check("an empty vendor matches any vendor", goal_with([nov]).matrix(CONFIG, {})[0][(2 - 1) * n] == math.ceil(270.3))
wrongv = entry(2, 1, clean=231.8, model=M(2, 1))
wrongv["from"]["vendor"] = "Polymaker"
check("another vendor does not match", goal_with([wrongv]).matrix(CONFIG, {})[0][(2 - 1) * n] == M(2, 1))
petg = entry(2, 1, clean=231.8, model=M(2, 1))
petg["to"]["type"] = "PETG"
check("another filament type does not match", goal_with([petg]).matrix(CONFIG, {})[0][(2 - 1) * n] == M(2, 1))

# --- the goal: per-slot purge from the calibrated matrix ---------------------------------
g = goal_with([e21, e12])
cal, _ = g.matrix(CONFIG, {})
out, report, _ = quiet(g.build, CONFIG, {})
want_vol = {b: max(C(a, b) for a in range(1, 6) if a != b) for b in range(1, 6)}
mins = out.get("filament_minimal_purge_on_wipe_tower", {})
check("goal: each slot's purge = worst calibrated change into it",
      all(mins.get(b) == math.floor(want_vol[b] + 0.5) for b in range(1, 6)), f"{mins} vs {want_vol}")
mult = out.get("filament_purge_multiplier", {})
check("goal: multipliers cover the calibrated purge",
      all(float(mult[b]) * 80 / 100 >= want_vol[b] - 1e-6 for b in range(1, 6)), str(mult))
check("goal reports the calibration", any("calibrated" in r for r in report))
covered = dict(CONFIG, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=cal)
out, report, _ = quiet(g.build, covered, {})
check("goal: a project matrix written from the calibration covers every slot",
      sum("covers every change" in r for r in report) == 5, str(report[-6:]))
modelonly = dict(CONFIG, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=model)
out, report, _ = quiet(g.build, modelonly, {})
check("goal: a model-only matrix falls short where the calibration is higher",
      sum("covers every change" in r for r in report) < 5)

# --- the local build carries the measurements ---------------------------------------------
mfile = tmp / "local.json"
mfile.write_text(json.dumps({"version": 1, "entries": [e21, e12]}))
code, count = build.measured_module(mfile)
goal_src = build.build_goal((build.SRC / "mode_auto_tune.lua").read_text(), code)
lua = LuaRuntime(unpack_returned_tuples=True)
cfg = lua.table_from({k: (lua.table_from(v) if isinstance(v, list) else v) for k, v in CONFIG.items()})
lua.globals().api = lua.eval("function(c) return {config = {value = function(self, k) return c[k] end}} end")(cfg)
lua.execute(goal_src)
defaults = {p["name"]: p["default"] for p in run_modes.lua_to_py(lua.globals().info)["params"].values()}
with contextlib.redirect_stdout(io.StringIO()):
    res = run_modes.lua_to_py(lua.globals().execute(lua.table_from(defaults)))
check("local build: the goal file itself carries the measurements",
      count == 2 and res["filament_minimal_purge_on_wipe_tower"] == {b: math.floor(want_vol[b] + 0.5) for b in range(1, 6)},
      str(res.get("filament_minimal_purge_on_wipe_tower")))
check("released build carries no measurements", "M.DATA = {} -- MEASURED DATA" in (HERE.parent / "plugin/auto_tune.lua").read_text())
check("strings are byte-escaped in the build", build.lua_literal('a"\\é') == '"a\\034\\092\\195\\169"', build.lua_literal('a"\\é'))

# --- calibrate.py ------------------------------------------------------------------------
band = {"pair": [1, 2], "readings": [34.2, 73.6, 113.2, 152.8, 192.4]}
check("calibrate: a reading rounds up to the first clean layer", calibrate.measure(band, 120, 38.5)["clean"] == 152.8)
check("calibrate: exactly on a layer stays on it", calibrate.measure(band, 113.2, 38.5)["clean"] == 113.2)
check("calibrate: '>' records the band top", calibrate.measure(band, ">", 38.5)["above"] == 192.4)
check("calibrate: parses 12=250,21=>", calibrate.parse_clean("12=250, 21=>") == {(1, 2): 250.0, (2, 1): ">"})
try:
    with contextlib.redirect_stderr(io.StringIO()):
        calibrate.measure(band, 500, 38.5)
    check("calibrate: past the band top is refused", False)
except SystemExit:
    check("calibrate: past the band top is refused", True)

print("\nall passed" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
