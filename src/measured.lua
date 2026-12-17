-- Purge measured on your printer with the purge test (tools/purge_test.py, then
-- tools/calibrate.py). Empty in the released plugin: a local build with
-- tools/build.py --measured fills DATA, and tools/matrix.py --measured sets it.
--
-- Each entry is one colour change measured on one printer:
--   printer, purging: printer_model and multimaterial_purging (80 = 0.4 nozzle, 240 = HF 0.4)
--   nozzle: "standard" or "hf", from the printer profile (missing: hf when purging is 200 or more, else standard)
--   diameter: nozzle diameter (mm); a missing one matches any
--   from, to: {colour = "#RRGGBB", type = "PLA", vendor = "..."}
--   clean: purge (mm3) at the first layer of the band that looked clean, or nil
--   above: purge (mm3) at the band's top when it never looked clean, or nil
--   margin: added on top (mm3), one layer of the test by default
--   model: the colour model's purge for this change at 100 % strength when measured
local M = {}

M.DATA = {} -- MEASURED DATA (tools/build.py --measured replaces this line)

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

local function kind_of(e)
    if type(e.nozzle) == "string" and e.nozzle ~= "" then return e.nozzle:lower() end
    if tonumber(e.purging) and tonumber(e.purging) >= 200 then return "hf" end
    return "standard"
end

-- Entries measured on this printer and nozzle (a printer, purging or diameter that is
-- unknown matches; standard and High Flow readings never mix).
function M.for_printer(printer, purging, nozzle, diameter)
    local out = {}
    for _, e in ipairs(M.DATA) do
        local d_ok = not tonumber(e.diameter) or not diameter or math.abs(tonumber(e.diameter) - diameter) < 0.01
        local p_ok = not e.printer or e.printer == "" or not printer or printer == "" or e.printer == printer
        local n_ok = not e.purging or not purging or math.abs(e.purging - purging) < 0.5
        local k_ok = not nozzle or kind_of(e) == nozzle
        if p_ok and n_ok and k_ok and d_ok and (e.clean or e.above) then out[#out + 1] = e end
    end
    return out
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
--   never clean in the test: the larger of the scaled model and the band top + margin
--   no measurement: model x scale factor (only ever raised), or model x its colour class's
--     ratio when the purge ladder showed that whole class clean at less (M.class_ratios)
-- fit (optional): {classify = function(from_hex, to_hex) -> class key or nil, floor = mm3}.
-- Returns nil when nothing was measured on this printer and nozzle.

-- Lowering a colour class: one ladder step of margin on top of the worst reading, and at
-- least this many changes of the class measured clean.
M.CLASS_STEP = 0.2
M.CLASS_MIN = 2

-- Ratio (<= 1) the unmeasured changes of each colour class may be purged at. A class is
-- lowered only when nothing measured on this printer needed more than the model (k == 1),
-- none of its changes stayed tinted, and at least CLASS_MIN of them printed clean: then to
-- the worst clean / model ratio in the class plus CLASS_STEP, never above 1.
function M.class_ratios(entries, classify, k)
    if not classify or k > 1 then return {} end
    local worst, count, tinted = {}, {}, {}
    for _, e in ipairs(entries) do
        local key = classify(e.from and e.from.colour, e.to and e.to.colour)
        local m = tonumber(e.model)
        if key then
            if not e.clean then
                tinted[key] = true
            elseif m and m > 0 then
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

function M.calibrate(slots, model_flat, n, strength, printer, purging, nozzle, diameter, fit)
    local entries = M.for_printer(printer, purging, nozzle, diameter)
    if #entries == 0 then return nil end
    local k = M.scale(entries)
    local sf = math.max(1, (strength or 100) / 100)
    local classify = fit and fit.classify
    local floor = fit and tonumber(fit.floor) or 0
    local ratios = M.class_ratios(entries, classify, k)
    local flat, info = {}, {k = k, entries = #entries, measured = {}, above = {}, classes = ratios, lowered = {}}
    for from = 1, n do
        for to = 1, n do
            local i = (from - 1) * n + to
            local v = tonumber(model_flat[i]) or 0
            if from ~= to then
                local hit
                if slots[from] and slots[to] then
                    for _, e in ipairs(entries) do
                        if M.same_filament(e.from, slots[from]) and M.same_filament(e.to, slots[to]) then hit = e end
                    end
                end
                if hit and hit.clean then
                    v = need_of(hit) * sf
                    info.measured[#info.measured + 1] = {from, to}
                elseif hit then
                    v = math.max(v * k, need_of(hit) * sf)
                    info.above[#info.above + 1] = {from, to}
                else
                    local key = classify and slots[from] and slots[to] and classify(slots[from].colour, slots[to].colour)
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
