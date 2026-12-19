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
import re
import os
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

# --- --above: filler changes link the tested ones, at the full model, never read ---------
FM = [0, 95, 99, 99, 95, 0, 120, 115, 292, 115, 0, 320, 316, 114, 292, 0]   # 4 slots, row = from
tested = [(1, 2), (1, 3), (1, 4), (3, 2), (3, 4), (4, 2), (4, 3)]
fill = pl.fillers(tested, FM, 4)
check("fillers: the cheapest untested changes that let the tested ones chain", fill == [(2, 1), (2, 1)], str(fill))
check("fillers: the tested changes plus fillers chain", sorted(pt.euler_order(tested + fill)) == sorted(tested + fill))
check("fillers: none needed when the changes already chain", pl.fillers([(1, 2), (2, 1)], FM, 4) == [])
FT = dict(TEST, prints=[{"number": 1, "level": 100, "key": "100", "bands": [
    {"pair": [1, 2], "model": 300, "purge": 300}, {"pair": [2, 1], "model": 95, "purge": 95, "filler": True}]}])
with contextlib.redirect_stdout(io.StringIO()):
    fe, _ = calibrate.ladder_entries(FT, calibrate.parse_marks(["100=12"]), set())
check("calibrate: filler bands need no mark and record nothing", len(fe) == 1 and fe[0]["model"] == 300)
check("calibrate: a mark on a filler band is refused", refused(calibrate.ladder_entries, FT, {("100", (2, 1))}, set()))

# --- PrusaSlicer purges whole tower lines: readings record what was really purged ----------
PT = dict(TEST, prints=[{"number": 1, "level": 60, "key": "60", "bands": [
    {"pair": [1, 3], "model": 292, "purge": 176, "printed": 193.7},
    {"pair": [3, 2], "model": 347, "purge": 209, "printed": 207.0}]}])
with contextlib.redirect_stdout(io.StringIO()):
    pe, _ = calibrate.ladder_entries(PT, calibrate.parse_marks(["60=13,32"]), set())
check("calibrate: sharp records the purge really printed when it was more than planned (176 planned, 193.7 printed)",
      pe[0]["clean"] == 193.7, str(pe[0]["clean"]))
check("calibrate: sharp keeps the planned purge when less was printed (never claims less than planned)",
      pe[1]["clean"] == 209.0, str(pe[1]["clean"]))
gl = ["; CP TOOLCHANGE WIPE", "G1 X50 E4.5", "G1 Y1 E0.1", "G1 X10 E8.3", "; CP TOOLCHANGE END", "G1 X90 E30"]
check("ladder: one tower purge line is the longest purge line, not other moves",
      abs(pl.purge_line(gl) - 8.3 * 3.14159265 * 0.875 ** 2) < 0.01, f"{pl.purge_line(gl):.2f}")

# --- defaults from the project open in PrusaSlicer ------------------------------------------
check("default slots: every slot of the most common type", pl.default_slots(["PLA", "PLA", "PLA", "PLA", "ASA"]) == [1, 2, 3, 4])
check("default slots: a tie goes to the type of the lower slot", pl.default_slots(["PETG", "PLA", "PLA", "PETG"]) == [1, 4])
lua_list = set(re.findall(r'"(#[0-9A-F]{6})"', re.search(r"M\.PLACEHOLDER_COLOURS = \{([^}]*)\}",
                                                       (pl.ROOT / "src/tune.lua").read_text()).group(1)))
check("ladder refuses the same default colours the goal warns about",
      pl.placeholder_colours() == lua_list and len(lua_list) == 5, str(pl.placeholder_colours()))
with tempfile.TemporaryDirectory() as home:
    old = os.environ.get("HOME")
    os.environ["HOME"] = home
    try:
        check("current project: none when PrusaSlicer 3 has no autosave", pl.current_project() is None)
        base = Path(home) / "Library/Application Support/PrusaSlicer3-dev"
        (base / "backup_projects").mkdir(parents=True)
        (base / "presets").mkdir()
        older, newer = base / "backup_projects/a.3mf", base / "backup_projects/b.3mf"
        older.write_bytes(b"x")
        newer.write_bytes(b"y")
        os.utime(older, (1, 1))
        (base / "presets/preset-last-selection.json").write_text(
            json.dumps({"hw_config": {"config_name": "Prusa CORE One & One+ MMU3 0.6 HF"}}))
        cur = pl.current_project()
        check("current project: the newest autosave and the printer selected",
              cur == (newer, "Prusa CORE One & One+ MMU3 0.6 HF"), str(cur))
    finally:
        if old is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = old

