-- Builds the per-slot override table for the MMU Auto-Tune print goal: colour and
-- material aware purge, per-brand temperatures and print safeguards.

-- Modules load lazily: the slicer scans every .lua file for an `info` table in a
-- bare engine with no module loader, so loading modules at the top would abort that scan.
local model, db, cindex, temps, measured
local function deps()
    if not model then
        measured = require("measured")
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
-- Tower setting 1 (opt-in): measured on PrusaSlicer 3.0 beta1 with per-pair
-- purges, -1.9 g on a 6-change Benchy, -2.2 g on a 400-change Benchy, -3.8 g on
-- a 698-change bin (research/v2_design.md section 3).
M.COMPACT_TOWER = {width = 50, spacing = 100, bridging = 15}
-- What the print goal always runs with (its only setting is no_sparse_layers). Purge at the colour model (or the
-- purge ladder readings), every loaded slot counted, community tips (each material's own
-- tips where there is no community setting), the compact tower.
M.AUTO = {strength = 100, skip = 0, tip_step = 0, tower = 1}
-- AUTO plus the goal's switch; only 1 turns it on.
function M.auto(opts)
    local o = {no_sparse_layers = type(opts) == "table" and opts.no_sparse_layers == 1}
    for k, v in pairs(M.AUTO) do o[k] = v end
    return o
end
-- Tower 0 (auto, the default): sparse bridges sized to the nozzle as Prusa's own
-- profiles size them, 25 x the nozzle diameter (Core One and MK4: 10 mm at 0.4;
-- 0.25 nozzle profiles: 6 mm). A wider nozzle lays wider, thicker lines that span
-- further, so a 0.6 gets 15 mm and a 0.8 gets 20 mm; a 0.4 keeps 10 mm. Bridges are
-- only lengthened toward that value, never shortened.
M.BRIDGE_PER_NOZZLE = 25
-- Tip settings (goal setting "Tips", per material; see README and
-- research/material_tips.md). Prusa's PrusaSlicer 3.0 Core One MMU3 profiles:
-- every PLA (silk, matte, PLA+, high speed, carbon) 2 cooling moves at
-- 10 -> 3.5 mm/s, stamping 45; PETG, PCTG, CPE, PET, ASA, ABS, PC 3 cooling moves
-- at 5 -> 2.5 mm/s, stamping 45. All: ramming 20 C cooler after a 1.5 s pause.
-- Ramming and its -20 C stay Prusa's in every setting. PrusaSlicer stamps before
-- every cooling move after the first, pushing the tip back by the stamping
-- distance + half the 20 mm cooling tube: 45 brings it back to where the ramming
-- left it, 49 brings it 4 mm further.
--   0 community (baseline): PLA 5 cooling moves (a Core One user: the enclosure
--     slows cooling, jams on 2) and stamping 49 (an MK4S user, "close to perfect"
--     on 3 PLA brands). Other materials keep their profile's tips: PETG owners
--     disagree (0-5 moves) and the one Core One ABS report fixed fat tips with
--     FEWER moves, so nothing supports the PLA values there.
--   1 Prusa: each filament profile's own tips, nothing changed.
--   2 cool-down: as 0 plus a 5 s pause before ramming (was 1.5 s) on every
--     material, so the -20 C actually reaches the tip: for stringy or hairy tips.
--   3 shallow stamp: as 0 with Prusa's stamping 45 on PLA, for fat or blobby
--     tips. Other materials already stamp 45.
-- pla = values for filament type PLA, other = values for every other MMU material.
M.TIPS = {
    [0] = {name = "community", pla = {filament_cooling_moves = 5, filament_stamping_distance = 49}, other = {},
           text = "PLA 5 cooling moves, stamping 49 mm; other materials their own tips"},
    [1] = {name = "Prusa", pla = {}, other = {}, text = "each filament profile's own tips"},
    [2] = {name = "community + cool-down",
           pla = {filament_cooling_moves = 5, filament_stamping_distance = 49, filament_ramming_initial_delay = 5},
           other = {filament_ramming_initial_delay = 5},
           text = "PLA 5 cooling moves, stamping 49 mm; every material a 5 s pause before ramming"},
    [3] = {name = "community, shallow stamp", pla = {filament_cooling_moves = 5, filament_stamping_distance = 45}, other = {},
           text = "PLA 5 cooling moves, stamping 45 mm; other materials their own tips"},
}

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
    local soluble = slot_list(config, "filament_soluble")
    local pmult = slot_list(config, "filament_purge_multiplier")
    local base = tonumber(try(function() return config:value("multimaterial_purging") end)) or 80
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
            -- Water-soluble support (PVA, BVOH): see purge_model.SOLUBLE_FLOOR.
            soluble = ftype == "PVA" or ftype == "BVOH" or soluble[i] == true or soluble[i] == 1 or soluble[i] == "1",
            -- The profile's own purge when loading this slot (mm3), before the goal.
            profile_purge = (tonumber((tostring(pmult[i] or ""):gsub("%%", ""))) or 100) / 100 * base,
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

