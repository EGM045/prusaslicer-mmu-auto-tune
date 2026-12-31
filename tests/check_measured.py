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


def goal_with(entries, baseline=False):
    """The goal with these readings; without the built-in ones unless asked, so the tests
    below see only what the entries do."""
    path = tmp / f"m{len(list(tmp.iterdir()))}.json"
    path.write_text(json.dumps({"version": 1, "entries": entries}))
    return Goal(path, baseline=baseline)


def quiet(fn, *a):
    with contextlib.redirect_stdout(io.StringIO()):
        return fn(*a)


model, n = Goal(baseline=False).matrix(CONFIG, {})
M = lambda a, b: model[(a - 1) * n + (b - 1)]  # noqa: E731

# --- nothing measured: unchanged ------------------------------------------------------
g0 = Goal(baseline=False)
m0, _ = g0.matrix(CONFIG, {})
check("no measurements, no built-in readings: matrix is the colour model's", m0 == model)

# --- built-in readings (src/baseline.lua): Core One PLA ladder, by colour group only -----
import lupa  # noqa: E402,F401
bl_goal = Goal()
bl, _ = bl_goal.matrix(CONFIG, {})
check("built-in readings: no change above the colour model", all(bl[i] <= model[i] for i in range(n * n)),
      str([(i, bl[i], model[i]) for i in range(n * n) if bl[i] > model[i]]))
check("built-in readings: lowered changes never below 95",
      all(bl[i] >= 95 or bl[i] == model[i] for i in range(n * n) if model[i] > 0), str(bl))
check("built-in readings lower some changes on a Core One with PLA", any(bl[i] < model[i] for i in range(n * n)))
check("built-in readings are reported", bl_goal.last_calibration and "built-in purge ladder" in bl_goal.last_calibration,
      str(bl_goal.last_calibration))
check("built-in readings: none on another printer", Goal().matrix(dict(CONFIG, printer_model="MK4SMMU3"), {})[0] == model)
petg_cfg = dict(CONFIG, filament_type=["PETG"] * 5)
check("built-in readings: none for PETG",
      Goal().matrix(petg_cfg, {})[0] == Goal(baseline=False).matrix(petg_cfg, {})[0])
check("your own readings replace the built-in ones",
      goal_with([entry(2, 1, clean=200.0, margin=0.0, model=M(2, 1))], baseline=True).matrix(CONFIG, {})[0][(4 - 1) * n] == M(4, 1))
check("readings for another printer only: the built-in ones still apply here",
      goal_with([entry(2, 1, clean=34.0, model=M(2, 1), printer="MK4MMU3")], baseline=True).matrix(CONFIG, {})[0] == bl)
same = dict(CONFIG, extruder_colour=["#000000", "#FFFEFE", "#0019FF", "#FF0000", "#FFDE00"],
            filament_colour=["#000000", "#FFFEFE", "#0019FF", "#FF0000", "#FFDE00"], filament_vendor=["Prusa Polymers"] * 5)
same_bl, _ = Goal().matrix(same, {})
same_model, _ = Goal(baseline=False).matrix(same, {})
check("built-in readings are never used as exact readings, even for the same filaments",
      162 < same_bl[(1 - 1) * n + 1] < same_model[(1 - 1) * n + 1], f"black->white {same_bl[1]} model {same_model[1]}")
other = goal_with([entry(2, 1, clean=34.0, model=M(2, 1), printer="MK4MMU3")])
check("a measurement from another printer is ignored", other.matrix(CONFIG, {})[0] == model)
same_core = goal_with([entry(2, 1, clean=150.0, margin=0.0, model=M(2, 1))])
check("a Core One reading named COREONEMMU3 is used where the profile says COREONE",
      same_core.matrix(dict(CONFIG, printer_model="COREONE"), {})[0][(2 - 1) * n] == 150)
check("printer family drops only the MMU suffix", goal_with([entry(2, 1, clean=150.0, margin=0.0, model=M(2, 1),
      printer="MK4MMU3")]).matrix(dict(CONFIG, printer_model="COREONE"), {})[0] == model)
hf = goal_with([entry(2, 1, clean=34.0, model=M(2, 1), purging=240)])
check("a reading is used as printed, whatever the profile's purge setting was (240 here, 80 now)",
      hf.matrix(CONFIG, {})[0][(2 - 1) * n] == math.ceil(34.0 + 38.5),
      str(hf.matrix(CONFIG, {})[0][(2 - 1) * n]))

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

