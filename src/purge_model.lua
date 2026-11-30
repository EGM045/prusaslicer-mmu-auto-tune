-- Color-aware purge model for single-nozzle MMU printers: estimates the
-- purge volume for each color change and turns it into per-slot multipliers.

local M = {}

-- Fitted to reports from Prusa MMU3 0.4 users (~250-300 mm3 into white stopped
-- bleeding; 100-175 still bled) and to a test cube that bled at black->white 150
-- and red->white 130. With floor 80 the model gives, for a Core One MMU3 0.4, PLA (mm3):
--   black->white 300, red->white 250, black->red ~125,
--   white->red 100, white->black 80, red->black 80
M.K_LIGHTNESS = 2.2    -- mm3 per L* unit going darker -> lighter ...
M.P_LIGHTNESS = 1.5    -- ... weighted by (L_to/100)^P, so lighter targets cost more
M.K_SRC_CHROMA = 0.64  -- old colour's pigment bleeding into a light new colour
M.K_DST_CHROMA = 0.19  -- new saturated colour needing to cover a light old colour

-- Trait multipliers (applied to the volume above the floor and to the floor):
-- loaded translucent 1.4x (vendor heuristic 1.3-1.5x), silk on either side
-- 1.35x (mica lingers; users report 1.15-1.5x), particle-filled 1.2x,
-- PETG-family loaded 1.3x (opinion-level reports 1.25-1.5x), material
-- change into a non-PLA material (e.g. PLA -> PETG) 1.3x.
-- Neon (fluorescent) pigment leaving the nozzle: 1.15x, an estimate (strong
-- pigment, few reports).
M.TRAIT = {translucent_to = 1.4, silk = 1.35, particles = 1.2, petg_to = 1.3, material_change = 1.3,
           neon_from = 1.15}

local function clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

-- "#RRGGBB" (or "RRGGBB") -> r, g, b in 0..1; nil if it is not a colour.
function M.parse_hex(s)
    if type(s) ~= "string" then return nil end
    local hex = s:match("^%s*#?(%x%x%x%x%x%x)")
    if not hex then return nil end
    return tonumber(hex:sub(1, 2), 16) / 255,
           tonumber(hex:sub(3, 4), 16) / 255,
           tonumber(hex:sub(5, 6), 16) / 255
end

local function linear(c)
    if c <= 0.04045 then return c / 12.92 end
    return ((c + 0.055) / 1.055) ^ 2.4
end

local function f_lab(t)
    if t > 216 / 24389 then return t ^ (1 / 3) end
    return (24389 / 27 * t + 16) / 116
end

-- sRGB hex -> CIE L* (0..100) and chroma C* (0..~130), D65 white.
function M.lab(hexstr)
    local r, g, b = M.parse_hex(hexstr)
    if not r then return nil end
    r, g, b = linear(r), linear(g), linear(b)
    local x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
    local y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    local z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
    local fx, fy, fz = f_lab(x), f_lab(y), f_lab(z)
    local L = 116 * fy - 16
    local a = 500 * (fx - fy)
    local bb = 200 * (fy - fz)
    return clamp(L, 0, 100), math.sqrt(a * a + bb * bb)
end

-- Purge volume (mm3) needed to go from colour `from` to colour `to`.
-- opts: floor (mm3), ceiling (mm3), strength (%), all optional.
-- info_from / info_to (optional): {traits = {...}, family = "pla"|"petg", type = "PLA"}.
function M.need(from, to, opts, info_from, info_to)
    opts = opts or {}
    local floor = opts.floor or 80
    local ceiling = opts.ceiling or 450
    local strength = (opts.strength or 100) / 100
    local Lf, Cf = M.lab(from)
    local Lt, Ct = M.lab(to)
    if not Lf or not Lt then return nil end
    local extra = M.K_LIGHTNESS * math.max(0, Lt - Lf) * (Lt / 100) ^ M.P_LIGHTNESS
                + M.K_SRC_CHROMA * Cf * (Lt / 100)
                + M.K_DST_CHROMA * Ct * (Lf / 100)
    local factor = 1
    local tf = (info_from and info_from.traits) or {}
    local tt = (info_to and info_to.traits) or {}
    if tt.translucent then factor = factor * M.TRAIT.translucent_to end
    if tf.silk or tt.silk then factor = factor * M.TRAIT.silk end
    if tf.particles or tt.particles then factor = factor * M.TRAIT.particles end
    if tf.neon then factor = factor * M.TRAIT.neon_from end
    if info_to and info_to.family == "petg" then factor = factor * M.TRAIT.petg_to end
    -- Material change only costs extra when loading a non-PLA material. PLA after
    -- PETG is purged by colour alone, as Prusa's own profiles do: otherwise a PETG
    -- spool that is loaded but not printed raises every PLA slot's purge.
    if info_from and info_to and info_from.type and info_to.type
        and info_from.type ~= info_to.type and info_to.family ~= "pla" then
        factor = factor * M.TRAIT.material_change
    end
    return clamp((floor + extra * strength) * factor, floor, ceiling)
