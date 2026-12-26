-- "MMU Auto-Tune" print goal: colour and material aware purge, per-brand temperatures,
-- wipe tower on, outer wall last and tip settings per material (community for PLA). Walls are left to the profile.

info = {
    id = "mmu_auto_tune",
    type = "print.print_mode",
    title = "MMU Auto-Tune",
    condition = "feeder.base_model =~ /.*MMU.*/ and not feeder.single_mode",
    params = {
        {name = "no_sparse_layers", label = "No sparse layers (EXPERIMENTAL): 0 off, 1 on", type = "int", default = 0}
    }
}

-- One switch, off by default: No sparse layers, PrusaSlicer's own option for a tower only as
-- tall as its colour changes. It can crash the toolhead into the print, so it is the user's
-- choice. 0/1 because PrusaSlicer's goal card shows a true/false setting as plain text that
-- can't be changed (3.0.0-beta1). The rest is automatic: purge from the slot colours for this nozzle, community tips,
-- the compact tower sized for the nozzle. Settings saved in a project by an older version
-- are ignored.
function execute(opts)
    local tune = require("tune")
    local out, report, warnings = tune.build(api.config, tune.auto(opts), {purge = true, tips = true, safeguards = true})
    tune.log("MMU Auto-Tune", report, warnings)
    return out
end
