# MMU Auto-Tune 2.0: design (PrusaSlicer 3.0.0-beta1)

Phase 1, for review. No code in `src/` or `tools/` has changed for 2.0. Written 2026-12-16.

Sources: PrusaSlicer tag `version_3.0.0-beta1` (`90635fd`), read-only at `~/src/prusa-oss/PrusaSlicer`. Prusa profiles `PrusaResearch/2.5.18.ini`. Every slice below was made with the beta1 app's command line.

**Short version.** 2.0's biggest safe saving is giving every colour pair its own purge instead of each slot's worst case. On the painted Benchy that halves what the goal adds (+9.2 g → +4.4 g) without lowering any purge below what the colour model needs. A print goal can't set per-pair purges in beta1, so 2.0 needs a project writer next to the goal. Three tower settings save a few more grams, but each carries some tower risk, so they are your call. Lowering the minimum tower purge lets PrusaSlicer count the tower's own infill as purge. That saves about 1 g, but it is a margin trade, also your call.

---

## 1. Purge model per colour pair

What 1.1.4 does (`src/purge_model.lua`):

| Part | Value | Source |
|---|---|---|
| Floor, every change | 95 mm³ | **measured**: Core One MMU3 strip test, white→black clean at 85–95 (2026-12-02) |
| Lightness/chroma score | K_LIGHTNESS 2.2, P 1.5, K_SRC_CHROMA 0.64, K_DST_CHROMA 0.19 | **assumed, fitted to user reports**: ~250–300 mm³ into white clean, 100–175 bled |
| Pigment dilution score | Kubelka-Munk mixing in 3 bands, CIEDE2000 > 1.0 visible, scaled so black→white equals the score above | **assumed** physics, **assumed** visibility threshold |
| Need per pair | max(score, dilution) + floor, then traits | `purge_model.lua` `M.need` |
| Traits | translucent into ×1.4, silk ×1.35, particles ×1.2, into PETG ×1.3, neon from ×1.15 | **assumed** from vendor and user reports |
| Soluble | ≥ 240 into or out of PVA/BVOH | **Prusa** Knowledge Base |
| Calibration | purge-ladder readings replace the model per pair when they exist (`src/measured.lua`) | **measured**, but `DATA` is empty: no ladder has been printed yet |

**Nozzle.** 1.1.4 detects standard vs HF (`src/tune.lua:167-172`). It uses the kind only to keep calibration readings apart and gives the same mm³ on every nozzle.

Prusa's own profiles, Core One MMU3 (INI):

| Nozzle | multimaterial_purging (base) |
|---|---|
| 0.4 standard | 80 |
| 0.6 standard | 80 |
| HF 0.4 | 240 (3×) |
| HF 0.6 | no MMU3 profile exists |

Prusa therefore purges an HF nozzle 3× more. Earlier you chose to keep HF purges at the standard values ("the numbers shouldn't be this crazy high"). The model in 2.0 has a nozzle factor with three possible settings. **Your call (D1)**:
- 1.0 (today);
- Prusa's 3.0 for HF [Prusa profile];
- a value measured with one ladder on the HF nozzle (recommended).

Nozzle diameter has no evidence either way. Prusa uses 80 for both 0.4 and 0.6, so 2.0 keeps the diameter factor at 1.0 [Prusa profile].

**Proposed 2.0 model.** The model stays as it is, with no coefficient changed without a print:
- The per-pair need stays the same function. 2.0 changes how the need is delivered, not how big it is.
- The calibration path stays. One printed ladder per nozzle fills `measured.DATA` and replaces the model for the measured pairs. That is the only way any number goes down.

## 2. How 2.0 delivers per-pair purges

How the slicer computes purge (`src/libslic3r/src/libslic3r/GCode/WipeTower.cpp:1696-1733`, `extract_wipe_volumes`):

    purge[from][to] = max(custom matrix[from][to]  or  multiplier[to] × base,  minimal purge[to])

Without a custom matrix, everything depends only on the slot being loaded. A goal can therefore never give orange→red less than the worst change into red.