end

-- First valid hex of a slot's colour entry (a string or a list of strings).
local function primary(c)
    if type(c) == "table" then c = c[1] end
    if M.parse_hex(c) then return c end
    return nil
end
M.primary = primary

-- All hexes of a slot (multicolour filaments carry several).
local function all_hex(c)
    if type(c) ~= "table" then c = {c} end
    local out = {}
    for _, h in ipairs(c) do if M.parse_hex(h) then out[#out + 1] = h end end
    return out
end

-- colours: per slot (1-based) a hex string, or a list of hexes for a
--   coextruded / multicolour filament (worst pair counts, as Bambu Studio does);
--   nil/"" for unknown.
-- active: set {slot=true} of slots to consider, or nil for every slot with a colour.
-- base: multimaterial_purging (mm3).
-- Returns per-slot multiplier in percent (or nil for slots without a colour)
-- and the per-slot volume in mm3 the slicer will purge when loading it.
-- PrusaSlicer scales the purge by the multiplier of the filament being
-- LOADED (checked by slicing), so each slot gets the worst case of all the
-- other active colours changing into it.
function M.multipliers(colours, active, base, opts, infos)
    local mult, vol, worst_from = {}, {}, {}
    infos = infos or {}
    local n = 0
    for i in pairs(colours) do if type(i) == "number" and i > n then n = i end end
    for to = 1, n do
        if (not active or active[to]) and primary(colours[to]) then
            local worst, wf = nil, nil
            for from = 1, n do
                if from ~= to and (not active or active[from]) and primary(colours[from]) then
                    for _, hf in ipairs(all_hex(colours[from])) do
                        for _, ht in ipairs(all_hex(colours[to])) do
                            local v = M.need(hf, ht, opts, infos[from], infos[to])
                            if v and (not worst or v > worst) then worst, wf = v, from end
                        end
                    end
                end
            end
            worst = worst or (opts and opts.floor) or 80
            vol[to] = worst
            worst_from[to] = wf
            mult[to] = math.floor(worst / base * 100 + 0.5)
        end
    end
    return mult, vol, worst_from
end

-- Full purge matrix (mm3) for PrusaSlicer's wiping_volumes_matrix, row = old
-- (from) slot, column = new (to) slot, flattened row by row, diagonal 0.
-- Slots without a colour or skipped get the floor so the slicer still purges.
function M.matrix(colours, active, opts, infos)
    infos = infos or {}
    local floor = (opts and opts.floor) or 80
    local n = 0
    for i in pairs(colours) do if type(i) == "number" and i > n then n = i end end
    local flat = {}
    for from = 1, n do
        for to = 1, n do
            local v = 0
            if from ~= to then
                v = floor
                if (not active or (active[from] and active[to]))
                    and primary(colours[from]) and primary(colours[to]) then
                    for _, hf in ipairs(all_hex(colours[from])) do
                        for _, ht in ipairs(all_hex(colours[to])) do
                            local x = M.need(hf, ht, opts, infos[from], infos[to])
                            if x and x > v then v = x end
                        end
                    end
                end
                v = math.floor(v + 0.5)
            end
            flat[#flat + 1] = v
        end
    end
    return flat, n
end

-- Int param of slot digits to skip, e.g. 34 -> slots 3 and 4 are ignored.
-- Returns the set of active slots among 1..count, or nil when nothing is skipped.
function M.active_from_skip(skip, count)
    if type(skip) ~= "number" or skip <= 0 then return nil end
    local off = {}
    for d in tostring(math.floor(skip)):gmatch("%d") do off[tonumber(d)] = true end
    local set = {}
    for i = 1, count do if not off[i] then set[i] = true end end
    return set
end

return M
