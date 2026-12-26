-- Color-aware purge model for single-nozzle MMU printers: estimates the
-- purge volume for each color change and turns it into per-slot multipliers.

local M = {}

-- Fitted to reports from Prusa MMU3 0.4 users (~250-300 mm3 into white stopped
-- bleeding; 100-175 still bled) and to a test cube that bled at black->white 150
-- and red->white 130. Each change gets the larger of two scores: the lightness/chroma
-- gap fitted to those reports, and a pigment dilution score scaled to match it on
-- black -> white (see M.extra). For a Core One MMU3 0.4, PLA, pure colours (mm3):
--   black->white 315, red->white 362, blue->white 366, yellow->white 363,
--   grey->white 229, black->red 316, white->red 115, red->black 114, white->black 95
-- Smallest purge for any change. A Core One MMU3 strip test (Inland PLA, 2026-12-02)
-- needed 85-95 mm3 before white -> black came out fully dark: the top of that
-- range, so no change into a dark colour comes out tinted.
M.FLOOR = 95
M.K_LIGHTNESS = 2.2    -- mm3 per L* unit going darker -> lighter ...
M.P_LIGHTNESS = 1.5    -- ... weighted by (L_to/100)^P, so lighter targets cost more
M.K_SRC_CHROMA = 0.64  -- old colour's pigment bleeding into a light new colour
M.K_DST_CHROMA = 0.19  -- new saturated colour needing to cover a light old colour

-- Trait multipliers (applied to the volume above the floor and to the floor):
-- loaded translucent 1.4x (vendor heuristic 1.3-1.5x), silk on either side
-- 1.35x (mica lingers; users report 1.15-1.5x), particle-filled 1.2x,
-- PETG-family loaded 1.3x (opinion-level reports 1.25-1.5x).
-- There is no extra for the material of the old filament: the slicer can only
-- set one purge per loaded slot, so a loaded but unused spool of another
-- material would raise every swap into that slot.
-- Neon (fluorescent) pigment leaving the nozzle: 1.15x, an estimate (strong
-- pigment, few reports).
M.TRAIT = {translucent_to = 1.4, silk = 1.35, particles = 1.2, petg_to = 1.3,
           neon_from = 1.15}
-- Water-soluble supports (PVA, BVOH): Prusa's Knowledge Base asks for at least
-- 200-240 mm3, and 240 when changing away from them, so every change into or
-- out of a soluble slot purges at least 240 mm3 whatever the colours or the
-- purge strength. Into a soluble slot it is also never below that slot's own
-- profile purge (Prusa's BVOH profiles purge 200 %).
M.SOLUBLE_FLOOR = 240
function M.soluble_floor(info_from, info_to)
    local v = 0
    if (info_from and info_from.soluble) or (info_to and info_to.soluble) then v = M.SOLUBLE_FLOOR end
    if info_to and info_to.soluble and (info_to.profile_purge or 0) > v then v = info_to.profile_purge end
    return v
end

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

-- Linear sRGB (0..1) -> CIE L*, a*, b*, D65 white.
local function lab_linear(r, g, b)
    local x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
    local y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    local z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
    local fx, fy, fz = f_lab(x), f_lab(y), f_lab(z)
    return 116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)
end

-- sRGB hex -> CIE L* (0..100), chroma C* (0..~130), a*, b*, D65 white.
function M.lab(hexstr)
    local r, g, b = M.parse_hex(hexstr)
    if not r then return nil end
    local L, a, bb = lab_linear(linear(r), linear(g), linear(b))
    return clamp(L, 0, 100), math.sqrt(a * a + bb * bb), a, bb
end

-- CIEDE2000 colour difference between two L*a*b* colours (1.0 = just noticeable).
function M.de2000(L1, a1, b1, L2, a2, b2)
    local rad, deg = math.pi / 180, 180 / math.pi
    local C1, C2 = math.sqrt(a1 * a1 + b1 * b1), math.sqrt(a2 * a2 + b2 * b2)
    local Cb7 = ((C1 + C2) / 2) ^ 7
    local G = 0.5 * (1 - math.sqrt(Cb7 / (Cb7 + 25 ^ 7)))
    local a1p, a2p = (1 + G) * a1, (1 + G) * a2
    local C1p, C2p = math.sqrt(a1p * a1p + b1 * b1), math.sqrt(a2p * a2p + b2 * b2)
    local h1 = (C1p == 0) and 0 or (math.atan(b1, a1p) * deg) % 360
    local h2 = (C2p == 0) and 0 or (math.atan(b2, a2p) * deg) % 360
    local dL, dC = L2 - L1, C2p - C1p
    local dh = 0
    if C1p * C2p ~= 0 then
        dh = h2 - h1
        if dh > 180 then dh = dh - 360 elseif dh < -180 then dh = dh + 360 end
    end
    local dH = 2 * math.sqrt(C1p * C2p) * math.sin(dh / 2 * rad)
    local Lb, Cbp = (L1 + L2) / 2, (C1p + C2p) / 2
    local hb = h1 + h2
    if C1p * C2p ~= 0 then
        if math.abs(h1 - h2) <= 180 then hb = (h1 + h2) / 2
        elseif h1 + h2 < 360 then hb = (h1 + h2 + 360) / 2
        else hb = (h1 + h2 - 360) / 2 end
    end
    local T = 1 - 0.17 * math.cos((hb - 30) * rad) + 0.24 * math.cos(2 * hb * rad)
            + 0.32 * math.cos((3 * hb + 6) * rad) - 0.20 * math.cos((4 * hb - 63) * rad)
    local SL = 1 + 0.015 * (Lb - 50) ^ 2 / math.sqrt(20 + (Lb - 50) ^ 2)
    local SC, SH = 1 + 0.045 * Cbp, 1 + 0.015 * Cbp * T
    local Cbp7 = Cbp ^ 7
    local RT = -2 * math.sqrt(Cbp7 / (Cbp7 + 25 ^ 7)) * math.sin(60 * math.exp(-((hb - 275) / 25) ^ 2) * rad)
    local l, c, h = dL / SL, dC / SC, dH / SH
    return math.sqrt(l * l + c * c + h * h + RT * c * h)
