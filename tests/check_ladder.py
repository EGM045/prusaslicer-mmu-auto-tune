# Offline checks for the purge ladder (tools/purge_ladder.py) and reading its results
# (tools/calibrate.py --sharp/--tint). No slicing: the planning and reading rules only.
"""
Run with a Python that has lupa installed (pip install lupa):
  python -I tests/check_ladder.py
"""
import contextlib
import io
import json
import math
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))
import calibrate  # noqa: E402
import purge_ladder as pl  # noqa: E402
import purge_test as pt  # noqa: E402
import run_modes  # noqa: E402
from matrix import Goal  # noqa: E402

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not ok:
        failures.append(name)


def refused(fn, *a):
    try:
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            fn(*a)
    except SystemExit:
        return True
    return False


# --- planning ---------------------------------------------------------------------------
check("band top must pass 1.5 x model, 150 past the purge and 350",
      pl.target(300, 150) == 450 and pl.target(300, 400) == 550 and pl.target(95, 48) == 350)
check("a band reaches its target from its first reading", all(
    first + (pl.layers_for(m, v, first, 38.5) - 1) * 38.5 >= pl.target(m, v)
    for m, v, first in [(362, 181, 200), (95, 48, 62), (314, 314, 330)]))
check("a band is at least 10 layers", pl.layers_for(95, 95, 400, 38.5) == 10)
check("print numbers as raised marks on the base", [sum(pl.base_flags(k)) for k in (1, 2, 3, 4)] == [1, 2, 3, 4]
      and len(pl.base_flags(3)) == pt.BASE_LAYERS)
lay = pl.layout_for([(1, 2), (2, 1)], [11, 12], 2)
check("layout: base, one band per change, closing band", [(s, f, len(x)) for s, f, x in lay]
      == [(1, 1, pt.BASE_LAYERS), (2, pt.BASE_LAYERS + 1, 11), (1, pt.BASE_LAYERS + 12, 12), (2, pt.BASE_LAYERS + 24, pt.END_LAYERS)])

# --- reading the marks --------------------------------------------------------------------
SLOTS = {str(i + 1): {"colour": c, "type": "PLA", "vendor": "Generic"}
         for i, c in enumerate(["#000000", "#FFFFFF", "#0000FF"])}
MODEL = {(1, 2): 314, (2, 1): 95, (1, 3): 292, (3, 1): 115, (2, 3): 120, (3, 2): 347}
CHAIN = list(MODEL)
LEVELS = (100, 75, 50)
TEST = {"ladder": True, "printer": "COREONEMMU3", "purging": 80, "template": "t.3mf", "slots": SLOTS,
        "prints": [{"number": i + 1, "level": lv, "bands": [
            {"pair": list(p), "model": MODEL[p], "purge": math.ceil(MODEL[p] * lv / 100)} for p in CHAIN]}
            for i, lv in enumerate(LEVELS)]}
P = lambda p, lv: math.ceil(MODEL[p] * lv / 100)  # noqa: E731


def read(marks):
    sharp = {(lv, p) for (lv, p), m in marks.items() if m == "s"}
    tint = {(lv, p) for (lv, p), m in marks.items() if m == "t"}
    with contextlib.redirect_stdout(io.StringIO()):
        entries, notes = calibrate.ladder_entries(TEST, sharp, tint)
    return {(int(next(k for k, v in TEST["slots"].items() if v == e["from"])), int(next(k for k, v in TEST["slots"].items() if v == e["to"]))): e
            for e in entries}, notes


def marks_for(table):
    """table: {pair: 'sst'} sharp/tint at 100, 75, 50."""
    return {(lv, p): table[p][i] for p in CHAIN for i, lv in enumerate(LEVELS)}


all_sharp = {p: "sss" for p in CHAIN}
r, notes = read(marks_for(all_sharp))
check("sharp everywhere: the smallest purge, nothing added",
      all(r[p]["clean"] == P(p, 50) and r[p]["margin"] == 0 for p in CHAIN))
check("sharp at the smallest purge suggests going lower", all(any("smaller purges" in n for n in note) for note in notes))
t = {**all_sharp, **{(1, 2): "sst", (2, 1): "stt"}}
r, _ = read(marks_for(t))
check("tint at 50, sharp at 75 and 100: the 75 % purge", r[(1, 2)]["clean"] == P((1, 2), 75))
check("tint at 50 and 75: the 100 % purge", r[(2, 1)]["clean"] == P((2, 1), 100))
t = {**all_sharp, **{(1, 3): "sts"}}
r, notes = read(marks_for(t))
check("sharp at 50 but tint at 75: the purge from which it was always sharp (100 %)",
      r[(1, 3)]["clean"] == P((1, 3), 100) and any("tint above it" in n for note in notes for n in note))
