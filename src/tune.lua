-- Builds the per-slot override table for the MMU Auto-Tune print goal: colour and
-- material aware purge, per-brand temperatures and print safeguards.

-- Modules load lazily: the slicer scans every .lua file for an `info` table in a
-- bare engine with no module loader, so loading modules at the top would abort that scan.
local model, db, cindex, temps
local function deps()
    if not model then
        temps = require("temps")
        model = require("purge_model")
        db = require("material_db")
        cindex = require("colour_index")
    end
end

-- Traits Prusa's material database gives this exact hex, plus secondary colours.
local function index_traits(hex)
    local out, sec = {}, {}
    if type(hex) ~= "string" then return out, sec end
    local h = hex:match("#?(%x%x%x%x%x%x)")
    local row = h and cindex.HEX[h:upper()]
    if not row then return out, sec end
    local letters, rest = row:match("^(%a*):?(.*)$")
    local map = {s = "silk", t = "translucent", p = "particles", n = "neon", m = "multicolour"}
    for l in letters:gmatch("%a") do if map[l] then out[map[l]] = true end end
    for c in rest:gmatch("%x%x%x%x%x%x") do sec[#sec + 1] = "#" .. c end
    return out, sec
end

local M = {}
M.index_traits = index_traits
-- With infill purge on (set on the object by the user), share of each purge kept
-- on the tower: the first half carries nearly all of the old colour. Never below
-- Prusa's own minimal purge (PLA 15, PETG family 35 mm3).
M.TOWER_SHARE = 0.5
-- Tip tests (PLA only, see README). Prusa 3.0 Core One
-- MMU3 PLA: ramming delta -20 C, pause before ramming 1.5 s, 2 cooling moves at
-- 10 -> 3.5 mm/s. The -20 C is sent as M104 (no wait), so the nozzle has barely
-- cooled when the tip forms (WipeTower.cpp, 3.0-alpha15).
--   1: 4 cooling moves (Prusa KB and Core One user reports; Prusa's own PETG uses 3)
--   2: 1 + pause before ramming 5 s, so the -20 C actually reaches the tip
--   3: 2 + a 5th cooling move
M.TIP_TESTS = {
    {filament_cooling_moves = 4},
    {filament_cooling_moves = 4, filament_ramming_initial_delay = 5},
    {filament_cooling_moves = 5, filament_ramming_initial_delay = 5},
}
M.TOWER_MIN = {pla = 15, petg = 35}

local function try(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

-- Per-slot list from the config; tolerates "a;b;c" strings and scalars.
local function slot_list(config, key)
    local v = try(function() return config:value(key) end)
    if type(v) == "string" then
        local out = {}
        for part in (v .. ";"):gmatch("([^;]*);") do out[#out + 1] = part end
        return out
    end
    if type(v) == "table" then return v end
    if v ~= nil then return {v} end
    return {}
end

local function clampi(x, lo, hi, default)
    if type(x) ~= "number" then return default end
    return math.max(lo, math.min(hi, x))
end

-- Return `percent` in the same shape the slicer uses for this key
-- (Prusa's own vase mode returns fill_density as a plain number).
local function like(sample, percent)
    if type(sample) == "string" then return string.format("%d%%", percent) end
    return percent
end

-- Gather everything we know about each slot.
-- opts.generic_silk (0/1): PrusaSlicer recommends "Generic PLA Silk" as the base
-- profile for many plain PLAs (e.g. Inland PLA Basic), so a "Generic ... Silk"
-- preset name only counts as silk when this is 1.
function M.read_slots(config, opts)
    deps()
    opts = opts or {}
    local extruder = slot_list(config, "extruder_colour")
    local filament = slot_list(config, "filament_colour")
    local types = slot_list(config, "filament_type")
    local names = slot_list(config, "filament_settings_id")
    local vendors = slot_list(config, "filament_vendor")
    local mvs = slot_list(config, "filament_max_volumetric_speed")
    local count = math.max(#extruder, #filament, #types)
    local slots = {}
    for i = 1, count do
        local colour = ""
        -- Same rule as the slicer's swatches: slot colour first, preset colour second.
        if model.parse_hex(extruder[i]) then colour = extruder[i]
        elseif model.parse_hex(filament[i]) then colour = filament[i] end
        local ftype = type(types[i]) == "string" and types[i]:upper() or "PLA"
        local tinfo = db.type_info(ftype) or {family = "pla", mmu = true}
        local name = type(names[i]) == "string" and names[i] or ""
        local traits = db.traits(name)
        if traits.silk and (opts.generic_silk or 0) == 0 and name:lower():match("^generic.*silk") then
            traits.silk = nil
        end
        local itr, sec = index_traits(colour)
        local src = {}
        for k in pairs(itr) do traits[k] = true; src[#src + 1] = k end
        local colours = {colour}
        if traits.multicolour then for _, c in ipairs(sec) do colours[#colours + 1] = c end end
        slots[i] = {
            colour = colour,
            colours = colours,
            type = ftype,
            family = tinfo.family,
            mmu_ok = tinfo.mmu,
            type_info = tinfo,
            name = name,
            vendor = type(vendors[i]) == "string" and vendors[i] or "",
            mvs = tonumber(mvs[i]),
            traits = traits,
        }
    end
    return slots
end

local function trait_list(t)
    local out = {}
    for _, k in ipairs({"silk", "translucent", "particles", "neon", "multicolour"}) do
        if t[k] then out[#out + 1] = k end
    end
    return #out > 0 and (" [" .. table.concat(out, ",") .. "]") or ""
end

-- opts: skip (slot digits to ignore, e.g. 34), generic_silk, floor, ceiling, strength, tips (0/1: temperatures),
--       temp_offset
-- what: {purge = true, tips = true, safeguards = true}
function M.build(config, opts, what)
    deps()
    local slots = M.read_slots(config, opts)
    local active = model.active_from_skip(opts.skip, #slots)
    local out, report, warnings = {}, {}, {}
    local minimal, report_t = {}, {}

    local function is_active(i)
        return (not active or active[i]) and slots[i] and slots[i].colour ~= ""
    end

    -- 1. Purge per slot -------------------------------------------------------
    if what.purge then
        local base = try(function() return config:value("multimaterial_purging") end)
        if type(base) ~= "number" or base <= 0 then base = 80 end
        local colours, infos = {}, {}
        for i, s in ipairs(slots) do colours[i] = s.colours; infos[i] = s end
        local mult, vol, from = model.multipliers(colours, active, base, {
            floor = clampi(opts.floor, 5, 400, 80),
            ceiling = clampi(opts.ceiling, 50, 800, 450),
            strength = clampi(opts.strength, 10, 300, 100),
        }, infos)
        local current = try(function() return config:value("filament_purge_multiplier") end)
        local sample = type(current) == "table" and current[1] or current
        local pm = {}
        for i = 1, #slots do
            if mult[i] then
                pm[i] = like(sample, mult[i])
                report[#report + 1] = string.format("slot %d %s %s%s -> purge %.0f mm3 (%d%% of %g, worst from slot %s)",
                    i, slots[i].colour, slots[i].type, trait_list(slots[i].traits), vol[i], mult[i], base,
                    tostring(from[i] or "-"))
            end
        end
        if next(pm) then out.filament_purge_multiplier = pm end
        -- Projects often carry a custom purge matrix ("Purging volumes" dialog); the
        -- slicer then ignores the multipliers, and print modes cannot change the
        -- matrix (the slicer drops printer-scope keys from print goals). The slicer
        -- always purges at least the loaded filament's minimal purge, so raising it
        -- to the worst case makes the purge right with or without a custom matrix.
        --
        -- Infill purge: a print goal cannot switch wipe_into_infill on (the
        -- slicer drops it), but when the object has it on
        -- and the custom matrix is off, the multipliers already give the full
        -- volume, so only the dirtiest half has to stay on the tower and the
        -- rest goes into the object's hidden infill. Otherwise the floor stays
        -- at the full volume: it is a real tower floor, and halving it with
        -- nowhere else to go cuts real purge.
        local function cfg(key)
            local ok, v = pcall(function() return config:value(key) end)
            if ok then return v end
            return nil
        end
        local infill_on = cfg("wipe_into_infill") == true and cfg("wiping_volumes_use_custom_matrix") == false
        for i = 1, #slots do
            if vol[i] then
                local share = vol[i]
                if infill_on and not slots[i].traits.translucent then
                    share = math.max(M.TOWER_MIN[slots[i].family] or 15, vol[i] * M.TOWER_SHARE)
                end
                minimal[i] = math.floor(share + 0.5)
            end
        end
    end

    -- 2. Temperatures per slot -------------------------------------------------
    -- Tip forming (ramming, cooling moves, stamping, unload speeds) is left to
    -- PrusaSlicer 3.0's own Core One MMU3 profile. It already rams 20 C cooler
    -- (filament_ramming_temperature_delta -20) with 2 cooling moves. Hotter tips
    -- (e.g. -5 C with 5 moves, common 2.9-era advice) string and can jam the
    -- MMU selector, so tips only change through the opt-in tip test below.
    if what.tips and (opts.tips or 1) ~= 0 then
        local per = {}
        local function set(key, i, v)
            per[key] = per[key] or {}
            per[key][i] = v
        end
        local offset = clampi(opts.temp_offset, -30, 15, 0)
        -- Tip test ladder for PLA (for stringy tips): one
        -- lever per step, smallest change first. 0 leaves Prusa's profile alone.
        local tip = M.TIP_TESTS[clampi(opts.tip_step, 0, #M.TIP_TESTS, 0)]
        local cur_t = slot_list(config, "temperature")
        local cur_t1 = slot_list(config, "first_layer_temperature")
        for i, s in ipairs(slots) do
            if is_active(i) and s.mmu_ok then
                if tip and s.family == "pla" then
                    for key, v in pairs(tip) do set(key, i, v) end
                end
                -- Researched brand temperature (see research/filament_profiles.json).
                local pick = temps.pick(s)
                local cur = tonumber(cur_t[i]); local cur1 = tonumber(cur_t1[i])
                if pick then
                    local t, t1 = pick.nozzle + offset, pick.first_layer + offset
                    if t ~= cur then set("temperature", i, t) end
                    if t1 ~= cur1 then set("first_layer_temperature", i, t1) end
                    if pick.mvs and pick.mvs ~= s.mvs then set("filament_max_volumetric_speed", i, pick.mvs) end
                    report_t[#report_t + 1] = string.format("slot %d %d/%d C (was %s/%s): %s",
                        i, t, t1, tostring(cur), tostring(cur1), pick.why)
                elseif offset ~= 0 and cur then
                    set("temperature", i, cur + offset)
                end
            end
        end
        for key, v in pairs(per) do out[key] = v end
    end
    if next(minimal) then
        local mp = out.filament_minimal_purge_on_wipe_tower or {}
        for i, v in pairs(minimal) do
            if not mp[i] or v > mp[i] then mp[i] = v end
        end
        out.filament_minimal_purge_on_wipe_tower = mp
    end

    -- 3. Safeguards and warnings ----------------------------------------------
    if what.safeguards then
        local families = {}
        for i, s in ipairs(slots) do
            if is_active(i) then
                families[s.family] = true
                if not s.mmu_ok then
                    warnings[#warnings + 1] = string.format(
                        "slot %d is %s: Prusa ships no MMU profile for it on the Core One; expect load/unload failures", i, s.type)
                end
            end
        end
        if families.pla and families.petg then
            warnings[#warnings + 1] = "PLA and PETG-type filaments in one print: they bond poorly to each other (fine for supports, weak for structure)"
        end
        -- Keep any leftover contamination on inner walls, not the outer skin.
        -- (Print keys are per slot in 3.0: the slicer stores them as slot overrides.)
        local epf = {}
        for i = 1, #slots do epf[i] = false end
        out.external_perimeters_first = epf
        -- Full-height wipe tower on every layer: with "no sparse layers" the
        -- nozzle drops down to a short tower between colour changes and can hit
        -- the print. A full tower costs material but avoids collisions and layer
        -- shifts. Global print key, so a plain value (a per-slot table is dropped).
        out.wipe_tower_no_sparse_layers = false
        -- Walls are left to the print profile.
    end

    for _, line in ipairs(report_t) do report[#report + 1] = line end
    return out, report, warnings
end

function M.log(title, report, warnings)
    print(title .. ": " .. (#report > 0 and table.concat(report, "; ") or "no slot colours found"))
    for _, w in ipairs(warnings) do print(title .. " WARNING: " .. w) end
end

return M