# --- purge ladder: a colour class measured clean at less lowers its unmeasured changes ---
def lab_lc(hexstr):
    """CIE L*, C* (D65) of an sRGB hex, worked out here independently of the Lua code."""
    h = hexstr.lstrip("#")
    lin = [(c / 12.92) if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in (int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))]
    x = (0.4124 * lin[0] + 0.3576 * lin[1] + 0.1805 * lin[2]) / 0.95047
    y = 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
    z = (0.0193 * lin[0] + 0.1192 * lin[1] + 0.9505 * lin[2]) / 1.08883
    f = lambda v: v ** (1 / 3) if v > 216 / 24389 else (24389 / 27 * v + 16) / 116  # noqa: E731
    L, a_, b_ = 116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z))
    return L, math.hypot(a_, b_)


def cls(a, b):
    Lf, Cf = lab_lc(SLOT[a]["colour"])
    Lt, _ = lab_lc(SLOT[b]["colour"])
    src = "dark" if Lf < 30 else ("strong" if Lf < 50 or Cf > 50 else "weak")
    return src + " into " + ("light" if Lt > 70 else "dark")


PAIRS = [(a, b) for a in range(1, 6) for b in range(1, 6) if a != b]
SIL = [p for p in PAIRS if cls(*p) == "strong into light"]
DIL = [p for p in PAIRS if cls(*p) == "dark into light"]
check("test colours: the reds into white and sky blue are 'strong into light'",
      sorted(SIL) == [(4, 1), (4, 3), (5, 1), (5, 3)], str(SIL))
check("test colours: black into white and sky blue is 'dark into light'", sorted(DIL) == [(2, 1), (2, 3)], str(DIL))
# ladder readings (no margin: the ladder purges exactly as a print does): red -> white
# sharp at 50 % of the model, the other red -> white at 55 % -> the class may go to 75 %
l41 = entry(4, 1, clean=round(0.50 * M(4, 1), 1), margin=0, model=M(4, 1))
l51 = entry(5, 1, clean=round(0.55 * M(5, 1), 1), margin=0, model=M(5, 1))
r = max(l41["clean"] / M(4, 1), l51["clean"] / M(5, 1)) + 0.2
g = goal_with([l41, l51])
cal, _ = g.matrix(CONFIG, {})
check("class clean at <= 55 %: its unmeasured changes go to worst ratio + one 20 % step",
      all(C(a, b) == math.ceil(max(M(a, b) * r, 95) - 1e-6) for a, b in SIL if (a, b) not in ((4, 1), (5, 1))),
      f"r {r:.3f}; 4>3 {M(4, 3):.0f} -> {C(4, 3):.0f}")
check("class lowering: measured changes keep their own reading", C(4, 1) == math.ceil(l41["clean"]) and C(5, 1) == math.ceil(l51["clean"]))
check("class lowering: other classes keep the model", all(C(a, b) == M(a, b) for a, b in PAIRS if a and cls(a, b) != "strong into light"))
check("class lowering is reported", g.last_calibration and "2 unmeasured changes lowered" in g.last_calibration
      and "strong into light PLA x 0.75" in g.last_calibration, g.last_calibration)
g = goal_with([l41])
check("one clean change is not enough to lower its class", all(g.matrix(CONFIG, {})[0][(a - 1) * n + (b - 1)] == M(a, b)
      for a, b in SIL if (a, b) != (4, 1)))
t21 = entry(2, 1, above=round(0.3 * M(2, 1), 1), margin=0, model=M(2, 1))
g = goal_with([l41, l51, t21])
cal, _ = g.matrix(CONFIG, {})
check("black -> white tinted: bright colours into light are still lowered, black -> sky blue is not",
      C(4, 3) == math.ceil(max(M(4, 3) * r, 95) - 1e-6) and C(2, 3) == M(2, 3) and C(2, 1) == M(2, 1),
      f"4>3 {C(4, 3)} 2>3 {C(2, 3)} vs {M(2, 3)}")
t53 = entry(5, 3, above=round(0.9 * M(5, 3), 1), margin=0, model=M(5, 3))
g = goal_with([l41, l51, t53])
cal, _ = g.matrix(CONFIG, {})
check("a change of the class that stayed tinted: no lowering in that class", C(4, 3) == M(4, 3))
g = goal_with([l41, l51])
petg = dict(CONFIG, filament_type=["PETG"] * 5)
petg_cal = g.matrix(petg, {})[0]
petg_model = goal_with([]).matrix(petg, {})[0]
check("PLA ladder readings never lower a PETG change of the same colours",
      all(petg_cal[(a - 1) * n + (b - 1)] == petg_model[(a - 1) * n + (b - 1)] for a, b in PAIRS),
      str({p: (petg_cal[(p[0] - 1) * n + (p[1] - 1)], petg_model[(p[0] - 1) * n + (p[1] - 1)]) for p in SIL}))