| Path | Can it set purge per pair? | Evidence |
|---|---|---|
| (a) Goal, per-slot floor and multiplier (1.1.4) | **No.** Each slot gets its worst case | `PrintModePlugins.cpp:142-173`: a goal sets only keys flagged `MacroOverrides`/`MacroSlotOverrides` |
| (a') Goal sets `wiping_volumes_matrix` | **No.** The key's location is `Project` with no `overrides_in` | `ConfigDefsFDM.cpp:4859` (matrix), `:4872` (use_custom_matrix) |
| (c1) Plugin Lua project API | **No.** It exposes `add_object`, `insert_layer_custom_gcode`, `clear_layer_custom_steps`, `current_bed` only | `src/slic3r-shared/src/Slic3r/App/Lua/ProjectApi.cpp:897-903` |
| (c2) Beta1 MCP `set_config` | **No.** Project-location keys have no write target | `src/slic3r-shared/src/Slic3r/App/Mcp/ConfigToolGroup.cpp:151-192` (`find_option_target` returns nothing for `Project`) |
| (c3) MCP `open_project` after a file write | Yes, indirectly: something writes the project file, then the app reloads it | MCP tool list (tools are in the beta1 MCP server); needs you to enable MCP; [unverified end to end] |
| (b) Project writer, i.e. `tools/matrix.py` made one-step | **Yes**, already working | 1.1.4 `tune.lua` keeps each slot at its profile minimum when the matrix covers every change |

**Recommendation for 2.0:**
- **(b)** A one-step writer: `tools/matrix.py` plus an `mmu-auto-tune` command.
  - It reads the project.
  - It slices once to learn which slots the print really uses, which the goal can't see.
  - It writes the per-pair matrix for those slots and saves a copy of the project.
  - The goal stays the safety net. If the colours change after the matrix was written, it raises the slot again (as today).
- **(c3)** only as a convenience for you, never required.
- **G from v2_plan, a request to Prusa** to let goals set the matrix, would remove the extra step. It is an outward-facing request, so it's **your call (D2)**.

## 3. Tower body

**How it works in beta1:**
- Each tool change reserves tower depth for its ramming plus its purge (`WipeTower.cpp:1743-1781`).
- `plan_tower()` copies every layer's depth down to all the layers below it (`:1784-1818`). So the biggest purge sets the tower's footprint all the way down to the bed.
- The stability cone's base grows with that depth and the height (`:1810-1817`).
- Every layer with no tool change still prints that footprint as sparse walls and infill.

Painted Benchy, 1.1.4 goal on vs off (`out/ref/tools/tower_parts.py`, beta1):

| Tower part | Goal off | Goal on | Goal adds |
|---|---|---|---|
| Purge lines | 0.3 g | 1.8 g | +1.5 g |
| Sparse layers, no change | 4.5 g | 9.8 g | +5.3 g |
| Walls, brim, cone | 10.3 g | 13.2 g | +2.9 g |
| Ramming, unload, load | 3.0 g | 3.0 g | 0 |

**Correction (3.0 Phase 2):** the split above came from a script that also counted filament moved in and out without being printed (cooling moves, stamping, the load, deretracts), so its parts add up to more than the slicer's tower. The slicer's totals quoted in this document are unaffected. Recounted with only filament laid down (`tools/tower_parts.py`), the 2.0 painted Benchy's tower is purge 1.1 g, ramming 0.4 g, sparse 4.7 g, walls 10.5 g (16.8 g; the slicer's 15.85 g is that × 0.95 used-filament compensation), and the ratio below still holds: purge 1.11 → 0.61 g took sparse + walls 15.20 → 12.61 g, 5.2 g per g.

On a print with few changes, each gram of purge costs about 5 g of tower. Per-pair purges shrink the purge per layer, so they shrink the footprint too. That is why the matrix saves 4.8 g there, not 1 g.

**Tower settings a goal can set** (`ConfigDefsFDM.cpp`): `wipe_tower_width` 4879, `wipe_tower_cone_angle` 4905, `wipe_tower_brim_width` 4892 (single value); `wipe_tower_extra_spacing` 4920, `wipe_tower_extra_flow` 4935, `wipe_tower_bridging` 5013 (per slot).

Measured on top of per-pair purges (`tower_sweep.py`, beta1, grams saved):

