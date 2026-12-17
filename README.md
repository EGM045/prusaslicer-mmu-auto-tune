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

| Setting | Default | When to change it |
|---|---|---|
| Purge strength (%) | 100 | Colours bleed: 125. Clean prints, want less waste: 80. |
| Unused slots | 0 | Slots loaded in your MMU that this print doesn't use. Their colour would otherwise raise the purge. Type every unused slot as one number: `5` for slot 5, `45` for slots 4 and 5, `345` for slots 3, 4 and 5. |
| Tips | 0 | How filament tips are shaped before unloading. 0 is the community baseline; 1–3 are for tips that come out wrong. See [Tips](#tips). |
| Tower | 0 | 0 sizes the tower for your nozzle: your profile's tower, with the sparse layers bridging 25 × the nozzle as Prusa's own profiles do (0.4: 10 mm, unchanged; 0.6: 15 mm; 0.8: 20 mm). 1 makes it smaller: 50 mm wide, purge lines at 100 % spacing, sparse layers bridging up to 15 mm. Less filament and time, but a lighter, less stable tower. See [Tower size](#tower-size). |

## What it changes

- **Purge, from your slot colours.** Each change is scored by how much leftover old colour would still be visible in the new one. Strong colours (black, blue, red, green) going into light or different colours get the most; going into black gets the least. Silk, translucent, PETG and material changes get extra. Every change into or out of a water-soluble support (PVA, BVOH) purges at least 240 mm³, as Prusa asks for them, and never less than the soluble filament's own profile purge.
- **Temperatures.** Brand-matched nozzle temperatures when a slot's filament is recognised. Otherwise left alone.
- **Wipe tower on, full height.** The tower is where PrusaSlicer shapes the filament tip (ramming, cooling moves, pulling it back) before the MMU unloads it. Without the tower the printer changes filament with no tip shaping, and a stringy tip can jam the MMU. The goal turns the tower on and prints it on every layer, so the nozzle never drops onto a short tower.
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

Open `project-matrix.3mf` and slice as usual. On the test prints this saved 49 minutes and 46 g (torture bin, 20h04 → 19h15) and 35 minutes and 33 g (Benchy, 8h23 → 7h48), with no change getting less purge than the colour model asks for. Slots the print doesn't use no longer matter, so **Unused slots** can stay at 0.

Run it again after changing a slot's colour or the purge strength. If the matrix falls short for a slot, the goal raises that slot's purge itself. It never lowers a matrix that is too high.

With `--slice` it also checks the sliced G-code: every colour change must get at least its pair's purge, counting the tower lines printed right after the change and before any wall. It lists the slots that are loaded but never used (with the matrix they cost nothing) and stops with an error if any change is short. It also says whether putting the filaments in other slots would purge less: PrusaSlicer prints each layer's colours in slot order, starting with the one still loaded, so the slot a filament sits in decides which colour changes happen. Swapping filaments in the MMU and the slots in the project to match prints the same part. `tools/slot_order.py print.gcode project.3mf` does this check on its own. The same check runs on its own:

```bash
python3 -I tools/purge_check.py project-matrix.3mf              # slice and check every change
python3 -I tools/purge_check.py --compare before.gcode after.gcode   # no change got less purge
```

## Tower size

Most of the tower is not purge. On the 4-colour Benchy below, the purge lines are 1.1 g of the tower's 16.8 g; the rest is walls, the old filament's ramming, and sparse layers that keep every layer as deep as the deepest layer above it. **Tower 0** (the default) sizes the sparse layers for your nozzle. Prusa's profiles bridge about 25 × the nozzle between supports (6 mm on a 0.25 nozzle, 10 mm on a 0.4), but use 10 mm for every bigger nozzle too. A 0.6 or 0.8 lays wider, thicker lines that span further, so the goal bridges 15 or 20 mm there. A 0.4 keeps its tower. On the 4-colour Benchy with a 0.6 High Flow nozzle that is 1.2 g less (tower 15.85 → 14.65 g, a minute faster). Bridges are only ever lengthened to that, never shortened.

**Tower 1** shrinks the tower further: the tower is 50 mm wide (Prusa's profiles use 60), purge lines are packed at 100 % spacing (the slicer's minimum; profiles use 110 %), and the sparse layers bridge up to 15 mm between supports, or the nozzle's length if longer (profiles use 10). The purge for every change, the tip shaping and the full-height tower stay exactly the same. A profile setting that is already more compact is left as it is.

Measured on PrusaSlicer 3.0 beta1 with the purge matrix: 1.9 g less on a 4-colour Benchy with 6 changes (28.3 → 26.5 g, 2 minutes faster), 2.2 g on a Benchy with 400 changes and 3.8 g on a bin with 698. A lighter tower is easier to knock over, so watch the first layers of a tall print. `tools/tower_parts.py print.gcode` shows where a tower's filament goes (purge, ramming, sparse layers, walls), counting only filament laid down.

## Measure your printer: purge ladder

The colour model is an estimate from the slot colours. `tools/purge_ladder.py` makes three short prints that find the smallest purge each change really needs on your printer:

```bash
python3 -I tools/purge_ladder.py              # the project open in PrusaSlicer, as it is set up now
python3 -I tools/purge_ladder.py project.3mf  # a saved project instead
python3 -I tools/purge_ladder.py --slots 1234 --tips 2   # choose the slots, or test tip setting 2
```

With no project it reads the one open in PrusaSlicer (its autosave) and the printer you have selected, so the prints are made for your nozzle (standard or High Flow, and its size) and your filaments. It stops if the slots still have PrusaSlicer's default colours: set each slot's colour to the filament loaded first. The files are named for the nozzle, such as `out/purge_ladder_hf06-100.3mf`, so ladders for different nozzles don't overwrite each other.

By default it tests every slot of the most common filament type (a PLA and a PETG slot don't bond well) and only the changes whose purge is above 130 mm³. The rest are already near the floor (95 mm³, measured; into black, or white into a colour); `--above 0` tests them all. When those can't be printed one after another on their own, the ladder adds the cheapest linking changes. They are purged at the full colour model in every print, shown as "filler, not read" on the sheet, and never recorded.

It takes the printer, filaments and slot colours from `project.3mf`. Each print is a small square tube beside the normal wipe tower, one band per colour change. Every change is purged on the tower exactly as in a normal print, with PrusaSlicer's own tool change and your settings. The three prints differ only in how much they purge: 100 %, 80 % and 60 % of the colour model (`--levels` to change). On 4 PLA slots each print takes about 35 minutes and 9–12 g with a 0.4 nozzle, or 44 minutes and 12–15 g with a 0.6 High Flow. PrusaSlicer purges in whole tower lines (about 20 mm³ with a 0.6 nozzle), so a change can purge a little more or less than planned. The readings record what was really purged whenever that was more. The base of each tube has 1, 2 or 3 raised marks: its print number.

**Reading it is pass or fail.** Look at the bottom of each band, just above the seam. **Sharp**: the band is its own colour right from the seam. **Tint**: any of the old colour in the first layers, however faint. Every band runs on well past its purge, so its top is the clean colour to compare with.

The reading sheet, such as `out/purge_ladder_hf06.html`, lists every band of every print. Click sharp or tint for each, and it writes the command that records them:

```bash
python3 -I tools/calibrate.py out/purge_ladder_hf06.json --sharp 100=12,13,... --tint 60=12,...
```

To check one fixed purge on every change instead, such as Prusa's own 65 mm³ for Core One PLA, make a single print with `--fixed 65`. It writes `out/purge_fixed65.3mf` and its own reading sheet, `out/purge_fixed65.html`, and its marks are read the same way: `--sharp 65mm3=12,21 --tint 65mm3=13`.

The test files have MMU Auto-Tune turned off, because it would change the purge; its other settings (outer wall last, tips, temperatures) are kept.

### What the readings do

The results go to `local/measurements.json`, kept for your printer, nozzle (standard or High Flow, as the printer profile says, and its size) and the two filaments (colour, type, vendor), so they apply to any project with the same filaments. `tools/matrix.py` uses that file from then on:

- **A change that printed sharp** gets the smallest purge from which it was sharp at every bigger purge too. Nothing is added: the ladder purged exactly as a normal print does. Purge strength above 100 % raises it; below 100 % never lowers it.
- **Sharp at the smallest purge tested** means it may need even less: `calibrate.py` gives the command for a ladder with smaller purges.
- **Tint even at the biggest purge** means the colour model is short for that change. It is raised by one more step for now, and `calibrate.py` gives the command for a follow-up ladder with bigger purges.
- **Every change you didn't measure** is raised by how far the colour model fell short on your worst change that printed sharp.
- **Lowered only by its colour class.** Changes are grouped by the two things the purge rises with: from a strong colour (dark, or saturated) or a weak one, into a light colour or a dark one. A change you didn't measure is lowered only when at least 2 changes of its group printed sharp, none of its group stayed tinted, and no change anywhere needed more than the colour model. It then gets the worst sharp purge of its group as a share of the model, plus one 20 % step, and never less than 95 mm³. Example: black → white sharp at 50 % and red → white sharp at 55 % lets blue → white go to 75 %.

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

The **Tips** setting picks how tips are shaped. Each material gets its own baseline, from Prusa's profiles and what owners report (`research/material_tips.md`):

- **PLA**, including silk, matte, PLA+, high-speed and carbon PLA: Prusa gives them all the same tips. Owners report better tips with more cooling moves on the Core One (its enclosure slows cooling) and a slightly deeper stamp.
- **PETG, PCTG, CPE, PET, ASA, ABS, PC Blend, BVOH**: Prusa already gives these 3 slower cooling moves. Owners disagree on PETG (anywhere from 0 to 5 cooling moves), and the one Core One ABS report fixed fat tips with *fewer* cooling moves, so they keep their own tips. Setting 2's longer pause applies to them too.
- **Not for the MMU** (Prusa ships no MMU profile on the Core One): TPU/FLEX, nylon (PA), PVB, HIPS, PP, PVA. The goal leaves them alone and warns.

Ramming, and the cooler nozzle while ramming, stay each filament profile's own in every setting.

| Tips | Name | PLA | Other MMU materials | Use it when |
|---|---|---|---|---|
| **0** | Community (default) | **5** cooling moves, stamping **49 mm** | their own tips | Always, to start with. |
| 1 | Prusa | 2 cooling moves, stamping 45 mm | their own tips | You want Prusa's own tips, exactly as each filament profile has them. |
| 2 | Community + cool-down | 5 cooling moves, stamping 49 mm, **5 s** pause before ramming | their own tips, **5 s** pause before ramming | Tips come out stringy or hairy: the longer pause lets the nozzle actually cool before the tip forms. |
| 3 | Community, shallow stamp | 5 cooling moves, stamping **45 mm** | their own tips | PLA tips come out fat or blobby: the stamps stop where the ramming left the tip instead of 4 mm further. |

Prusa's own tips: PLA 2 cooling moves, PETG, ASA, ABS, PC and BVOH 3, all stamping 45 mm with a 1.5 s pause before ramming.

What the differences do:

- **Cooling moves:** each one slides the tip up and down the 20 mm cooling tube so it sets hard and thin. Prusa uses 2 for PLA; a Core One owner moved to 5 after jams and got through night prints.
- **Stamping:** before every cooling move after the first, the tip is pushed back by the stamping distance plus 10 mm. At 45 mm it goes back exactly to where the ramming left it; at 49 mm it goes 4 mm further, which an MK4S owner (same Nextruder and cooling tube) found close to perfect on 3 PLA brands. With 5 cooling moves the tip is stamped 4 times.
- **Pause before ramming:** the nozzle is set 20 °C cooler and the printer waits this long before ramming. 1.5 s is barely enough for it to cool.

Each setting adds time to every colour change compared with Prusa's tips (measured on PLA, 12 changes, sliced): 0 about 32 s, 3 about 31 s, 2 about 36 s. PrusaSlicer's time estimate leaves out the longer pause of setting 2, so it shows the same time as 0. Sources are listed in `research/material_tips.md` and `research/community_settings.md`.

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
python3 -I tools/calibrate.py out/purge_ladder_hf06.json --sharp 100=12 --tint 60=12   # record readings
python -I tests/check_measured.py           # offline calibration checks (needs lupa)
```

Data sources are listed in `research/`.

## License

MIT
