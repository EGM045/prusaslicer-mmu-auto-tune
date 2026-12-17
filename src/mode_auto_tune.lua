-- "MMU Auto-Tune" print goal: colour and material aware purge, per-brand temperatures,
-- full-height wipe tower, outer wall last and tip settings per material (community for PLA). Walls are left to the profile.

info = {
    id = "mmu_auto_tune",
    type = "print.print_mode",
    title = "MMU Auto-Tune",
    condition = "feeder.base_model =~ /.*MMU.*/ and not feeder.single_mode",
    params = {
        {name = "strength", label = "Purge strength (%) - raise if colours bleed", type = "int", default = 100},
        {name = "skip", label = "Unused slots (e.g. 34 = ignore slots 3 and 4)", type = "int", default = 0},
        {name = "tip_step", label = "Tips: 0 community, 1 Prusa, 2 +5 s cool-down, 3 stamping 45 (see README)", type = "int", default = 0},
        {name = "tower", label = "Tower: 0 auto for your nozzle, 1 compact (smaller, less stable; see README)", type = "int", default = 0}
    }
}

function execute(opts)
    local tune = require("tune")
    local out, report, warnings = tune.build(api.config, opts, {purge = true, tips = true, safeguards = true})
    tune.log("MMU Auto-Tune", report, warnings)
    return out
end