end

-- Pigment dilution: how hard the old colour is to clear out of the new one.
-- Purge washes the old filament out gradually, so the leftover share of it falls
-- roughly exponentially with the purged volume. What matters is the share at which
-- the leftover can no longer be seen in the new colour. Mixing follows
-- Kubelka-Munk in three colour bands (red, green, blue): absorption adds up, so a
-- strong blue or red pigment tints white about as hard as black does, and a
-- red leftover shows in green even though the two are equally light.
-- No band of a real filament is darker than black filament (~1 % reflectance),
-- which stops a clipped hex such as #FFFF00 from absorbing infinitely.
M.R_MIN = 0.01
M.DE_VISIBLE = 1.0    -- CIEDE2000 just-noticeable difference

local function bands(hexstr)
    local r, g, b = M.parse_hex(hexstr)
    if not r then return nil end
    local R = {math.max(linear(r), M.R_MIN), math.max(linear(g), M.R_MIN), math.max(linear(b), M.R_MIN)}
    local KS = {}
    for i = 1, 3 do KS[i] = (1 - R[i]) ^ 2 / (2 * R[i]) end
    return R, KS
end

local dilution_cache = {}

-- ln(1 / leftover share) at which the old colour stops being visible in the new
-- one: 0 when even pure old filament looks like the new colour.
function M.dilution(from, to)
    local key = tostring(from) .. ">" .. tostring(to)
    if dilution_cache[key] then return dilution_cache[key] end
    local _, kf = bands(from)
    local Rt, kt = bands(to)
    if not kf or not kt then return nil end
    local L2, a2, b2 = lab_linear(Rt[1], Rt[2], Rt[3])
    local function visible(share)
        local mix = {}
        for i = 1, 3 do
            local k = share * kf[i] + (1 - share) * kt[i]
            mix[i] = 1 + k - math.sqrt(k * k + 2 * k)
        end
        local L1, a1, b1 = lab_linear(mix[1], mix[2], mix[3])
        return M.de2000(L1, a1, b1, L2, a2, b2) > M.DE_VISIBLE
    end
    local d = 0
    if visible(1) then
        local lo, hi = 0, math.log(1e9)
        for _ = 1, 50 do
            local mid = (lo + hi) / 2
            if visible(math.exp(-mid)) then lo = mid else hi = mid end
        end
        d = hi
    end
    dilution_cache[key] = d
    return d
end

-- The original score: lightness gap plus pigment strength of each colour.
function M.lab_gap_extra(from, to)
    local Lf, Cf = M.lab(from)
    local Lt, Ct = M.lab(to)
    if not Lf or not Lt then return nil end
    return M.K_LIGHTNESS * math.max(0, Lt - Lf) * (Lt / 100) ^ M.P_LIGHTNESS
         + M.K_SRC_CHROMA * Cf * (Lt / 100)
         + M.K_DST_CHROMA * Ct * (Lf / 100)
end

-- Dilution scale: white -> black (needs only the floor) gets no extra, and
-- black -> white gets exactly the original score, so the dilution model keeps the
-- original's margin on the measured change and only redistributes between colours.
M.DILUTION_ZERO = M.dilution("#FFFFFF", "#000000")
M.K_DILUTION = M.lab_gap_extra("#000000", "#FFFFFF")
             / (M.dilution("#000000", "#FFFFFF") - M.DILUTION_ZERO)

-- Purge above the floor (mm3, before strength and traits) for one colour change:
-- the larger of the original score and the dilution score, so no change ever gets
-- less purge than the original model gave it.
function M.extra(from, to)
    local gap = M.lab_gap_extra(from, to)
    local d = M.dilution(from, to)
    if not gap or not d then return nil end
    return math.max(gap, M.K_DILUTION * math.max(0, d - M.DILUTION_ZERO))
end

-- Purge volume (mm3) needed to go from colour `from` to colour `to`.
-- opts: floor (mm3), ceiling (mm3), strength (%), all optional.
-- info_from / info_to (optional): {traits = {...}, family = "pla"|"petg", type = "PLA"}.
function M.need(from, to, opts, info_from, info_to)
    opts = opts or {}
    local floor = opts.floor or M.FLOOR
    local ceiling = opts.ceiling or 450
    local strength = (opts.strength or 100) / 100
    local extra = M.extra(from, to)
    if not extra then return nil end
    local factor = 1
    local tf = (info_from and info_from.traits) or {}
    local tt = (info_to and info_to.traits) or {}
    if tt.translucent then factor = factor * M.TRAIT.translucent_to end
    if tf.silk or tt.silk then factor = factor * M.TRAIT.silk end
    if tf.particles or tt.particles then factor = factor * M.TRAIT.particles end
    if tf.neon then factor = factor * M.TRAIT.neon_from end
    if info_to and info_to.family == "petg" then factor = factor * M.TRAIT.petg_to end
    return math.max(clamp((floor + extra * strength) * factor, floor, ceiling), M.soluble_floor(info_from, info_to))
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
            worst = worst or (opts and opts.floor) or M.FLOOR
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
    local floor = (opts and opts.floor) or M.FLOOR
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
