-- "MMU Auto-Tune" print goal: colour and material aware purge, per-brand temperatures,
-- wipe tower on, outer wall last and tip settings per material (community for PLA). Walls are left to the profile.
-- Built by tools/build.py from src/: print goals load no other files, so the
-- modules are inlined below. Edit src/, not this file.

local __modules, __loaded = {}, {}
local load_module
__modules["purge_model"] = function()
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
end

__modules["material_db"] = function()
-- Per-material MMU3 knowledge: Prusa's shipped Core One MMU3 (Nextruder) toolchange
-- values per material family, MMU support flags, and filament-name keyword traits.

local M = {}

-- Prusa's own values from PrusaResearch.ini (PrusaSlicer 2.9.7, "<material> @COREONE",
-- 0.4 nozzle). Two Nextruder families exist: PLA-like and
-- PETG-like (PETG, ASA, ABS, PC, CF blends share one set). idle_temperature is left
-- alone: with the MMU (SEMM) it only drives ooze prevention and preheat, not tips.
M.FAMILY = {
    pla = {
        filament_unloading_speed = 40,
        filament_unloading_speed_start = 30,
        filament_cooling_moves = 2,
        filament_cooling_initial_speed = 10,
        filament_cooling_final_speed = 3.5,
        filament_stamping_loading_speed = 29,
        filament_stamping_distance = 45,
        filament_minimal_purge_on_wipe_tower = 15,
        filament_ramming_parameters = "250 100 40.1613 40.3548 40.4516 40.3548 40.2581| 0.05 40.1483 0.45 40.3419 0.95 40.3419 1.45 40.3419 1.95 40.3419 2.45 40.3419 2.95 40.3419 3.45 40.3419 3.95 40.3419 4.45 40.3419 4.95 40.3419",
    },
    petg = {
        filament_unloading_speed = 60,
        filament_unloading_speed_start = 60,
        filament_cooling_moves = 3,
        filament_cooling_initial_speed = 5,
        filament_cooling_final_speed = 2.5,
        filament_stamping_loading_speed = 26.5,
        filament_stamping_distance = 45,
        filament_minimal_purge_on_wipe_tower = 35,
        filament_ramming_parameters = "250 100 42.4194 42.4194 42.4194 42.4194 42.4194| 0.05 42.4387 0.45 42.4387 0.95 42.4387 1.45 42.4387 1.95 42.4387 2.45 42.4387 2.95 42.4387 3.45 42.4387 3.95 42.4387 4.45 42.4387 4.95 42.4387",
    },
}

