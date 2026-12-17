# Records what you read off a printed purge ladder or purge test, so the purge matrix uses your
# printer's numbers.
"""
Purge ladder (tools/purge_ladder.py): mark every band of every print you read as sharp or
tint. The reading sheet (out/purge_ladder.html) writes the command for you:

    python3 -I tools/calibrate.py out/purge_ladder.json --sharp 100=12,21 --tint 100=13 --sharp 50=21 --tint 50=12,13

Each change gets the smallest purge that printed sharp, as long as every bigger purge of
that change printed sharp too (otherwise the smallest purge from which on it was always
sharp). Nothing is added: the ladder purged on the tower exactly as a normal print does.
A change that tinted even at the biggest purge gets that purge plus one more step, and
needs a follow-up ladder with bigger purges.

Purge test (tools/purge_test.py, the fade tube): note for each band where it first
looks exactly like its clean top. Then:

    python3 -I tools/calibrate.py out/purge_test.json --clean 12=250,21=>,13=180

Each entry is the from-slot and to-slot digits of a change, then:
  a number  the purge (mm3) where the band looks clean; read it off the stripes
            (first stripe 100-200, second 300-400, third 500-600)
  >         the band never looks clean, not even at its top

The number is rounded up to the first layer at or above it, then one layer of margin is
added (--margin to change it). A band that never looks clean counts as "more than its top".

The measurements go to local/measurements.json, keyed by printer, nozzle and the two
filaments (colour, type, vendor), so they apply to any project with the same filaments.
tools/matrix.py uses that file from then on:
  - a measured change gets clean + margin (purge strength above 100 % raises it, below never lowers it);
  - a change that never looked clean gets at least its band top + margin;
  - every change you did not measure is raised by how far the colour model fell short on
    your worst change measured clean, and is never lowered.

    python3 -I tools/calibrate.py --list           # show what is recorded
    python3 -I tools/calibrate.py --remove 12 out/purge_test.json   # forget a change
"""
import argparse
import datetime
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT = ROOT / "local/measurements.json"


def parse_clean(text):
    """'12=250,21=>' -> {(1, 2): 250.0, (2, 1): '>'}"""
    out = {}
    for item in filter(None, (x.strip() for x in text.split(","))):
        pair, sep, value = item.partition("=")
        pair, value = pair.strip(), value.strip()
        if not sep or len(pair) != 2 or not pair.isdigit() or pair[0] == pair[1]:
            sys.exit(f"can't read '{item}': write from-slot and to-slot digits, '=', then mm3 or '>' (e.g. 12=250)")
        key = (int(pair[0]), int(pair[1]))
        if value == ">":
            out[key] = ">"
        else:
            try:
                out[key] = float(value)
            except ValueError:
                sys.exit(f"can't read '{item}': the value must be mm3 (e.g. 250) or '>'")
            if out[key] <= 0:
                sys.exit(f"'{item}': the purge must be above 0")
    return out


def measure(band, value, margin):
    """One measurement from a band's readings and the value read off the print."""
    readings = band["readings"]
    if not readings:
        sys.exit(f"change {band['pair'][0]}>{band['pair'][1]} has no readings in the test file")
    if value == ">":
        return {"clean": None, "above": readings[-1], "margin": margin}
    at = next((r for r in readings if r >= value - 1e-9), None)
    if at is None:
        sys.exit(f"change {band['pair'][0]}>{band['pair'][1]}: {value:g} mm3 is past the band's top "
                 f"({readings[-1]:.0f}); if it never looked clean, write '>'")
    return {"clean": at, "above": None, "margin": margin}


def nozzle_of(e):
    """Same rule as src/measured.lua: missing -> hf when purging is 200 or more, else standard."""
    if e.get("nozzle"):
        return str(e["nozzle"]).lower()
    return "hf" if float(e.get("purging") or 0) >= 200 else "standard"


