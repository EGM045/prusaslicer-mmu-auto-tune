# Records what you read off a printed purge test, so the purge matrix uses your printer's numbers.
"""
After printing the purge test (tools/purge_test.py), note for each band where it first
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


def identity(e):
    f, t = e["from"], e["to"]
    return (e.get("printer", ""), round(float(e.get("purging") or 0)),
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
                    "from": test["slots"][str(pair[0])], "to": test["slots"][str(pair[1])],
                    "read": value, **m, "model": band["model"],
                    "test": test.get("template", ""), "date": datetime.date.today().isoformat()})
    return out


def describe(e):
    f, t = e["from"], e["to"]
    need = (e["clean"] if e["clean"] is not None else e["above"]) + e["margin"]
    what = (f"clean from {e['clean']:.0f}" if e["clean"] is not None else f"never clean (band top {e['above']:.0f})")
    return (f"{f['colour']} {f['type']} -> {t['colour']} {t['type']}: {what} + {e['margin']:.0f} margin = "
            f"{'at least ' if e['clean'] is None else ''}{need:.0f} mm3 (model {e['model']:.0f})")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("test", nargs="?", help="the purge test's readings file (out/purge_test.json)")
    ap.add_argument("--clean", help="what you read, e.g. 12=250,21=>")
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

    if not a.test or not (a.clean or a.remove):
        ap.error("give the test's readings file and --clean (or --remove)")
    test = json.loads(Path(a.test).expanduser().read_text())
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
