# What other people use: purge and tip settings (read 2026-12-07)

## Purge volumes

| Source | Black → white | White → black | Other changes | Notes |
|---|---|---|---|---|
| Prusa's Core One PLA profile, 0.4 nozzle (PrusaSlicer 3.0 INI) | 65 | 65 | 65 | 0.8125 × 80 mm³, the same for every change |
| Prusa Knowledge Base example (MMU2S/MMU3 era) | 150 | 50 | — | unload + load per colour: black 80/30, white 20/70 |
| Prusa Knowledge Base, CHT nozzle | — | — | — | the stock values are "clean" with the Prusa nozzle; a CHT nozzle needs a tower over 1.5 times as big |
| MMU Auto-Tune colour model (ours) | 314 | 95 | 114–347 | ladder tests 100 / 75 / 50 % of these |
| Bambu forum, PETG, hand-calibrated over 56 changes | 600–850 (auto) | — | — | about 43 % of Bambu Studio's auto values was enough; 9 of 56 over by > 200 mm³, 4 of 56 short; changes to white and from black need the most |

Prusa's guidance adds extra purge for silk, glitter and other additives, and for soluble supports. The Knowledge Base has no calibration print or minimum purge value.

## Tip forming and jams (Core One + MMU3, 2025–2026 forum threads)

No Prusa staff answers and no official profile changes in these threads. Community reports:

- **Friction causes skipped ramming:** a drybox, a long or 2.0 mm bore PTFE tube, or a buffer adds drag, and the fast ramming moves then skip on the extruder. Bypassing them gave clean tips. Prusa uses 2.5 mm bore PTFE.
- **Ramming time shapes the tip more than cooling moves do.** Prusa's MMU default for PLA is quoted as 3 cooling moves and 1.25 s of ramming. People tried 1–5 cooling moves; one Core One user moved from 2 to 5 and got through a night print.
- **Same temperature for all PLA slots:** Prusa support, quoted second-hand (2024), fixed blobs and crashes on the tower by using the Generic multi-material filament settings and one temperature for every PLA. Others confirmed it.
- **Stamping distance:** an MK4S user tried 40 and 52 mm, settled on 49 (default 45) and called it close to perfect on 3 PLA brands.
- **Idler and firmware:** stronger idler tension (4 turns) helped some. A community MMU firmware fork claims MMU firmware 3.0.4 changed idler timing and slot 4/5 preloading; it is unofficial.
- **End-of-print unload:** a community end G-code cools the nozzle (PLA 175 °C) and pre-retracts 16 mm before the final unload; reported to help.

## Sources

- https://help.prusa3d.com/article/purging-volumes-mmu_125097
- https://help.prusa3d.com/article/mmu3-prusa-nozzle-vs-cht-nozzle_779168
- https://forum.bambulab.com/t/ams-flushing-volumes-calibration-purge-reduction/37062
- https://forum.bambulab.com/t/how-to-lower-flush-volume/52756
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-hardware-firmware-and-software-help/mmu3-mk4-wipe-tower-issuestoo-much-purged/
- https://forum.prusa3d.com/forum/prusa-core-one-hardware-firmware-and-software-help/core-one-mmu3-filament-unloading-getting-stuck/
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-assembly-and-first-prints-troubleshooting/mmu3-tip-tuning
- https://forum.prusa3d.com/forum/original-prusa-i3-mmu3-hardware-firmware-and-software-help/core-one-mmu3-filament-not-retracting-fully-possible-buffer-push-back