def identity(e):
    f, t = e["from"], e["to"]
    return (e.get("printer", ""), round(float(e.get("purging") or 0)), nozzle_of(e), e.get("diameter"),
            f["colour"].upper(), f["type"].upper(), f.get("vendor", "").lower(),
            t["colour"].upper(), t["type"].upper(), t.get("vendor", "").lower())


def load(path):
    if path.exists():
        data = json.loads(path.read_text())
        if not isinstance(data, dict) or not isinstance(data.get("entries"), list):
            sys.exit(f"{path} is not a measurements file")
        return data
    return {"version": 1, "entries": []}


def entries_for(test, clean, margin):
    bands = {tuple(b["pair"]): b for b in test["bands"]}
    out = []
    for pair, value in clean.items():
        if pair not in bands:
            sys.exit(f"change {pair[0]}>{pair[1]} is not in this purge test (it has "
                     + ", ".join(f"{a}{b}" for a, b in bands) + ")")
        band = bands[pair]
        m = measure(band, value, margin)
        out.append({"printer": test.get("printer", ""), "purging": test.get("purging"),
                    "nozzle": test.get("nozzle", nozzle_of(test)), "diameter": test.get("diameter"),
                    "from": test["slots"][str(pair[0])], "to": test["slots"][str(pair[1])],
                    "read": value, **m, "model": band["model"],
                    "test": test.get("template", ""), "date": datetime.date.today().isoformat()})
    return out


def parse_marks(items):
    """['100=12,21', '50=13'] -> {('100', (1, 2)), ('100', (2, 1)), ('50', (1, 3))}

    The part before '=' names the print: its level (75) or, for a fixed-purge print, its key (65mm3)."""
    out = set()
    for item in items or []:
        level, sep, pairs = item.partition("=")
        level = level.strip().lower()
        if not sep or not level or not level.isalnum():
            sys.exit(f"can't read '{item}': write the print's purge level, '=', then changes, e.g. 75=12,21")
        for p in filter(None, (x.strip() for x in pairs.split(","))):
            if len(p) != 2 or not p.isdigit() or p[0] == p[1]:
                sys.exit(f"can't read '{p}' in '{item}': a change is from-slot and to-slot digits, e.g. 12")
            out.add((level, (int(p[0]), int(p[1]))))
    return out


