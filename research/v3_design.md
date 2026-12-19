# 3.0 design: purge per colour pair, as close to the real minimum as evidence allows

Phase 1 only (audit and design). Nothing in `src/`, `tools/` or `tests/` was changed. All slices are PrusaSlicer 3.0.0-beta1. "Need" is the colour model's purge for a pair (`src/purge_model.lua` `need()`, strength 100, no traits); the floor is `FLOOR` = 95 mm³.

**Short version.** On the evidence we have, 3.0 cannot honestly be "10x" on filament. The colour model ranks colour pairs about as well as Bambu's measured tables do (Spearman 0.80 on 95 measured pairs). But every absolute number in it is a hand-set estimate, and there are **zero ladder readings** to tighten it with. The safe gains left without prints are small (detection and warnings, plus a slot-order check that gave 0 g on all three reference projects). The big gain, 7-23 % less filament on prints with many changes (19-31 g on the 401-change Benchy, 30-55 g on the bin) if the expensive pairs turn out 20-40 % over, only exists **if** the owner prints the purge ladder and it shows the expensive pairs print clean at less. Three findings need no prints:

1. The painted Benchy's slot colours are PrusaSlicer's **default placeholder colours**, not the loaded filaments. Its purges are computed for colours the printer may not have.
2. On a **High Flow nozzle** the model purges the same as on a standard nozzle. Prusa's own HF profile purges 3× more, Prusa's KB says a CHT nozzle needs a tower over 1.5× as big, and Bambu's measured HF table needs a median 1.11× more. The model is likely **under-purging on HF**.
3. The model's "gap" term adds purge between near-identical saturated colours (red → slightly darker red: 136 mm³ for a change nobody can see). It never lowers anything, so it is over-purge, not a risk.

---

## 1. Per-hex model audit

### How the model works (`src/purge_model.lua`)

- `need = max(clamp((floor + extra × strength) × traits, floor, 450), soluble floor)` (purge_model.lua:207-224).
- `extra = max(gap, dilution)` (purge_model.lua:197-204):
  - **gap** (purge_model.lua:178-186): `2.2 × max(0, L_to − L_from) × (L_to/100)^1.5 + 0.64 × C_from × L_to/100 + 0.19 × C_to × L_from/100`. Hand-fitted to forum reports (comment at purge_model.lua:7-14).
  - **dilution** (purge_model.lua:148-176): Kubelka-Munk mixing in three bands; finds the leftover share of the old colour at which CIEDE2000 to the new colour drops to 1.0; scaled so black → white equals the gap score (purge_model.lua:190-192).
- Neither term has been fitted to a print on this printer. FLOOR 95 is the one measured value (strip test 2026-12-02, white → black needed 85-95 mm³; purge_model.lua:12-16).

### Table (0.4 standard, PLA, strength 100)

`gap` and `dil` are the two candidate extras; `need` is what the matrix gets. Computed by running `src/purge_model.lua` through lupa (scratch `pairs.py`).