-- The nozzle, as the printer profile in PrusaSlicer says: "hf" for a High Flow
-- profile (Prusa's CHT nozzle is its high-flow nozzle), else "standard". The colour
-- model is the same for both. Prusa's MMU3 presets purge three times as much on High Flow
-- (base 240 instead of 80), so a standard nozzle's readings never lower a High Flow purge
-- (src/measured.lua).
M.NOZZLE_LABEL = {standard = "standard nozzle", hf = "High Flow nozzle"}

-- Prusa's default extruder colours for MMU3 printer profiles (PrusaResearch 2.5.18.ini,
-- extruder_colour of 9 printer profiles; 12 more use the first two). Slots still showing
-- them were most likely never set to the loaded filament.
M.PLACEHOLDER_COLOURS = {"#FF8000", "#DB5182", "#3EC0FF", "#FF4F4F", "#FBEB7D"}

-- Returns kind, why.
function M.nozzle_kind(config)
    local hf = slot_list(config, "nozzle_high_flow")[1]
    if hf == true or hf == 1 or hf == "1" then return "hf", "printer profile: high flow nozzle" end
    local purging = tonumber(try(function() return config:value("multimaterial_purging") end))
    if purging and purging >= 200 then return "hf", "printer profile: purging base " .. purging end
    return "standard", "printer profile"
end

local function purge_opts(opts, config)
    return {
        floor = clampi(opts.floor, 5, 400, model.FLOOR),
        ceiling = clampi(opts.ceiling, 50, 800, 450),
        strength = clampi(opts.strength, 10, 300, 100),
        nozzle_kind = (M.nozzle_kind(config)),
    }
end

local function slot_inputs(slots)
    local colours, infos = {}, {}
    for i, s in ipairs(slots) do colours[i] = s.colours; infos[i] = s end
    return colours, infos
end

-- Colour class of a change, for lowering unmeasured changes after a purge ladder
-- (src/measured.lua class_ratios): into a light colour (L* above 70) or not, from a dark
-- colour (L* below 30: black, dark grey, navy, purple), a strong one (L* below 50 or
-- saturated, C* above 50) or a weak one. Dark sources have their own class because they
-- bleed into light colours far longer than bright ones: on the first 0.4 ladder black ->
-- white and black -> yellow tinted at 30 % while blue, red and yellow -> white were sharp.
-- Dark colours that are not black or grey (navy; chroma above DARK_C) into a light colour are
-- "deep": the dark readings are all from black, and published purge data for another printer
-- has navy -> yellow needing about half as much again as black -> yellow, so black's readings
-- never lower them.
-- nil when a colour is unknown.
M.DARK_L = 30
M.DARK_C = 20
function M.colour_class(from, to)
    deps()
    local Lf, Cf = model.lab(from)
    local Lt = model.lab(to)
    if not Lf or not Lt then return nil end
    local src = Lf < M.DARK_L and "dark" or ((Lf < 50 or Cf > 50) and "strong" or "weak")
    if src == "dark" and Lt > 70 and Cf > M.DARK_C then src = "deep" end
    return src .. " into " .. (Lt > 70 and "light" or "dark")