| Setting | Painted Benchy | Benchy, ~400 changes | Bin, 698 changes | Risk | Verdict |
|---|---|---|---|---|---|
| Width 60 → 50 | 0.47 | 1.63 | 2.40 | Narrower tower is less stable when tall | **Your call (D3)** |
| Purge line spacing 110 → 100 % | 0.65 | 0.67 | 0.85 | Tighter lines with 250 % flow can build up a ridge for the nozzle to catch | **Your call (D3)** |
| Sparse bridging 10 → 15 mm | 1.19 | 0.48 | −0.14 | Longer bridges sag; the next layer's ramming lands on them | **Your call (D3)** |
| All three | 1.85 | 2.23 | 3.75 | All of the above | **Your call (D3)** |
| Cone angle 25 → 15 / 0 | 0 | not run | not run | Less stable | Drop: no gain measured |
| Width 60 → 100 | −3.5 | not run | not run | — | Drop |
| Brim 3 → 0 | 0.12 | not run | not run | First-layer adhesion | Drop |

Ranked by grams per unit of risk: width 50, then spacing 100 %, then bridging 15. Bridging helps only the Benchy with few changes and costs grams on the bin. None of these is a default in 2.0 unless you choose it.

**Tower infill counted as purge (D4).** `save_on_last_wipe()` (`WipeTower.cpp:1820-1851`) lets the layer's own tower walls and infill count toward the first change's purge. That infill is printed by the new filament right after the purge and before the part (`generate()`, `:1930-1960`; seen in the G-code as `;TYPE:Wipe tower` straight after `CP TOOLCHANGE END`). PrusaSlicer never lets the purge go below the minimum purge, and 1.1.4 sets the minimum to the full need, which switches the credit off.

Test: same goal multipliers, minimum dropped to 15/35, no custom matrix, painted Benchy:
- Result: −1.04 g (33.15 → 32.11 g), −52 s.
- The purge before the first wall (purge lines plus tower lines) still meets the model's need by Prusa's accounting.
- But all 6 changes got 20–56 mm³ less than 1.1.4 actually delivered, because 1.1.4 delivers need plus the tower infill.
- This is a margin trade, so **your call**. Default: off.

## 4. Time

Purge lines run at the filament's speed cap. On the painted Benchy, the 0.6 HF with PLA capped at 30 mm³/s gives 85 mm/s at 1.875 × 0.2 mm, so 3.3 s per 100 mm³. On a 0.4 standard nozzle with PLA at ~15 mm³/s (Inland cap, memory of the bin test) it is ~6.7 s per 100 mm³. Saved time therefore follows saved volume:

| Project | 1.1.4 | Per-pair | Saved |
|---|---|---|---|
| Painted Benchy | 1h18m48s | 1h14m59s | 3.8 min |
| Benchy, ~400 changes | 11h44m47s | 11h10m20s | 34 min |
| Bin | 1d1h55m | 1d1h06m | 49 min |

2.0 does not raise any speed cap. The HF nozzle already halves purge time at its profile's own cap; that's the nozzle's benefit, and 2.0 reports it.

## 5. Bugs found

| # | Where | What | Fix in 2.0 |
|---|---|---|---|
| 1 | `src/tune.lua:426-428` | "PLA and PETG-type filaments in one print" fires when the PETG slot is loaded but unused (painted Benchy, slot 5). The goal can't see which slots are used. | Word it as "loaded" and point to the Unused slots setting; the project writer passes the used slots. |
| 2 | `src/tune.lua:244-246` | Unused-but-loaded slots count as "active": an unused dark slot raises every slot's purge. | Same: the writer knows the used slots; the goal keeps the manual Unused slots setting. |
| 3 | `tools/inspect.py:182, 214` | "Purge" reads only the `CP TOOLCHANGE WIPE` section. It misses the tower infill printed after `END`, which Prusa counts (§3), and part of the loading (known offset). | Report purge before the first wall, as `out/ref/tools/before_visible.py` now does. |
| 4 | `out/ref/tools/before_visible.py` (mine, earlier today) | The first version skipped `;TYPE:Wipe tower` after `END`, so it under-counted purge before walls. Fixed today. Rerun on the bin with matrix + infill purge: **11 of 698 changes short (3–19 mm³)**, not the 98 quoted in the 1.1.4 release notes and in the `src/tune.lua` comment. Infill purge still cuts purge on some changes, so 1.1.4's behaviour stands, but those texts overstate it. | Move it into `tools/` as a maintained check; correct the comment and, with your OK, the release notes (D6). |
| 5 | `src/tune.lua` soluble path | Every slot is raised to 240 when a soluble slot is loaded, even changes that never touch it (known since 1.1.3). | The per-pair writer gives 240 only to pairs that touch the soluble slot. |