| From → to | L* from → to | C* from → to | gap | dil | need | Flag |
|---|---|---|---|---|---|---|
| black #000000 → white #FFFFFF | 0 → 100 | 0 → 0 | 220.0 | 220.0 | 315 | anchor (calibrated to reports) |
| white → black | 100 → 0 | 0 → 0 | 0 | 0 | 95 | floor, measured |
| red #FF0000 → white | 53 → 100 | 105 → 0 | 169.8 | 267.1 | 362 | over black → white: KM says red pigment tints white harder than black does [estimate] |
| white → red | 100 → 53 | 0 → 105 | 19.9 | 0 | 115 | gap term only |
| red → black | 53 → 0 | 105 → 0 | 0 | 18.9 | 114 | |
| black → red | 0 → 53 | 0 → 105 | 45.5 | 221.4 | 316 | |
| green #00FF00 → white | 88 → 100 | 120 → 0 | 103.6 | 289.4 | 384 | highest in table |
| white → green | 100 → 88 | 0 → 120 | 22.8 | 0 | 118 | gap term only |
| green → black | 88 → 0 | 120 → 0 | 0 | 30.7 | 126 | |
| black → green | 0 → 88 | 0 → 120 | 158.6 | 221.9 | 317 | |
| blue #0000FF → white | 32 → 100 | 134 → 0 | 234.6 | 271.0 | 366 | |
| white → blue | 100 → 32 | 0 → 134 | 25.4 | 0 | 120 | gap term only |
| blue → black | 32 → 0 | 134 → 0 | 0 | 20.4 | 115 | |
| black → blue | 0 → 32 | 0 → 134 | 13.0 | 196.7 | 292 | |
| yellow #FFFF00 → white | 97 → 100 | 97 → 0 | 68.3 | 268.1 | 363 | agrees in kind: Bambu's H2D yellow → white is 900, its cap, the same as black → white |
| white → yellow | 100 → 97 | 0 → 97 | 18.4 | 0 | 113 | |
| yellow → black | 97 → 0 | 97 → 0 | 0 | 21.7 | 117 | |
| black → yellow | 0 → 97 | 0 → 97 | 204.6 | 221.9 | 317 | agrees with Bambu (black → yellow 386, their 2nd highest) |
| dark blue #1E3A8A → light blue #93C5FD | 27 → 78 | 52 → 33 | 104.6 | 105.9 | 201 | |
| light blue → dark blue | 78 → 27 | 33 → 52 | 13.3 | 13.0 | 108 | |
| dark red #8B0000 → pink #FFB6C1 | 28 → 81 | 66 → 28 | 120.6 | 132.4 | 227 | |
| pink → dark red | 81 → 28 | 28 → 66 | 15.2 | 9.4 | 110 | |
| grey #808080 → white | 54 → 100 | 0 → 0 | 102.1 | 133.8 | 229 | |
| white → off-white #F5F5F5 | 100 → 97 | 0 → 0 | 0 | 0 | 95 | floor (could be lower; floor is measured, keep) |
| red #FF0000 → near red #E00000 | 53 → 47 | 105 → 95 | 40.9 | 0 | 136 | **over-conservative**: dilution says invisible, the gap term's chroma parts add 41 |
| Prusa orange #FA6831 → Galaxy black #3D3E3D | 62 → 26 | 78 → 1 | 13.1 | 35.2 | 130 | |
| B orange #FF8000 → B pink #DB5182 | 67 → 55 | 86 → 58 | 37.3 | 99.7 | 195 | painted Benchy (placeholder colours) |
| B orange → B sky #3EC0FF | 67 → 74 | 86 → 44 | 54.7 | 229.4 | 324 | painted Benchy |
| B orange → B coral #FF4F4F | 67 → 59 | 86 → 77 | 42.3 | 60.1 | 155 | painted Benchy |
| B pink → B orange | 55 → 67 | 58 → 86 | 48.8 | 53.3 | 148 | painted Benchy |
| B pink → B sky | 55 → 74 | 58 → 44 | 58.0 | 136.9 | 232 | painted Benchy |
| B pink → B coral | 55 → 59 | 58 → 77 | 34.8 | 53.6 | 149 | painted Benchy |
| B sky → B orange | 74 → 67 | 44 → 86 | 30.6 | 178.7 | 274 | painted Benchy |
| B sky → B pink | 74 → 55 | 44 → 58 | 23.3 | 109.1 | 204 | painted Benchy |
| B sky → B coral | 74 → 59 | 44 → 77 | 27.3 | 175.1 | 270 | painted Benchy |
| B coral → B orange | 59 → 67 | 77 → 86 | 51.9 | 43.3 | 147 | painted Benchy; gap wins |
| B coral → B pink | 59 → 55 | 77 → 58 | 33.4 | 40.7 | 136 | painted Benchy |
| B coral → B sky | 59 → 74 | 77 → 44 | 60.6 | 174.6 | 270 | painted Benchy |

### Check against measured data: Bambu's flush tables

