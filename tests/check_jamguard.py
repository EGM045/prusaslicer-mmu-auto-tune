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


def warnings(extra):
    cfg = dict(run_modes.CONFIG, **extra)
    _, _, warn = g.build(cfg, {})
    return [w for w in warn if "ramming" in w or "cooling" in w or "rams at" in w]


RAM = "250 100 40.1613 40.3548 40.4516 40.3548 40.2581| 0.05 40.1483 0.45 40.3419"
safe = {"filament_cooling_moves": [2] * 5, "filament_ramming_parameters": [RAM] * 5,
        "filament_ramming_temperature_delta": [-20] * 5}
check("Prusa's Core One tip settings raise no tip warning", warnings(safe) == [], str(warnings(safe)))
w = warnings(dict(safe, filament_cooling_moves=[2, 0, 2, 2, 2]))
check("no cooling moves on slot 2 warns for slot 2 only", len(w) == 1 and "slot 2" in w[0], str(w))
w = warnings(dict(safe, filament_ramming_parameters=[RAM, RAM, "250 100 0 0 0", RAM, RAM]))
check("zero ramming on slot 3 warns", len(w) == 1 and "slot 3" in w[0], str(w))
w = warnings(dict(safe, filament_ramming_temperature_delta=[-20, -20, -20, -60, -20]))
check("ramming below 170 C on slot 4 warns", len(w) == 1 and "slot 4" in w[0], str(w))
core_one = "G90 ; use absolute coordinates\nM302 S155 ; lower cold extrusion limit to 155C\nG28"
w = warnings(dict(safe, filament_ramming_temperature_delta=[-20, -20, -20, -60, -20], start_gcode=core_one))
check("ramming at 165 C is fine when the start G-code sets M302 S155", w == [], str(w))
w = warnings(dict(safe, filament_ramming_temperature_delta=[-20, -20, -20, -80, -20], start_gcode=core_one))
check("ramming at 145 C warns against the start G-code's 155 C", len(w) == 1 and "155 C" in w[0], str(w))
_, _, all_w = g.build(dict(run_modes.CONFIG, **dict(safe, filament_cooling_moves=[2, 0, 2, 2, 2])), {"skip": 2})
check("a skipped slot raises no tip warning", not any("slot 2" in x for x in all_w), str(all_w))

check("tip pushes recorded: stock 2 cooling moves with one stamp back to where ramming left the tip",
      recs and recs[0]["pushes"] == [20.0, 50.0, 5.0, 20.0] and recs[0]["deepest"] == 0.0,
      f"{recs[0]['pushes']} deepest {recs[0]['deepest']}" if recs else "")

print("\nall passed" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