t = {**all_sharp, **{(3, 2): "ttt"}}
r, notes = read(marks_for(t))
e = r[(3, 2)]
check("tint at every purge: at least the biggest purge plus a step, and a follow-up ladder",
      e["clean"] is None and e["above"] == P((3, 2), 100) and e["margin"] >= 0.25 * MODEL[(3, 2)]
      and any("--levels 125,150" in n for note in notes for n in note), str(e))
partial = {k: v for k, v in marks_for(all_sharp).items() if k[0] != 75}
r, _ = read(partial)
check("a print not read at all (no marks) is left out", all(set(r[p]["read"]) == {"100", "50"} for p in CHAIN))
missing = dict(marks_for(all_sharp))
missing.pop((75, (1, 2)))
check("a read print with an unmarked band is refused", refused(read, missing))
check("a band marked both sharp and tint is refused",
      refused(calibrate.ladder_entries, TEST, {(100, (1, 2))}, {(100, (1, 2))}))
check("marks parse as level=pairs", calibrate.parse_marks(["75=12,21", "50=13"]) == {("75", (1, 2)), ("75", (2, 1)), ("50", (1, 3))})
check("a level not in the ladder is refused", refused(calibrate.ladder_entries, TEST, {(60, (1, 2))}, set()))

# --- one fixed-purge print (--fixed 65: Prusa's own purge on every change) ------------------
FIXED = dict(TEST, prints=[{"number": 1, "key": "65mm3", "label": "65 mm3 every change", "level": None, "fixed": 65,
                            "bands": [{"pair": list(p), "model": MODEL[p], "purge": 65} for p in CHAIN]}])
check("fixed print: marks parse by its key", calibrate.parse_marks(["65MM3=12,21"]) == {("65mm3", (1, 2)), ("65mm3", (2, 1))})
fs = calibrate.parse_marks(["65mm3=" + ",".join(f"{a}{b}" for a, b in CHAIN if (a, b) != (3, 2))])
ft = calibrate.parse_marks(["65mm3=32"])
with contextlib.redirect_stdout(io.StringIO()):
    fe, fn = calibrate.ladder_entries(FIXED, fs, ft)
fe = {(int(next(k for k, v in SLOTS.items() if v == e["from"])), int(next(k for k, v in SLOTS.items() if v == e["to"]))): (e, n)
      for e, n in zip(fe, fn)}
check("fixed print: sharp records 65 mm3 with no margin",
      all(fe[p][0]["clean"] == 65 and fe[p][0]["margin"] == 0 for p in CHAIN if p != (3, 2)))
check("fixed print: sharp suggests trying less with --fixed", any("--fixed 48" in n for n in fe[(1, 2)][1]), str(fe[(1, 2)][1]))
e, n = fe[(3, 2)]
check("fixed print: tint gives at least 65 + a quarter of the model and a ladder at 100/125 %",
      e["clean"] is None and e["above"] == 65 and e["margin"] == 0.25 * MODEL[(3, 2)]
      and any("--levels 100,125" in x for x in n), f"{e['margin']} {n}")
check("fixed print: describe shows its key", "65mm3:tint" in calibrate.describe(e), calibrate.describe(e))
check("fixed print: another key is refused", refused(calibrate.ladder_entries, FIXED, {("100", (1, 2))}, set()))

# --- ladder readings drive the matrix exactly --------------------------------------------
cfg = dict(run_modes.CONFIG, printer_model="COREONEMMU3", wiping_volumes_use_custom_matrix=False)
SL = {i + 1: {"colour": cfg["extruder_colour"][i], "type": "PLA", "vendor": cfg["filament_vendor"][i]} for i in range(5)}
model, n = Goal().matrix(cfg, {})
TEST["slots"] = {str(k): v for k, v in SL.items()}
r, _ = read(marks_for({**all_sharp, **{(1, 2): "sst"}}))
f = Path(tempfile.mkdtemp()) / "m.json"
f.write_text(json.dumps({"version": 1, "entries": list(r.values())}))
cal, _ = Goal(f).matrix(cfg, {})
check("matrix uses the ladder purge as is (no margin)", cal[0 * n + 1] == P((1, 2), 75) and cal[1 * n + 0] == P((2, 1), 50),
      f"1>2 {cal[1]:.0f}, 2>1 {cal[n]:.0f}")
check("changes the ladder didn't test keep the model",
      all(cal[(a - 1) * n + b - 1] == model[(a - 1) * n + b - 1] for a in range(1, 6) for b in range(1, 6)
          if a != b and (a, b) not in MODEL))

print("\nall passed" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
