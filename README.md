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

## Measure your printer: purge ladder

The colour model is an estimate from the slot colours. `tools/purge_ladder.py` makes three short prints that find the smallest purge each change really needs on your printer:

```bash
python3 -I tools/purge_ladder.py project.3mf --slots 1234   # every change among slots 1-4
```

It takes the printer, filaments and slot colours from `project.3mf`. Each print is a small square tube beside the normal wipe tower, one band per colour change. Every change is purged on the tower exactly as in a normal print, with PrusaSlicer's own tool change and your settings. The three prints differ only in how much they purge: 100 %, 75 % and 50 % of the colour model (`--levels` to change). For 12 changes each print takes about 35–38 minutes and 11–15 g. The base of each tube has 1, 2 or 3 raised marks: its print number.

**Reading it is pass or fail.** Look at the bottom of each band, just above the seam. **Sharp**: the band is its own colour right from the seam. **Tint**: any of the old colour in the first layers, however faint. Every band runs on well past its purge, so its top is the clean colour to compare with.

The reading sheet, `out/purge_ladder.html`, lists every band of every print. Click sharp or tint for each, and it writes the command that records them:

```bash
python3 -I tools/calibrate.py out/purge_ladder.json --sharp 100=12,21,... --tint 50=12,...
```

To check one fixed purge on every change instead, such as Prusa's own 65 mm³ for Core One PLA, make a single print with `--fixed 65`. It writes `out/purge_fixed65.3mf` and its own reading sheet, `out/purge_fixed65.html`, and its marks are read the same way: `--sharp 65mm3=12,21 --tint 65mm3=13`.

The test files have MMU Auto-Tune turned off, because it would change the purge; its other settings (outer wall last, tips, temperatures) are kept.

### What the readings do

The results go to `local/measurements.json`, kept for your printer, nozzle (standard or High Flow, as the printer profile says, and its size) and the two filaments (colour, type, vendor), so they apply to any project with the same filaments. `tools/matrix.py` uses that file from then on:

- **A change that printed sharp** gets the smallest purge from which it was sharp at every bigger purge too. Nothing is added: the ladder purged exactly as a normal print does. Purge strength above 100 % raises it; below 100 % never lowers it.
- **Sharp at the smallest purge tested** means it may need even less: `calibrate.py` gives the command for a ladder with smaller purges.
- **Tint even at the biggest purge** means the colour model is short for that change. It is raised by one more step for now, and `calibrate.py` gives the command for a follow-up ladder with bigger purges.
- **Every change you didn't measure** is raised by how far the colour model fell short on your worst change that printed sharp, and is never lowered.

### Fade test (optional)

`tools/purge_test.py` prints all changes in one tube with almost no tower purge, so the old colour fades out along each band, with raised stripes every 100 mm³. It's harder to read than the ladder and its purge is spread over many layers, so its readings get one layer (about 38 mm³) of margin: `calibrate.py out/purge_test.json --clean 12=250,21=110,34=>`.

### Your readings in PrusaSlicer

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
python3 -I tools/purge_ladder.py project.3mf --slots 1234   # purge ladder prints (needs lupa)
python -I tests/check_ladder.py             # offline purge ladder checks (needs lupa)
python -I tools/purge_test.py project.3mf --slots 1234   # fade test print (needs lupa)
python3 -I tools/check_gcode.py print.gcode  # jam guard: tip forming at every colour change
python -I tests/check_jamguard.py           # offline jam guard checks (needs lupa)
python3 -I tools/calibrate.py out/purge_ladder.json --sharp 100=12 --tint 50=12   # record readings
python -I tests/check_measured.py           # offline calibration checks (needs lupa)
```

Data sources are listed in `research/`.

## License

MIT
