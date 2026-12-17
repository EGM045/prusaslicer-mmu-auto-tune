# Which filament in which MMU slot purges least: PrusaSlicer runs each layer's colours in
# slot order, so the slot a filament sits in decides which colour changes the print makes.
"""
PrusaSlicer 3.0 (ToolOrdering::reorder_extruders, optimized ordering, the default) sorts each
layer's extruders by slot number and starts the layer with the extruder still loaded from the
layer before. Swapping which filament sits in which slot (and the slot numbers in the project
with it) prints the same part with different colour changes. This simulates that order for
every assignment of the print's filaments to its slots, scores each change with the project's
per-pair purge (which follows the filament, not the slot) and reports the cheapest.

    python3 -I tools/slot_order.py print.gcode project.3mf

The simulation is checked against the G-code first: when it does not reproduce the real
change order (soluble supports, colour changes, cyclic ordering) nothing is suggested.
"""
import itertools
import json
import re
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import purge_check  # noqa: E402

NOT_PART = {"Wipe tower", "Custom"}
PLA_G_PER_MM3 = 1.24 / 1000
MIN_SAVING = 0.02   # report only a saving of at least 2 % of the purge


def layer_sets(text):
    """Slots (1-based) that print part of each layer, in the order first used."""
    sets, cur, in_change = [], None, False
    for line in text.split("\n"):
        if line.startswith(";LAYER_CHANGE"):
            sets.append([])
        elif line.startswith("; CP TOOLCHANGE START"):
            in_change = True
        elif line.startswith("; CP TOOLCHANGE END"):
            in_change = False
        else:
            m = re.match(r"T(\d+)\s*(;|$)", line)
            if m:
                cur = int(m.group(1)) + 1
                continue
            m = re.match(r";TYPE:(.*)", line)
            if m and not in_change and sets and cur and m.group(1).strip() not in NOT_PART and cur not in sets[-1]:
                sets[-1].append(cur)
    return sets


def simulate(sets):
    """Colour changes (from, to) as reorder_extruders orders them (ToolOrdering.cpp:347-424)."""
    last, out = None, []
    for s in sets:
        if not s:
            continue
        ext = sorted(s)
        if last is None:
            last = ext[0]
        if last in ext[1:]:
            ext.remove(last)
            ext.insert(0, last)
        for a, b in zip([last] + ext, ext):
            if a != b:
                out.append((a, b))
        last = ext[-1]
    return out


def best(text, purge):
    """purge: {(from, to): mm3} by slot as loaded. Returns a dict, or None when the
    simulation does not reproduce the G-code's own change order."""
    sets = layer_sets(text)
    actual = [(c["from"], c["to"]) for c in purge_check.changes(text)]
    if simulate(sets) != actual:
        return None
    used = sorted({x for s in sets for x in s})

    def cost(mapping):
        back = {v: k for k, v in mapping.items()}
        return sum(purge[(back[a], back[b])] for a, b in simulate([[mapping[x] for x in s] for s in sets]))

    now = cost({x: x for x in used})
    top = min(((cost(m), m) for m in (dict(zip(used, p)) for p in itertools.permutations(used))),
              key=lambda x: (x[0], sorted(x[1].items())))
    return {"changes": len(actual), "used": used, "now_mm3": now, "best_mm3": top[0],
            "moves": {a: b for a, b in top[1].items() if a != b}}


def describe(res):
    if res is None:
        return "slot order: not checked (this print's change order is not the plain slot order)"
    saved = res["now_mm3"] - res["best_mm3"]
    if not res["moves"] or saved < MIN_SAVING * res["now_mm3"]:
        return "slot order: the filaments are already in the slots that purge least"
    moves = ", ".join(f"slot {a}'s filament into slot {b}" for a, b in sorted(res["moves"].items()))
    return (f"slot order: putting {moves} would cut the purge by {saved:.0f} mm3 ({saved * PLA_G_PER_MM3:.1f} g of PLA, "
            f"{saved / res['now_mm3'] * 100:.0f} %, before the smaller tower). PrusaSlicer runs each layer's colours in "
            "slot order; swap the filaments in the MMU and the slots in the project to match (colour, filament "
            "profile, painting) and the part prints the same")


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    text = Path(sys.argv[1]).read_text(errors="replace")
    with zipfile.ZipFile(sys.argv[2]) as z:
        project = json.loads(z.read("Metadata/PrusaSlicer3_project.json"))
    _, _, _, purge = purge_check.settings(project)
    print(describe(best(text, purge)))


if __name__ == "__main__":
    main()