OrcaSlicer ships Bambu Lab's measured flush volumes per colour pair (`resources/flush/flush_data_standard.txt`, 95 pairs of 12 Bambu PLA Basic colours, in 30 mm³ steps; `flush_data_dual_standard.txt` 335 pairs and `flush_data_dual_highflow.txt` 326 pairs of 19 colours for the H2D; read by `FlushVolPredictor.cpp:329-334`, used in `FlushVolCalc.cpp:50-65`). Source: https://github.com/OrcaSlicer/OrcaSlicer/tree/main/resources/flush (data added in commit 81382448). Bambu's hotend, filament cutter and purge path differ from the Nextruder + MMU3, so **only the ranking is comparable, not the mm³**.

| Table | Pairs (below Bambu's 900 cap) | Spearman, our extra vs Bambu | gap term alone | dilution term alone |
|---|---|---|---|---|
| Single nozzle, standard | 95 (95) | 0.80 | 0.63 | 0.80 |
| H2D, standard | 335 (319) | 0.77 | 0.64 | 0.77 |
| H2D, high flow | 326 (300) | 0.79 | 0.66 | 0.79 |

What this says:
- The dilution (Kubelka-Munk) term carries all of the ranking; the gap term adds nothing to it (0.63 vs 0.80). The gap term is kept only by the 1.x rule "no change gets less than the original model" (purge_model.lua:194-196), not by evidence.
- Largest relative disagreements on the single-nozzle table (our share of our max vs Bambu's share of theirs):
  - **Ours relatively low** (possible under-purge): dark blue #0A2989 → yellow #F4EE2A (Bambu 566, its maximum; ours 272), red → green (326 vs 198), black → dark grey #545454 (236 vs 166). Dark blue is a strong tinter that the hex-only model underrates.
  - **Ours relatively high** (possible over-purge): anything → orange #FF6A13 (green → orange 206 vs 310; grey → orange 86 vs 215; slate → orange 116 vs 248), green → brown (86 vs 205), orange → light grey (146 vs 262).
- Into white on the H2D table: black, red, yellow, green, orange and magenta all sit at Bambu's 900 cap; grey #8E9089 330, light blue #0086D6 420, dark blue #0056B8 780. Ours spreads the same colours over 221-381 (grey 221 = 70 % of black → white, Bambu's ≤ 37 %), so ours is relatively **high for greys and light blues into white**, and the 900 cap hides how far apart the strong ones are.
- These are leads for which pairs to ladder-test, not numbers to copy.

### Pigment strength vs lightness contrast: what a hex can and cannot say

| Signal | From hex? | How |
|---|---|---|
| Lightness contrast (dark → light costs most) | yes | L* gap; both terms |
| Absorption per band (a red leftover shows in green at the same L*) | yes, approximately | K/S per R/G/B band from the hex's reflectance (purge_model.lua:135-146) |
| Tinting strength (how much pigment per gram; carbon black and phthalo blue tint far harder than an ochre of the same hex) | **no** | needs a reading; Bambu's dark blue → yellow outlier is this |
| Opacity / translucency | **no** (PrusaSlicer colours have no alpha) | trait from the filament name only (`material_db.lua` traits) |
| Effect pigments (silk mica, glitter, fluorescent) | **no** | name traits: silk 1.35, particles 1.2, neon 1.15 (purge_model.lua:31-32), all [estimate] |
| Whether the hex is the real filament at all | **no** | see Finding 1 |

---

## 2. Nozzle physics

What decides how much has to be purged (PrusaSlicer `src/libslic3r/src/libslic3r/GCode/WipeTower.cpp`):

- **The slicer's purge number** = `max(matrix, minimal purge)` per pair (WipeTower.cpp:1674-1706).
- **Part of the old line counts as purge.** The rest of the last ramming line is credited to the purge (`first_wipe_volume`, WipeTower.cpp:1741-1744), so the purge lines after the WIPE marker read a little under the setting; `tools/purge_check.py` counts those tower lines.
- **Loading does not purge.** The load move is `parking_pos_retraction + extra_loading_move` = 84 − 52 = 32 mm of filament (WipeTower.cpp:1250; Prusa MK4/Core One MMU3 profile, 2.5.18.ini:55241-55244), which brings the new filament down to the melt zone; purging starts after it.
- **What has to be flushed** is the old colour left in the melt zone and on the walls of the nozzle bore, then the mixing tail. That volume is set by the hotend and nozzle, not by the nozzle diameter's orifice alone.

Prusa's own base purge (`multimaterial_purging`, 2.5.18.ini):

| Core One MMU3 profile | Base | Line |
|---|---|---|
| 0.4 standard | 80 | 55760 |
| 0.6 standard | 80 | 55766 |
| HF 0.4 | 240 | 55715 |
| HF 0.6 | none (the owner's own profile uses 80) | — |

Prusa PLA profiles scale 80 by 81.25 % = 65 mm³ (2.5.18.ini:8635), and Prusa's Knowledge Base says a CHT nozzle "needs a tower over 1.5 times as big" (https://help.prusa3d.com/article/mmu3-prusa-nozzle-vs-cht-nozzle_779168).

Bambu's H2D tables give the only measured standard-vs-high-flow comparison per colour pair: on 284 pairs below the cap, **HF / standard = median 1.11, mean 1.18, range 0.38-2.78; HF needs at least as much on 221 of 284** (and hits the 900 cap on 26 pairs vs 16).

**Scaling rule (estimate, not applied):**
- Nozzle diameter (0.4 → 0.6, same hotend): factor 1.0. Prusa uses the same base for both [Prusa profile, not measured by us].
- High Flow / CHT: factor somewhere between 1.1 (Bambu median, a different hotend) and 1.5 (Prusa KB). Prusa's 3× is a single flat number for every change, not a per-pair need.
- The HF factor stays **1.0** as the owner decided. The evidence says that is likely **under-safe** on HF. See D2.

---

## 3. Colour order (read-only, PrusaSlicer beta1)

- Each layer's extruders are sorted by slot number and de-duplicated (`ToolOrdering.cpp:336-343`).
- With `toolchange_ordering = optimized` (the default), the extruder still loaded from the last layer is rotated to the front (`ToolOrdering.cpp:383-398`); the layer ends on its highest remaining slot (`ToolOrdering.cpp:416`).
- So **which filament sits in which slot decides which colour pairs happen**. Swapping slots (and the project's slot numbers with them) prints an identical part with different changes.
- A goal can set `toolchange_ordering` (ConfigDefsFDM.cpp:3993-3996, `overrides_in` includes MacroSlotOverrides), but `cyclic` only adds a change per layer, so it never helps.

Simulation (scratch `order.py`): reimplements `reorder_extruders` and reproduces the real G-code change list exactly (painted Benchy 6/6, Benchy 401/401, bin 697/697). Then it scores every assignment of the 4 used filaments to slots with the project's per-pair purge:

| Project | Purge as loaded | Best order | Worst order |
|---|---|---|---|
| Painted Benchy | 1064 mm³ | same (every order ties: 3 layers with 2 colours) | 1064 |
| Benchy, 401 changes | 77 796 mm³ | **as loaded** | 98 025 (+26 %) |
| Bin, 697 changes | 143 305 mm³ | **as loaded** | 150 729 (+5 %) |

The reference projects are already in their best order (black in slot 1). The lever is worth **0 g on them**. It protects a user who loads the colours in a bad order (up to 26 % more purge on the Benchy). Doing it for real means remapping the project's slot numbers, painted segmentation included, which is the riskiest code in the plan. A report-only version ("load slot 3's filament into slot 1 to save N g") needs no project edit.

---

## 4. Data collection plan (owner prints)

What exists: three ladder prints from 2026-12-07 (`out/purge_ladder-100/75/50.3mf`, black/white/blue/red PLA, 12 pairs each, 34-38 min and 10.7-15.2 g each). They were made before beta1 and before Tips 0, and **never read**. Regenerate rather than print them.

Minimum set, per nozzle:

1. **Slots:** the owner's real filaments with their real hex colours in the project: black, white, blue, red, yellow (the owner's usual loading). 5 slots → 20 pairs; 7 of them (into black, and white into a colour) are 95-120 mm³, at or near the floor.
2. **Skip the floor pairs.** The floor is already measured (85-95), and Prusa's 65 mm³ is known bad, so a ladder below 95 tests nothing new. Ladder only the pairs whose need is above about 130 mm³.
3. **Levels 100, 80, 60** for those pairs (60 % of 315 is 189, still twice the floor). A pair that tints at 100 gets a follow-up at 150, 125.
4. **Each nozzle the owner prints with gets its own ladder** (`src/measured.lua` keeps standard and HF readings apart, measured.lua:43-61). The HF ladder is what settles D2.

Commands (`TEMPLATE.3mf` = any project with the right printer, nozzle and real slot colours):

```bash
python3 -I tools/purge_ladder.py TEMPLATE.3mf --pairs 12,13,14,15,32,34,35,42,43,45,52,53,54 --levels 100,80,60
# print out/purge_ladder-100.3mf, -80, -60; mark every band sharp or tint on out/purge_ladder.html
python3 -I tools/calibrate.py out/purge_ladder.json --sharp 100=12,13 --tint 60=12 ...   # the sheet writes this line
python3 -I tools/matrix.py project.3mf --measured local/measurements.json --slice
```

(Pair list = the 13 pairs whose need is above 130 mm³ with slots 1 black, 2 white, 3 blue, 4 red, 5 yellow, at pure hexes: 147-366 mm³. The other 7 are 95-120 and sit at or near the measured floor. With the real hexes, rerun the model and take the pairs above 130. The tool's `--slots 12345` form makes all 20.)

**From readings to constants.**
- Today a reading sets its own pair exactly (clean + margin) and raises every other pair by the worst shortfall; it never lowers an unmeasured pair (measured.lua:63-123).
- Proposed fit (D3):
  1. Group pairs into classes by the model's two signals: into-light (L_to > 70) vs not, and source K/S strength high vs low.
  2. A class's purge may drop to `max(model × r, floor)`, where r = the highest clean/model ratio measured in that class, rounded **up** one ladder step (20 %).
  3. Only after every measured pair in the class printed sharp at r or below.
  4. Any pair that tinted raises its whole class (raises are free).
  5. Classes without readings stay at the model.

---

## 5. Levers, ranked

Grams are from beta1 slices of the 2.0 per-pair projects, purge scaled as stated, everything else equal (scratch `scenario.py`). They show what a ladder result would be worth. They are **not** approved purges.

| Project | Per-pair 2.0 (total / tower / time) | Pairs above floor × 0.8 | × 0.6 |
|---|---|---|---|
| Painted Benchy, 6 changes | 28.32 g / 15.85 g / 1h14m59s | 26.96 g / 14.49 g / 1h13m58s (−1.36 g) | 25.38 g / 12.90 g / 1h13m00s (−2.94 g) |
| Benchy, 401 changes | 134.24 g / 122.64 g / 7h48m16s | 115.32 g / 103.72 g / 7h28m52s (−18.92 g, −14 %) | 103.56 g / 91.96 g / 7h16m35s (−30.68 g, −23 %) |
| Bin, 697 changes | 396.26 g / 219.24 g / 19h15m05s | 366.71 g / 189.69 g / 18h45m35s (−29.55 g, −7 %) | 341.47 g / 164.44 g / 18h20m09s (−54.79 g, −14 %) |

Tower grams are the slicer's own figure. Pairs at the floor (95) were never lowered. Where the tower filament goes on the Benchy with 401 changes (deposited only, scratch `tower_deposit.py`, matches the slicer's figure / 0.95 used-filament compensation within 0.5 %): purge lines 92.3 g, ramming 25.2 g, sparse layers 3.4 g, walls 8.2 g. On prints with many changes the purge itself is the tower, so only a lower purge (L2) moves the needle; tower settings can't.

| # | Lever | Grams | Risk | Evidence | Needs |
|---|---|---|---|---|---|
| L1 | **Placeholder-colour warning**: goal and writer warn when the slot colours are PrusaSlicer's default MMU3 set (`#FF8000;#DB5182;#3EC0FF;#FF4F4F;#FBEB7D`, 9 printer profiles in 2.5.18.ini) or a filament colour is empty | 0 (quality) | none | the painted Benchy has exactly that set and empty filament colours | D1 (warning text only) |
| L2 | **Ladder-fitted classes** (section 4) | if readings allow 20 %: −1.4 / −18.9 / −29.6 g; 40 %: −2.9 / −30.7 / −54.8 g (painted / Benchy / bin) | low: lowers only what printed sharp, one step of margin | today none; needs the readings | owner prints (about 2 h and 40 g per nozzle, judging by the 12-07 ladder files) [estimate], D3 |
| L3 | **HF factor** from an HF ladder | raises HF purges (more filament, more quality) | none for quality | Prusa 3× / KB 1.5× / Bambu 1.11× | owner prints on HF, D2 |
| L4 | **Drop the gap term where dilution is lower** (e.g. red → near red 136 → 95) | small: white → blue 120 → 95 and white → red 115 → 95 are gap-led, so about 1.8 cm³ (2.3 g) of purge on the Benchy (82 such changes), 0.2 g on the bin, 0 on the painted Benchy [estimate from change counts, not sliced] | low, but it lowers a purge without a print | Spearman: gap adds nothing to the ranking | ladder pair of two near colours, D4 |
| L5 | **Slot-order report** (section 3) | 0 on the 3 projects; up to 26 % of purge when loaded badly | none (report only) | exact `reorder_extruders` simulation | D5 |
| L6 | Slot-order **remap** of the project (incl. painted segmentation) | same as L5 | high: rewrites painting data | — | not proposed |

---

## Bugs found

| # | Where | Bug | Fix (Phase 2, with your OK) |
|---|---|---|---|
| B1 | `tools/tower_parts.py` (2.0, committed on `v2`) | Adds every positive E move: the cooling moves, stamping and the 32 mm load (filament moved in and out, never printed) count as "ramming / load", and deretracts count as walls. On the painted Benchy it reports a 22.73 g tower; the slicer says 15.85 g. Deposited-only counting gives 16.75 g, which × 0.95 compensation = 15.9 g. | Count only G1 moves with X/Y and E > 0, and inside a tool change only the ramming lines (after UNLOAD, before the first retract). Test against the slicer's figure. |
| B2 | `README.md` "Tower size" (2.0, `v2`) | Quotes B1's numbers: "purge lines are 1.1 g of the tower's 22.7 g". Correct: 1.1 g of 16.8 g (purge 1.1, ramming 0.4, sparse 4.7, walls 10.5). The Tower 1 savings quoted there come from the slicer's totals and stand. | Reword with the corrected split. |
| B3 | `research/v2_design.md` §3 | Its tower split used the old `out/ref/tools/tower_parts.py`, same overcount. Its totals and tower grams are the slicer's and stand, and so does "about 5 g of tower per g of purge": recounted deposited-only on the painted Benchy, purge 1.11 → 0.61 g took sparse + walls 15.20 → 12.61 g, 5.2 g per g. | Note the correction. |

## Owner decisions

- **D1. Placeholder-colour warning (L1).** Recommended. Zero risk, protects every user who never set slot colours. Proposed as a warning only, never a block.
- **D2. HF nozzle.** Keep factor 1.0 (your earlier call) until an HF ladder is printed, or raise HF now to a conservative 1.2× (between Bambu's 1.11 and Prusa's KB 1.5)? Raising never cuts quality; it costs filament on HF prints.
- **D3. Print the ladder** (section 4), then let class-wise fitting lower purges only where bands printed sharp, with one 20 % step of margin.
- **D4. Gap term.** Keep it as the 1.x safety floor (current), or let a near-colour ladder pair decide whether the dilution term alone is enough.
- **D5. Slot-order report** in `matrix.py --slice` ("load slot X's filament into slot Y: N g less purge"). No project edits.

Not proposed: remapping slots inside the project (L6), anything below the measured floor of 95, any tip-forming change, any tower-height change.

---

## Phase 2 (D1, D3, D5 approved; D2 and D4 not)

What changed:

- **D1:** the goal warns when 2 or more active slots still have PrusaSlicer's default MMU3 colours (`tune.lua` `M.PLACEHOLDER_COLOURS`, safeguards). Warning only; no purge changes.
- **D3, fitting:** `measured.lua` `class_ratios` + `calibrate(..., fit)`; classes from `tune.lua` `M.colour_class` ("dark"/"strong"/"weak" into "light"/"dark"; "dark" = source L* below 30, split off 12-18 after the first 0.4 ladder: black -> white and black -> yellow tinted at 30 % while blue, red and yellow -> white were sharp). A class is per filament type too (12-18): PLA readings never lower PETG, ASA or mixed-material changes. An untested change is lowered only if its class has ≥ 2 changes sharp, none tinted, and no measured change anywhere was above the model (k = 1). It goes to the worst sharp/model ratio + 0.2, never below 95.
- **D3, ladder:** `purge_ladder.py --above MM3` tests only changes above that purge. When they can't chain on their own, it adds filler changes, purged at the full model in every print, marked "filler, not read" and skipped by `calibrate.py`.
  - Generated for the 0.4 standard nozzle from `out/matrix/bin-matrix.3mf` (slots 1-4: black, white, blue, red PLA): `out/purge_ladder_v3-100/-80/-60.3mf`, sheet `out/purge_ladder_v3.html`.
  - 7 tested changes plus 2 filler white → black bands per print; 35m35s / 11.92 g, 34m41s / 10.66 g, 33m40s / 9.28 g. Every self-check PASS.
- **D5:** `tools/slot_order.py`, run by `matrix.py --slice`. It reproduces PrusaSlicer's per-layer order, refuses to judge when the simulation does not match the G-code, and suggests a slot swap only for a saving of 2 % or more.
- **B1-B3:** `tower_parts.py` counts only filament laid down; README and v2 design corrected.

Checks:

- With no readings, the written matrices and the goal's output are identical to 2.0 on all three projects (compared as data against the committed code).
- The six test suites pass, and `build.py` leaves no `require(`.

| Project | 2.0 (total / tower / time) | Phase 2 (no readings yet) | Changes short | Jam guard | Slot order |
|---|---|---|---|---|---|
| Painted Benchy, HF 0.6 | 28.32 g / 15.85 g / 1h14m59s | 28.32 g / 1h14m59s | 0 of 6 | 6 PASS, 0 FAIL | already best |
| Benchy, 401 changes | 134.24 g / 122.64 g / 7h48m17s | 134.24 g / 7h48m17s | 0 of 401 | 6 PASS, 0 FAIL | already best |
| Bin, 697 changes | 396.26 g / 219.24 g / 19h15m05s | 396.26 g / 19h15m06s | 0 of 697 | 6 PASS, 0 FAIL | already best |

The painted Benchy now warns that slots 1-5 still have the default colours. The filament savings in section 5 (L2) arrive only once the ladder is printed and read.

### 0.6 HF ladder and tower study (after Phase 2)

**HF ladder:**
- The owner prints on the 0.6 HF nozzle.
- Template: `out/ref/hf06-ladder-template.3mf` is the painted Benchy's HF 0.6 profile with real slot colours (black, white, blue, red; yellow slot 5 unused).
- Prints: `out/purge_ladder_v3_hf06-100/-80/-60.3mf`, sheet `out/purge_ladder_v3_hf06.html`.
- Each print: 7 changes + 2 fillers; 44m32s / 15.26 g, 44m02s / 13.71 g, 43m33s / 12.22 g.

**Line rounding:**
- With 0.6 lines PrusaSlicer purges in whole tower lines of about 20 mm³ (0.4: under 8), so a change purged up to 17.7 mm³ more or 12.4 less than planned.
- The ladder check now allows one tower purge line.
- `calibrate.py` records max(planned, really purged), so a sharp reading never claims less purge than the print got.

**Where the tower goes (painted Benchy, HF 0.6, 0.2 mm layers):**
- Tower 15.85 g of 28.32 g: purge lines 1.1 g, ramming 0.4 g, sparse infill 4.7 g, walls 10.5 g.
- The tower runs to the last change at 37.4 mm (187 layers).
- Every layer gets two perimeters, an inner one round the sparse section and the outer wall (`WipeTower::finish_layer`, not a setting): about 0.056 g a layer.
- The footprint is 60 × 17-28 mm.

**Tower settings, sliced one at a time** (beta1; 0 changes short in every case):

| Variant | Tower g | Total g | Time |
|---|---|---|---|
| profile (60 mm, 110 %, 10 mm bridges, cone 25) | 15.85 | 28.32 | 1h14m59s |
| cone 0 | 15.85 | 28.32 | same (no cone on this tower) |
| width 45 / 40 / 35 | 15.41 / 15.25 / 15.78 | 27.88 / 27.73 / 28.26 | -1 min |
| spacing 100 % | 15.19 | 27.67 | 1h14m29s |
| bridging 15 / 20 | 14.65 / 14.06 | 27.13 / 26.53 | -1.5 / -2 min |
| Tower 1 (50 mm, 100 %, 15 mm) | 14.00 | 26.47 | 1h12m49s |
| 40 mm, 100 %, 15 mm | 13.59 | 26.07 | 1h12m09s |
| 40 mm, 100 %, 20 mm, cone 0 | 12.75 | 25.23 | 1h11m23s |
| 0.3 mm layers (quality change, not a tower setting) | 13.90 | 27.17 | 57m36s, 10 changes |

**Conclusion:**
- The purge is already about 7 % of the tower.
- The rest is structure needed to carry the tower up to the last change. Tower settings can trim it by 12-20 % at most.
- Bridging past 15 mm is beyond every Prusa profile (5-10 mm), and narrower towers are less stable, so neither is a default.
- Tower 1 (opt-in since 2.0) is the measured, low-risk cut: -1.85 g on this print.
- Nothing structural can go without `wipe_tower_no_sparse_layers` (rejected) or fewer layers.

### Everything per profile (owner, 12-17)

**Tower 0 is now automatic:**
- The sparse bridges are sized to the nozzle as Prusa sizes them: 25 × diameter (Core One / MK4 10 mm at 0.4, the 0.25 nozzle profiles 6 mm).
- Prusa's bigger-nozzle profiles inherit 10 mm, so the goal lengthens bridges to 15 mm on a 0.6 and 20 mm on a 0.8, and never shortens them.
- A 0.4 is unchanged: the goal output for the bin project has no tower keys, and its slice is identical to 2.0.
- On the HF 0.6 painted Benchy the goal writes 15 mm: tower 15.85 → 14.65 g, total 28.32 → 27.13 g, 1h14m59s → 1h13m35s. That slice has 0 changes short and the jam guard passes, 0 FAIL.
- Tower 1 bridges take the longer of 15 mm and the nozzle's.

**The ladder needs no template:**
- With no project, `purge_ladder.py` copies PrusaSlicer 3's newest autosave (`backup_projects/*.3mf`) and names the printer from `presets/preset-last-selection.json`.
- Defaults: every slot of the most common filament type, --above 130, --levels 100,80,60. Files are named for the nozzle (`purge_ladder_hf06-*`).
- It refuses to run when 2 or more tested slots still have PrusaSlicer's default colours. The owner's open project (0.6 HF, PLA slots 1-4, ASA slot 5) has them in slots 1-4, so the earlier HF files made from `hf06-ladder-template.3mf` assume black, white, blue and red.
