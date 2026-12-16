# Offline checks for tools/purge_check.py: reading tool changes out of G-code, purge
# before the first wall, and the per-pair purge PrusaSlicer will use for a project.
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/check_purge_tools.py
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
import run_modes  # noqa: E402
import purge_check as pc  # noqa: E402
from matrix import Goal  # noqa: E402

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(name)


A = pc.FILAMENT_AREA


def change(to, wipe_e, tower_e, infill_e=0.0, z=0.4):
    """One tool change as PrusaSlicer 3.0 writes it: ramming, unload, load, purge lines,
    END, then the layer's tower lines by the new filament, optional purge infill, a wall."""
    return "\n".join([
        f";Z:{z}",
        "; CP TOOLCHANGE START",
        "; CP TOOLCHANGE UNLOAD",
        "G1 X10 E5",           # ramming: not purge
        "G1 E-15",
        f"T{to - 1}",
        "; CP TOOLCHANGE LOAD",
        "G1 E30",               # loading: not counted
        "; CP TOOLCHANGE WIPE",
        f"G1 X20 E{wipe_e}",
        "; CP TOOLCHANGE END",
        ";TYPE:Wipe tower",
        f"G1 X30 E{tower_e}",
        ";TYPE:Internal infill",
        f"G1 X40 E{infill_e}",
        ";TYPE:Perimeter",
        "G1 X50 E7",            # the first wall: never counted
        ";TYPE:Internal infill",
        "G1 X60 E9",            # infill after the wall: not purge before the wall
    ])


base = "T0\n" + change(2, 40, 10) + "\n" + change(1, 30, 5)
chs = pc.changes(base)
check("two changes read, slots 1 -> 2 -> 1", [(c["from"], c["to"]) for c in chs] == [(1, 2), (2, 1)], str(chs))
check("purge lines counted from the WIPE marker only", abs(chs[0]["wipe_mm3"] - 40 * A) < 1e-6, f"{chs[0]['wipe_mm3']:.1f}")
check("tower lines after END count, the wall and later infill do not", abs(chs[0]["after_mm3"] - 10 * A) < 1e-6,
      f"{chs[0]['after_mm3']:.1f}")

same = "T0\n" + change(2, 40, 10) + "\n" + change(1, 30, 5)
_, _, short = pc.compare(base, same)
check("identical G-code: nothing short", short == [])
moved = "T0\n" + change(2, 25, 10, infill_e=15) + "\n" + change(1, 30, 5)
_, _, short = pc.compare(base, moved)
check("purge moved into infill printed before the wall: not short", short == [], str(short))
less = "T0\n" + change(2, 25, 10) + "\n" + change(1, 30, 5)
_, _, short = pc.compare(base, less)
check("less purge before the wall: caught", len(short) == 1 and (short[0]["from"], short[0]["to"]) == (1, 2), str(short))
try:
    pc.compare(base, "T0\n" + change(2, 40, 10))
    check("different prints refused", False)
except ValueError:
    check("different prints refused", True)


def project(floor, mult, matrix=None, custom=False, layer=None):
    config = {"filament_settings": {"filament_minimal_purge_on_wipe_tower": floor,
                                    "filament_purge_multiplier": mult,
                                    "extruder_colour": ["#000000", "#FFFFFF"], "filament_type": ["PLA", "PLA"]},
              "printer_settings": {"multimaterial_purging": 80},
              "project_settings": {"wiping_volumes_use_custom_matrix": custom,
                                   "wiping_volumes_matrix": matrix or [0, 0, 0, 0]}}
    if layer:
        config["macro_overrides"] = {pc.mx.GOAL_KEY: layer}
    return {"config_containers": [{"configuration": config}]}


_, _, n, purge = pc.settings(project([15, 15], ["81.25%", "81.25%"]))
check("no custom matrix: purge = multiplier x base", n == 2 and purge[(1, 2)] == 65 and purge[(2, 1)] == 65, str(purge))
_, _, _, purge = pc.settings(project([15, 100], ["81.25%", "81.25%"]))
check("the minimal purge of the loaded slot is a floor", purge[(1, 2)] == 100 and purge[(2, 1)] == 65, str(purge))
_, _, _, purge = pc.settings(project([15, 15], ["81.25%", "81.25%"], [0, 300, 90, 0], custom=True))
check("custom matrix: purge per pair", purge[(1, 2)] == 300 and purge[(2, 1)] == 90, str(purge))
layer = {"params": {}, "slot_overrides": {"filament_minimal_purge_on_wipe_tower": [15.0, 320.0],
                                          "filament_purge_multiplier": [{"is_percent": True, "value": 120.0}, 400.0]}}
_, _, _, purge = pc.settings(project([15, 15], ["81.25%", "81.25%"], layer=layer))
check("the goal's stored values win over the profile", purge[(1, 2)] == 320 and purge[(2, 1)] == 96, str(purge))

# need(): every slot counts, even one listed in Unused slots.
goal = Goal()
flat = dict(run_modes.CONFIG)
needs = pc.need(goal, flat, {"skip": 5}, 5)
all_needs = pc.need(goal, flat, {}, 5)
check("need ignores Unused slots (a wrongly skipped slot is still checked)", needs == all_needs)
# run_modes.CONFIG: slot 1 near-white #EBF7FF, slot 2 black.
check("need per pair: black -> near-white needs more than near-white -> black",
      all_needs[(2, 1)] > all_needs[(1, 2)], str({k: v for k, v in all_needs.items() if k in ((1, 2), (2, 1))}))

print()
print("all passed" if not failures else f"{len(failures)} FAILED: {failures}")
sys.exit(1 if failures else 0)