end

-- Two colours this close (CIEDE2000) share purge readings of the same material: about the
-- difference between two brands' blacks or whites.
M.CLOSE_DE = 5
function M.close_colours(a, b)
    deps()
    local L1, _, a1, b1 = model.lab(a)
    local L2, _, a2, b2 = model.lab(b)
    if not L1 or not L2 then return false end
    return model.de2000(L1, a1, b1, L2, a2, b2) <= M.CLOSE_DE
end

-- The colour model's purge for every pair, calibrated by purge test measurements
-- when there are any for this printer, from any nozzle, else lowered by colour group from
-- the built-in readings (src/measured.lua, src/baseline.lua).
-- Returns flat, n, info (info is nil when only the model was used).
local function purge_matrix(config, slots, active, popts)
    local colours, infos = slot_inputs(slots)
    local flat, n = model.matrix(colours, active, popts, infos)
    local printer = try(function() return config:value("printer_model") end)
    local cal, info = measured.calibrate(slots, flat, n, popts.strength,
        type(printer) == "string" and printer or nil, popts.nozzle_kind,
        tonumber(slot_list(config, "nozzle_diameter")[1]),
        {classify = M.colour_class, close = M.close_colours, floor = math.max(popts.floor or model.FLOOR, model.FLOOR)})
    local out = cal or flat
    -- Calibration never takes a soluble change below its floor.
    for f = 1, n do
        for t = 1, n do
            local k = (f - 1) * n + t
            if f ~= t and out[k] then
                local fl = math.ceil(model.soluble_floor(slots[f], slots[t]))
                if out[k] < fl then out[k] = fl end
            end
        end
    end
    if cal then return out, n, info end
    return out, n, nil
end

-- Purge for every pair of slots (mm3), row = old slot, column = new slot,
-- flattened row by row: the values for PrusaSlicer's "Purging volumes" matrix.
-- Print goals cannot set the matrix, so tools/matrix.py writes it into the project.
-- Third value: what the calibration did (nil when nothing was measured).
function M.matrix(config, opts)
    deps()
    opts = opts or {}
    local slots = M.read_slots(config, opts)
    return purge_matrix(config, slots, nil, purge_opts(opts, config))
end