-- filament_type -> family, plus whether Prusa allows it on the MMU at all (Core One
-- MMU3 presets in Prusa's profile bundle 2.5.18; research/material_tips.md). FLEX,
-- PVB, PA, HIPS, PP and PVA+ profiles exclude the MMU; BVOH is allowed.
M.TYPES = {
    PLA = {family = "pla", mmu = true},
    PETG = {family = "petg", mmu = true},
    PET = {family = "petg", mmu = true},
    PCTG = {family = "petg", mmu = true},
    CPE = {family = "petg", mmu = true},
    ASA = {family = "petg", mmu = true},
    ABS = {family = "petg", mmu = true},
    HIPS = {family = "petg", mmu = false},
    PC = {family = "petg", mmu = true},
    PP = {family = "petg", mmu = false},
    PVB = {family = "pla", mmu = false},
    PA = {family = "petg", mmu = false},
    NYLON = {family = "petg", mmu = false},
    FLEX = {family = "pla", mmu = false},
    TPU = {family = "pla", mmu = false},
    PVA = {family = "pla", mmu = false},
    BVOH = {family = "pla", mmu = true},
}

-- Filament-name keywords -> traits that change how much purge is needed.
M.TRAITS = {
    {pattern = "silk", trait = "silk"},
    {pattern = "transl", trait = "translucent"},
    {pattern = "transp", trait = "translucent"},
    {pattern = "clear", trait = "translucent"},
    {pattern = "natural", trait = "translucent"},
    {pattern = "glow", trait = "particles"},
    {pattern = "sparkle", trait = "particles"},
    {pattern = "galaxy", trait = "particles"},
    {pattern = "glitter", trait = "particles"},
    {pattern = "marble", trait = "particles"},
    {pattern = "carbon", trait = "particles"},
    {pattern = "%f[%a]cf%f[%A]", trait = "particles"},
    {pattern = "magnetite", trait = "particles"},
    {pattern = "wood", trait = "particles"},
}

function M.traits(name)
    local out = {}
    if type(name) ~= "string" then return out end
    local lower = name:lower()
    for _, t in ipairs(M.TRAITS) do
        if lower:find(t.pattern) then out[t.trait] = true end
    end
    return out
end

function M.type_info(filament_type)
    if type(filament_type) ~= "string" then return nil end
    return M.TYPES[filament_type:upper()]
end

return M
end

__modules["colour_index"] = function()
-- Generated by tools/build_colour_index.py from PrusaSlicer's matdb.zip; do not edit.
-- Exact slot hex -> traits: s silk, t translucent, p particles, n neon, m multicolour[:secondary hexes].

local M = {}
M.SOURCE = "matdb.zip"
M.STATS = {brands = 135, hexes = 3496, kept = 673}
M.HEX = {
    ["000203"] = "s",
    ["00239C"] = "t",
    ["0034C4"] = "p",
    ["004036"] = "p",
    ["005D48"] = "p",
    ["0065AA"] = "s",
    ["0067B9"] = "s",
    ["00688D"] = "s",
    ["008000"] = "sm:FF80FF,0000FF",
    ["008351"] = "p",
    ["008755"] = "s",
    ["008C63"] = "s",
    ["009FA8"] = "s",
    ["00A0B7"] = "s",
    ["00C394"] = "p",
    ["00CFFF"] = "n",
    ["00D5B2"] = "p",
    ["00DEC5"] = "p",
    ["00EDDD"] = "t",
    ["00F700"] = "n",
    ["00FFFF"] = "sm:00FF00,C0C0C0",
    ["012C61"] = "p",
    ["0151BA"] = "s",
    ["02804C"] = "p",
    ["066CD1"] = "p",
    ["070908"] = "p",
    ["07735E"] = "t",
    ["0B133E"] = "t",
    ["0C277E"] = "t",
    ["0C3B95"] = "p",
    ["0E164D"] = "t",
    ["0E304F"] = "s",
    ["0E4174"] = "p",
    ["0F1917"] = "t",
    ["0F191F"] = "p",
    ["10B90A"] = "t",
    ["113148"] = "sp",
    ["125267"] = "p",
    ["131010"] = "p",
    ["136055"] = "p",
    ["142B4B"] = "s",
    ["150074"] = "s",
    ["158D75"] = "s",
    ["161617"] = "p",
    ["165158"] = "p",
    ["165B33"] = "s",
    ["168237"] = "t",
    ["16B08E"] = "p",
    ["18191B"] = "p",
    ["183074"] = "t",
    ["193153"] = "t",
    ["1B1BC7"] = "t",
    ["1C1C1C"] = "t",
    ["1D1991"] = "tp",
    ["1D3757"] = "t",
    ["1D5C73"] = "p",
    ["1E3445"] = "sp",
    ["1F312A"] = "sp",
    ["213423"] = "p",
    ["215966"] = "p",
    ["224C5D"] = "s",
    ["243126"] = "p",
    ["253A27"] = "p",
    ["2657AF"] = "n",
    ["270068"] = "p",
    ["27489C"] = "t",
    ["283333"] = "p",
    ["28395B"] = "p",
    ["2842AD"] = "p",
    ["28442E"] = "t",
    ["29174C"] = "p",
    ["291D1C"] = "t",
    ["292B2B"] = "p",
    ["2A292A"] = "p",
    ["2A470A"] = "t",
    ["2B5D66"] = "p",
    ["2C2C2C"] = "p",
    ["2D889E"] = "p",
    ["2DCCD3"] = "p",
    ["2E2E2B"] = "p",
    ["2F2936"] = "p",
    ["2F3117"] = "sp",
    ["302E2F"] = "p",
    ["30548E"] = "p",
    ["312F2F"] = "p",
    ["313B5A"] = "p",
    ["314530"] = "sp",
    ["324585"] = "p",
    ["324B13"] = "t",
    ["33007B"] = "p",
    ["331C34"] = "p",
    ["332E34"] = "p",
    ["333037"] = "p",
    ["33322D"] = "sp",
    ["334728"] = "p",
    ["33FF00"] = "n",
    ["34506B"] = "p",
    ["353533"] = "p",
    ["354047"] = "p",
    ["354AE1"] = "s",
    ["35AAE6"] = "p",
    ["372B74"] = "p",
    ["373E63"] = "p",
    ["383939"] = "p",
    ["383E42"] = "p",
    ["384657"] = "s",
    ["38A5C1"] = "p",
    ["39245F"] = "p",
    ["393C3C"] = "p",
    ["394658"] = "p",
    ["395E65"] = "s",
    ["3A3A3A"] = "p",
    ["3B353A"] = "p",
    ["3B665E"] = "p",
    ["3B78D8"] = "t",
    ["3C3C53"] = "p",
    ["3D3E3D"] = "p",
    ["3D4845"] = "p",
    ["3D4E6F"] = "p",
    ["3E3834"] = "p",
    ["3E4342"] = "p",
    ["3F2E79"] = "p",
    ["3F5443"] = "p",
    ["40C238"] = "t",
    ["420B06"] = "p",
    ["422312"] = "p",
    ["424379"] = "p",
    ["44494B"] = "p",
    ["4472EB"] = "p",
    ["451E14"] = "p",
    ["454343"] = "s",
    ["462B2E"] = "p",
    ["46383B"] = "s",
    ["46A85A"] = "t",
    ["470A0A"] = "t",
    ["474648"] = "p",
    ["474747"] = "p",
    ["475A64"] = "sp",
    ["480D0F"] = "t",
    ["483338"] = "p",
    ["487070"] = "s",
    ["491665"] = "s",
    ["491D70"] = "sp",
    ["494C56"] = "s",
    ["4A3C7A"] = "s",
    ["4A7FD6"] = "p",
    ["4B3140"] = "p",
    ["4B4545"] = "p",
    ["4C241C"] = "p",
    ["4C2E78"] = "s",
    ["4CC1CB"] = "s",
    ["4D4F4C"] = "p",
    ["4D5054"] = "p",
    ["4E5B31"] = "sp",
    ["4E9294"] = "p",
    ["4F3240"] = "p",
    ["4F3F24"] = "p",
    ["4F74A4"] = "t",
    ["504835"] = "p",
    ["509E2F"] = "t",
    ["50B8E0"] = "s",
    ["512628"] = "s",
    ["51CC00"] = "t",
    ["51E60F"] = "s",
    ["521515"] = "t",
    ["543118"] = "t",
    ["543B3F"] = "p",
    ["545358"] = "p",
    ["546B4E"] = "sp",
    ["54A474"] = "s",
    ["55449F"] = "s",
    ["554C68"] = "p",
    ["555846"] = "sp",
    ["55A2EC"] = "t",
    ["55B687"] = "s",
    ["563B7C"] = "p",
    ["565459"] = "p",
    ["565656"] = "p",
    ["565670"] = "st",
    ["566B8F"] = "p",
    ["567BAC"] = "s",
    ["571D27"] = "p",
    ["578666"] = "p",
    ["578D8D"] = "p",
    ["57E4B0"] = "s",
    ["57E845"] = "n",
    ["581D80"] = "t",
    ["582450"] = "p",
    ["582C2F"] = "s",
    ["583061"] = "p",
    ["584E6A"] = "p",
    ["594177"] = "p",
    ["595A69"] = "s",
    ["5A5055"] = "p",
    ["5A5E60"] = "t",
    ["5A6A92"] = "p",
    ["5AC2B3"] = "t",
    ["5B4645"] = "p",
    ["5B4C49"] = "p",
    ["5C7BC1"] = "sp",
    ["5C9748"] = "p",
    ["5D4449"] = "p",
    ["5D6439"] = "s",
    ["5D676F"] = "p",
    ["5DD45F"] = "p",
    ["5E4241"] = "sp",
    ["5ED60E"] = "n",
    ["5F5D3D"] = "s",
    ["5FA8C2"] = "p",
    ["5FEFF9"] = "s",
    ["605F5C"] = "p",
    ["6093AC"] = "s",
    ["613919"] = "p",
    ["613B3A"] = "p",
    ["61583C"] = "p",
    ["615E41"] = "p",
    ["61A7BF"] = "s",
    ["61B0FF"] = "t",
    ["623D6E"] = "p",
    ["624F22"] = "p",
    ["626D9B"] = "p",
    ["62A9D3"] = "s",
    ["6459EB"] = "t",
    ["646B6C"] = "s",
    ["656D60"] = "p",
    ["660066"] = "p",
    ["66875E"] = "p",
    ["66C2B6"] = "s",
    ["67785A"] = "p",
    ["679C58"] = "t",
    ["684257"] = "s",
    ["684671"] = "p",
    ["684A43"] = "p",
    ["686751"] = "p",
    ["69376D"] = "t",
    ["69398E"] = "p",
    ["696D70"] = "p",
    ["6987BC"] = "p",
    ["69A9C2"] = "tm",
    ["69EE00"] = "n",
    ["6B3529"] = "t",
    ["6B7A2E"] = "s",
    ["6B7B3A"] = "p",
    ["6C4873"] = "t",
    ["6C4D39"] = "s",
    ["6C93B5"] = "p",
    ["6D6552"] = "p",
    ["6E88BC"] = "p",
    ["6E9954"] = "p",
    ["6E9EFF"] = "p",
    ["6ED579"] = "p",
    ["6F4AB2"] = "s",
    ["73688B"] = "p",
    ["75AED8"] = "p",
    ["768EC7"] = "s",
    ["7701B2"] = "p",
    ["774718"] = "sp",
    ["7769BC"] = "s",
    ["77EDD7"] = "t",
    ["77F0A2"] = "n",
    ["782550"] = "sp",
    ["786BB0"] = "s",
    ["7894F2"] = "s",
    ["79110A"] = "p",
    ["794139"] = "p",
    ["795B65"] = "p",
    ["7A9753"] = "p",
    ["7AC0E9"] = "p",
    ["7B4D64"] = "sp",
    ["7CA6DE"] = "p",
    ["7D3C55"] = "s",
    ["7D5C0A"] = "t",
    ["7E826C"] = "p",
    ["7EB4E1"] = "t",
    ["7F773A"] = "s",
    ["7F865B"] = "s",
    ["7FA9D7"] = "m",
    ["7FFF00"] = "n",
    ["8000FF"] = "m:FF00FF,008080",
    ["804000"] = "sm:C0C0C0,FFFF00",
    ["8061C7"] = "m",
    ["807981"] = "p",
    ["80FF00"] = "sm:8000FF",
    ["81615D"] = "p",
    ["818C9F"] = "s",
    ["82817C"] = "t",
    ["82E392"] = "t",
    ["833A6C"] = "t",
    ["833F4D"] = "p",
    ["8344B0"] = "t",
    ["834F2F"] = "p",
    ["837E68"] = "p",
    ["846005"] = "t",
    ["855261"] = "p",
    ["85BEE1"] = "t",
    ["85F376"] = "n",
    ["861A22"] = "t",
    ["862829"] = "t",
    ["868A8C"] = "p",
    ["870045"] = "t",
    ["87366B"] = "p",
    ["877674"] = "s",
    ["878260"] = "s",
    ["87D57C"] = "t",
    ["8894A3"] = "s",
    ["891609"] = "p",
    ["89752E"] = "p",
    ["899D38"] = "p",
    ["8A450B"] = "t",
    ["8A5A46"] = "p",
    ["8A6642"] = "p",
    ["8B7155"] = "p",
    ["8B84D7"] = "s",
    ["8B8C8C"] = "t",
    ["8B9096"] = "s",
    ["8B9DAD"] = "p",
    ["8C6000"] = "p",
    ["8CFF96"] = "p",
    ["8D2129"] = "p",
    ["8D5352"] = "p",
    ["90869F"] = "s",
    ["90FF1A"] = "n",
    ["916676"] = "t",
    ["916AB3"] = "s",
    ["916E47"] = "p",
    ["91999F"] = "p",
    ["919B52"] = "p",
    ["9272D4"] = "s",
    ["93938F"] = "s",
    ["9400D3"] = "n",
    ["94B9C2"] = "p",
    ["951E23"] = "p",
    ["9537CB"] = "s",
    ["956EB6"] = "p",
    ["962E31"] = "sp",
    ["96511A"] = "p",
    ["968162"] = "s",
    ["968B76"] = "p",
    ["96927E"] = "s",
    ["96BA09"] = "t",
    ["976A3C"] = "p",
    ["990050"] = "s",
    ["99403A"] = "p",
    ["995F11"] = "p",
    ["9993A3"] = "p",
    ["999BA6"] = "s",
    ["999C98"] = "p",
    ["999F89"] = "s",
    ["99A45F"] = "s",
    ["99B2DE"] = "t",
    ["9A5C6B"] = "p",
    ["9A9BA0"] = "t",
    ["9AE50E"] = "n",
    ["9AEE6C"] = "n",
    ["9B3F41"] = "p",
    ["9B8052"] = "p",
    ["9B9EA0"] = "p",
    ["9BA759"] = "s",
    ["9BFF2E"] = "n",
    ["9C7249"] = "m",
    ["9CA3AF"] = "t",
    ["9D2838"] = "p",
    ["9D4815"] = "p",
    ["9D8568"] = "p",
    ["9DA6B8"] = "t",
    ["9EB426"] = "s",
    ["9ECB86"] = "s",
    ["9F171A"] = "t",
    ["9F332A"] = "p",
    ["9F6979"] = "p",
    ["9FA0B4"] = "p",
    ["9FDAE0"] = "t",
    ["A05562"] = "s",
    ["A0AD18"] = "t",
    ["A100EB"] = "s",
    ["A15851"] = "s",
    ["A1FEAE"] = "p",
    ["A1FFAC"] = "p",
    ["A24016"] = "s",
    ["A2918D"] = "st",
    ["A33600"] = "s",
    ["A38F59"] = "s",
    ["A39382"] = "p",
    ["A3A9AD"] = "p",
    ["A4A09F"] = "p",
    ["A4A0A3"] = "p",
    ["A56F6B"] = "s",
    ["A5B007"] = "p",
    ["A61C1D"] = "t",
    ["A6432B"] = "s",
    ["A6464E"] = "p",
    ["A67F6B"] = "p",
    ["A68461"] = "p",
    ["A69B69"] = "p",
    ["A7257B"] = "t",
    ["A74128"] = "s",
    ["A74C36"] = "s",
    ["A800C3"] = "t",
    ["A8B39B"] = "p",
    ["A8C8F0"] = "t",
    ["A9ABAF"] = "p",
    ["AB9925"] = "p",
    ["AC8266"] = "p",
    ["ACAEAE"] = "p",
    ["AD841F"] = "t",
    ["AD9AAB"] = "t",
    ["ADB1B4"] = "p",
    ["ADC4D6"] = "p",
    ["AE6B23"] = "s",
    ["AE7F69"] = "s",
    ["AF2125"] = "p",
    ["AF3F8D"] = "p",
    ["AF6B4C"] = "s",
    ["AF70A5"] = "s",
    ["AFA07E"] = "t",
    ["AFB19F"] = "p",
    ["AFF357"] = "s",
    ["B1407F"] = "t",
    ["B14241"] = "t",
    ["B2240F"] = "p",
    ["B36A50"] = "s",
    ["B39374"] = "p",
    ["B3B6B5"] = "s",
    ["B4AAA2"] = "p",
    ["B4AB91"] = "p",
    ["B54230"] = "p",
    ["B56600"] = "s",
    ["B5A7AA"] = "p",
    ["B6B56C"] = "s",
    ["B76E34"] = "s",
    ["B78F86"] = "s",
    ["B7916C"] = "p",
    ["B7C2C9"] = "p",
    ["B88D7B"] = "p",
    ["B8ACD6"] = "t",
    ["B8B179"] = "p",
    ["B8B90C"] = "t",
    ["B8CDE9"] = "t",
    ["B98DDB"] = "t",
    ["B98E37"] = "s",
    ["BA9594"] = "s",
    ["BAA9DA"] = "s",
    ["BAB3A1"] = "p",
    ["BB6694"] = "t",
    ["BBBCBC"] = "t",
    ["BC8624"] = "s",
    ["BC911E"] = "s",
    ["BCA463"] = "s",
    ["BCBEBE"] = "p",
    ["BCC2C8"] = "s",
    ["BD330B"] = "t",
    ["BDA096"] = "t",
    ["BDA8DC"] = "m",
    ["BDB409"] = "p",
    ["BDF2E0"] = "s",
    ["BEB09E"] = "s",
    ["BF1A11"] = "p",
    ["BF4427"] = "p",
    ["BF8C81"] = "p",
    ["BF9C87"] = "p",
    ["BFBFC3"] = "p",
    ["BFE2A8"] = "t",
    ["BFEB8C"] = "p",
    ["C0B98B"] = "s",
    ["C0B9A5"] = "p",
    ["C1443F"] = "s",
    ["C1BE97"] = "p",
    ["C1DC35"] = "p",
    ["C2B56A"] = "s",
    ["C2C0BA"] = "s",
    ["C2C2C5"] = "p",
    ["C3695B"] = "s",
    ["C3ADB8"] = "p",
    ["C3C1CF"] = "s",
    ["C3C7CB"] = "s",
    ["C3E4FE"] = "p",
    ["C3F929"] = "n",
    ["C4376D"] = "n",
    ["C45D24"] = "s",
    ["C49449"] = "s",
    ["C49970"] = "p",
    ["C4CF4C"] = "s",
    ["C4E087"] = "m",
    ["C5A885"] = "p",
    ["C5E2DE"] = "p",
    ["C5ED48"] = "p",
    ["C6C6C6"] = "p",
    ["C6F323"] = "n",
    ["C6F666"] = "t",
    ["C6F98A"] = "t",
    ["C7B91F"] = "t",
    ["C8A165"] = "p",
    ["C8A8D8"] = "t",
    ["C8D8C4"] = "p",
    ["C8E0E0"] = "p",
    ["C9774B"] = "s",
    ["C98935"] = "p",
    ["C98C77"] = "s",
    ["C9A227"] = "s",
    ["C9A381"] = "t",
    ["C9D5D4"] = "s",
    ["CA4140"] = "p",
    ["CB5B4A"] = "s",
    ["CB7375"] = "s",
    ["CBB0B1"] = "s",
    ["CC0033"] = "p",
    ["CC947B"] = "s",
    ["CC99FF"] = "n",
    ["CCC495"] = "p",
    ["CD5A2E"] = "p",
    ["CD7456"] = "p",
    ["CD855F"] = "m",
    ["CE09AD"] = "t",
    ["CE92CE"] = "s",
    ["CEA629"] = "p",
    ["CEB69C"] = "p",
    ["CECF45"] = "p",
    ["CF452E"] = "n",
    ["CFCCD6"] = "p",
    ["D03A3E"] = "t",
    ["D0B8C8"] = "s",
    ["D159A6"] = "sm",
    ["D19000"] = "s",
    ["D1B591"] = "p",
    ["D1D8DF"] = "s",
    ["D200FF"] = "n",
    ["D39C4F"] = "s",
    ["D3E003"] = "s",
    ["D48951"] = "s",
    ["D5C9CD"] = "p",
    ["D69C2E"] = "s",
    ["D6CCA3"] = "p",
    ["D6D6CD"] = "t",
    ["D6D8D3"] = "s",
    ["D7CE89"] = "p",
    ["D7F000"] = "n",
    ["D7F988"] = "n",
    ["D85D36"] = "p",
    ["D87694"] = "s",
    ["D89A58"] = "t",
    ["D8A0A6"] = "s",
    ["D8A895"] = "t",
    ["D8FAE2"] = "p",
    ["D91AC3"] = "n",
    ["D9CDAD"] = "p",
    ["D9D8DE"] = "t",
    ["DA8CBF"] = "s",
    ["DA929F"] = "t",
    ["DAA900"] = "s",
    ["DAD5D4"] = "t",
    ["DBBBBB"] = "s",
    ["DBD5D6"] = "t",
    ["DC5A4A"] = "t",
    ["DCD8CE"] = "s",
    ["DCD8D4"] = "t",
    ["DCD92D"] = "s",
    ["DCDAD0"] = "p",
    ["DDCAA9"] = "p",
    ["DDD4CA"] = "s",
    ["DEAF44"] = "s",
    ["DEBDEF"] = "t",
    ["DEE2DA"] = "t",
    ["DF2B10"] = "p",
    ["DFB236"] = "s",
    ["DFBF9F"] = "p",
    ["DFDFD3"] = "t",
    ["DFE4E4"] = "s",
    ["DFEE00"] = "t",
    ["DFFF00"] = "n",
    ["E0484C"] = "p",
    ["E0F261"] = "s",
    ["E14B0D"] = "m",
    ["E18FE1"] = "s",
    ["E2DEB1"] = "p",
    ["E35102"] = "p",
    ["E4E7E5"] = "t",
    ["E5DB2E"] = "n",
    ["E5DEC4"] = "t",
    ["E6CB1E"] = "t",
    ["E6E6E6"] = "t",
    ["E82321"] = "p",
    ["E83100"] = "p",
    ["E87A27"] = "s",
    ["E89AA6"] = "m",
    ["E8D5B7"] = "p",
    ["E8DCC0"] = "t",
    ["E8DFD4"] = "p",
    ["E8E1D1"] = "p",
    ["E9C200"] = "s",
    ["E9C4C3"] = "s",
    ["E9DFD3"] = "t",
    ["E9E7E7"] = "t",
    ["EAD7B8"] = "p",
    ["EAEAEA"] = "p",
    ["EBADA8"] = "t",
    ["EBB83A"] = "s",
    ["EBE9E4"] = "p",
    ["ECE0EA"] = "p",
    ["EDDA92"] = "p",
    ["EEA061"] = "s",
    ["EEC810"] = "s",
    ["EEF3F5"] = "t",
    ["EEFCE6"] = "p",
    ["EF483A"] = "t",
    ["EFE165"] = "t",
    ["EFEADF"] = "t",
    ["F0D200"] = "sm:8000FF",
    ["F0EA0F"] = "s",
    ["F0F1A8"] = "t",
    ["F14700"] = "s",
    ["F17B8F"] = "p",
    ["F26A1B"] = "s",
    ["F2E04A"] = "p",
    ["F2E7DD"] = "s",
    ["F2ECE9"] = "t",
    ["F2EFE9"] = "t",
    ["F2F2F2"] = "t",
    ["F3E2D7"] = "s",
    ["F4463A"] = "p",
    ["F4C76A"] = "p",
    ["F4D7C6"] = "p",
    ["F5BB91"] = "s",
    ["F5C842"] = "t",
    ["F6162E"] = "n",
    ["F6B649"] = "p",
    ["F70000"] = "n",
    ["F79DBC"] = "s",
    ["F7E1B8"] = "p",
    ["F7F3F0"] = "p",
    ["F8B9A6"] = "s",
    ["F8D33F"] = "s",
    ["F8F8EE"] = "t",
    ["F8FF80"] = "p",
    ["F94B8C"] = "p",
    ["F9524A"] = "p",
    ["F9C1BD"] = "t",
    ["F9CB95"] = "s",
    ["F9F3E5"] = "t",
    ["F9F8F6"] = "t",
    ["FA4422"] = "t",
    ["FADCA4"] = "t",
    ["FB5996"] = "tp",
    ["FBBB21"] = "s",
    ["FC75C1"] = "p",
    ["FC8397"] = "s",
    ["FCB4AD"] = "s",
    ["FCEC77"] = "s",
    ["FDFDF5"] = "t",
    ["FE9176"] = "p",
    ["FED49F"] = "p",
    ["FED576"] = "s",
    ["FF0086"] = "s",
    ["FF00CC"] = "n",
    ["FF2200"] = "n",
    ["FF2300"] = "n",
    ["FF2D21"] = "p",
    ["FF3670"] = "n",
    ["FF36AC"] = "s",
    ["FF40FF"] = "s",
    ["FF5A80"] = "t",
    ["FF5E88"] = "n",
    ["FF6244"] = "t",
    ["FF6700"] = "n",
    ["FF7F01"] = "t",
    ["FF80FF"] = "sm:80FF00,0000FF,FFE600",
    ["FF911A"] = "t",
    ["FF9D5B"] = "p",
    ["FFBF00"] = "t",
    ["FFC001"] = "n",
    ["FFC6A3"] = "t",
    ["FFC6D9"] = "t",
    ["FFE2C2"] = "p",
    ["FFF4A3"] = "t",
}

return M
end

__modules["temp_table"] = function()
-- Generated by tools/build_temp_table.py from research/filament_profiles.json and matdb.zip.
-- Recommended Core One 0.4 temperatures per brand/line, brand name aliases, and hex -> brand/line.

local M = {}

-- [brand|MATERIAL|line] = {nozzle, first_layer, bed, confidence, label}
M.ROWS = {
    ["amazon|PETG|basic"] = {240, 240, 80, "low", "Amazon Basics PETG"},
    ["amazon|PLA|basic"] = {210, 215, 60, "medium", "Amazon Basics PLA"},
    ["atomic|PETG|basic"] = {240, 240, 85, "low", "Atomic Filament PETG"},
    ["atomic|PLA|basic"] = {215, 220, 60, "low", "Atomic Filament PLA"},
    ["bambu|PETG|hs"] = {245, 245, 75, "medium", "Bambu Lab PETG HF"},
    ["bambu|PLA|basic"] = {215, 220, 60, "medium", "Bambu Lab PLA Basic"},
    ["bambu|PLA|matte"] = {220, 225, 60, "medium", "Bambu Lab PLA Matte"},
    ["bambu|PLA|silk"] = {225, 230, 60, "medium", "Bambu Lab PLA Silk+"},
    ["creality|PLA|hs"] = {215, 220, 60, "medium", "Creality Hyper PLA"},
    ["elegoo|PETG|basic"] = {240, 240, 80, "medium", "Elegoo PETG"},
    ["elegoo|PLA|basic"] = {210, 215, 60, "medium", "Elegoo PLA"},
    ["elegoo|PLA|hs"] = {220, 225, 60, "medium", "Elegoo Rapid PLA+"},
    ["elegoo|PLA|plus"] = {215, 220, 60, "medium", "Elegoo PLA+ (PLA PRO)"},
    ["esun|PETG|basic"] = {240, 240, 80, "medium", "eSUN PETG"},
    ["esun|PLA|basic"] = {215, 220, 60, "low", "eSUN PLA Basic"},
    ["esun|PLA|plus"] = {215, 220, 60, "high", "eSUN PLA+"},
    ["esun|PLA|silk"] = {215, 220, 60, "low", "eSUN eSilk PLA"},
    ["generic|ABS|basic"] = {255, 260, 110, "high", "Generic ABS"},
    ["generic|ASA|basic"] = {260, 260, 110, "high", "Generic ASA"},
    ["generic|PCTG|basic"] = {255, 255, 80, "medium", "Generic PCTG"},
    ["generic|PETG|basic"] = {240, 240, 85, "high", "Generic PETG"},
    ["generic|PLA|basic"] = {215, 220, 60, "high", "Generic PLA"},
    ["generic|PLA|hs"] = {220, 220, 60, "medium", "Generic High Speed PLA"},
    ["generic|PLA|matte"] = {215, 220, 60, "medium", "Generic Matte PLA"},
    ["generic|PLA|plus"] = {215, 220, 60, "medium", "Generic PLA+"},
    ["generic|PLA|silk"] = {220, 225, 60, "medium", "Generic Silk PLA"},
    ["generic|TPU|basic"] = {230, 230, 50, "medium", "Generic TPU 95A"},
    ["hatchbox|PETG|basic"] = {240, 240, 80, "low", "Hatchbox PETG"},
    ["hatchbox|PLA|basic"] = {210, 215, 60, "medium", "Hatchbox PLA"},
    ["inland|PETG|basic"] = {240, 240, 80, "medium", "Inland PETG"},
    ["inland|PETG|plus"] = {240, 240, 85, "low", "Inland PETG+"},
    ["inland|PLA|basic"] = {215, 220, 60, "medium", "Inland PLA Basic"},
    ["inland|PLA|hs"] = {210, 215, 60, "low", "Inland High Speed PLA"},
    ["inland|PLA|matte"] = {215, 220, 60, "low", "Inland Matte PLA"},
    ["inland|PLA|plus"] = {215, 220, 60, "medium", "Inland PLA+"},
    ["inland|PLA|silk"] = {215, 220, 60, "medium", "Inland Silk PLA"},
    ["jayo|PETG|basic"] = {240, 240, 80, "low", "JAYO PETG"},
    ["jayo|PLA|basic"] = {210, 215, 60, "low", "JAYO PLA"},
    ["jayo|PLA|plus"] = {215, 220, 60, "low", "JAYO PLA+"},
    ["jayo|PLA|silk"] = {215, 220, 60, "low", "JAYO Silk PLA"},
    ["matterhackers|PETG|basic"] = {240, 245, 70, "medium", "MatterHackers Build Series PETG"},
    ["matterhackers|PLA|basic"] = {210, 215, 60, "medium", "MatterHackers Build Series PLA"},
    ["overture|PETG|basic"] = {240, 240, 80, "medium", "Overture PETG"},
    ["overture|PLA|basic"] = {215, 220, 60, "medium", "Overture PLA"},
    ["overture|PLA|matte"] = {210, 215, 60, "medium", "Overture Matte PLA"},
    ["overture|PLA|plus"] = {210, 215, 60, "medium", "Overture PLA+ (PLA Pro / Professional)"},
    ["polymaker|PETG|basic"] = {245, 245, 80, "medium", "Polymaker PolyLite PETG"},
    ["polymaker|PLA|basic"] = {215, 220, 60, "medium", "Polymaker PolyLite PLA"},
    ["polymaker|PLA|matte"] = {215, 220, 60, "medium", "Polymaker PolyTerra PLA (now Panchroma Matte)"},
    ["polymaker|PLA|silk"] = {220, 225, 60, "medium", "Polymaker Panchroma Silk PLA (ex-PolyLite Silk)"},
    ["protopasta|PLA|basic"] = {215, 220, 60, "medium", "Protopasta HTPLA / PLA"},
    ["protopasta|PLA|matte"] = {210, 215, 60, "low", "Protopasta Matte Fiber HTPLA"},
    ["prusament|ASA|basic"] = {260, 260, 110, "high", "Prusament ASA"},
    ["prusament|PCTG|basic"] = {255, 255, 80, "low", "Prusament PCTG"},
    ["prusament|PETG|basic"] = {250, 250, 85, "high", "Prusament PETG"},
    ["prusament|PLA|basic"] = {225, 230, 60, "high", "Prusament PLA"},
    ["prusament|PLA|blend"] = {225, 230, 60, "medium", "Prusament PLA Blend"},
    ["prusament|PLA|hs"] = {220, 215, 60, "high", "Prusament PLA High Speed"},
    ["sunlu|PETG|basic"] = {240, 245, 80, "medium", "SUNLU PETG"},
    ["sunlu|PLA|basic"] = {215, 220, 60, "medium", "SUNLU PLA"},
    ["sunlu|PLA|plus"] = {215, 220, 60, "medium", "SUNLU PLA+ 2.0"},
    ["sunlu|PLA|silk"] = {220, 225, 60, "low", "SUNLU Silk PLA (Silk PLA+)"},
}

-- brand key -> aliases (Lua patterns) matched against preset name and vendor
M.ALIASES = {
    inland = {"inland"},
    prusament = {"prusament", "prusa polymers"},
    polymaker = {"polymaker", "polyterra", "polylite", "panchroma"},
    esun = {"esun"},
    elegoo = {"elegoo"},
    sunlu = {"sunlu"},
    overture = {"overture"},
    hatchbox = {"hatchbox"},
    bambu = {"bambu"},
    jayo = {"jayo"},
    creality = {"creality", "hyper pla"},
    amazon = {"amazon"},
    matterhackers = {"matterhackers", "build series"},
    atomic = {"atomic"},
    protopasta = {"protopasta", "proto%-pasta", "htpla"},
}

-- exact slot hex -> brand|MATERIAL|line candidates (only brands with table rows)
M.HEX = {
    ["000000"] = "atomic|ABS|basic;atomic|ASA|basic;atomic|PETG|plus;atomic|PLA|basic;atomic|PLA|hs;bambu|ABS|basic;bambu|ASA|basic;bambu|ASA|matte;bambu|PA12|basic;bambu|PA6|basic;bambu|PC|basic;bambu|PETG|basic;bambu|PETG|hs;bambu|PET|basic;bambu|PLA|basic;bambu|PPA|basic;bambu|PPS|basic;bambu|TPU|basic;bambu|TPU|hs;creality|ABS|basic;creality|PETG|basic;creality|PLA|basic;creality|TPU|basic;elegoo|ASA|basic;elegoo|PC|basic;elegoo|PETG|hs;elegoo|PETG|plus;elegoo|PLA|basic;elegoo|PLA|hs;elegoo|PLA|plus;elegoo|TPU|basic;esun|ABS|basic;esun|ABS|hs;esun|ABS|plus;esun|ASA|plus;esun|PA6|basic;esun|PETG|basic;esun|PETG|hs;esun|PET|basic;esun|PLA|basic;esun|PLA|hs;esun|PLA|matte;esun|PLA|plus;esun|TPE|basic;esun|TPU|basic;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|PLA|basic;hatchbox|PLA|plus;hatchbox|TPU|basic;inland|ABS|basic;inland|PLA|basic;inland|PLA|plus;jayo|PETG|basic;jayo|PLA|matte;jayo|PLA|plus;matterhackers|ABS|basic;matterhackers|ABS|plus;matterhackers|CPE|plus;matterhackers|PA12|basic;matterhackers|PA6|plus;matterhackers|PETG|basic;matterhackers|PETG|plus;matterhackers|PLA|basic;matterhackers|PLA|plus;matterhackers|TPU|basic;matterhackers|TPU|plus;overture|ABS|basic;overture|ASA|basic;overture|PC|basic;overture|PETG|basic;overture|PLA|basic;overture|PLA|hs;overture|PLA|matte;overture|PLA|plus;overture|TPU|basic;overture|TPU|hs;polymaker|ABS|plus;polymaker|ASA|basic;polymaker|PC|basic;polymaker|PETG|basic;polymaker|PET|basic;polymaker|PLA|basic;polymaker|PLA|hs;polymaker|PLA|matte;polymaker|PLA|plus;protopasta|PETG|basic;protopasta|PLA|basic;protopasta|PLA|hs;protopasta|PLA|matte;protopasta|TPE|basic;prusament|PC|basic;prusament|PEI|basic;prusament|PETG|basic;sunlu|ABS|basic;sunlu|ASA|basic;sunlu|PA6|basic;sunlu|PETG|basic;sunlu|PETG|hs;sunlu|PETG|matte;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|matte;sunlu|PLA|plus;sunlu|PLA|silk;sunlu|TPU|basic;sunlu|TPU|hs;sunlu|TPU|silk",
    ["001489"] = "bambu|PETG|basic",
    ["0022FF"] = "atomic|PETG|plus;atomic|PLA|basic;sunlu|PLA|basic",
    ["00239C"] = "esun|PETG|basic",
    ["00272F"] = "polymaker|PLA|plus",
    ["003287"] = "bambu|PETG|hs;polymaker|PETG|basic;polymaker|PLA|hs",
    ["003576"] = "polymaker|ABS|basic;polymaker|ASA|basic",
    ["003776"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["0047BB"] = "bambu|PLA|basic",
    ["0056B8"] = "bambu|PLA|basic",
    ["005D48"] = "prusament|PLA|basic",
    ["005DA4"] = "bambu|PLA|silk;creality|PLA|plus;overture|PLA|matte",
    ["005DAB"] = "polymaker|PC|basic",
    ["0061D5"] = "polymaker|PLA|basic",
    ["006441"] = "prusament|PLA|basic",
    ["0065AA"] = "prusament|PLA|silk",
    ["0066D9"] = "esun|PLA|basic;esun|PLA|silk;overture|PLA|basic;overture|PLA|silk;overture|TPU|basic;polymaker|PLA|basic;sunlu|ASA|basic;sunlu|PLA|basic;sunlu|PLA|plus",
    ["007249"] = "prusament|PETG|basic",
    ["0072CE"] = "bambu|TPU|hs",
    ["007864"] = "esun|PLA|matte",
    ["0078BF"] = "bambu|PLA|matte;hatchbox|TPU|basic;polymaker|PLA|basic;sunlu|ABS|basic",
    ["007ABC"] = "polymaker|PVB|basic",
    ["008059"] = "overture|PLA|basic",
    ["008522"] = "esun|PLA|plus",
    ["0086D6"] = "bambu|PETG|basic;bambu|PLA|basic",
    ["008DC3"] = "polymaker|ASA|basic",
    ["008FBE"] = "prusament|PLA|basic",
    ["0094A4"] = "polymaker|ASA|basic",
    ["0095FF"] = "hatchbox|PLA|plus",
    ["009639"] = "bambu|PETG|basic",
    ["0099B2"] = "esun|PLA|plus",
    ["0099E6"] = "amazon|PLA|silk;creality|PETG|basic;elegoo|PLA|plus;hatchbox|PETG|basic;hatchbox|PLA|basic;matterhackers|PLA|plus;matterhackers|PLA|silk;overture|PLA|basic;overture|TPU|hs;protopasta|PLA|basic;sunlu|PLA|basic",
    ["00A3E0"] = "sunlu|PETG|basic",
    ["00A594"] = "atomic|PLA|basic;atomic|PLA|silk;esun|ABS|plus;inland|ABS|basic;sunlu|ASA|basic;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|plus;sunlu|PLA|silk",
    ["00A5A8"] = "overture|PLA|basic",
    ["00A6A0"] = "bambu|ASA|basic",
    ["00ACD6"] = "prusament|PLA|basic",
    ["00AE42"] = "bambu|PETG|hs;bambu|PLA|basic",
    ["00AED5"] = "prusament|PLA|basic",
    ["00B1B7"] = "bambu|PLA|basic",
    ["00B4BC"] = "atomic|PETG|plus;polymaker|ABS|basic;polymaker|ASA|basic;polymaker|PLA|basic;polymaker|PLA|plus;polymaker|PLA|silk;protopasta|PLA|basic",
    ["00C26B"] = "overture|PLA|basic",
    ["00C389"] = "esun|PLA|plus",
    ["00C456"] = "esun|PLA|hs",
    ["00CC00"] = "atomic|PETG|plus;matterhackers|PETG|basic;matterhackers|PLA|plus;matterhackers|TPU|basic;sunlu|PETG|basic;sunlu|PETG|hs;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|plus;sunlu|TPU|hs",
    ["00CC8C"] = "prusament|PLA|plus",
    ["00E0B4"] = "esun|PLA|hs;overture|PLA|hs",
    ["00F263"] = "polymaker|PLA|basic",
    ["00FA9A"] = "overture|TPU|hs;prusament|ASA|plus;prusament|PC|blend;prusament|PETG|plus",
    ["00FF6F"] = "hatchbox|PLA|basic",
    ["012C61"] = "polymaker|PETG|basic",
    ["013178"] = "polymaker|PLA|basic",
    ["0162A6"] = "polymaker|PLA|plus",
    ["0163A6"] = "polymaker|PLA|matte",
    ["018E63"] = "esun|PETG|hs;jayo|PLA|basic;overture|PLA|silk",
    ["01ACBA"] = "polymaker|ABS|basic;polymaker|TPU|basic",
    ["01E041"] = "atomic|ASA|basic",
    ["0266BB"] = "overture|PLA|basic;polymaker|PLA|plus",
    ["02A76B"] = "elegoo|PLA|plus;hatchbox|PLA|silk",
    ["02CC6C"] = "elegoo|PLA|basic",
    ["033877"] = "overture|PLA|basic;polymaker|PLA|basic",
    ["034638"] = "bambu|PETG|basic",
    ["0353BA"] = "creality|PETG|basic;esun|ABS|hs;esun|PETG|basic;hatchbox|PLA|basic;inland|ABS|basic;jayo|PLA|matte;matterhackers|ABS|plus;matterhackers|PLA|plus;overture|ASA|basic;overture|PLA|hs;overture|TPU|hs;polymaker|ASA|basic;protopasta|PETG|silk;protopasta|PLA|basic;sunlu|PETG|hs",
    ["0378D0"] = "creality|PLA|silk;hatchbox|ABS|basic;inland|PLA|silk;overture|PC|basic;overture|PETG|basic;polymaker|ASA|basic;polymaker|PETG|basic;protopasta|PLA|basic;protopasta|PLA|silk;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|matte",
    ["040403"] = "polymaker|ABS|basic;polymaker|ABS|plus",
    ["041B3D"] = "esun|PLA|plus",
    ["05AF47"] = "polymaker|PLA|basic",
    ["062B4D"] = "inland|PLA|plus;protopasta|PLA|basic",
    ["06924D"] = "esun|PETG|basic;matterhackers|PLA|plus;polymaker|ASA|basic;polymaker|CPE|basic;polymaker|PETG|basic;polymaker|PLA|basic;polymaker|PLA|plus",
    ["06B100"] = "bambu|ABS|basic;creality|PLA|basic;hatchbox|PLA|basic;overture|TPU|basic;sunlu|PLA|plus",
    ["070707"] = "polymaker|PLA|basic",
    ["070908"] = "esun|PETG|basic;polymaker|PETG|basic",
    ["080A0D"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["081B36"] = "polymaker|PETG|basic;polymaker|PLA|basic;polymaker|PLA|silk",
    ["084989"] = "esun|ABS|plus;polymaker|PLA|basic",
    ["089A45"] = "atomic|PLA|basic;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|PLA|basic;hatchbox|TPU|basic;inland|PLA|basic;matterhackers|PLA|plus;overture|PETG|basic;overture|TPU|hs;polymaker|PLA|basic;sunlu|PLA|matte",
    ["08ABFB"] = "esun|PLA|plus;inland|PLA|silk;polymaker|PLA|basic",
    ["08D461"] = "overture|TPU|basic",
    ["09048E"] = "atomic|PETG|plus;overture|PETG|basic;overture|TPU|basic;sunlu|TPU|silk",
    ["090909"] = "elegoo|PLA|matte",
    ["090C23"] = "esun|PLA|hs",
    ["0A2989"] = "bambu|PLA|basic",
    ["0A2CA5"] = "bambu|ABS|basic",
    ["0B6A2F"] = "matterhackers|ABS|plus;matterhackers|PLA|plus;protopasta|PLA|basic",
    ["0BD10B"] = "atomic|PLA|basic",
    ["0C0E0C"] = "polymaker|PLA|plus",
    ["0C2340"] = "bambu|ABS|basic",
    ["0C2388"] = "elegoo|ASA|basic",
    ["0C3B95"] = "bambu|ABS|basic",
    ["0CCF81"] = "elegoo|PLA|basic;overture|PLA|basic;overture|PLA|plus;protopasta|PLA|basic",
    ["0D2441"] = "polymaker|ABS|basic",
    ["0D4B0D"] = "hatchbox|PLA|basic",
    ["0E21AE"] = "atomic|PLA|basic;creality|PETG|basic;elegoo|PLA|basic;elegoo|PLA|hs;elegoo|PLA|plus;esun|PETG|basic;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|PLA|basic;hatchbox|PLA|silk;hatchbox|TPU|basic;matterhackers|ABS|basic;matterhackers|PA12|basic;matterhackers|PETG|basic;matterhackers|PETG|plus;matterhackers|PLA|basic;matterhackers|TPU|basic;overture|ABS|basic;overture|PETG|basic;overture|PLA|plus;polymaker|ASA|basic;polymaker|PETG|basic;sunlu|PETG|basic;sunlu|PLA|plus",
    ["0E69AA"] = "hatchbox|PLA|basic",
    ["0F191F"] = "polymaker|PET|basic",
    ["0F5EA0"] = "polymaker|PLA|basic",
    ["113148"] = "polymaker|PLA|basic",
    ["113B41"] = "polymaker|PLA|hs",
    ["115740"] = "prusament|PETG|basic",
    ["11784F"] = "matterhackers|ABS|basic;matterhackers|PLA|basic",
    ["13484D"] = "polymaker|PLA|basic",
    ["142538"] = "elegoo|PLA|matte",
    ["144F3B"] = "atomic|PLA|basic",
    ["15817B"] = "atomic|PETG|plus;esun|ABS|hs;protopasta|PLA|basic",
    ["161617"] = "polymaker|PLA|basic",
    ["161618"] = "polymaker|PA12|basic;polymaker|PA6|basic;polymaker|PC|basic;polymaker|PETG|basic",
    ["161619"] = "polymaker|PC|basic;polymaker|PLA|basic;polymaker|PLA|hs;polymaker|PVB|basic",
    ["16161A"] = "polymaker|ABS|basic;polymaker|ASA|basic;polymaker|TPU|basic;polymaker|TPU|hs",
    ["16B08E"] = "bambu|PETG|basic",
    ["17161A"] = "inland|ASA|basic;polymaker|ABS|basic;polymaker|ASA|basic",
    ["1729AB"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["178B9F"] = "protopasta|PLA|basic",
    ["181511"] = "prusament|PA11|basic",
    ["181718"] = "polymaker|PETG|basic",
    ["18191B"] = "polymaker|PLA|basic",
    ["183681"] = "matterhackers|ABS|plus",
    ["194C55"] = "prusament|PETG|basic",
    ["1A0076"] = "prusament|TPU|basic",
    ["1AC5FC"] = "esun|PLA|basic;polymaker|PLA|matte",
    ["1ADAFB"] = "elegoo|PLA|plus;esun|PLA|hs;jayo|PETG|basic;matterhackers|ABS|basic;matterhackers|PLA|basic;matterhackers|PLA|plus;sunlu|PETG|basic",
    ["1B3373"] = "esun|PLA|basic;polymaker|ABS|basic;polymaker|ABS|plus",
    ["1B3B99"] = "esun|PETG|basic;polymaker|PETG|basic",
    ["1C393D"] = "esun|PLA|basic;esun|PLA|hs",
    ["1D1991"] = "prusament|PETG|basic",
    ["1D1D1D"] = "atomic|PETG|plus;bambu|PLA|matte;hatchbox|PLA|basic;overture|PLA|matte",
    ["1D7C6A"] = "atomic|PLA|basic;bambu|PLA|basic;elegoo|PLA|silk;esun|PLA|plus;sunlu|ABS|basic",
    ["1E2F5A"] = "bambu|PLA|matte;matterhackers|PLA|plus;polymaker|PETG|basic;protopasta|PLA|basic",
    ["1E3445"] = "polymaker|PLA|basic",
    ["1E5A4F"] = "esun|ABS|basic;esun|PLA|plus;protopasta|PLA|basic;protopasta|PLA|silk",
    ["1F1813"] = "polymaker|PETG|basic",
    ["1F312A"] = "polymaker|PLA|basic",
    ["1F79E5"] = "bambu|PETG|hs",
    ["206233"] = "atomic|PLA|basic;esun|PETG|basic",
    ["2140B4"] = "bambu|ASA|basic",
    ["214327"] = "atomic|PETG|plus",
    ["215966"] = "polymaker|PLA|basic",
    ["217165"] = "atomic|PETG|plus;bambu|PLA|silk;esun|PLA|basic;esun|PLA|hs",
    ["222F2E"] = "prusament|PLA|basic",
    ["223622"] = "polymaker|PETG|basic",
    ["224C5D"] = "atomic|PLA|basic;hatchbox|PETG|basic",
    ["22624F"] = "polymaker|PLA|matte",
    ["232323"] = "bambu|PLA|plus;prusament|TPU|basic",
    ["23668C"] = "atomic|PETG|basic;overture|PLA|basic;protopasta|PLA|basic",
    ["24292A"] = "atomic|PETG|plus;bambu|TPU|basic;prusament|PC|blend",
    ["253F56"] = "overture|PETG|basic",
    ["25C9D0"] = "esun|PLA|plus",
    ["262727"] = "atomic|ABS|basic;prusament|PC|blend",
    ["26272B"] = "atomic|ASA|basic;atomic|PETG|plus;atomic|PLA|basic",
    ["267F67"] = "atomic|PLA|basic",
    ["26A648"] = "elegoo|PETG|hs;overture|ASA|basic",
    ["272E29"] = "prusament|PETG|basic",
    ["274DA0"] = "overture|PLA|basic",
    ["281612"] = "hatchbox|TPU|basic",
    ["282D42"] = "hatchbox|PLA|basic",
    ["283333"] = "esun|PLA|matte",
    ["28334A"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["2842AD"] = "bambu|PLA|basic",
    ["28724F"] = "esun|PLA|hs",
    ["292036"] = "polymaker|PLA|plus",
    ["292824"] = "prusament|ASA|basic",
    ["292929"] = "prusament|PA11|basic;prusament|PLA|hs;prusament|PP|basic;prusament|TPU|basic",
    ["292B2B"] = "prusament|PETG|basic",
    ["2941BD"] = "esun|ASA|plus;overture|PLA|basic;prusament|PVB|basic",
    ["294748"] = "prusament|PLA|basic",
    ["2A3756"] = "polymaker|PLA|hs",
    ["2B3B61"] = "prusament|PETG|basic",
    ["2C3294"] = "atomic|PETG|plus;overture|ASA|basic;polymaker|PLA|plus;protopasta|PLA|basic",
    ["2C3449"] = "polymaker|PLA|basic",
    ["2C45D7"] = "esun|PLA|plus",
    ["2CC9D1"] = "esun|PLA|basic",
    ["2D2B28"] = "bambu|PLA|basic;polymaker|PLA|hs",
    ["2D3449"] = "polymaker|PLA|plus",
    ["2D9E59"] = "polymaker|PLA|hs",
    ["2DCCD3"] = "polymaker|ABS|basic",
    ["2E4462"] = "esun|ABS|basic;polymaker|PLA|matte",
    ["2E5448"] = "esun|PLA|basic",
    ["2E56F1"] = "atomic|ABS|basic;atomic|ASA|basic;atomic|PLA|basic;atomic|PLA|silk;elegoo|PETG|hs;elegoo|PETG|plus;esun|PETG|hs;esun|PLA|basic;esun|PLA|hs;esun|PLA|plus;esun|PLA|silk;esun|TPU|basic;jayo|PETG|basic;jayo|PLA|basic;jayo|PLA|plus;matterhackers|PA6|plus;matterhackers|PETG|plus;matterhackers|PLA|basic;matterhackers|PLA|plus;matterhackers|PLA|silk;matterhackers|TPU|plus;protopasta|PLA|silk;sunlu|PLA|silk;sunlu|TPU|hs",
    ["2E784D"] = "polymaker|ASA|basic",
    ["2F2936"] = "esun|PLA|matte",
    ["2F2E30"] = "polymaker|PLA|basic;polymaker|PLA|matte",
    ["2F3117"] = "polymaker|PLA|basic",
    ["302E2F"] = "polymaker|PETG|basic;polymaker|PET|basic;polymaker|PPS|basic",
    ["302E30"] = "polymaker|PLA|plus",
    ["303635"] = "atomic|PLA|basic;prusament|PETG|matte",
    ["30548E"] = "polymaker|ASA|basic",
    ["312F2F"] = "polymaker|PA6|basic",
    ["314530"] = "polymaker|PLA|basic",
    ["3145AD"] = "polymaker|PLA|hs",
    ["317C2E"] = "atomic|PETG|plus;protopasta|PLA|basic",
    ["31A45F"] = "polymaker|PLA|basic",
    ["321702"] = "hatchbox|PLA|basic",
    ["324485"] = "hatchbox|PLA|matte;overture|PLA|matte",
    ["324585"] = "bambu|PETG|basic",
    ["3292B2"] = "matterhackers|PLA|plus;protopasta|PLA|basic;protopasta|PLA|silk",
    ["32A584"] = "esun|ASA|plus;esun|PETG|basic",
    ["32BC46"] = "polymaker|PLA|matte",
    ["32CABD"] = "polymaker|PLA|basic;polymaker|PLA|hs",
    ["332120"] = "hatchbox|PLA|basic;hatchbox|PLA|plus",
    ["33322D"] = "polymaker|PLA|basic",
    ["334728"] = "prusament|PLA|basic",
    ["338CC7"] = "polymaker|TPU|basic",
    ["33BE67"] = "bambu|ABS|basic",
    ["34695A"] = "atomic|PETG|plus",
    ["346CE3"] = "prusament|PETG|basic",
    ["353533"] = "bambu|PA6|basic",
    ["362111"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["363331"] = "atomic|PETG|plus;prusament|PETG|basic",
    ["363538"] = "polymaker|PLA|silk",
    ["36364A"] = "polymaker|PLA|matte",
    ["363C32"] = "atomic|PETG|plus",
    ["363D40"] = "polymaker|PETG|basic",
    ["36DBE7"] = "atomic|PETG|plus;atomic|PLA|basic;bambu|PLA|basic;esun|ABS|plus;polymaker|PETG|basic;sunlu|PLA|basic",
    ["373737"] = "hatchbox|ABS|basic;hatchbox|PLA|basic",
    ["375680"] = "elegoo|PLA|basic",
    ["38B837"] = "polymaker|PETG|basic",
    ["394658"] = "protopasta|PLA|basic",
    ["39541A"] = "bambu|PETG|hs",
    ["39699E"] = "bambu|PLA|basic",
    ["39B9DB"] = "esun|PLA|basic;overture|PLA|basic;protopasta|PLA|basic;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|PLA|hs",
    ["3A00B9"] = "esun|PLA|hs",
    ["3A0A8C"] = "atomic|PETG|plus;elegoo|PLA|basic",
    ["3B353A"] = "prusament|PETG|basic",
    ["3B3E3F"] = "esun|TPU|basic",
    ["3B3F6B"] = "atomic|PETG|plus;esun|PLA|basic",
    ["3B4468"] = "prusament|ASA|basic",
    ["3B665E"] = "bambu|PLA|basic",
    ["3BC9ED"] = "overture|PLA|basic",
    ["3C474A"] = "prusament|PLA|basic",
    ["3C5415"] = "elegoo|PETG|plus",
    ["3D3E3D"] = "prusament|PETG|basic",
    ["3D441E"] = "polymaker|ABS|basic",
    ["3D9441"] = "jayo|PLA|matte;overture|ABS|basic;overture|ASA|basic;protopasta|PLA|basic",
    ["3E413F"] = "prusament|ASA|basic",
    ["3E4654"] = "elegoo|PC|basic",
    ["3E8CE4"] = "polymaker|PETG|basic",
    ["3F017F"] = "atomic|PLA|basic",
    ["3F4647"] = "prusament|PETG|basic",
    ["3F5443"] = "bambu|PLA|basic",
    ["3F8E43"] = "bambu|PLA|basic",
    ["404720"] = "inland|PLA|plus;overture|PETG|basic;polymaker|PETG|basic",
    ["40B6E4"] = "bambu|PLA|plus;creality|PLA|basic;esun|PLA|hs;jayo|PLA|plus;sunlu|PETG|hs",
    ["40E0D0"] = "overture|PLA|matte",
    ["41A840"] = "creality|PETG|basic;creality|TPU|basic;elegoo|PLA|plus;esun|PETG|basic",
    ["41B6E6"] = "esun|PLA|plus",
    ["424379"] = "bambu|PLA|basic",
    ["43403D"] = "bambu|PLA|basic",
    ["434D43"] = "polymaker|PLA|basic;polymaker|PLA|plus",
    ["444A62"] = "esun|ABS|basic;esun|PETG|basic",
    ["451E14"] = "polymaker|PLA|basic",
    ["462B2E"] = "esun|ABS|basic",
    ["462F32"] = "polymaker|PLA|basic",
    ["46394E"] = "polymaker|ABS|basic;polymaker|ASA|basic",
    ["46DBD1"] = "polymaker|ABS|plus",
    ["46DF55"] = "sunlu|PETG|basic",
    ["473FC9"] = "atomic|ABS|basic",
    ["474648"] = "polymaker|ABS|basic;polymaker|PETG|basic",
    ["475A64"] = "polymaker|PLA|basic",
    ["479161"] = "polymaker|ABS|basic",
    ["480199"] = "atomic|PLA|basic",
    ["482960"] = "bambu|PLA|basic",
    ["483D8B"] = "bambu|PLA|basic",
    ["48474A"] = "polymaker|ASA|basic",
    ["485155"] = "polymaker|PLA|matte",
    ["485259"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["485CC7"] = "esun|PETG|basic",
    ["487BA2"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["488D94"] = "atomic|PETG|plus;atomic|PLA|basic",
    ["489FDF"] = "bambu|ABS|basic",
    ["48B9C2"] = "polymaker|PLA|basic",
    ["4921C1"] = "atomic|PETG|plus;atomic|PLA|basic",
    ["492972"] = "hatchbox|TPU|basic;overture|PETG|basic;polymaker|ASA|basic;polymaker|PETG|basic",
    ["4999C9"] = "esun|PLA|hs;polymaker|PLA|silk",
    ["4ABAC2"] = "polymaker|PLA|basic",
    ["4B2A17"] = "polymaker|PLA|basic",
    ["4B4545"] = "prusament|PLA|basic",
    ["4C241C"] = "bambu|PLA|matte",
    ["4C2D17"] = "prusament|PLA|basic",
    ["4C5051"] = "matterhackers|PETG|plus",
    ["4C5975"] = "creality|ABS|basic;esun|PLA|matte;hatchbox|PETG|basic;hatchbox|PLA|basic",
    ["4C5E46"] = "polymaker|PLA|basic",
    ["4C5F46"] = "polymaker|ASA|basic;polymaker|PLA|basic",
    ["4C645B"] = "esun|PLA|basic",
    ["4CA743"] = "polymaker|PVB|basic",
    ["4CC0C7"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["4CC1CB"] = "polymaker|PLA|silk",
    ["4D2D1C"] = "polymaker|PLA|basic",
    ["4D5054"] = "bambu|PLA|basic",
    ["4D5E70"] = "polymaker|ASA|basic",
    ["4D6383"] = "atomic|PETG|plus;esun|PLA|basic",
    ["4DFF64"] = "elegoo|PLA|basic;elegoo|PLA|hs;hatchbox|ABS|basic;overture|ABS|basic;overture|PLA|basic",
    ["4E5658"] = "polymaker|PLA|basic",
    ["4E742D"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["4E7642"] = "sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|plus",
    ["4F2C1D"] = "bambu|PETG|basic",
    ["4F3638"] = "esun|PLA|matte;hatchbox|PLA|plus",
    ["4F3F24"] = "bambu|PLA|matte",
    ["4F7BBB"] = "sunlu|PLA|basic",
    ["4FA3DE"] = "esun|PETG|basic",
    ["500878"] = "esun|PLA|plus",
    ["50311E"] = "overture|PLA|basic",
    ["503529"] = "atomic|PETG|plus;bambu|PLA|matte;matterhackers|ABS|basic;overture|PLA|matte",
    ["504835"] = "esun|PLA|matte",
    ["505A5D"] = "polymaker|PLA|plus",
    ["50A260"] = "polymaker|ABS|basic;polymaker|ABS|plus",
    ["515151"] = "bambu|PETG|hs",
    ["515234"] = "bambu|PLA|matte",
    ["519F61"] = "hatchbox|TPU|basic;overture|PLA|matte",
    ["51CC00"] = "prusament|PVB|basic",
    ["520B0F"] = "atomic|ABS|basic;atomic|PETG|plus;atomic|PLA|basic",
    ["524F2F"] = "prusament|PLA|basic",
    ["544F4D"] = "prusament|PLA|basic",
    ["545252"] = "prusament|PETG|basic",
    ["545454"] = "bambu|PLA|basic",
    ["545F67"] = "polymaker|PLA|hs",
    ["5472D0"] = "polymaker|PLA|matte",
    ["55331A"] = "atomic|PLA|basic;polymaker|CPE|basic;polymaker|PLA|basic",
    ["55555E"] = "atomic|ABS|basic;atomic|ASA|basic;atomic|PETG|plus;atomic|PLA|basic;protopasta|PLA|basic",
    ["55657C"] = "esun|ABS|hs;esun|PETG|basic;esun|PETG|hs;esun|PLA|plus;matterhackers|PLA|plus",
    ["556D5A"] = "prusament|PETG|basic;prusament|PLA|basic",
    ["55B687"] = "polymaker|PLA|silk",
    ["563B7C"] = "prusament|PLA|basic",
    ["564C6D"] = "polymaker|PLA|hs",
    ["565656"] = "bambu|PETG|basic",
    ["565670"] = "atomic|PETG|plus;atomic|PLA|basic",
    ["575B54"] = "esun|PETG|basic;polymaker|ABS|plus;polymaker|ASA|basic;polymaker|CPE|basic;polymaker|PLA|basic",
    ["582C2F"] = "prusament|PLA|basic",
    ["583061"] = "bambu|PETG|basic;inland|PLA|basic;overture|TPU|hs",
    ["5898DD"] = "bambu|TPU|basic",
    ["58C91B"] = "atomic|ABS|basic;atomic|PETG|plus;esun|ABS|plus;esun|PLA|basic;esun|PLA|plus;esun|PLA|silk;esun|TPU|basic",
    ["594177"] = "bambu|PLA|basic",
    ["595962"] = "bambu|PETG|basic",
    ["5A5E60"] = "bambu|PC|basic;overture|TPU|basic",
    ["5A7D5A"] = "atomic|PLA|silk",
    ["5AEB90"] = "creality|PLA|basic;sunlu|PLA|plus",
    ["5B4C49"] = "sunlu|PLA|basic",
    ["5B6579"] = "bambu|PLA|basic",
    ["5C50E0"] = "atomic|PETG|plus;atomic|PLA|basic;sunlu|PETG|basic",
    ["5C5B59"] = "sunlu|PETG|basic",
    ["5C5E31"] = "polymaker|ASA|basic",
    ["5C7BC1"] = "polymaker|PLA|basic",
    ["5C9748"] = "bambu|PLA|basic",
    ["5D3B32"] = "hatchbox|PLA|basic",
    ["5D4546"] = "esun|PETG|basic;hatchbox|ABS|basic",
    ["5D5E63"] = "polymaker|PLA|basic",
    ["5D989E"] = "polymaker|PLA|matte",
    ["5E1490"] = "atomic|PLA|basic",
    ["5E3834"] = "overture|PLA|basic",
    ["5E43B7"] = "bambu|PLA|basic",
    ["5E4838"] = "bambu|TPU|basic",
    ["5E4940"] = "prusament|PLA|basic",
    ["5E6345"] = "atomic|ABS|basic",
    ["5E84A4"] = "overture|PLA|basic",
    ["5EAB71"] = "polymaker|PLA|plus",
    ["5EBDDB"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["5EC482"] = "polymaker|PLA|hs",
    ["5F4793"] = "polymaker|ASA|basic",
    ["5F5D3D"] = "prusament|PLA|basic",
    ["5F6244"] = "polymaker|PLA|matte",
    ["5F778E"] = "polymaker|PLA|matte",
    ["5FA8C2"] = "polymaker|PLA|basic",
    ["5FBCDD"] = "atomic|PETG|plus;atomic|PLA|basic;overture|PLA|basic",
    ["5FCCB7"] = "polymaker|PLA|basic",
    ["6068B2"] = "esun|PLA|plus",
    ["606935"] = "atomic|PETG|plus;atomic|PLA|basic",
    ["60AB61"] = "overture|PLA|basic;polymaker|PETG|basic",
    ["60AD70"] = "polymaker|PLA|matte",
    ["61583C"] = "polymaker|PLA|basic",
    ["616469"] = "polymaker|ASA|basic;polymaker|CPE|basic;polymaker|PLA|basic;sunlu|PLA|hs",
    ["617512"] = "prusament|ASA|basic",
    ["617FCC"] = "esun|PLA|basic",
    ["6191B4"] = "esun|PLA|plus",
    ["61B0FF"] = "bambu|PETG|basic",
    ["61BBC1"] = "polymaker|PLA|plus",
    ["61BCC3"] = "polymaker|PLA|matte",
    ["61C680"] = "bambu|PLA|matte;overture|PETG|basic;overture|TPU|hs",
    ["624234"] = "polymaker|ASA|basic",
    ["6299DF"] = "creality|ABS|basic;matterhackers|PLA|plus;sunlu|ABS|basic;sunlu|PLA|plus",
    ["62D8CA"] = "esun|PETG|basic",
    ["62E480"] = "matterhackers|TPU|plus;protopasta|PLA|basic",
    ["63646B"] = "bambu|PLA|silk;jayo|PLA|plus;overture|PLA|basic",
    ["63C6A3"] = "atomic|PLA|basic",
    ["63D6D6"] = "sunlu|TPU|silk",
    ["63DBAD"] = "atomic|PETG|plus",
    ["641501"] = "protopasta|PLA|basic",
    ["6447A5"] = "polymaker|PLA|basic",
    ["653525"] = "prusament|PETG|matte",
    ["6545A5"] = "polymaker|ABS|basic",
    ["656D73"] = "prusament|TPU|basic",
    ["663D7E"] = "esun|PETG|basic;protopasta|PLA|basic",
    ["6647A3"] = "polymaker|PLA|basic",
    ["665A28"] = "inland|PLA|basic;polymaker|ASA|basic",
    ["668C80"] = "matterhackers|ABS|basic;matterhackers|PLA|basic",
    ["66C2B6"] = "polymaker|PLA|silk",
    ["6711F2"] = "jayo|PLA|plus;overture|TPU|hs",
    ["674B42"] = "prusament|PLA|basic",
    ["676B6A"] = "polymaker|PLA|silk",
    ["67D8BC"] = "jayo|PLA|plus",
    ["6802BC"] = "elegoo|PLA|plus;matterhackers|ABS|basic;matterhackers|PLA|plus",
    ["684A43"] = "bambu|PLA|basic",
    ["6858A9"] = "polymaker|PLA|matte",
    ["685DF9"] = "esun|PLA|basic",
    ["688197"] = "bambu|PETG|basic",
    ["693721"] = "overture|PLA|basic",
    ["69398E"] = "bambu|PLA|basic",
    ["6947B8"] = "polymaker|PETG|basic",
    ["697272"] = "overture|ABS|basic;overture|PLA|basic;protopasta|PLA|matte",
    ["69A9C2"] = "inland|PLA|basic",
    ["69EE00"] = "overture|PLA|silk",
    ["6A5346"] = "protopasta|PLA|matte",
    ["6A6C6E"] = "elegoo|PETG|hs;esun|PETG|basic;polymaker|PETG|basic;polymaker|PLA|plus;sunlu|PETG|hs;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|matte;sunlu|TPU|hs",
    ["6ADCF7"] = "polymaker|PLA|basic",
    ["6B5F37"] = "hatchbox|TPU|basic",
    ["6C47B2"] = "atomic|PETG|plus;atomic|PLA|basic;elegoo|PLA|basic;esun|ABS|plus;matterhackers|PLA|plus;overture|PLA|basic;polymaker|ASA|basic;polymaker|CPE|basic;polymaker|PLA|basic;protopasta|PLA|silk;sunlu|ASA|basic;sunlu|PLA|basic;sunlu|PLA|plus",
    ["6C5BB1"] = "atomic|PETG|plus;polymaker|PETG|basic;polymaker|PLA|hs;polymaker|PLA|plus",
    ["6C7477"] = "polymaker|PLA|basic",
    ["6C8C59"] = "sunlu|ABS|basic;sunlu|PLA|hs;sunlu|PLA|matte;sunlu|PLA|plus;sunlu|PLA|silk",
    ["6D8DFD"] = "atomic|PLA|basic",
    ["6E4325"] = "inland|PLA|plus;jayo|PLA|plus;matterhackers|ABS|plus;matterhackers|PLA|basic;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|plus",
    ["6E8393"] = "polymaker|PLA|basic",
    ["6E8451"] = "jayo|PLA|basic;jayo|PLA|matte;overture|PLA|matte",
    ["6E88BC"] = "bambu|PLA|basic",
    ["6E9EFF"] = "polymaker|PET|basic",
    ["6F5034"] = "bambu|PLA|basic",
    ["6F727E"] = "elegoo|PLA|hs;elegoo|PLA|plus;jayo|PLA|matte;protopasta|PLA|basic",
    ["6F9AAA"] = "overture|PLA|basic;prusament|PETG|basic",
    ["6FA02D"] = "prusament|PLA|basic",
    ["6FE2D2"] = "polymaker|PLA|basic",
    ["6FEEDB"] = "hatchbox|PLA|basic;hatchbox|TPU|basic;sunlu|PETG|hs",
    ["705939"] = "hatchbox|PLA|basic",
    ["70687D"] = "esun|PETG|matte",
    ["707478"] = "polymaker|PETG|basic",
    ["707674"] = "polymaker|PLA|hs",
    ["70FA00"] = "jayo|PLA|plus;overture|TPU|basic",
    ["7142A3"] = "hatchbox|PETG|basic;matterhackers|PLA|basic;overture|PETG|basic;overture|TPU|basic;protopasta|PLA|basic;sunlu|PLA|plus",
    ["724E3D"] = "protopasta|PLA|silk",
    ["727376"] = "sunlu|ASA|basic;sunlu|PLA|plus",
    ["729EBA"] = "prusament|PLA|basic",
    ["737254"] = "protopasta|PLA|basic",
    ["737282"] = "elegoo|PLA|basic;esun|PETG|basic;esun|PLA|basic;esun|TPU|basic;matterhackers|ABS|basic;matterhackers|ABS|plus;matterhackers|PLA|plus;overture|PLA|basic",
    ["73755E"] = "esun|PLA|basic;esun|PLA|hs",
    ["743063"] = "polymaker|PLA|plus",
    ["748C45"] = "bambu|PETG|basic;matterhackers|PA12|basic",
    ["74CABF"] = "polymaker|PETG|basic",
    ["753E4C"] = "polymaker|PLA|matte",
    ["75483D"] = "prusament|PLA|basic",
    ["757330"] = "polymaker|PLA|hs",
    ["75787B"] = "polymaker|PA6|basic;polymaker|PC|basic;polymaker|PPS|basic",
    ["757D65"] = "esun|PLA|plus",
    ["75AED8"] = "bambu|PA6|basic",
    ["7659B5"] = "overture|PLA|basic;protopasta|PLA|basic",
    ["768EC7"] = "polymaker|PLA|silk",
    ["7701B2"] = "overture|PLA|basic",
    ["771B6B"] = "esun|PLA|basic",
    ["774718"] = "polymaker|PLA|basic",
    ["7769BC"] = "overture|PLA|silk",
    ["777E71"] = "polymaker|PLA|matte",
    ["77D3DD"] = "esun|PLA|hs;polymaker|PVB|basic",
    ["77D730"] = "polymaker|ASA|basic",
    ["77EDD7"] = "bambu|PETG|basic",
    ["77F0A2"] = "polymaker|ABS|basic",
    ["785135"] = "esun|PLA|plus",
    ["786BB0"] = "polymaker|PLA|silk",
    ["7894F2"] = "atomic|PLA|silk;polymaker|PLA|silk",
    ["789D4A"] = "bambu|ABS|basic",
    ["792B36"] = "bambu|PLA|basic;esun|PETG|basic",
    ["795A4D"] = "polymaker|PLA|matte",
    ["797E89"] = "polymaker|PLA|plus",
    ["7A838E"] = "esun|TPU|basic;overture|PETG|basic;polymaker|PLA|basic;protopasta|PLA|basic",
    ["7AC0E9"] = "bambu|PLA|basic",
    ["7B49A2"] = "overture|PLA|basic",
    ["7B4D64"] = "protopasta|PLA|silk",
    ["7B7B7B"] = "prusament|PVB|basic",
    ["7C594A"] = "polymaker|PLA|matte",
    ["7C5C78"] = "polymaker|PLA|matte",
    ["7CE8B1"] = "esun|PLA|hs",
    ["7CEF83"] = "matterhackers|PA6|plus",
    ["7D8EAA"] = "esun|ABS|plus;esun|ASA|plus;overture|ABS|basic",
    ["7DA1AA"] = "polymaker|PVB|basic",
    ["7DD4BE"] = "polymaker|PLA|matte",
    ["7E472A"] = "matterhackers|PLA|plus;polymaker|ASA|basic;polymaker|PLA|plus",
    ["7E5B45"] = "polymaker|PLA|hs",
    ["7EB4E1"] = "bambu|TPU|basic",
    ["7F068C"] = "atomic|PLA|basic",
    ["7F347C"] = "esun|PLA|basic",
    ["7F773A"] = "matterhackers|PLA|silk",
    ["7F865B"] = "polymaker|PLA|silk",
    ["7FE200"] = "atomic|PETG|basic;matterhackers|ABS|basic;matterhackers|ABS|plus;matterhackers|PLA|silk",
    ["80837C"] = "polymaker|TPU|basic",
    ["811762"] = "hatchbox|PLA|basic",
    ["8178C8"] = "matterhackers|ABS|plus",
    ["818184"] = "hatchbox|ABS|basic;hatchbox|PLA|basic;hatchbox|TPU|basic",
    ["818FA0"] = "esun|PETG|matte;inland|PLA|plus",
    ["82E3EC"] = "atomic|PLA|silk;matterhackers|PLA|basic;sunlu|PLA|hs",
    ["83242E"] = "prusament|PLA|basic",
    ["8344B0"] = "bambu|PLA|basic",
    ["83E665"] = "atomic|PLA|basic;elegoo|PLA|plus;esun|PLA|hs;hatchbox|PLA|plus",
    ["845239"] = "hatchbox|TPU|basic",
    ["845CD6"] = "esun|PLA|hs",
    ["847D48"] = "bambu|PLA|basic",
    ["848484"] = "bambu|PLA|plus;elegoo|PETG|plus;inland|PLA|plus",
    ["84D18B"] = "sunlu|PLA|hs",
    ["855261"] = "polymaker|ASA|basic",
    ["857C00"] = "inland|PLA|basic;overture|ASA|basic;polymaker|PLA|basic;polymaker|PLA|plus",
    ["85898B"] = "polymaker|PLA|silk",
    ["85E2DD"] = "elegoo|PLA|matte",
    ["861D2B"] = "hatchbox|TPU|basic;overture|PLA|basic;sunlu|TPU|silk",
    ["863938"] = "protopasta|PLA|basic",
    ["868958"] = "overture|PLA|basic",
    ["875718"] = "bambu|PETG|hs",
    ["876857"] = "esun|PETG|basic",
    ["8846AE"] = "creality|PLA|silk;esun|PLA|basic;hatchbox|PLA|basic",
    ["8873C7"] = "hatchbox|PLA|basic;overture|ABS|basic;protopasta|PLA|basic",
    ["88899D"] = "esun|PLA|hs;inland|PLA|silk;matterhackers|PLA|basic",
    ["888B8D"] = "bambu|PLA|matte",
    ["8894A3"] = "prusament|PLA|silk",
    ["898D8D"] = "bambu|PETG|basic;bambu|TPU|basic;bambu|TPU|hs",
    ["8A2A2B"] = "esun|PLA|plus",
    ["8A2D40"] = "matterhackers|PETG|plus;matterhackers|PLA|plus",
    ["8A68B5"] = "overture|PLA|matte",
    ["8A8C94"] = "polymaker|PLA|matte",
    ["8A8D8F"] = "esun|ABS|hs",
    ["8A8D95"] = "polymaker|PLA|plus",
    ["8A949E"] = "bambu|ABS|basic;bambu|ASA|basic",
    ["8B3A3A"] = "protopasta|PLA|silk",
    ["8B8E96"] = "polymaker|PLA|basic",
    ["8C7354"] = "protopasta|PLA|basic",
    ["8C7547"] = "hatchbox|PLA|basic",
    ["8C8D93"] = "polymaker|ABS|basic",
    ["8C9099"] = "matterhackers|ABS|plus;polymaker|CPE|basic;polymaker|PLA|basic;sunlu|PLA|plus",
    ["8CC6E4"] = "polymaker|PLA|plus",
    ["8D2129"] = "prusament|PLA|basic",
    ["8D352C"] = "polymaker|PLA|plus",
    ["8D65C7"] = "bambu|PLA|silk;hatchbox|PETG|basic;jayo|PLA|plus;overture|ABS|basic;overture|PLA|basic;overture|PLA|plus;sunlu|PETG|basic",
    ["8D8E92"] = "polymaker|ASA|basic",
    ["8E7451"] = "sunlu|PLA|hs",
    ["8E8D71"] = "atomic|ASA|basic;sunlu|PLA|matte",
    ["8E9089"] = "bambu|PLA|basic",
    ["8ED9F9"] = "bambu|PLA|matte;elegoo|PLA|basic;hatchbox|PLA|plus;inland|PLA|basic;jayo|PLA|matte;overture|PLA|basic;overture|PLA|matte",
    ["8EDBEB"] = "polymaker|ABS|basic",
    ["8F685F"] = "atomic|PETG|plus",
    ["8F949B"] = "elegoo|ASA|basic",
    ["906482"] = "overture|PLA|basic",
    ["90755D"] = "polymaker|PLA|basic",
    ["90FF1A"] = "bambu|TPU|basic",
    ["919863"] = "esun|PLA|matte",
    ["91999F"] = "polymaker|PLA|basic",
    ["91A0B6"] = "inland|ABS|basic;overture|PLA|basic;overture|PLA|silk",
    ["926043"] = "bambu|PLA|matte;esun|PLA|hs;overture|ASA|basic;polymaker|PLA|basic",
    ["926E4D"] = "hatchbox|ABS|basic;hatchbox|PLA|basic",
    ["9272C1"] = "polymaker|PLA|plus",
    ["92864F"] = "polymaker|PLA|matte",
    ["935C34"] = "protopasta|PLA|basic",
    ["9381E6"] = "polymaker|PLA|hs",
    ["938E6D"] = "atomic|PETG|plus",
    ["93A683"] = "prusament|PETG|basic",
    ["948902"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["94918D"] = "polymaker|PLA|basic",
    ["949597"] = "elegoo|PLA|plus;esun|ASA|plus",
    ["949A9E"] = "bambu|PLA|matte;elegoo|PLA|basic;overture|PETG|basic;overture|PLA|hs;protopasta|PLA|matte;sunlu|PLA|silk",
    ["94A7B7"] = "overture|ABS|basic;overture|PLA|basic",
    ["94B9C2"] = "polymaker|PLA|basic",
    ["94F1F2"] = "polymaker|PLA|hs",
    ["951E23"] = "bambu|PLA|basic",
    ["9572BF"] = "polymaker|PLA|matte",
    ["95846F"] = "hatchbox|PLA|silk",
    ["95908D"] = "prusament|PETG|basic",
    ["959FA1"] = "creality|PLA|basic;matterhackers|TPU|basic;overture|TPU|hs;polymaker|ASA|basic;polymaker|PLA|hs;polymaker|PLA|plus",
    ["95D05C"] = "protopasta|PLA|basic",
    ["962E31"] = "polymaker|PLA|basic",
    ["966F5C"] = "esun|PLA|basic",
    ["9678C8"] = "polymaker|PLA|basic",
    ["968162"] = "polymaker|PLA|silk",
    ["968D80"] = "prusament|PLA|basic",
    ["96927E"] = "hatchbox|PLA|silk",
    ["969799"] = "elegoo|PLA|matte",
    ["96D8AF"] = "bambu|PLA|basic",
    ["9761B5"] = "sunlu|PLA|matte",
    ["976B62"] = "overture|PLA|basic",
    ["97A014"] = "overture|PLA|basic",
    ["97B2D2"] = "overture|PLA|basic",
    ["98282F"] = "atomic|PETG|plus;atomic|PLA|basic;bambu|PLA|matte;elegoo|PLA|plus;polymaker|PLA|hs",
    ["983B4E"] = "protopasta|PLA|basic",
    ["98FBCB"] = "bambu|PLA|silk;creality|PLA|plus;hatchbox|PLA|silk;hatchbox|TPU|basic",
    ["98FF98"] = "elegoo|PLA|matte",
    ["995F11"] = "bambu|PLA|matte",
    ["999596"] = "prusament|PC|blend",
    ["999AA0"] = "esun|ABS|plus;hatchbox|PETG|basic;polymaker|PETG|basic",
    ["99A45F"] = "overture|PLA|basic",
    ["99F1FF"] = "esun|PLA|matte;hatchbox|PLA|basic;hatchbox|PLA|silk;overture|PLA|basic",
    ["9A6948"] = "elegoo|PLA|matte",
    ["9A8524"] = "prusament|PETG|basic",
    ["9AE0DD"] = "elegoo|PLA|silk;sunlu|PLA|matte",
    ["9AED51"] = "hatchbox|PETG|basic;matterhackers|PLA|basic;protopasta|PLA|basic",
    ["9AEE6C"] = "creality|PLA|plus;inland|PLA|plus",
    ["9AFF00"] = "esun|PLA|silk",
    ["9BB085"] = "prusament|PLA|basic",
    ["9BCBEB"] = "bambu|PLA|silk",
    ["9BE3BF"] = "esun|PLA|matte;prusament|PETG|basic",
    ["9C5949"] = "sunlu|PLA|hs",
    ["9CBF60"] = "esun|PLA|hs",
    ["9CE0EB"] = "esun|PLA|plus",
    ["9D00B1"] = "esun|PLA|hs;inland|PLA|silk",
    ["9D2235"] = "bambu|PLA|basic",
    ["9D432C"] = "bambu|PLA|basic",
    ["9DA6B8"] = "elegoo|PLA|basic",
    ["9DB6D4"] = "esun|PLA|basic",
    ["9EA2A2"] = "bambu|TPU|basic;esun|PETG|basic",
    ["9EB426"] = "prusament|PLA|silk",
    ["9ECB86"] = "overture|PLA|basic",
    ["9EF9FF"] = "hatchbox|PETG|basic",
    ["9F332A"] = "bambu|PETG|basic",
    ["9F563E"] = "elegoo|PETG|hs",
    ["9F9F9F"] = "elegoo|PETG|plus;elegoo|PLA|hs;elegoo|PLA|plus;overture|TPU|basic;polymaker|PLA|basic",
    ["9FA4A8"] = "atomic|PETG|plus",
    ["9FEC41"] = "atomic|PLA|silk;hatchbox|ABS|basic;hatchbox|PLA|silk;overture|PLA|basic;polymaker|ASA|basic",
    ["A000CA"] = "hatchbox|TPU|basic",
    ["A048F2"] = "creality|PLA|plus",
    ["A18D5A"] = "hatchbox|ABS|basic;hatchbox|PLA|plus",
    ["A1F0B9"] = "prusament|PLA|basic",
    ["A1FFAC"] = "bambu|PLA|basic",
    ["A2918D"] = "atomic|PETG|plus;atomic|PLA|basic",
    ["A2AAAD"] = "elegoo|PLA|plus",
    ["A35A4B"] = "protopasta|PLA|matte",
    ["A36D82"] = "polymaker|PLA|matte",
    ["A38496"] = "hatchbox|PLA|matte",
    ["A39382"] = "esun|PLA|matte",
    ["A45B27"] = "elegoo|PLA|hs;elegoo|PLA|silk;overture|PLA|hs",
    ["A47C48"] = "overture|PETG|basic;sunlu|PLA|plus",
    ["A4A09F"] = "prusament|PLA|basic",
    ["A4A0A3"] = "prusament|PLA|basic",
    ["A4D0DF"] = "polymaker|PLA|matte",
    ["A4D3C7"] = "hatchbox|PLA|basic",
    ["A4DBE8"] = "bambu|PLA|basic",
    ["A54830"] = "hatchbox|PETG|basic;hatchbox|TPU|basic",
    ["A54DCF"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["A5A5AC"] = "prusament|PLA|hs",
    ["A66301"] = "polymaker|PLA|plus",
    ["A67865"] = "esun|PETG|matte",
    ["A67DFF"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["A6884C"] = "protopasta|PLA|basic",
    ["A6A9AA"] = "bambu|PLA|basic",
    ["A6DDD3"] = "protopasta|PLA|basic",
    ["A6EC5F"] = "prusament|PETG|basic",
    ["A78403"] = "matterhackers|PLA|plus",
    ["A79565"] = "polymaker|ASA|basic;polymaker|PLA|basic",
    ["A79E82"] = "esun|PLA|silk;polymaker|CPE|basic;polymaker|PLA|basic",
    ["A7AEB2"] = "polymaker|PETG|basic",
    ["A7B853"] = "overture|PLA|matte",
    ["A8714E"] = "esun|PLA|plus",
    ["A8754B"] = "polymaker|PLA|basic",
    ["A8865C"] = "elegoo|PLA|basic",
    ["A88D5D"] = "overture|PLA|basic",
    ["A8B0BD"] = "jayo|PETG|basic;protopasta|PLA|silk",
    ["A99465"] = "polymaker|ASA|basic",
    ["A9A8A0"] = "hatchbox|PLA|basic;hatchbox|PLA|plus;hatchbox|TPU|basic",
    ["A9A9B0"] = "prusament|PLA|basic",
    ["A9ABAF"] = "polymaker|PET|basic",
    ["A9C47F"] = "esun|PETG|matte;esun|PLA|matte;esun|PLA|plus",
    ["A9DFE3"] = "esun|PETG|matte",
    ["AA0101"] = "esun|PLA|plus;matterhackers|PLA|plus;polymaker|PLA|plus",
    ["AA538E"] = "polymaker|PLA|basic;polymaker|PLA|silk",
    ["AA6443"] = "bambu|PLA|basic",
    ["AABCCF"] = "overture|PLA|silk",
    ["AB713E"] = "elegoo|PLA|basic;jayo|PLA|basic;overture|PLA|basic;protopasta|PLA|basic",
    ["AB7449"] = "polymaker|PLA|matte",
    ["AB8C02"] = "polymaker|PLA|matte",
    ["ABACB0"] = "atomic|PETG|plus;atomic|PLA|basic;bambu|PLA|silk;esun|PETG|basic;esun|PETG|hs;esun|PET|basic;esun|PLA|basic;esun|PLA|hs;esun|PLA|plus;inland|ABS|basic;matterhackers|ABS|basic;matterhackers|PETG|basic;matterhackers|PLA|basic;matterhackers|PLA|plus;overture|PLA|basic;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|PLA|plus",
    ["ABD5F3"] = "bambu|PLA|matte;hatchbox|PLA|silk",
    ["AC0200"] = "polymaker|PLA|basic",
    ["ACA078"] = "protopasta|PLA|basic",
    ["ACB1BA"] = "creality|PLA|basic;hatchbox|PLA|silk;sunlu|PLA|hs",
    ["AD0028"] = "protopasta|PLA|basic",
    ["AD2723"] = "polymaker|ABS|plus",
    ["AD4E38"] = "bambu|PLA|basic",
    ["ADB4E6"] = "polymaker|PLA|matte",
    ["ADC4D6"] = "polymaker|ASA|basic",
    ["ADEBB3"] = "hatchbox|ABS|basic;hatchbox|PLA|basic;hatchbox|PLA|plus;hatchbox|PLA|silk",
    ["AE00FF"] = "hatchbox|PLA|plus;jayo|PLA|matte",
    ["AE312A"] = "hatchbox|PETG|basic",
    ["AE6840"] = "esun|PLA|basic;polymaker|PLA|plus",
    ["AE7F69"] = "prusament|PLA|silk",
    ["AE96D4"] = "bambu|PLA|matte;creality|PETG|basic;sunlu|PLA|hs",
    ["AE9D7E"] = "esun|PETG|matte;hatchbox|PLA|basic",
    ["AEDE9C"] = "polymaker|PLA|hs",
    ["AF231C"] = "esun|TPU|basic",
    ["AF6B4C"] = "polymaker|PLA|silk",
    ["AF784D"] = "hatchbox|PETG|basic;hatchbox|PLA|plus",
    ["AFAEAB"] = "atomic|ABS|basic;atomic|PLA|basic;atomic|PLA|hs;bambu|PC|basic",
    ["AFDEB9"] = "overture|PLA|matte",
    ["AFF088"] = "esun|PLA|plus",
    ["B091EF"] = "elegoo|PLA|matte",
    ["B0B0B0"] = "elegoo|PC|basic",
    ["B0BE50"] = "overture|PLA|basic",
    ["B13566"] = "hatchbox|PLA|basic",
    ["B1407F"] = "atomic|PETG|plus",
    ["B14241"] = "polymaker|TPU|hs",
    ["B18ED7"] = "atomic|PLA|basic",
    ["B1B3B3"] = "bambu|PETG|hs",
    ["B1B3C5"] = "polymaker|PETG|basic;polymaker|PLA|plus",
    ["B2B2B2"] = "bambu|PLA|plus",
    ["B2B8B8"] = "matterhackers|ABS|plus;overture|PLA|basic",
    ["B2DEEF"] = "polymaker|PLA|hs",
    ["B33174"] = "bambu|PLA|matte;hatchbox|TPU|basic",
    ["B37B47"] = "elegoo|PLA|plus;prusament|PLA|basic",
    ["B38F6E"] = "bambu|PA6|basic;bambu|PLA|matte",
    ["B39B84"] = "bambu|PLA|basic",
    ["B4F5FE"] = "elegoo|PLA|matte",
    ["B54230"] = "prusament|PETG|basic",
    ["B5522B"] = "polymaker|PLA|hs",
    ["B58971"] = "esun|PETG|matte",
    ["B645A9"] = "esun|PLA|silk;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|PLA|silk;matterhackers|PLA|silk;polymaker|PLA|hs;sunlu|PLA|silk",
    ["B6B9BD"] = "matterhackers|PLA|plus;matterhackers|TPU|plus",
    ["B7293E"] = "overture|PETG|basic;protopasta|PETG|basic",
    ["B78F86"] = "hatchbox|PLA|silk",
    ["B87F6A"] = "prusament|PETG|basic",
    ["B894E2"] = "esun|PETG|basic;protopasta|PLA|basic",
    ["B8ACD6"] = "bambu|PLA|basic",
    ["B8AF99"] = "atomic|PLA|basic;overture|PLA|plus",
    ["B8BAB8"] = "matterhackers|CPE|plus;matterhackers|TPU|plus;sunlu|ABS|basic",
    ["B8CDE9"] = "bambu|PLA|basic",
    ["BA8960"] = "hatchbox|PLA|basic",
    ["BA9594"] = "esun|PLA|silk",
    ["BAC4C4"] = "hatchbox|PLA|matte;overture|PLA|matte;protopasta|PLA|basic",
    ["BB2C2E"] = "elegoo|PLA|matte",
    ["BB2E33"] = "prusament|PETG|basic",
    ["BB6D48"] = "bambu|PLA|matte",
    ["BBADA4"] = "polymaker|PLA|matte",
    ["BBDB4B"] = "hatchbox|ABS|basic;hatchbox|PLA|plus;hatchbox|TPU|basic",
    ["BBE1C6"] = "esun|PETG|matte;esun|PLA|plus",
    ["BC8624"] = "prusament|PLA|silk",
    ["BCBABB"] = "polymaker|PLA|basic",
    ["BCBEBE"] = "polymaker|PLA|basic",
    ["BCBFC2"] = "creality|PETG|basic;overture|PLA|basic",
    ["BCC2C8"] = "polymaker|PLA|silk",
    ["BCD69B"] = "overture|PLA|basic;polymaker|PLA|plus",
    ["BD6200"] = "polymaker|ABS|basic",
    ["BDA096"] = "prusament|PLA|basic",
    ["BDC8C8"] = "overture|ASA|basic;overture|PLA|basic;overture|PLA|plus",
    ["BDD901"] = "polymaker|PLA|basic",
    ["BE2ED6"] = "atomic|PETG|plus",
    ["BE6730"] = "protopasta|PLA|basic",
    ["BECF00"] = "bambu|PLA|basic",
    ["BF1A11"] = "polymaker|PETG|basic",
    ["BF1D2D"] = "bambu|ABS|basic",
    ["BF312E"] = "polymaker|PLA|matte",
    ["BF7473"] = "atomic|PLA|basic;bambu|PLA|silk",
    ["BF8C81"] = "sunlu|PLA|basic",
    ["BF9573"] = "polymaker|PLA|matte",
    ["BF9C87"] = "esun|PLA|matte",
    ["BFCC80"] = "esun|PLA|plus",
    ["BFEB8C"] = "polymaker|PLA|basic",
    ["C00000"] = "hatchbox|PLA|basic;jayo|PLA|plus;overture|TPU|hs",
    ["C00D1E"] = "esun|PLA|basic",
    ["C01616"] = "atomic|PETG|plus;atomic|PLA|basic;creality|PETG|basic;elegoo|PETG|plus;esun|ABS|hs;esun|PLA|hs;matterhackers|TPU|basic;sunlu|PLA|plus",
    ["C06341"] = "creality|PLA|silk;hatchbox|ABS|basic;hatchbox|PLA|silk;overture|PLA|silk;protopasta|PLA|basic",
    ["C06443"] = "polymaker|PLA|matte",
    ["C0C4BB"] = "overture|PLA|basic",
    ["C0FEAB"] = "hatchbox|PLA|basic",
    ["C12E1F"] = "bambu|PLA|basic",
    ["C1443F"] = "polymaker|PLA|silk",
    ["C1BE97"] = "polymaker|PLA|basic",
    ["C20019"] = "prusament|PLA|basic",
    ["C23320"] = "polymaker|PETG|basic",
    ["C2AB72"] = "esun|PLA|basic;polymaker|CPE|basic;polymaker|PLA|basic",
    ["C2B29A"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["C2C2C5"] = "prusament|PLA|basic",
    ["C2EFE8"] = "bambu|TPU|basic",
    ["C36561"] = "overture|PLA|basic",
    ["C37C4F"] = "sunlu|PETG|basic",
    ["C3ADB8"] = "polymaker|PLA|basic",
    ["C3B626"] = "hatchbox|PLA|basic",
    ["C3C199"] = "polymaker|PLA|basic",
    ["C3CCD5"] = "atomic|PETG|plus;bambu|PLA|matte;elegoo|PLA|basic;esun|PLA|basic;matterhackers|PETG|plus",
    ["C49449"] = "polymaker|PLA|silk",
    ["C4CF4C"] = "polymaker|PLA|silk",
    ["C4D100"] = "polymaker|ABS|basic",
    ["C52E79"] = "sunlu|PETG|basic",
    ["C5C5BF"] = "elegoo|PETG|hs;matterhackers|PA6|plus;matterhackers|PLA|plus;protopasta|PLA|basic",
    ["C5C7C4"] = "atomic|PETG|plus;esun|TPU|basic;inland|PLA|basic;overture|PLA|basic",
    ["C5ED48"] = "bambu|PA6|basic",
    ["C63DBA"] = "esun|TPU|basic",
    ["C69581"] = "hatchbox|PLA|basic",
    ["C6C6C6"] = "bambu|ABS|basic",
    ["C6CDD3"] = "polymaker|ABS|basic;polymaker|ABS|plus",
    ["C6F666"] = "matterhackers|PLA|plus",
    ["C7BCF8"] = "matterhackers|PLA|plus",
    ["C80181"] = "atomic|PLA|basic;matterhackers|PLA|basic;matterhackers|PLA|silk;matterhackers|TPU|basic;overture|PETG|basic",
    ["C8102E"] = "bambu|TPU|hs",
    ["C88582"] = "hatchbox|PLA|basic",
    ["C9774B"] = "inland|PLA|silk;matterhackers|PLA|silk;overture|PLA|basic;sunlu|PLA|silk",
    ["C98935"] = "bambu|PLA|matte",
    ["C9A381"] = "bambu|PETG|basic",
    ["C9D0D4"] = "amazon|PLA|silk;creality|PLA|basic;creality|PLA|silk;elegoo|PLA|silk;esun|PLA|silk;inland|PLA|silk;jayo|PLA|plus;matterhackers|PLA|plus;matterhackers|PLA|silk;overture|PLA|basic;polymaker|PLA|hs;protopasta|PLA|basic;sunlu|PLA|silk",
    ["CA4140"] = "polymaker|PLA|basic",
    ["CAAC78"] = "creality|PLA|basic;elegoo|PLA|basic;elegoo|PLA|plus;overture|PLA|basic;overture|PLA|matte;protopasta|PLA|matte;sunlu|PLA|plus",
    ["CACACA"] = "matterhackers|PA12|basic",
    ["CB4726"] = "protopasta|PLA|basic",
    ["CBB0B1"] = "polymaker|PLA|silk",
    ["CC0033"] = "polymaker|PET|basic",
    ["CC00E3"] = "atomic|PLA|basic;jayo|PLA|plus",
    ["CCA482"] = "bambu|PLA|matte",
    ["CCB2A1"] = "inland|PLA|plus",
    ["CCC9C0"] = "prusament|PLA|basic",
    ["CCD3DE"] = "polymaker|PLA|basic;polymaker|PLA|hs",
    ["CCD6E2"] = "overture|PLA|basic;protopasta|PLA|basic",
    ["CD001A"] = "bambu|PETG|basic",
    ["CD7456"] = "polymaker|PLA|basic",
    ["CD9F8B"] = "overture|TPU|hs",
    ["CDEA80"] = "bambu|PETG|hs;bambu|TPU|basic",
    ["CE8D00"] = "atomic|PETG|plus;atomic|PLA|basic;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|TPU|basic;overture|PETG|basic;polymaker|PETG|basic;protopasta|PLA|basic",
    ["CEA629"] = "bambu|PLA|basic",
    ["CEB378"] = "bambu|PLA|matte;overture|PLA|matte",
    ["CEB69C"] = "polymaker|ASA|basic",
    ["CECF45"] = "polymaker|PLA|basic",
    ["CEFF5C"] = "overture|PLA|matte",
    ["CF4042"] = "esun|PLA|basic;jayo|PLA|matte",
    ["CF6076"] = "esun|PLA|matte;polymaker|PLA|silk",
    ["CFCCD6"] = "polymaker|PLA|basic",
    ["D02F37"] = "esun|ABS|plus;esun|PETG|basic;prusament|ASA|basic",
    ["D0B082"] = "polymaker|PLA|hs",
    ["D0D3D4"] = "esun|PETG|matte;esun|PLA|plus",
    ["D0DCAA"] = "hatchbox|PLA|matte",
    ["D0E081"] = "esun|PLA|basic",
    ["D0E68C"] = "bambu|PLA|matte;esun|PLA|hs",
    ["D0FF61"] = "overture|PLA|basic",
    ["D1D3D5"] = "bambu|PLA|basic",
    ["D1D8DF"] = "prusament|PLA|silk",
    ["D21B31"] = "matterhackers|PETG|basic;matterhackers|PETG|plus",
    ["D21B3C"] = "creality|PLA|plus",
    ["D25B96"] = "prusament|PLA|basic",
    ["D2A273"] = "overture|TPU|basic;polymaker|PLA|basic",
    ["D2DEBB"] = "polymaker|PLA|matte",
    ["D32E1A"] = "matterhackers|PA6|plus;overture|ASA|basic;protopasta|PLA|basic",
    ["D33D3D"] = "bambu|PLA|matte;creality|PLA|plus;esun|PLA|basic;inland|PLA|silk;overture|PLA|silk;sunlu|PETG|basic;sunlu|PETG|hs;sunlu|PLA|hs",
    ["D3C6FF"] = "polymaker|PLA|matte",
    ["D3D3D3"] = "prusament|PA11|basic",
    ["D4B6A3"] = "overture|PLA|basic",
    ["D4CEB4"] = "esun|PLA|plus",
    ["D4D1CF"] = "prusament|ASA|basic",
    ["D5D701"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["D60212"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["D61212"] = "elegoo|ASA|basic",
    ["D64487"] = "prusament|PLA|basic",
    ["D6ABFF"] = "bambu|PETG|basic;bambu|TPU|basic;overture|PLA|matte",
    ["D6CCA3"] = "bambu|PLA|matte",
    ["D6D6CD"] = "prusament|ASA|basic",
    ["D6D7D8"] = "esun|PLA|basic",
    ["D7A86A"] = "overture|PLA|basic",
    ["D7CE89"] = "polymaker|PLA|basic",
    ["D7D602"] = "polymaker|PLA|matte",
    ["D7D7D7"] = "prusament|PC|blend",
    ["D7EDE6"] = "hatchbox|PLA|matte;sunlu|PLA|hs",
    ["D82B1C"] = "polymaker|ASA|basic",
    ["D83076"] = "polymaker|ASA|basic",
    ["D84B2E"] = "polymaker|PLA|matte",
    ["D85165"] = "esun|PETG|basic",
    ["D8C094"] = "overture|PLA|basic",
    ["D8D59F"] = "hatchbox|PLA|basic",
    ["D8EEA3"] = "elegoo|PLA|matte",
    ["D90102"] = "polymaker|PLA|basic",
    ["D99773"] = "esun|PLA|hs",
    ["D9D8DE"] = "esun|PETG|basic;esun|PETG|silk;esun|PET|basic;esun|TPU|basic;overture|ABS|basic;overture|ASA|basic;overture|PLA|basic",
    ["D9D9D9"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["D9DAE0"] = "polymaker|PLA|hs",
    ["D9DFE5"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["DA1521"] = "polymaker|PLA|plus",
    ["DA2A1E"] = "polymaker|PC|basic",
    ["DA445A"] = "protopasta|PLA|basic",
    ["DA929F"] = "atomic|PETG|plus",
    ["DA995F"] = "overture|PLA|basic",
    ["DA9F1D"] = "polymaker|PLA|basic",
    ["DAA900"] = "prusament|PLA|silk",
    ["DAC7A0"] = "elegoo|PLA|basic;elegoo|PLA|hs;elegoo|PLA|plus;protopasta|PLA|basic",
    ["DAD5D4"] = "polymaker|PC|basic",
    ["DBBAA5"] = "polymaker|PLA|matte",
    ["DBBBBB"] = "polymaker|PLA|silk",
    ["DBC8B6"] = "bambu|PETG|basic",
    ["DBD5D6"] = "polymaker|TPU|basic",
    ["DBD7D6"] = "polymaker|ASA|basic",
    ["DBD8D1"] = "overture|PLA|matte",
    ["DC5D8C"] = "polymaker|PETG|basic",
    ["DC6E38"] = "polymaker|PLA|basic",
    ["DC7C40"] = "polymaker|PETG|basic",
    ["DC9C43"] = "atomic|PLA|silk",
    ["DCD7D5"] = "polymaker|PC|basic",
    ["DCDAD0"] = "polymaker|PLA|basic",
    ["DD76C0"] = "polymaker|PLA|matte",
    ["DDB95D"] = "amazon|PLA|silk;esun|PLA|basic;protopasta|PLA|basic",
    ["DDCAA9"] = "prusament|PLA|basic",
    ["DDD4CA"] = "hatchbox|PLA|silk;overture|PLA|silk",
    ["DDD6D4"] = "polymaker|PC|basic",
    ["DDD7D3"] = "polymaker|PLA|basic",
    ["DE1619"] = "elegoo|PLA|hs;hatchbox|PLA|plus;overture|ABS|basic",
    ["DE6300"] = "hatchbox|PLA|plus;hatchbox|PLA|silk;sunlu|PETG|hs;sunlu|PLA|plus",
    ["DEDE00"] = "polymaker|PETG|basic",
    ["DEE2DA"] = "prusament|PETG|basic",
    ["DF3303"] = "atomic|PLA|basic;bambu|PLA|silk;creality|TPU|basic;inland|ABS|basic;matterhackers|PLA|plus;sunlu|PLA|plus",
    ["DFBF9F"] = "esun|PLA|matte;hatchbox|PLA|matte",
    ["DFD3C3"] = "polymaker|ABS|basic;polymaker|ASA|basic",
    ["DFDFD3"] = "hatchbox|PLA|basic;matterhackers|ABS|basic;matterhackers|ABS|plus;matterhackers|PLA|basic;polymaker|PLA|basic;protopasta|PLA|hs;prusament|PC|blend",
    ["DFE4E4"] = "polymaker|PLA|silk",
    ["E02928"] = "bambu|ASA|basic",
    ["E03F26"] = "esun|ABS|hs;esun|PLA|hs;esun|PLA|plus;matterhackers|ABS|basic;matterhackers|PA12|basic;matterhackers|PETG|basic;matterhackers|PLA|basic;matterhackers|PLA|plus;sunlu|PLA|basic",
    ["E0493E"] = "esun|PLA|basic;overture|TPU|hs",
    ["E0E0DC"] = "overture|PLA|basic;sunlu|PLA|hs",
    ["E1D3C3"] = "prusament|PLA|basic",
    ["E20010"] = "atomic|ABS|basic;atomic|PETG|plus;atomic|PLA|basic;bambu|PLA|basic;esun|PETG|hs;esun|PLA|silk;matterhackers|ABS|plus;matterhackers|PETG|plus;matterhackers|PLA|plus;matterhackers|PLA|silk;polymaker|ASA|basic;polymaker|PETG|basic;polymaker|PLA|basic;polymaker|PLA|hs;polymaker|PLA|plus;polymaker|PLA|silk;sunlu|ASA|basic;sunlu|PLA|basic;sunlu|TPU|hs",
    ["E23288"] = "atomic|PETG|plus;esun|PLA|basic",
    ["E24749"] = "protopasta|PLA|basic;sunlu|PLA|silk",
    ["E25DC0"] = "esun|PLA|hs",
    ["E2C077"] = "matterhackers|PA12|basic",
    ["E2DEDB"] = "atomic|PLA|basic;creality|PLA|basic;polymaker|PLA|plus",
    ["E2FF4D"] = "overture|TPU|hs",
    ["E31A1F"] = "overture|PLA|basic;overture|TPU|basic",
    ["E34A94"] = "matterhackers|PLA|plus",
    ["E35102"] = "prusament|PLA|basic",
    ["E3B145"] = "inland|PLA|silk;overture|PLA|basic;protopasta|PLA|silk;sunlu|PLA|basic;sunlu|PLA|plus",
    ["E3B899"] = "bambu|PLA|silk",
    ["E3DFD9"] = "prusament|ASA|basic",
    ["E3E0D3"] = "bambu|PLA|matte;esun|PLA|plus;protopasta|PLA|basic;sunlu|PLA|basic;sunlu|PLA|matte;sunlu|PLA|plus;sunlu|TPU|silk",
    ["E4A6E1"] = "esun|PLA|plus",
    ["E4BD68"] = "bambu|PLA|basic",
    ["E4CFBB"] = "esun|PLA|basic",
    ["E4D0B0"] = "polymaker|PLA|matte",
    ["E4E46D"] = "hatchbox|PETG|basic",
    ["E4E7E5"] = "atomic|PETG|plus;atomic|PLA|basic;bambu|PC|basic;bambu|PETG|basic;creality|PETG|basic;elegoo|PETG|hs;elegoo|PLA|basic;elegoo|PLA|plus;inland|TPU|basic;jayo|PLA|basic;matterhackers|CPE|plus;matterhackers|PETG|basic;matterhackers|PETG|plus;polymaker|PETG|basic;polymaker|TPU|hs;protopasta|PETG|basic;protopasta|TPU|basic;prusament|PETG|basic;sunlu|ABS|basic;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|TPU|hs",
    ["E4FF33"] = "atomic|PETG|plus;creality|PLA|basic;overture|PLA|basic;sunlu|PETG|basic;sunlu|PLA|basic",
    ["E53267"] = "overture|PLA|matte",
    ["E5BADF"] = "esun|PETG|matte",
    ["E5DB2E"] = "polymaker|PLA|basic",
    ["E5E0E3"] = "prusament|PETG|basic",
    ["E5E3A9"] = "esun|PLA|matte;esun|PLA|plus",
    ["E60000"] = "elegoo|PLA|plus;inland|PLA|plus;jayo|PETG|basic;jayo|PLA|basic;overture|ASA|basic;overture|PLA|plus;overture|TPU|basic",
    ["E65FE2"] = "overture|TPU|hs",
    ["E69E7A"] = "protopasta|PLA|basic",
    ["E6B535"] = "overture|PLA|basic;overture|TPU|basic",
    ["E6BA83"] = "matterhackers|PLA|basic;sunlu|PLA|basic",
    ["E6DEDE"] = "overture|PLA|matte",
    ["E6EAEF"] = "hatchbox|PETG|basic;overture|PLA|basic",
    ["E71280"] = "overture|PLA|plus",
    ["E72F1D"] = "atomic|PLA|basic;elegoo|PETG|hs;elegoo|PLA|basic;elegoo|PLA|matte;esun|PETG|basic;esun|PETG|hs;overture|PETG|basic;overture|PLA|basic;overture|PLA|matte;overture|PLA|silk;polymaker|ASA|basic;polymaker|CPE|basic;polymaker|PLA|basic;protopasta|PLA|basic;protopasta|PLA|silk",
    ["E7A662"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["E7CEB4"] = "prusament|PETG|matte",
    ["E83100"] = "bambu|ABS|basic",
    ["E87A27"] = "esun|PLA|silk",
    ["E8BEDD"] = "overture|PLA|basic",
    ["E8CA51"] = "prusament|PEI|basic",
    ["E8D9C3"] = "polymaker|PVB|basic",
    ["E8E8E6"] = "atomic|ABS|basic",
    ["E8EBCE"] = "atomic|ABS|basic",
    ["E94B3C"] = "esun|PLA|matte",
    ["E9CB9B"] = "polymaker|CPE|basic",
    ["E9D1C1"] = "hatchbox|PLA|basic",
    ["E9DFD3"] = "polymaker|PA6|basic;polymaker|PVA|basic",
    ["E9E7E4"] = "prusament|PLA|basic",
    ["E9E9E7"] = "esun|ASA|plus;esun|PLA|plus",
    ["EA5E1A"] = "prusament|PC|blend",
    ["EA9E3F"] = "esun|PETG|basic;esun|PLA|silk",
    ["EAADBD"] = "polymaker|PLA|matte",
    ["EABD00"] = "prusament|PLA|basic",
    ["EAD7B8"] = "protopasta|PLA|basic",
    ["EADAC2"] = "elegoo|PETG|hs;esun|PETG|matte;esun|PLA|hs;esun|PLA|matte;esun|PVA|basic;polymaker|PC|basic",
    ["EAECF5"] = "esun|ABS|hs;esun|ABS|plus;esun|PLA|basic;esun|PLA|hs;esun|PLA|plus;overture|PLA|basic;polymaker|PLA|basic;polymaker|PLA|plus;protopasta|PETG|silk;protopasta|PLA|basic",
    ["EB0075"] = "hatchbox|ABS|basic;hatchbox|PLA|basic;polymaker|ASA|basic;polymaker|PETG|basic",
    ["EB3A3A"] = "bambu|PETG|hs",
    ["EB5405"] = "prusament|PETG|basic",
    ["EB6232"] = "polymaker|PLA|silk",
    ["EBD591"] = "polymaker|PVB|basic",
    ["EBE9E4"] = "matterhackers|PA12|basic",
    ["EBECE9"] = "polymaker|ABS|basic;polymaker|ABS|plus",
    ["EBECED"] = "polymaker|PLA|basic",
    ["EBF7FF"] = "inland|PLA|basic;polymaker|CPE|basic;polymaker|PLA|basic",
    ["EBFF57"] = "atomic|PLA|basic;esun|TPU|basic;overture|PLA|basic;protopasta|PLA|basic;sunlu|PLA|matte",
    ["EC0000"] = "hatchbox|PLA|basic;overture|PLA|matte;polymaker|PLA|basic",
    ["EC008C"] = "bambu|PLA|basic",
    ["ECCEA7"] = "overture|PLA|basic;sunlu|PLA|basic",
    ["ECEFED"] = "overture|PLA|hs",
    ["ED0000"] = "bambu|TPU|basic",
    ["ED1536"] = "atomic|PETG|plus;hatchbox|ABS|basic;hatchbox|PLA|basic;hatchbox|TPU|basic;matterhackers|PLA|plus;sunlu|PLA|matte;sunlu|PLA|plus;sunlu|PLA|silk",
    ["ED2F20"] = "polymaker|PLA|basic",
    ["ED2F2E"] = "polymaker|PLA|matte",
    ["ED944D"] = "elegoo|PLA|matte",
    ["EDA900"] = "polymaker|ABS|basic;polymaker|TPU|basic",
    ["EDF0F2"] = "atomic|PLA|basic;matterhackers|PLA|plus;overture|PETG|basic;overture|PLA|basic;protopasta|PLA|basic",
    ["EE474B"] = "polymaker|PLA|matte",
    ["EEC000"] = "polymaker|ASA|basic",
    ["EEC810"] = "polymaker|PLA|silk",
    ["EED1A8"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["EED230"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["EEDC48"] = "polymaker|PLA|basic",
    ["EEE96F"] = "polymaker|PLA|hs",
    ["EEEA44"] = "atomic|ASA|basic;hatchbox|PLA|matte;jayo|PLA|plus;overture|ABS|basic;overture|ASA|basic;overture|PLA|basic",
    ["EEFCE6"] = "prusament|PETG|basic",
    ["EF3340"] = "esun|ABS|plus",
    ["EF6063"] = "polymaker|PLA|hs",
    ["EFD8BE"] = "elegoo|PLA|matte",
    ["EFDC4C"] = "overture|PLA|matte",
    ["EFE8D8"] = "creality|PLA|plus;matterhackers|TPU|basic;sunlu|PLA|hs;sunlu|PLA|plus",
    ["EFECEB"] = "polymaker|PETG|basic",
    ["EFEFEF"] = "esun|PLA|matte;inland|ABS|basic;sunlu|PLA|hs",
    ["F00C00"] = "esun|PLA|plus;matterhackers|PLA|plus;overture|PLA|basic;overture|PLA|hs;sunlu|ABS|basic;sunlu|PETG|basic;sunlu|PLA|basic",
    ["F02F63"] = "polymaker|PLA|basic",
    ["F04B2A"] = "polymaker|PVB|basic",
    ["F04C9A"] = "esun|PLA|plus",
    ["F06E92"] = "atomic|PLA|basic;sunlu|TPU|hs",
    ["F07806"] = "polymaker|PLA|basic",
    ["F092B3"] = "elegoo|PETG|plus;overture|PLA|basic;overture|TPU|hs;protopasta|PLA|basic;sunlu|PLA|silk",
    ["F09A7E"] = "polymaker|PLA|matte",
    ["F09BB5"] = "elegoo|PLA|basic;elegoo|PLA|plus;overture|PLA|basic;polymaker|PETG|basic;polymaker|PLA|plus;sunlu|PETG|basic",
    ["F0AB01"] = "polymaker|PLA|basic",
    ["F0C940"] = "polymaker|PLA|basic;polymaker|PLA|hs",
    ["F0D6BF"] = "prusament|PLA|basic",
    ["F0D6D9"] = "polymaker|PLA|matte",
    ["F0DDC2"] = "hatchbox|PLA|basic;matterhackers|PLA|plus;overture|PLA|matte",
    ["F0EBE5"] = "bambu|PLA|plus;overture|PLA|basic;protopasta|PLA|plus",
    ["F0EBE8"] = "polymaker|ABS|basic;polymaker|TPU|basic;polymaker|TPU|hs",
    ["F0F1A8"] = "bambu|PVA|basic",
    ["F14147"] = "atomic|PETG|plus;atomic|PLA|basic;creality|PLA|basic",
    ["F17231"] = "prusament|PETG|basic",
    ["F17B8F"] = "bambu|PLA|basic",
    ["F1A1AF"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["F1BDC8"] = "esun|PLA|plus",
    ["F1E6B2"] = "polymaker|ASA|basic;sunlu|PA6|basic",
    ["F1E8DD"] = "prusament|PLA|basic",
    ["F1F0EA"] = "polymaker|PLA|basic",
    ["F2306E"] = "esun|PLA|hs;esun|PLA|plus;matterhackers|PLA|plus;polymaker|PLA|basic;polymaker|PLA|plus",
    ["F24574"] = "polymaker|CPE|basic;polymaker|PLA|basic;polymaker|PLA|hs",
    ["F27E81"] = "matterhackers|PLA|plus",
    ["F297DA"] = "esun|PLA|matte;sunlu|PETG|hs;sunlu|PLA|plus",
    ["F2B70A"] = "prusament|PETG|basic",
    ["F2BDD0"] = "esun|PETG|basic;polymaker|PLA|hs",
    ["F2D483"] = "hatchbox|PLA|basic",
    ["F2DCC2"] = "polymaker|PLA|basic",
    ["F2DE00"] = "jayo|PLA|basic",
    ["F2EFE9"] = "esun|ABS|plus;esun|PLA|basic;hatchbox|PETG|basic;inland|ABS|basic;inland|PLA|plus;matterhackers|PLA|plus;matterhackers|TPU|plus;polymaker|PLA|basic;sunlu|ASA|basic",
    ["F2F2F2"] = "prusament|PA11|basic",
    ["F300EA"] = "matterhackers|PLA|plus",
    ["F3442B"] = "polymaker|ABS|basic;polymaker|TPU|basic",
    ["F36201"] = "polymaker|PLA|basic",
    ["F37716"] = "polymaker|ASA|basic",
    ["F3A196"] = "polymaker|PVB|basic",
    ["F3AA01"] = "polymaker|PLA|basic",
    ["F3B400"] = "inland|ABS|basic;polymaker|PETG|basic",
    ["F3C102"] = "matterhackers|PLA|silk;overture|PLA|basic;overture|PLA|matte;polymaker|PLA|plus",
    ["F3C432"] = "polymaker|PLA|matte",
    ["F3CFB2"] = "bambu|TPU|basic",
    ["F3E600"] = "bambu|TPU|hs;esun|PLA|basic",
    ["F3F3F1"] = "polymaker|PLA|basic",
    ["F47D59"] = "sunlu|PLA|hs",
    ["F4A0B1"] = "creality|PETG|basic;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|plus",
    ["F4AC23"] = "esun|PLA|plus;hatchbox|PETG|basic;polymaker|PLA|hs",
    ["F4C131"] = "polymaker|PLA|plus",
    ["F4C76A"] = "polymaker|PLA|basic",
    ["F4E0DC"] = "hatchbox|PLA|plus;hatchbox|TPU|basic",
    ["F4E6CF"] = "esun|PETG|matte",
    ["F4EE2A"] = "bambu|PLA|basic",
    ["F4EEE8"] = "polymaker|PC|basic;polymaker|PVB|basic",
    ["F4EFEB"] = "polymaker|PLA|matte",
    ["F53649"] = "polymaker|ABS|basic;polymaker|ABS|plus",
    ["F54053"] = "hatchbox|PLA|basic;hatchbox|PLA|silk;polymaker|PLA|plus",
    ["F5547C"] = "bambu|PLA|basic",
    ["F55928"] = "prusament|ASA|basic",
    ["F55A74"] = "bambu|PLA|basic",
    ["F5741B"] = "polymaker|PVB|basic",
    ["F57517"] = "polymaker|ABS|basic;polymaker|TPU|basic",
    ["F59144"] = "esun|ABS|plus",
    ["F5B6CD"] = "bambu|PLA|basic",
    ["F5BD00"] = "polymaker|PVB|basic",
    ["F5BEE9"] = "polymaker|PETG|basic",
    ["F5E3AC"] = "bambu|PLA|basic;esun|PLA|matte",
    ["F5E457"] = "hatchbox|PETG|basic;overture|PLA|basic",
    ["F5F0EC"] = "polymaker|PLA|plus",
    ["F5F1DD"] = "bambu|ASA|basic",
    ["F5F5F4"] = "atomic|ASA|basic;atomic|PLA|basic;bambu|PLA|matte;inland|ABS|basic;matterhackers|PLA|plus;overture|PC|basic;overture|PETG|basic;overture|TPU|basic;overture|TPU|hs;polymaker|PLA|matte;polymaker|PLA|plus;sunlu|PLA|basic",
    ["F5F5F5"] = "atomic|PETG|plus;bambu|PC|basic;esun|PETG|basic;esun|PETG|matte;esun|PLA|hs;esun|PLA|plus;esun|TPE|basic;esun|TPU|basic;overture|PLA|basic",
    ["F6162E"] = "polymaker|ABS|basic",
    ["F65C87"] = "esun|PLA|plus",
    ["F67405"] = "atomic|ABS|basic;atomic|PETG|plus;atomic|PLA|basic;esun|ABS|hs;esun|PETG|basic;esun|TPU|basic;inland|ABS|basic;matterhackers|ABS|plus;matterhackers|PA12|basic;matterhackers|TPU|basic;polymaker|CPE|basic;polymaker|PLA|basic;protopasta|PETG|silk;protopasta|PLA|silk;sunlu|ASA|basic;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|TPU|hs",
    ["F67828"] = "esun|PLA|plus",
    ["F6A25C"] = "elegoo|PLA|plus;hatchbox|PLA|silk",
    ["F6B649"] = "polymaker|PLA|basic",
    ["F6BD01"] = "polymaker|PLA|basic",
    ["F6BF8B"] = "polymaker|PLA|matte",
    ["F6C500"] = "bambu|PLA|silk;creality|PLA|silk;elegoo|PLA|silk;esun|PLA|silk;hatchbox|PLA|basic;inland|PLA|plus;matterhackers|PLA|silk",
    ["F6F1EC"] = "esun|ABS|hs",
    ["F6FB38"] = "esun|ABS|plus;prusament|PVB|basic",
    ["F71818"] = "esun|PETG|basic",
    ["F74E02"] = "bambu|PLA|basic",
    ["F78E0E"] = "atomic|ASA|basic",
    ["F79DBC"] = "overture|PETG|basic",
    ["F7CED7"] = "bambu|PLA|basic",
    ["F7D475"] = "polymaker|PLA|matte",
    ["F7E6DE"] = "bambu|PLA|basic",
    ["F7F3F0"] = "bambu|PLA|basic",
    ["F7F6ED"] = "overture|PLA|basic",
    ["F87FB5"] = "esun|PLA|hs;sunlu|PLA|hs;sunlu|PLA|matte",
    ["F88B17"] = "polymaker|PLA|matte",
    ["F8B9A6"] = "bambu|PLA|silk",
    ["F8F8EE"] = "esun|PA6|basic",
    ["F8FAF8"] = "polymaker|PETG|basic",
    ["F8FF6B"] = "polymaker|PETG|basic",
    ["F8FF80"] = "bambu|PLA|basic",
    ["F95E88"] = "sunlu|PLA|basic;sunlu|PLA|plus",
    ["F97429"] = "polymaker|ASA|basic;polymaker|PETG|basic;polymaker|PLA|plus",
    ["F9C1BD"] = "bambu|PETG|basic",
    ["F9DA07"] = "polymaker|PLA|matte",
    ["F9DFB9"] = "bambu|PETG|hs",
    ["F9E069"] = "elegoo|PLA|matte",
    ["F9E352"] = "bambu|PLA|plus;overture|PLA|silk",
    ["F9EF41"] = "bambu|TPU|basic",
    ["F9F3E5"] = "prusament|TPU|basic",
    ["F9F8F6"] = "prusament|PLA|basic",
    ["FA7291"] = "elegoo|PLA|basic",
    ["FA7F1B"] = "hatchbox|PETG|basic",
    ["FA8423"] = "bambu|TPU|basic;hatchbox|PLA|basic;matterhackers|PLA|plus;overture|PLA|basic;protopasta|PLA|basic",
    ["FAD341"] = "polymaker|ABS|plus",
    ["FAD61B"] = "elegoo|PLA|basic;jayo|PLA|plus;protopasta|PLA|basic",
    ["FADB24"] = "bambu|PLA|matte;esun|PLA|plus;hatchbox|ABS|basic",
    ["FADCA4"] = "hatchbox|TPU|basic",
    ["FAFAFA"] = "esun|ASA|plus;esun|PLA|basic;polymaker|PLA|hs",
    ["FB6066"] = "esun|PLA|basic;hatchbox|TPU|basic;inland|PLA|basic;sunlu|PLA|hs",
    ["FBE0B1"] = "bambu|PLA|matte",
    ["FBE200"] = "atomic|PETG|plus;atomic|PLA|basic;bambu|ABS|basic;creality|ABS|basic;creality|PLA|basic;elegoo|PETG|hs;elegoo|PLA|hs;elegoo|PLA|plus;esun|ABS|hs;esun|PETG|basic;esun|PETG|hs;esun|PLA|hs;esun|PLA|silk;hatchbox|PLA|basic;hatchbox|TPU|basic;inland|ABS|basic;inland|PLA|plus;matterhackers|ABS|plus;matterhackers|PETG|basic;matterhackers|PLA|plus;polymaker|PLA|plus;protopasta|PLA|silk;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|PLA|plus;sunlu|PLA|silk",
    ["FBE95C"] = "polymaker|PETG|basic",
    ["FBE9B8"] = "overture|PLA|matte",
    ["FBF942"] = "overture|PLA|basic",
    ["FC496D"] = "overture|PLA|basic;overture|PLA|silk",
    ["FC6D8E"] = "esun|PLA|basic;hatchbox|PETG|basic",
    ["FC8397"] = "elegoo|PLA|silk;inland|PLA|plus",
    ["FCD9E5"] = "prusament|PLA|basic",
    ["FCE575"] = "polymaker|PLA|plus;sunlu|PLA|hs",
    ["FCFF66"] = "overture|PLA|basic",
    ["FD3DB5"] = "overture|PLA|basic;overture|TPU|hs",
    ["FD4E6F"] = "atomic|PLA|basic;hatchbox|PLA|plus",
    ["FD64B3"] = "creality|PLA|plus",
    ["FD9106"] = "esun|PLA|basic;hatchbox|PETG|basic;hatchbox|PLA|basic;hatchbox|PLA|plus;matterhackers|PETG|basic;overture|PLA|basic;polymaker|PLA|plus",
    ["FE00AF"] = "esun|PLA|silk",
    ["FE488B"] = "esun|PLA|matte;esun|TPU|basic",
    ["FE5000"] = "esun|PETG|basic",
    ["FE602B"] = "polymaker|ABS|basic",
    ["FE8E1B"] = "polymaker|PLA|basic",
    ["FE9176"] = "polymaker|PLA|basic",
    ["FE9217"] = "polymaker|PLA|plus",
    ["FE9B42"] = "polymaker|ABS|plus",
    ["FEA853"] = "esun|PLA|plus",
    ["FEAABA"] = "esun|PLA|basic",
    ["FEBE5F"] = "polymaker|PLA|basic",
    ["FEC600"] = "bambu|PLA|basic",
    ["FEC8A4"] = "esun|PLA|plus;sunlu|ABS|basic;sunlu|PETG|basic;sunlu|PLA|basic;sunlu|PLA|plus",
    ["FF0000"] = "prusament|PLA|hs;prusament|TPU|basic",
    ["FF0039"] = "esun|PLA|hs",
    ["FF0066"] = "inland|PLA|plus",
    ["FF00A2"] = "matterhackers|PLA|plus",
    ["FF0505"] = "overture|PLA|basic",
    ["FF2C29"] = "matterhackers|TPU|plus;overture|PLA|basic",
    ["FF351E"] = "bambu|PLA|plus;esun|ASA|plus",
    ["FF3670"] = "polymaker|PLA|basic",
    ["FF36AC"] = "prusament|PLA|silk",
    ["FF4747"] = "polymaker|PLA|hs",
    ["FF4800"] = "bambu|PA6|basic;bambu|PETG|hs",
    ["FF4F4D"] = "polymaker|PLA|basic",
    ["FF520E"] = "inland|ABS|basic",
    ["FF5786"] = "atomic|PLA|basic",
    ["FF5A00"] = "overture|PLA|basic",
    ["FF5F2E"] = "atomic|PETG|plus;atomic|PLA|basic;creality|PLA|basic;hatchbox|ABS|basic;jayo|PLA|plus;matterhackers|PETG|plus;overture|PLA|basic;sunlu|PLA|basic;sunlu|PLA|plus",
    ["FF6600"] = "prusament|PETG|basic;prusament|PLA|hs;prusament|PVB|basic",
    ["FF671F"] = "bambu|PETG|basic",
    ["FF6A13"] = "bambu|ABS|basic;bambu|PLA|basic;polymaker|PLA|hs",
    ["FF7041"] = "prusament|PLA|basic",
    ["FF72B6"] = "atomic|PETG|plus;atomic|PLA|silk;jayo|PLA|matte;matterhackers|ABS|basic;matterhackers|PLA|basic;protopasta|PLA|silk",
    ["FF7800"] = "polymaker|PLA|basic",
    ["FF7A33"] = "hatchbox|ABS|basic;hatchbox|PLA|basic;hatchbox|TPU|basic;matterhackers|PLA|basic;overture|PLA|plus;overture|TPU|basic",
    ["FF7D7A"] = "overture|PLA|basic",
    ["FF8133"] = "esun|PETG|basic;esun|PETG|hs;esun|PLA|hs;matterhackers|PA6|plus;overture|ABS|basic;sunlu|PLA|plus;sunlu|PLA|silk",
    ["FF8400"] = "esun|PLA|plus;sunlu|PLA|plus",
    ["FF854D"] = "bambu|PLA|matte;overture|PETG|basic",
    ["FF8B47"] = "bambu|ABS|basic;hatchbox|PLA|matte;inland|PLA|plus;overture|TPU|hs;sunlu|PLA|matte",
    ["FF8D5C"] = "overture|PLA|basic",
    ["FF8E24"] = "elegoo|PETG|hs;elegoo|PLA|basic;elegoo|PLA|hs;jayo|PLA|matte;matterhackers|ABS|basic;overture|ASA|basic;overture|PLA|basic;protopasta|PLA|basic;sunlu|ABS|basic",
    ["FF9016"] = "bambu|PLA|basic",
    ["FF9100"] = "sunlu|PLA|basic",
    ["FF911A"] = "bambu|PETG|basic",
    ["FF9757"] = "polymaker|PLA|hs",
    ["FF9A14"] = "matterhackers|PLA|basic;overture|PLA|basic;protopasta|PLA|basic",
    ["FF9C66"] = "overture|PLA|basic",
    ["FF9D5B"] = "bambu|PLA|basic",
    ["FFA7C4"] = "polymaker|ABS|basic",
    ["FFAE62"] = "overture|TPU|hs",
    ["FFB031"] = "hatchbox|PLA|plus;hatchbox|TPU|basic;sunlu|PLA|silk",
    ["FFB673"] = "bambu|PLA|basic",
    ["FFBADE"] = "bambu|PLA|matte",
    ["FFBD7F"] = "esun|PETG|matte",
    ["FFBDD1"] = "overture|TPU|basic",
    ["FFC001"] = "polymaker|ABS|basic",
    ["FFC0CB"] = "overture|PLA|basic",
    ["FFC2F4"] = "elegoo|PLA|matte",
    ["FFC72C"] = "bambu|ABS|basic",
    ["FFC8C9"] = "esun|PETG|matte;hatchbox|PLA|silk",
    ["FFC946"] = "overture|PETG|basic;protopasta|PLA|basic",
    ["FFCB47"] = "esun|PETG|basic;matterhackers|PLA|basic;overture|PLA|basic;sunlu|PLA|silk",
    ["FFCCCD"] = "esun|PLA|matte;jayo|PLA|plus;overture|PLA|plus",
    ["FFCE00"] = "bambu|PA6|basic;bambu|PETG|hs",
    ["FFCE02"] = "prusament|PLA|basic",
    ["FFD342"] = "overture|PLA|plus;polymaker|ASA|basic;polymaker|PLA|basic;protopasta|PLA|basic",
    ["FFDE00"] = "prusament|PLA|basic",
    ["FFE0E0"] = "overture|PLA|matte",
    ["FFE0E1"] = "overture|PLA|matte",
    ["FFE357"] = "overture|PLA|basic",
    ["FFE800"] = "polymaker|CPE|basic;polymaker|PLA|basic",
    ["FFE900"] = "esun|PLA|basic",
    ["FFEA4D"] = "polymaker|PLA|hs",
    ["FFF13F"] = "sunlu|PETG|basic;sunlu|PLA|plus",
    ["FFF5B5"] = "esun|PETG|matte",
    ["FFF838"] = "bambu|PETG|basic",
    ["FFFAF2"] = "bambu|ASA|basic",
    ["FFFB00"] = "atomic|ABS|basic;atomic|PETG|plus;esun|ASA|plus;esun|PLA|plus;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|PLA|silk;matterhackers|ABS|basic;matterhackers|PLA|basic;sunlu|PETG|hs;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|plus;sunlu|TPU|hs",
    ["FFFF00"] = "sunlu|PLA|plus",
    ["FFFFFF"] = "amazon|PLA|silk;atomic|PLA|basic;bambu|ABS|basic;bambu|PA6|basic;bambu|PETG|basic;bambu|PETG|hs;bambu|PLA|basic;bambu|PLA|matte;bambu|PLA|silk;bambu|TPU|basic;bambu|TPU|hs;creality|PETG|basic;creality|PLA|basic;creality|PLA|silk;elegoo|ASA|basic;elegoo|PC|basic;elegoo|PETG|hs;elegoo|PETG|plus;elegoo|PLA|basic;elegoo|PLA|hs;elegoo|PLA|matte;elegoo|PLA|plus;elegoo|PLA|silk;elegoo|TPU|basic;esun|ABS|hs;esun|PETG|basic;esun|PETG|hs;esun|PET|basic;esun|PLA|basic;esun|PLA|plus;esun|PLA|silk;hatchbox|ABS|basic;hatchbox|PETG|basic;hatchbox|PLA|basic;hatchbox|PLA|matte;hatchbox|PLA|plus;hatchbox|PLA|silk;hatchbox|TPU|basic;inland|ABS|basic;inland|PLA|plus;inland|PLA|silk;jayo|PETG|basic;jayo|PLA|matte;jayo|PLA|plus;matterhackers|ABS|basic;matterhackers|ABS|plus;matterhackers|CPE|plus;matterhackers|PA6|plus;matterhackers|PETG|basic;matterhackers|PETG|plus;matterhackers|PLA|basic;matterhackers|PLA|plus;matterhackers|PLA|silk;matterhackers|TPU|basic;matterhackers|TPU|plus;overture|ABS|basic;overture|ASA|basic;overture|PC|basic;overture|PLA|basic;overture|PLA|hs;overture|PLA|plus;overture|TPU|basic;overture|TPU|hs;polymaker|ASA|basic;polymaker|PETG|basic;polymaker|PET|basic;protopasta|PETG|basic;protopasta|PLA|basic;protopasta|PLA|hs;protopasta|PLA|matte;protopasta|TPU|basic;prusament|PLA|hs;prusament|PP|basic;prusament|PVB|basic;sunlu|ABS|basic;sunlu|ASA|basic;sunlu|PETG|basic;sunlu|PETG|hs;sunlu|PLA|basic;sunlu|PLA|hs;sunlu|PLA|matte;sunlu|PLA|plus;sunlu|PLA|silk;sunlu|TPU|hs",
}

return M
end

__modules["temps"] = function()
-- Picks a recommended print temperature per MMU slot from the researched brand table:
-- brand from preset name/vendor, else from the exact database colour, else a silk-profile fix.

local tt = load_module("temp_table")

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
end

__modules["baseline"] = function()
-- Built-in purge ladder readings, used when there are none of your own for the printer.
-- Taken on a Core One with MMU3, 0.4 nozzle, PLA in black, white, blue, red and yellow
-- (tools/purge_ladder.py, 100/60/30 % and a 50 % follow-up for black into light colours,
-- December 2026). Changes between close colours of PLA use that reading plus 20 %, other
-- PLA changes are lowered by colour group with one 20 % step of margin, and neither goes
-- below 95 mm3 (src/measured.lua): never the bare reading, as another brand of the same
-- colour can need more than these filaments did.
return {
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, clean = 93.3, margin = 0.0, model = 292.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, clean = 44.3, margin = 0.0, model = 115.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, clean = 95.0, margin = 0.0, model = 316.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, clean = 44.3, margin = 0.0, model = 114.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, clean = 107.6, margin = 0.0, model = 346.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, clean = 44.3, margin = 0.0, model = 120.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, clean = 107.6, margin = 0.0, model = 347.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, clean = 44.3, margin = 0.0, model = 115.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, clean = 107.6, margin = 0.0, model = 344.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, clean = 42.9, margin = 0.0, model = 112.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, clean = 94.1, margin = 0.0, model = 292.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, clean = 95.0, margin = 0.0, model = 316.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, clean = 94.1, margin = 0.0, model = 292.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#0019FF", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, clean = 97.0, margin = 0.0, model = 322.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, clean = 43.0, margin = 0.0, model = 143.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FF0000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, clean = 79.6, margin = 0.0, model = 257.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, clean = 42.9, margin = 0.0, model = 117.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, clean = 162.1, margin = 0.0, model = 314.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#FFFEFE", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, clean = 44.3, margin = 0.0, model = 95.0, date = "2026-12-18"},
    {printer = "COREONEMMU3", purging = 80.0, nozzle = "standard", diameter = 0.4, from = {colour = "#000000", type = "PLA", vendor = "Prusa Polymers"}, to = {colour = "#FFDE00", type = "PLA", vendor = "Prusa Polymers"}, clean = 162.1, margin = 0.0, model = 322.0, date = "2026-12-18"},
}
end

__modules["measured"] = function()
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
M.BASELINE = load_module("baseline")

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
end

__modules["tune"] = function()
-- Builds the per-slot override table for the MMU Auto-Tune print goal: colour and
-- material aware purge, per-brand temperatures and print safeguards.

-- Modules load lazily: the slicer scans every .lua file for an `info` table in a
-- bare engine with no module loader, so loading modules at the top would abort that scan.
local model, db, cindex, temps, measured
local function deps()
    if not model then
        measured = load_module("measured")
        temps = load_module("temps")
        model = load_module("purge_model")
        db = load_module("material_db")
        cindex = load_module("colour_index")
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
end

load_module = function(name)
    if __loaded[name] == nil then __loaded[name] = __modules[name]() end
    return __loaded[name]
end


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
    local tune = load_module("tune")
    local out, report, warnings = tune.build(api.config, tune.auto(opts), {purge = true, tips = true, safeguards = true})
    tune.log("MMU Auto-Tune", report, warnings)
    return out
end
