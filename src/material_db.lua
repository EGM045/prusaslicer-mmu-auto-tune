-- Per-material MMU3 knowledge: Prusa's shipped Core One MMU3 (Nextruder) toolchange
-- values per material family, MMU support flags, and filament-name keyword traits.

local M = {}

-- Prusa's own values from PrusaResearch.ini (PrusaSlicer 2.9.7, "<material> @COREONE",
-- 0.4 nozzle). Two Nextruder families exist: PLA-like and
-- PETG-like (PETG, ASA, ABS, PC, CF blends share one set). idle_temperature is left
-- alone: with the MMU (SEMM) it only drives ooze prevention and preheat, not tips.
M.FAMILY = {
    pla = {
        filament_unloading_speed = 40,
        filament_unloading_speed_start = 30,
        filament_cooling_moves = 2,
        filament_cooling_initial_speed = 10,
        filament_cooling_final_speed = 3.5,
        filament_stamping_loading_speed = 29,
        filament_stamping_distance = 45,
        filament_minimal_purge_on_wipe_tower = 15,
        filament_ramming_parameters = "250 100 40.1613 40.3548 40.4516 40.3548 40.2581| 0.05 40.1483 0.45 40.3419 0.95 40.3419 1.45 40.3419 1.95 40.3419 2.45 40.3419 2.95 40.3419 3.45 40.3419 3.95 40.3419 4.45 40.3419 4.95 40.3419",
    },
    petg = {
        filament_unloading_speed = 60,
        filament_unloading_speed_start = 60,
        filament_cooling_moves = 3,
        filament_cooling_initial_speed = 5,
        filament_cooling_final_speed = 2.5,
        filament_stamping_loading_speed = 26.5,
        filament_stamping_distance = 45,
        filament_minimal_purge_on_wipe_tower = 35,
        filament_ramming_parameters = "250 100 42.4194 42.4194 42.4194 42.4194 42.4194| 0.05 42.4387 0.45 42.4387 0.95 42.4387 1.45 42.4387 1.95 42.4387 2.45 42.4387 2.95 42.4387 3.45 42.4387 3.95 42.4387 4.45 42.4387 4.95 42.4387",
    },
}

-- filament_type -> family, plus whether Prusa allows it on the MMU at all (Core One
-- MMU3 presets in Prusa's profile bundle 2.5.18; research/material_tips.md). FLEX,
-- PVB, PA, HIPS, PP and PVA+ profiles exclude the MMU; BVOH is allowed.
M.TYPES = {
    PLA = {family = "pla", mmu = true},
    PETG = {family = "petg", mmu = true},
    PET = {family = "petg", mmu = true},
    PCTG = {family = "petg", mmu = true},
    CPE = {family = "petg", mmu = true},
    ASA = {family = "petg", mmu = true},
    ABS = {family = "petg", mmu = true},
    HIPS = {family = "petg", mmu = false},
    PC = {family = "petg", mmu = true},
    PP = {family = "petg", mmu = false},
    PVB = {family = "pla", mmu = false},
    PA = {family = "petg", mmu = false},
    NYLON = {family = "petg", mmu = false},
    FLEX = {family = "pla", mmu = false},
    TPU = {family = "pla", mmu = false},
    PVA = {family = "pla", mmu = false},
    BVOH = {family = "pla", mmu = true},
}

-- Filament-name keywords -> traits that change how much purge is needed.
M.TRAITS = {
    {pattern = "silk", trait = "silk"},
    {pattern = "transl", trait = "translucent"},
    {pattern = "transp", trait = "translucent"},
    {pattern = "clear", trait = "translucent"},
    {pattern = "natural", trait = "translucent"},
    {pattern = "glow", trait = "particles"},
    {pattern = "sparkle", trait = "particles"},
    {pattern = "galaxy", trait = "particles"},
    {pattern = "glitter", trait = "particles"},
    {pattern = "marble", trait = "particles"},
    {pattern = "carbon", trait = "particles"},
    {pattern = "%f[%a]cf%f[%A]", trait = "particles"},
    {pattern = "magnetite", trait = "particles"},
    {pattern = "wood", trait = "particles"},
}

function M.traits(name)
    local out = {}
    if type(name) ~= "string" then return out end
    local lower = name:lower()
    for _, t in ipairs(M.TRAITS) do
        if lower:find(t.pattern) then out[t.trait] = true end
    end
    return out
end

function M.type_info(filament_type)
    if type(filament_type) ~= "string" then return nil end
    return M.TYPES[filament_type:upper()]
end

return M
