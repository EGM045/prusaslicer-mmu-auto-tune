-- Purge measured on your printer with the purge test (tools/purge_test.py, then
-- tools/calibrate.py). Empty in the released plugin: a local build with
-- tools/build.py --measured fills DATA, and tools/matrix.py --measured sets it.
--
-- Each entry is one colour change measured on one printer:
--   printer, purging: printer_model and multimaterial_purging when measured (purging is only a
--     record: a reading is the filament really purged, so it is never scaled by the profile)
--   nozzle: "standard" or "hf", from the printer profile (missing: hf when purging is 200 or more, else standard).
--     A standard nozzle's reading never lowers a High Flow nozzle's purge
--   diameter: nozzle diameter (mm); a missing one matches any
--   from, to: {colour = "#RRGGBB", type = "PLA", vendor = "..."}
--   clean: purge (mm3) at the first layer of the band that looked clean, or nil
--   above: purge (mm3) at the band's top when it never looked clean, or nil
--   margin: added on top (mm3), one layer of the test by default
--   model: the colour model's purge for this change at 100 % strength when measured
local M = {}

M.DATA = {} -- MEASURED DATA (tools/build.py --measured replaces this line)

-- Built-in readings (src/baseline.lua), used only when DATA has none for the printer: for
-- changes between close colours of the same material (M.close_filament) and to lower the
-- others by colour group, both with margin. Never as exact readings of a change.
M.BASELINE = require("baseline")

function M.set(data)
    M.DATA = data or {}
end

local function hex(s)
    if type(s) ~= "string" then return nil end
    local h = s:match("^%s*#?(%x%x%x%x%x%x)%s*$")
    return h and h:upper() or nil
end

local function text(s)
    return type(s) == "string" and s:match("^%s*(.-)%s*$"):lower() or ""
end

-- A slot (from tune.read_slots) is the measured filament when colour and type
-- match, and the vendor too when both name one.
function M.same_filament(f, slot)
    if type(f) ~= "table" or type(slot) ~= "table" then return false end
    local fh, sh = hex(f.colour), hex(slot.colour)
    if not fh or fh ~= sh then return false end
    if text(f.type) ~= text(slot.type) then return false end
    local fv, sv = text(f.vendor), text(slot.vendor)
    return fv == "" or sv == "" or fv == sv
end

-- The measured filament or one close to it: same material, any vendor, and a colour within
-- close (tune.lua: CIEDE2000 up to M.CLOSE_DE). Another brand's black is still black, but it
-- is another filament, so its reading gets M.NEAR_MARGIN on top and the floor below.
function M.close_filament(f, slot, close)
    if not close or type(f) ~= "table" or type(slot) ~= "table" then return false end
    local ft, st = text(f.type), text(slot.type)
    if ft == "" or ft ~= st then return false end
    local fh, sh = hex(f.colour), hex(slot.colour)
    return fh ~= nil and sh ~= nil and (fh == sh or close(fh, sh))
end

local function kind_of(e)
    if type(e.nozzle) == "string" and e.nozzle ~= "" then return e.nozzle:lower() end
    if tonumber(e.purging) and tonumber(e.purging) >= 200 then return "hf" end
    return "standard"
end

-- Printer model without its MMU suffix: PrusaSlicer 3 names the same Core One "COREONE" in
-- one MMU3 profile and "COREONEMMU3" in another, and readings are only ever taken with the MMU.
function M.printer_family(model)
    if type(model) ~= "string" then return "" end
    return (model:upper():gsub("%s", ""):gsub("MMU%d*$", ""))
end