short = entry(1, 2, clean=M(1, 2) * 1.3, margin=0, model=M(1, 2))
g = goal_with([l41, l51, short])
cal, _ = g.matrix(CONFIG, {})
k_short = 1.3
check("any change short of the model: no class lowered, all unmeasured raised as before",
      all(C(a, b) == math.ceil(M(a, b) * k_short - 1e-6) for a, b in PAIRS if (a, b) not in ((4, 1), (5, 1), (1, 2))))
near = [entry(4, 1, clean=round(0.85 * M(4, 1), 1), margin=0, model=M(4, 1)), entry(5, 1, clean=round(0.82 * M(5, 1), 1), margin=0, model=M(5, 1))]
cal, _ = goal_with(near).matrix(CONFIG, {})
check("clean at 85 %: + one step is 105 %, so nothing is lowered", all(C(a, b) == M(a, b) for a, b in SIL if (a, b) not in ((4, 1), (5, 1))))
SID = [p for p in PAIRS if cls(*p) == "strong into dark"]
d = [entry(4, 2, clean=round(0.35 * M(4, 2), 1), margin=0, model=M(4, 2)), entry(5, 2, clean=round(0.35 * M(5, 2), 1), margin=0, model=M(5, 2))]
cal, _ = goal_with(d).matrix(CONFIG, {})
check("class lowering never goes below the measured floor of 95",
      all(C(a, b) >= 95 for a, b in SID if (a, b) not in ((4, 2), (5, 2))) and any(C(a, b) == 95 for a, b in SID if (a, b) not in ((4, 2), (5, 2))),
      str({p: C(*p) for p in SID}))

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
check("another vendor's same colour: the reading + 20 %, not the bare reading",
      goal_with([wrongv]).matrix(CONFIG, {})[0][(2 - 1) * n] == min(M(2, 1), math.ceil(270.3 * 1.2)),
      f"{goal_with([wrongv]).matrix(CONFIG, {})[0][(2 - 1) * n]} vs {270.3 * 1.2:.1f}, model {M(2, 1)}")

# --- close colours (like OrcaSlicer's table: CIEDE2000 up to 5, same material) --------------
LAD = ["#000000", "#FFFEFE", "#0019FF", "#FF0000", "#FFDE00"]


def pla(colours, **kw):
    k = len(colours)
    return dict(CONFIG, extruder_colour=colours, filament_type=["PLA"] * k, filament_vendor=["Generic"] * k,
                **kw) if k == N else None


clean = {(a["from"]["colour"], a["to"]["colour"]): a["clean"] for a in
         [{"from": {"colour": str(e["from"]["colour"])}, "to": {"colour": str(e["to"]["colour"])}, "clean": float(e["clean"])}
          for e in Goal().lua.eval('(require("baseline"))').values()]}
near_m, _ = Goal().matrix(pla(LAD), {})
mod_m, _ = Goal(baseline=False).matrix(pla(LAD), {})
check("built-in, ladder colours of another brand: each change at least its clean reading + 15 %, at least 95, never above the model",
      len(clean) == 20 and all(max(95, clean[LAD[a], LAD[b]] * 1.15) <= near_m[a * N + b] <= mod_m[a * N + b]
                               for a in range(N) for b in range(N) if a != b), str(near_m))
off_m, _ = Goal().matrix(pla(["#0A0A0A", "#FFFFFF", "#0019FF", "#FF0000", "#FFDE00"]), {})
check("a slightly different black and white use the same readings",
      abs(off_m[1] - near_m[1]) <= 3 and off_m[N] == near_m[N], f"{off_m[1]} {near_m[1]}")
far_m, _ = Goal().matrix(pla(["#303030", "#FFFFFF", "#0019FF", "#FF0000", "#FFDE00"]), {})
check("a dark grey is not black: its colour group, higher than black's reading", far_m[1] / mod_m[1] > near_m[1] / mod_m[1])
silk = pla(LAD, filament_settings_id=["Silk PLA"] * N)
sm, sb = Goal().matrix(silk, {})[0], Goal(baseline=False).matrix(silk, {})[0]
check("silk keeps its extra purge on a close reading", sb[1] == mod_m[1] or sm[1] > near_m[1], f"{sm[1]} vs {near_m[1]}")
tint = entry(2, 1, above=200.0, margin=0.0, model=M(2, 1))
tint["from"]["vendor"] = "Polymaker"
check("a close colour that never came clean is not lowered", goal_with([tint]).matrix(CONFIG, {})[0][(2 - 1) * n] >= M(2, 1))
navy = pla(["#0A2989", "#F4EE2A", "#D1D3D5", "#000000", "#C12E1F"])
nm, nb = Goal().matrix(navy, {})[0], Goal(baseline=False).matrix(navy, {})[0]
check("navy into light colours is not lowered by black's readings", nm[1] == nb[1] and nm[2] == nb[2], f"{nm[1]} {nm[2]}")
check("black into light yellow still is", nm[3 * N + 1] < nb[3 * N + 1])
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

