# MMU Auto-Tune

A one-click print goal for PrusaSlicer 3.0 and the Prusa MMU3. It sets the right purge for every colour change, so you stop guessing purge volumes.

Turn it on, slice, print. Turn it off and your profile is back exactly as it was.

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

1. Set each MMU slot's colour to match the filament loaded.
2. In **Print Goals**, click **MMU Auto-Tune**.
3. Slice.

Change a colour and slice again; the purge follows.

| Setting | Default | When to change it |
|---|---|---|
| Purge strength (%) | 100 | Colours bleed: 125. Clean prints, want less waste: 80. |
| Unused slots | 0 | Loaded slots the print doesn't use, e.g. `45` for slots 4 and 5. Keeps them from raising the purge. |
| Tip test | 0 | Leave at 0 unless your filament tips string. See [Tips](#stringy-tips). |

## What it changes

- **Purge per colour.** Dark to light gets more purge, light to dark less. Silk, translucent, PETG and material changes get extra.
- **Temperatures.** Brand-matched nozzle temperatures when a slot's filament is recognised. Otherwise left alone.
- **Full-height wipe tower.** Printed on every layer so the nozzle never drops onto a short tower.
- **Outer wall last.** Leftover colour ends up on inner walls.

Walls, infill, supports, speeds and the bed temperature are never touched.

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
