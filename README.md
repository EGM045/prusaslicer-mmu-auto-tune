# MMU Auto-Tune

**Sets your MMU purge from the colours loaded in your printer.**

PrusaSlicer purges the same amount for every colour change. But going from black to white needs far more purge than white to black. MMU Auto-Tune looks at the colour in each MMU slot and sets the purge for each change to match:

| Colour change | Purge |
|---|---|
| White → black | 80 mm³ (small) |
| Red → white | 250 mm³ |
| Black → white | 300 mm³ (large) |

Change the filament in a slot, update its colour in PrusaSlicer, slice again, and the purge updates.

It's a print goal for PrusaSlicer 3.0 and the Prusa MMU3: one click to turn it on, one click to turn it off.

## Install

1. Download `mmu-auto-tune-<version>.zip` from [Releases](https://github.com/EGM045/prusaslicer-mmu-auto-tune/releases/latest).
2. In PrusaSlicer: **Plugins → Show user plugins folder**, and unzip the download there.
3. **Plugins → Rescan plugins**.

<details>
<summary>Or use Plugins → Install plugin bundle</summary>

PrusaSlicer only installs signed bundles from authors it trusts, so this takes one extra step the first time:

1. Download `MMU-Auto-Tune.pem` from the release and copy it into PrusaSlicer's `authorized_authors` folder (create it if missing):
   - macOS: `~/Library/Application Support/PrusaSlicer3-dev/authorized_authors/`
   - Windows: `%APPDATA%\PrusaSlicer3-dev\authorized_authors\`
   - Linux: `~/.config/PrusaSlicer3-dev/authorized_authors/`
2. **Plugins → Install plugin bundle** and pick `mmu-auto-tune-<version>-signed.zip`.

</details>

## Use

1. In PrusaSlicer, set each MMU slot's colour to the filament that's actually loaded. This is what the purge is based on.
2. In **Print Goals**, click **MMU Auto-Tune**.
3. Slice.

| Setting | Default | When to change it |
|---|---|---|
| Purge strength (%) | 100 | Colours bleed: 125. Clean prints, want less waste: 80. |
| Unused slots | 0 | Loaded slots the print doesn't use, e.g. `45` for slots 4 and 5. Keeps them from raising the purge. |
| Tip test | 0 | Leave at 0 unless your filament tips string. See [Tips](#stringy-tips). |

## What it changes

- **Purge, from your slot colours.** Dark to light gets more purge, light to dark less. Silk, translucent, PETG and material changes get extra.
- **Temperatures.** Brand-matched nozzle temperatures when a slot's filament is recognised. Otherwise left alone.
- **Full-height wipe tower.** Printed on every layer so the nozzle never drops onto a short tower.
- **Outer wall last.** Leftover colour ends up on inner walls.

Walls, infill, supports, speeds and the bed temperature are never touched. Turn the goal off and your profile is back exactly as it was.

Tested on a Core One with MMU3, 0.4 mm nozzle, PrusaSlicer 3.0.0-alpha15.

## Stringy tips

If a parked filament has a string or lump on its end, raise **Tip test** one step at a time until it comes out pointed:

| Tip test | Change |
|---|---|
| 1 | 4 cooling moves |
| 2 | + 5 s cool-down before the tip forms |
| 3 | + 5th cooling move |

## For developers

The source is in `src/`; `tools/build.py` packs it into `plugin/`.

```bash
python3 -I tools/build.py --zip            # build plugin/ and the release zip
python3 -I tools/build.py --sign KEY.pem   # also the signed zip
python3 -I tools/inspect.py project.3mf    # report: what the goal changes on a project
```

Data sources are listed in `research/`.

## License

MIT