local function calibration_line(info)
    if info.builtin then
        local cls = {}
        for key, r in pairs(info.classes or {}) do cls[#cls + 1] = string.format("%s x %.2f", key, r) end
        table.sort(cls)
        local parts = {}
        if #info.near > 0 then
            parts[1] = string.format("%d change%s from the reading of close colours + 20 %%", #info.near, #info.near == 1 and "" or "s")
        end
        if #info.lowered > 0 then
            parts[#parts + 1] = string.format("%d change%s lowered by colour group (%s)",
                #info.lowered, #info.lowered == 1 and "" or "s", table.concat(cls, ", "))
        end
        if #parts == 0 and (info.raise_only or 0) > 0 then
            return "purge: colour model (the built-in purge ladder was printed on a standard nozzle, so it doesn't lower the purge of a High Flow one)"
        end
        if #parts == 0 then
            return "purge: colour model (the built-in purge ladder has no colour group for these changes)"
        end
        return "purge, from the built-in purge ladder (Core One, PLA): " .. table.concat(parts, ", ")
    end
    local s = string.format("purge calibrated by %d purge test measurement%s: %d change%s measured, %d never clean in the test, the rest x %.2f",
        info.entries, info.entries == 1 and "" or "s", #info.measured, #info.measured == 1 and "" or "s",
        #info.above, info.k)
    if (info.other_nozzle or 0) > 0 then
        s = s .. string.format(" (%d of them from another nozzle%s)", info.other_nozzle,
            (info.raise_only or 0) > 0 and "; a standard nozzle's reading never lowers a High Flow purge" or "")
    end
    if #info.near > 0 then
        s = s .. string.format("; %d change%s from the reading of close colours or another brand, + 20 %%",
            #info.near, #info.near == 1 and "" or "s")
    end
    local cls = {}
    for key, r in pairs(info.classes or {}) do cls[#cls + 1] = string.format("%s x %.2f", key, r) end
    table.sort(cls)
    if #info.lowered > 0 and #cls > 0 then
        s = s .. string.format("; %d unmeasured change%s lowered with %s, measured clean (%s)", #info.lowered,
            #info.lowered == 1 and "" or "s", (#cls == 1 and "its class" or "their classes"), table.concat(cls, ", "))
    end
    return s
end
M.calibration_line = calibration_line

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
        local colours, infos = slot_inputs(slots)
        local popts = purge_opts(opts, config)
        local kind, why = M.nozzle_kind(config)
        local dia = tonumber(slot_list(config, "nozzle_diameter")[1])
        report[#report + 1] = string.format("nozzle: %s%s (%s)", dia and string.format("%g mm ", dia) or "",
            M.NOZZLE_LABEL[kind], why)
        local mult, vol, from = model.multipliers(colours, active, base, popts, infos)
        -- Measured on this printer: each slot gets the worst calibrated change into it.
        local cal_flat, cal_n, cal = purge_matrix(config, slots, active, popts)
        if not cal and #measured.DATA > 0 then
            report[#report + 1] = string.format("purge test readings are for another printer "
                .. "(%d kept); this printer uses the colour model", #measured.DATA)
        end
        if cal then
            mult, vol, from = {}, {}, {}
            for to = 1, cal_n do
                if is_active(to) then
                    local worst, wf
                    for f = 1, cal_n do
                        if f ~= to and is_active(f) then
                            local v = cal_flat[(f - 1) * cal_n + to]
                            if not worst or v > worst then worst, wf = v, f end
                        end
                    end
                    worst = worst or popts.floor
                    vol[to], from[to] = worst, wf
                    mult[to] = math.ceil(worst / base * 100 - 1e-6)
                end
            end
            report[#report + 1] = calibration_line(cal)
        end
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
        for i = 1, #slots do
            if mult[i] and slots[i].soluble then
                report[#report + 1] = string.format("slot %d %s: soluble, every change into or out of it purges at least %d mm3 (Prusa)",
                    i, slots[i].type, math.ceil(model.soluble_floor(nil, slots[i])))
            end
        end
        if next(pm) then out.filament_purge_multiplier = pm end
        -- Projects often carry a custom purge matrix ("Purging volumes" dialog); the
        -- slicer then ignores the multipliers, and print modes cannot change the
        -- matrix (the slicer drops printer-scope keys from print goals). The slicer
        -- always purges at least the loaded filament's minimal purge, so raising it
        -- to the worst case makes the purge right with or without a custom matrix.
        --
        -- Infill purge ("Wipe into infill" / "Wipe into objects", a Print setting
        -- since PrusaSlicer 3.0 beta1; a print goal cannot set either). The slicer
        -- moves only the part of a purge above the minimal purge into infill, and
        -- on beta1 slices that infill does not always print before the next wall
        -- (11 of 698 changes short on a 5-colour test with a full matrix, counting
        -- the tower lines printed before the part; tools/purge_check.py). So with infill purge on, every slot keeps the
        -- full worst-case purge as its tower minimum: nothing is moved, nothing is
        -- cut, and the report tells the user to switch it off for a smaller tower.
        local function cfg(key)
            local ok, v = pcall(function() return config:value(key) end)
            if ok then return v end
            return nil
        end
        local infill_on = cfg("wipe_into_infill") == true or cfg("wipe_into_objects") == true
        if infill_on then
            warnings[#warnings + 1] = "Wipe into infill/objects is on: the slicer would print part of each purge "
                .. "after a wall, so MMU Auto-Tune keeps the whole purge on the tower. Switch it off "
                .. "(Print Settings > Multi-material > Wipe options) for the smallest tower."
        end
        -- A custom matrix that already gives every change into a slot at least the
        -- purge it needs (as tools/matrix.py writes it) is left to do the work: the
        -- slot keeps its profile's minimal purge, so light-to-dark changes are not
        -- raised to the worst change into that slot. Where the matrix is short (a
        -- leftover matrix, or colours changed since it was written), the slot's
        -- minimal purge is raised to the worst case as before.
        local covered = {}
        local project = cfg("wiping_volumes_matrix")
        if not infill_on and cfg("wiping_volumes_use_custom_matrix") == true and type(project) == "table" then
            local need, n = purge_matrix(config, slots, active, popts)
            if #project == n * n then
                for to = 1, n do
                    local ok = true
                    for from_ = 1, n do
                        if from_ ~= to and is_active(from_) then
                            local have = tonumber(project[(from_ - 1) * n + to]) or 0
                            if have + 0.5 < need[(from_ - 1) * n + to] then ok = false end
                        end
                    end
                    covered[to] = ok
                end
            end
        end
        for i = 1, #slots do
            if covered[i] and vol[i] then
                report[#report + 1] = string.format("slot %d: purge matrix covers every change into it", i)
            elseif vol[i] then
                minimal[i] = math.floor(vol[i] + 0.5)
            end
        end
    end

    -- 2. Tips and temperatures per slot ----------------------------------------
    -- Ramming and its -20 C (filament_ramming_temperature_delta) stay Prusa's:
    -- hotter tips (e.g. -5 C, common 2.9-era advice) string and can jam the MMU
    -- selector. Cooling moves, stamping and the pause before ramming come from the
    -- Tips setting (M.TIPS), per material, on every MMU slot the print uses.
    if what.tips and (opts.tips or 1) ~= 0 then
        local per = {}
        local function set(key, i, v)
            per[key] = per[key] or {}
            per[key][i] = v
        end
        local offset = clampi(opts.temp_offset, -30, 15, 0)
        local tip_n = math.floor(clampi(opts.tip_step, 0, 3, 0))
        local tip = M.TIPS[tip_n]
        local tip_slots = {}
        local cur_t = slot_list(config, "temperature")
        local cur_t1 = slot_list(config, "first_layer_temperature")
        for i, s in ipairs(slots) do
            if is_active(i) and s.mmu_ok then
                local values = s.type == "PLA" and tip.pla or tip.other
                if next(values) then
                    for key, v in pairs(values) do set(key, i, v) end
                    tip_slots[#tip_slots + 1] = tostring(i)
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
        if #tip_slots > 0 then
            report_t[#report_t + 1] = string.format("tips %d (%s) on slot%s %s: %s", tip_n, tip.name,
                #tip_slots == 1 and "" or "s", table.concat(tip_slots, ", "), tip.text)
        else
            report_t[#report_t + 1] = string.format("tips %d (%s): %s", tip_n, tip.name,
                tip_n == 1 and tip.text or "no slot it changes, profile tips kept")
        end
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
        -- Slot colours left at the printer profile's defaults: the purge is worked out
        -- from the slot colours, so it would be for colours that may not be loaded.
        local placeholder = {}
        for i, s in ipairs(slots) do
            local d = M.PLACEHOLDER_COLOURS[i]
            if is_active(i) and d and s.colour:upper() == d then placeholder[#placeholder + 1] = i end
        end
        if #placeholder >= 2 then
            local cols = {}
            for _, i in ipairs(placeholder) do cols[#cols + 1] = M.PLACEHOLDER_COLOURS[i] end
            warnings[#warnings + 1] = string.format("slots %s still have PrusaSlicer's default colours (%s): the purge "
                .. "is worked out from the slot colours, so set each slot's colour to the filament actually loaded",
                table.concat(placeholder, ", "), table.concat(cols, ", "))
        end
        if families.pla and families.petg then
            warnings[#warnings + 1] = "PLA and PETG-type filaments loaded: if the print uses both, they bond poorly to each other "
                .. "(fine for supports, weak for structure). A loaded slot the print does not use: list it in Unused slots"
        end
        -- Tip forming. The printer forms no tip of its own on a tool change: it
        -- expects the slicer's ramming and cooling moves to have shaped it
        -- (Prusa-Firmware-Buddy MMU2/mmu2_mk4.cpp, ToolChangeCommonOnce), and
        -- those only run on the wipe tower. Without the tower every change is a
        -- bare T and the tip forms at full temperature: strings, blobs, jams.
        -- Sequential printing with the tower on is rejected by the slicer, which
        -- is the safe outcome.
        out.wipe_tower = true
        for _, w in ipairs(M.tip_warnings(config, is_active, #slots, out)) do
            warnings[#warnings + 1] = w
        end
        -- Keep any leftover contamination on inner walls, not the outer skin.
        -- (Print keys are per slot in 3.0: the slicer stores them as slot overrides.)
        local epf = {}
        for i = 1, #slots do epf[i] = false end
        out.external_perimeters_first = epf
        -- Sparse tower layers follow the goal's switch (left to the profile when a caller
        -- gives none). Off gives the full-height tower. On, the tower is only as tall as its
        -- colour changes and the nozzle drops down beside the print for each one, so the
        -- report warns.
        local no_sparse = opts.no_sparse_layers
        if no_sparse ~= nil then
            out.wipe_tower_no_sparse_layers = no_sparse
        else
            no_sparse = try(function() return config:value("wipe_tower_no_sparse_layers") end) == true
        end
        if no_sparse then
            local radius = tonumber(try(function() return config:value("extruder_clearance_radius") end))
            warnings[#warnings + 1] = "No sparse layers (EXPERIMENTAL) is on: for every colour change the nozzle drops down to a "
                .. "short tower beside the print, and the toolhead can hit the print. Keep the tower "
                .. (radius and radius > 0 and string.format("at least %g mm (the profile's extruder clearance radius)", radius) or "well")
                .. " away from every object"
        end
        -- Tower 0 (auto): the profile's tower with sparse bridges sized to the nozzle
        -- (M.BRIDGE_PER_NOZZLE). Tower 1 (opt-in): a smaller tower body as well.
        -- Each setting only moves toward the compact value, never away from it:
        -- width 50 mm, purge lines at 100 % spacing, 15 mm sparse bridges (or the
        -- nozzle's, if longer). The purge itself is unchanged; the risk is a less
        -- stable tower (see README).
        local tower_mode = math.floor(clampi(opts.tower, 0, 1, 1))
        local dia = tonumber(slot_list(config, "nozzle_diameter")[1])
        local nozzle_bridge = dia and math.floor(dia * M.BRIDGE_PER_NOZZLE * 10 + 0.5) / 10 or nil
        local function lengthen_bridges(target, changed)
            local bridging = try(function() return config:value("wipe_tower_bridging") end)
            local br = tonumber(type(bridging) == "table" and bridging[1] or bridging)
            if br and target and br < target then
                local v = {}
                for i = 1, #slots do v[i] = target end
                out.wipe_tower_bridging = v
                changed[#changed + 1] = string.format("sparse bridges %g -> %g mm", br, target)
            end
        end
        if tower_mode == 0 then
            local changed = {}
            lengthen_bridges(nozzle_bridge, changed)
            report[#report + 1] = (dia and string.format("tower 0 (auto, %g mm nozzle): ", dia) or "tower 0 (auto, nozzle size unknown): ")
                .. (#changed > 0 and (changed[1] .. ", 25 x the nozzle as Prusa sizes them (0.25: 6 mm, 0.4: 10 mm)")
                    or "the profile's tower, already sized for this nozzle")
        end
        if tower_mode == 1 then
            local changed = {}
            local width = tonumber(try(function() return config:value("wipe_tower_width") end))
            if width and width > M.COMPACT_TOWER.width then
                out.wipe_tower_width = M.COMPACT_TOWER.width
                changed[#changed + 1] = string.format("width %g -> %g mm", width, M.COMPACT_TOWER.width)
            end
            -- A goal cannot read a percentage (PrusaSlicer 3.0 beta1 gives Lua an
            -- opaque value), but 100 % is the slicer's minimum spacing, so writing it
            -- never spreads the lines out. The slicer takes a plain number here.
            local spacing = try(function() return config:value("wipe_tower_extra_spacing") end)
            local sp = type(spacing) == "table" and spacing[1] or spacing
            local sp_n = tonumber(type(sp) == "string" and sp:match("[%d.]+") or sp)
            if not sp_n or sp_n > M.COMPACT_TOWER.spacing then
                local v = {}
                for i = 1, #slots do v[i] = M.COMPACT_TOWER.spacing end
                out.wipe_tower_extra_spacing = v
                changed[#changed + 1] = string.format("purge line spacing %s-> %g %% (the slicer's minimum)",
                    sp_n and string.format("%g ", sp_n) or "", M.COMPACT_TOWER.spacing)
            end
            lengthen_bridges(math.max(M.COMPACT_TOWER.bridging, nozzle_bridge or 0), changed)
            report[#report + 1] = "tower 1 (compact): " .. (#changed > 0 and table.concat(changed, ", ") or "already compact, nothing changed")
        end
        -- Walls are left to the print profile.
    end

    for _, line in ipairs(report_t) do report[#report + 1] = line end
    return out, report, warnings
end

-- Lowest nozzle temperature the Core One extrudes at (EXTRUDE_MINTEMP,
-- Prusa-Firmware-Buddy include/marlin/Configuration_COREONE.h). M302 Snnn in the start
-- G-code changes it for the print (Prusa's Core One start G-code sets 155).
M.MIN_EXTRUDE_TEMP = 170

function M.extrude_limit(config)
    local limit = M.MIN_EXTRUDE_TEMP
    local start = try(function() return config:value("start_gcode") end)
    if type(start) == "string" then
        for line in (start .. "\n"):gmatch("([^\n]*)\n") do
            local s = line:gsub(";.*", ""):match("^%s*M302%s.-S(%d+)")
            if s then limit = tonumber(s) end
        end
    end
    return limit
end

-- Tip settings that make jams likely, per active slot. `out` holds what this goal
-- sets (tip test values win over the profile).
function M.tip_warnings(config, is_active, count, out)
    local warn = {}
    local limit = M.extrude_limit(config)
    local function per_slot(key, i)
        local mine = out and out[key]
        if type(mine) == "table" and mine[i] ~= nil then return mine[i] end
        return slot_list(config, key)[i]
    end
    for i = 1, count do
        if is_active(i) then
            local moves = tonumber(per_slot("filament_cooling_moves", i))
            if moves and moves < 1 then
                warn[#warn + 1] = string.format("slot %d has no cooling moves: its tip will string and can jam the MMU", i)
            end
            local ram = per_slot("filament_ramming_parameters", i)
            if type(ram) == "string" then
                local speeds = ram:match("^%s*[%d.]+%s+[%d.]+%s+([^|]*)") or ""
                local total = 0
                for v in speeds:gmatch("[%d.]+") do total = total + (tonumber(v) or 0) end
                if total <= 0 then
                    warn[#warn + 1] = string.format("slot %d has no ramming: its tip will not be shaped before unloading", i)
                end
            end
            local delta = tonumber(per_slot("filament_ramming_temperature_delta", i))
            local temp = tonumber(per_slot("temperature", i))
            if delta and temp and temp + delta < limit then
                warn[#warn + 1] = string.format(
                    "slot %d rams at %d C, below the printer's %d C extrusion limit: the ramming would be skipped",
                    i, temp + delta, limit)
            end
        end
    end
    return warn
end

function M.log(title, report, warnings)
    print(title .. ": " .. (#report > 0 and table.concat(report, "; ") or "no slot colours found"))
    for _, w in ipairs(warnings) do print(title .. " WARNING: " .. w) end
end

return M