# --- nozzle: standard or High Flow, as the printer profile says ---------------------------
# Prusa's CHT nozzle is its high-flow nozzle. Its MMU3 presets purge three times as much there
# (base 240, standard 80): readings are never scaled by that, and a standard nozzle's reading
# never lowers a High Flow purge. A reading from the nozzle in use comes before another's.
hf_cfg = dict(CONFIG, nozzle_high_flow=[True] * 5)
check("HF profile: same colour model as the standard nozzle", Goal(baseline=False).matrix(hf_cfg, {})[0] == model)
check("nozzle kind from the profile: nozzle_high_flow, or an old HF purging base of 240",
      Goal().nozzle(hf_cfg)[0] == "hf" and Goal().nozzle(dict(CONFIG, multimaterial_purging=240))[0] == "hf"
      and Goal().nozzle(CONFIG) == ("standard", "printer profile"))
check("the goal has no nozzle setting of its own", 'name = "nozzle"' not in (HERE.parent / "plugin/auto_tune.lua").read_text())
e_hf = entry(2, 1, clean=120.0, margin=0.0, model=M(2, 1), nozzle="hf")
g = goal_with([e_hf])
check("an HF measurement is used on an HF profile", g.matrix(hf_cfg, {})[0][(2 - 1) * n] == 120)
check("an HF measurement is used on a standard profile with the same purge setting", g.matrix(CONFIG, {})[0][(2 - 1) * n] == 120)
check("a standard measurement never lowers an HF profile", goal_with([e21]).matrix(hf_cfg, {})[0] == model)
e21_hi = entry(2, 1, clean=M(2, 1) + 50.0, margin=0.0, model=M(2, 1))
check("a standard measurement above the model still raises an HF profile",
      goal_with([e21_hi]).matrix(hf_cfg, {})[0][(2 - 1) * n] >= M(2, 1) + 50)
hf240 = dict(hf_cfg, multimaterial_purging=240, printer_model="COREONE")
real = ["#FBE200", "#EBF7FF", "#000000", "#3EC0FF", "#E60000"]  # a real project: Inland PLA on a 0.4 High Flow
for cname, cc in (("test colours", hf240), ("Inland PLA", dict(hf240, extruder_colour=real, filament_colour=real))):
    check(f"built-in readings on Prusa's HF profile (purge base 240), {cname}: exactly the colour model, not tripled",
          Goal().matrix(cc, {})[0] == Goal(baseline=False).matrix(cc, {})[0])
gg = Goal()
gg.matrix(hf240, {})
check("built-in readings on HF: the report says why nothing is lowered",
      "standard nozzle" in (gg.last_calibration or ""), str(gg.last_calibration))
check("the profile's purge base changes no purge (80 or 240)",
      Goal().matrix(dict(hf_cfg, multimaterial_purging=80), {})[0] == Goal().matrix(dict(hf_cfg, multimaterial_purging=240), {})[0]
      and Goal().matrix(dict(CONFIG, multimaterial_purging=140), {})[0] == bl)
hf_ladder = [entry(a, b, clean=0.4 * M(a, b), margin=0.0, model=M(a, b), nozzle="hf", purging=240) for a, b in ((2, 1), (3, 1), (4, 1))]
hl = goal_with(hf_ladder).matrix(hf240, {})[0]
check("an HF ladder lowers the HF purge: exact readings, no scaling",
      all(hl[(a - 1) * n] == math.ceil(0.4 * M(a, 1) - 1e-6) for a in (2, 3, 4)), str([hl[(a - 1) * n] for a in (2, 3, 4)]))
near = [entry(2, 1, clean=0.4 * M(2, 1), margin=0.0, model=M(2, 1), nozzle=k) for k in ("hf", "standard")]
other_vendor = dict(hf240, filament_vendor=["Another"] * 5)
check("close colours on HF: lowered by an HF reading, not by a standard one",
      goal_with(near[:1]).matrix(other_vendor, {})[0][(2 - 1) * n] < M(2, 1)
      and goal_with(near[1:]).matrix(other_vendor, {})[0] == Goal(baseline=False).matrix(other_vendor, {})[0])
