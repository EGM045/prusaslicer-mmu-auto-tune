# Splits the wipe tower of a sliced PrusaSlicer 3.0 G-code into what it is made of.
"""
    python -I tools/tower_parts.py print.gcode [other.gcode ...]

Plain-text G-code only (set binary G-code off, or slice with tools/inspect.py). Grams are
estimated with PLA's density (1.24 g/cm3) and 1.75 mm filament, so compare files with
each other rather than with the slicer's own total.

  purge lines        after "; CP TOOLCHANGE WIPE" up to END
  ramming / load     the rest of each tool change block (ramming, cooling, loading)
  sparse layers      layers with no tool change ("; CP EMPTY GRID")
  walls, brim, cone  every other ";TYPE:Wipe tower" line, including the layer's own tower
                     lines right after a change

The tower's footprint on every layer is set by the largest purge on or above that layer
(PrusaSlicer WipeTower::plan_tower carries each layer's depth down to all the layers
below it), so the sparse layers and walls grow with the purge too.
"""
import re
import sys
from collections import defaultdict

FILAMENT_AREA = 3.14159265 * 0.875 ** 2  # mm2
PLA_G_PER_MM3 = 1.24 / 1000
E_RE = re.compile(r" E(-?[\d.]+)")


def parts(text):
    acc = defaultdict(float)
    section, kind = None, None
    for line in text.split("\n"):
        if line.startswith(";TYPE:"):
            kind = line[6:].strip()
        if line.startswith("; CP TOOLCHANGE START"):
            section = "ramming / load"
        elif line.startswith("; CP TOOLCHANGE WIPE"):
            section = "purge lines"
        elif line.startswith("; CP TOOLCHANGE END") or line.startswith("; CP EMPTY GRID END"):
            section = None
        elif line.startswith("; CP EMPTY GRID START"):
            section = "sparse layers"
        elif line.startswith("G1"):
            m = E_RE.search(line)
            if not m or float(m.group(1)) <= 0:
                continue
            key = section or ("walls, brim, cone" if kind == "Wipe tower" else None)
            if key:
                acc[key] += float(m.group(1)) * FILAMENT_AREA * PLA_G_PER_MM3
    return dict(acc)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    order = ("purge lines", "ramming / load", "sparse layers", "walls, brim, cone")
    for path in sys.argv[1:]:
        p = parts(open(path, errors="replace").read())
        cells = "  ".join(f"{k} {p.get(k, 0):.2f} g" for k in order)
        print(f"{path}: {cells}  total {sum(p.values()):.2f} g")


if __name__ == "__main__":
    main()
