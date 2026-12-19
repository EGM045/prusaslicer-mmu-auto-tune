-- "MMU Auto-Tune" print goal: colour and material aware purge, per-brand temperatures,
-- full-height wipe tower, outer wall last and tip settings per material (community for PLA). Walls are left to the profile.

info = {
    id = "mmu_auto_tune",
    type = "print.print_mode",
    title = "MMU Auto-Tune",
    condition = "feeder.base_model =~ /.*MMU.*/ and not feeder.single_mode",
    params = {}
}

-- No settings: everything is automatic. Purge from the slot colours for this nozzle,
-- community tips, the compact tower sized for the nozzle. Settings saved in a project by
-- an older version are ignored.
function execute(opts)
    local tune = require("tune")
    local out, report, warnings = tune.build(api.config, tune.AUTO, {purge = true, tips = true, safeguards = true})
    tune.log("MMU Auto-Tune", report, warnings)
    return out
end
