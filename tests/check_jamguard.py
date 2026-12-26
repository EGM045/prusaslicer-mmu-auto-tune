# Offline checks for the jam guard: the G-code tip check (tools/check_gcode.py) and the
# goal's own tip safeguards (wipe tower forced on, warnings for risky tip settings).
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/check_jamguard.py
"""
import contextlib
import io
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import check_gcode  # noqa: E402
import run_modes  # noqa: E402
from matrix import Goal  # noqa: E402

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(name)


# A real Core One MMU3 wipe-tower tool change (slot 1 -> 2), as PrusaSlicer 3.0 writes it.
BLOCK = (HERE / "data/tower_change.txt").read_text().split("\n")
START = ["M83", "T0", "M104 S215"]          # start G-code: first filament load is not a change


def gcode(*body):
    return START + [";LAYER_CHANGE", ";Z:0.2"] + [l for part in body for l in part]


def verdict(lines):
    res, recs = check_gcode.check(lines)
    return {name: ok for name, ok, _ in res}, recs


ok, recs = verdict(gcode(BLOCK))
check("tower tool change passes every tip check", all(ok.values()) and len(recs) == 1, str(ok))
check("tower tool change: ramming, 84 mm park and cooling moves measured",
      recs and recs[0]["ram"] > 15 and abs(recs[0]["park"] - 84) < 0.5 and recs[0]["cooling"] >= 2,
      str(recs[0]) if recs else "")
check("start G-code T is not counted as a colour change", len(recs) == 1)

ok, recs = verdict(gcode(["G1 X10 Y10 E1", "T1", "G1 E5"]))
check("bare T fails (the strip test v1 jam)", not ok["every colour change is a wipe-tower tool change (no bare T)"])

i = next(n for n, l in enumerate(BLOCK) if l.startswith("G1 E-15"))
no_ram = [l if n >= i or not l.startswith("G1") else l.split(" E")[0] for n, l in enumerate(BLOCK)]
ok, _ = verdict(gcode(no_ram))
check("tool change without ramming fails", not ok["tip rammed before unloading (at least 5 mm)"])

cold = [l.replace("M104 S195", "M104 S160") for l in BLOCK]
ok, _ = verdict(gcode(cold))
check("ramming below 170 C fails", not ok["nozzle target never below the extrusion limit while forming the tip"])
ok, recs = verdict(["M302 S155"] + gcode(cold))
check("ramming at 160 C passes after the start G-code's M302 S155",
      ok["nozzle target never below the extrusion limit while forming the tip"] and recs[0]["limit"] == 155)
ok, _ = verdict(["M302 S155"] + gcode([l.replace("M104 S195", "M104 S150") for l in BLOCK]))
check("ramming at 150 C fails under M302 S155", not ok["nozzle target never below the extrusion limit while forming the tip"])

# the two long pulls (-28 and -29 mm) cut to 2 mm: parked 31 mm back instead of 84
short = [("G1 E-2.0000 F2000" if l.startswith(("G1 E-28", "G1 E-29")) else l) for l in BLOCK]
ok, _ = verdict(gcode(short))
check("tip parked short of the cooling zone fails",
      not ok["filament pulled back into the cooling zone before T (at least 40 mm)"])

ok, _ = verdict(gcode(["M82"], BLOCK))
check("absolute extrusion fails", not ok["relative extrusion (M83) at every change"])

# --- goal safeguards ---------------------------------------------------------------


def goal(config):
    with contextlib.redirect_stdout(io.StringIO()):
        return run_modes.run("auto_tune.lua", {}, config=config)


out = goal(run_modes.CONFIG)
check("goal turns the wipe tower on", out.get("wipe_tower") is True)

g = Goal()


def warnings(extra, tip_step=1):
    # tip setting 1 keeps the profile's own tips, so the profile's values are what gets checked
    cfg = dict(run_modes.CONFIG, **extra)
    _, _, warn = g.build(cfg, {"tip_step": tip_step})
    return [w for w in warn if "ramming" in w or "cooling" in w or "rams at" in w]


RAM = "250 100 40.1613 40.3548 40.4516 40.3548 40.2581| 0.05 40.1483 0.45 40.3419"
safe = {"filament_cooling_moves": [2] * 5, "filament_ramming_parameters": [RAM] * 5,
        "filament_ramming_temperature_delta": [-20] * 5}
check("Prusa's Core One tip settings raise no tip warning", warnings(safe) == [], str(warnings(safe)))
w = warnings(dict(safe, filament_cooling_moves=[2, 0, 2, 2, 2]))
check("no cooling moves on slot 2 warns for slot 2 only", len(w) == 1 and "slot 2" in w[0], str(w))
w = warnings(dict(safe, filament_cooling_moves=[2, 0, 2, 2, 2]), tip_step=0)
check("tips 0 gives that PLA slot 5 cooling moves, so no warning", w == [], str(w))
w = warnings(dict(safe, filament_ramming_parameters=[RAM, RAM, "250 100 0 0 0", RAM, RAM]))
check("zero ramming on slot 3 warns", len(w) == 1 and "slot 3" in w[0], str(w))
w = warnings(dict(safe, filament_ramming_temperature_delta=[-20, -20, -20, -60, -20]))
check("ramming below 170 C on slot 4 warns", len(w) == 1 and "slot 4" in w[0], str(w))
core_one = "G90 ; use absolute coordinates\nM302 S155 ; lower cold extrusion limit to 155C\nG28"
w = warnings(dict(safe, filament_ramming_temperature_delta=[-20, -20, -20, -60, -20], start_gcode=core_one))
check("ramming at 165 C is fine when the start G-code sets M302 S155", w == [], str(w))
w = warnings(dict(safe, filament_ramming_temperature_delta=[-20, -20, -20, -80, -20], start_gcode=core_one))
check("ramming at 145 C warns against the start G-code's 155 C", len(w) == 1 and "155 C" in w[0], str(w))
_, _, all_w = g.build(dict(run_modes.CONFIG, **dict(safe, filament_cooling_moves=[2, 0, 2, 2, 2])), {"skip": 2, "tip_step": 1})
check("a skipped slot raises no tip warning", not any("slot 2" in x for x in all_w), str(all_w))

# --- the Tips setting (per material) -------------------------------------------------------
TIP_KEYS = ("filament_cooling_moves", "filament_stamping_distance", "filament_ramming_initial_delay")
mixed = dict(run_modes.CONFIG, filament_type=["PLA", "PLA", "PLA", "PLA", "PETG"])


def tips(n, cfg=mixed):
    o, rep, _ = g.build(cfg, {"tip_step": n})
    return {k: o.get(k, {}) for k in TIP_KEYS}, rep


t0, rep0 = tips(0)
pla = [i for i in range(1, 6) if t0["filament_cooling_moves"].get(i) == 5]
check("tips 0 (community, default): PLA slots get 5 cooling moves and stamping 49, pause untouched",
      pla == [1, 2, 3, 4] and all(t0["filament_stamping_distance"].get(i) == 49 for i in pla)
      and not t0["filament_ramming_initial_delay"], str(t0))
check("tips 0 is the default", tips(None)[0] == t0)
check("tips 0 leaves the PETG slot's own tips", all(5 not in t0[k] for k in TIP_KEYS), str(t0))
check("tips 0 is reported with what it sets", any(r.startswith("tips 0 (community) on slots 1, 2, 3, 4:")
                                                  and "PLA 5 cooling moves, stamping 49 mm" in r
                                                  for r in rep0), str([r for r in rep0 if r.startswith("tips")]))
t1, rep1 = tips(1)
check("tips 1 (Prusa): nothing changed", not any(t1.values()) and any(r == "tips 1 (Prusa): each filament profile's own tips" for r in rep1))
t2, rep2 = tips(2)
check("tips 2: PLA as 0 plus a 5 s pause before ramming",
      all(t2["filament_ramming_initial_delay"].get(i) == 5 and t2["filament_cooling_moves"][i] == 5
          and t2["filament_stamping_distance"][i] == 49 for i in pla))
check("tips 2: the PETG slot gets only the 5 s pause",
      t2["filament_ramming_initial_delay"].get(5) == 5 and 5 not in t2["filament_cooling_moves"]
      and 5 not in t2["filament_stamping_distance"], str(t2))
check("tips 2 is reported on every slot", any(r.startswith("tips 2 (community + cool-down) on slots 1, 2, 3, 4, 5:") for r in rep2),
      str([r for r in rep2 if r.startswith("tips")]))
t3, _ = tips(3)
check("tips 3: PLA as 0 with stamping 45, PETG untouched",
      all(t3["filament_stamping_distance"][i] == 45 and t3["filament_cooling_moves"][i] == 5 for i in pla)
      and not t3["filament_ramming_initial_delay"] and all(5 not in t3[k] for k in TIP_KEYS))
check("tip settings 0-3 are all different", len({str(t) for t in (t0, t1, t2, t3)}) == 4)
t0p, rep0p = tips(0, dict(mixed, filament_type=["PETG", "ASA", "PC", "PCTG", "PETG"]))
check("tips 0 with no PLA slot changes nothing and says so", not any(t0p.values())
      and any(r == "tips 0 (community): no slot it changes, profile tips kept" for r in rep0p),
      str([r for r in rep0p if r.startswith("tips")]))

# --- which materials Prusa allows on the MMU ----------------------------------------------
_, _, w_mat = g.build(dict(mixed, filament_type=["PLA", "HIPS", "PP", "BVOH", "PVA"]), {"tip_step": 0})
check("HIPS, PP and PVA warn as not for the MMU; BVOH (Prusa allows it) does not",
      all(any(f"slot {i} is {t}" in x for x in w_mat) for i, t in ((2, "HIPS"), (3, "PP"), (5, "PVA")))
      and not any("slot 4 is BVOH" in x for x in w_mat), str(w_mat))
t_bv, _ = tips(0, dict(mixed, filament_type=["PLA", "PLA", "PLA", "BVOH", "PETG"]))
check("BVOH never gets the PLA tips", all(4 not in t_bv[k] for k in TIP_KEYS), str(t_bv))

# --- soluble supports (PVA, BVOH) never purge below Prusa's 240 mm3 -------------------------
sol = dict(mixed, filament_type=["PLA", "PLA", "PLA", "BVOH", "PLA"], filament_purge_multiplier=[100, 100, 100, 400, 100])
o_sol, rep_sol, _ = g.build(sol, {"tip_step": 0, "strength": 50})
pm = o_sol.get("filament_purge_multiplier", {})
pct = {i: float(str(v).rstrip("%")) for i, v in pm.items()}
check("every slot that a BVOH slot changes into purges at least 240 mm3, even at strength 50",
      all(pct[i] * 0.8 >= 240 - 1e-6 for i in (1, 2, 3, 5)), str(pct))
check("into the BVOH slot: never below its own profile purge (400 % of 80 = 320 mm3)", pct[4] * 0.8 >= 320 - 1e-6, str(pct))
check("the soluble slot is reported", any(r.startswith("slot 4 BVOH: soluble, every change into or out of it purges at least 320 mm3")
                                          for r in rep_sol), str([r for r in rep_sol if "soluble" in r]))
flat_sol, n_sol = g.matrix(sol, {"strength": 50})
cells = [(f, t, flat_sol[(f - 1) * n_sol + t - 1]) for f in range(1, 6) for t in range(1, 6) if f != t]
check("matrix: every change into or out of BVOH at least 240 mm3, into it at least 320",
      all(v >= 240 for f, t, v in cells if 4 in (f, t)) and all(v >= 320 for f, t, v in cells if t == 4),
      str([c for c in cells if 4 in c[:2]]))
plain, _ = g.matrix(dict(mixed, filament_type=["PLA"] * 5), {"strength": 50})
check("matrix: PLA-only changes are untouched by the soluble floor", min(v for v in plain if v) < 240, str(min(v for v in plain if v)))
pva = dict(sol, filament_type=["PLA"] * 5, filament_soluble=[0, 0, 0, 1, 0])
flat_pva, _ = g.matrix(pva, {"strength": 50})
check("a slot marked soluble in its profile counts too", all(flat_pva[(f - 1) * 5 + 3] >= 240 for f in (1, 2, 3, 5)))

# --- infill purge (Wipe into infill / objects on): never moves purge off the tower ---------
for key in ("wipe_into_infill", "wipe_into_objects"):
    ok_inf, err_inf = True, ""
    try:
        o_inf, rep_inf, warn_inf = g.build(dict(mixed, **{key: True}, wiping_volumes_use_custom_matrix=False), {"tip_step": 0})
    except Exception as e:  # noqa: BLE001
        ok_inf, err_inf, o_inf, warn_inf = False, str(e)[:200], {}, []
    check(f"{key} on, no matrix: builds without error", ok_inf, err_inf)
    o_plain, _, _ = g.build(dict(mixed, wipe_into_infill=False, wipe_into_objects=False, wiping_volumes_use_custom_matrix=False), {"tip_step": 0})
    mp_inf = o_inf.get("filament_minimal_purge_on_wipe_tower", {})
    mp_plain = o_plain.get("filament_minimal_purge_on_wipe_tower", {})
    check(f"{key} on: every slot keeps its full tower purge (nothing moved to infill)", mp_inf == mp_plain and mp_inf, f"{mp_inf} vs {mp_plain}")
    check(f"{key} on: warns to switch it off", any("Wipe into infill" in w for w in warn_inf), str(warn_inf)[:200])
    # A custom matrix that covers every change normally lets slots keep the profile minimum;
    # with infill purge on, the slicer would move everything above it, so the full floor stays.
    m_flat, m_n = g.matrix(dict(mixed, wiping_volumes_use_custom_matrix=False), {"tip_step": 0})
    o_cov, _, _ = g.build(dict(mixed, **{key: True}, wiping_volumes_use_custom_matrix=True, wiping_volumes_matrix=m_flat), {"tip_step": 0})
    check(f"{key} on with a covering matrix: tower minimum still the full purge",
          o_cov.get("filament_minimal_purge_on_wipe_tower", {}) == mp_plain, str(o_cov.get("filament_minimal_purge_on_wipe_tower")))

# --- Tower setting: 0 = auto for the nozzle (default), 1 = compact; only ever shrinks -------
TOWER_KEYS = ("wipe_tower_width", "wipe_tower_extra_spacing", "wipe_tower_bridging")
prusa_tower = dict(mixed, wipe_tower_width=60.0, wipe_tower_extra_spacing=["110%"] * 5, wipe_tower_bridging=[10.0] * 5)
o_t0, rep_t0, _ = g.build(dict(prusa_tower, nozzle_diameter=[0.4] * 5), {"tip_step": 0, "tower": 0})
check("tower 0 (auto) on a 0.4 nozzle leaves the tower settings alone (10 mm bridges = 25 x 0.4)",
      not any(k in o_t0 for k in TOWER_KEYS) and any(r.startswith("tower 0 (auto, 0.4 mm nozzle): the profile's tower") for r in rep_t0),
      str({k: o_t0.get(k) for k in TOWER_KEYS}) + str([r for r in rep_t0 if "tower" in r]))
for dia, want in ((0.6, 15), (0.8, 20), (0.25, None)):
    o_a, rep_a, _ = g.build(dict(prusa_tower, nozzle_diameter=[dia] * 5), {"tip_step": 0, "tower": 0})
    got = o_a.get("wipe_tower_bridging")
    check(f"tower 0 (auto) on a {dia} nozzle: bridges {want or 'left at 10'} mm, width and spacing untouched",
          (got == {i: want for i in range(1, 6)} if want else got is None)
          and "wipe_tower_width" not in o_a and "wipe_tower_extra_spacing" not in o_a,
          str(got) + str([r for r in rep_a if "tower" in r]))
o_a6, _, _ = g.build(dict(prusa_tower, nozzle_diameter=[0.6] * 5), {"tip_step": 0, "tower": 0})
check("tower 0 (auto) on 0.6: purge unchanged",
      o_a6.get("filament_minimal_purge_on_wipe_tower") == g.build(dict(mixed, nozzle_diameter=[0.6] * 5), {"tip_step": 0})[0].get("filament_minimal_purge_on_wipe_tower"))
o_a8c, _, _ = g.build(dict(prusa_tower, nozzle_diameter=[0.8] * 5), {"tip_step": 0, "tower": 1})
check("tower 1 on a 0.8 nozzle: bridges take the longer of 15 and the nozzle's 20 mm",
      o_a8c.get("wipe_tower_bridging") == {i: 20 for i in range(1, 6)}, str(o_a8c.get("wipe_tower_bridging")))
o_t1, rep_t1, _ = g.build(prusa_tower, {"tip_step": 0, "tower": 1})
check("tower 1: width 60 -> 50", o_t1.get("wipe_tower_width") == 50, str(o_t1.get("wipe_tower_width")))
check("tower 1: purge line spacing 110% -> 100 (a plain number, as the slicer reads it) on every slot",
      o_t1.get("wipe_tower_extra_spacing") == {i: 100 for i in range(1, 6)}, str(o_t1.get("wipe_tower_extra_spacing")))
# The real slicer gives a goal no readable percentage: a config without the key stands in for it.
unreadable = {k: v for k, v in prusa_tower.items() if k != "wipe_tower_extra_spacing"}
o_tu, _, _ = g.build(unreadable, {"tip_step": 0, "tower": 1})
check("tower 1: spacing it cannot read is set to 100 (the minimum, never wider)",
      o_tu.get("wipe_tower_extra_spacing") == {i: 100 for i in range(1, 6)}, str(o_tu.get("wipe_tower_extra_spacing")))
check("tower 1: sparse bridges 10 -> 15 mm on every slot",
      o_t1.get("wipe_tower_bridging") == {i: 15 for i in range(1, 6)}, str(o_t1.get("wipe_tower_bridging")))
check("tower 1: report says what changed", any(r.startswith("tower 1 (compact): width 60 -> 50 mm, purge line spacing 110 -> 100 %") for r in rep_t1), str([r for r in rep_t1 if "tower" in r]))
check("tower 1: purge per slot unchanged",
      o_t1.get("filament_minimal_purge_on_wipe_tower") == o_t0.get("filament_minimal_purge_on_wipe_tower")
      and o_t1.get("filament_purge_multiplier") == o_t0.get("filament_purge_multiplier"))
check("the tower stays on, and No sparse layers is left to the print profile when no switch is given",
      o_t1.get("wipe_tower") is True and "wipe_tower_no_sparse_layers" not in o_t1)
for on in (True, False):
    o_ns, _, w_ns = g.build(dict(prusa_tower, wipe_tower_no_sparse_layers=on), {"tip_step": 0, "tower": 1})
    check(f"No sparse layers {'on: kept, with a collision warning' if on else 'off: no warning'}; nothing else changes",
          any("toolhead can hit the print" in w for w in w_ns) == on and o_ns == o_t1, str(w_ns)[:200])
    o_sw, _, w_sw = g.build(dict(prusa_tower, wipe_tower_no_sparse_layers=not on), {"tip_step": 0, "tower": 1, "no_sparse_layers": on})
    check(f"goal's switch {'on: set, with the warning' if on else 'off: set to off, no warning'}, whatever the profile says",
          o_sw.get("wipe_tower_no_sparse_layers") is on and any("toolhead can hit the print" in w for w in w_sw) == on, str(w_sw)[:200])
small_tower = dict(mixed, wipe_tower_width=40.0, wipe_tower_extra_spacing=["100%"] * 5, wipe_tower_bridging=[20.0] * 5)
o_ts, rep_ts, _ = g.build(small_tower, {"tip_step": 0, "tower": 1})
check("tower 1 never enlarges a tower that is already smaller", not any(k in o_ts for k in TOWER_KEYS)
      and any("already compact" in r for r in rep_ts), str({k: o_ts.get(k) for k in TOWER_KEYS}))
o_tx, _, _ = g.build(prusa_tower, {"tip_step": 0, "tower": 7})
check("tower out of range is clamped to 1, not an error", o_tx.get("wipe_tower_width") == 50)
warn_mix = g.build(mixed, {"tip_step": 0})[2]
check("PLA+PETG warning says 'loaded' and points to Unused slots",
      any("PLA and PETG-type filaments loaded" in w and "Unused slots" in w for w in warn_mix), str(warn_mix)[:200])

# --- Slot colours left at PrusaSlicer's MMU3 defaults: warn, change nothing ------------------
DEFAULTS = ["#FF8000", "#DB5182", "#3EC0FF", "#FF4F4F", "#FBEB7D"]
ph = dict(mixed, extruder_colour=list(DEFAULTS))
o_ph, _, w_ph = g.build(ph, {"tip_step": 0})
check("default slot colours: warning names the slots and says to set them",
      any(w.startswith("slots 1, 2, 3, 4, 5 still have PrusaSlicer's default colours") and "actually loaded" in w for w in w_ph),
      str([w for w in w_ph if "default" in w])[:200])
ph_lower = dict(mixed, extruder_colour=[c.lower() for c in DEFAULTS])
check("default colours found in lower case too", any("default colours" in w for w in g.build(ph_lower, {"tip_step": 0})[2]))
ph_skip = dict(ph)
check("only active slots count (Unused slots 345 -> slots 1, 2)",
      any(w.startswith("slots 1, 2 still have") for w in g.build(ph_skip, {"tip_step": 0, "skip": 345})[2]))
one = dict(mixed, extruder_colour=["#FF8000", "#000000", "#FFFFFF", "#0000FF", "#FF0000"])
check("one slot that happens to be #FF8000 is not a warning",
      not any("default colours" in w for w in g.build(one, {"tip_step": 0})[2]))
real = dict(mixed, extruder_colour=["#000000", "#FFFFFF", "#0000FF", "#FF0000", "#FFFF00"])
check("real colours: no default-colour warning", not any("default colours" in w for w in g.build(real, {"tip_step": 0})[2]))

check("tip pushes recorded: stock 2 cooling moves with one stamp back to where ramming left the tip",
      recs and recs[0]["pushes"] == [20.0, 50.0, 5.0, 20.0] and recs[0]["deepest"] == 0.0,
      f"{recs[0]['pushes']} deepest {recs[0]['deepest']}" if recs else "")

print("\nall passed" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