-- Entries measured on this printer, with any nozzle (an unknown printer matches). Readings are
-- used as printed: the profile's purge setting (multimaterial_purging) is not a measure of what
-- a colour needs. Prusa's profiles have it at 80 on standard nozzles and 240 on High Flow ones,
-- and scaling by it tripled every reading there. Each entry comes back as a copy with
-- same_nozzle = true when it was measured on this nozzle kind and diameter, and
-- raise_only = true when it is a standard nozzle's reading and this is a High Flow nozzle:
-- no High Flow print has shown that the lower purge is clean, so it can only raise the purge.
local function printer_entries(list, printer, nozzle, diameter, class_only)
    local out = {}
    for _, e in ipairs(list) do
        local p_ok = not e.printer or e.printer == "" or not printer or printer == ""
            or M.printer_family(e.printer) == M.printer_family(printer)
        if p_ok and (e.clean or e.above) then
            local c = {}
            for k, v in pairs(e) do c[k] = v end
            c.margin = e.margin or 0
            local d_ok = not tonumber(e.diameter) or not diameter or math.abs(tonumber(e.diameter) - diameter) < 0.01
            c.same_nozzle = d_ok and (not nozzle or kind_of(e) == nozzle)
            c.raise_only = (nozzle == "hf" and kind_of(e) ~= "hf") or nil
            c.class_only = class_only or nil
            out[#out + 1] = c
        end
    end
    return out
end

-- Your readings for this printer; when there are none, the built-in ones (class_only).
function M.for_printer(printer, nozzle, diameter)
    local own = printer_entries(M.DATA, printer, nozzle, diameter, false)
    if #own > 0 then return own, false end
    return printer_entries(M.BASELINE or {}, printer, nozzle, diameter, true), true
end

local function need_of(e)
    return (e.clean or e.above) + (e.margin or 0)
end

-- How much the model fell short on the worst change measured clean (never below 1):
-- every change that has no measurement of its own is raised by this factor. A band
-- that never looked clean only says "more than its top" about its own change (and is
-- more often a misread or a problem print than a real 800 mm3 need), so it raises
-- that change alone.
function M.scale(entries)
    local k = 1
    for _, e in ipairs(entries) do
        local m = tonumber(e.model)
        if e.clean and m and m > 0 then k = math.max(k, need_of(e) / m) end
    end
    return k
end

-- Calibrated purge matrix from the model's matrix (flattened, row = old slot).
--   measured change: clean + margin, raised by the purge strength above 100 % (never lowered by it)
--   measured on a standard nozzle, High Flow nozzle now: the larger of that and the model
--   never clean in the test: the larger of the scaled model and the band top + margin
--   close colours measured (M.close_filament), clean: model x that reading's own clean / model
--     ratio x NEAR_MARGIN, never below the floor (so a silk or translucent slot keeps its extra)
--   no measurement: model x scale factor (only ever raised), or model x its colour class's
--     ratio when the purge ladder showed that whole class clean at less (M.class_ratios)
-- fit (optional): {classify = function(from_hex, to_hex) -> class key or nil, floor = mm3,
--   close = function(hex, hex) -> true when the colours are close}.
-- Returns nil when nothing was measured on this printer.

-- Lowering a colour class: one ladder step of margin on top of the worst reading, and at
-- least this many changes of the class measured clean.
M.CLASS_STEP = 0.2
-- Margin on a reading of a close colour or another brand of the same colour.
M.NEAR_MARGIN = 1.2
M.CLASS_MIN = 2

-- Ratio (<= 1) the unmeasured changes of each colour class may be purged at. A class is
-- lowered only when nothing measured on this printer needed more than the model (k == 1),
-- none of its changes stayed tinted, and at least CLASS_MIN of them printed clean: then to
-- the worst clean / model ratio in the class plus CLASS_STEP, never above 1.
-- Class of a change between two filaments ({colour, type}): the colour class plus the
-- filament types, so a PLA ladder never lowers PETG or ASA changes. nil when unknown.
function M.class_key(classify, from, to)
    if not classify or not from or not to then return nil end
    local key = classify(from.colour, to.colour)
    if not key then return nil end
    local tf = string.upper(tostring(from.type or ""))
    local tt = string.upper(tostring(to.type or ""))
    if tf == "" or tt == "" then return nil end
    return key .. " " .. (tf == tt and tf or (tf .. ">" .. tt))
end

function M.class_ratios(entries, classify, k)
    if not classify or k > 1 then return {} end
    local worst, count, tinted = {}, {}, {}
    for _, e in ipairs(entries) do
        local key = M.class_key(classify, e.from, e.to)
        local m = tonumber(e.model)
        if key then
            if not e.clean then
                tinted[key] = true
            elseif m and m > 0 and not e.raise_only then
                local r = need_of(e) / m
                worst[key] = math.max(worst[key] or 0, r)
                count[key] = (count[key] or 0) + 1
            end
        end
    end
    local out = {}
    for key, r in pairs(worst) do
        if not tinted[key] and count[key] >= M.CLASS_MIN and r + M.CLASS_STEP < 1 then
            out[key] = r + M.CLASS_STEP
        end
    end
    return out
end

function M.calibrate(slots, model_flat, n, strength, printer, nozzle, diameter, fit)
    local entries, builtin = M.for_printer(printer, nozzle, diameter)
    if #entries == 0 then return nil end
    local k = M.scale(entries)
    local sf = math.max(1, (strength or 100) / 100)
    local classify = fit and fit.classify
    local close = fit and fit.close
    local floor = fit and tonumber(fit.floor) or 0
    local ratios = M.class_ratios(entries, classify, k)
    local other, raise_only = 0, 0
    for _, e in ipairs(entries) do
        if not e.same_nozzle then other = other + 1 end
        if e.raise_only then raise_only = raise_only + 1 end
    end
    local flat, info = {}, {k = k, entries = #entries, other_nozzle = other, raise_only = raise_only, measured = {}, above = {}, classes = ratios,
        lowered = {}, near = {}, builtin = builtin}
    for from = 1, n do
        for to = 1, n do
            local i = (from - 1) * n + to
            local v = tonumber(model_flat[i]) or 0
            if from ~= to then
                -- This nozzle's own reading of the change when there is one, else the one that
                -- needs the most purge (a reading never clean outranks one that was).
                local hit
                local near -- the close reading that needs the largest share of the model
                if slots[from] and slots[to] then
                    for _, e in ipairs(entries) do
                        local m = tonumber(e.model)
                        if m and m > 0 and M.close_filament(e.from, slots[from], close)
                            and M.close_filament(e.to, slots[to], close) then
                            local r = need_of(e) / m * M.NEAR_MARGIN
                            near = near or {r = 0}
                            near.r = math.max(near.r, r)
                            if not e.clean then near.tinted = true end
                            if e.raise_only then near.raise_only = true end
                        end
                        if not e.class_only and M.same_filament(e.from, slots[from]) and M.same_filament(e.to, slots[to]) then
                            if not hit or (e.same_nozzle and not hit.same_nozzle)
                                or (e.same_nozzle == hit.same_nozzle
                                    and ((not e.clean and hit.clean) or ((not e.clean) == (not hit.clean) and need_of(e) > need_of(hit)))) then
                                hit = e
                            end
                        end
                    end
                end
                if hit and hit.clean and hit.raise_only then
                    v = math.max(v * k, need_of(hit) * sf)
                    info.measured[#info.measured + 1] = {from, to}
                elseif hit and hit.clean then
                    v = need_of(hit) * sf
                    info.measured[#info.measured + 1] = {from, to}
                elseif hit then
                    v = math.max(v * k, need_of(hit) * sf)
                    info.above[#info.above + 1] = {from, to}
                elseif near and not near.tinted and not near.raise_only and k == 1 and near.r < 1 and v > floor then
                    v = math.max(v * near.r, floor)
                    info.near[#info.near + 1] = {from, to}
                elseif near and near.tinted then
                    v = v * math.max(k, near.r)
                else
                    local key = classify and M.class_key(classify, slots[from], slots[to])
                    local r = key and ratios[key]
                    if r and v > floor then
                        v = math.max(v * r, floor)
                        info.lowered[#info.lowered + 1] = {from, to}
                    else
                        v = v * k
                    end
                end
                v = math.ceil(v - 1e-6)
            end
            flat[i] = v
        end
    end
    return flat, info
end

return M