both = goal_with([e21, e_hf])
check("both nozzles measured: the HF profile uses its own reading", both.matrix(hf_cfg, {})[0][(2 - 1) * n] == 120)
check("both nozzles measured: the standard profile uses its own reading",
      both.matrix(CONFIG, {})[0][(2 - 1) * n] == math.ceil(270.3))
e_hf_hi = entry(2, 1, clean=300.0, margin=0.0, model=M(2, 1), nozzle="hf")
e_06_lo = entry(2, 1, clean=110.0, margin=0.0, model=M(2, 1), nozzle="hf", diameter=0.6)
check("two readings from other nozzles: the larger purge wins",
      goal_with([e_06_lo, e_hf_hi]).matrix(CONFIG, {})[0][(2 - 1) * n] == 300
      and goal_with([e_hf_hi, e_06_lo]).matrix(CONFIG, {})[0][(2 - 1) * n] == 300)
check("an old measurement with no nozzle counts as standard", goal_with([e21]).matrix(CONFIG, {})[0][(2 - 1) * n] == math.ceil(270.3))
out, report, _ = quiet(Goal().build, hf_cfg, {})
check("goal reports the nozzle", any(r == "nozzle: High Flow nozzle (printer profile: high flow nozzle)" for r in report), str(report[:2]))
out, report, _ = quiet(goal_with([e21]).build, dict(hf_cfg, nozzle_diameter=[0.6] * 5), {})
check("goal on an HF 0.6 with standard 0.4 readings: says they are from another nozzle and never lower it",
      any(r == "nozzle: 0.6 mm High Flow nozzle (printer profile: high flow nozzle)" for r in report)
      and any("calibrated" in r and "1 of them from another nozzle; a standard nozzle's reading never lowers a High Flow purge" in r for r in report),
      str(report[:3]))
out, report, _ = quiet(goal_with([entry(2, 1, clean=34.0, model=M(2, 1), printer="MK4MMU3")]).build, CONFIG, {})
check("goal with readings from another printer only: says so and uses the colour model",
      any("readings are for another printer (1 kept); this printer uses the colour model" in r for r in report)
      and not any("calibrated" in r for r in report), str(report[:3]))
check("calibrate: the same change on the other nozzle is a separate measurement",
      calibrate.identity(e21) != calibrate.identity(e_hf) and calibrate.nozzle_of(e21) == "standard"
      and calibrate.nozzle_of(entry(2, 1, purging=240)) == "hf")
lt = {"ladder": True, "printer": "COREONEMMU3", "purging": 80, "nozzle": "hf", "template": "t", "slots": {str(k): v for k, v in SLOT.items()},
      "prints": [{"number": 1, "key": "100", "level": 100, "bands": [{"pair": [1, 2], "model": 200, "purge": 200}]}]}
with contextlib.redirect_stdout(io.StringIO()):
    le, _ = calibrate.ladder_entries(lt, {("100", (1, 2))}, set())
check("calibrate: a ladder printed on an HF profile records hf", le[0]["nozzle"] == "hf")
e_06 = entry(2, 1, clean=120.0, margin=0.0, model=M(2, 1), diameter=0.6)
check("a measurement on a 0.6 nozzle is used on a 0.4 with the same purge setting",
      goal_with([e_06]).matrix(dict(CONFIG, nozzle_diameter=[0.4] * 5), {})[0][(2 - 1) * n] == 120)
check("a measurement on a 0.6 nozzle is used on a 0.6",
      goal_with([e_06]).matrix(dict(CONFIG, nozzle_diameter=[0.6] * 5), {})[0][(2 - 1) * n] == 120)
check("calibrate: 0.4 and 0.6 readings are separate", calibrate.identity(e_06) != calibrate.identity(dict(e_06, diameter=0.4)))
import matrix as mxm  # noqa: E402
hw = {"preset": {"hw_config": {"tools": {"0": {"features": {"nozzle_diameter": 0.6, "nozzle_high_flow": True}}}}}}
fl = mxm.flat_config({"printer_settings": {"extruder_colour": ["#000000"] * 5}}, hw)
check("project: the nozzle comes from the printer's hardware setup (PrusaSlicer 3)",
      fl["nozzle_high_flow"] == [True] * 5 and fl["nozzle_diameter"] == [0.6] * 5
      and Goal().nozzle(dict(CONFIG, **fl))[0] == "hf")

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
