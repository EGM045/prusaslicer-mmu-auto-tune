# MMU Auto-Tune

**Sets your MMU purge from the colours loaded in your printer.**

PrusaSlicer purges the same amount for every colour change. But a little black or blue left in the nozzle shows up badly in white, while a little white left in black doesn't show at all. MMU Auto-Tune looks at the colour in each MMU slot and sets the purge for each change to match:

| Colour change | Purge |
|---|---|
| White → black | 95 mm³ (small) |
| Black → red | 316 mm³ |
| Black → white | 315 mm³ |
| Red → white | 362 mm³ (large) |

Change the filament in a slot, update its colour in PrusaSlicer, slice again, and the purge updates.

It's a print goal for PrusaSlicer 3.0 and the Prusa MMU3: one click to turn it on, one click to turn it off.

## Install

1. Download `mmu-auto-tune-<version>.zip` from [Releases](https://github.com/EGM045/prusaslicer-mmu-auto-tune/releases/latest).
2. In PrusaSlicer: **Plugins → Show user plugins folder**, and unzip the download there.
3. **Plugins → Rescan plugins**.

## Use

1. In PrusaSlicer, set each MMU slot's colour to the filament that's actually loaded. This is what the purge is based on.
2. In **Print Goals**, click **MMU Auto-Tune**.
3. Slice.

| Setting | Default | When to change it |
|---|---|---|
| Purge strength (%) | 100 | Colours bleed: 125. Clean prints, want less waste: 80. |
| Unused slots | 0 | Slots loaded in your MMU that this print doesn't use. Their colour would otherwise raise the purge. Type every unused slot as one number: `5` for slot 5, `45` for slots 4 and 5, `345` for slots 3, 4 and 5. |
| Tip test | 0 | Leave at 0 unless your filament tips string. See [Tips](#stringy-tips). |

## What it changes

- **Purge, from your slot colours.** Each change is scored by how much leftover old colour would still be visible in the new one. Strong colours (black, blue, red, green) going into light or different colours get the most; going into black gets the least. Silk, translucent, PETG and material changes get extra.
- **Temperatures.** Brand-matched nozzle temperatures when a slot's filament is recognised. Otherwise left alone.
- **Wipe tower on, full height.** The tower is where PrusaSlicer shapes the filament tip (ramming, cooling moves, pulling it back) before the MMU unloads it. Without the tower the printer changes filament with no tip shaping, and a stringy tip can jam the MMU. The goal turns the tower on and prints it on every layer, so the nozzle never drops onto a short tower.
- **Tip warnings.** Warns if a slot's filament has no cooling moves, no ramming, or would ram below the printer's extrusion limit (170 °C, or what the start G-code sets with `M302`: 155 °C in Prusa's Core One profile). The printer would then skip the ramming.
- **Outer wall last.** Leftover colour ends up on inner walls.

Walls, infill, supports, speeds and the bed temperature are never touched. Turn the goal off and your profile is back exactly as it was.

Tested on a Core One with MMU3, 0.4 mm nozzle, PrusaSlicer 3.0.0-alpha15.

## Faster prints: purge matrix (optional)

A print goal can set only one purge per slot, so every change into a slot gets the purge of the worst change into it. White → black is then purged like white → red. `tools/matrix.py` writes a purge for every pair of slots into the project's **Purging volumes** matrix, and the goal lets that matrix do the work:

```bash
pip install lupa
python3 -I tools/matrix.py project.3mf --slice   # writes project-matrix.3mf and out/matrix.html
```

Open `project-matrix.3mf` and slice as usual. On the test prints this saved 49 minutes and 46 g (torture bin, 20h04 → 19h15) and 35 minutes and 33 g (Benchy, 8h23 → 7h48), with no change getting less purge than the colour model asks for. Slots the print doesn't use no longer matter, so **Unused slots** can stay at 0.

Run it again after changing a slot's colour or the purge strength. If the matrix falls short for a slot, the goal raises that slot's purge itself. It never lowers a matrix that is too high.

## Measure your printer: purge test

The colour model is an estimate from the slot colours. `tools/purge_test.py` makes a short print (about an hour, 13 g for 12 changes) that shows what each change really needs on your printer:

```bash
python3 -I tools/purge_test.py project.3mf --slots 1234   # every change among slots 1-4
```

It takes the printer, filaments and slot colours from `project.3mf` and writes `out/purge_test.3mf` plus a reading sheet, `out/purge_test.html`. The print is a small square tube beside the normal wipe tower, one band per colour change. Every change is PrusaSlicer's own wipe-tower tool change with your settings, exactly as in a normal print. Only the purge is set to the filament's minimum, so the old colour runs into the band and fades out as it grows. Raised stripes on the tube's ends mark the purge: the first stripe is 100–200 mm³, the second 300–400, the third 500–600. Where a band stops showing the old colour is the purge that change needs.

The file has MMU Auto-Tune turned off; its other settings (outer wall last, tips) are kept.

### Use your readings

For each band, note the purge where it first looks exactly like its clean top. Write it as the from-slot and to-slot digits, then the purge in mm³, or `>` if the band never looks clean:

```bash
python3 -I tools/calibrate.py out/purge_test.json --clean 12=250,21=110,34=>
```

`out/purge_test.json` is written with the test print and holds every layer's reading. A purge you read is rounded up to the first layer at or above it, then one layer (about 38 mm³) is added as margin. The results go to `local/measurements.json`, kept for your printer, nozzle and the two filaments (colour, type, vendor), so they apply to any project with the same filaments. `tools/matrix.py` uses that file from then on:

- **A change you measured** gets your reading plus the margin. Purge strength above 100 % raises it; below 100 % never lowers it.
- **A change that never looked clean** gets at least the band's top plus the margin. Check that print first: a band that runs 600 mm³ and stays dirty usually means a wrong slot or a blob on the nozzle.
- **Every change you didn't measure** is raised by how far the colour model fell short on your worst change measured clean, and is never lowered. If white → black read clean at 113 + 38 = 151 mm³ against the model's 95, every unmeasured change is raised ×1.59. Measuring those changes brings them back down to what they need.

A reading below the colour model saves purge; `calibrate.py` says so, and one normal print at the new values should confirm it before you rely on it.

The goal in PrusaSlicer doesn't know your readings: if the project's matrix is below its colour model for a slot, it raises that slot's purge as before (safe, more waste). To give the goal your readings too, build your own copy with them:

```bash
python3 -I tools/build.py --measured local/measurements.json --install
```

This builds into `local/plugin` and never into `plugin/` or a release zip.

## Check a G-code for jam risks

`tools/check_gcode.py` reads a sliced G-code and checks every colour change before you print it:

```bash
python3 -I tools/check_gcode.py print.gcode     # plain-text G-code
python3 -I tools/check_gcode.py project.3mf     # slices the project first
```

Each change must be a wipe-tower tool change with the tip rammed (at least 5 mm), pulled back at least 40 mm into the cooling zone, at least one cooling move, the nozzle never set below the extrusion limit (170 °C, or the start G-code's `M302` value), and relative extrusion. A normal Core One MMU3 change rams about 21 mm and pulls back 84 mm. Binary G-code (`.bgcode`) can't be read: turn off **Binary G-code** in the printer settings, or pass the project.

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
python3 -I tools/matrix.py project.3mf     # write the per-pair purge matrix (needs lupa)
python -I tests/check_matrix.py            # offline goal checks (needs lupa)
python -I tests/check_model.py             # offline colour model checks (needs lupa)
python -I tools/purge_test.py project.3mf --slots 1234   # purge test print (needs lupa)
python3 -I tools/check_gcode.py print.gcode  # jam guard: tip forming at every colour change
python -I tests/check_jamguard.py           # offline jam guard checks (needs lupa)
python3 -I tools/calibrate.py out/purge_test.json --clean 12=250   # record purge test readings
python -I tests/check_measured.py           # offline calibration checks (needs lupa)
```

Data sources are listed in `research/`.

## License

MIT
