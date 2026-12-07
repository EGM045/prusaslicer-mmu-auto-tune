# Offline checks for the colour model in src/purge_model.lua: the colour difference
# formula, the dilution score's anchors, and that no change gets less purge than the
# original lightness/chroma score gave it.
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/check_model.py
"""
import itertools
import random
import sys
from pathlib import Path

from lupa import LuaRuntime

SRC = Path(__file__).resolve().parent.parent / "src"
lua = LuaRuntime(unpack_returned_tuples=True)
lua.execute(f'package.path = "{SRC}/?.lua;" .. package.path')
pm = lua.eval('(require("purge_model"))')

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(name)


# CIEDE2000 test pairs from Sharma, Wu and Dalal (2005), Table 1.
SHARMA = [
    ((50, 2.6772, -79.7751), (50, 0, -82.7485), 2.0425),
    ((50, 3.1571, -77.2803), (50, 0, -82.7485), 2.8615),
    ((50, 2.8361, -74.0200), (50, 0, -82.7485), 3.4412),
    ((50, -1.3802, -84.2814), (50, 0, -82.7485), 1.0000),
    ((50, 0, 0), (50, -1, 2), 2.3669),
    ((50, 2.49, -0.001), (50, -2.49, 0.0009), 7.1792),
    ((60.2574, -34.0099, 36.2677), (60.4626, -34.1751, 39.4387), 1.2644),
    ((22.7233, 20.0904, -46.6940), (23.0331, 14.9730, -42.5619), 2.0373),
]
worst = max(abs(pm.de2000(*a, *b) - want) for a, b, want in SHARMA)
check("CIEDE2000 matches the published test pairs", worst < 1e-3, f"worst error {worst:.5f}")

need = lambda f, t: pm.need(f, t)
check("black -> white keeps the original 315", round(need("#000000", "#FFFFFF")) == 315)
check("white -> black stays at the floor", round(need("#FFFFFF", "#000000")) == pm.FLOOR)

floor = pm.FLOOR
old = lambda f, t: floor + pm.lab_gap_extra(f, t)
rng = random.Random(1)
cols = ["#%02X%02X%02X" % tuple(rng.randrange(256) for _ in range(3)) for _ in range(40)]
cols += ["#000000", "#FFFFFF", "#1A1A1A", "#F5F5F5", "#FF0000", "#00FF00", "#0000FF", "#FFFF00", "#808080"]
short = [(f, t) for f, t in itertools.permutations(cols, 2) if need(f, t) + 1e-9 < min(old(f, t), 450)]
check("no change gets less purge than the original score", not short,
      f"{len(cols) * (len(cols) - 1)} pairs, {len(short)} short" + (f", e.g. {short[0]}" if short else ""))

for name, f in [("blue", "#0047AB"), ("red", "#C8102E"), ("green", "#00A651")]:
    check(f"{name} -> white gets at least black -> white", need(f, "#F5F5F5") >= need("#1A1A1A", "#F5F5F5"),
          f"{need(f, '#F5F5F5'):.0f} vs {need('#1A1A1A', '#F5F5F5'):.0f}")
check("red -> green costs more than white -> green (a hue change shows)",
      need("#C8102E", "#00A651") > need("#F5F5F5", "#00A651") + 50,
      f"{need('#C8102E', '#00A651'):.0f} vs {need('#F5F5F5', '#00A651'):.0f}")
check("grey -> white costs less than black -> white",
      need("#808080", "#FFFFFF") < need("#000000", "#FFFFFF") - 50,
      f"{need('#808080', '#FFFFFF'):.0f} vs {need('#000000', '#FFFFFF'):.0f}")
check("same colour needs no extra", pm.dilution("#3EC0FF", "#3EC0FF") == 0)

print(f"\n{len(failures)} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