def ladder_entries(test, sharp, tint):
    """One measurement per change from the sharp/tint marks of a purge ladder."""
    # Filler bands (purge_ladder.py --above) only link the tested changes: never read.
    bands = {str(p.get("key", p["level"])).lower(): {tuple(b["pair"]): b for b in p["bands"] if not b.get("filler")}
             for p in test["prints"]}
    fixed = {k for k, p in zip(bands, test["prints"]) if p.get("level") is None}
    sharp = {(str(lv).lower(), pair) for lv, pair in sharp}
    tint = {(str(lv).lower(), pair) for lv, pair in tint}

    def name(lv):
        return f"{lv} %" if lv not in fixed else lv.replace("mm3", " mm3")
    both = sharp & tint
    if both:
        sys.exit("marked both sharp and tint: " + ", ".join(f"{lv}={a}{b}" for lv, (a, b) in sorted(both)))
    marks = {k: "sharp" for k in sharp}
    marks.update({k: "tint" for k in tint})
    for lv, pair in marks:
        if lv not in bands:
            sys.exit(f"no print '{lv}' in this test (it has {', '.join(sorted(bands))})")
        if pair not in bands[lv]:
            sys.exit(f"change {pair[0]}>{pair[1]} is not in this ladder")
    read = sorted({lv for lv, _ in marks})
    for lv in read:
        missing = [f"{a}{b}" for (a, b) in bands[lv] if (lv, (a, b)) not in marks]
        if missing:
            sys.exit(f"print {name(lv)}: mark every band, these are missing: {', '.join(missing)}")
    if not read:
        sys.exit("no bands marked")
    def purged(b):
        # PrusaSlicer purges in whole tower lines; record what was really purged when it was more
        # than planned, so a sharp reading never claims less purge than the print got.
        return float(max(b["purge"], b.get("printed", 0.0)))

    out, notes = [], []
    for pair in bands[read[0]]:
        levels = sorted(read, key=lambda lv: bands[lv][pair]["purge"])
        seen = {lv: marks[(lv, pair)] for lv in levels}
        ok = None
        for i, lv in enumerate(levels):
            if all(seen[x] == "sharp" for x in levels[i:]):
                ok = lv
                break
        band = bands[levels[-1]][pair]
        e = {"printer": test.get("printer", ""), "purging": test.get("purging"),
             "from": test["slots"][str(pair[0])], "to": test["slots"][str(pair[1])],
             "read": {str(lv): seen[lv] for lv in levels}, "model": band["model"],
             "test": "ladder " + test.get("template", ""), "tips": (test.get("tips") or {}).get("number") if isinstance(test.get("tips"), dict) else test.get("tips"),
             "nozzle": test.get("nozzle", "standard"), "diameter": test.get("diameter"),
             "date": datetime.date.today().isoformat()}
        note = []
        if ok is not None:
            e.update(clean=purged(bands[ok][pair]), above=None, margin=0.0)
            if ok == levels[0]:
                if ok in fixed:
                    note.append(f"sharp at {bands[ok][pair]['purge']:.0f} mm3, the smallest purge tested: "
                                f"less may still be sharp (tools/purge_ladder.py ... --fixed "
                                f"{max(15, int(bands[ok][pair]['purge'] * 0.75))})")
                else:
                    lower = ",".join(str(max(10, int(round(int(levels[0]) * f)))) for f in (0.75, 0.5))
                    note.append(f"sharp at the smallest purge tested: smaller purges may still be sharp "
                                f"(tools/purge_ladder.py ... --levels {lower})")
            if any(seen[lv] == "sharp" for lv in levels[:levels.index(ok)]):
                note.append("sharp at a smaller purge but tint above it: kept the purge from which it was always sharp")
        else:
            top = purged(band)
            step = top - bands[levels[-2]][pair]["purge"] if len(levels) > 1 else 0.25 * band["model"]
            e.update(clean=None, above=top, margin=float(max(step, 0.25 * band["model"])))
            if levels[-1] in fixed:
                nxt = "100,125" if top < band["model"] else "125,150"
            else:
                nxt = ",".join(str(int(round(int(levels[-1]) * f))) for f in (1.25, 1.5))
            note.append(f"tint even at {top:.0f} mm3: raised to {top + e['margin']:.0f} for now; "
                        f"run tools/purge_ladder.py ... --pairs {pair[0]}{pair[1]} --levels {nxt}")
        out.append(e)
        notes.append(note)
    return out, notes