# --- ladder readings drive the matrix exactly --------------------------------------------
cfg = dict(run_modes.CONFIG, printer_model="COREONEMMU3", wiping_volumes_use_custom_matrix=False)
SL = {i + 1: {"colour": cfg["extruder_colour"][i], "type": "PLA", "vendor": cfg["filament_vendor"][i]} for i in range(5)}
model, n = Goal(baseline=False).matrix(cfg, {})
TEST["slots"] = {str(k): v for k, v in SL.items()}
r, _ = read(marks_for({**all_sharp, **{(1, 2): "sst"}}))
f = Path(tempfile.mkdtemp()) / "m.json"
f.write_text(json.dumps({"version": 1, "entries": list(r.values())}))
cal, _ = Goal(f).matrix(cfg, {})
check("matrix uses the ladder purge as is (no margin)", cal[0 * n + 1] == P((1, 2), 75) and cal[1 * n + 0] == P((2, 1), 50),
      f"1>2 {cal[1]:.0f}, 2>1 {cal[n]:.0f}")


def lab_lc(hexstr):
    """CIE L*, C* (D65) of an sRGB hex, worked out here independently of the Lua code."""
    h = hexstr.lstrip("#")
    lin = [(c / 12.92) if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in (int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))]
    x = (0.4124 * lin[0] + 0.3576 * lin[1] + 0.1805 * lin[2]) / 0.95047
    y = 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
    z = (0.0193 * lin[0] + 0.1192 * lin[1] + 0.9505 * lin[2]) / 1.08883
    f = lambda v: v ** (1 / 3) if v > 216 / 24389 else (24389 / 27 * v + 16) / 116  # noqa: E731
    return 116 * f(y) - 16, math.hypot(500 * (f(x) - f(y)), 200 * (f(y) - f(z)))


def cls(a, b):
    Lf, Cf = lab_lc(SL[a]["colour"])
    src = "dark" if Lf < 30 else ("strong" if Lf < 50 or Cf > 50 else "weak")
    return src + " into " + ("light" if lab_lc(SL[b]["colour"])[0] > 70 else "dark")


# Untested changes keep the model, except in a colour class the ladder showed clean at less
# (at least 2 changes sharp, none tinted, none above the model): there they go to the worst
# sharp / model ratio of the class + 0.2, never below the floor of 95.
worst, count = {}, {}
for (a, b), e in r.items():
    k = cls(a, b)
    worst[k] = max(worst.get(k, 0), e["clean"] / e["model"])
    count[k] = count.get(k, 0) + 1
ratio = {k: w + 0.2 for k, w in worst.items() if count[k] >= 2 and w + 0.2 < 1}


def expect(a, b):
    m = model[(a - 1) * n + b - 1]
    rr = ratio.get(cls(a, b))
    return math.ceil(max(m * rr, 95) - 1e-6) if rr and m > 95 else m


untested = [(a, b) for a in range(1, 6) for b in range(1, 6) if a != b and (a, b) not in MODEL]
check("changes the ladder didn't test: the model, or their class's measured ratio + one step",
      all(cal[(a - 1) * n + b - 1] == expect(a, b) for a, b in untested),
      str({p: (cal[(p[0] - 1) * n + p[1] - 1], expect(*p)) for p in untested}))
check("this ladder lowered at least one untested change (sharp at 50 %)", any(expect(*p) < model[(p[0] - 1) * n + p[1] - 1] for p in untested))

# --- reading sheet: a band PrusaSlicer purged above its ladder purge shows what it purged
v, note = pl.shown_purge({"purge": 29, "printed": 66.3, "least": True})
check("sheet: a band below PrusaSlicer's least purge shows what was purged and says so",
      v == 66.3 and "asked 29" in note, f"{v} {note}")
v, note = pl.shown_purge({"purge": 95, "printed": 101.2, "least": False})
check("sheet: a band within rounding shows its ladder purge", v == 95 and note == "", f"{v} {note}")

print("\nall passed" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