The v2 strip-test jam cause is still unknown (see `v2_plan.md` §1). Nothing here addresses it.

## 6. Targets: before → after (beta1 slices)

"1.1.4" = goal only, no custom matrix. "2.0 safe" = per-pair matrix from the same colour model, nothing else. "+ D3" = adds the three tower settings, only if you choose them.

| Project | 1.1.4 total / tower / time | 2.0 safe | 2.0 safe + D3 | Goal off (reference) |
|---|---|---|---|---|
| Painted Benchy, HF 0.6, 6 changes | 33.15 g / 20.67 g / 1h18m48s | 28.32 g / 15.85 g / 1h14m59s | 26.47 g / 14.00 g / 1h12m49s | 23.91 g / 11.43 g / 1h12m10s |
| Benchy, ~400 changes | 167.59 g / 155.95 g / 11h44m47s | 134.28 g / 122.64 g / 11h10m20s | ~132.0 g / ~120.4 g (from the sweep) | — |
| Bin, 698 changes | 442.63 g / 265.56 g / 1d1h55m | 396.31 g / 219.24 g / 1d1h06m | ~392.5 g / ~215.5 g (from the sweep) | — |

**Target check.** The goal adds +9.24 g to the painted Benchy in 1.1.4. 2.0 safe adds +4.41 g (−52 %), which meets "≤ +4.6 g" with no purge below the model's need. With D3 it adds +2.56 g.

Notes on the numbers:
- The ~400 and bin rows come from slices made with Tips 0. The painted Benchy rows use its own saved Tips 1. The two sweep rows marked ~ ran from each project's saved settings, so their times are not comparable with the 1.1.4 column and are left out.
- **Verified in Phase 2** (`tools/purge_check.py`, reading the G-code): every change in the three matrix slices, and in the painted Benchy with D3, gets at least its pair's need. 0 short of 6, 401 and 697 changes.

**The brief's verification needs one change (D5).** "0 changes with less purge than the 1.1.4 baseline" can never pass for per-pair purges: they deliberately give a change less than its slot's worst case, down to that pair's own need. The bar that matches the rule is that every change gets ≥ the model's (or a measured) need for its own pair. I propose that as the 2.0 check.

---

## Your calls

- **D1. Nozzle factor for HF:** 1.0 as today, Prusa's 3.0, or measure with one ladder (recommended).
- **D2. Ask Prusa** to let goals set the purge matrix: approve or skip. It is outward-facing.
- **D3. Tower settings** (width 50, line spacing 100 %, bridging 15): none, some, or all. They're opt-in in the goal either way.
- **D4. Tower infill credit** (lower minimum purge): about −1 g on the painted Benchy, with less margin than 1.1.4. Default off.
- **D5. Verification bar** for 2.0: per-pair need instead of "never below 1.1.4".
- **D6. 1.1.4 release notes** say "98 of 698 changes"; the corrected check gives 11 of 698. Edit the GitHub release text: approve or skip.

**Phase 2 scope, if you approve:**
- A one-step project writer (used-slot detection, per-pair matrix, soluble pairs only).
- The goal kept as the safety net.
- Bug fixes 1–5.
- Opt-in tower settings.
- `before_visible.py` and `tower_parts.py` moved into `tools/` with tests.
- A results table rerun from fresh goal output.

## 7. Phase 2 notes (safe defaults)

- **Tower 1** is a goal setting (`tower`, default 0). Width and sparse bridging are read and moved only toward 50 mm / 15 mm. Purge line spacing is a Percentage, which a goal can write (as a plain number) but cannot read: `ExposedConfigValue` lists the type, but it has no Lua binding. So Tower 1 always writes 100 for every slot; 100 is the slicer's minimum, so it can never spread the lines out.
- **The writer does not fill in Unused slots.** With the matrix, a loaded but unused slot's pairs never occur and cost nothing, and an automatic skip would under-purge if the model is repainted later without rerunning the writer. `matrix.py --slice` only reports the unused slots.
- **Per-pair check** (`tools/purge_check.py`): each change's purge = wipe lines after the WIPE marker + tower lines printed after the change ends and before the first visible feature. Need = goal model with skip 0, custom matrix ignored. All three beta1 projects: 0 changes below need. Tower 1 on the painted Benchy: 0 below need.
- **Inspector** now counts those tower lines too, so Prusa's default reads 64 mm³ for a 65 mm³ setting.