def describe(e):
    if isinstance(e.get("read"), dict):
        f, t = e["from"], e["to"]
        marks = " ".join(f"{lv}{'%' if lv.isdigit() else ''}:{m}" for lv, m in e["read"].items())
        what = (f"{e['clean']:.0f} mm3" if e["clean"] is not None else f"at least {e['above'] + e['margin']:.0f} mm3")
        nz = "" if nozzle_of(e) == "standard" else f" [{nozzle_of(e)} nozzle]"
        return f"{f['colour']} {f['type']} -> {t['colour']} {t['type']}{nz}: {what} (model {e['model']:.0f}; {marks})"
    f, t = e["from"], e["to"]
    need = (e["clean"] if e["clean"] is not None else e["above"]) + e["margin"]
    what = (f"clean from {e['clean']:.0f}" if e["clean"] is not None else f"never clean (band top {e['above']:.0f})")
    return (f"{f['colour']} {f['type']} -> {t['colour']} {t['type']}: {what} + {e['margin']:.0f} margin = "
            f"{'at least ' if e['clean'] is None else ''}{need:.0f} mm3 (model {e['model']:.0f})")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("test", nargs="?", help="the purge test's readings file (out/purge_test.json)")
    ap.add_argument("--sharp", action="append", help="ladder: bands that printed sharp, e.g. 75=12,21 (repeat per print)")
    ap.add_argument("--tint", action="append", help="ladder: bands that showed any old colour, e.g. 50=13")
    ap.add_argument("--clean", help="purge test: what you read, e.g. 12=250,21=>")
    ap.add_argument("--margin", type=float, help="mm3 added on top (default: one layer of the test)")
    ap.add_argument("--file", default=str(DEFAULT), help="measurements file (default: local/measurements.json)")
    ap.add_argument("--list", action="store_true", help="show the recorded measurements")
    ap.add_argument("--remove", help="forget these changes of the test, e.g. 12,21")
    a = ap.parse_args()
    path = Path(a.file).expanduser()
    data = load(path)

    if a.list:
        if not data["entries"]:
            print(f"no measurements in {path}")
        for e in data["entries"]:
            print(f"{e.get('printer', '')} {e.get('purging', '')}: {describe(e)}  [{e.get('date', '')}]")
        return

    if not a.test or not (a.clean or a.remove or a.sharp or a.tint):
        ap.error("give the readings file and --sharp/--tint (ladder), --clean (purge test) or --remove")
    test = json.loads(Path(a.test).expanduser().read_text())
    if test.get("ladder"):
        if a.clean:
            sys.exit("this is a purge ladder: mark bands with --sharp and --tint")
        if a.remove:
            gone = {identity({"printer": test.get("printer", ""), "purging": test.get("purging"),
                              "nozzle": test.get("nozzle"), "diameter": test.get("diameter"), "from": test["slots"][p[0]], "to": test["slots"][p[1]]})
                    for p in (x.strip() for x in a.remove.split(",")) if len(p) == 2}
            before = len(data["entries"])
            data["entries"] = [e for e in data["entries"] if identity(e) not in gone]
            print(f"removed {before - len(data['entries'])} measurements")
        if a.sharp or a.tint:
            new, notes = ladder_entries(test, parse_marks(a.sharp), parse_marks(a.tint))
            keys = {identity(e) for e in new}
            data["entries"] = [e for e in data["entries"] if identity(e) not in keys] + new
            for e, note in zip(new, notes):
                print(describe(e))
                for line in note:
                    print("   " + line)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, indent=1) + "\n")
        print(f"{len(data['entries'])} measurements in {path}")
        return
    if a.sharp or a.tint:
        sys.exit("--sharp/--tint are for a purge ladder's readings file")
    margin = a.margin if a.margin is not None else float(test.get("step") or 0)
    if margin < 0:
        sys.exit("the margin can't be negative")

    if a.remove:
        gone = {identity(e) for e in entries_for(test, {k: ">" for k in parse_clean(
            ",".join(f"{p}=>" for p in a.remove.split(",")))}, 0)}
        before = len(data["entries"])
        data["entries"] = [e for e in data["entries"] if identity(e) not in gone]
        print(f"removed {before - len(data['entries'])} measurements")
    if a.clean:
        new = entries_for(test, parse_clean(a.clean), margin)
        keys = {identity(e) for e in new}
        data["entries"] = [e for e in data["entries"] if identity(e) not in keys] + new
        for e in new:
            print(describe(e))
            if e["clean"] is not None and e["clean"] + e["margin"] < e["model"]:
                print("   below the colour model: confirm with one normal print before trusting it")
            if e["clean"] is not None and e["clean"] + e["margin"] > 1.25 * e["model"]:
                print(f"   the colour model is {(e['clean'] + e['margin']) / e['model']:.2f}x short here: every change you"
                      " did not measure is raised by that much; measuring them brings them back down")
            if e["clean"] is None:
                print("   never clean: check the print (right slots loaded, no blob or old colour stuck on the nozzle);"
                      " this change alone is raised")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=1) + "\n")
    print(f"{len(data['entries'])} measurements in {path}")


if __name__ == "__main__":
    main()
