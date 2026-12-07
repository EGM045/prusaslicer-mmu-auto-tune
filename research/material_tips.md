# Tip settings by material (read 2026-12-07)

What Prusa ships for the Core One + MMU3 (standard 0.4 nozzle) and what owners report, per material. Prusa values are from the current profile bundle (PrusaSlicer-settings-prusa-fff, `PrusaResearch/2.5.18.ini`, commit of 2026-12-02, inheritance resolved) and PrusaSlicer 3.0's own presets. User reports are forum posts with numbers; none are Prusa staff.

## Prusa's tips per material (Core One / MK4S, MMU3)

| Material | MMU3 allowed by Prusa | Cooling moves | Cooling speed | Stamping | Unload start / unload | Min. purge |
|---|---|---|---|---|---|---|
| PLA, and every PLA variant (silk, matte, PLA+, Tough, high speed, Blend, rPLA, carbon) | yes | 2 | 10 → 3.5 mm/s | 45 mm @ 29 mm/s | 30 / 40 mm/s | 15 mm³ |
| PETG, PCTG, CPE, PET | yes | 3 | 5 → 2.5 mm/s | 45 mm @ 26.5 mm/s | 60 / 60 mm/s | 35 mm³ |
| ASA, ABS, PC Blend | yes (Prusament ASA, Prusa ABS, Prusament PC Blend, Buddy3D) | 3 | 5 → 2.5 mm/s | 45 mm @ 26.5 mm/s | 60 / 60 mm/s | 35 mm³ |
| BVOH | yes | 3 | 10 → 3.5 mm/s | 45 mm @ 29 mm/s | 60 / 60 mm/s | 35 mm³, purge ×2 |
| PVA+ | profile excludes MMU | 2 | | 45 mm | | 35 mm³ |
| PVB | appears excluded from MMU (inherited condition) | 2 | 10 → 3.5 mm/s | 45 mm | 30 / 40 mm/s | 35 mm³ |
| HIPS, PA / nylon, PA-CF, PC-CF, PETG-CF, PP | excluded | | | | | |
| TPU / FLEX | excluded ("officially not supported") | 4 | 2.2 → 3.4 mm/s | none | 100 / 90 mm/s | 15 mm³ |

Same for every material on Core One / MK4 + MMU3 (PrusaSlicer 3.0 `preset-filament-common.yaml`): ramming 20 °C cooler and a 1.5 s pause before ramming. Ramming lasts about 1.25 s on the standard nozzle and 0.5 s on High Flow. Printer: cooling tube 20 mm, cooling tube retraction 45, parking 84, extra loading move −52. Prusa gives no special tips for the heated chamber (ABS/ASA/PC change only chamber and idle temperatures).

## What owners report

| Material | Printer | Change | Result | Source |
|---|---|---|---|---|
| PLA (and one unstated) | Core One MMU3 | cooling moves 2 → 5; nozzle logs showed the enclosure slows cooling | first good overnight print | core-one-mmu3-2 (agoode, 08/2025) |
| PLA, 3 brands | MK4S MMU3 | stamping 45 → 49 | "close to perfect" | mmu3-tip-tuning |
| ABS | Core One MMU3 | 3 cooling moves / 1.25 s ramming → 1 move / 0.5 s ramming | fat tips gone, 50 flawless unattended changes | tips-look-fantastic (Chris Hill, 07/2025) |
| PETG | MK4-class MMU3 | cooling moves 1 → 0 | 100 changes, 1 failed pull; would not keep 0 | wipe-tower-slowness (04/2024) |
| PETG (mostly) | Core One MMU3 | end G-code: fan, 5 s wait, pre-retract 16 mm, unload at 190 °C | tips "way nicer" (final unload only) | core-one unloading p2 (11/2025) |
| PETG | MK3S MMU2S (older) | 3 slow moves, 0.5 s ramming, fans off | thousands of changes | postid/382759 (2021-22) |
| PETG, matte PLA | MK3S+ MMU3 (older) | 4–5 moves 20 → 10 mm/s, 4.5 s ramming, unload 140/90 | 300+ changes | mmu3-tip-tuning p3 |
| TPU 95A | MK4S MMU3 | old FLEX defaults (4 moves, no stamping, unload 100/90) with the MMU exclusion removed | 50 changes per print OK; others call it unreliable | tpu-on-mmu3 (2024-26) |

## Reading

- PLA: Prusa treats every PLA variant the same. More cooling moves on the Core One have the one direct report and a physical reason (enclosure slows cooling); stamping 49 has one MK4S report.
- PETG family: owners disagree (0 to 5 cooling moves; "all ramming is bad for PETG" vs 4.5 s ramming). The most repeated advice is dry filament and a cooler tip. No Core One report with numbers.
- ASA / ABS / PC: the only Core One report with numbers went the other way from PLA: fewer cooling moves and shorter ramming for fat tips. Nothing for PC.
- Not through the MMU per Prusa: TPU/FLEX, PA, PVB, HIPS, PP, carbon/glass-filled grades, PVA+. BVOH is allowed with its own tips and double purge.
- Prusa's tip check order (MMU3 setup and inspection article): temperature ±2 °C first, then 2–3 more cooling moves, then unload speed +10 mm/s.

## Sources

- https://github.com/prusa3d/PrusaSlicer-settings-prusa-fff (PrusaResearch/2.5.18.ini)
- https://help.prusa3d.com/article/mmu3-setup-and-inspection_688142
- https://help.prusa3d.com/article/water-soluble-materials-pva-bvoh_162860
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-assembly-and-first-prints-troubleshooting/core-one-mmu3-2/
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-hardware-firmware-and-software-help/tips-look-fantastic-but-diameter-is-too-big-for-reentry
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-general-discussion-announcements-and-releases/wipe-tower-slowness
- https://forum.prusa3d.com/forum/prusa-core-one-hardware-firmware-and-software-help/core-one-mmu3-filament-unloading-getting-stuck/paged/2
- https://forum.prusa3d.com/forum/postid/382759
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-assembly-and-first-prints-troubleshooting/mmu3-tip-tuning/paged/3
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-hardware-firmware-and-software-help/tpu-on-mmu3
- https://forum.prusa3d.com/forum/prusa-core-one-assembly-and-first-prints-troubleshooting/solved-mmu-layer-shift-from-nozzle-getting-stuck-in-wipe-tower
