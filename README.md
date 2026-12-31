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

1. In PrusaSlicer, set each MMU slot's colour to the filament that's actually loaded. This is what the purge is based on. The goal warns when slots still show PrusaSlicer's default colours (orange, pink, sky blue, coral, yellow).
2. In **Print Goals**, click **MMU Auto-Tune**.
3. Slice.

There is one switch, [No sparse layers](#no-sparse-layers-experimental), off by default. The goal works everything else out from your printer profile and slots: the purge for your colours and nozzle, the tips for each material, and the smallest stable tower for your nozzle. Slots the print doesn't use: remove them in **Edit extruders**, or use the [purge matrix](#faster-prints-purge-matrix-optional), so their colour doesn't raise the purge. Projects saved with an older version's settings are tuned the same way; the old settings are ignored.

## What it changes

- **Purge, from your slot colours.** Each change is scored by how much leftover old colour would still be visible in the new one. Strong colours (black, blue, red, green) going into light or different colours get the most; going into black gets the least. On a Core One with PLA, the purge then comes from a purge ladder printed on a Core One MMU3 (black, white, blue, red and yellow PLA), where every change was clean at 30–50 % of the score. Colours close to those (CIEDE2000 up to 5, any brand) use that change's own reading plus 20 %. Other colours are lowered by colour group, to the worst the group needed plus a 20 % step. Neither goes below 95 mm³. With those five colours the slot purges are about half the plain score (into white 347 → 195 mm³, into red 316 → 114, into black 117 → 95). Print your own ladder to go further (see below). Silk, translucent, PETG and material changes get extra. Every change into or out of a water-soluble support (PVA, BVOH) purges at least 240 mm³, as Prusa asks for them, and never less than the soluble filament's own profile purge.
- **Temperatures.** Brand-matched nozzle temperatures when a slot's filament is recognised. Otherwise left alone.
- **Wipe tower on.** The tower is where PrusaSlicer shapes the filament tip (ramming, cooling moves, pulling it back) before the MMU unloads it. Without the tower the printer changes filament with no tip shaping, and a stringy tip can jam the MMU. The goal always turns the tower on. Its height is your choice, see [No sparse layers](#no-sparse-layers-experimental).
- **Tip warnings.** Warns if a slot's filament has no cooling moves, no ramming, or would ram below the printer's extrusion limit (170 °C, or what the start G-code sets with `M302`: 155 °C in Prusa's Core One profile). The printer would then skip the ramming.
- **Tips, per material.** PLA gets 5 cooling moves and stamping 49 mm, from what Core One and MK4S MMU3 owners report works, instead of Prusa's 2 and 45. PETG, ASA, ABS, PC and the other MMU materials keep their own profile's tips. Ramming and its cooler nozzle stay each profile's own. See [Tips](#tips).
- **Outer wall last.** Leftover colour ends up on inner walls.
- **Every purge stays on the tower.** If *Wipe into infill* or *Wipe into objects* is on (Print Settings > Multi-material > Wipe options), the slicer moves part of each purge into infill, and that infill does not always print before the next wall. The goal then keeps the whole purge on the tower and shows a warning. Switch those options off for the smallest tower.

Walls, infill, supports, speeds and the bed temperature are never touched. Turn the goal off and your profile is back exactly as it was.

Tested on a Core One with MMU3, 0.4 mm nozzle, PrusaSlicer 3.0.0-alpha15 and 3.0.0-beta1.

## Faster prints: purge matrix (optional)

A print goal can set only one purge per slot, so every change into a slot gets the purge of the worst change into it. White → black is then purged like white → red. `tools/matrix.py` writes a purge for every pair of slots into the project's **Purging volumes** matrix, and the goal lets that matrix do the work:

```bash
pip install lupa
python3 -I tools/matrix.py project.3mf --slice   # writes project-matrix.3mf and out/matrix.html
```

Open `project-matrix.3mf` and slice as usual. On the test prints this saved 49 minutes and 46 g (torture bin, 20h04 → 19h15) and 35 minutes and 33 g (Benchy, 8h23 → 7h48), with no change getting less purge than the colour model asks for. Slots the print doesn't use no longer matter.

Run it again after changing a slot's colour. If the matrix falls short for a slot, the goal raises that slot's purge itself. It never lowers a matrix that is too high.

With `--slice` it also checks the sliced G-code: every colour change must get at least its pair's purge, counting the tower lines printed right after the change and before any wall. It lists the slots that are loaded but never used (with the matrix they cost nothing) and stops with an error if any change is short. It also says whether putting the filaments in other slots would purge less: PrusaSlicer prints each layer's colours in slot order, starting with the one still loaded, so the slot a filament sits in decides which colour changes happen. Swapping filaments in the MMU and the slots in the project to match prints the same part. `tools/slot_order.py print.gcode project.3mf` does this check on its own. The same check runs on its own:

```bash
python3 -I tools/purge_check.py project-matrix.3mf              # slice and check every change
python3 -I tools/purge_check.py --compare before.gcode after.gcode   # no change got less purge
```

## Tower size

Most of the tower is not purge. On the 4-colour Benchy below, the purge lines are 1.1 g of the tower's 16.8 g; the rest is walls, the old filament's ramming, and sparse layers that keep every layer as deep as the deepest layer above it. So the goal makes the tower as small as it can without touching the purge or the tips:

- **50 mm wide** (Prusa's profiles use 60).
- **Purge lines packed at 100 % spacing**, the slicer's minimum (profiles use 110 %).
- **Sparse layers bridge 15 mm**, or 25 × the nozzle if that is longer (0.8: 20 mm). Prusa's profiles use 10 mm on every nozzle from 0.4 up, though they bridge about 25 × the nozzle on smaller ones.

A profile setting that is already more compact is left as it is.

Measured on PrusaSlicer 3.0 beta1 with the purge matrix: 1.9 g less on a 4-colour Benchy with 6 changes (28.3 → 26.5 g, 2 minutes faster), 2.2 g on a Benchy with 400 changes and 3.8 g on a bin with 698. A lighter tower is easier to knock over, so watch the first layers of a tall print. `tools/tower_parts.py print.gcode` shows where a tower's filament goes (purge, ramming, sparse layers, walls), counting only filament laid down.

### No sparse layers (experimental)

By default the tower prints on every layer, so it is as tall as the print. The goal's switch **No sparse layers (EXPERIMENTAL): 0 off, 1 on** skips the layers without a colour change. It is 0 (off) by default. It sets PrusaSlicer's own option of the same name (Print Settings > Multi-material > Wipe tower), so while the goal is on, the goal's switch decides and not that checkbox. On a 5-colour Benchy with 35 changes it took the print from 32.5 g to 20.6 g and 2h30 to 2h18.

**It can crash the toolhead into the print.** For every colour change the nozzle drops beside the print to reach the short tower, 32 mm on that Benchy, and PrusaSlicer does not check for a collision. Move the tower at least 75 mm from every object (the Core One profile's extruder clearance radius), look at the travel moves in the preview, and watch the first print. The last unload at the end of the print happens at full height, above the short tower, so expect a string or blob there.

## Measure your printer: purge ladder

The colour model is an estimate from the slot colours. `tools/purge_ladder.py` makes three short prints that find the smallest purge each change really needs on your printer:

```bash
python3 -I tools/purge_ladder.py              # the project open in PrusaSlicer, as it is set up now
python3 -I tools/purge_ladder.py project.3mf  # a saved project instead
python3 -I tools/purge_ladder.py --slots 1234 --tips 2   # choose the slots, or test tip setting 2
```

With no project it reads the one open in PrusaSlicer (its autosave) and the printer you have selected, so the prints are made for your nozzle (standard or High Flow, and its size) and your filaments. It stops if the slots still have PrusaSlicer's default colours: set each slot's colour to the filament loaded first. The files are `out/purge_ladder-100.3mf` and so on. Readings are used as printed on every nozzle size, with one exception: a standard nozzle's reading never lowers the purge of a High Flow nozzle, because Prusa's profiles purge more there and no ladder has shown that less is clean. For lower purge on a High Flow nozzle, print the ladder on it. Readings taken on the nozzle you print with come first when there are both.

By default it tests every slot of the most common filament type (a PLA and a PETG slot don't bond well) and only the changes whose purge is above 130 mm³. The rest start near the colour model's floor of 95 mm³ (into black, or white into a colour), though a 0.4 ladder found them sharp at about 44 mm³, the least PrusaSlicer purges there; `--above 0` tests them all. When those can't be printed one after another on their own, the ladder adds the cheapest linking changes. They are purged at the full colour model in every print, shown as "filler, not read" on the sheet, and never recorded.

It takes the printer, filaments and slot colours from `project.3mf`. Each print is a small square tube beside the normal wipe tower, one band per colour change. Every change is purged on the tower exactly as in a normal print, with PrusaSlicer's own tool change and your settings. The three prints differ only in how much they purge: 100 %, 80 % and 60 % of the colour model (`--levels` to change). On 4 PLA slots each print takes about 35 minutes and 9–12 g with a 0.4 nozzle, or 44 minutes and 12–15 g with a 0.6 High Flow. PrusaSlicer purges in whole tower lines (about 20 mm³ with a 0.6 nozzle), so a change can purge a little more or less than planned. The readings record what was really purged whenever that was more. When a level asks for less than PrusaSlicer's wipe can do (it always finishes the tower line it is on: about 63–66 mm³ on a 0.6 High Flow tower), that band tests what was really purged, and the sheet shows it. The base of each tube has 1, 2 or 3 raised marks: its print number.

**Reading it is pass or fail.** Look at the bottom of each band, just above the seam. **Sharp**: the band is its own colour right from the seam. **Tint**: any of the old colour in the first layers, however faint. Every band runs on well past its purge, so its top is the clean colour to compare with.

The reading sheet, such as `out/purge_ladder.html`, lists every band of every print. Click sharp or tint for each, and it writes the command that records them:

```bash
python3 -I tools/calibrate.py out/purge_ladder.json --sharp 100=12,13,... --tint 60=12,...
```

To check one fixed purge on every change instead, such as Prusa's own 65 mm³ for Core One PLA, make a single print with `--fixed 65`. It writes `out/purge_fixed65.3mf` and its own reading sheet, `out/purge_fixed65.html`, and its marks are read the same way: `--sharp 65mm3=12,21 --tint 65mm3=13`.

The test files have MMU Auto-Tune turned off, because it would change the purge; its other settings (outer wall last, tips, temperatures) are kept.

### What the readings do

Until you have readings of your own for your printer, the goal uses the built-in ones (`src/baseline.lua`, Core One, PLA, standard nozzle), for close colours and by colour group, as described in the last points below. On a High Flow nozzle they lower nothing, so the goal uses the colour model. Your own readings replace them.

The results go to `local/measurements.json`, kept for your printer and the two filaments (colour, type, vendor), so they apply as read to any project with the same filaments (another brand, or a close colour, gets the reading plus 20 %, at least 95 mm³) and to every nozzle on that printer (a standard nozzle's reading never lowers a High Flow purge, see above). `tools/matrix.py` uses that file from then on:

- **A change that printed sharp** gets the smallest purge from which it was sharp at every bigger purge too. Nothing is added: the ladder purged exactly as a normal print does.
- **Sharp at the smallest purge tested** means it may need even less: `calibrate.py` gives the command for a ladder with smaller purges.
- **Tint even at the biggest purge** means the colour model is short for that change. It is raised by one more step for now, and `calibrate.py` gives the command for a follow-up ladder with bigger purges.
- **Every change you didn't measure** is raised by how far the colour model fell short on your worst change that printed sharp.
- **Lowered only by its colour class.** Changes are grouped by what the purge rises with: from a dark colour (black, dark grey, navy, purple), a strong one (saturated, or fairly dark) or a weak one (white, greys, pastels), into a light colour or a dark one, and by filament type. Dark colours have their own group because they bleed into light colours far longer: on a 0.4 ladder black → white still tinted at 30 % of the colour model while blue, red and yellow → white were sharp. A change you didn't measure is lowered only when at least 2 changes of its group printed sharp, none of its group stayed tinted, and no change anywhere needed more than the colour model. It then gets the worst sharp purge of its group as a share of the model, plus one 20 % step, and never less than 95 mm³. Example: red → white sharp at 31 % and yellow → white at 31 % lets green → white go to 51 %. PLA readings never lower PETG, ASA or mixed-material changes.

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

## Tips

Before the MMU pulls a filament out, PrusaSlicer shapes its tip on the wipe tower: it rams the filament, pulls it back into the cooling tube, moves it in and out there (cooling moves) and, between cooling moves, pushes it back toward the nozzle and out again (stamping). A good tip is short and pointed. A stringy or blobby tip can jam the MMU.

The goal shapes tips per material, from Prusa's profiles and what owners report (`research/material_tips.md`):

- **PLA**, including silk, matte, PLA+, high-speed and carbon PLA: **5** cooling moves and stamping **49 mm**, instead of Prusa's 2 and 45. Owners report better tips with more cooling moves on the Core One (its enclosure slows cooling) and a slightly deeper stamp.
- **PETG, PCTG, CPE, PET, ASA, ABS, PC Blend, BVOH**: their own profile's tips. Prusa already gives these 3 slower cooling moves; owners disagree on PETG (anywhere from 0 to 5), and the one Core One ABS report fixed fat tips with *fewer* cooling moves, so there is no community setting to use.
- **Not for the MMU** (Prusa ships no MMU profile on the Core One): TPU/FLEX, nylon (PA), PVB, HIPS, PP, PVA. The goal leaves them alone and warns.

Ramming, and the cooler nozzle while ramming, stay each filament profile's own.

What the differences do:

- **Cooling moves:** each one slides the tip up and down the 20 mm cooling tube so it sets hard and thin. Prusa uses 2 for PLA; a Core One owner moved to 5 after jams and got through night prints.
- **Stamping:** before every cooling move after the first, the tip is pushed back by the stamping distance plus 10 mm. At 45 mm it goes back exactly to where the ramming left it; at 49 mm it goes 4 mm further, which an MK4S owner (same Nextruder and cooling tube) found close to perfect on 3 PLA brands. With 5 cooling moves the tip is stamped 4 times.

This adds about 32 s to every PLA colour change compared with Prusa's tips (12 changes, sliced). If tips still come out stringy or blobby, `tools/purge_ladder.py --tips 1|2|3` makes test prints with Prusa's tips, a 5 s cool-down before ramming, or a 45 mm stamp. Sources are listed in `research/material_tips.md` and `research/community_settings.md`.

## For developers

The source is in `src/`; `tools/build.py` packs it into `plugin/`.

```bash
python3 -I tools/build.py --zip            # build plugin/ and the release zip
python3 -I tools/build.py --sign KEY.pem   # also the signed zip
python3 -I tools/inspect.py project.3mf    # report: what the goal changes on a project
python3 -I tools/matrix.py project.3mf     # write the per-pair purge matrix (needs lupa)
python3 -I tools/purge_check.py project.3mf  # every change gets its pair's purge (needs lupa)
python3 -I tools/tower_parts.py print.gcode  # tower filament: purge, ramming, sparse, walls
python3 -I tools/slot_order.py print.gcode project.3mf   # which filament in which slot purges least
python -I tests/check_purge_tools.py         # offline purge check tests
python -I tests/check_matrix.py            # offline goal checks (needs lupa)
python -I tests/check_model.py             # offline colour model checks (needs lupa)
python3 -I tools/purge_ladder.py           # purge ladder prints for the project open in PrusaSlicer (needs lupa)
python -I tests/check_ladder.py             # offline purge ladder checks (needs lupa)
python -I tools/purge_test.py project.3mf --slots 1234   # fade test print (needs lupa)
python3 -I tools/check_gcode.py print.gcode  # jam guard: tip forming at every colour change
python -I tests/check_jamguard.py           # offline jam guard checks (needs lupa)
python3 -I tools/calibrate.py out/purge_ladder.json --sharp 100=12 --tint 60=12   # record readings
python -I tests/check_measured.py           # offline calibration checks (needs lupa)
```

Data sources are listed in `research/`.

## License

MIT
