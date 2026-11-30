-- Picks a recommended print temperature per MMU slot from the researched brand table:
-- brand from preset name/vendor, else from the exact database colour, else a silk-profile fix.

local tt = require("temp_table")

local M = {}

local function line_key(text, traits)
    local t = (text or ""):lower()
    traits = traits or {}
    if t:find("silk") or traits.silk then return "silk" end
    if t:find("matte") or t:find("polyterra") then return "matte" end
    if t:find("high.?speed") or t:find("rapid") or t:find("hyper") or t:find("%f[%a]hf%f[%A]") then return "hs" end
    if t:find("blend") then return "blend" end
    if t:find("%+") or t:find("plus") or t:find("%f[%a]pro%f[%A]") or t:find("satin") then return "plus" end
    return "basic"
end
M.line_key = line_key

-- Row for brand/material/line, falling back to the brand's basic line.
local function row(brand, mat, line)
    return tt.ROWS[brand .. "|" .. mat .. "|" .. line] or tt.ROWS[brand .. "|" .. mat .. "|basic"]
end

local function brand_from_text(text)
    local t = (text or ""):lower()
    for brand, aliases in pairs(tt.ALIASES) do
        for _, a in ipairs(aliases) do
            if t:find(a) then return brand end
        end
    end
    return nil
end
M.brand_from_text = brand_from_text

-- slot: {name, vendor, type, colour, traits, mvs}
-- Returns {nozzle, first_layer, mvs (optional flow cap), why} or nil when nothing confident matches.
function M.pick(slot)
    local mat = (slot.type or "PLA"):upper()
    local text = (slot.name or "") .. " " .. (slot.vendor or "")
    -- PrusaSlicer 3.0 does not put preset names in the config, so also spot the
    -- Generic PLA Silk profile by its fingerprint: Generic vendor, PLA, flow cap
    -- 7.5 mm3/s (Generic PLA has 15).
    local generic_silk = (slot.name or ""):lower():match("^generic.*silk") ~= nil
        or ((slot.vendor or ""):lower() == "generic" and mat == "PLA"
            and type(slot.mvs) == "number" and slot.mvs > 0 and slot.mvs <= 8)

    -- 1. Brand in the preset name or vendor (a "Generic" vendor names no brand).
    local brand = brand_from_text(text)
    if brand then
        local r = row(brand, mat, line_key(slot.name, slot.traits))
        if r then return {nozzle = r[1], first_layer = r[2], why = r[5] .. " (preset name or vendor)"} end
    end

    -- 2. Exact database colour: use it when every candidate brand/line agrees within 5 C.
    local h = type(slot.colour) == "string" and slot.colour:match("#?(%x%x%x%x%x%x)")
    -- Pure colours (#FF0000, #000000, #FFFFFF...) are what people pick by hand,
    -- not a spool fingerprint (#FF0000 would match Prusament PLA HS and give a
    -- plain red PLA that profile's temperatures). Skip them.
    if h and h:upper():gsub("00", ""):gsub("FF", "") == "" and #h == 6 then
        local up = h:upper()
        local pure = true
        for k = 1, 5, 2 do
            local p = up:sub(k, k + 1)
            if p ~= "00" and p ~= "FF" then pure = false end
        end
        if pure then h = nil end
    end
    local cands = h and tt.HEX[h:upper()]
    if cands then
        local lo, hi, lo1, hi1, labels = nil, nil, nil, nil, {}
        for c in cands:gmatch("[^;]+") do
            local b, m, l = c:match("^([^|]+)|([^|]+)|([^|]+)$")
            if m == mat then
                local r = row(b, m, l)
                if r then
                    lo = math.min(lo or r[1], r[1]); hi = math.max(hi or r[1], r[1])
                    lo1 = math.min(lo1 or r[2], r[2]); hi1 = math.max(hi1 or r[2], r[2])
                    labels[#labels + 1] = r[5]
                end
            end
        end
        if lo and hi - lo <= 5 and hi1 - lo1 <= 5 then
            return {nozzle = math.floor((lo + hi) / 2 + 0.5), first_layer = math.floor((lo1 + hi1) / 2 + 0.5),
                    mvs = (generic_silk and not slot.traits.silk) and 15 or nil,
                    why = table.concat(labels, " / ") .. " (database colour)"}
        end
    end

    -- 3. A plain PLA wearing PrusaSlicer's "Generic PLA Silk" profile (suggested for
    --    e.g. Inland PLA): silk temps run 5 C hot, so use the generic plain PLA row.
    if generic_silk and not slot.traits.silk and mat == "PLA" then
        local r = tt.ROWS["generic|PLA|basic"]
        if r then
            return {nozzle = r[1], first_layer = r[2], mvs = 15,
                    why = "plain PLA on the Generic PLA Silk profile (Generic PLA temps and 15 mm3/s flow)"}
        end
    end
    return nil
end

return M
