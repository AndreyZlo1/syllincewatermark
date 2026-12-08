local RunService = game:GetService("RunService")

local NEAR_PROJECT = 90
local VIS_TTL = 0.10
local ARROW_VIS_TTL = 0.20
local VIS_BUDGET = 14
local SLOT_IDLE = 0.3
local INFO_RATE = 0.5
local FLAG_RATE = 0.12
local REF_TAN = math.tan(math.rad(35))

local floor, clamp, sqrt = math.floor, math.clamp, math.sqrt

-- Every target class has its own switches and colors. Box is "Corners", "Full" or "Off".
local DEFAULT_CONFIG = {
    Enabled = true,
    Players = {
        On = true, Dist = 2000, Box = "Corners", Name = true, Distance = true, Health = true,
        Weapons = true, Ammo = true, Gear = false, States = true,
        Visible = Color3.fromRGB(70, 255, 110), Hidden = Color3.fromRGB(255, 64, 64),
    },
    Bots = {
        On = true, Dist = 1200, Box = "Corners", Name = true, Distance = true, Health = true,
        Weapons = true, Ammo = true, Gear = false, States = true,
        Visible = Color3.fromRGB(70, 255, 110), Hidden = Color3.fromRGB(255, 64, 64),
    },
    Zombies = {
        On = true, Dist = 500, Max = 40, Box = "Corners", Name = true, Distance = true, Health = true,
        Weapons = false, Ammo = false, Gear = false, States = true,
        Visible = Color3.fromRGB(70, 255, 110), Hidden = Color3.fromRGB(255, 64, 64),
    },
    ShowAllies = false,
    Captives = true,
    BoxThickness = 2,
    BoxOutline = true,
    BoxFill = false,
    BoxFillAlpha = 0.12,
    CornerSize = 0.3,
    Skeleton = { On = true, Player = true, Npc = false, Zombie = false, MinPx = 10 },
    VisCheck = true,
    DebugSelf = false,
    Arrows = true,
    ArrowFor = { Player = true, Npc = true, Zombie = true },
    ArrowVisibleOnly = true,
    ArrowRange = { Player = 2000, Npc = 1500, Zombie = 200 },
    MaxArrows = 12,
    ArrowRadius = 0.62,
    ArrowSize = 13,
    ArrowGlow = true,
    ArrowGlowPx = 54,
    ArrowOutline = true,
    ArrowDistance = false,
    OutlineMix = 0.75,
    Animate = true,
    ReloadTimer = true,
    Font = 2, TextSize = 13,
    Colors = {
        Neutral = Color3.fromRGB(255, 214, 90),
        Ink = Color3.fromRGB(8, 8, 12),
        TextOutline = Color3.fromRGB(52, 58, 68),
        Paper = Color3.fromRGB(240, 244, 248),
        Dim = Color3.fromRGB(168, 178, 190),
        HpLow = Color3.fromRGB(255, 56, 56), HpMid = Color3.fromRGB(255, 205, 60), HpHigh = Color3.fromRGB(70, 255, 120),
        Trail = Color3.fromRGB(214, 92, 66),
        Equipped = Color3.fromRGB(255, 150, 40), Carried = Color3.fromRGB(190, 205, 225),
        Text = Color3.fromRGB(246, 249, 252), TextDim = Color3.fromRGB(206, 214, 226),
    },
}

local POSE = {
    [0] = { 3.30, 2.70 }, [1] = { 2.05, 2.70 }, [3] = { 4.10, 0.60 }, [5] = { 3.30, 2.70 }, [6] = { 3.30, 2.70 },
    [7] = { 3.30, 2.70 }, [9] = { 3.30, 2.70 },
}
local HORIZONTAL = { [2] = { 0.55, 1.70 }, [4] = { 0.70, 1.20 }, [8] = { 0.70, 1.40 } }
local STATE_ROWS = 10
local RL_SEGMENTS, RL_GRACE, RL_BURST, RL_NO_TRACK = 14, 2.5, 0.45, 12
local ARROW_COLORS = {
    Player = { Color3.fromRGB(255, 84, 84), Color3.fromRGB(255, 160, 150), Color3.fromRGB(255, 50, 60), Color3.fromRGB(255, 228, 222) },
    Npc = { Color3.fromRGB(255, 200, 40), Color3.fromRGB(255, 232, 130), Color3.fromRGB(255, 184, 20), Color3.fromRGB(255, 246, 205) },
    Zombie = { Color3.fromRGB(60, 235, 100), Color3.fromRGB(150, 255, 180), Color3.fromRGB(20, 220, 70), Color3.fromRGB(222, 255, 232) },
}
local ARROW_CLASSES = { "Player", "Npc", "Zombie" }
local ARROW_CLASS_INDEX = { Player = 1, Npc = 2, Zombie = 3 }
local KIND_CLASS = { player = "Player", npc = "Npc", zombie = "Zombie" }
local ZOMBIE_LABEL = { "Zombie Crippled", "Zombie Slow", "Zombie Normal", "Zombie Sprinter" }
local KIT_LABEL = { LongGun = "Rifle", Pistol = "Pistol", Unequipped = "Unarmed" }
local KIT_GROUP = { LongGun = 1, Pistol = 2 }
local POSE_ICON = { [1] = "Crouch", [2] = "Lay", [3] = "Sit", [4] = "Swim", [5] = "Climb", [6] = "Climb", [7] = "Fall", [8] = "Fall", [9] = "Fall" }

local J = {
    head = { "Head", 0 }, neck = { "UpperTorso", 1 }, pelvis = { "LowerTorso", 0 },
    shL = { "LeftUpperArm", 1 }, elL = { "LeftUpperArm", -1 }, wrL = { "LeftLowerArm", -1 }, haL = { "LeftHand", 0 },
    shR = { "RightUpperArm", 1 }, elR = { "RightUpperArm", -1 }, wrR = { "RightLowerArm", -1 }, haR = { "RightHand", 0 },
    hpL = { "LeftUpperLeg", 1 }, knL = { "LeftUpperLeg", -1 }, anL = { "LeftLowerLeg", -1 }, ftL = { "LeftFoot", 0 },
    hpR = { "RightUpperLeg", 1 }, knR = { "RightUpperLeg", -1 }, anR = { "RightLowerLeg", -1 }, ftR = { "RightFoot", 0 },
}
local JOINT_NAMES = {}
for name in J do JOINT_NAMES[#JOINT_NAMES + 1] = name end
local BONES = {
    { "neck", "pelvis" }, { "neck", "shL" }, { "neck", "shR" },
    { "shL", "elL" }, { "elL", "wrL" }, { "wrL", "haL" },
    { "shR", "elR" }, { "elR", "wrR" }, { "wrR", "haR" },
    { "pelvis", "hpL" }, { "hpL", "knL" }, { "knL", "anL" }, { "anL", "ftL" },
    { "pelvis", "hpR" }, { "hpR", "knR" }, { "knR", "anR" }, { "anR", "ftR" },
}
local HEAD_SIDES = 14
local HEAD_LINES = HEAD_SIDES + 1
local SIN, COS = {}, {}
for i = 0, HEAD_SIDES do SIN[i] = math.sin(i / HEAD_SIDES * math.pi * 2) COS[i] = math.cos(i / HEAD_SIDES * math.pi * 2) end

local function merge(into, from)
    for k, v in from do
        if type(v) == "table" and type(into[k]) == "table" then merge(into[k], v) else into[k] = v end
    end
    return into
end
local function deepCopy(t)
    local out = {}
    for k, v in t do out[k] = type(v) == "table" and deepCopy(v) or v end
    return out
end

local prettyCache = {}
local function pretty(raw)
    if type(raw) ~= "string" then return nil end
    local hit = prettyCache[raw]
    if hit then return hit end
    local s = string.match(raw, "([^_]+)$") or raw
    prettyCache[raw] = s
    return s
end
local gunCache = {}
local function gunName(raw)
    local hit = gunCache[raw]
    if hit then return hit end
    local words = {}
    for w in string.gmatch(raw, "%S+") do
        if not string.match(w, "^%d+%.%d+$") and w ~= "Tactical" then words[#words + 1] = w end
    end
    local s = #words > 0 and table.concat(words, " ") or raw
    gunCache[raw] = s
    return s
end

local bracketCache = {}
local function bracketed(name)
    local hit = bracketCache[name]
    if not hit then hit = "[" .. name .. "]" bracketCache[name] = hit end
    return hit
end

local function factory(core, opts)
    opts = opts or {}
    local icons, glowImages = opts.Icons, opts.Glow
    local clock = opts.Clock or os.clock
    assert(type(icons) == "table", "[esp] opts.Icons is required (nextgen/esp/icons.lua)")
    assert(type(glowImages) == "table" and glowImages.Player and glowImages.Npc and glowImages.Zombie, "[esp] opts.Glow needs Player/Npc/Zombie (nextgen/esp/glow.lua)")
    assert(crypt and crypt.base64decode, "[esp] crypt.base64decode is required")

    local cfg = merge(deepCopy(DEFAULT_CONFIG), opts.Config or {})
    local C = cfg.Colors
    local font = opts.Font or cfg.Font
    local TS = cfg.TextSize

    local esp, scope = {}, nil
    local slots, freeSlots = {}, {}
    local states = setmetatable({}, { __mode = "k" })
    local stats = { rigMs = 0, drawMs = 0, scanMs = 0, kb = 0, frames = 0, ms = 0, worstMs = 0, boxes = 0, arrows = 0, skeletons = 0, rays = 0, drawings = 0, scanned = 0 }

    local D = core.Draw.new({ Font = font, TextSize = TS, OutlineColor = C.TextOutline })
    local wrap, show, hide, setColor = D.wrap, D.show, D.hide, D.setColor
    local line, rect, text, tri, circle = D.line, D.rect, D.text, D.tri, D.circle
    local newLine, newRect, newText, newTri, newCircle = D.newLine, D.newRect, D.newText, D.newTri, D.newCircle
    local outlineOf = {}
    local function outlineFor(col)
        local o = outlineOf[col]
        if not o then o = col:Lerp(C.Ink, cfg.OutlineMix) outlineOf[col] = o end
        return o
    end
    local function textO(w, str, x, y, col, a, size, outline)
        if w.c.oc ~= outline then w.raw.OutlineColor = outline w.c.oc = outline end
        text(w, str, x, y, col, a, size)
    end

    local iconPool = {}
    local function icon(name, tier, x, y, a)
        local byTier = iconPool[name]
        if not byTier then byTier = {} iconPool[name] = byTier end
        local pool = byTier[tier]
        if not pool then
            local set = icons[name]
            if not set then return end
            pool = { used = 0, shown = 0, bytes = crypt.base64decode(set[tier]) }
            byTier[tier] = pool
        end
        local n = pool.used + 1
        pool.used = n
        local w = pool[n]
        if not w then
            w = wrap("Image", 9000)
            w.raw.Data = pool.bytes
            w.raw.Size = Vector2.new(tier, tier)
            pool[n] = w
        end
        local c = w.c
        if c.ix ~= x or c.iy ~= y then w.raw.Position = Vector2.new(x, y) c.ix, c.iy = x, y end
        if c.ia ~= a then w.raw.Transparency = a c.ia = a end
        show(w)
    end
    local function iconFlush()
        for _, byTier in iconPool do
            for _, pool in byTier do
                for i = pool.used + 1, pool.shown do hide(pool[i]) end
                pool.shown, pool.used = pool.used, 0
            end
        end
    end

    local CORNER = { { 0, 0, 1, 1 }, { 1, 0, -1, 1 }, { 0, 1, 1, -1 }, { 1, 1, -1, -1 } }
    local SEGMENTS = 8
    local WLINES, GLINES = 4, 3

    local slotCount = 0
    local Z_STRIDE = 256
    local function newSlot()
        slotCount += 1
        local zb = slotCount * Z_STRIDE
        local s = { bed = {}, core = {}, hpSeg = {}, wt = {}, gt = {}, used = false, zb = zb, fill = newRect(zb) }
        for i = 1, 12 do s.bed[i] = newLine(zb + i) end
        for i = 1, 12 do s.core[i] = newLine(zb + 12 + i) end
        s.hpOutline, s.hpTrail = newRect(zb + 30), newRect(zb + 31)
        for i = 1, SEGMENTS do s.hpSeg[i] = newRect(zb + 31 + i) end
        s.name, s.dist, s.hpNum = newText(zb + 100), newText(zb + 101), newText(zb + 104)
        for i = 1, WLINES do s.wt[i] = newText(zb + 110 + i) end
        for i = 1, GLINES do s.gt[i] = newText(zb + 130 + i) end
        return s
    end
    local function hideSkeleton(s)
        if s.skel then for i = 1, #s.skel do hide(s.skel[i]) end end
        if s.head then for i = 1, #s.head do hide(s.head[i]) end end
    end
    local function hideBox(s)
        for i = 1, 12 do hide(s.bed[i]) hide(s.core[i]) end
        hide(s.fill)
    end
    local function hideReload(s)
        local rl = s.rl
        if not rl or not s.rlOn then return end
        s.rlOn = false
        hide(rl.base) hide(rl.burst) hide(rl.txt)
        for i = 1, RL_SEGMENTS do hide(rl.arc[i]) end
    end
    local function hideSlot(s)
        hideBox(s)
        hideReload(s)
        hide(s.name) hide(s.dist) hide(s.hpNum) hide(s.hpOutline) hide(s.hpTrail)
        for i = 1, SEGMENTS do hide(s.hpSeg[i]) end
        for i = 1, WLINES do hide(s.wt[i]) end
        for i = 1, GLINES do hide(s.gt[i]) end
        hideSkeleton(s)
        s.used = false
    end
    local function acquire(actor)
        local s = table.remove(freeSlots) or newSlot()
        slots[actor] = s
        return s
    end
    local function release(actor)
        local s = slots[actor]
        if not s then return end
        slots[actor] = nil
        hideSlot(s)
        freeSlots[#freeSlots + 1] = s
    end

    local function stateOf(actor, now)
        local st = states[actor]
        if not st then
            local hp0 = core.Actors:Hp(actor) or 100
            st = { born = now, relAt = -1, visAt = -1, infoAt = -1, flagAt = -1, visible = true, hp = hp0, trail = clamp(hp0 / 100, 0, 1),
                hitAt = -9, seen = now, rig = false, loadout = {}, weapons = {}, nWeapons = 0, nw = 0, gear = {}, nGear = 0, gearOut = {}, flags = {}, compact = false,
                dn = -1, ds = "", hn = -1, hs = "" }
            states[actor] = st
        end
        return st
    end
    local function relationOf(actor, st, now)
        if now - st.relAt >= 0.5 then
            st.relAt = now
            st.rel = core.Actors:Relation(actor)
            st.isPlayer = actor.Owner ~= nil
            st.cls = KIND_CLASS[core.Actors:Kind(actor)] or "Npc"
            st.team = core.Actors:Team(actor)
        end
        return st.rel
    end

    local function kitOf(actor) return core.Actors:Kit(actor) end

    local function pushWeapon(st, txt, col, eq)
        local n = st.nw + 1
        st.nw = n
        local r = st.weapons[n]
        if not r then r = { txt = false, col = col, eq = eq, base = false, ammoN = -1, full = "" } st.weapons[n] = r end
        r.txt, r.col, r.eq = txt, col, eq
    end
    local function pushGear(st, ic, raw)
        local p = pretty(raw)
        if not p then return end
        local n = st.nGear + 1
        st.nGear = n
        local r = st.gear[n]
        if not r then r = {} st.gear[n] = r end
        r.icon, r.txt = ic, p
    end

    -- only the data the class actually displays is gathered
    local function refreshInfo(actor, st, grp, now)
        st.infoAt = now
        st.nw = 0
        if st.isPlayer then
            if grp.Weapons then
                local list = core.Actors:Loadout(actor, st.loadout)
                for i = 1, #list do
                    local e = list[i]
                    if e.equipped then pushWeapon(st, bracketed(gunName(e.name)), C.Equipped, true) end
                end
                for i = 1, #list do
                    local e = list[i]
                    if not e.equipped then pushWeapon(st, gunName(e.name), C.Carried, false) end
                end
            end
            if grp.States then
                local client = core.Actors:GetClient(actor.Owner)
                st.talking = client ~= nil and client.Transmitting == true
            end
        else
            if grp.Weapons then
                local kit = kitOf(actor)
                local group = KIT_GROUP[kit]
                local label = KIT_LABEL[kit] or kit or "?"
                pushWeapon(st, group and bracketed(label) or label, group and C.Equipped or C.Carried, group ~= nil)
            end
            st.talking = false
        end
        for i = st.nw + 1, st.nWeapons do st.weapons[i].txt = false end
        st.nWeapons = st.nw
        st.nGear = 0
        if grp.Gear then
            local g = core.Actors:Gear(actor, st.gearOut)
            pushGear(st, "Armor", g.Vest) pushGear(st, "Helmet", g.Helmet) pushGear(st, "Pack", g.Backpack)
            st.nvg = g.NVG
        else
            st.nvg = actor.Helmet ~= nil and type(actor.Helmet) == "table" and actor.Helmet.NVGActive == true
        end
    end

    local corner8 = {}
    for i = 0, 7 do corner8[i + 1] = { (i % 2 == 0) and -1 or 1, (i // 2 % 2 == 0) and -1 or 1, (i // 4 == 0) and -1 or 1 } end

    local project = core.View.Project
    local tan, rad = math.tan, math.rad
    local camUp = Vector3.yAxis

    local function screenBox(actor)
        local cf = actor.CFrame
        local pos = cf.Position
        local lying = HORIZONTAL[actor.HeightState]
        if lying then
            local hh, hl = lying[1], lying[2]
            local look = cf.LookVector
            local fx, fz = look.X, look.Z
            local m = sqrt(fx * fx + fz * fz)
            if m < 0.05 then fx, fz, m = 0, -1, 1 end
            look = Vector3.new(fx / m, 0, fz / m)
            local right = Vector3.new(-look.Z, 0, look.X)
            local centre = pos + Vector3.new(0, -1.2, 0)
            local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
            for i = 1, 8 do
                local k = corner8[i]
                local x, y, z = project(centre + right * (k[1] * 0.8) + Vector3.new(0, k[2] * hh, 0) + look * (k[3] * hl))
                if z <= 0 then return nil end
                if x < minX then minX = x end
                if x > maxX then maxX = x end
                if y < minY then minY = y end
                if y > maxY then maxY = y end
            end
            return minX, minY, maxX, maxY
        end
        local ext = POSE[actor.HeightState] or POSE[0]
        local tx, ty, tz = project(pos + Vector3.new(0, ext[1], 0))
        local _, by, bz = project(pos - Vector3.new(0, ext[2], 0))
        if tz <= 0 or bz <= 0 then return nil end
        local h = math.max(by - ty, 2)
        local w = h * 0.56
        return tx - w * 0.5, ty, tx + w * 0.5, ty + h
    end

    local visOn = cfg.VisCheck and core.Visibility.Init()
    local function lineOfSight(origin, actor)
        local pos = actor.Position
        local lying = HORIZONTAL[actor.HeightState]
        local ext = POSE[actor.HeightState] or POSE[0]
        stats.rays += 1
        if core.Visibility.Reach(origin, pos + Vector3.new(0, lying and -1.2 or (ext[1] - 0.9), 0)) then return true end
        stats.rays += 1
        return core.Visibility.Reach(origin, pos + Vector3.new(0, lying and -1.2 or ext[1] * 0.25, 0))
    end

    local vis = { n = 0, a = {}, d = {}, box = {} }
    local arrows = { n = 0, a = {}, d = {} }
    local zlist = { n = 0, a = {}, d = {} }
    local arrowPool, arrowShown, arrowUsed = {}, {}, {}
    for _, cls in ARROW_CLASSES do arrowPool[cls], arrowShown[cls], arrowUsed[cls] = {}, 0, 0 end

    local function insertSorted(list, cap, actor, dist)
        local n = list.n
        if n == cap and dist >= list.d[n] then return end
        if n < cap then n += 1 end
        local at = n
        while at > 1 and list.d[at - 1] > dist do
            list.a[at], list.d[at] = list.a[at - 1], list.d[at - 1]
            at -= 1
        end
        list.a[at], list.d[at] = actor, dist
        list.n = n
    end
    local function colorFor(rel, st)
        if rel == "neutral" then return C.Neutral end
        return st.visible and st.grp.Visible or st.grp.Hidden
    end
    local HP_STEPS = 32
    local hpLut = {}
    for i = 0, HP_STEPS do
        local f = i / HP_STEPS
        hpLut[i] = f < 0.5 and C.HpLow:Lerp(C.HpMid, f * 2) or C.HpMid:Lerp(C.HpHigh, (f - 0.5) * 2)
    end
    local function hpColor(f) return hpLut[floor(f * HP_STEPS + 0.5)] end

    local function seg(s, i, x1, y1, x2, y2, color, thick, alpha, bed)
        if bed then line(s.bed[i], x1, y1, x2, y2, C.Ink, thick + 2.2, alpha * 0.55) else hide(s.bed[i]) end
        line(s.core[i], x1, y1, x2, y2, color, thick, alpha)
        return i + 1
    end
    local function drawFull(s, minX, minY, maxX, maxY, color, thick, alpha, bed)
        local i = seg(s, 1, minX, minY, maxX, minY, color, thick, alpha, bed)
        i = seg(s, i, maxX, minY, maxX, maxY, color, thick, alpha, bed)
        i = seg(s, i, maxX, maxY, minX, maxY, color, thick, alpha, bed)
        i = seg(s, i, minX, maxY, minX, minY, color, thick, alpha, bed)
        for k = i, 12 do hide(s.bed[k]) hide(s.core[k]) end
    end
    local function drawBrackets(s, minX, minY, maxX, maxY, color, thick, alpha, size, chamfer, bed)
        local w, h = maxX - minX, maxY - minY
        local arm = math.min(clamp(math.min(w, h) * size, 3, 34), w * 0.5, h * 0.5)
        local ch = chamfer and clamp(math.min(w, h) * 0.12, 2, 7) or 0
        local i = 1
        for c = 1, 4 do
            local d = CORNER[c]
            local x0, y0 = d[1] == 0 and minX or maxX, d[2] == 0 and minY or maxY
            local dx, dy = d[3], d[4]
            if chamfer then
                i = seg(s, i, x0 + dx * arm, y0, x0 + dx * ch, y0, color, thick, alpha, bed)
                i = seg(s, i, x0 + dx * ch, y0, x0, y0 + dy * ch, color, thick, alpha, bed)
                i = seg(s, i, x0, y0 + dy * ch, x0, y0 + dy * arm, color, thick, alpha, bed)
            else
                i = seg(s, i, x0 + dx * arm, y0, x0, y0, color, thick, alpha, bed)
                i = seg(s, i, x0, y0, x0, y0 + dy * arm, color, thick, alpha, bed)
            end
        end
        for k = i, 12 do hide(s.bed[k]) hide(s.core[k]) end
    end

    local cfCache, partCache, upCache = {}, {}, {}
    local halfSize = setmetatable({}, { __mode = "k" })
    local jx, jy = {}, {}
    local rbMinX, rbMinY, rbMaxX, rbMaxY, headPr = 0, 0, 0, 0, 2
    local function rigProject(actor, pos)
        local parts = actor.Parts
        local headPart = parts and parts.Head
        if not headPart then return false end
        local headCf = headPart.CFrame
        if (headCf.Position - pos).Magnitude > 7 then return false end
        table.clear(cfCache) table.clear(partCache) table.clear(upCache)
        cfCache.Head, partCache.Head = headCf, headPart
        local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
        for i = 1, #JOINT_NAMES do
            local name = JOINT_NAMES[i]
            local j = J[name]
            local pn = j[1]
            local cf = cfCache[pn]
            if cf == nil then
                local part = parts[pn]
                cf = part and part.CFrame or false
                cfCache[pn], partCache[pn] = cf, part
            end
            local x, y
            if cf then
                local p = cf.Position
                local k = j[2]
                if k ~= 0 then
                    local up = upCache[pn]
                    if not up then up = cf.UpVector upCache[pn] = up end
                    local part = partCache[pn]
                    local half = halfSize[part]
                    if not half then half = part.Size.Y * 0.5 halfSize[part] = half end
                    p += up * (half * k)
                end
                local z
                x, y, z = project(p)
                if z <= 0 then x, y = nil, nil end
            end
            jx[name], jy[name] = x, y
            if x then
                if x < minX then minX = x end
                if x > maxX then maxX = x end
                if y < minY then minY = y end
                if y > maxY then maxY = y end
            end
        end
        local hx, hy = jx.head, jy.head
        if not hx or minX == math.huge then return false end
        local half = halfSize[headPart]
        if not half then half = headPart.Size.Y * 0.5 halfSize[headPart] = half end
        local _, topY = project(headCf.Position + camUp * half)
        headPr = math.max(math.abs(topY - hy), 2)
        if hy - headPr < minY then minY = hy - headPr end
        rbMinX, rbMaxX = minX - headPr * 0.7 - 2, maxX + headPr * 0.7 + 2
        rbMinY, rbMaxY = minY - headPr * 0.25 - 2, maxY + headPr * 0.45 + 2
        return true
    end

    local function drawSkeleton(s, color, alpha)
        if not s.skel then
            s.skel, s.head = {}, {}
            for i = 1, #BONES do s.skel[i] = newLine(s.zb + 59 + i) end
            for i = 1, HEAD_LINES do s.head[i] = newLine(s.zb + 59 + #BONES + i) end
        end
        for i = 1, #BONES do
            local b = BONES[i]
            local ax, ay, cx, cy = jx[b[1]], jy[b[1]], jx[b[2]], jy[b[2]]
            if ax and cx then
                line(s.skel[i], floor(ax + 0.5), floor(ay + 0.5), floor(cx + 0.5), floor(cy + 0.5), color, 1.4, alpha * 0.92)
            else hide(s.skel[i]) end
        end
        local hx, hy = jx.head, jy.head
        local pr = headPr
        for i = 1, HEAD_SIDES do
            line(s.head[i], floor(hx + COS[i - 1] * pr + 0.5), floor(hy + SIN[i - 1] * pr + 0.5), floor(hx + COS[i] * pr + 0.5), floor(hy + SIN[i] * pr + 0.5), color, 1.4, alpha * 0.92)
        end
        local nx, ny = jx.neck, jy.neck
        if nx then line(s.head[HEAD_LINES], floor(hx + 0.5), floor(hy + pr + 0.5), floor(nx + 0.5), floor(ny + 0.5), color, 1.4, alpha * 0.92)
        else hide(s.head[HEAD_LINES]) end
    end

    local stN, stX, stY, stIsz, stA = 0, 0, 0, 12, 1
    local function put(name)
        if stN < STATE_ROWS then
            local y = stY
            stN += 1
            icon(name, stIsz, stX, y, stA)
            stY += stIsz + 3
            return y
        end
    end

    -- Reload progress comes from the length of the reload animation. `_reloading` can stay set long after the
    -- animation ended (bots, actors that stopped replicating), so a reload that outlives it by RL_GRACE is stale.
    local function reloadOf(st, flags, now)
        if not flags.reloading then
            if st.rlAt and st.rlFresh and st.rlP >= 0.6 then st.rlDone = now end
            st.rlAt, st.rlFresh = nil, false
            return false
        end
        if not st.rlAt then st.rlAt, st.rlLen, st.rlX = now - flags.reloadPos, flags.reloadLen, nil end
        local len = st.rlLen
        local elapsed = now - st.rlAt
        if not len then return elapsed <= RL_NO_TRACK end
        if elapsed > len + RL_GRACE then
            st.rlFresh = false
            return false
        end
        st.rlFresh, st.rlP = true, elapsed / len
        return true, st.rlP, len - elapsed
    end

    local TAU = math.pi * 2
    local function reloadWidgets(s)
        local rl = s.rl
        if not rl then
            local z = s.zb + 150
            rl = { base = newCircle(z, false, 24), burst = newCircle(z + 1, false, 24), arc = {}, txt = newText(z + 20) }
            rl.base.raw.Thickness = 1.5
            for i = 1, RL_SEGMENTS do rl.arc[i] = newLine(z + 2 + i) end
            s.rl = rl
        end
        return rl
    end
    -- Ring around the reload icon: a dim track, an arc that fills with the progress (red to green), the seconds
    -- left beside it, and a short expanding ring when the reload finishes.
    local function drawReload(s, st, iconY, p, left, a, now)
        -- the finishing ring needs a ring position from this reload: none when the timer was off or the icon had no row
        local burst = cfg.ReloadTimer and st.rlX and st.rlDone and now - st.rlDone < RL_BURST
        if not (iconY and p and cfg.ReloadTimer) then p = nil end
        if not p and not burst then
            hideReload(s)
            return
        end
        local rl = reloadWidgets(s)
        s.rlOn = true
        if p then
            local x, y, isz = stX + stIsz * 0.5, iconY + stIsz * 0.5, stIsz
            local r = isz * 0.5 + 3
            st.rlX, st.rlY, st.rlR = x, y, r
            circle(rl.base, x, y, r, C.Dim, a * 0.35)
            local full = p >= 1
            local col = hpColor(full and 1 or p)
            local alpha = full and a * (0.6 + 0.4 * math.sin(now * 12)) or a
            local whole = full and RL_SEGMENTS or floor(p * RL_SEGMENTS)
            for i = 1, RL_SEGMENTS do
                local seg = rl.arc[i]
                if i <= whole or (i == whole + 1 and not full) then
                    local a0 = (i - 1) / RL_SEGMENTS * TAU - 1.5707963
                    local a1 = (i <= whole and i / RL_SEGMENTS or p) * TAU - 1.5707963
                    line(seg, x + math.cos(a0) * r, y + math.sin(a0) * r, x + math.cos(a1) * r, y + math.sin(a1) * r, col, 2, alpha)
                else hide(seg) end
            end
            if full then
                hide(rl.txt)
            else
                local tenths = floor(left * 10 + 0.5)
                if st.rlT ~= tenths then st.rlT, st.rlS = tenths, string.format("%.1f", tenths / 10) end
                textO(rl.txt, st.rlS, x + r + 3, y - (TS - 2) * 0.5 - 1, C.TextDim, a, TS - 2, outlineFor(C.TextDim))
            end
        else
            hide(rl.base) hide(rl.txt)
            for i = 1, RL_SEGMENTS do hide(rl.arc[i]) end
        end
        if burst then
            local t = (now - st.rlDone) / RL_BURST
            circle(rl.burst, st.rlX, st.rlY, st.rlR + 3 + 14 * t, C.HpHigh, a * (1 - t), 2 - t)
        else hide(rl.burst) end
    end

    local function drawActor(s, actor, st, rel, color, now, minX, minY, maxX, maxY, dist, fovScale, rigOk)
        local cx = (minX + maxX) * 0.5
        minX, minY, maxX, maxY = floor(minX + 0.5), floor(minY + 0.5), floor(maxX + 0.5), floor(maxY + 0.5)
        local h = maxY - minY

        local hn = h * fovScale
        if st.compact then if hn > 76 then st.compact = false end
        elseif hn < 54 then st.compact = true end
        local compact = st.compact

        local a = cfg.Animate and clamp((now - st.born) / 0.15, 0, 1) or 1
        local flash = cfg.Animate and clamp(1 - (now - st.hitAt) / 0.16, 0, 1) or 0
        local shown = flash > 0 and color:Lerp(C.Paper, flash * 0.85) or color
        local grp = st.grp
        local _, aiming = kitOf(actor)
        if now - st.infoAt >= INFO_RATE then refreshInfo(actor, st, grp, now) end
        if (grp.Ammo or grp.States) and now - st.flagAt >= FLAG_RATE then st.flagAt = now core.Actors:Flags(actor, st.flags) end
        local flags = st.flags

        local boxStyle = grp.Box
        if boxStyle == "Off" then
            hideBox(s)
        else
            local thick = compact and math.max(cfg.BoxThickness - 0.7, 1) or cfg.BoxThickness
            local bed = cfg.BoxOutline and not compact
            if boxStyle == "Full" then
                drawFull(s, minX, minY, maxX, maxY, shown, thick, a, bed)
            else
                drawBrackets(s, minX, minY, maxX, maxY, shown, thick, a, cfg.CornerSize * (aiming and 1.5 or 1), h >= 40, bed)
            end
            if cfg.BoxFill then rect(s.fill, minX, minY, maxX - minX, h, shown, a * cfg.BoxFillAlpha) else hide(s.fill) end
        end

        if cfg.Skeleton.On and rigOk then
            drawSkeleton(s, shown, a)
            stats.skeletons += 1
        else hideSkeleton(s) end

        local hpv = core.Actors:Hp(actor)
        local frac = hpv and clamp(hpv / 100, 0, 1) or 1
        local sz = compact and TS - 2 or TS
        local charW = sz * 0.56
        if grp.Health and hpv then
            local bw = compact and 3 or 4
            local bx = minX - bw - 4
            rect(s.hpOutline, bx - 1, minY - 1, bw + 2, h + 2, C.Ink, a * 0.8)
            if st.trail > frac + 0.004 then
                rect(s.hpTrail, bx, minY + h * (1 - st.trail), bw, math.max(h * st.trail, 1), C.Trail, a * 0.75)
            else hide(s.hpTrail) end
            for i = 1, SEGMENTS do
                local lo, hi = (i - 1) / SEGMENTS, math.min(frac, i / SEGMENTS)
                if hi > lo + 0.001 then
                    rect(s.hpSeg[i], bx, minY + h * (1 - hi), bw, (hi - lo) * h, hpColor((lo + hi) * 0.5), a)
                else hide(s.hpSeg[i]) end
            end
            if frac < 1 then
                local hpN = floor(hpv + 0.5)
                if st.hn ~= hpN then st.hn = hpN st.hs = tostring(hpN) end
                textO(s.hpNum, st.hs, bx - 4 - #st.hs * charW, minY + h - TS, C.TextDim, a, TS - 2, outlineFor(C.TextDim))
            else hide(s.hpNum) end
        else
            hide(s.hpOutline) hide(s.hpTrail) hide(s.hpNum)
            for i = 1, SEGMENTS do hide(s.hpSeg[i]) end
        end

        local showName, showDist = grp.Name, grp.Distance
        if showName or showDist then
            local label, nameW, distW = nil, 0, 0
            if showName then
                if st.isPlayer then label = actor.OwnerName or "Player"
                elseif rel == "neutral" then label = "Captive"
                elseif st.cls == "Zombie" then
                    local limbs = actor.Health
                    label = ZOMBIE_LABEL[type(limbs) == "table" and limbs.Ability or 0] or "Zombie"
                else label = "Hostile" end
                nameW = #label * charW
            end
            if showDist then
                local dn = floor(dist + 0.5)
                if st.dn ~= dn then st.dn = dn st.ds = dn .. " st" end
                distW = #st.ds * (charW - 1)
            end
            local gap = (showName and showDist) and 6 or 0
            local px = floor(cx - (nameW + gap + distW) * 0.5 + 0.5)
            local ty = minY - sz - 5
            local oc = outlineFor(color)
            if showName then textO(s.name, label, px, ty, shown, a, sz, oc) else hide(s.name) end
            if showDist then textO(s.dist, st.ds, px + nameW + gap, ty + 1, shown, a * 0.85, sz - 1, oc) else hide(s.dist) end
        else
            hide(s.name) hide(s.dist)
        end

        local y = maxY + 3
        local nW = grp.Weapons and st.nWeapons or 0
        local ammo = (grp.Ammo and flags.ammo) or nil
        for i = 1, WLINES do
            local r = i <= nW and st.weapons[i] or nil
            if r and r.txt then
                local txt = r.txt
                if r.eq and ammo then
                    if r.ammoN ~= ammo or r.base ~= txt then r.ammoN, r.base = ammo, txt r.full = txt .. " " .. ammo end
                    txt = r.full
                end
                textO(s.wt[i], txt, floor(cx - #txt * charW * 0.5), y, r.col, a, sz, outlineFor(r.col))
                y += sz + 1
            else hide(s.wt[i]) end
        end
        if grp.Gear and st.nGear > 0 then
            local isz = 12
            y += 2
            for i = 1, GLINES do
                local r = i <= st.nGear and st.gear[i] or nil
                if r then
                    local wd = isz + 3 + #r.txt * (TS - 2) * 0.56
                    local x = floor(cx - wd * 0.5)
                    icon(r.icon, isz, x, y, a)
                    textO(s.gt[i], r.txt, x + isz + 3, y - 1, C.Carried, a, TS - 2, outlineFor(C.Carried))
                    y += isz + 2
                else hide(s.gt[i]) end
            end
        else
            for i = 1, GLINES do hide(s.gt[i]) end
        end

        if grp.States then
            stN, stX, stY, stA = 0, maxX + 6, minY, a
            stIsz = h < 70 and 12 or (h < 120 and 16 or 20)
            local pose = POSE_ICON[core.Actors:Pose(actor)]
            if pose then put(pose) end
            if flags.downed then put("Downed") end
            local reloading, progress, left = reloadOf(st, flags, now)
            local iconY = reloading and put("Reload") or nil
            drawReload(s, st, iconY, progress, left, a, now)
            if aiming then put("Aim") end
            if actor.Sprinting then put("Run") end
            if flags.medical then put("Heal") end
            if flags.takedown then put("Takedown") end
            if flags.dragging then put("Drag") end
            if flags.lockpick then put("Lockpick") end
            if flags.tool then put("Tool") end
            if flags.emote then put("Emote") end
            if rel == "neutral" then put("Captive") end
            if flags.radio or st.talking then put("Radio") end
            if st.nvg then put("Nvg") end
        else
            hideReload(s)
        end
    end

    local TIP_Y, WING_Y, WING_X, NOTCH_Y = 1.0, -0.8, 0.78, -0.32

    -- Slots are pooled per class: the glow image of a slot is decoded once and never swapped, so an arrow that
    -- changes rank (distance order) only moves, instead of reloading its texture.
    local function newArrow(cls, i)
        local z = 9100 + ARROW_CLASS_INDEX[cls] * 1000 + i * 20
        local slot = { halo = wrap("Image", z), body = {}, edge = {}, txt = newText(z + 19) }
        slot.halo.raw.Size = Vector2.new(cfg.ArrowGlowPx, cfg.ArrowGlowPx)
        slot.halo.raw.Data = crypt.base64decode(glowImages[cls])
        for k = 1, 2 do slot.body[k] = newTri(z + k) end
        for k = 1, 4 do slot.edge[k] = newLine(z + 2 + k) slot.edge[k].raw.Thickness = 1.5 end
        return slot
    end
    local aPx, aPy, aFx, aFy, aRx, aRy, aS = 0, 0, 0, 1, 1, 0, 13
    local function apt(ux, uy)
        return floor(aPx + (aRx * ux + aFx * uy) * aS + 0.5), floor(aPy + (aRy * ux + aFy * uy) * aS + 0.5)
    end
    local function drawArrow(vp, actor, dist, st)
        local cls = st.cls
        local sx, sy, sz = project(actor.Position)
        local cx, cy = vp.X * 0.5, vp.Y * 0.5
        local dx, dy = sx - cx, sy - cy
        if sz < 0 then dx, dy = -dx, -dy end
        local m = sqrt(dx * dx + dy * dy)
        if m < 1 then dx, dy, m = 0, 1, 1 end
        dx, dy = dx / m, dy / m
        local k = cy * cfg.ArrowRadius
        local px, py = cx + dx * k, cy + dy * k
        local pool = arrowPool[cls]
        local n = arrowUsed[cls] + 1
        arrowUsed[cls] = n
        local slot = pool[n]
        if not slot then slot = newArrow(cls, n) pool[n] = slot end
        local col = ARROW_COLORS[cls]
        -- three opacity steps by distance: a continuous value would rewrite every part of every arrow each frame
        local a = 0.8 + 0.1 * floor(clamp(1 - dist / 1500, 0, 1) * 2 + 0.5)

        local halo, hc = slot.halo, slot.halo.c
        if cfg.ArrowGlow then
            local G = cfg.ArrowGlowPx
            local gx, gy = floor(px - G * 0.5), floor(py - G * 0.5)
            if hc.ix ~= gx or hc.iy ~= gy then halo.raw.Position = Vector2.new(gx, gy) hc.ix, hc.iy = gx, gy end
            local ha = 0.85 * a
            if hc.ia ~= ha then halo.raw.Transparency = ha hc.ia = ha end
            show(halo)
        else hide(halo) end

        aPx, aPy, aFx, aFy, aRx, aRy, aS = px, py, dx, dy, -dy, dx, cfg.ArrowSize
        local tx, ty = apt(0, TIP_Y)
        local wrx, wry = apt(WING_X, WING_Y)
        local nx, ny = apt(0, NOTCH_Y)
        local wlx, wly = apt(-WING_X, WING_Y)
        tri(slot.body[1], tx, ty, wrx, wry, nx, ny, col[1], a)
        tri(slot.body[2], tx, ty, nx, ny, wlx, wly, col[2], a)
        if cfg.ArrowOutline then
            line(slot.edge[1], tx, ty, wrx, wry, col[4], 1.5, a * 0.9)
            line(slot.edge[2], wrx, wry, nx, ny, col[4], 1.5, a * 0.9)
            line(slot.edge[3], nx, ny, wlx, wly, col[4], 1.5, a * 0.9)
            line(slot.edge[4], wlx, wly, tx, ty, col[4], 1.5, a * 0.9)
        else
            for e = 1, 4 do hide(slot.edge[e]) end
        end
        if cfg.ArrowDistance then
            local dn = floor(dist + 0.5)
            if st.an ~= dn then st.an = dn st.as = tostring(dn) end
            local tw = #st.as * (TS - 1) * 0.56
            text(slot.txt, st.as, floor(px - dx * 28 - tw * 0.5), floor(py - dy * 28 - (TS - 1) * 0.5), C.Paper, a, TS - 1)
        else hide(slot.txt) end
    end

    -- hides the slots a class drew last frame but not this frame
    local function hideArrows()
        for c = 1, #ARROW_CLASSES do
            local cls = ARROW_CLASSES[c]
            local pool = arrowPool[cls]
            for i = arrowUsed[cls] + 1, arrowShown[cls] do
                local s = pool[i]
                hide(s.halo)
                for k = 1, 2 do hide(s.body[k]) end
                for k = 1, 4 do hide(s.edge[k]) end
                hide(s.txt)
            end
            arrowShown[cls] = arrowUsed[cls]
        end
    end

    local function frame()
        local t0 = clock()
        local k0 = collectgarbage("count")
        local lp = core.Actors:GetLocal()
        local now = t0
        local vp, fov = core.View.Update()
        if not (vp and lp and cfg.Enabled) then
            for actor in slots do release(actor) end
            iconFlush()
            for _, cls in ARROW_CLASSES do arrowUsed[cls] = 0 end
            hideArrows()
            return
        end
        if visOn then core.Visibility.Refresh(lp.Character) end
        local lpPos = lp.Position
        local origin, _, _, up = core.View.Basis()
        camUp = up
        local fovScale = tan(rad(fov * 0.5)) / REF_TAN
        local map = core.Actors:GetAll()
        local pcfg, bcfg, zcfg = cfg.Players, cfg.Bots, cfg.Zombies
        vis.n, arrows.n, zlist.n = 0, 0, 0
        local scanned = 0

        for _, actor in map do
            if (actor ~= lp or cfg.DebugSelf) and core.Actors:IsAlive(actor) then
                scanned += 1
                local isZombie = actor.Zombie == true
                local group = actor.Owner ~= nil and pcfg or (isZombie and zcfg or bcfg)
                if group.On then
                    local dist = (actor.Position - lpPos).Magnitude
                    if isZombie then
                        if dist <= group.Dist then insertSorted(zlist, group.Max, actor, dist) end
                    elseif dist <= group.Dist then
                        local st = stateOf(actor, now)
                        st.grp = group
                        local rel = relationOf(actor, st, now)
                        if not (st.team == "ally" and not cfg.ShowAllies) and (rel ~= "neutral" or cfg.Captives) then
                            local n = vis.n + 1
                            vis.n = n
                            vis.a[n], vis.d[n] = actor, dist
                        end
                    end
                end
            end
        end
        for i = 1, zlist.n do
            local actor = zlist.a[i]
            local st = stateOf(actor, now)
            st.grp = zcfg
            local rel = relationOf(actor, st, now)
            if rel ~= "neutral" or cfg.Captives then
                local n = vis.n + 1
                vis.n = n
                vis.a[n], vis.d[n] = actor, zlist.d[i]
            end
        end
        stats.scanned = scanned

        local raysLeft, drawn = VIS_BUDGET, 0
        local rigOn = cfg.Skeleton.MinPx
        local rigOff = rigOn * 0.85
        local skelOn, skelCls = cfg.Skeleton.On, cfg.Skeleton
        local arrowVis = cfg.ArrowVisibleOnly and visOn
        local arrowFor = cfg.ArrowFor
        stats.skeletons = 0
        for i = 1, vis.n do
            local actor, dist = vis.a[i], vis.d[i]
            local st = states[actor]
            local rel = st.rel
            local minX, minY, maxX, maxY
            local rigOk = false
            if dist < NEAR_PROJECT or actor.ViewportOnScreen == true then
                minX, minY, maxX, maxY = screenBox(actor)
                if minX then
                    local bh = maxY - minY
                    if not (skelOn and skelCls[st.cls]) then
                        st.rig = false
                    elseif st.rig then
                        if bh < rigOff then st.rig = false end
                    elseif bh >= rigOn then
                        st.rig = true
                    end
                    if st.rig then
                        local r0 = clock()
                        rigOk = rigProject(actor, actor.CFrame.Position)
                        stats.rigMs += (clock() - r0) * 1000
                        if rigOk then minX, minY, maxX, maxY = rbMinX, rbMinY, rbMaxX, rbMaxY end
                    end
                end
            end
            if minX and maxX > -80 and minX < vp.X + 80 and maxY > -80 and minY < vp.Y + 80 then
                drawn += 1
                st.seen = now
                if visOn and rel ~= "neutral" and now - st.visAt >= VIS_TTL and raysLeft > 0 then
                    raysLeft -= 1
                    st.visAt = now
                    st.visible = lineOfSight(origin, actor)
                end
                local hp = core.Actors:Hp(actor)
                if hp then
                    if hp < st.hp - 0.01 then st.hitAt, st.trailAt = now, now + 0.35 end
                    st.hp = hp
                    local frac = clamp(hp / 100, 0, 1)
                    if st.trail <= frac then st.trail = frac
                    elseif now >= (st.trailAt or 0) then st.trail = math.max(frac, st.trail - 0.6 / 60) end
                end
                local s = slots[actor]
                if not s then s = acquire(actor) st.born = now end
                s.used = true
                local d0 = clock()
                drawActor(s, actor, st, rel, colorFor(rel, st), now, minX, minY, maxX, maxY, dist, fovScale, rigOk)
                stats.drawMs += (clock() - d0) * 1000
            elseif cfg.Arrows and rel == "hostile" and arrowFor[st.cls] then
                local range = cfg.ArrowRange[st.cls]
                if range and dist <= range then
                    local want = true
                    if arrowVis then
                        if now - st.visAt >= ARROW_VIS_TTL and raysLeft > 0 then
                            raysLeft -= 1
                            st.visAt = now
                            st.visible = lineOfSight(origin, actor)
                        end
                        want = st.visAt >= 0 and st.visible
                    end
                    if want then insertSorted(arrows, cfg.MaxArrows, actor, dist) end
                end
            end
        end
        stats.boxes = drawn
        for actor, s in slots do
            local st = states[actor]
            if not s.used then
                if not st or now - st.seen > SLOT_IDLE then release(actor) else hideSlot(s) end
            else
                s.used = false
            end
        end

        for _, cls in ARROW_CLASSES do arrowUsed[cls] = 0 end
        for i = 1, arrows.n do
            local actor = arrows.a[i]
            drawArrow(vp, actor, arrows.d[i], states[actor])
        end
        hideArrows()
        stats.arrows = arrows.n
        iconFlush()

        local dk = collectgarbage("count") - k0
        if dk > 0 then stats.kb += dk end
        local ms = (clock() - t0) * 1000
        stats.frames += 1
        stats.ms += ms
        if ms > stats.worstMs then stats.worstMs = ms end
    end

    function esp:Start()
        assert(not scope, "[esp] already started")
        scope = core:NewScope("esp")
        scope:Defer(function()
            for actor in slots do release(actor) end
            D.removeAll()
            table.clear(slots) table.clear(freeSlots)
            table.clear(iconPool)
            for _, cls in ARROW_CLASSES do table.clear(arrowPool[cls]) arrowShown[cls], arrowUsed[cls] = 0, 0 end
        end)
        local failed = false
        scope:Connect(RunService.RenderStepped, function()
            if failed then return end
            local ok, err = xpcall(frame, debug.traceback)
            if not ok then
                failed = true
                warn("[nextgen esp] frame error, ESP stopped:\n" .. tostring(err))
                task.defer(function() esp:Stop() end)
            end
        end)
        return true
    end
    function esp:Stop()
        if not scope then return false end
        local s = scope
        scope = nil
        s:Destroy()
        return true
    end
    function esp:IsRunning() return scope ~= nil end
    function esp:Config() return cfg end
    function esp:Stats()
        local n = 0
        for _ in slots do n += 1 end
        return {
            frames = stats.frames, avgMs = stats.frames > 0 and stats.ms / stats.frames or 0, worstMs = stats.worstMs,
            boxes = stats.boxes, arrows = stats.arrows, skeletons = stats.skeletons, rays = stats.rays,
            drawings = D.count(), allocKBPerFrame = stats.frames > 0 and stats.kb / stats.frames or 0,
            rigMsPerFrame = stats.frames > 0 and stats.rigMs / stats.frames or 0, drawMsPerFrame = stats.frames > 0 and stats.drawMs / stats.frames or 0, actorsScanned = stats.scanned, slots = n, freeSlots = #freeSlots,
        }
    end
    function esp:ResetStats() stats.frames, stats.ms, stats.worstMs, stats.rays, stats.kb, stats.rigMs, stats.drawMs = 0, 0, 0, 0, 0, 0, 0 end

    return esp
end


local ICONS = (function()
return {
    Aim = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACG0lEQVR42k2SW0hTcQCHf/9ztjl2kca2OBBuCdHbRlozqEZTEryQuqCLQRZtIBsJQxOitxMRdiFGSOxBEJQSYiDEmkPaYEQFCcOpaZPCkoZuaOlWu5x5zr8Hu31P3+P38BEADAAJwH6v0+lzNjpa9hkMJkgi0hsbq5MvY5HHoZAfwGcADGEIgUaptI0OXh85c6rJKmYygFpFURYAgLAGAyZDL+auPBp2/yiVZgDAHBzoX6DRCJ32XUtajEZ+5eH90sqdWyWLUc9PD/YnaTxKg57eBQBmuOx2P306RqNXLycBmAEoxi+eT4x3n0sAUAAwR/u8SfpklLoO1/kR8/amivxNSceyPAANyzAAwAHgfrtGx8r54r3bUqynOyXjVMoalpWRtx73wLvFD6d7YvE2OcOsA0BFkrix9tZww4HagywI4Vi2RibkciiXi0A2C7FSBgBQUPxBLOSB9TUIyioIP/NAsLM9lfG4JC2wm0TIv6Rd12jlVXzW55WeOY6nmInZ+SlWpSLDzY4uAHqRUsXdRnt46FhDWKRUAUAfONvZRYtFMrH8aYpd2t5eqpbE5gtHbZZabXXT4tf03ktH6p06SMbE5hYz1NHGt3JGa+DV6/eBjyt9hCEAQ2G7UW8d6ag7ZN0qC1Do9XSnUAAVBKKuCHg+Oz/3YPmLW9opzpD/1zip1/lOmE0tezRqEyQR33L51TfptUh88/vfNX4BSF7c3s1BpPUAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADfUlEQVR42l2TXUybVRjH/+ect62NrWWhKYFO0a7FdTPjYzACI7SUwpAxxsW6yM10W7LOGy8wwFjUeKVZQ0hMtmANfhCNKCxzZvEGCbjEOViLsS5UiZuOktlSCpZhKS8v7zleFD/iL3kun4/8/nkIchBGqVA5ZwC8R+vqOuoqyiutZvMecI6HqeX734Zmw1/NzFwHMMEoVVXOCQBB/tNs8ZaV9fadfqnTU1ZaiMe0AJMAWQa0WiCbxeT0TPzt4Y9HJubmLjFCkqoQhFFCwIWwnG1sfHfoQvcZ5+4i49zt22vBkc9jTnO+KbMY4wMfDt8zU0jVh2vN7RXlNavxuD0cW5yihGTgcrkkl9PZn/7sEyGGh0Tg+LE7AFoB+FPBKzw1EOAA/ABaA8fb74hroyL9flC47PZ+FyABgHfqYm9CfPqRCDQ3hgCUMkKQbzK5b5w5tXLj9KmVfJPJzSgBgNJA65GQ+PKqmHr5XAKAFy379g3y9y6L6PmzaYC1aCjFqM/HAGgANO+UZtTnYxpGAaAleuHVNH+nX7Q88/Qg9diKq8hGBqOh2SU91GKFaDwnx8YIAIUA4wQYB6CcHBsjiko8eqB49LvpJcIIPNbCKsmq19ug1eF8Q73tnLfhymwksnbi61udW6o8XpG7At8TKFrKPFc72kYOlthNlFABDuxmxCZty1mIRBxKbAFUq4O6peTUqPgXAQAS1Edr4LEHUCUNhE4DZUsB3qypDovXe0S30zGvA/WDMQ927P4PCWAeHeDvOVwzLy52iTf27w3TyXu/hlJZGUccjgIZfEHifNKX27kjkTUD0PgAIVExKQMLR59zFiz9nsA3qZUQAHg/aGpIbLzWI14psedipBSPM+YefL5p5XJ97YpJp/snxh53fejPvi4RrCpPgDEvcwGxm6lVS4XFXOspP1DEH60fnEkuP1SEsHW76k6Y1G39UHR+WggUdLldA/7K8qqfIhG8Ff0l+GwmM8QWAZ6Q5R9iiaTdmWd0th2qtB6yFrU9QdmBkqeezMtuysJgMO7tafK82F5stf0c+RED0fkvbi0l+xYJ1gkAQgkEF7A4DYbeFxy2zmqHvXCX0QBuysP2xgY0chap5RRCvz2IX4svj9xdXb1EgSQHCPn7nXeGMADe/UZjh9NkrNyl0+0BgD82N+/PZ7Lhu+n164A6QQlULkAAiL8AyuJ3xddfYSEAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAFGElEQVR42nWVa0yTZxiG7+/QrwcolIK0UMdGOYu4GcBgnbKEBRURfiCaOLY45wyYGSNxf7ZslTm3hTlNlqk4ZpwTXDrN/ohaSXQylTkNcx6n0JYqtHJqKRa+ln6Hdz+oB5bs+fXmTZ47z/vkuu+XwvOiABCGpiHJcjKAUvPctJL5WZmFqfqELBAC75iv747T0ePyeK4C6GJoekSS5We9eFGMAlBbW8sAWF1lsdhOffN1v+/s6RDpvkzIzRuE/NlNyB9XiO/MqdCpLz7vryoqsgFYXVsLhno+EKioGDHNnase8nq3tDRur3931cpMWqkAHg3gbr9byMrPZ/FkAn0er5ifYVYgPR1yIIAjv5x01B8+0mI0Gg94PJ4QIYSCFaCtVivLsWyjfVfTMOk6T8QfDspt72/sXZqbe0gfF98xYWuXJg7tl/Tx8R1LszMPtW3a2Cv+fEwmVy4Se+O2YY7jGq2lpawVoMHQNABUtDZsdhJ7Bwl8tSu8wbL4LIBKAOosg2Gn8NNhIny3j2QZUnYCUAOo3FBUeDZw8Nsw6TxDWtetdQKoYKiZxyetfG2BTbS1kenm3WJdUaEdQAHHMGAoCtoYbeO1rQ389a0NvDZG28hQFDiGAYCCulcL7NNHvhfF1oNkZU6WDUASANR0bN/6kBxtJe1VqxwAKjiGBgBFdMdGjUazQ6PR7gBgjN4poqIV7WtrHOTkcXJ6/bqHAGpYs15vWZKaaoz0PiB7/7pxHkCnKMkAIEQJGOJ5fg9mlyBKEgB07r3UfX6NpcRseSnVaNbpLWyB0VioYyjunsMlDASemMz6pI/dfCiI8FQ7gGEANIkyRs1MJwMwgFO9ZY6L1Q74/SZHf784LzGBK0jQFrKpai6bxGqRmZuj6MvOrqCBVf/cvskv7+yiAzy/59MZIQIAVoD6DICO494+t76mKS8jQyPzU0RlTKFIwI9Uls1mZUEENTIEweWEIMtQMjSk6QgABv9bLAvJNwpAghAKgRUi4ADIRAY7EJjolaYjKbf8AaH6wqVOrVp93T3JB+VIuB0AmmY89cwFADDO88eWnLsovxIbqw0Gg8UdG+vKF9KUYiAU7mVvjY719I+PLzabUhVGJee57ffvpgDxhXlk6vn5qV+HSSSy1+X3swsMhv0ZiUms896dyJ2pUA89GAp1d91/MGQwmah30tPKAJSzNDULGxXL7VCpNLOwYWfQKt9UsqhMLwnU74PeoUeBYDcAJFkS9TbnB5uJY8smsTwp0Q6gQEFToCkKMSzbeKKmmm8vW8bHcFwjTVFQRMFenZtrd3/0oXi3agV5PSXFBiCJpimMdfv8R1sudLk0sVqmqXLFG8uTE5sFmVTKhKh1SmVcpsmkTo+PU+uUyjiZELUgSZVVeXnNOytXvCG5XcyPff2uy49HjtIUxhgC0NZSuJr/DtIJkxMLi7Oz4y3z8jJSGKZ4bHIqdygYzK3Oy8mcGB0l7b0OPi/ZuGRb2bL690qKFykeudlf7z0Y+dLp3veJKBy/OCu+ALWX5bY0pJvqqxfMz0xLexkj09NwDo8KOfnz2NDjxxicnBLTExMU+kgEbkcf7INeR4vb22KMhA94gBCJ5urTgCVrAOYEmIqFOm3dmylzFuUbDcY5Op2KVqkgCwLkcAjDPn/4vm986LdA8FrPiK+tFtKZk4AURYtQ//0C6BlvJQNMaaJGWWJSKgsTWCYLFIWAKPV5I2LP6OTUVUDqooER+YVeAPgXQcU5H9zGNl8AAAAASUVORK5CYII=" },
    Crouch = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAABdklEQVR42oWSzyvDcRjH38/nO8mo5fA9cfi2KJn5EdrFwUG5mMg+MrWTg4OUCwpJ+VEyYbQpkvMO8g+s1rgvytxIfmRCJEbbd4+D73d2sLyOn+fd53ne7+dRYEBEUBQFRARmBgAIISAEoRACgAYAzExCCPNdM2o/hMNhBQDcvZ7RSPTo2Tc0PG/WPIO+xUg09tQrB0ZMrcUcR8/qaG5pLXc4HDNvr69fqc8PBNZWp4pLSqFndYUobzRmJgDo7OoZTz69pC9vkvrl9X3m9uE53dbeMZmnIQFAEBE3uVz1ZVarrU/2H1iKirKkWNjd7T5UVdXW5Gqrz3UwPfRIrz/DzMGd/Xh1Te26Zq/aCoR242lm9nh9K/laQUSotNudge29s1SW2b8RPF7dDMXe08wr68FEhaY1GKnl0jId1S35A4mru0e+uE7y7MLyOYCGvNh/kVKaSTgnpudOxianTgE0CiJIKZWCyzO8qQBU4wOBfxA/JyH+FH8DGomEQ0LFURMAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACBklEQVR42p1T30uTYRg9z7sNIRYyWl1FkHTR9ZBSmm6lFq4WmG1gdCuI/0ARyTd0liIjKZoZIx2IREURQURQNxHRxUpvIqwsmXPDb42izHK200Vz7dsPLzqXz/ucc97nvO8DGCHw+UwAFMqh8meCahARCAClFEoaJV+DiJFvKjj/RS0AD0mKSDp/E1FKMZfL7QXgApAC8NNgQFIAYH+TK/Ay9nptcOTSKwD7TCYTzGYzADT2D43EYjOz2QOug4E8RxkERASNTa5AYjlDkhwYDs0CcACo14IXZkgynkrT6W7tF5GCaWHGfGGb94Tvxsd4kiTZN3DxxflA8DlJzs3Hc63txyYBbM/3loW5EdSW4x3+8Hw8lfuRJVfXyXcLid9tHu8YgK0VAi4O0eLwdvpHAdXr6Th5fe5Tkm/eL/LQkaPjUKrX2+kfhcXiKAn+X4jNLYfHvv0i7z98sgTgTIPTrdU3OM8ps/ns46fPkp+/Z9nc1h4u5hhC3LV7z+mJ6dv6GsmpW/dSAE4B6Lr74JG+kiUnpu9kdtbVdYkINE0zfrYNxRqrtedqJKp/XVlnOBJdnJy6mdS/rDIciWZs9h3dZe7VREKXr6UXEst8+yHO0JXxjM1u35xc8pyosVp7+oJDemBwWK+12boBQNOoNt2FUhEALQDcRc7Vnq/yYpWMh/+BqWjhKuIPjo3ytRsQhSEAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAACu0lEQVR42r2Uy0+TQRTFz/0KCg0SosGCxUpp6csiIAs1YlEEAjEuu3Llzj9BWVhxqwIawOArxogQLY8WWyRloQ3RhA1qBEQpLwvyNkARaBuum69ooBV0wd3MYs785szcMwPsQBEzEwABAIWbByCIGtqa9oeGiLBhERH9VoSjSTbsDACamLj4S8FgwADmPiIKhFwRETPzHgAXpQl7SwIry98BzIVjk+hG0BkzKz/09PttzvZpaXzCVQBSgQhEhEQgLjo29lpzq3Py/af+QLrOWClutMkwERHMZrNEazRWDIyMB5mZ7W0dk9L4BItard6dk5MsjY6NLbM72seZmb8Mjfm1xiPlZrNZEg4IACQIAgBoT58tavw6PLbKzGxrc01FxcRchiBcaXG8mmBm/jz4bfmEKc8KQC+uidicEFSTX1jS2D/k9TMzv7A7RxttzmFm5l7P6EpuXr4VgGEr2MbSFBSfa+gf9AbWmDnAzD0Do6umM0X1APTbyp84HtdlZj2UK1WlAE4VFJ+v6+7xBLt7PUFTfuFTACZlur7UkJH9AMCxSAkKdTnKkJ1zf9A7xR3udz619vAtALk6Y+YNfdbRcgAn9ZnZNzu7uld6PV7WZ2XfAyAJe3RmJovFIhxSqa47Otw+PzM7O9wLSo3uDoD9APbpDBm337ztWvKtMjtc7iX5QWWZxWIJvZpNFcpTklyRWtPscM3/8Pm5xelalB1IKVekqcpdrzt/Tsz6uOmly5em1VcDkEWKzDpUtJ+UnKKoaWhqnZ+YXeR6q33G5nTNjYzP8DOr3ZeWrq0GkEjb7LJkHSpX1Dyut84PDI/xxz4PP6p77ktVpVcDSBQ1wnYjsw6VyVPuVlTVLlRU1S4o0lQ1W8H+ZlcgojVmliFq1wUAhKD/CRFNM7MAYO2//kbx0iN9Z//kMJKGsZP1Cy9HHiSJprBCAAAAAElFTkSuQmCC" },
    Lay = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAAB3UlEQVR42lWRv2tTURTHv+fe+94TExUUaxIQggmKiH+Ao9YnDg5iaarSRpRiujhY0EVacWloVRws1UHQwdalkYCgDjq5OBUpOAlVm5YiJO+9iL68X/deh74hDt/hcL7fw4fvIQAEQAOwABQBiHRGuksA/AAQAiAiImitD87MPXxyxh48wbnBtd72ExGUTOT7Dx8/37k1OUFELQ6AqtfGbzyYrdc0GVEYxpEwTc2FoYhYMnAgZ5y1Tx5f+7nprH5Z+SQA6Ex29z5SSl2fqL1722y8ALAzRfLPXahcedN4NZLdldkLQAsAxVKpPAjG2Nzs/fP1mfopxjgBgFJSc27sARg7VDp8GkCRj4xdvT09NT20svpVup6npILZC0IzCEMzihOr63X1r7bDbdvOfV9v9US+kB/ghtALC4+XFp8/u5ui9LeE6njt3vz809F8Lr+f9f72pOt0yfeDOK1OA1CpNIAw8IPY81z64/tKuK5T+O25ujo6drkyPFxhRNR/Xiqls5mMcNpt7XY6BREn8Y4gCKjdaVtKyoiIsX4iKaUOg9DK5fIURZElNjdazcbr5WNLiy8fra99W04/rtIEAxAVjxwduli5dHNra6MJABxAGQAYYyCi/8QYS7MoAxD/AGLgzFIPmVCjAAAAAElFTkSuQmCC", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACkklEQVR42o1TTUhUYRQ993vfU5wZEZ2naaa4yVqkIuIPmm5cZNAmyJUEWQmJQbnIjBbTMqUiKohahEIZ4iJwV9KiwlApMfB3U8QYlj8zQjPz3sx733db5EKtsAN3ceHey73nnAtsgYjwv9heS79zYmZOzwwGW48fa6k1pCmhdzYxMbHW3suxsYnN1e8jRJRkZgKHQoKZqbyqund88kOS98C7ialUWWXVVSJCKBQSJKWE53nWnfsPX3VfvFD5+s37L+Hw1xgZUoLBW3uSdl1VXFISaG6qL+m7e2+6t/tSi5RyDcxMlmUVDD4bnlVK6er6xkcACgAU7oqCmoamx0op/eTp8znLsgqYmaQpJXtK7Y9EN/cxgNq6usbDpQevp2X4oDwXAGBIEyk7gRwrt4EBRCObeevr64WmlCsAYJ0+2zG6srbBLjPrPTjwmPnbj3Vua+8YBZBDMIwTb8enhsrLKwIDgwNx7akNf8Af05oFETEAMDMJQToeiweENILn2s/4P07PxJsb69ukLzMrGPD50xYXl/hy5/kbAF4AYGC3kBBbsp88Wt/Q7/P5zPTMQLYEtLYdm1OuS1Z+/kJkdfUzEYGZ/zAPMyMrJ2/BdmxSSjNAWmoFEYvFDNdVSNjJlnRfpl9Imaa03jHBEIK056VsN9noJGw4yaQBpYSUhii27YRZdKCIh4aGuwxDdAL/9DUrpUReXi5m5+dNacpiCUA4jsORaJQ3NiIkpYFd2287A3A9j6xgkJOOAw0ImYgnlsLhMJaXl8W13p5bBJpkIdIAtYtEQxDpFCuu6eu/fcVNpTjxM7ZIALIPlVV0QcNcmvt0E4C9xzNmlB4p7xEQenF25gH9yfQpo7X1750jIyMgIrVdoV/2znhX4E6FHgAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAADT0lEQVR42o1UXWibVRh+3vN9X07a1OaHrU0mau02wWboxKkIdgiuXhSZLfFmtYqWsQm9cCLoZcAb73YzRdyY+AeDgWwavBF74dbIwI7NzRYZc24d2nSuTbIk5/vLd14vTFyydSUPvDfnPO9zznve9zmEdpBhGEwAGOujyQmCoI1ObSQiMPMDADYDCDWIdIdWc80H8AcRLTIz7hQkImJmHpt4/c23d780+rAlw5IBBnO7IBETQHXf809+m7t87KvPDxHRCebbhQkhBABs2/vWdF5z5/A189T+6TyAdENDmLePFtsnJyeHCOBPjn5x4eL5czcMK2Sx1m3PSUJQ3ff8J57c0bfvjcnHJiYm0p99+vHjAOYBANlsVgAgIbun5n6drypf87PPPX8EQAxAzz0i9vTwzsNOXfOZsxerQnZPAaBsNivMhYUFIiKtXRVWSpmaCVVVGwDwDAAPgGjpIgHQAEJOTQ0yE5Rtm9pVkoi40QsCMz+yZSh9JHfyu+Fk6n78ODNj+55zSxgmWjvYnAQd1BEKhXtHRnZ1XV28jkzm5dnLC/N7iegSUqlU99b0to9+u/Sn52rmitt5Uyous8fMF36/4m15NH2ov78/Yi4tLT303tS+HemtA9b3M6drx499XTat0F9ShkusA7HmVAtD+64bcx17055XX4uO7trZs3ss89TBDz940ATQFY/HJZgxe+qna18ePfwugHMtQ3wvowDA9oHBwYOjLwwPxWMxCSBsAmDP8xEQwbIsnUwmrxWLxeUgCNa1nmkYiMXjizIkdUAEx3H+WweAuu+z4zFsW6FQKJjoAPV6HYVCwXQcBdtj+J7HTUGhVC1SqyrYtrMxkdgw3ZNILLmua65XspSyXl1dTTm2s1HVFFStFmk6pa9araSUqiAzPt6XGR/bf/d/sDaYGWEpuVhcQblyKwWgz2xcn1dWVvmfmzcbP0lngpo1Il3dHJISvu//X3JBa142TKs3l8ut5E4c/+a+WOJv13Wt9Uq2pPRrpdVN46/syRw48M4GyzBvAFg2AVzP/5zP90aj0bm5Mz+US6X3y6VSGZ0hfnr2VCQai744d/aXWQBXmxspACMAkg0rNi1Ja0UrpyW3v8WeBCEEGgRC57gr919hLecKYccwPQAAAABJRU5ErkJggg==" },
    Run = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAABc0lEQVR42oVSSyuEYRg97/uav2A5G6XENPIlxj1RlEZq3kIpKwuSjazUkMhlYQoLJYoUn1goGwsbVkq55ZaipEHI7TOM4VjMN+QSZ/U8T+fU6TkHsGGapjJNU9mrIKng90v8B5Li20n+RnCU+3yNRaXeJgDw5OenVNbU9AFIAQCttfoQKKUAwLmwuBS6vr1nua5uLinzdpLk1Oz8NgCXFAL+mD2S0jAMR21dffvp+SWDF1evOQXF0yPjkxskOTE9twvAJaUEgKhdIaJir6+69egk+Hx2eRNyJiQGRiemlklyeGxyE0C8UgoyqiIAiIe7axl5feOdZSEcDsc9Pz0xAsB6tARsEkgKwzAcFbqqY2PnkGtb+5Ekd9pMb//AuvVCdgeG9gCk2pYk7ME5ODwaWlldp5GZ1eLJK+g6OA6yratvB4D7gxwLCYAjt7C4ITXD0wQA7vTs5KKSsh4ALiHE17f+FZz4LbgYtNZK689q2DX5QX4HjbSasN6LsNUAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAB+ElEQVR42rVTz0tUURg9997xMTTTa55OUv9AFEVgAzKhY6HpwpBiaCikdkU/dkH0i+qZLoTAKMIkg35CgVlDmjgkBRIhA5W1qE0bI6cmR9RFDqYz77SYZzybmYVQZ3Ph+7jnnvN95wL/EIKkICkACGfNNE25LCYpJRwkOSYh8mqOngAA39bQtpZAsLoVQKmUCgAC9Y07u3yr1xwAgL/U5RCJRJQQAlDa7tfxd0wkf7ApvPcWgJVN4T1XLZJ9g88nvYZxpBiJtCWvb7vU8ZYkx8a/W+F9+zt1wzgae/lqnCSjA7HUIomteKkNm6TyYnvHB5IcSyStxl3hbulyneobfJEkycfPYpN6Wdlh0zSlrWTp7JRSAFBxrrV9ZHZuwfr8JWlVb99xwe3Rmx89jX0lyfs90ZRSqtZ+UMkCk1bzv+Y4nwV+ptO0YGW8HjddCnKBQDZrCSFKssUsBE+cOf9+ZjbD+OinTKi2vltzrzj9pD+WSmfIOw96p/3law868uIYoqZtOH7y7JvExAyHhkeyNXUNXV5dP9YT7f82MZ3m9Zt3pwx/+SHHJv5ACSGgNC1872EvB4aGWVlVcxuAL1TXcCU++pGXr92YWuX3L16W+SHLnaUbKwIt6zZtbgPgz1kq2RIIVnV6dKO5aJAKRzM/yoXW9v8+03LwG8ef4TkNtVAlAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAACtklEQVR42sWUSU+TURSG33s+GqUU2tAwhCgU8KO0lSEQwCFgMBiI+g/c+wPcqYTKxoUJKgtYqJAYBEEGCWC0SgRRIMigYoJBNAgBRShhKkPH44ISEQpiovEu773nOee8ZwD+4xF7+SRtNRJCQAixFSCIiP8EvDUSQUQ/jdcdSF6Pu0KlzZEB0MvGxHx1sDZ3zjo9RkRWZhYAMpJS0wtAfmm2xfkPRGRjZgLAPqlms5kEAJUm+PLA4JBrdHzScSInrw5AHBHBlJRcNmVd4J7+d0u6WLkUQDhJki/JQJvUg9vlso6Ojc/pDkYoysvLz2afyrvq8Xji1uyOT8MfR1bSUxJVNbX153SxcoHH7Q4nkty/MDbrxswiDAhQaTQFDS1Pp5mZR75MOE7mnq4GkCkbTEUvX79ZZGbu7h9c2IhUCMKOUK+OSmWQxlzfYplhZh4enXDm5J2pBJAZG28s7ugZsDEzd/UNLsbI+lIlEO7V2WehBAmBqKio/UpV0MWaxkfjbmZ+O/TZdTg59RqA0AO6mOttnX1WZmZLe/diQKD6ghACXuj2UBmAWq2WHA6HgMfjXnUBDqcT0noVXAqFQij8iFZdgNPpFES0YwttpKyS9vkXVtY+nFp2Mnf2vrcfzcq+B+D4oXhT8Yuu3tUlO/Pjti6bbDCWAAj1lbJgQGi12kCFv/+Vu1UPvs7Mr3BrR89a+rHM+wCyZFNC0bP2V8tTszZuaGm1xeoNJQBCdmp0IiGwT6k8X3K7/Pvk9Dw3W9pXktOO1AEwRMv6S40tFvvYt1muqm2y6WR9CYAQ7zRtr/CGoKrg4PyK6gZ3fdMTe0JKah0AIxEhRh9/p9nynMsqqpcjY+TdYVsGXh8eGXUzIjL6xgbM+5YRHWe4pdaGFQII/R3M53Lwoc2elgP2ur52uP/3C/avnx89DhJeO0zN7gAAAABJRU5ErkJggg==" },
    Walk = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACLElEQVR42i3G70sTcRwH8Pf3uzs3gygtssCCwqLU8AeGpa7AnvTjgaU+6EH4oCeJQv0JqwjDqCQkEBIriiRCtoSpFJteuulteIa/VpxuJ4HulqU2Zbvm3acnvh69wDmHKIplHZ0vRqPa0qrHO7B44tTpOsY5BEEA5xw2mw0AOHbs6eruGSMiiqjRFBHRq3fvQwBEADkACnYOAAzFJWU3f60nKRBSVNG+69bs98UNZSYS35936E6/d2hWnpxab+94/gWiWMIYA2633n1iEtGDR487AZRHf8bNvv5B7X5be4SIaE6NpYmIOru6AwD2cpsgCAyAnkhkisorao/m53FJkvSq6pqc6Uh0o7T4ZMtYaHKh7lp9VUFh8VWuKFORxNomKivPNrY0t7Sm/mUwODgQBLHfjuzs3RnD+Obz+4fyDuTgwvnaUmFiVNLC4bBVf73hMAEIhkJQ56c/LyyqB6ud5wqPF5Vc1Ffi25ltAjFkCYAZJ7K2/P5hJoo2SqXSDrvdHnF73IHLl67caGpqat6Xm5ulqlGEZXlOAJDQotpajdN5xLIsDI8M64ZhrAakrz9C8jga6huPiaIAn89nzSjykgBg5fWbnodpI33PNC2rt/dtG2Nsc+vvHz2ZTBqSNJJxOLIZWSYA6AIAKHLwpSIHvQAsAHHOOYhIj2mafqaiIt8yLRacn40BSHAAICLGOV/mnMddLhc3TZMB0Ps+fng6Icv6hDy+8snjfgZg+T9uCRh8imAqfwAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADhUlEQVR42l2TXUxbdRjGn/d/TkspsOxDYZBFhpJhSod6MyNI3JaxxZhIFTvQKEOnaEZMZgzRGZxGo8iYybzwghgSM0HmR7IFN8qHH9scjAmMAivSyccAKSHQdjDKoT3n/F8vZIb4u3vzvHnyXDwPABARAcCuopLnzzQ0fef9+pvGwV25j58CsGlNE263W3G73QoAgfUIIQAg++Pqml7dMPkuPv+o7nDmvM3MpKrqf/+KooCZab2Hde+BJ+uiuslzwXCs8lhV2+mmH/qZmd//6NNLDofDCiAZgAuK4gKQif+RXX+6YZiZZeV7xz0A7n3h0Ct1UkpuaPqxD0DBu1XHO64PDEW9N/7Uvqz7aiR5a9obAMRaEqWwu3cgPBe6w1nOnDdVVcVblceaWUquPnnqSnbOQ41Rgzm4pMmp2QVmZj57vn0xPnFjoRACwmKzJdrt9riFYAix1WjAYrGkOZ07nSBCW3t7qOhg8XarAj5RU9O6Z3de1eXuvnnXUwUbyg4fflVKmST01chCKHx7JSUlGYY0t2malv9Ybm76zPxto/PSb8Pp92WozEyTf0/NjPn9n3x+8sTZmCm5YN/+hwE4BAC/b9g3tyXJBtczz1W8/HrFB1mZ6aKzq2tWj2qtwWBwkYhwf8YDO8rLyy1er/fKdGCetqambhQWy3YAsBW/WNazpMU4HDF4SZMcjsT4tYqjPgDxzxa/9MUdLcbfn7sQtFqtjozMrKKhkXH+/Q/virDYigWAaCgYmllZieFCS8tya6tnWdOimLw1MQlAa/Ocv3qtt3/Vmb1zc8ykEsVifSI5JQUT4+Mhqa/OqAA4zhYXEIK4t+farQR7POfm5TkhaAYAIkvhnou//Dx35EhF+me1tUc3JCYKwzDQ3d21AOCmCgCjf/mnBgYH6VBp6YNgwNvfT5PjYxNEBGYO9F3vCQZDwfT9+w4kWeMsmA0EMDg0EAEQUokIIzcGv62tqc59utBVAAA/NTd7/L6hRkVRYJqmFtFW/NFo9JH6+vrZhAQ7ig+WpJq6HAdgqGttmmpvaS5rb2l+dK2d3UQUNgyDiIhN3VzUYzpt2bxpOcFux3JkmaQ0FgFABcAASAgRYik9+PeAlJKIPiQi4pFhX6enzVOan5+/w9ANdHR0aKNjN68SEdavitZNVd41ZgaIEHdP2rZ39uzeWyiIxMXLv56bm56uYebVfwDOdcdtQ7rNtQAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAE4ElEQVR42o2Va2xURRTH/zP33kW6benDpe620FIQ6CMg0KbgM1BbIKkY4uuDqFEs0UQxVo2PqIUgJkaNMfrBmEBUtChFaSgEqJRtKdBCt6V0K31t26Xblu17t2zvPu7dOX7oLhG/6O/TJOfMbzKTc84wzME550IIcZ/JvGjH1i3FKxMSE5Rz1vqbHVdtBxhjDUTEABD+B5xzDgAbnt9ZetYx4JylCO7xidCzL75UCyArkiMB4ETEIgdwAOwOmzSXaNlSsq3a5w8QEdHFK62ecxeaxoiIrvcOaAstaR+Wl5dzzjki4rm9kgTGGO6Qcs6hxMSUNjQ2e4mIfqw44gCwG8Dbtja7J0xEjz3xdCUAGUASgB2WjMyPFySb3gGwGUDsv6XG4pJth4JamBw3hkP3LM74ijEGSZI2Vh6rdhMJemV32QkAWavW5n1z4lTN5I1ht97V5wwcPFThTF+67GsAqREpB4DMdz/4qIGIqKKyagTA1rn34c/VXWiaDguiF3buqgBQVnv+0gQR0ci4V0z7QkRE1NRi96VlZH65KiXFSESMAzAmJCXHEAD36KhXURQ3Z4ws6Uty0jOWxI97ZmG1WqdX5xfkFOTnJfc4R/xPPrX9h+2Pl/x8udU+VbA211i+d98z7aOjm2RJIg4g6Pf7dQZAlhWDoihYvmJFXHFRUd5iy0Le3dM9NdjfO7B+/YYFxrsUtF9r812qO1dRV1tTVvbWm2cnPT7avHmLZXnu6sKwEAoHMOXo63MTgMylmXerqrqiu7u7YGPhpmzOgIb6+j4ALZIkSwAgKQqTJCnOoCjjl+pqjzc126YXpSSxjZsKcwCYZACTtubmXpd7CtlZ2fGFW0ve96uz4fy8gpQxr4rTNaf/AmDr7OyanPHrSEtdHD8/Pn656vVClmXHQH/fJOiRJLM5NRFAImeMUU+nffJa21WYTMl0+HDlqurqU2tSUy2sra0dzU2No4yxW5ebLvZ0dnUH7l2WaVj/wMN5Qoh5jLFgKKQJMIZgMEAABOeMAUKMuFyDUNUgbLYW3dbaqmuaju6u6wjO3uqXZRmqd7q5vr5uONao4MH7H1oNIFPTNJNpoSnZFxQYHLwxDWAmWvZuEjQpcc4+3b+nY/8neztkWWHBUGgCgAtEAGC3WmvtY2Me5ObmLgaT3ouJT9yVkZ6R1NfvREdHuwPAmIy5ghSargc0LURZWdkeY0wMqapKuqYHAOhiTjhx4Xyd025vR07WSsOvR4/tMCgKLGYzv9jYiM6OdjcDNJnmkp0NDeeHioqKU0tfLn0EABseGUaL7cowgEEiAuccPs/0UFdXF8xmM8xmC1dkGYFAgAb6+1lIVcc455CFEIyIHEwyHIyNjVtQVFS0VA8LslrP9h397ZfviaiHMSZzznUAvV6vx6fr4djPv/hsaJ6iYM+efWmzs75ZAMOINDxF+vDATwe+c/7x+5F8IQTUGc9lANZILEoADF4hwkaXa8ieEB8HXddSGeAFEIgKo4Q55zU+z1RNdAoJIaKx6GKmt8fh0x4NsTdef63AoBgwPj7OXEMuHwBPdEDeRghxe3gKIf4Zo3A4zFJSUuynTh4/WVVVNTV/fkySIEqqqTkz9eeZ09VpaWkdejh8533+g+gXYGHKvFfXrFu3TmIcttaWqxT0fwvgJgD2N26deA/1YyEPAAAAAElFTkSuQmCC" },
    Sit = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACAUlEQVR42k2RX0hTARjFz3d33Z9KQfcQhDiXu1q2WUmKsWKwppD1FozIRsRYKpRBEgx7MBB6CHrN3gMHCfVWCSU4qIQtbIh/itFubdMUZaxtd/POu6+HbtDDeTh8Pw7n4xAAAsAATABaAYi6h37bByAD2ANAxMxERM2PHj+ZHui/cNZQZyKwzhOhVlX57bv3iw/u3xth5gyICIGbwXCNmTO/dnKxpeV8PLFSjCdWirGl5Xx2ayenMfPQjWCYiP4GDd++G2Fm7crVwCsAEoATuhz+a4GXzKwFR+/MAAB6+tz+6OJnRdWYP8S+KC2S5NP7wy5Jvk/xRFnVmBc+xkvdfW6/6PZ4Bk6f6ra8mZvf9fm81rGx8YfZH/LlGgC7/eiZrpNd5tdz87ter9d6zn2+XwSAQrHAa2urSafL2TQ6MuwG4NZ/Ria7xevrq8ne3p4mIpBYUSqCpmmIRhfysy9mIkeaW+rVyp4GAEazyfBTThVsrXbr9aEAiiWFRDn1fXNzI0u3QiHP70IhZ6wz1lifgQDsV6tCfUNDoyynKC2nNgzJb+sp84GDFwcHLx1Op9OHFKVkqFarFlVVLZVy2Ww0mhpdLqc4/ezp19nI83EAgNTpCk1MTm3bHO1hAG0AjutqsznawxOTU9vHOl0h/De/CKADAARBABGBiCAIwj+mQ2foD8+610fdCKtqAAAAAElFTkSuQmCC", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADE0lEQVR42o1TX2hTdxg9vz+3bRIbmqaVQmqbtqaIYNc2Wv90DoSVWP88aTGMKc4H3ZjgurFNRblMJrqVqTB8EH2Y22MeBBGxFm3Qqq0UJZ2yPdQ/dZ2xgi7NTXJvbnJ/3x6sUEXR8/YdvgPn+zgHmAFjDO+L2bvsxcyIiErL/f6e7sjqpUJqEupVETFipFSxf2BgOPX0SYwxliciBtJ1TkSspX3xnmsjo3l6B64O37QXtYW/JyKm6zqX2sGDyn30aOWPh/s2rOgIlwwODd+7Nz5uCikECDTjkxUKRRVqDrlWdS5r3LL1s41er/eUaZrPJACk0+lyh6hKKYd6e78aSYyOfA2gZPbZAOy2juW/jN4YahBcVhuGMUdK+UzsX7lSPq+s+nbH9h1r6moDzCpSIDF2+0Yxb9/igqeFEGlN06ara2o6v9y567vlHYtddlF5/7xzJ18zt/oKAHx45tyFqSIR/X1/0iEi+mLXNwMAPLMcuD/f2dtPRHR3/JHjEFHs7PknAD6S7vKKxlCo2Td2dzz3c9+hv06fOtn2cVck+DSZPFLqcnMAyJsZFenubswXHXXgB/327t17FzSHFlS6KyqCEoLDsvIcjFtTyanJjKXCqyNd89eu6ZoPBsy8EUTAtJFHMvn4H85Yg2nmygQ4JKCQy5mKC+66fi2e6Ov7ierr6+pt2y6+DAwRoaSkVE5MPHxwfejqmGVZkWw2qxwAsmA7sG1LOYrK5pRX1B4+sO8yABfwepTAAWT9NYF2y8yVmqZZUE6BZCFnPEiMJVLr162fe/q337cpReT2uE3lKP6KWnBl5nJuKSUq/VU0fPP8tGUY90U4HE4OxuP+efPqO5tDIWfy38ci9d9zmclmZDpjSCNjyEzGkKlUSiMiBINBZzAeF8d/PXa8qSH4B4QQAFD7yZZtE2cvXKKFLW0XOdc2eXy+aJnHGy3zeKMeny/KOd+08IP2i+f6L1P0060TAGo5f2GS6brOA3XBza1Llp2AprW+vYdaa8uSpScCwabNuq5zAG/ucE9Pj3gTH4vFnNe5/wEx3INrW8OdnwAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAD8UlEQVR42o1Ua0wcVRg9352ZZRe2sAKCCFJaMDErLcWNTYimaWNiCn1QXTCmYhPNGjVN1MaYxuoPE+pPfyg+UpsYiCKJRlvE0pStkYhQaV1Ra0mB8ijdUksD7QKzj5md+/mjQ2FRm57kZCY3Z07ud+fcQ0gFKYrCBIBxeyxqLMtKkVOKiAjMfB+AUgAOW0grvBbXTACjRDTJzFhpSETEzLxr957nXt25vWaNluZMY4DBnGpIxARQ0jTMo+0dF9o+b24ioiPMS4MJIQQAlAde2tsr+c5hSubnX9zbC+BB20OosM9BUZQNDQ3PegngT5u/+H0gdOaaluZSpJRLuyRiIYjMRMLyPbwxL7Bnd8UzDQ3e5sOfVFiWNUhEQH19vWJPHug7MxDTDcnllQ+1AMgBkAcg334uf8/1VlS2xJKSe34JxQARIKKbXkQEAHnuu7LbQ3+ekwsJi7fV+kcBPKJpGhRFSaGmaQDw6LZd/rGYaXH/wFnLnZ3bDiCfiACv1+vILyhs/OGnU7rJzAmL+eKVa7K61h/MzMws1VQVzCyYWaiqiszMu0ura58IXp6ekfEks8nMwe5T0YKi4oM+n08DgPv37T/wMzPzyZ7+eHPrV3PMzN90dE0DqLPj47TpAPBUe2fwKjPz4Za2ue7e03Fm5pdfe6MHQJkKYFXBPfe6WUqcDHYNtrR8dqmu7skdxatXa5see9yvao4dgLQzI2CahqNkTYljLpbkt9/a/2Mg8ELxpirfhqLCQjeAVSoATiYNJiGQ7sqIuZxpEcMEla1d6zlytONp+4yXUs0MIQhGUiLD7Y5kZLijRAKWZQEAVAAwTRMWABLQxodHwocOfTzi820sMo0EQ9Ct9LNtmOZwIPRb6PL4yFBYCOUBC0AikVgyTCYlYgnGjRvXHczW12++/soxAF77ev3X1VMBnAewEIlcr4kbDNM0bxlacwtzMh6Lw+VyFWRl5xz05OSeTRpGxAIEregJBkgBpOpwlM3Pzq7LyvIURCLz0HWdAUgVwN/9fX0TF0ZHKuv9/rwtmzfXAFQjiG5bNSwZmqrA6UrH8MgwQr+eHgcwpRCRHp6c0MNXrlatX7feowhVzszMQtd10qMx6NHov6nrSCQM6fF45OSlMH340QcT3V3H3yWiP1RmFkR07ETHkarqrVsPeL3lSmPjO3+FL45950h3WzKZTNmqUFU2ogtKUUnpzqb3m8rHx8f4ePu3bUTUycw3y0FKSS6XqzMYPFEzOHgub2jofLOhz7+HmZn/nVqPG7OtX7bum5qamnY6nd/HYjFaHjGyWQlgC4B0u2yJiLCci2sA0m1t5bLvUyGIYPfaHUEIgZU/7x9v5A1tMzXekgAAAABJRU5ErkJggg==" },
    Swim = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACF0lEQVR42n3SW0hTcQDH8d/Z2YHQVUQ+FFNnbGu61uPWooIQDFNnE9J1o7d6qRVBlAzFot6CJCUWxAgpsKYbZO7iYJqV1S7O3aebWrhWNBcltdzluH8vGdRDv8fP6+9L4+/RACQAuAB+/GM0gCw0J09fbGltOweg/lbvneFpf3DZYh+LqtqOagH6j43aHaH2E6cuwfniNVskhMQSiywhhMTm35PVYolk8yyZnX+3Rggh0fgiWSOEjI2/LNKFIvuNt3FzFZfL3fB4yDx8pKnhrPP55FtBzQ4Rl+Yyg0Mmk7r50Bnn5KupxEJiggKwCUAVgAIA8eXOrr0zft8np906BWAVgPiKrkvp8c4kJxwWI/XgkTFSUbH1ZyQciqla1cekYgGTJ4DN6vDE4/G5FpVKIxUJmAKAgYHBMHXP8DDUoTkuKyunEQzMFWz2UaNIKJY0Nh6W83gMAoHZgs3y7IlUtrs2nU6XUQC2KA/Ud+ySySoN+r43AOIAyvcfbNgnqavdbtD3rxsD4COlUrefX/qwlA14XdGr3de1CrmiOZP5ktLf7ev1T7sjnd3XtHKFsimTTiefjozcp27361mFfA+dSiWJSLyTCofDJT6fz6FpGsvpzxAKxQiFQ6XqagHH7Xax9NeVle9Flq3M5wscs8lkvdGju+Dx+X0Mw9TkcjnKbDZbb/botN5gwLWQiI+vJ7ENQN3v+/9n+AUF4vlKIVFn0QAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADdUlEQVR42m2TXUyTdxjFz/t/C1LdrBUmm8NaIK0wSgTChDUFo11IiTXFUeMQabaMJW4xmTdL5s2qxLkYMwkT5qyZi1u0MIrbEBBDV1MshDCwIKPYMT5UtA20KV9dsRSeXaxsi9m5PMm5OOd5fmCMQSAQgIg4IuJ4xhAVBwA8z8NoNDKe5/G8GGPgAMQCiAfgifoq1R61VpKUFN/d0+OeHHU3AngIQAiw/brS0gIC+OamRhuAdpQcfPvr8zUXnDn5SmPOrl2fXjM3TIbCESIimng0RVWnP3ekymTHyg3vfNvV07tIUXX39s0f0B8yoe7SN6NERDOzC+SfCxIRUf99V6je8tMjr2+OiIimvL61HDW3W6ebb3VMExF9ZboyhiRJ8nunzpx19jqHlvoGh0Nnzp0fTJXJDADSdquLzn5ntkwNDj9YumW1ByqPHmsGoASg3FdS+mWyXF7JRXsn8kJhAQ9+NRxa7AcwC+BFAPMAUjZsis8IzvqfArgHYF00M722tAJ87HashG0ASJ722geHyg7rX922Ld7pHHBfulBdC6ADgFyrKz1epNEULkfC1Nba5vilvdXEnTh5uuuATvf6D42NDgFjKD9SUajYkfLPzW622/ytLT/bs7Kz08vKytNF62MAAAvPCFVVJx2CUPDPiFSaGnPus1N7AOCJbwHVdZdH3CMut/rNIpWupDhhn2bvWxyA3oGRlQbzdXtkJUJ6vb5grULOG4Xq9zXFxSoiIoejs9PadrMawBgAjaHy6IcKhULu9XgDP95osEyMjtYBIIBXAyuT3H8eKxHAKoBnAHI3iMUvBwOB3wBMABABCAJ4AbHCXAA8wiEHAC+3dXvKu1KpNKvbbjMDYAcPV3yi1e7fLRZvXudyufz15uvfD/T1XE3cmpRffqTiI6VSJQfAWa3WB5am+ovc8Y9P/GGoMKTeuWObFgqFLC8vP2FufgG+mRnsSEuD1/MUznv9jyVSaUJm5k7h+Pg4eJ4hOTkFtXW1v/PE+Iy4uDh5Vlb25o0bRevv3u1cNJkuXrt6xXT58dSTTS9tSZRkKDJFy+HlmBtNloc1NV9U3+643enxeMVDQ4MO7m9IoN2Zm7eXsBq53/erHUALgCUAElHCFr1MJk8PzAZ8YyPDLQC6opu9AsAPjuP+F1Oj0cjYc2gzxv7FnufBcRz+AjWlhIjUj31sAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAE7UlEQVR42l2VWUyUVxTHf/fONwwIyuJaLIiOVTAGXMIii1ItiNUINi5oca9JY21Sm8bY1AcTk9YXa2qNtNiUlroL7iKLVusCiqLiVpRhkYKsyuoIwzff7YNQqefp3nNyznn43f//CkDyJhSAEEJJ2T8NTqdT9L+bTCYlehuEAKfTQCklhRAC8XoIhlIIKTGcToBxgBXoAcqFEJVCvJlpGMYIIAgYANQAj4QQPQIYC0wHyoAiwEdzdV25ceOXSZGRUX6Onh4jNyfX9mta6iHgMNANzF+4OHllYlJSkKeXl+uduyUNqT/uyquvq00ndFrMH5cLbrTt2LXnQWh4xO4ly1KOFdy4+UK9Faey857Fz5mbMS1metr+Q0crHM7/1++XltnDI2MyxIJFyTmZRw7OlkBz60s8Pd0xC7hXWm4/cTyz1GJx05YsSQ4MGDnMpbNbR+/R8fJwpeFFh3HseJatrvZZa3xCwrjg4BCvFStS8gAWLFqaknu5sKi1qrbR+eBxZdeuPXttvgEB3wMTgchJU8PSMw4crS6rqnWUV9frJ8/lN8UlzM0C4oFAV0/vTZPDpqUDSUIIgVLKCswaPT7Q2tLyorO1sbEQOK9pGgC6rluAhHf8Rk01m81adYXtIZBtNptblGFgKIVhGAJQoo+cEALDMOhdABANMhgMJ1AshLjVm0dKiWEYgUAEmuaBrpcDV4UQHQBRbp7eW4GlwFAgxBo4IfXnX9Jthbfutl8uLG7btn3Hw4Heg7cBo4GRSPnVxk1fF53/62rz9eKS9t8OHKmOiInNAKKYlfDhyUe2p46DWadrFyV/fGLzlq3X/rZV2ZVSqksppfdSvHarpO3TDV+cX7Z81Zm8S9ealFLKqZSy99Kubmg14uclntBczBbh5uauJX80zzcxcV6i2QTdOhzPvtCceXh/0QB3D0vKitVhMRGTB4VO3TlLd4KLCW7ee/Jq/77fb1dXVTTNX7AodNKkScMdDocQQMSU8Mj1q9esix1jtXp1dnY6Ll28UJn6w86DYBwCXL2HDl37ybrPEiMio0a6WFzkvbt3G39O3Z1XXVH2E1APxA30Hjy+o+V5Th/lQUAUmjYGXX8JFEgpn7wFKRSYDFKC8RC4JqU0DMPog0SfjAGESUqFEAgh0HXdB5g3wj8gsPtVt97SVFcMZGua1qOUwvla6+97+AyJ9nAf6FH/T+VTIF8IUSbAlBgUHJxU9uRxqd5lPwn4Rs+I3bB85Zroce+N83E4etTt28UNe9NScyrKHu8Fuob7vrty/YbPk8LCwn0tLhZz1dOnbfv3Zdy8kJudJmJmxuV/9+32D0pLS1sKrl554h8wymfmzFlWd49BsqamBovFhVH+/tjKbY6cc9mlSik9Ln524Fjr2AF19Q3Y7S8ZHTCatvZ2vtmyOV9ramysK7l/3z518hTvkJCQcKfTSe2zOjIzsyrP5+f9aTJJS+KChXGxsTOGr1q1NthQBu1t7Zw6fab13NmTF+vr62unRc+YETQ+0K+5qblJAEGDfIasnp0wZ7afn/+wjs6Orvsldx5dv3olHTgLuAGLZ8bPWRI0YaJVM5lMFZUVNbnZZ7IcXfYM4DkQCYwBrvRRdgHGA6OAl8AjKWVDn9QAlFL+vYYqARtQJqVEKdX/JSAAKYQw+rtxryPLvi+hV7/qrXr/hv/O/wKPumaNImWlxwAAAABJRU5ErkJggg==" },
    Climb = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAAB7klEQVR42m2QXUhTcRjGn//HGczcvBysuijoJrpQSjJCaxQzmSdkLiXWN+FNQdGKAi+Uuo1u9CJjZOBFsG4zcJ7K7NtiVrKLPm4sVGax3DlHd7adc94uZCOi3+XL+zy8vxcAGBExAFyNxhKRaCxRnXHOIQQHYwx/IxhjUOrqGmcyH6zMp2x5Q0PDfiEEAHAAWwGI2nYqlRIAcPT46X59rURERP2DNx4A8J4423f90cRk/pDa1QcAAwPEIaUEAE/y3tgLvVhxc3ndmp37/LO7Jz46v5CziYiGbienAShSSqzfpyhNmeyX0sxsduncxctPijbRimlR9ut8+dv3ReNNJmsCSmPNJdobv2ITUXLs/jiA8Kv3H50fuV+0d19ocHhkNG0TkRrrSVQ1PEMjd7XCWpnU7t6rABCOdJ0/2HH4AgAciZ+8ZloVujV8Jw1AASCb009f6uPac8vr9zcTUe0jRCS8Pt9u7dnr0sP0VAGQu/iB9vZIIBDwadrEVFHX3zHGnGqAMeYUDePtY21yemMw6G8NhTpkW1trZNU03VXDYMdOnbnJmfA4RAQAgnO4tl0pFFZQKZfclpY9nVIqni2/83mudqphKWUY/8G2bSznllFf79vGtjftvLQ5uGmHS67juuvN/8LBmJBCLi4tzP0BvzLc5ptnUyAAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACzElEQVR42n2TzUuUURTGn/uhpq8GE1aboQ+MEBJT03TG0RnRNIOIiKI2rfoHWkQre6cMZaZMpDaFLZI0UKg2RVGUozlO40eWTQh9aKVZaeqY2ji973taONoY2rO53Hs55/zuc+4B/opF1h0AjgEw/XPOgcMiar9MTAgBAKaTp04/9Pm75zJzLE7GGIiIAeCcczAAjK0YD84XLva0eZ//JCKqv9H4HsAOImKccwBIBXBoBTIsVkFhyZ7q7xNBmp3XaHRswsjNt7siwZZz1e4er88fzrHkO6NjAIBJKQHAVH3hklcnIv/LwDeDiBqbbwcAHHXV1Pk0WpC79nI3gA1SyIgvgIjglzzt8E9Pzc7ruTb77cDboenR8anQlavXBzQiGhwZC038/PXb4+2egYjdF/FCLKFYCh1Vwdl5avO9GANw/Ly79rFGRBoRvfv8NewoKWtp6+z5PBPSyF629+LSMxbxz1a5O4jIqDjv6jCbzfGbUraf8PUGaGBwhPbuP3gNQGpVTV07ERmV7trnANZLKYEIfvHDJ+3BL+PTlGtzVEW8MeXZHOeyrYWVAJI558gtKHJ9n5yhB0+ezUCI8qWWZlttlZ9Gf1Dz3ftTAEqIiEX3m3MOVVU5gNI79x4FP45OkMVe7Fp0cZ290FGwJj6ePB5PIDExsQ8AI8qKUVVVqqoqjczMGKfTCUVR+trbWt8oSgLlWSw2ABsBoLyhqeWHt+sVpWfvPoNVtMizM8dytrd/gOobbk1CiAMyLWNXqdlsNvk6O8df9/VqylrTEV3XBQBjWQYBLiD0/p6u+a4u/3hKyrbktPSsUml3FNkVRWFbt2xOutnUXKFpWhxjjKJ/GhZmgIiISSlDSUlr+Zq4OFit1nw5OPQh2OppDYHAOeecMR7Gf0QwpKEPk2EYoeGRkUkGICMmISFdiFjoephWG9foHELEMl0P0++5ub4/NwdL65Kck/AAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAADw0lEQVR42qVUXUybZRg93/t+pWERXMtcxOmgBcr/mlH+DMjQZbsz8WYu8cKY3ZCRxU1cJJCGLbOJxsRkMq+8MVm80AslLEBGGaxEtlXlRxZEMgZZCg4KKwhIC7R9jxe02DhEE8/N+3+e5+R53iOxOwwA8gAQQBD/AxoAYTr4fEPLh67hyuqaLwGkk9RiZzt3/ra3K4QuJQBYG50tP5GkZ8C7phuTzwoh4kSapv3FkTjflTD28PQtz8BSaDMcDW1FeKauvgfAIZJxshQAdftS9zsBZCdk/RQbAMiSipev+QO/q+X1LUZJ9t8bXNWNyfVCCKSlIcVgTL7c3nlzYXB0fNOak/8pALlbpjtymy9d8SqSd378+fEvD6YDW5Eo36mr7wZQtC81tflGV/e84jYanVe8ADJjb8Wucrt6bgdIsu7c+Vvvvt/oIcnvvSNz5rTnvuh09/pI0udfDofCEdXhvh0AcEpsZyieknuktOLa3JMVNbuwzEJ7SWuKyfzRxPTMRmA1FB26P75IkmMPHq2/9fYZ96x/KfR4cYWFR0s/25adwCd3qnvZS5LfdfYsS5n0OoDCpkuu+xGSG1FyfGpmo/b4yesALnT1eGZJ8r1G510AFpkgW8RSPt3R3RdQJBuaWrwArEIIHEw/9MmdobGtsUnfVmX1sW8BZJtMpsPnGj64S5JtHe4nAE5pcdlxuUVHyz5/9NuimvT5VXFJeSsAQ6x5bVl5BVez8gquAsjXdR0AkrLzi1unZvzRhz6/KrA7tmULAcQqZLlwsemHYJi8/nVbAMCbsUAiFllLKJweL+BX37T5gxHy7PmL9wBkSikhlFIAUFpWVpazthbEwED/JIDBeG/FGpqapimllAZAxc6G+vp6H26ENuFwOGwAHEopCEVKW5G9ymbLNY3/Os5+T98ggBlnJCLi342kJCnja6fTKQD4envdwxMTEyo3N8+clV9URVIKAJaaV2pKzWlpGBkZXvFNTd8y6HrYpetKShmVUsbHnbnL5VIGXd+a8830DQ8PLb2Qno6K8ooyAJk6gEq73Z4TCATQ7b45Ggr9EQRQHGsB/pMrRQEFRII32ttHj9XUHi8uOpIDoEK3FRa/ZrVYTP75OVXuKDXnWq0fUwgDyb19TtOgKRV+JuVZubAwryyWTLM1t+BV/aUXD1uFkAYhgRMnThZLKUHwP5qnBhWNYj24jiSjUWRkZORo+w8caK6qrn0jNSXVGImElSIh9vbNBGwHNhiTxMrK6ma/p69dA5AEIAtAMgD1by68h9NvApj8EzN6u8jtYSstAAAAAElFTkSuQmCC" },
    Fall = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAAByklEQVR42nWPTWgTYRiE532/zXYrLFUaelChWCzVHsT+HEwDCoIEoUhsqSLoxZ9UQfAgniNIQQ9CPYmXevVfS2KlKKJgNQ2NwYqFXgKKUay7qSRV2Gy/7/ViRao+p2FmDjOEPxARIiIrOXTwLAA8uH3zsogsE5HgHzAzA0Dby/zM0tT0zBKAtl8e/y6tiFQqpbTWCkCk0VljHKfRAIhorVU6nWb8D9d12/PF2ep04U3Vdd321bm1srt//9ApYySYGL/zlNkSw5BarcaJfYMnbaUimfu3roqIhlIKAFrHHz0JvMWq9O3cPfYiX/Se5wp+byx+/Wvlm9zNTP4AsFEpBWWMoWw2+93zF3lHrG/XnsTeLhGxWSl7YGCwe1lrGr0yeqmled3DUqkkAEAiQgA4eeDwSOHtvHz8UpEPnz3JvX4nif7kRQBKRBgA/XW6JxY/P/H4mb6XmTSd27svrM4JAFo2bNoWj8eONq1tMhXPs2zHOSRGEIbBjWhzNPR9n1/lpsYWyuVZCwC2dGw+cvzYiTPMBCJCEAQAANtuOA0AQT2A7/vhQrl8jgAgur61q3Nrx7Bt22SMgJkUABgjmplQD+syNzd/zfv0vvgTFmPHnnF8AncAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACaUlEQVR42o1Tz0tUURT+zr3vzYwY5M+9m6CfFFEUIpVGZtHCylmE/QPtCkvSSmiRQW3aBoXUqsyftMkWFukYiqGZaWpa2lg5hhTo6Hvz7jktfA2PFOpbncN3zuE737mXsD4IgAWg1M+fA/AACP4Dioigdbi4saV97nFL25zWupiIAED9szsajWoAyMzKrZyZ/S6f498kMyu3MsgFYf0tPZFI0GrE3uJS0mMRgMgDAJ+j4CpBSaS1llgs5vlFBIBE0rGKxWKe1lr8fI0CMcZkA7CUUvMAiAVgEQAgpRR7npcHgAEsBBUo36AtVZevNl+qrWtl5u22bScNszKGVSRiJ5l558Waa60XqmubYdvbgqbqVdf1ya7eARERqb99pxvAjdGPM8vD4zPLAG5er7/VJSLyqndAQhkZp4gI8E0lESEA2cfKT997P/HJJFMiVTV1s30DI05336BzvvpKfNkTGfowlSo5evz+RiDb70l7Qb6krMNlJxr6h8YknvgpQ6OT/HZkkr/O/5LXb4ZNUXFpA4BcpRSCzX+g/ak5h46UPXjZ0y/T8Tken/rCHS96uPBAyUMA+ZZlrXd+wFcAf7q1r+hgY0dntzx91im79+5/AiDsc+laBO4tALaqSGSX1iGEw2FncWG+oGDT5nMCwfTE2N0NOflTjuOEjTHglaVBACMAiJRSYOa8ijNn26IV0ULHcYyI6FAo5DKzQ6uPIOy6bkgpZQDSTc1NPe1Nj8qVUj/+7CKu63qJRCK14jiGQAYQAijDpwUgFwDbts3MnP6ZwRV2wA7vsW3tGV7rMABoQFLGWEg5/QDeAaDfugkja9dDoRYAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAADGklEQVR42qVUz0+UVxQ993szD2Y6RSJaxA7ERK0a0hgNE4miNpPWNN0Yl/ZfcEFM20WtCRNjNN2ZqCvjwljUAGIJRtFWu8DQzJQfGutIRqxUARU0SPyYYZjve6eLfjOggmi8yd28d95559573gPeLVZ5+UFhiQig1I499d917qnf2wmldogIAFjvzUZSAKAiXHVw/GWazycmWRGuOjh7b67wLUSsAwEzadt0DVEcCJgFy1oIYIwBxBKIiGMW5HtDoXiJWCwGAPRKBDkDisViBZyH4fySLauQAKRy5eoD/46M8Z+hp6xcufoAAHkNM6dC8W752Bjztbd2SUQmSVogQAOQtESEpqwshLGxbwAYAB0A7DxH/goREQRDi3afPH322C9NrUeDJaXfkwxoracNCUNCa50l+ZHftn9obGo9cuLUmePBUOhbz0oz0dDQYIkISkoX7+u7cy9Hkufbr44Wh0I/fhKuOjw48swdeDjqLqus/Nmn9U+t7R2PSbL7dmq6ZPGS/SLyhpXE68eabdGvWm71P5giyXPnLw6Xlld0pQaHneTAI6ekbGlXU2v7Q5dk752BdO3WL5oBrM33+/V+Fki3bP+yJXHzbtbOkqfPXUjfTN5z431J92xLmz2RcdnV83cmsnlrM4Dq+cgKQ1ZKAcCa2rrtLZ3xvuzw6AsmU4NMph6YR0/Gee1Gd6amdkszgGoP+1YvCwC/B1wXqa37teP6DWdw6LG53X/ftF2+nttQs+kCgM89jP9t6sQSgVIKSilorQFgxfrIpsTFK3+w7fI1Vq/f+BeAVVrrAs6bsMxWNDuWA1ji+UsByACIBheV1gOC9MT4UQC/AwgAcL1ynwEYmU1oiYihz7exrm7boUhNJJybzhn87wXRxUXpqUxGAUBxIOBOT2WDECEAiiVWIp4Yiie69onj9JK0Zt5yzo3s3LkrGo1G/ZO2DUtUQX/euMw/aAKkgS4qQnl5xWfxPzsjAHpf/Rz8KnGmsfG3np7uTx3HMYTIfOMzAASkz6+tVP/dYSiVgOPM2cMwgKXemXf61QGMARjKL/wHa5hVIP2e5fsAAAAASUVORK5CYII=" },
    Captive = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACCUlEQVR42m3Q0UtTYRjH8d/znjOzWswiU3AVo26WWFsQTWQaphddVUIJiaZkaEHoTV1UIEFEUcy6iSQCSYKojAVGNxJ40YyCBhYJCWpbSVvS5trO2c55z/t0Yd31/Qc+8AUAMEBEBADB4esDkwufn/2c//QkHbnWPwkgSERgBuFvQhMCAGoe3TsfZ45xcmbETn58YDG/5ccjg3EAXiEIAEgfGmoSwAHE308cP9HVEJh+9WLuaM/tfkiJ5w8v323vDAfGX04d2xWM3wGaBJhZAMBgX+stlmPqbNe+4X/0me7GCMsxNXAqdBMAmFnoRIRgbXXbju2eFhgFVeevDl881xIBFLbWbG6EYaidvo2twdrKNiKKUjjk7Ri5enjUv9+rI+8A5Q6gaasrFAEmA24XZqfnZN+laLdeH/Q2++s8+v3I09iH2UyywlO+4hIoEIEthfXZX4WKvbt92073NtTX76lq1qXNtpUxOTaTezM6vnAB/6lX23LjZNYMWSVp62bJwUrOIvdazeXSBYQgOIoBAJogKMVwr9PKsjmLDMuBLqXSV/IOf13KlNlS+QCsAaAAQAICQCn5I1f2u6C4aDm6vvgtvbyUNqin/WDnkUPFDiGEAK8KIIJSjtpUsUEsJlL0PVVc1uYTuQQrM1DpoSrllFjZBliarKTJjm0ynBLn8xmaeP3lXXQqdeUP0vH0Q7wlUUwAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAC7klEQVR42nVTW2xMaxT+1r93d/dk1JxBmrpUqichLk3qVpEgJRHkSBCnPPBCQjjoAyIEmZIQD3ghEom4PUlc6/CmTCpxq9Oq+yXBMcZlOk21uve/Z+/9/8tDq2HESlZWsrLu37cIPwgziAgMYPG6tUtXzpw2YShD4UZjU+rI0YsnAVxgBnpjfhZmJkGEsrLBq69dPphhvsfMt5n5LjM3cUP9ns+lpcVrBBGYmfLzhSEEAEw6f2p7mvkWP7xe175l/bwLW/6Zc+5Rcl87cxOfP16bBjDREAQAoi87wQkBgKZMLt8RtJ3ld8175aDi2EYANoDCkpKiTf+3HnbDTyd56uSynQAokUiIvip1AExDcOXo0hIzrvlB6/MUK/9MNGJ50YiV8/3wzIPm5yljgMkVI4sHm4bgurqe5iYAMo3dWmmOvXyTHsi6i9oyGW5vl8MBFABgR2JItiML5k569SYdD5WOmcbuTgBERIAdtRZsXjVj46TxIyrm/1UVe3q/1W9+ln0fjRQGAMGRbsGEcX8OG1NZal25eqfzfsvrR/uP3TvoOX49Aag4vn/h2RW100fB6QAcBgoBREz0gUUAPA14CogWANH+OHGg/sXKbY01pm2LyplVw8u7njyUG3Y1XHckYoWW0WFb+MhMAj1zapkLh/gB4lFbfTm0d9ms6qqh5bYtKk0hQJ7v61RaWqcvvT8B4GJvX50Pda9dtHV991z2VSgKDBIaGq5UcHMhxeO2ZQjSzDXEzHlaQ4YgHY8Ly8sp6pYhoAABDUhPwZUKCkCoNCWTmV+YlkxmKFSalAJcL4QjQ+heGCE9BdntcVeHFxARA1AA5fP9uy9wnICDnOrhga/AX11P9C8aqOZVl9dAWLOFQYLzLkAC0Iq1YeCPSLSfyralhNJgUwdoabj5+OXyRVVjd9bOWtLzaL9s8P3lADLguxnc/C/9JPDQQgRAWNbfC6uLN5UN61cUKgb9pgIDbArg7Qf367+N2QOBlOe+AU8Gdj/LXeuzAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAADx0lEQVR42o2U20/dRRDHv7O/CyilgBG5iQXOBWi8VWJsqlKwGBM0RmPaB/XBaNSH/gPGqEfFRE0aq0bTGIsmEikPNkVjfZFaCBSaaEVjkBQpFxFKMcg5nPvexoce9CSlpPO02ez3szsz31nClUGCiC1zKYDH2tpa9t12a2M5saXxXyZWhs/8NgCgn4hizEwAGFsEEREA1DSFaz/89sR7C3JtUDP/xMznOLs2qE9+1bUQDFR/AKAmd5auCmNmur2ioigQqH5/6ucvUsyjnJz7TA/1v7Iy9PWrK4n5Hs08zlM/fpQK1Fcebqmqun4rqHCEAIDOY90vzTOf5snh11bvuyfcDWA/gP177m44OjnyzirzMPceeWEOQGdOI66g5eqBHTvK31z743OdWT5iHty7sw9Alec58FwHACr3tTb2pv/uM9HJw7quruKtfG0+mYDXCUBBsP7Gm0tv8JzF6Tl5amx2VAi6GAoZPxQ2vhC0fGrk/NjS9Hy2pLzQaawrqQLg57QEAO4G0Pe6rBAiW+AJsJBQMm0haM1axuTvkADAYAhPRLWRlpGFcCCEIOl7XRuPYzfXWau0bQCwZ20t1kwmASPXXZtNdQDw+P+LtVW2VcuERxqIRmNN1vLT1vIoEWaYQSSIYJnvffLxu9548dnWXdVlBduCgbCXiV/kC39Gpes6mvlyOkTEWkk3EAj6hb6i6dlFtfRPNPFJ99B47zfnI4JwhgCUdLQ2fPxdz3NPedsTQDwJmMsJwnc2N5i0ADPgMlB2C9SlJXQ+0/flwMjyQRdA7SMPBJu9cosfjg1NvX30woTjOwGtOe15NOMKoThXcAJYWfaN4nrXFYU6m5x9+WD7zvYndoUfvr+yeWBkudYF4FgLwcrg7EQiPTB2KQJgJjdSahPTMgAvtw50tMV62h41sBYCgOMCgJQGlNYgsFtU5LGWJqnMliOqXIfg+Q4LQS6lNbLS4D/bKMNAxiCTtZxMKjAzEZEAYK8CFFljLRFBKsvIGEhl84DaQqb1xqYADohNxykPCBwAAKFz2ozMByqLREpBKkvFxX7G944bIchsATS+fxzFxcWZjDSUSGvIvJRJa01pSSyzWRmPyxYADXkN2PRnspahVLwMcGQqbVgZQwDIBRCbnllcj8YVPdTRFgoEV981ED7x1h8nE8glkuFQTdnS4gItLKt1ADE3EsH8oUOX+pvqBhv37g7ddGf4um241iBCYn0KJ879tfL92dX+SATzGx4rhSh8fvcdRe1l2z3fWr4mnhCEWILl6K/x09CpTwFE/wW9butDm19MGAAAAABJRU5ErkJggg==" },
    Nvg = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACC0lEQVR42mXST0jTcRzG8efz3SbLDVKDXYrQQWxIYgtSpD86CxH6I0VUsBYF5qSDBw9hUi6L0CCiKBZDJDzoJo4EgyFCcyAF1eyPLKqt1WiQIzZpOX/bfs7fp0Piod6H5/icXsDfiJkFCcK/CSHAzAIAYX1ICMGKogCAec9h6/4dtWajwgrFPkTjr6cCQQCfSAiwohCESgCA3nrhyC1XaCIV4Cg/4wgHOMKz/IXvvfL+POA4OgBAL4QAASg90d8+fLGv+0y6+AsBjz/O+aJ2jRgajVpqsbUZdWo9XDduj/mdIw5YTh+8PlZ4yYOLT5bKqrcOdYz2xTwcYi/Ps330SqyiZrv7/o+n6ZHcC95pa7qJ3rdDibu5GcXQbOqst7f2eDnMbb7u4Dnf1aCHw1xtb+wxWM0dj6RZpWvhYUJkVpexRqvIpwtcQAFZSNDKapTIAkvIQEYRpZIGOcojk1+GKrmYKq9tqWvcfaxh7/Sd8WRWvVLWcMpq0ZsMlf5h79eE713m0mR/V4alTVOXHz8gALqazkPu49fO27BSxJvJ53FJlrQEwmaNLrfr5L6q3yUypgfHvWHXTDuRILDCum2ttb31Z5sdRotpi0oRYDBkFBENfUwvTMy5v/vfD5CgLAEgEsSsMACYyuuMTRWVhiqARCqWjGTmv80B+Lx+vEGBnOwURP/TICI42blB4w9rmev0LlPcTwAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADRUlEQVR42l2Tf0zUZRzH35/ne6A0cVzdXfIjtrJzAYFNErkITeR2c+VE148JLtraonK1ZTbXiOavrVVTh21mIps4mQ5n2hAFimXBcQwVJ4fcCqIl5Al3Cru75Dju+/n0B9ylPduzPc8+z+v9z/N+ER5eBECJCBsSDPLgQFjAzAqAzO84ED8rpUREICIAsBhA8vzjIIAgEQFEEGaKhcQClNIUs86JAEoLN5Q68teuWp5iNj4GAvnGJib6nFfcV5t/bgPQrjQVZZ0VAJ6DlQKAZS+WO44fdjVN/iJ/yBXxi1PGxCljck380ikjcsB58u7z5fY6AE/THKNIaQqsc+4bX7z/3Vs7t9mipOH6zd7blxta/vaNeJUQKG1pOr/05ivpBdm21GkO4du9+10XdzW8qzTVDwBL1n+ytbVVfpfaYKteWlPRDGD/5pq3rx0aPDt5YPDMpKNmax+AgyWfl7fUBy5Hf5CbUrzj1YsAHoc568ndRyYuzdaGO2RFleMUgKLKup2dF2RYvpq9IN/MtkuzDEvZ0Q+7ANjy3rE3nphxyde+c7PGrCd2YcvR7b0N0if2+qoBAJkLMoyOvUMneffU92wuXLbPWPjUvtqpVv54uI4fyTA7AGRuPPbBQKPckPX1266qfyiiMXTwtB7/21A0LIlEiHAEybwQohihmfvxSiROQ0K4jyh00u7c8qYtdeQU5xXlLxke+dPi7x7qSrKasvLXFGUWbC5ebasoXc0pC6mnsd05dKa7ZUWlvXpTdeU69+hA9KePThzTZsYDg3dDgdzljlXWZ4ueywno4VTnnqb+0SnvAoMpKWlswhtuO3ja07vnbE/J9tc3bqquLBs3BOnHmlNtf7Vd/4xIKQhzXu579iMv79hiszxqwlD3wO2+pl/H7nn9BqVpZEm36CtfW5OeVmBNHRm/ha5Dza7+w+1VpJGb5spALCzW1HU5n66sWFv2TGGuMcVkhET0ueInEPw+PzyuG5Oe0z3nRzvcX5Ki34RFxas8H5IAoMT0gnWDJTsje5FpsZkBCt8L+vwer/tOp+cSgA5SFBEWBYAflEmRIoYgJlMygEUAFIDAfzIBMfj/NsbuJCKiDNpDOnNUJyKKgfHZv209kF9Se1LcAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEh0lEQVR42qWVe0zTVxTHv/f+KFJ0QH1Aa4ZSfEDFtkDie4iIrzlFDMNo1DibbG7gYozZ5mKc05k4DW5RiVGTTd2YLLAADsGIKAwfDIsCggV5FNYpFVGsOCjQ/u7ZHzzCFhb/2E3OPyf3fHJz7zmfy/Dfiw0LGpajYTFi0YggzrlgnIEEgai/ljEGxhiICEIIPhL430DOOBcgAhH5AdACmATAd2CvA4ANgJUx9hKMgfrBYiQg45JEQpbVAFbPjVsSO2/5wjBtWHDAGJWPFwF45ejssVoan5YWlNSYs69fBZDPJW4Xshi6lkEg5xIXQhYxs+Kik7d89lH0zPmR45XwRQ960YseAAxKeMEbSryCA2W3brb/ePh0SU1u6Qku8d8GoWwYbO2Gg0l7N+/6INzDy4fVdtS66m5U1t/PL2trqarv4wSarJ+q0K+Zp9HPj5xmGGfwfNr7hL4/erLy0p7vDnGJZwpZcIlLnIQsYtd/nXx46+c7jK0enexyVpb1B1PK+evHMqtJML9Fa5aqNaFB3hVFdzqKv8ksKfv15t2/Alz+0w0zxs2JWqDpUHSFNF6rbGQSbwKAwIi1MTlZ8j1KpSKx4rCpAsBaACs3pe4qz6IKkUsNdIWaKZ3MIi41qRzAKgDxsV9tLk+XzeK8fJt066IuAgiUuKfn+0lpezcqNWrvvLSfrXlJp/YkZiTmwum33/TtrmU2tONydlbLvbpyh1Y3xS9odujEursWFrxo1ZFbKWftNGX0rLnhUWN5iPd487nCDkSaluedo1Kx/c/T3aMnqPZzDwkAdAnHPq5MoyoRn/NJ08CJVm3J/qLpJ7ovFh8zVQIIlRQSFBPeOHDgUXp3KhUL3daYS7yHXHCKXijcnNwcfODVqUs4wUCQXfJQX3kJBbrghFt293cIARyAwsXgEF2QJEnilvSSoorfy16EBxm83/oyYb1wy/GJGYkND66YLbbuFrZs9XLtxrTdx7dd2Hdcv3K2tr6rgdkKaiwZGRn1sluOW3dw24ZxQYHKmlLzi7q0m4US3OJRe9vzsGkrDKEzI/SqZ65X0wt3Zts7G9uqnN4ImRA+SaObbVSN1QeqmjsfwZx65d79MwUnMjMzQ9/Z+97+mOQ4Xe0LKyv6NL3gucWWwgbmdYlxx9sp6/aZjEryxLUL+Y3XT+TkOOvbun3C3jROWWmcCADW/OrWlw9s1T5a/1Hv7jElGBMWBFv72nDryMXq8qO5Oxnn19jg/JIQiTM/XLI7Njk+IjhIy+wPba6mO7UN9cVV9nbL4z7GJKaeEeihXxyhmRwZMtVrmmrUw+ZGueJ0YVXVqauHmMR/IVnwQT2BcU4kRLRmoW67YVPUwtA5Bv8AdQAkYhB97v5h95TQQy60PrHDWv7wmeVsSXHr7bqTjLMiEsQBiH/IYQDqDyBOHT1jqToyKEwVOD7Ac4xyFBGht8vpdLS0tz2rsNU+vmG5CiCPSdxOI8hhmL6YAAFE5AsgGMBkgPsCggB0AvgDQDMYczAGDJ7sdYIF44zAGAbcOCTYoVw/6LWC/d9fwN8YOCcaVRJWNgAAAABJRU5ErkJggg==" },
    Radio = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACBklEQVR42n2ST0hTcQDHv7/fe2/qM3tDy+WGI2u5rSJmERjU8mIa7iAkBCPs0J9RIASFFHQJOgb9kaA0qNUhKCWNaFhenF2yCYphCxGSl9tcU6fb3tvb296vQ10K6nP6wuf4/QAAwZ+Qf2wAIBwhgCiJTedOtV6lJn4hFkutAOAAUEJgeDzuXZ1tB67PzcdTxaIeAwD70MPLM0wdZt5mRz+AbYLAQeA5AKhrOeQeYPm3bPD+hWkA9STg995+0Hf+0vDzULJSqqlKxBMfu3tfnAVAnt46/ciytfKgomrZzq6jtYGLfXepv2Ofb+PbFyORyqC13VmR2UjvHnvWEx57ciacXlt2HevwiEvyIluX5dLJdvdxkpy48uO7LFeVeKloLlO5hYSht7XYRfAi3o1O5nY2bDetriyX+LLNnK2aZqmqKCxfKDA1l2WFogFdSzMUGEqZdaKpGWi6AV1ToBV0ouWzoJG5+FpdbY1pIhLNuhz28tnokjoUmkqOhD4lZhd1xVlfUT4+JedsFomf/BxbpcGRyGiFuImaJYk+fhlWCBWiXb3vvSeujR/hYESDgx+UassOwhsKF3wTDQGA/WZP8/TXV362x2HuB2AVeAqBpwBg3eu0DMy/7mY3Ap4ZAHYQQgBB2O/z2u65XNZG8utbDgBHCOBq2NLoO2y9Iwhi02/33zTo3+4n4bnPQ4qe9/gAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADRklEQVR42oWTXUxTdxjGn///lI5CsUgLBUoLdlDAGZ34iQzaMEUN25CQU5MtmZ+gu1gyPy70qtvFkqULJluMuDK3xAhejGw6nHFj02SIES9EN4RJO1mZX7VA58GVnp72vF5InVm2+N68yZP3efJePD/gyTDOGTQCx/NGI3BwzgCApTTGGAMAPQDbnPZfSSnNBiBzzsNSacYt7vpuX/vugOPFQrfAGTyef0KIwASBo3SBRez4eLd/m7u2C4CRcwaIoijUv7LIOxXoJoqcoPKywk4A5R4POBExImIiIAAoL7Xn+0j6hqZ/6yRXdanX6YQGANZeOHkgRLFu2rN19a/7tq+71vtZ6582i6kx9YG1MPuNr4+2TezZUnd9/466YVJO0YXj79wH8KqmwbWwxVW7IO/q6b6pgV8mZwa/37U6GrypRqRHze7GqnoiBef6/YYNa+yFzZuqitZseH9w6LuLky5nhXljnb1FaHOvPFhTX2LzHvr2lvhajXnRy5mG1vdO3NghOis/+rBlo9hUVW3ico7vq4E7Te6VZr38iM5eDEyv37Q470FgIsEdRXoDZiO4HforvtxhmCcNj8VDEUVp27ai+Pf+c6HxoZFQ6/bq4rv3wop0Yzy+zJFtuH03HMesBHuBNksjyzKRLENNJhGTY6SkJUBqjKnRh6RqC6CSDupMGIwxlkgkmSxHoRKIYjHMxmLEx/54IDFVg9z5GS8MXr81Yyyxag36dOHTjr6JMqvOXGb+2/zJ55eCufmWtBxLVtrAtaCUZzJqmaJgZDwyg1VLTB3h/r109vDrU8sqsi9PD7ybHOkRE+k6bWdjTUF7Y21Ruy4z3TfWuzMZPv+2usShv/zjlzunQn1bqa4q96hwJxSNOqy6huaGFXlXhoMPz5wfvR+PK4krN6VDQ6OTh/0T0g8mgy5pmZ90HTs1EiyxV6bvaiorPtk7eO9Iz/gHEEUIi0vneX/+YjON9mymovwsHwAHACFVJCegAfCSzZJ9LHCmlX46sp6WLjR5RRECnlQaJtfy/K69b1X6bZYcUeAM9AwsHoALnKHEanLve7PCv3aVpQuAcY4HpHYGAOv/wMT+BVNGyvv0gDNA4Oy5OAucgT9jfgyzulBigcJDcgAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEeklEQVR42q2VbUyTVxTH//c+TwVsi7RAsSBVKc43nKyL0w0zI4vOOjOZQ1DcRjaX7YO6RMX5kmWQuahkzATmC/gy56JUxcgmmS4qzk2zZMoMakeU1xYEK7SCRV769Hmesw/rImFm7sNO8k9uzr33/HOSe36X4XGwkACAQvq3ePp5zhgYw38Oxhj4sAvCEJcIApYCmAWgA0B/aG+4Mw/l4wDkEDABQDOAIACGfIAT5XNwrK48sLHjysktvWMTY7aIIv/bnQ3vQiNymM3GLZdOfuY/tW9NBzhfQ5TP8wEOgTMAsJdu/6CelHM0cKsoYDbH7AKQCmDUkE6E0FoHIDXBbNw1eKdMIvkc7SnIvAPALnAG6IFoe/r0crm9nJSWomDWa6nV4y2xlSXbcpxTJyWU5M4ZGy6KHKLAkTtnbPi0qeOLi7ctvzUuMfpU9sKUarn9sBR0l9GiuZMdowADALxx9pu1bdR/iByFi50AjruufNFJdJi2r02/CuAlAHNCenFH3qtXiaqo5cKGTgDHHUXZTgpW0A97c9wAMpFkMRb5agoluv2JHBenrfx8Q0YNPfqa3D+u9MaZ9BWZ86ZVVR5Y5a4se9edmW6tijdpK1wX1nfRo4O0dfXsGvPoyNNKS7Hsu5IXSLIYv+S2KfHJxliNpq2ptef+/b5g9vxJFvK3YXPJL05rYoy+Yt/79owMiyUje4alYu8K+7h4nW7TzjNOGujHsnlWyz2Pf7Ct+W6P0awdYZsYZeWjo8PDaISEux5vH9eIzGwUdMzjUaout3RvXDk7CTq/4NjlqHXsOVULU5Sw6Z2U5NM/t3STp0uJj9XoRZHxjvsP+miEitEGTZioUpCxoARJlkGkMlkKsCCCTFUZKYM+AOGQNXFgYWZgsAeyFCAmCExVFUiDA1BBkGQFTBoASGFiW3tPQHkowRip1ZKsKk2tXr/NlmBaOMtkLDxU0zR/VkLS2yvSUiH3o7/+jlJ45HbTwtlWg6gPE5prvQ9UGarJoNcFfb1weQYD4vU6T2OTu1tKTDAZxpi1EUerfnfZbFbT5pVpKQvWnL6UlXfm7LL5Y54FgGPnO262eAKB/TvmzVAfdsBR3eo2mw1hCXH6qMZmZ/BmS38jACw5WPBKK/1RQDvX2uoAOH4qXdRJtR/S+remXAOQNvTZbMi1XaWbq6h6d3ongGN7CpbUqTc+pn2bnm8FhDcFAJ2+bn/K3Bnjpk1OtkTVNdz1ln7X0PCwxy8fv+i5bJ0QdaSrs6+Rc+Z+YeYY33Wnd7LX69N+ur/uxssznzHm5aY91+5yClu/rT/bds9fir8mDwvWrZhSf+/iR3SpzB6IidZ9BWA6AP0TRk8PINVoGLn7t/L3Aq6q5bQuZ2IDADtnDKJK4CeW4nzW0fqSkeF8c2xURCRn3CMK7IaiEojAACiPkYVegbNaURDbf71WK3X3Bn07y13FJ5biXFYFcTYEURGAZjGASCD4PYCuUA31CfgCgFhA8zqA3mQEKxuBwHAygbHhmacBFv8AMvu/v4A/AV8L9JuR2OBoAAAAAElFTkSuQmCC" },
    Armor = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAAB/0lEQVR42lWPT0iTcQCGn9/3G2HpyFWUMyUxRmFLkg5CSblEpH/4J+lUZEY7WNnBCPojG1LRpS51iEI8RGDLZRc7JRWh5bScWnOSZH1mDmyba4P8Vu7XYRT2nt7DA+/zwv9ZVlpW1tT3emC6f2BI37HbcQbIWAoIgAKbbVdddW1N8bYSe1VVZYXFsloDRSQSSfX0PH0WDI4HvN7uJ58ngy8BrA86uz4qpVRKKTU4PBI/2ui8duTYiatDw6M/fqt07nc+mgCsAPa3o4Fo8JMe23+wuhUoWWKwvWrfgcuTU3rM538fBbYAFPmGx8J9Pn8cyNeEwOPxSI/HIzUhAPL7B/3xN+9Gw0CRCSCVQghNIytrlbklHtYOC6EAXEppN8xms5SSxUUlADRAGcmkMowFLZGI4Ab118cNKpFICCOZlD+NBQBMwPzMVz1is23eaM5eUyilDDidTlM0GhVSyuRyc3Zh5orMjPGJ8RAwD6CdbGru1GfD6vwl9wsgb8npPPeV66+mZuZUg/PUQ0CTQgg1MvZhNnd97qGa6ppNa9flVHwLhWI51pzi02dbbtXV1Zc+7vbG7t653fzLMHShlBJCCGXN21DbcLzxpsOxpyAc/o5AsNJi4Xlv75eOjvZzc6GZLpfLpaWH/xW27ix33LvoatMvtLZNl1fubQfsaSTN/AEqn9j58Nh/lgAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADBUlEQVR42m2TW2zURRTGf2dmtjRc6j8NGyVNTEoLNCHqg5HSEsuliSZqvD2IykONIiKCRiUxQWO5KCHGF4yCNIYoiYIrGqiIL/CgxbTd1gZCL9pWMRRjWi9dtmK7l5njw25XY/y9TWa+L+ec7wwUEGstzjmMMQBlUfz6bfvfOdDz1oGDvZULFz4LzDHG4JzDWgsg/IdyYDGwdv0jG9p6+y5MapGevvN/PPjQ+jagGagG5pRUIgJQ98Smp08eS3wyeq4rWRIeOZr44YMPPx6dPZ/rTKYSxz8defzJzSeAuqIW1t1x1970dFZVVdPTef26M5netPW5L4DVQNO251843dHdm/5zxquq6tXpnDbfefe+UhUbHtt4SFX98fbTI/UNq3YB9wAVxpjZmSwA7m24ffVrn7V/Oayq/tGWjYcADEA2m/GgZnx8Yqa785u3nXOnrLXpEIIJIRhr7ZRzrr2z46v9v/42kUHVZDIZXzIQEQEhFouZKIrm5nI56723QACC997mcjkTRdHcmIsZRBBRAXAAIRRaCUFJpVLBOednzYuocy5474MPWnhbvDAFoSenkM1mi2n+P+Xl5ZL3OckE8PmCkwNIT6X/SqWnKYvFFsBMRT6vUoqoSD6fFxG5LhYrmz+ZusbUtanpUgUD/f2XRoaHqamtXTQvqlxnjdFEIiHFbZNEIiHWWp0XVa5dumTZDUODgzrcP/hjoYdCTDfv3PvG5cu//K7bd7QOAmsArLWzawvQtHPPvoFLVyb05V2vjwE3GWNAVUVVpbq2bs9HiRP+wsCwvvjSK0PzK6ItQByIV8bjW3e8unuo7+J3evjIMV+zbPnu1tZWo6oigKgqIhLdcuttbz61eUtL/Yp6OzDQnz979kxnmYuxprm5saa6xnb3JMN7be++f/H8t9tFZFJVjfzzJURVtSK+qOqZ++5/oKWxYdXSqqoqCcEzNnZFu5Ndo6c+bz88/vPYQRG5qqoC6L9HLSJGVQPAihsXL3l45crGJgSSya6On0a+PwokRYRZMcDf45pxAJRxHPUAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEDElEQVR42o1Ua0ybVRh+zoVeKG7JGFM3hh2UliWOkbXAhsYm02QaM9H4w2nc1P3QLNlEk8XE2xqnGcm2oImaOAyGGWOcmYOMdURkREESWcJlRNAG2pUPkIsSLlJa2u+c449+5TJG4pucfDnne9/nPOd9n/cFlo0AYD6fjxJCwDkHgHsAHH/xpaPXD79ytBHAcQAbOOcghMDn81EAzIhdbYQQMEpTWwZgV67Tef7qtUZNqqRdafBrdofzPIBdADgAMEpBCFnFigBQADYC8Jqttu07d7rynip/+qEjh18uzNux3RLSxhYpJbBn32cOhrVo7cWve/3+q7/92R8YjEbmhgC0AZgBQKCUIllZWRkFDxZ+8v0PdeO//xGIjP89nSKlbrS2Txfu8XxR5C6+0NLaPp06n5iaVX2BgYXvLteN78h3fQzAppRaylVp9VcXw0opNT2/KMOjk/r1n1omjp2oaAXwBoBNADIBnDj2+putzb/8OjX016Q+M78olVLqsws1IQCljDGAMQYABy7XN4wldF2erjzXnmO3nwHwPIB8QgiSi6Yy7wJwxJ7rOHO68my7ruvyUl3DOIADjLFkYgGohC7AGSOapkW0cLgqLS3tHyklhBAGjkpWi7EAJSQQDg1mjgyPehhjJJHQZcqB3llts9lMbTYbjcfjVAjBDMelJYRg8USC2mw2ZjKbjXi1VOYUQ+N+QAiFSCQCzrm8q74AyTlXQggoKZIHcvnnEkOllAEs8X9NLgevBRS6hDC+6zBbY0pKKABxXawBjEci84m4AAiFxWKxmHRdJ+sAE13XidVqNRFKzYsSiET+TQBYXAk4NTI6MqcnJLZtzb43FovZOedqPUDOuYpGo3b7A/b7YzEdw9rQLIBpAKDG67WOmx2hyYkJeDzF2Rs2bzlYVFSURggRRl8v9TghRLhcLtOGzVvK95aWbNM0Dd3dnbcBjKTqkJwuVmvFl7Xfzoa0MfXeB5VBAK954eU0OTAIAMoYg9fr5QBePVv16e1AaFh9Xl07a7LZKgghQHL6gBpBOcVlD1/7saVNdt7qV2+94xs0mSynAOSvYJhrsaSf+rDy3EBnT5+q9zfLfd79fgA5BgZlScUoQgiZHR3WxsbGJ51OZ0F2WVnZJren1B0Xwj0YCmZSyksOlj9z8u1333/W7fZsDYbCqKmpvvlzU+NHlJAeqRRZpXCDqZRSPrqnZN/J5w698IjH7U7nnKGvv38hjTM4HPnpC9EYentvLdTXXWnraG+topQ2SSlpSpZ3VjEFmp+ekXFo/2OPP1lcXFLgcORtFEIiGAzO9nR3DdxobmqYn5v5hlIaklKSFY12V1mkQAHATS3pT+zeXbTXxDnr6ursSEQjfgCdhg9d2TAA8B+7Dtx9CAJhfwAAAABJRU5ErkJggg==" },
    Helmet = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAAB0klEQVR42pWQP2gTcRzF3/d31wuNHZqkaZogQTJUHZwcKoKDTYQEXG9wcBJaSS2IXRSUAwc7pNQ/ZBGKuLgKIkjMkYIhUJPSnGAcLDj4B6VNwoUmaS7e5b4OlZK6+Zne8OHxeMBfVFWVZFkGAAHgFIDTACRZlqGqqoRhNE0TdBC98+nFZ5tbxm6latSvXV9YAzBGRNA0TQAAmJkAIBKNxh8+zhZ36k1udSze2+/zr3qTH2RWSv7JSOLQFUIgNj09W3hXajEz92x2Xr7OtV+9ybe7/cGAmTlXKJrRWCxOdLBDyTzKvmVmXrpzz6gYNbta2zY/fNo2y0bNvnX77hYz8/LqkzzCYS8BCK+XKtVgcHL8zMkTl1ezT282G00PEbEv4LeXbsxnPn7+ktvZbZiJCzNn5YlQKKWMKIF2e4/n0otXKu83zMHAkQBASJI7l164ut+1hCzJE8FQJElrz198vTgbj3a6HYyOeiGEAA09OHBdWFYPx7xe5HX9GxWKG6Zl/R4rrOd/+sb9Ddd1h30IQWyarUAqmYw4jtul+8sr3xPxxPGe1QMRgY70AwwGGBhRFOi6/oN8U1OpczPnL3lkD7ns4h8fYAAkYDt93iyXdfwvfwACrs5GqwZqRQAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACxklEQVR42o2TWUjUURTGv3PvnZkmI81mWrHFlkFasCLa8yGolwjUTIqCooWoaHuIsCIKemihwvaFXiUqklIKWrAZtI3KVlJJazKdccyoXPI/997Tg/Vg04O/x3POd74D5xwgESKi/wUBICHxb0AqpYzW2puWPnpdVtbcDGZQqDz0JlxTc0kp1aa1lgBMggMz/3Xu5xs89MjTF68s/6HiyXObOmDgYQApRARmpgRxl7/M2VGwq6wsVO4wM98NPuy4F6roYGZ+UP4ovnP33jLpdud20zAzCSGQ4vevuFJcEmNmbo8zGzZ25559sYK9+5sNG9va2TXQleLSWMqAQcuFEF1NpJQAEDhaeKaKmfn2/fLYhi3bq7XW5tipc88Kz5x/HtfarN20tfrOg4oYM/Oh4yerAGRIKSGMMTQikLEgO3fx2NrPEb1yef6JysrKkJRSaG1cTlxLJaV4+/plcNWKZYWf6iM6Ly9/bGDchPnGGFJExFOnTB0+bIgPRVdvNkYa6s8PShs+4fjpC5m3SktKtbUgonh764/L9eGPryoeP1mzJHfRsPETJ6VVv3vDipn7NjVFxxjL+FIfJo/Hm11X86Fp28Z1RYCIAKDg3dtFyX5/ssfjzW1saCBtGZFoY4CZ+9L0OVmnCgp2r5kxY6Y7Gm3Ct28tEELA4/HEHcdxMcAet1t3dna6jDHw+/3o7/MhGAw5hw4euKiW5C+dl5k52R0MhrS17CT1SeqwbIkYBAJ3rQoEQZZAiEbfeZVLuqdPm+bOzsmbp6QQtqWlxV4vvhYO13343Mub9N2wJYD4n1MjSYJ/tbWljAoEho5OHzUSgFXv31c5s2bOFps3bUmXSqajB1hj8LO1FXW1tQ4lp6auXrgoZ73P50uOa80i8V+6i8FwKUXNzV+/l9y4fvZvtR9AbwCMnkEA2gHEiJlJSdlTYTeMMfQb2UhsYz21+rAAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAADuElEQVR42q2UW0xcVRSG/73POcMMwwBFmkYCqNXxoUKJTKPQMB0T02qbEkijPmgvtKQo0Wqa2jTeSrQGa2200RjaBkLRRCO1ZgCLRSoNAYN9oUH60FZjC9gyM8yNGSZzOJe9fBkMNkCI+iV7J2tnrz//Wg8/wxIwxiBxDpqrAZhCgIgW71nknQMgABKAEgC5qToIYBSAkeoVdzfKC4lJkiQAICMz+8Db7xze7XQ6s8AZrl27Pt145L226UjoqCzLwjRNvpDoP9U4B4B8AAfebfwwQHdx+MjRAIDXAeSn/i4+qcfjkQFs31FT29N5/odIIBQlVdNF40cnQh8cPxHSdEPcmQpTV3dPdHtNbQ+AF1wul7LgLqm9XeJcfvlk85mbIuVmKjIjBBFt3Fw5tmlL5RgRUSAyI4iITCJqamm7xWX5lYaGBpnmueQp608d+/izG0REvvCMtv/gGze/OdcZE0T03I6aS8/v3HNJENHX33bG9u0/+EcgOjNLRPT+sU+uA9ic0uBzO7M/XuFuC0ZnRCASE7vr6r0A3jrr/X6ciMTOPXVdu/a+2EVkiq/OdY4DeLO2/lVveDoufKGYua68ohWAjXP+t7v7q6ufKb0ny866zl/wtZ5uanI4HBeDobAFAJv0+ZTbE7dlgLNoJGJxOBx9LU2ffu7t6p5clePgldXbXAAe4pxD1nWd2Wy2nILCgiwiwujIld+qqqoue73eRGnZ+pbBnweKh34Z/FKCRLv21pujoyO/xoaGhrceOmS/enX0d6Jn8woLCrOsVmt2MplksqIoZBjGyth0LIMYw63xMUtHR0cJY8wP4OyVy0M/AvADwBfNJ48DiLGiotUAVlkzV1gYY4jH4hmqquYqikKyYRgbKjY8sc/pdGZOhWO06cmNRSVrHmlSrDYDABRZNtTZWQsAWK1pmq4bMgDoalK+Nz+/IDgdpwdXP5BV7va8NjTQH2KPrXe3Nze3bluRkyMREez2DFgsFiwHTdOQSCQgSRx3JifNl+pqv5OL15bkptvTpd7en5ID/RfjFlt6NM1qm4IgTksFAAOpqrpyNpnIfnrL1ozSR0tta4qKc2VN14Wu6xQOBSK9F7pH0hyZCRKkgohh6SgiiWMyEYvby8rK16qqatU1Tch/TowboWCQud3uPI/Hk8fAsFwodZumCX/AD7/fZ8j9/X0dp06fus/lWlegaRpjYACjZSoyEAiKotDw8PDEQH9fB0tFWAXAHwaXCP8GYTJA3AAwOD+y/hNzGmze+T+gvwDV/NBnbH59qgAAAABJRU5ErkJggg==" },
    Pack = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACB0lEQVR42jWNz0uTcRzH39/nV23PmjwUYszdq0sQdgmCoELJLjaCDkF0DEKQonMQdjCSSWHHoP8gtq4j1MTG0NUkcSHo1tI983nmfJ7n+3w3930+HbTX6XV4wQs4RiUiZllWemY2W9ipN9zan4Y7M5v9allWWtM0AFBPWjBVPfbrN29Pd48iKpUrYvXHuhA9Sddu3HoNACcNg8IYAAxOPnvxsVha5UQUrVU2wnJlIySiaKW0Fj6ZnPoEYIgxBpUA7enU8+zc25nHh0GXCgtLRCAKQoHSahmpdJo9evjgitsJzhZXlvMKgPTERGbsV3Wrn8t/4cOpIRWMgTGG4dR5NZfL843q1tFE5v4ogGEFQDyZHIg1Gk3he4fbiqZ7JCmSMopUw/B4EGzv7tldM27GACQUAMQ5V2JmnH+Yf1esVNaFjPoskn32s1zpzr+f+27GTc5DrgAgDQATQkStVst8+Wr63tjonXOLiwucARgfvzvIOc/UazuxxJlkDwDTAMAPPOl5Xvy0ccpo7v6VggcAgOZeI9J0bcAPfI2ICQDQACiCc9U77ESMQdqtln7Q6SggwHHbykHb7ZFMqiCm/D84m5vV9sjVEYtkhDDwEfKAgQjc93HpwkVdN3Tl29KyC8BRAXi248CMJy63265h27Y0EwmhG0a/Xq/RvrMvq9Xfdi7/+Y3Tahb+AZevFT4HJ1h8AAAAAElFTkSuQmCC", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADJ0lEQVR42nWSb2iVZRjGr/t53/Oecza3cjpLXTmQrb6EIcwcKA3BLxFz/lkfpCBY1pccYThkyI4kgoog0vKoRPkhkqhQGn2IwjhySnH/jse22hFFEd3OmWfz/Hnf5+x93ue5+zBrNfD3/br4cd038B86OzstIgIsq72n92Di+x8Gxi4O/Dje23foCixrGxEhFosJPAXLcRxEInjhVH/8Ji/i5Kfxm9FotMFxHACwFodJEAHAUgCH/vjrlnmYfaTe3L7rxhsdO1OT03mV/jNjAMQALBNCAAAtDrcdONiXuDY4LKVvuCR9To9PVNLjtyrlimLP15y8dl3u7+1LAGh7kiFYlgUATYePHk8zMxc8pa8O3/B/GxwNUmMZNzWWcX8fHA2uDqVUqRJoZubYkWNpAM1CiHmNdRs29Pz80y/HPFe67+3pytiEGmGHyDAXmEFC0DNGKa1BpfNffvGysEJVW7du2T+WGjkBAHjr7XfjzGyOnuy/s/fjA7f5KXy4r+f2iVOf3WFms3P3O6cBwAYAHWgCM4UjYXd06PrIufNfuQ8np6qejAU2BitXPi9Tw0Mjzc0vrWcwsWEBAAIADBtWICyprlHJxOWvz509k2GtDLEBsYFWysTjpyeSicsXamtrfZ8J2mj+1yAIApJzjOzUpGhp3fT+xUsDO5bU1EJrDWYgHA6ha88HTbt2tFvZ7JQlpYHv+7RQoBSk5yGXy0U2bd68joRAd/feuxPj6RyD6dX1LSsOf3JkTctrG1/JP5rWnleGVgoLG+gA5XIJFSmroxGnek566NjWvlp0tNczA8ISTqn4GL6v6vw53y2XSlD/KzAanutysVjQKohyPj+DfH6G5n+EQURUKBRRLhWZ2GjXdVlrvVDgul7gumVqbGx0TDBv8+1338zmJh/cAzMaXmxc07R2bf3yZcuxumFVeHZmhqSUGgCIiPBsXf3u7o/2fd7aujGqAw1mA2MY/5wRAIQgBIGGZdtIJpPyzNn+rsfT0xeIASIgsmJVQ8/rbVu2h8Ph54zRVbZtz4ZCIRcAlFLVgVJ1th0qy0oldyXx66Xsg/vHmVn+Dd7l2tjWLK5UAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEhUlEQVR42oWUbUyVZRzGr/t5nvPOgaVLATlKgSaISepsyy+pZFubjhBH1EQdTtTCChdbrdDm59piic0yUadOlJnlZms6830shaJlU8hS5OCBc+RweM7zPPfzcv/70DlHrM3+n+4P1367rvv/wvDfYgAIQDaADStXVb9YOrvUTxC4ebNP++b40XMA9jIgQQ+1jy25o6NDDuZMevfYiW8HBT1aRztPDAZznmjavn27snr1avn/YJLb7QaAJ+s3bfmRiOiPu4Nq58lT/Z0nT/X/ORAeJyJat2HjOQBTUlrpEcCEmGCMCdM0ywBsffqpohLbtqnj2LHx6soVN6orV/x2tKNDtR2HiopnlQJ4yzTNOYwxMZGRfrDi4mIPgIaPduy8fq3752QkGifddGhkdJwisTE7Eovb0bhKOncoEhujn3p61fdbdlwDsHHBggUumgCUJEkCIL2+a8/Xf6X/anB4lG4P3Kc74RExFE3woWiC3wmPiNsD9+ne8GjmT9u+3H8XQO0/DDDIsgwAU2reqPveJqKhB+PG1qbmK/5g9kWPP6tX9gcuKN7AccUbOC77Axc8WcFefzD7YmNT85VoXDW4Q7Sqds1pAFNlWYaScllU8dLyWTJAhw8d6tvd1nr/wMEjJT6/3+04th9AQUonZFlhalJzrVtT+/uMwsJb2xo3ly2rqHim88jBmQyIpIHBQFaWjwB25fKl2NKKlye/Vl05+3HjcGD/y8NdXV2j1LiZBQPZPgA+AjIOQURgAKbk5honWg+fXd/w5gPLsnPG1YTEmJTSCASzsoXLpYydOf3d1S1vb1vKAAgSmS5ngI7twAEgbMGEEAfa97SpM0vKXnl23rwAwGQAIEiiq+uq1n/j1x8AdAohlhEA23EyzjNA0zKhWwBB2ABqPm1ta6hbu740kOWFlBoIApBI6Ghvby9sfmeLiwDbcADTMNIxoaRX0eIWuM4RiUR8s+eWL6mpqS292ddv9XRfHxBCgCDgkl1s8eIXCqqqqubs3tW6JDo87OOGDcPkExymVtu0OQxDR1JV5VBoej4Yo8sXz2vNTY23FJ9fZQAsXQt+/sVXk1esrHSFZhTmJw1N59wA50YmwcPIhsl0XYdpWR6XIhWYhsaeX7Qo5/ylruWKotgAYFmW4vW4pUQ8DhKiwDbNAV3XwA2e2RIlfXts20QymYTtWKQoXiceH0M0FiOACYkxBgCO44hAwM/AZEYkHNsWpGsazJTDfzXFEibnZBqmpanJpCMEzp49w9s+++Sa7PMPAYCja3nvfdCy8NXKKu/IcDSZn59ncYOTwTllxiblNdbf15+wK8y8+g315UlVlQxdw9yyMuXDlo+LvD5/HgAkNdVfUlKqGIaGurV1ofzc3Gkj0REWHryXABBlABgRsVAo5DW4tbN+Y8P68vL5k2RZgmmakCUZHq8XRA+PsmVZsC0LbrcbBufo7f3lQfu+vftcElrC4bDOJpz8aczl2TR//sLnvD7fdJAzlYCk2+W5AyB98yTT4jNACEiSHDEM/W5PT3e3w/XdAIYAsL8BJHRyCK3Uf7AAAAAASUVORK5CYII=" },
    Reload = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACSklEQVR42i3Q20uTYQAH4N/77t1mU5tzfrpSx5zm3JznLkaegiQW0UUkRmjehVlIkIEXKV8nuxCMJAsiOuAoCIoSg0KRNFkJFmnOmLMmZLKVs9E+PK19e7uoP+F5CABwzgkhhAMw7XEUOx1l+VbKIU/Nev3jbs8goEpubqhscX/wDjBRFCkhJO6wGxs7zzV2OatsFkWyGuAAojLeTMy0vhz7GOk+3+RoF+8xQglBiS3r6MNrJ1zWIkE58tw9N+MNvKWUxIxZQvWhugo7oQwqlSJ+5cbTByzOefbVU3WXrflU2dlxa6DbNdsBIAhge09b7euNDSNSDGaARWnk18oOVlWe6dy3O3XX6JOR+W7XbLtKSUNbUZmaTOmabD2RA9/9v/0eT2wptK6b9IZ9rNqmK1Vqw/B8XR5jChoC5/gfEDx2YewgAH2ZRdd8tj63XU02F+n0QtDnujMavT+8vBqT45ZojAv4RyYqRlcUCuI9vj83tamhQFWaTfPoqkTMRFus6G3b2/L+9oHJvpN5QznpiRmciwQAZJmnZQra2sBcEOOfpU+0xKSxHK7JUdhNWn1C7EfKt2CELf5cWyfkYjwai2ecPlLU66wQCp5NfFmYWth6xahy27LP542vSRJliVlI0ZOEM/VCDyeUWs1CpbM8tXB4YvpP/4tgFyFYYithKRoKhenNwXl3dfFOXY3dUKhWC4Wcc0hSBI+G3s3fHV295A9sPhYBijStprzGntwPVZINQGa+gbY6y5L69pdorpsNrAWAEQBEERQA/gIiWeTMbZPEnwAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADmElEQVR42lWTW0ybdRjGn/f/fW2BMagdB2EgJzm1DlBEhLFI0GWZgTBXhhFUpnGJaKIxxuGFGvFi2dyVNyQbWXYhdCFMF03G4nRCmaJbMlZOWxmnNZRRDqVllEL7fd//74Ulxt/lmzx53rzv8xD+gxgjwbkAgAQAz0DHkgAQFL4IwAlgWZIYNI0fAsAB9FNEzCTGuMa5MTPN9Nb7LUesVWX5eakJ8XGAwPLa48Dg7fEZW+/vPY7JhYWfOz/7TmjbOPphx9tyxJlrnD/VUl9x9qu25obs4lSGlWX43F6ACFlFSbvKD7+e/K61ovyLUxfnKoszUpgaQGysIZOEEERExqba5891nj1xLEb24VLvkNN27d7VYefSOABYckwF1aWZtR+0HCww7o6Vwooq3K6F0AvHz5+QGWMiJ8345ulPXrXGCBc+b++7cabL0Qbgzs5xAiGl8cWSXOvUg4dbpSV50XpjFqPp+3qJkCQLIfa0NpYdSy/Qs56O65Nnuhyf6mQ20m2zSokTyzQAOx8b3FvzzcfFT4PLwIYbkNawHVglVRUxMoDCKktCrjY/Jc5dm/6JMRrptlmlxsZeHllAQLd4vvadLi3FpNeHVSF7/OEDMx7Fv+YP2mSdjmVkPBFKYF4vzS4EJzWNE3p3ngMBAFCCw1f/Dg5HZvttX+5/OV6/FV/f7kuThWDzt+6Mzz0OqlGupeAkEQkAGv4P9fe/JFVXD2h7k/S5R6oy0r2eOYWIpcmqqs5/dHHJn50cbWp8Jec9g0zHPasbysDIWqeiKHcBEACsdCQJqYaJin2JZpKYGJ3xrigKd8lxUWju/vpwWWVxFpZcYzlxu+PAN91oODUqVdT5WwEwyz2I5is/aFyI55oOmeujpG26OeGfBuCUScJmeGudux8tUigY5vYh+7bdGX40NKP+er0dPBJZALy09ei+bxsOpOfdGLyldf0Z7CHAK6saVrbCCC/Mjhpi4p+Usi3lUTddE0peoqfkIdftAkBF2SZLXU1h3WuVqflT9x04fWX5stsTsAkBklUNOuJh/eK6xi902+da6wuz2pqKzN4Ni3nJFwJASNljQDQC+GPoL+3Cb2uX7WPrJxnBTwSSQ9wwb7/tXGREom9YOXl31pF28NnZN8yZxkxjrD5OQJBjZHN9zLXxoG84/KN/Y+t7RvBxAQaAEwAdYKgGwBiFfvm3zUgGkA9IyWCCgTMPoE4AWGUEcAHaycg/yBah2Zd2OTAAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAE6UlEQVR42mWTfUzVVRzGP9/z+12QK9wrKiBGKspERdCxSEsTbSUwTfMFa7XZ22bOrFlmbrVlLbNyrday1apN11w2X0JnApY2S8yQsMIXRATDELhc9F7egvvyO6c/gFb2bN+d7eyc5/t8n/Mci/9DKSUGBCAWGDtYSUAcEBIRx1KCMQAMB6YAvUBEbiETSynjaJ0KFN49K3vW7NzMSbcljfCCwXcj0HXmt7rGE6cuVAFlhYUZ/tZmtq5aMqvgq5KK0nO1TVv/IRpQpgCKli/MO1RR8rZfX91rTM83xvSXDtRfZcY07TVnDr3R+fxj80uBl999ZXWNMT+a9zc/WAPk2EOMllLa0frRdzY9tHnjM0uzreH9dNbVONXfXvdfawt2gpCW4vXmZo0blZc/1ZN3z9Si9NSEGVHTZ0V7fSbOdjRg24CylGhH64K3Ny7b/NILi7Jpv2B2f/F7/bZdVYdrG30VwJ+DfVPSxnjnrC7MXLzhyfumPLt26dielmtR+2a7iAkDaHuAzCSvvD97/aY192Y716v1lo9OV76588x24IilJCIiCFAwM8V91ufMvdDcb0rKq7sfW2ZGxCZmKifaTU9X1yhgmG0AFAUvrs6fo1w+du2rrH9z55ntMbY6GIo4IiIKjGWMcURk7oG3ip5Yvr5wDC3dEA2B6oBhIcKR/iQgydbaxM7LHTsnLyshMXD+fGTL7ktH9hYXHy6etk+JiAH0gMeigatfn7h8zlbduLQ2SpSEIlF31Fbu0qr2i8B5gLSNj+Qec+o36e+25bYBi9VAmNStkRpcJwIFQCGwEOQDsM+Ca83QJc/40YxUll9aOzp7bJt2R2MB1i2kA+4IjZaSozG2lE9OjT+7oXhaRlfFkonPLRm9DJiggL7LTT5fZ+2FYFVD6NLkMZ4rsS5xLCURJQPj/hvaoBxtXKHISqvR3zNpRkZiZkJygjc9iRTAbQNXdxxqLdlx6Hoy0ADcMTieAPWDezKkcNBTsaz9jtYkJXrj3PiCprEtEgC6bWDirOnJa59bNTPbifRnxMTErALLqHBA9nxfX1Nyqnu9knC9Nqghsi1bMK/xqhr3yfb5ORmpo/3XLssvjZF6wGcD0/NzErMeeXih3VFX7dE9LR471sXIeDcd/ngpORVMdzQNIlgAIuhtW5V53Xl96Xsb8h+43Rt2HShvCZyuC51WQtgG/ILV3vL7ybRAr9YSwXy5tyJY2WCaL7ar8tmzU0+6rOvaUmgDaG1iI44uXLt8xubiBekZdbVV5rPjPRXo/jIEbKAvJtbVEY6atJbGGp2edZddtHBBwh/7fzGVdc3Oz23BBUD7oIdpE1Lc854uvnPRintuz+xq/pUPSzvOHf+t9yMltGuDsgEVCmtRlm32V3betKuORdetyBm7bV3+zMeXdE+rawo81RYMBZSyJHVUvHfahMTRt3nCdtPlSvacvFnz+bc925WEjg55bAPOzUBQQp3NEnKstk+PBvf8eaNy/r05iXdNz0j1zJ3iTXG5PCkYQ39fL62t5zlw6saNg9Xhn07X9n6sJFz2rwdDgPhxY4a/Mm9q3KIf6sJlWe6uV8uvxCWBLpo+XuVNSLbSPW7ba7Shq093NfhpuNTk/AR/faeEFm3+E6l/vpMbmAQ0Ar1KwBgwEAtxSeDEDxwL9wJ+EfplMORDyobwN8nZO+8m69zKAAAAAElFTkSuQmCC" },
    Downed = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACI0lEQVR42k2STUjTARiHf+//o83pJslUdE2bH0O3MV0dVsqGmgzCSyl9aIaJRWi5DmJRSUEIhQXRAkkzLTAiyYsHMQkJbCVYmO0/M6zlaCBYEcLm+rK3ww71nB94Lg+YmZAgCYAZQDb+kQWgEIAaAJiZJCJih8lU19Fw4JQjJ7doLR6Pjk4+Gf8lSUK9p9qjkyXdfCi0eGX4wQ0iGiWn2dw46G0bsOTmqMJvF9d1Wq282WiUAWAtHMaXaDSWX2JPDgaCP1p6e49i5GTbPA/189myHXcAWGvMBUP8cJhnThyPagShGYClq8I1yPeH+FHT4deCW59mWHr5Kn75+UyPQBQEYXpFUWKGdL10xGbRCkQL3U+ne5YCStyVkWYUViOR75kalZynVm8jIjx+9z6ohJY/b0lWq/I1SbsYQKk+w5G5SZZXwuF1tBcVDvDFMzy5p+YDANvNKtc9vtrNE1Wu5ayUlCIA1ommQyHubOfWvK23ASDHV+6c5UvnebC6cs6emno30tL4e8xT+RHA7pH6/XN8roN920tmARghEgGAxVfmVDa6TvP1CnfQJMt9dp22v69ub+hnp5d7Sm0KAJtIBPECIEwTrY5/ikwhFitvdZfbkzVJ2Gm1GWqz04uvTU696QosNIhESi2zCADYB4hComT22or9L5ob+dnBOvYW5vkBFAiUcACA/ttAFIg2/jAbnKnaY5IkSf6v324REOGEvAEAfwEvlMbyhr3djwAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADc0lEQVR42nWTbWzTZRTFz32etpujLDHDvrAGCh1/Sbt1TuIc4LKZMcccxE1xZBIBI4o4oksAP6gxOrPATNDxwUAcAULCpsxFJRpBBAUkMAhbGexN3WpHu3awDUvbtWv7fx4/FJPF4PlwP9zc38lNTg6QEmkYw3/FGQP/nz0A+ncQEUkppcU8b97qlU6nnVRV/uZyDfqDwVMAVFNW1pqVTqfChMA5l2vgdjB4kgheKUHEiCCkrGjevKlpY0X5MpPRABDB7/fjcOe310XGQ/yVZysd2UYDAQT/2Bjavv/h2s4vj7/HiE4RgMdbt75+dEvt847QzZviwuDvnqQQ8dJ8pzVTUdIgBMJ9ffh5YODPDF2aZkVe7gJ9jo0dOHiob1v78U0oczi+SB47It3v7rxXZLHsAWAHkLe9pLg32dGudr+1LZE/33wUgA2AvdBk2jPc3BRMHtwvn8nJaWW1+bkFPDotW8+cv3jZ6/14jlbbr5jNfpteLzkEmwpHZgYDd7q0nA+nazT9VwKBjw79dPoi12jkC4rtMWbUanQiFMLtcGicM4qEq6t5naL8vfeXc/vOfvOdt6y0eE571ap3EqqaH21r45yxaCAcuSMiIRgIOtYzODTJhEoVJkORKqQ9rbNTdRgMMgmomsxMhtFRYHqaAUB6XZ2qCpFbsdhaxCYnqNc3NoVFuvQd7i0bY8n3d8lay/xOAHqdDkva1lWPyd0fyrMly33Zev1r2lT2WS87HR1q0wfSXVM1s3Du3B3MHY8daTzz68mEquKz56qqa8zGvfE4srXhUASJBAKMs/FYzJUQQl9ps7V8sraqJjYygsbr/T96QqHDnBNFu+8Ge2cmJgornQ7Lcqu1YMhzS7u7d+B0AQl7Qkp0jHgur7fb6z+tWbP54XE/a7x05drnfwxv50SjAMA4EQAU1iuLu/wNb8r+N15NlBse+QrAiwDWr12qfD20q0He2rBOvr3EdhXAMk5IsQCkTJl4uybvdk8FAnklSs7Cpx9VHH6fL2RfZLU1ri5/SfX8Rc1Xey7tH3Zv5YQeVYIDEDSrI4wTCVVKx4YFlgMNZaVPUUYGiAjRUQ/2dd+40OH11WsIN5IpWMUDxO6/ppQZDCdaVjwZbHmi4N4qs+kEgKX8fhlnA/QgE0YQQsIIoBhcR1Dj5xkwLgAGQMw+/geFFXXw53+yLgAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAFEElEQVR42oWVe0xTdxTHv+d3LwUrtjxFxALKBB1OmIAiTHTqHL6zKD6m02w+4qYum1PnY2Y6o4tGzbJsidnDzOi24HQzC74wzsw3qEyovBSB0haBItBRSuntvWd/UB1ZTHb+PCffT77JOfkewr8liEiTiAAADIAIYI2hMgsAkITQiAjMDPKLVGZw71wD8KxPgog1ZgIQByAWQBCAZgD1gsgJImiaZgQwFEAEgB4ADQAsggh+LRMAIYTQNE0bMSjUuGz59BkTxyYlxgQKobM5HB3nr9+sOH33bj4AeU5m5rwZWeNHxoaHhbh6epTSyurG7wsLLzc5nccFUaXGLMhPz1iUlbX783dX58SbYvrB5wOYAb0ecHXhaP6JVqV/cMDKWTON0AUAXi+gCwDkAFjKyz07jhy9eqz49jZBdIcAmGampn5xYvuWN/Q+L1WUlTnPVFQ/cPV4XGNiYmJffTk1zjA6RYa7C97KCvxeZraWN7XUGAJ1hmmjkl9Izs42dj9u5Nn7Dv1yqbr6Q8hCrC/ZvauVfzrKF5Yvsej1+s0AkgBEAVixa+6cJ0r+j5p12yZ11qjkKgDT/bOkIFneeGHVO3Vc8BsXv7/WIcvyenlqYuKElOiBoe3mMnXNmYv5brf7gE6SNO7davf0pIQAGUx/mMs7C+6XH9VJ0jmVGRJRs8fne/DeiVMRxSMSN6bFmcImmUzZYlRUZAixJu7XWTrqWluuSESaV1UDvT4feRTFdu7ajYew23jptCn6PTnZc72q+ppPVcmrqoHMjEdO57XS2vp2kiWREh4SJjo6nD7ydCOINQkQBu49I4WISCK68umNov1fnTptFkFB8obUl8YlhoW9TkScl5fnk4RgAAMMOlkmZwecbrdP3Ky3NLjsj5VRsUMMmWEhuRqzUSLSGGCVOSI9Mnzs5JzsGFgbUFFb19WmKHYG6NeTJ1WN2ZBtMs1IHhhpdNXUKDcdbVZR7nSePX2rqKHf4GhxICs9VwArf54/X5KI2KjTLTu8MG/NiwLh5qKiJ28XlXzT2tl5XCbiFatWBcjAmoNzZ+YGdTqpoOaRrdzhOI+06Gj9ML3+YM1bC3t432f8wyvj6gGsASASgoP3N69bzfzJJnXvmNGlAGbLRFifmxsIYO2xNxfV8c6t/GDm1J5hoeGHRgP9peYul9KmKHVVLY7hkyNCEyakpYVG93hSCqz2v9tVtZQ6XSMnRUXGREkiKt/2uMo13nu9+FLNum8XzPtgeVLCUNu9e761pZUXbzc37XEQmiQGhET0pMbV9dDa0pqUFmY0TczICBnk6U4922CrvuFoK2xs7xh0xdFmLW5ry+dadcp3C+d9vCQxIba25K5vg7nqaoHFukMiKtMY4lnS+FNm3NzoqIv3li5QOnZu5S8z0y0yxEYAif5j/+jI4jx7+5YNfHtajpIbO6QQQJZf25tIfiD7ndoqO13VVY1NccnB+tic9PSwIao35aLV/hjA8MOLF2yePigqurzktm9Xdd2lQqt9u0RUpPaJL6lPHjIDkkRkq3O7qysam00j+wXGZ2ekGUcajRnzsjInTAg1RJnvlih7H1oKL9sbt0pEf6nM0lPYf4F9ndqt3d33q1paTYNVZeiY+DhDpKe7/x2z2bOv1nL+VlPzDomo1A9T+wIIzy8hCJrGGBERHLx2UsiAdElI9Gdn152m9vavn2ZfX2f/B+x9CYDGgB5AvL9XLwhu/za154n+AYGlX9kmORUJAAAAAElFTkSuQmCC" },
    Heal = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACL0lEQVR42k2S3UuTcRxHP9/n99g2NZ5Ng205hOF0aUkqpZSUIZaZCIGzgryJZNAIEyXKi4UXpRJFZq/mLpJKghomlnojaOSg0lARN5u9yNLUfHfsLeevCy/y/AfncMA5J2yiAJAEYCf+EwcgEYAcADjnJBIRj99nLC6rvHhJn5a4y7/iW+u0t7eLG4wdP1V0Uq6MVEwMucZb7jY1EtErSjqYXlptu24zJqfJRn5+8UtKSaFXJmAdYXi8nuDSzJ/1DENm1LBzIFhvtpbhsv3WcAcf43nWszYAe2PT9UVXeu8Pnm+9tijTqmoAGI9aS590cRcvb68fQeNsx7zV/dQHQL/FJa+8rW66ynHPA0ACoK0dfxGon7UviFNz0351fJx0pPr0bYVMNqnbk5DjjQjJUwuyJCFCFll4x9zin1oObtfsEJ2T415KtRzrrnpQkx9ACKvwIRYq/EUIi4ElbIiAXJRDDQmL8KHJUtfF5j5/c65J4VxDVkrMUO/HlZe1zWOZOfvVCyvLweZzdQ6NVh0j6qJlbQ3P3YM33lxgJNDv791DPaSJzM3OP6ybd035v064BY/rRyhFaxCNhRnazsd25/uqZyYSaITBBEYumnO/HegJRNGhExZTsueTe1XForG7NFv37uHr0Q9XW88Qo1FebGKbXUrABEEAgKTMiqL+yv4Gbum7ydMqChwADCQQUAIGALRlA0YChfkGj4s9kGiO2MbEmT7XIyL6xTlnAMIA8A8Um9eNS0eKDgAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADfklEQVR42nVTf0zUdRh+Pp/P/QAO5iKSMMQ7h9V5hkFycQomzQTcudbWsh8j09SWpjYmf5gbK2fLwLaiZWbS1PmH5WjldTG8GUUc4g6O35h4eR4n8uM4DiTu9/f79kdAza3nj/ePd8/7vs+evQ/wD5gQAveDC4H/6wNg84UxxoiIMhdlZpQ+VWjUEyNy2Ntu/DU0fhmA9MCyJeZcU/4KpuCi61r7df9NrxXAHQAcnHMAKNldXdluGWmjDhohJ43Sj8NX5der37W/VVNpt446yEmj1EljZBm/Rm/WVjohRBnjHAxA3v66989t37HP0DvTJ/e1dHikaCxm3FiYrdPouAyGW9FbUYe12c2VCsWaZ0xafYpefH66ZqBu17FtWFViOmWN99Bxd/2Mdq3hIwArAWTrinI+Ptz6VeBQywmfJiP1CwA6APoM46NHT/xpmfpe6iTD84V12Pn1Yccl+kMurnqlAUCCKlENhVo579dGbYHh8ku1B5yp2VkvKhNVAJC4uWqb9We6Kb/8zcF2rk7XqGYpwia84z4A4Wgogngk9hBSVGUA8FrNXu3b+w7l6l8teCcWii4CEPIP+QJBCjORlqBUDHT3+9duKSWD2VimjMoXlMlJAaVQLV6/21zWbLH1pWjT0objd+R15ZtWhb1Tn8VjUVXeFtNzATZLQ/3uAFMvS6upbPrkYK4uB255BElcAxXUSICAK+SRNKRiM0lxvhQPI4wIOElIZw/iituO88VHqoU0HfSMTfrLdCVPpMZiMek32y8hR0OTK5gckx9P1abck4Ks7WJTp6OxeWJyejI5a2kmH4x4eUPFGdfdlusVggnun+jy2P3RGePq9flLkiQlfqg43eJq7PaYdmwy+KYDOFt6pJ6NhsKb33jBENBElbYPL3T3nLSVM8H7BYgEE/zuiP2Gczw49eQa87qs/K3Fyx31v4Yng9Pc4xy8pwiSZs/FDzb4NSGV7di3HR3Hf9rFBHeSJC/8ueCCA0CefvuG1qrBM/Re96n44qdX2JcX5NiP9p6N7en5lFbufLYVwGomGAD8G4j5jHDBZVmSDY+VF31pPrC1KJGrZcaA4Vkfb661/O767upeJnjv3GVpYcsciIg4E2x8ostj994e1sbV9MjQbU/cUXel0X2pfT8TbIAkWhi+X8GCEsaZTDKlAyia4zQzzsZIJg5A/i/5byZOl2MM8+POAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAFE0lEQVR42o2Vf0zUdRjH35/P5+7LcZwcCIIKHKCHokSa4qnFRBRN1FU6B6TOZbO0H6bLrcUUp205lqa4sraaKWbKMM38SeI0DTGNC0SQ33BwHB6IyAmHwN338/SHmLXZ1vvP59nzep739ux5GJ6KM8YkFxwgACCAMZAkSCk5AHDOJeMMRAQGBjBAqhJExAFIAGBDMMY5JyklAxAJwATAB0AHABvn3AUAUspAAGMABAEYBNA8lH9SS+xxYy6llLHG8OBVr65KT5qYEB+m0Wm1zlan6+ovl+/cPH7xCACWuHT+ilmpcycEm0ID+vseDVbfrm47k3vsSldD2yHO+R0pJQfnHACmzVqeWnDSVtRXRh1kpXtUQu1USd1UTI20KT+7LitvT90NaqYyuk83yUlldJ8qqYvy7FceJb6xqBCAhXEOBiB86ivJOTuO7l3K9Hr2Z9VNV+m54tqB3j63aZI5ctbCFFOUEiEG4EWjp4V+//lyU8ut+ia/wGH+k+dZzEnxswOd/e3IStt4vOJ00UbA12f9ntKjnYXUSOsLdzXrDIaPAIwHMArAnKkZKaeyq/P6dtp+fDB12ZzjAGYCGAEghuuUTRvPf95YTA7aVvZdJxRlA+IWv5h/QrWqu7tOe4PNEZ8BEBpFAy44hEYAQIxiHPYhU5T9PqHGw37BwRlExISiAQDuFxWyY39n4eAh7zU1JtWSz0fHRQVw5svrKmu6O+vtV4RWqEsOLxFEj1eCc1Y36Or5Ii5lmn5//YX0eZ9kZDPG5oIAodXIflvHb3UVNd0+wsBDn48M4C6XSx1gA4COCwDBqkdVjqUd05KUeiJK05tGbAGwcubqeZPCDKGaaSuSw/zHhS1QPV696vEqKhDqY9ApD+GGu7vHq6ktrmh2uNsGzRNjjbHpiZula+BlxU/n7Xf3qonpC6aPm2+J2bsy80x4/BhjNWwU4h8ikrOWzak6UhQIJvQ6o19CeNxYY0OfbbD1ep2dAVi+6Nt3v3lnzft6u9fBBpmETuggQfCFDgTC9fqSexNDov2dfn0+4SIIPlCgQsUj9RFGUyC6NF554uAP/YWrv14n/P39HfZKW0rQYnPEcIORah/aqab8zkD7/XZ3bXtTv6+iVUKCRhi4n1ZTftVqr7pe1tGj6Veq62pouH8AH9B6Ud5SyS+uPWDVemg7GGcAYBmVHFea6TikfukukCk5b3YByAf4lrSTmQ3fu6/I7a58mfDxa5cArAFw/PWcDZ057rNynX2f1zR3cimA6YwzCBA4E7y1p7GjxHnXOX7UjJjIl5IT9cxsZLUnb1T1dvfxsUumxHb1utj1XWcv996992Dt4W2LpqxIirjtqJWXNx292nSu5AMm+B8kSQgABCLBBHd0ldur21ruRgfHh5ksMyyh0jQswrr3TLsnQMucpbbOytxL3W/lbl02ftGUsdaacvVqZv6lhlM3tzLBb5AqBQAV/zpfgj+2Pyfu/LqinQO7nT9R6lfrWgHkAjj49oHNzZ+25lHar1me6AUvFABIGKrhTyDiH8Ank7b2NHbUNN+xRQRMGBllmZEQONJiDpqdsTB6hCXKZL1d5rFmn7tgu3grkwleOjSZfBbwCZQzwR1u+/0KR509Qow2REc9Zx7uCeDGcuutfuuu8wWOa1VZTPBbz7LJ8GxxxpkkSbG6kUHvhSWNSxCcs7tFDSU9duc+xlkVyadX+v8A/34JRKQHEDUUszHO+v4LBgB/AUtBYkscp2BQAAAAAElFTkSuQmCC" },
    Tool = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACB0lEQVR42k3QT0iTcRwG8Of3e0dmsibpQfIQpCY7dCk6BAUlBaXUCAkpdurPwdMugULZysqLEOagwcqKIAlaYAct9qftdbrmNnXv8E+6ldtsaM7lq+8KS7dvh3zJB763z8MXHmBbiIgBQEVFZb2t53lwJvYlMy5Fv7fcauv1eDwajUbzH5vNZs4ZQ2VV1QlxyJ8hIlpcXvlNROQWhxYBHAZQpHq21S7usli9REQvX9uluVR6dSb+NWu60erwioPzLTdvv1ILnHMGrVZbG5Imc4GxaLrbahsjIup6/HT0cywpExH5Q5Flrn5gjENRlHVFUf7s1upK7Ha79C3zI2dqvnqIONekFrLrxbtKGAfAiaiQz+eZobHpWm1NtXazUBB8Xk/SeNn41mJ9Eg6OBOLl5aU7fb7BpLoMqz9/oWMuvURT8cTa9WaTa3withqOTssfh0MLvzaJ+vpd2X37a+oBgJ9pOHdvYnaOgtKU3GS84oxMzspBaZre9A1k+x2icqej06srK6sDAJw8ffau6A+RS/wkGy5ecgyPjK14hkN0rO5UO4BqAAcA7FCnR8+L3sx7p/izwdDo/OAW5XcDbjpy9PgDAEwQBHDGIAjCPwyAtXd0zuv1+r0g2ljL5Yos3Y/uR8KBNiJijDEOgLYdhEQqsaEr3XNwaSmTf9ZjezgRGTVvYQAoqFDNX4tTCkpYATeOAAAAAElFTkSuQmCC", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADBElEQVR42oXSa0ybVRgH8P/7lpsE1stqJ5nbsqiJhCFDjZmyjWxjN/0gQcwWt0QSrBpvYckSl/ihsYmyZSMEd+mgG2FjjNlyL7eAgw3MaoiCGlJ9WYGXKGwW9lIK8lqk++8DZaHZjE9yvp3fOec5zx94fImCIADAxpS09C+tX33dW1Pf8IutzN6/JTPzLACjw+HQABAfhwVRFAEg9eixL7ru+iZJksFFkiR73X3B+FX6faIoILwvEms0GgDQmT/6xEWSU/6AWniq2P27d0QhyTpX6wiAAgD7ARgiucUiCoKAJxIScn/61ROcm/9nIefA4caaBpeHJDu7e+VVhtVlzW3tIzfdffOvbc88E+FJCgCQmbXnxL8hstbVLm3dubuGJH/2DCmmpLXlXT23ZIarxGYfeKQJksKap5Jio0RAuXdvdvi29Jd3bJzrnl6bcL3rZvaOba9uGPB4/XPBRep0+qiVBwgABEEQOOy9vTg7v8DklJTnfBPj3Var9aTfH9Bsev4ZfaWj7reO9lYpITZKkIakwENMUgQAY1KSufW77gmSrK5rHgt/WG6i4Ulb1t79zrcOHmqamp75WxqdCCWnpVsjsN5kMte3dCgk2dDWNZaoM5Q56l1yj7t/5vzFSz9edTZ4lNkgZ9QQP/j0yHUA62GhZQkbTeZva5sUNURedTbJ0XHxpY2tHXJAvU9pdII+v8o/fQG62m+o7+S91wwg9WEODMY1+ZXVzulJv0r7pWtydFxcqaOuSZ4KBHnOfvnOy1syiva8kV2SsSPrBIC3AWjDWES8Tveu7ULF5B93FX5zvlyOjokrrax2yvL4JE+V2BS9yWR+JOfLGADe//izHwYGJVoLi7yamJhSe0WlPCiN0nq8SNHqjebl0S4vAJrwxAAAUVqtNlFVVXq9Q77i4tO7Nqe9uKGq6or/3OmSz2emp+yWpXQSAMMmFPGczS+9Um6zV9zv7P6ejS2dLDh6zKc1GPOXkm0RV972X/Vs8gvpFXn5Hw6+/maOW4yNzVsR6//FDwCJHIdRnn0exQAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAELklEQVR42o2Ue0ybZRTGn/f76ipoYCFQMhjFbYpcjP4xHZksQ/8gbobqxGBijDE6MtlgYBmTcREaLjJaRHbDbDNIlk3QcJGwTMBtcYTBhwLj4mQg5WJZGW0ZAwoF2u87/kGHlyHbSd6c5M2bX87zvDkPw9rFOMaRRNITACIDQkJe2br1xY1enp7r9END8w31DTccC/MlBEyy5fe0JowxBgBKb18/Xdm58wMmy+QiEZGDiBbtDqm8snpc7uq6l4hYeHi4DAD7XxgRMTc3N4+AoKDTN3p+sxIRWe5ZxforP+uHDEarKBENj42Tt59/KgBwHLemVI7jOMhk8ti6+p9MRETtPTdNAUEh36Rpsq/N2Wx2u0SUlZPfAuCIwtcvDcBeAJ6rTsfzPAB4Ru55u9YuEg0b7sx5+/ieTT6SfpmIyE5E2uITAgBdVk5ey5+GscXzFZVGt/UeGatO5wS+dKzkTB8Rkbb4ZBuAU2N3LLYlu0P6XPdlK4CjhcdOCCIRLYhEswsS7Xoj6ofVhN831sNb4e0GAP23+oyMMYvhtnHxMRnPlP5Kd13R8Z3qhPhQ89QcDIbb8wwSbdq8yXVVJx0OB3NxcZkyW8xzIIJS+ZSCiJqzMjMu/TF6W3ovOipIrT643Q7gi6LCJv2g3iRfxzOLybS02nScTCYDgLdOnSntIyKq/fHKjFwujwDgFfG6qqK1vXdKP2ayHlQfbty46emyyXuz9oGR8aUtgcFfPQhb9k+VmZPfPWNzSNMLEqVp8gQACQB2A4gAkAWgROHj83VHT98EEdGJ06WDAPb8C+b8DFW6Jrd7ZkEi88wSZRcUtQLQpWZmt15svGLR5BVcj4mNqyksPtk2MGq0iUR0tbndusFPWRgcHPzkA7CUDE23+d48jYzfpYzsfAGAVpNfIFimbTSzQGQTiaxLy90wMU1l5dUTm58NOgvAjzG2ApNEUVQlHUnPVX+S9Pys1YaystI2bW5mU0Z23s79sQdCLZNTqK6p6ucY49zd3F0nTKaZzo5f9A0Xay8BqGSMmYmI3V8ZVWLSp72DI0Zq7+kndUq6AECbmqERBkeX7w4kHuoCEAUgDMBrAEIBKBhjcO78yh7v+mjf/vZbg6PUJHRSvPqwAECbnJou3Owfoiahk2Ji47sBqGQyGXieB8dxK90J+jsUAp974cLlay32hqvN4r64BAGANiE5Rejo/p3qrzbTBzEfdwNQOT3mAPDOw62aLpFR7zS2/tpFRwuPGwHo4hIPtV5v66SaugZ69/0P/wtjD8lP8MS4N7dtCw1SKLweD93+sn9Y2I4Qk9mMiory3u+/PfcZz/N1oihyzvCkhwLvmk3cokMM8Ff6b/D09Fo/PDSyVFNd1VVb9V0mx3F1kiQ9MgwAEB0dzQOI3hIYXLnj1Yh6v83PXACw22n4I8n8Z/0FLvEWYUKcMKEAAAAASUVORK5CYII=" },
    Drag = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACCUlEQVR42l2QTUiTcRzHv7//07PF5pRBB9umrTfCjCijQ9ShSN0UF0RIB0mkoBKhFdSlQ5cSesGM6Q5eSrtEDxgEucNczBUD66C9IKVpmwRRezFHz5bb8+z5dRq9fG7fL3zgyxf4AymKIjGzkCQJkiSBmYWiKBIAwv8Q/dPVAthYCUIIVEQCIAAYAOq6uk+fstlsDb5jvkMAidDEs9hKbnX+0diDhwC+EBHAzIKZRf/tgVDJYC4xc+qHyplcnjVmzhd1vhccmTvRefIqAHdlh+fl9MyTmppqYa2yIplcNkuEcq3TVV5Jp/nA/j3rfxYZweFAjA4f9Qyd6z1/ts3TaopEX6y+mZnVDC7D4XRZVFW1NO5sJKerDrpeKlottjWMPw0Z6dwvzhVKRjgaNwCcAVBfZbcfBNDW67/y2He8MzYRnsrMzi3maHIqrqazWfn1q2ldlmUaGRrcXSgUFnVd//u1veFoPG4YnMeNW3ffzy0k9a0Nu8YBbBFCgIggBEGSBADgSKu3/92HJb52/eZb6Vvqu6WpaZ+3o8PnSGWy6tKn+TyAamZsYOZtzd72Pv+Fi5fS6YwcCAzeIQDm5nbfQE93T5/dbkcy8XmtXC5rACDLsql+k9ucSqUwOno/GHsevkyCCAazyb19h7+lxdO12e12yOtkEwjQSpqWWE58jUQmxxILH4eJROk31eLobl6lG54AAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADPElEQVR42o1TX2xTdRg93+93V4ftaBlkf4osMjZ8wJAJUWGdTBB58kFilthNJcg2gRiCURM1wbtkmw5mRJKxF/8BBhIGAZZsasKiMSmuw7IRXAaOdUtpoWzdvUW6rf/uvZ8PMjONJp7kJN95OCf5knOA/wYBkECNfHD/L5CqqoKZSUr5l0tKCWYmVVXFP8MWChJCsGVZ83oJgA0ABIB+ADoACCFgWZYEwACs+QAiImbmFeuf9uxwuwtLCgqK1zQ21lcQCTra2TmkT02ORKemJwJ+3wkiiggimNaffurq6pJ2u71gZ/0b3ZNanLPMnDSY9USa4zMpns1YnGHmaExj72s7fwTgBVAKAKiurlYURQGATZcuD6a0+3PZ7u/6dMMwjI8/OaK3tR/WDcMwz/devHd3+l42Ov07+wNDZvuRzms226IX5//1OPKXnRy5GeJfrl7XPc8+N8rMfKClLd168NM5ZraqtmyL+vyB5EyajaiWyBrM/PZ7H/rEw3l57za3tfcN9A/UFhYWAkLYguNjoabWg/Ge7gu+K0NXgud6vqfIrdBcQZE7Nzg+IRsadgVNy+In1q1bij373pq2mDkYiRnJDGf8g8OmI3/ZAQDlAOwAygC8AKCq4c39I7U7Xr/6VFV172zW4i++OT0iSleVyVh8lnfvrp/9yXcpJ5XOiBxJNkVRbjJzkojGhBA9ROT7vOOzZ04d/2pr6cpVkVQyi5lEwlDC4fCkaVmuxY7FE/v2Nt7PtTs4HoudqKmpkUQEAIKZCQDZbDbN6/XmOpbkP5bJpBGJhFOo3Lzl2OCvN/jkmQsagNr55gkh/sYFzXz1zPmexM+Ba7xx0+ZjAPB8U+uh29fHQvy+2jIKIeoAuP6l5nkQ4pXmjw6NDt8Y5w+aWm4D2Kowc5+75NEOl9PZ/NL27eXLi4s6Lw8MBO5ORW8ZGSMLAUiZoywvLl5R6fE8uXZthbP3217j+Ndfdqiq+gMxMxHRQ0WPlLzjfbluz4bKjW6X0wXTNMEPdkFCQBBB0+Pw+/vvnD17+mg0HDrMzClasAMCsO3xivV1ZeWrV7tczkVSSgVMzGxamqbPBMeDvw0PBU4BuEhEYGb6A74Uk0dZ4/CXAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEfElEQVR42q1UW2xUVRRd+5w7nbEg7UBr7QNoWgyBqJhWmoKUVtJEhCJWDJFERSzBFAGBmhgxsf7wAR8kgAGRpLQaiBSpRBoxbdW+aJECtWBUOi12pszQx/Q13Hl17j3bn6FBQiIfrmT9nJ2zzz7rrLOA/xn0CDViZgYAIiIAHF3nRz6EmUkIASKCFGKqIKUEEUEIAWYmAOK/JiQhBCulAMAS3bB0RmJSLpiFzzvUDqANgAIwKUhAsRLRafnBhgQQA5yh2WLfyFuel3Gr25G0saRk4ca33p7NYJyoqur/urLir/T0jDut7e0OFQpUa5r2NzPDNM1/9YvKg7TcZcu/6ei8ruuhCDvdgxw0mMf9Eb4bNDhkMjs9Q6wHJ/nytS49e8nSGgAvAkh74Kb5GjMLYbWWNDS2jjMz/+5whgZHfeakYajNpTvc23aWuQ3TVK6BUfPGzVtBZuafmtuNso8+7i/dsesXzWbbDSAOAEhKCQCwJyV91uvyqMFRfzBlbkbzd7U/6myaqui19e6169a7I5GIOl1T63sidfaN/jsjhj/MU/jqdI07xmYrE0TEpmkWQGoV9vhZG6TUyFTK9PS7gk5nfwyEoPGxUZsCrJqmIRQOy+Gh4VhmxXogwMcqTw7+2ePyrysuTil8aVUBALy5as2rIx3XurjX5WHveEB1OwciCcmpJ+ZmPvX9S0WvDIJob8qc9FMHDh/hwlVF163TH7/s8d7l28M+BvBr9bnam8ystn+4p0HLnL9gz9EvvpwZb5/FEz4fbFYL67quaRZLvLPXsc7Z60gF0Odx9c3YvX1rDYDfhMWSVf7pJ0eFkLqUsksKWRBWIGUapC16LivOPnMWnzt/PnTo4AHjh9oLsTab1ZwMT84hooiUss8wDEFEPiHEt8wMFYn0HD9yyAEgLKVMnvBNrAkEDYRDYdZ0vx7UdZ3CoWD4ysXm/n379z0DAH7fWKNSiohIAxBhZjJNc8rEUspOIoJhGAsfs9qsd30+DHuHJrFgUdapK11/qLrGi5Mzn0zeD6AEwHsAbFGjPuy/U35+vlZdXS3jEhP3Nrd1RFoudZpPZy2ugtC00uOVJ709Tg+/s2XrFQDPWmNiEDW6iFLeR1FeXi4sFgsALNu2q6zT0efmz4+dGBGatgMAMlesXF1/+doNrvu5NbK0YEU9gBUAhBACD2MUeYUvr77Q0tYRaWi6xIUri+oAZEpBNHarpztiscXm5OTk2J/PXjxHSG2Re8AzJ6DrCcycxszz7mN2cmraho2bSj7YXLIl11SsnT17xlV9qmq/EKKFonrIppaW99/dUrqzeG1xut1uh9PZpzye2xN+fyAMjiaJIJo+bZo1NW12XHJyihgYHER9XZ2zsuLYwReWLDnc1NSk7onO2dnZlqtXr76+rKBwU15eXlZ6enp8fLxdalJOPQszYBgReL0jptPlHG1va+tqbWyoAHAGgAGA6L5cZCICM2cAWDl33vzchMTEhOmx02JIEoFBrFj5A3rY6x0e63N0twOoJ6Lue4EOgP8Bp5pMnF+Jh1UAAAAASUVORK5CYII=" },
    Emote = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACQklEQVR42i3MT0iTARyH8e/7btDssNu7KKdb5PyL2iAzK8EIcksvgdBm5hyviBAKYZQUoQR18GCrQ4JiIhmZTVHmmhtoWFGguDWaOoTJlJkmTMmpe7fevb8O9pw/PADA4igt39Rsc7o9y6FwJBoKR6JOt2eZb2q2AdD+NyxYloVSqSx5+97uJyLaF0Ra8AcOvf7A4UFCJCKioeERv1KpLGHZo7dmcGg4QEQ06nD5cguKTAByAOTkFhSZxhwuHxHR6zfvAgA0qLM22iQi+jDu9AGoMVv4zjy9XpOn12vMFr4TQM3oxEdfiohqLbwNY5Pu4M7eoaRSa8yt9x48IyIy1Vu7ahv4LiKilrb7T0+qNebdWFyyO6aCcp0um1sKriS3I2tfQ6GQ6Jn+HIkd7C+yANzTs5HV1dUfm5G178vBlaROl83JEwmBEUUxCSATYHSVhsoeiMIgALhcrnTDNWMegN9iKpUU4gIj93q90cuXyrWZWTl32tsfmjs7nuzb7SP5AGC6abrxJxY7vrgUGFZxXNrMp5mw7G9KyjIYjGVpxxSKvt6ehdILZRkVFVfOFZ/VF21ubSU6Hj+arbtVl3/6TBb38oVtSD7lGO8uLCy+am2wFsTjcaGRt7hU3AkZANrZjdLtW/W5xuvVuoGB/kWPc6KbYRkGkkxW0tLa1l9dVVUYi+3Rr42NbYYBTqVncApFGut0Tv7s7XvFS4IwzwBgGUAiQHv+Yvnd0tIyo1qdrgKA9fX17fn5Odfcty/PAYQBsP8AfvASR4uTS6IAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADjklEQVR42l2Tb0zUdRzH37/f94fAUucibmRNQS7+dJwKSOPI9uOOy/FnLnXriWtk4sxJPnCrHrhBDXCAcCtHNracoS0dXDtyXiQcB6Ecp01wHLTj34G1VOAwhkDcv+/30wOxtl7PX+8n770kPENijBHnnAEoKCzZf8hoNGUka5M3A4BvyvfU2dsz2vXTDRsAJ2OMc84lAAQAkizLAKBRTWbLzS7Ho2BE0P8JRQR1dDoeqSazBYBm3ZHwXH7vSJlt/slfRETUf2dwtaa+wVV67HhL6bHjLTX1Da7+u4OrRERz/id0+P0y278jqqoqe1Vj4+O5BQqEOVXVNgyAsWIAsfiPWIAVV9U2DIQigh7O+ilPNTaqqqoAgPnHjq5ZIqKK6no3gAxAyUP0C2YiYkTEEB1tBpQ8ABmVZ+vdREQ2e+csADMKCkual9dC1Ou6twrGiuISEnK+u2ZdbPm+bVFRFAMUxXDlmnXx8lXrYlxCQg4YK7rlHlxd+jtIxn1FzYrRaNJvjIlCt9MxDM57uMC7+SbzFiJAjopJYABMpre3cBKAQCo4t3Y7HcNv5WYZ8vNNemV7UuImDoLPNzUJIEhLa64LF77qDAYCG0NrK6MAYLE0uKJjY1ZWltZcAIK+Kd+kABm2JyZtUiJhjpCQABICAFsKLr1aV1VxCUAPY2wBAL44d/YAACOArQB+B8DDJCEcDkMeHxtbDocISTu0WxljJc0Xr7S1ttu/3JGa/gHnPINzrkvX6Y+2tdvPf/3N5R8YY/uTtcmvBAIC4+PeZaW31zlSWnok7409OZmc8/yoDRsCRYXFiZr4+NrRUU+5RBA7d+3ept+5m7Va22Y450ZDbm7mg5kZ3L7VNwIAZktT8+yDh346eqK8H0B1ZXXdPUefO+IZmyaPd5pu9vRHznxW8yuAmlOnP+mf/nOO6ixNz25UVSjp+szG6x0OujPoEWUflv8CoAIs6nNd5p7z+qycJshKJYAzp05/3Hd3aES02uyk25XdCECRJEkCEWn25hc0nzz50cHXtFoMe4YX3O6BobHx8T8kCdC9rtuWZ3gzKyUt7SWv14tvL11sv93bfUKSpHlpPSYSQmi0abpPD7xz8HB2dvbLL8bFgYgAAESA3z+P+/eHHv9st18d846ck2V5XgghSc9zXh9hAApSdPpDKSmpGZp4zWYCwT/vfzoxOTE68ZvHBsApyzIXQkgA6B+0jsd4PCot1wAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAFWklEQVR42l2VWUxUdxTGv///DsPVyQzgBjLDVIxLFSvIUFQGiRpFGLcWxa1Kk9qoaVofNE1NjJkHGo2tEYobYAR3QFyolQquRBFFiVabsCgIDDN4oaAsszDCvacPnWrreTrJyfnl5CTf9zG8LwaABEGALMtjACSMmzjZHGOKDjcYjMMBwG63uWsePW5uaWq4B+COIAidsiy/28V/YYwxpKamCgCWJi9bXnTh18vNjlcdHvqgHFKH53zJ5ebkJcuLACxNTU0VGGP/Qt/DDAbDMJVavf1wdu4Lj3eQiIh6XF56UPPUWVJaJpWUlkkPap46e91eIiLyeAcp60jOC5Vavd1gMAx7B7VardxqtapUorjt4uXSDiKiN84BOTf/xHNzwtw8cL4JgAWABZxvMifMzcs5duJ5r9srExEVl1zpUIniNqvVqrJarRyCIACAJfNgdhMRke1V18Ca9WllAJIAcMYYOOfgnMN3BQeQtPqLtDJ7R9cAEdG+rCNNACw+FkYtTFpc1O8eoO5e51DKmnXlAKaaTCY/ANMA6Hz/Yb5+mm82NWXVuvKeftdQr9ND85MWFwEYBQAphRdKWomIDuTkNQJYRETClOkzDqbv3ls7JTIqC4AGgCYiMjorfffe2inTow4SkQBg0aGj+Y1ERKfPXWwFkAJj+MSMJlu7t+N1P5lmmfOIiAOI2LMvs5aIKH3v/joAEwBM2PNzRh0R0Y8/7a8FEEFEPHqWOa+7x0UNzQ6vMXxiBp8REz1+7NgQdW1dvetJTXW1SqVSAPC+vn4FAFwulwxAAaD09TtlAHA6XQoA7qdSKY8fVlfX1te79KEh6sjo6PEqfahhuKhikF5JLmVoyE5EbHNMTH1hwel8u6Nt8fXystsAHACQn3e0yO5om1d5p7J0k8lUn1NTwxhjbZIkuUQ114SG6oerZEXBIAFDikw+pZCiKCMAXGt+0VDogzEAkOy29FPHcvMABOYCI48JggQAiqLQoAzIsgxus7W63/S4oNNqdX5+4mh/f39DwvyFOVu/33FS1AasARDgkxUBCFRrNKu279h1Jn7ewmy1v7+B+4mjdTqdrqu7D/a2NjeCDeMyqh794X1W95JiZs/J4pyvzjtV2D1IRMfPFEsz4+acUA/TbFVrtFtnxsUfP1N4vt0jE+Xmn+3inK+ONSdkNTS10a3Kh95QY3iGqsPecrfqflVK2oYvjYuXLF1Qc/9uQ0FBwdXgkLFrEhMTg6OiItMcdnsqQExvCBODgkbi2rVbg8XFBeWKooxauWLlAq1OhweXLknttua7AoC/ul+/iYyLM0eMDw8f1dJqG7pZduXcs2dPJafLEyyKYkBg0Ai1Wu2vsjvsyvXr121ZWftPP7hbcS152eefbfzqa7Pd0c4OHMgsb2+zHQHnHAAsm7/b1vSstpF+u3rj7fzE5BIAqQBWBBuNP5hmxWfGxs3JHBv20Q4AywGsWrJ8ZcmNikpv1aOntPnbbU0ALJxzCETErVbry18y93ONNnCGKTpaFxs78+PgkNBP+j0e5WV9XeMru63W0WZ76ezrpZhPZ5s3bt6yce3atfEELpSWlnYePpSRsWvnzrMVFRX/aJQxRnq9fli7JH2zIW3jlmSLZYLRGIaurm7YWlvdfX29fYwzBAUGafUGg0ar1aGlpRW3K242njmZnx3y9u1hB2MeImLsnScCtBIQigFLRNSM9XPi58ZOmjwpZMzoMaIoigARXG43Ojo7BxobG6X7VZUP/3xScxrA7wyQyefa7MMI4JxDUZQxABKCgkPMYfqw8ICAgOEAQ29vj9vR7mjultrvAbjDOe9UFOV/EfA3+SahgbDbLugAAAAASUVORK5CYII=" },
    Takedown = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACV0lEQVR42gFMArP9AQ8KDzFhS0ZlCw0NBbrAw8XL3tug////AQAAAAABAQH/MCUlX0xAQD/07e33pMLCngBxUVGX/7u3///Avf/ipKH+aD89gQAAAAAAAAABWT4+g+KmpP3/wr///7az/3BJR5UEDQL/CAD4+P+1qarUPDo5H41qaH7z8fP35Pv7+KJwbHzz5eXxs8bG4U1GQy0QAAEKA/v18w1IIR9QHB8eCJKho881JCESRTAvSunj5CsK/vzxpcLF1E9BPSjw2doIibq9jQPj8fPU9ujoAE8qJ0g0KCUTkqKlzjolIhQ5JSMUV5GVx3hEPy4X+/wQb6irf7fe35cBAwEBAP3//wE9Dg6ZsGljYwMFBfWOrK/NcFBMMwQEBQuQtLbs7Pz/76Pf4FXx9vbTA/8AAAJeKSducT47XZy5u+szHRoUPispF4yusdApExIVQTc3DlAZFRXs7O74xevsuwIAAAD+4ezu8SQOCx5nTksefbO47e/09AdcPjw00/f6/goDAgKPwsXojNfZlwEAAP4DMBsbLwoA/UoDBwknRy0rDBgGBQuDub3hSTk4EyUUEwj07ewByevt7hUHBAYECgzrBBv//WyRXFlk/f7//4ymqPILCwzwAgwL+PDj4gOY0NPqBwoI92tRUR/w3952fLm9EQPw9/juAfr6SBb8+w6K1Nidn9vdX/L8Ar3g6+n2m93fbwACBAYxCgc6o87S57Lk5n0AAAAAAAAAADw/FxeZJxYWLQMBAQAAAAAAAAAAAAEAAAArFRUvRhgWnAAEBD0AAAAAPs4ECT9z7ioAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADwElEQVR42jWSa0yTdxjFz/99364XCoW20LVclNEmCrPScpGRVoUiRgwBl1UgwRpwwYRkc5FNMTqbuEt0IYssbiPLcB9gDFBhM2QMLx0o9bKZbWaAm4Mqt41rC0WlpfT97wP068k550l+5yEAOABmlUyeOLu05OP5wBCAPyilhBACAKCUghBCAegFItGrcolENO12jwLoA8uylqba40/HOi/7h1uaX7Qce/exTCI5tB4kdrudAYDo8PCKFvvpxyNtLcujV9pXWmuOjrIsm8vJhZKEXSmb41SUJ/6An08qserUYvG5orN1AoZhGghAY6Kiqq68f/KcKSsz0jc46BPFJ7AvaV+JjZJINzIvAj6/f8ETfD4/60t+62h7f1vbyM5duYrOI9UfSjnOxjOCgo533v7EtCU58m5b2xP9CfulZx63L+Bxrz4L+H1sgOfJNqVitzE7+2VDZHhYTl39jbwIqWJ7fp7GLI9Kb7r3IPp4llH3ZGBwJueriz0dx2p2JsXIY7ocvaPtD/+8AIYQqCTCCkelzU07W6mzusrFAl86D1e6aEcrdVRVTklZ7lsAHzyorRmnzRfp7fL9ixqZrIIhBKAAAUAUHHfYWV7yH236mjorbWsltlIXbWqkvxw6+DfHcs3DVRUexxtF/4ZLJDYAsAMMABBmbS4WwKlbrxdO0oZ66iyzrpVYi1y04TPau3/fVBTQZ0mIv7cpOtpmtVpZAIRlCAFPqaQkZfOn1VuSLQd+vDFkAi8y7zAl7giTKHIu/9Bj4YjMnGZM2KPTxryXkbpR6l0yfnzt+iWOEC8X5HkiISQyQybNry7co4sXizWWrp6Rq8FVbm+eJbGb0ryCjqvj3RER2uy0dPFw78/omp7p06tUnofT0wzWfg0QAG82ml9boF+cp017830M0Pf97lxX4HQtdRwoo0/rzq5OlFt5k1LhAhC7HgMLQKlXq49oONaUYUjVqlZXhEaNmtNyDFN289ZAdqwmITN1Kzt35zYTlqQlUhpc9nqX9GqFMnnC6x3kBEDeiQzDmcy0NG5lcgzfXb+5GBQKWUJIMFWlkiWKhaI7PT/ho98HRkpn5sQF280as8Gw77f794sHZudHuAAwdO3RX1N6nS5ufmYOjRNTjkcez+cAluPk8k3f3P011rmw2N8/7z71fOif+qxUQzG8i+gem5zyMRgMMSgs3RA/fn5bui9FqTzJAGBCcIB4ACKGEBjUqjMXstJWSjbETQJsccgS8m4FIygDIF9nwwIAS0joCANAyYhEBwGBMaT9D/QAdpKeZ2CzAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAFeElEQVR42lWUe0yTVxjGn3O+r6W2CqnCAKEXahEoVDeHUsCK23QTp+A1m3FeosYZndNsi+6iY06XRd2yjCWom4sm21xmdhWZTlTEAYKoKGixRdSC4rj1Al9BoN85+4OSuTc5OW/Ok/xyct7nPATDpQFgBiAACAJoo5R0McYJAI7/F6GUcsZYJIBYAAoAMoBmABIBMMaSMGHH+ryXc8NUKlkKSMELl2rcJVevHhEoLZEZo09AiUApkxnLzcvOXjsjPd2gCQsT+3v89PCpM6cd7nu7AWBy4evrG/ites4ryjivq+XBM6f47iULbwBYJFIKABQAFYb7vL1r19QHL5zj/HIV57WXOL9awwtXrWgAMEkEQFWCIAcfPWRXzpxxd0r90vw5L1p3rFs7iQwFP9zxRzFESn9lnENmLG//6lW731m+zIoHLThRUdkQFRM7euoMu0HFZBmASAHIks8TFEWRdHb7+vKKDp786sjRKvT24IPVKyfvnvvSR0HG5qoVCsuO/LyCd15ZPAnNLhwsOVWTf/DwyY7+gYA4+JgGJCkIQBYAcDIYzFyeMjE1MWliVOTjfvHNEyWV2r4AsSWadTOeeTo6PBAwn3S6NOvSp6RMDFNEF/11tnrzL7//fWjVypnLZ9qncJcTe85frGrq6PxRoIQEmrq6JNHnT8tJTozJsKbptH0BsvV0aaW2VyI2s0mXOdkap/T5NJuLSxpr7rrLiqqq736x7FX7ptzZNtxrxr7SsoYD1Zf3UULqBQ4QgZCmc+6WdmVXd5I90RRjS0vVaSWJbC0rr9T2+onNlKC3T7bGqv2+ga/rbhy3GwzGQ/lzl6DjH3xeeqF+W1n5ToGQEsY5FQAQDhCRksazrQ/+0Xg9E7ITDHG21FSdtreHbK2orhzr9yPDaNBnW9PiNF6f/lun67EFTP7uxs3WgqqajwRCimXOKQAmjPiLDTvtfunDR4Njur0xWcb4eJslRaf1ecnWy9eqxvq8yNDH67PTUuJU3V0DGypqnF2PB1h0eDjtkKRGDki7ACIAIGTYuCabXr/vhahI635Ho3OM1zOUZdTpbZYU3Wi/j7x1rb4qwushmaaEuOlmU3yCShVftGBeWibkjKPuNlcBl+sAUAEApYRwDiw6ljtr+5ZZM61Cdzd7r97hUHt9fRlGg366JVmn9HnJ9npHpaflQfT0VMu4aXb7KMF5m/x2v6X9VFvHcTDZxUduyDjwyS6ox8nylCxdXHRmUpK+z+OJ3+Nw3hU93o6pRr3enpaqa3e7n3KNDo9emD4lrOdyNf/iesPQtuuOz9jO94/w8nJSDnDyxKcXAazYYjbu/3jjxrFDXg/Z+dPPHQdcd068n5yY/MbzOVksIoJCqcJopYLduXqF5J4+7+js68sF0BYKCAgARIV6zGtm9ai3Y0appm7Iz5+gedSqHBgYwGyTQeP3+ru/bGq+PU6pTLJNm6bsulaLZpeLTnw2ncwI19DKey0ZpqioeZ2MadjQ0C0BQNKalKRPCxfnzcmxJJsTg4PKiw03Az84nL3jORfPdnnaGYHi3edyrEGXkx68cSu419HUOIkwmpycFGm3pJhWGHUW2e831HZ7L4oAJGdb22CvJEE3wRysLT5BC+64K9wez5GfHrSn9PYHaoxabfaVurpZLqnfW3i3tQjBwWObLl765lDs+OfNZrPceuG8wtU/MAigB6FHnJ81TusvXfAy/3PuLG6MiPheIMNKSI+CImwNBOV8CoASwBoVdbxs6QJenJPJp8fG9AJYREPDGE45CHlTIyMrlhr1tWq1etVSQCgI5SAJgUPxTQAI6jD16uUJ+mvZ42OrAWFxCDbCHIEiDkDqEwJ5YqehNXJGAaQBiKfkP9i/30Fiiq+awBQAAAAASUVORK5CYII=" },
    Lockpick = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACD0lEQVR42l2R3UtTcRyHP7+dk6tAalp4ZaH/gF0EBoXMsajoDYvTK5RXXXgVSUGSrplsqElbkpmRRYm1aWXrVSZrlEYb4kxnW26zWKmb04MuLed2zreLJknP9cOHBz7APxgRMQDKPfsPVtpevPryfXxyzjcanGkwX+8BzxeyFTLSMjtxqtQYmxEpkSLyDI1M+QNjIhHRY9vLwJrMzG3LPscYg0q1cfvAkC8RiYlLJcIx/ab8fJ1as9N+rfHmMBFRtaGuZ3mdA6A4faaskojI1HS7A0Du+4/9ESKiwqJiu9cfFAeG/dM8ADidTsYAKZlIrAZkeW52Nl5eXi663W6vJKWk8Nexvp/zvwrWZ6mUEASBUygUALDlwaNODxFR5RXjw3TqWgB5au3u6vnFpNze8WwUabng1p37PiIic3OrB0CZrsbYftlQf7ehsakjFI4kfaEwaXbtrQDAbzXdaPYuJIn0hquuHRptp7PXHY2ICzQei9OPqTmyvXH8PiAcrwWgxMWqalcoHKGqmtpPuZvzWhzvPkwPjgTp3IVL3YePnjTsO3REB6AIwN+aJ89fx1ta26LrNuTcs7/tXeof/Exnz1cEAOSs/CmdzhSTExNydrYqy2wyl6RS0qq6+lqHxdJWyvN8lIg4q9XKATqFLMsAQHxX19PuYrVGm6HM4Fwu9zerxaJHarFPEASOMSbhP/4AA3wLcsdbiBoAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADQ0lEQVR42nVSb0xTdxQ9v99rCa0oqQ1kwshmNBg3szGdGbguNTVjZCPBodUiC8a5ZFmyZW4Rx5jtkxjNWOImGdvUTD9s/lkoJNSAjlHEgtCqhZkyaGRka1ZomEiltKX0lb67DwIZzp2v955z7z33MDwGjDEQEQewvWLf/j0Gg2GNVqtR+v2jMZvtsqftSsspxtjt+Z6lXCJiekCx4bm8ql/sHRP0CGLxBJ2s/84jCMKrgiA8yhc55xwrNJqyzu7eCBFRR1fPZLXZYt25u6zuk2pLm290PExE9EVd/QCAvCXT5xU11ZYj14mImlvaAhCEnQDW5G1+qXb12txT657Z8IPPH5h+EI6S4bWiM/8WEDjnAISt17qdDyKzkqwvLDoJAMVvGmsnQ1GaisaTT63NPX3oM9FORPTVt6fdiyYYjUbIssxU6ekarVa7zD/2N/MODrlFUeTRSCRlVppDbDbOMzIyprxe7yARYdUTWSrFgsA9q5VxzikWCiqj0Zi0KitbmfNkzmoA6Gy/+o3JZGTqZeqE29lz5sPKqs8ZYxScDEqL68/fX3DkWO3NGWlO7h8coY0vFhz8z485N3V0OSej8SSV7n7LuoRcLR7tj8tEvw375rYVFX8NIHf98y8c2pi/xZKd83RF4etvnLA2twaIiC40ttxPSVGV4KFxyK/81PxrMCKR645XytfpG9VpaZb33j/Q2O3ql0f+GqebfQOyfzxIUzGZzjfYptetf7ZSr9crAGDzgYNV7sBEiDpu3JJe3mr4MiU11XzV7pgJTITI7blLPzVdjjRfsUvnLjTcf/eDj7q4UlkBgDPGgJIdRptnaIRa2x0zm/ILGlPVasvHVYfbh3730bnzDfeKS0p/BLBdUKWVAtADWLkQdwAMNcdrB27fGZJf2VZ4EYDlUpNtxtXnIVffAO0q39sLYOVCZDlnEAQBoiguvl8BQBGeDiF9+Yr08n3v6HKyslUupyvocvUOX7P/XMe5ENTpdIrMzEyyWq0AknJNTY28GN/yvW+7y0x7NhEIAJBIzOHs2e9vtNqaTIyxMSJiwHzxMRD+9P2RDIXD2f7Rsam7w8MTzt6e0eud7fXJRKLHbDZzh8Pxv2QA+Ae/opfomyOWnAAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEc0lEQVR42o1UbVCUZRQ9z/O+7y4wgC6QQkymNhl+kKSTaebQKNVoYjWONX6OZtmMjWgJCQQLppAa6ljSOI5/HMc/5uhkRpp8bUkuH/IxrgsEsqwKoS7Lyq677PvuPrcfrKYyZff3fc5zzr3nHoYnFOccQogUXUTkkrQ30pKTXkgaLcsys1gsrrIzZxoBcYpzqU2IIANA/4XFNmzYoABYtXVbdo3F2jqgBgTdLzUoqK6x6c6qdevPA1gsSRIAsH8F45wDwOrvDh223Qe50to5dPLHs7fOlJ3vbb1mHyIiEkRUsLPYCiA99GakytBvyRs3b7lEROQcvKfl5BWaRxkMXwCYD+Cd0TFxefu+/b7OpwbIHwjS8jXrfgUwaQQaETEiYnHxTxutHV2+QFBQVq7RDCCVMQYAi9PeTj+UOOG57QAyvjlQepmI6I/65oGwyMjsEVJD7GJWrF1/VhDRb7WNg+B8s07RQVGUGVm5eVe9viEyX27xTpoybUdEZHSetaPbd9frFwveWvTD46JZiEXc5KTJiQyE5qbGPghR61f9TNO0MTNmvhwTHqbHlKnJ4c+OnxDn9Qy2tLW1uaLDdSx5eopBfpyipmnMYDD4/X41QMQgBBEAplMUAtC0u7joHEi8WVff4DJVV/wMwKuqQwwAVL9/hG0kRVEA4PWsXKOZiMT5qhoXgJUFBQU8ZIsxABYCmClJEuSwiKxGS7vP6fFT2qL0k49sV5ZlAJj3/oo15X0O19CQINq5e38XgIWyLIMzBlmWodfpoAz3pmblGs1BIvq9rmVwdEyc8R+rhMCWfrCyotdxV/NoRHsPHu7kXFkbMvhCAKsBzAYwl8u6jMycPPNfjkHN5Q3QRxszLgJIedh3895dtryi++Zt7daAj77ed7AdwOZQ06Ydu0o6yi5UO0sOlP6590Bpe7mpxu30qNTjcFNB0Z4uACs558O3CuC19KXLKtuv3dBsPQ4qLC7pBJBheGrsthzjdstPv5T33+hzUq/DTf1ulZxulWw9Diorv+j78JNPzQBWhVQwBmDWoiXv7di9p2QBlxTp+PFjncWFX34FwJqZk3906+eZU/sHBtDV1aWeOnmiSafXM51er7tut/deNFXVOh23T3POrwghhof3zPiJRy5U1/jqW1opM7ewHcBWro/4OHn6S0eOHj9xs/lqR+Cz7PzGceMn7AcwB8BEAM8DiB1Oo0dDQZ4565VxsTExYZVV1QMlu4pKIkeNEtk5+Tvnz18QL4SA0+mEqbLCdr3bZlQUxX2fCREhGAyy0CWIB4Dhep2kqird7LnhgtACsWMTZs99dW683W7X+m7d9jQ01N6xXr1ymnPu1jRNeijziDFGj2eg7Hbf4z6vl6VMfzF2e9Gu/KjoaMWv+slm7/bmZm4pBXAOwKWQrOCTAllyezxz4hMSkxLiE6LGjI03REVFRzsc/ay6qtLWabXsYZJkJqInpvGDMAAwOS4hcdO0qclJjDHBOWf9/Q61uaH+RGrqvGMmk4lCM/pfgH8Dohgu1hF6x7AAAAAASUVORK5CYII=" },
    Bot = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACCUlEQVR42lWSTUiTcQDGf//3/2pFaMUCzUgIFEsYtcw+GBOkFCxCT53y0rFcHTp06RIE0SEhIgg6VEQimC4oS/twZpSS5scGpohJhr3W2prbu73vttf9O6SHfpfn8PzguTySf4i1dAEVQAmggDQg13q15qAppYTb7d527/6j93PzX2MTU+HozVt3glVVVUVSSqTUUEoJAB1QQggF7DaWjdLlyO9Nnv2ejSk7e/TSxfM+YA7ICiG+rS+IplMtba8HBheHhsdW+t++y0T+mPloIq2GRyfT46HpxMs3waWmky1tgBAul6vsYUfXp8bG+p3h8MxyPp93YvH4dqGUKi7eEpNSk5591aW9fQNLZ8+cPgTgHRr5bI5MTBvABd+xhgDQCrT66ht7AP/o1Bdj8OOYCXhl++27zxuO1++anAw58WSi6FXfixML343xA7W1W7ufdJ77MDxWUL13T3lNjae4dEf5QT2TyRBfMTHNJLlsjkgshW3bUtc0IrEUjpMjaZrEYgmyuSwA3o6ugNnZ88wA/J7D3gDQDDTXHPEGAH+gt9948LjLBLzC5XKVXb5ydbTOV1c2Ozvzc3V1Na/r+gYAx3EyeoGuVVZUlgwEgz/ab1yrlZZlmZFo1NKk7lYqv9myrMJUOiVS6ZSwbbvQsiwZCoV/PQ10X1+YnwuuXwKgHCgC8vyPBiSBRYC/fevuGWdEbhMAAAAASUVORK5CYII=", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADAUlEQVR42qWTW2gUdxTGvzMz+9+ZSYImIGIwXto8KPWWi7KKDboiSpO4KrSIsjQXMCg+eENUlCFiCRZR8IaX1AgppX0pVBIhPoTWEIuKxtJm8yKJZtuNSVYSs5eZnf1njg8asWkfCv3BgfPwcc7L9wP+JzRtVwrnf/T52jWrg4rmk0L4RF8k8uLRr91XLMsaa2xsJAAeAJ5+SGFmCgQCBRevXu/lD/il+wHPLiyq1jQNU8PMNPVcAwAi8ogIAPISTrYnnU4JKYH6utp5+QUF2nAsugBAEQAfgDQRvSQiMDOImYmIcpaWlB1u2N1QLXRDvIrHBTMb4XB4DgPU3t425Pfrr1UidXxi3Gm+ceOn33sen2XmFJiZ5i0srr//qEfyNNKSOZXlf9D14Imcu7C4nplJUxSVd9XUla4uX6He7uh8/t2tlg4JTLrZrKoQfQwi9jyv3y/8UoWnhmvrNlduXL+gomJdqaKo32jMnj4Yjc4AwLE//xr/4ftvLy0pLd/u2Lb+rK/3KAAUL/7kiG7kOH88efhjcOOmAAAejEZnMHu6trkqdOGLHTsrXcmUcTP5Qogtt1pajyaSSSNUvelnKYGbLa3HhPDbFYESKbPZfNcDfVlTU5lr6he0T9cFN2zdun3m2EQKiYlEnuu6s0zT4KyUcNzJPEwCpmHAJwS7rjsrkUrkjY2nEAptmzkyPLxBO//1V019kd6DTU1nFoMoruv6067u+8PpVDLXUH0DUIGu7q5R08xN6rr+VCH1MyeTKTh+6EDf3Ttt57T4yEhzdHCwPOM4ixLJCdtxnEhDzc5TAASAMQA4sHf3CQAugIhtp+2MY/PAQP+9+MhQs2ZZltLRec95FR+lVWXlRScbTzcbZo5kZnYzzn4AEH49TUTk2La2fNnyubHYELEnHcuyFCIiKEIE9+zZ11pVFSr06zrAjLfN5PeaMBgEQjKZRPudttjNa5fDrut2TnWaAQSXla3cYpq5BrPH/2oeKWSnU/Zvjx/eBtD5NxnfufDfFP4g+wY3UIx3ZFxh7AAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAERUlEQVR42pWUb2yTVRTGn3Pvfd+2W1cKLNIxtpERYUykwBSMyjA4giCKH4QYE4Mi4sKIMypIjJJojDEgIAQhZoH4xcQE4gcMjImgSJB1pivd2GYkGslMmIWxbuvb9v17/GCnKCPq79u9J/e5zz255yGMAxFBCHHLvuu6+DdonDUDCAFYAMAHwAMgANwAkADg/GdBZiYi8s2+O/ru1q1bnwpPCEvbdTgYCMj27+Pp9997500zmz1KRKJwEQoGxkVIqVBXVzfhmfUbTvA/GBgc5jtn3/W2lBJKKUgpIaUEEf3NmPqrbeS5roN4PK7F4/HT/f2/+iNTIqT7fP6dO3bUGYahfrlypcR13Sk3vc4GMEhEzMwEgFVBjJk5EgyFX3hy7dpFoVBYpq6lyMzn4bE72bZtpTQN69Y9u1pJOUdISUREoyMj5udHj7RnRtItRDTAzARmprKysqIZNbV7z3d0GjwODrNnMXvj1b69EDdmzKzdW1ZWVsTMpDSl2HHdOXve2L7y/nvnF8W7frxx+fIPWY+ha5qyjYwRZPAEIgIB6aLiYsOxHQ2AVVMzu2jxfQsmNTZtXrmledOnSqkOZTsOBYPBUEVFZYnneXzw4486Dx3Ytw9AFkAAgAmgotC3fgD+Qq1oY1PzSwf37X64oqKypLi4OJTJZEhIKdkwjHDGMIQQgoQQHI1Gz0XKK8P1DcufCJVOmSSEOCyEOByaWDqpvmH56kh5ZTgajZ4TQrAQgkYzo8IwjLCUkhGcOLlxxarHY61fnc3nbI+f29jUAWBp82vbYtmcyRs2NScBVAOofnHzy8lszuSmV16PAVi6vnFzh+V6fKzt6/wjqx6LBUOTG9WKR1c9ffjQJwszI8M8NGzAsq2pAEqrq2eQz69706aVKwASAKqmVymfX/eqqqoIQKnrOFNHDRPz5s7VPztybOGG59eZ4lIymdyza1fqUk+vZ1sWbNsaBpD9LZVSFkOk02k59mmvX7suLYYYGhxUALKWbQ/ncnl0dV/y9u/dnerp7kqqvu6L27d3X+z/4MP922bOmjURJK6GI5Hu1hNftJmmqU61nTy1Zs2aKwDQerL1OAlpnTn9ZVs4EumWQlwFUJtIxEfe2vbqLgAtSko5FAgEYpqumVnDwNDQDTs9MKASAwMtiY72MwB+7kl2hgsmD/QlO08C+AmASg+n7Xw+BymFGQwGY7lcbkg5jkNEJK5fG3TZc7Fk8ZLpJQH/fk33S03TTcvK657HEgCEIFfX/ZbrWj4zn3cX1z80PTM6inQ67WYyGcHMpKQQDKC3tfV4Yt78+eXLGhpqljU01AAEotvHFDPgOA56+vrwzZnTCQC9Ugimm2Z5ybx7Fm154MH6uZrSdCZm+mPgbxUjYmIi27Gt9gvnu+Kx73YS0Vlm/tPDmOgdAGoB6IWcu53HsZoFoJeIUmNpc/MBEiQYhP8HAx57Y0mP3wGk6C5Fhx2uWAAAAABJRU5ErkJggg==" },
    Player = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAAB5ElEQVR42k2Pz0uTcRzH35/nu1VQh3nopCeNRjGx1UCEYJ2LJGPPYYGto4E7FHSLnv4BDxatoEORtYNWk1pBXfKytunTaO5Hc+bMyB22TLYsH6ln7w5N8XV9v+D9fgvakBQRIdTeU6OjI+daLSASuTcNe2tmJ9vGMAxNRDDg9weTs+Y627xPz60PnPQHRQSGYWjbviilAMAVnYoVSXJsPBIbux2JkeSTyWdFAK62IwCgaSIA4M7MF5upD/ObALoAdM1mcptmttAE4G47mgMARdMA267l8oXqcDDgHrt1947SBD6vZ9+j6NMVALW28/+HrutKKYVeX//g25lEtWmRTYt88y5R9fr6B5VS0HV9Z5OICEm6PF7vUE/P4Qt9x04cBYBsNpNfKJWmSrmPz0XkB0kBSQHQEb5yLf7p81eu1hssL1dZ/lLlar3B4uIKR8JXXwHoICkOEWHfcZ8+fDF0Jl8ofHsdfxkn8EeEYtu2dn4ocDYUunQ6mUoEROS+AwCOeHrdTucee+Lhg+kXsckwdvHr50br+o2bl7u7D7mzc2loANBoNO1KZUlZW9Zvkpppmk7TNJ0kNcuyrEplSW00G38BwAEAqWR6Yu177cByuRIVkdaugtbBzs7H9bX6/vLiQhQA/gGrv/PfcooC5AAAAABJRU5ErkJggg==", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAACu0lEQVR42m1SXUiTURh+zvm+0Lkh20BTpkNdmZIEkT+EpV1EgUQQsZElhiAagVBmGnjxXXkRRlHkRWE6koIyTYQKlyil3Rl601Jx82fhnAv/5n6Efd/bxabNnwfO4eV5H855z/McAXvAGNsuc3Eo/jwEMQ9KWAbwN6Z3MIiIARCNJlPdq87X9t/TM5v2qZnN9g6r3Wgy1QEQo5r9kCSJM8aQlGKoHPr+I0BE5HIvk8vtJSKiwW+jgaQUQyVjDJIk8X2Ti4IIAOqGB802IqJPX4fmTdk59ZnZOfVfBofniYjuNjXbAKgFQQCAXZNwMUIaO7re2mU5rFy6Yu7cbl6+aumU5bDSbn1jB2CMHsB3NgCEiEF+j8fr41xASUlJDoACAAXnSktzOBew7PX6APijZtJBBuJk0emWucVl2lKI3vX2u95/7HdtKUSOPx46VVTcEqvdCx5t6K9X1Vgn7I61EBGFFKLxX461iqpqKwB9VLNjIovNn4gA4AiAYo0+qSw/P98IAD/HxhZ8K97PAEYBOGK0YAAYEYExJqamZ9xuuN9YV1hYlKJSqWR/wM9AgEajoWAwKIyMjC4+e/q4ze2aayMimTEGUZIkxjlX9Ekp5a2tj1ouXCxTT05Nwu1eIkEUGQCsb/hIp9Wy2prao8mHk1vu3alb4Zx3SZLEEY0kobL6ls3p8tCT5y8WMrKym9SJOos6UVceWYmWtIysxraXHfOO+SWy3Li58x/EqAX69DRD6urqitLX1zs855x+uOudjMG/sYGeng/HzxSfrTAY0lIBaAH4t91ksizHhYIhLoflMBExRVEEs9ksmM1mQVEUHuEoHAwGuCLLcQAEEEGM3uIbnxifVcUnpC963LOMMSIipbu7m/6HxCjzWK5zwDYQmpqadAJYj00CAE4AKAeg2xtxTK0F+DUAedv8PxysTAnZiQTjAAAAAElFTkSuQmCC", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAADjElEQVR42o2UX0xcVRDGf+dc1m2yrdCaXUgbwVrBPhE1tiliDdZKmhhSTbA26YNPmtbYSCRNmk3TREzbVIzRp/oAEqup1RKVIiXpS0MfamkLBjHKUitdFOkuC7ssu3v3373jAxeEugS/ZF7mfDOZmW/mGBSGUkqhlAJ4CNgC+ABLKWU6flUwcAWfAA8CjY37D7y0ffvTFQLcvHEj2Hn+qx6gU0Fc/uWuCCUiqrq01OMtKzvxfXdvWO7Dtxd7wt6yshPVpaUeEVErVboArbUG2PflN50TIiJ3J0LpT9s6AmfaOgLjf4fTIiJnz1+YAPY5XL1idQ7BvWNnXXs8mZbJqZnMrvo954BaoLaufs+5UCSaiSVM2bGzrh1wOzGF52kYBoDv4NtNl0XEvtB1KQQ0uN1u3G43QMN33b0hEbHfeOudy4DPiVlMWFQgcT5pprICqri4xAV4M5nMwpu3uGS9yxZU2jSzQH5VQQC9+bGq1t/HJ/NmNm8df/90/xrPuuY1nnXNLSc/6DezeSswNpHfXLW1FdCrCbMgSk3TEf9QTkRyIjLw80h6cHgknRWRtC3SdMQ/BNSsJsoCDGcue989evzqL6PBaDRlyUwyL8OjwWjz0WNXgZcdjrHaYiuttdi2XQSUAs8Dz5VXbi1TQPD2yD2gD7gChLXWedu2ly23KpDsyfItla83NOzdVlFR/kA+b5FMJjSAx7PWNrQhY3fHMr2XegaCd0Y/V0r95MxR/nO7wDON+w/0DQz9mp2KmRJLWRI3bZlLi8ylReKmLbMpS6JzWbk+MJxreOXVPqB26W0rQGmlxBZZv63m2TNt7R2vaaOIa9d+jNwO/HbPsm1QTiMiaEOrysoq3+5dL3inIhE5eOjNr4duXj+klIo5lS6KsPv0R5+Mj45NyHunPvwDOAw8AVTfZ08Bh0+1fnxn7K+QHGs5GQReNOYVN4oAsW0bYKPX6y0Jh8N0d3UNAJ+5XK6k87Z0r9iQywW6f7hYV19f/6jP59sAepM1zxM934kA2oWtdCwalWwukwRyfr9fW5ZlWJalHTP8fr8OQc40zbnZ2VmxcpbC5Vpcn2VLGZmeLspmsyqTMRUgLS0tNrDMHJ+kUgk1l0ioZDJhYOXEEQbDUVhActOx2CMjgZG5wVv9X9j5/BCFP1AFWPF4fG1kJvrw4OCt4ck/x88qpcKFTnAjUMX/gwIeBzYtdf4DMj3afXgA6pIAAAAASUVORK5CYII=" },
    Skull = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACIklEQVR42kWQW0hTcRzHv7//nOal5mI7XkJrmpJQPYm26GJNsl6y8KELyLILJD0mZLR2EBKxeustyqZS1ENZmuJmHDtDg5J6CMtpDzHUXcyWOwlO3M6vF6XP44fP08cAALIsC1VVGYC0t7LyzNlz553VdntdCmJbaG42DGAZsiygqgxZlgURYVNOzqGeZy8+x+J/eYMlbZkfe3o+WfLzDxMRmJkghIDRmL27b2Bonpl5cESZveVu677ddsfjVfxzzMyv3w6HjEbjHiEEAAA3XLKHmfnBwy4FQBH+U/So++koM3PLTVfXhiwYeT/+MxhaTORKefdaWl3tJeUVjpLyCsf1Vlf7Fot0NxhaSAy9U38AkNIAmEwm0+bvU1Opjo7OxqsXnXnbbaVNBgOh+ZKzYIetNBqYnknlmreaAZgFgHgkEtWsVmumrlNGkoHYnxhiv2O0xoAQIkOySpnRaFQDEBcAIl7vsFpYWEjh8LxWX9/QD11PJRIrydOnGt78WohokpRHw0ODowAiICIAsPcN+BJeZSwO4P7Yxy9JZXxiDUCn+mFCe/5yYAVANREhbf1vMBD4tuRw1FoaL1w+0ORsfMWcwpXmazXZmVlZ0zOBRQBBIoLB7XYLv9+vhULR1Z1lZcfs9v3FpbYSc1XVvuKamiO7vk5Opnp7Pa6FSFjRdZ0IADEziIgOHq19crzuxMn09AwDAVhZTSRHfL5+v+JrWm/wD3H5+y54SEKDAAAAAElFTkSuQmCC", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADbklEQVR42l2Tf0zUdRjH35/n+z3uLjrYIXJwINMhWdlsFDTm5h8u/Mcsk7wLKwSX060V6XBuuNtuLdfWT1hkxVorMWQcpYIOO8BKI1rogGvOivHrCA6BcWfYxfe+973P0x8d6nr/9/zxeu/Z837eAnclhCBmlgCQDmATTBYnKWCpabMArgOICCKwlAIAA4C4CwtmZhVk2l13rK5qW9mTmxw5uekAxPT0n5EfL1/57e333/k8Ho1+LQQZzPeYMLMAkPJYcenxK339tzmp8akQj0/NrIx8ua//7+LSzW8CSEkyAl6vl4gI+QUFrw0MDi8zM5/r8s/uLHd/4nDm7XM411Rvf3rnR2fOd4WYmX8ZDGiFGx6qISJ4vV6CoigAsL7x089+Z2b+osU3DuAp/F+Ksv1ki2+UmbnhRNMfAAqTLJC3rmD/aDAkR4OheGZObk3yiNn34NkA0jIcOTUT0zfjI5Mzidw1aw8CAAFAUVHRhrX5OWJwcGjy1uKCveFEk//4u/X+NLvdnWa3u996r97/QWNT91/h8KrhQGBqXb6THn28pBAAVABISTFbFIDHxsfkq4eOVLz+yoEHAWBhfsGrEKGu9tDDADAZnEgfHR0zVAG2WqzWOxvM3py7taQZwuHItuu6btYB6ADihv6PrseiBgBNAvG4Yc52ODIi0biYCU2HV/KHyWIpP9t5sXXjxkfUXc8+c62sbBurqmr2tbXOExG7XBVZhhHXe3q70dFxoWRoOJCocO2q0KJLZ1ZSsFe+fNA/MT0vz3b1LAFUC+DwDz8NLH/7XZ8G4DCIjnR1f780MhGSL+074AdgVxQF5PF4CEDkVPOXbYHAkJFhz7BlOp2pm7dszbVaUy02m81cumVrXkZWdmpWlsN29drV+OmvTrYCiHg8HlLfuHFDMLNQzfctzs/Nc+aq1Ynn3Xt2fNzY0FtdXVmvKEJc/3U4dvTosR2xmJYIhxeFqqaEY7omhNstCO3tUlEUTujL/T6f71I4vEhul6vEvefFkvutZpNVVdXK6v1PlJc/VzwZDNL5jnO9+vLtn4mI0d4u75SJiFhK+YDrhb0tVXurimUiAdVkAjODWULTYmg+1TzQ+U1bJRGNyGQj1aQBSylJCDHSdaGzwYgbtZmrM80Jw/jvi1UVCwtzsUs9Fz9MwgRAAsC/0MOfSu+CCjUAAAAASUVORK5CYII=", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAEtElEQVR42m1VaUxUVxT+7n3vAePAZAq0wnSxWqyg0FalWq0WqLbGYlu3amPRkmhsSWNjgkvdArWhC9jFBm2c0mBdakxV0jKIy2C1tabVoAQIgw6DDjPzBnABQWYGeHNPfzDiUk5ykpubnO+e830n32X4f3DOuWAAgkJIAEwA9AAYgG4ArZxzjQCQEByAuL+YDQUmhDAAmDk+dVLa9LS0sfFxcUbGOVSP2nn2rz8bL174twpAFee8WwjBABCG6kySJABIen5CasmhI2XuW7e76eHo6LpDvx4ucye/MN4MIIkP1PChxgSA5DlzF1hcqjdARNR2q0uUV1rbtu8027bvNNvKK0+2td7oDBIRXXOpgVmZb5UDSA7VDoIyImJRUVExEydP3eP2tvcREVlOnFKnvZJRCmAhgIkAJgCY/9K06T9VnDztJSK66lb7UqdM3W0wGKKJiN2lcKA7zrMtx6zXiYiOWI6r4PIGANGSJEEOZYiSGB4Wtqms4riHiKis4sR1ANmDXYYO+hmzMw/2BPrIfk3tHzUmqZiIuCzLkO6NwyXOIcsyiIg/PXpMcbPL29/t7xUzZs85CCCScz7I3ciZM2YmDgtXYD1V5Wy+bDvMGJusaVpOUIiMkIoUFCJD07Qcxtjka/bLZVar1RkZEcbS0zISAYzgnIMTEQBEx8U/biQAjqamFgAvF35bXHKxtq4wv6DQzBVlKVeUpVu/LDJfrK0r/OLr70sATGmy21uIgDiTyQggmoggh4SROecSA6B6VDnttVnpuas/Gtvt07BhY3LCmTOnl3GJYeP6NQl3fBpyU5LHVhy1ZHi8qsQYIEuKDAxg8dBmd7a3t/cAQLwp3qj1a2EBDejr64c/QAiPCPfLUpg/0B+66wWCWlAZ8eSIaABobfV2AbgNABLjHEQUNEbHvvr67Dee0en08uf5mxskRderN0Tp9+392VG6a8c5x5XGm0wON0YaDBEH9u217S/90VPwVVGK3hCtM+/6odpWX7ubc+4DETHGGIyxj205dupsb3vHHVqV+0k1gE/BlfcAFOZu2FKzdlNeLYAicCULwNZ1m/Or2zt66Pdjf/TGDI/PJyIW2sVBpRPnLVpirbM5tEv1V+jN+Yv3xeh0psx5i35xeW9Qg91JmXPf2R+j05neXvDuAZvdSf9U12vzFi2xAnj27h5yACKkdOPRyoqzbrdLdHV1ker14KbfHxemSPH2JgdUVUV4mBJ30++P9Xg9wufrIbfbJawnj58DY1dCGEIGACEEY4whXFH6fT4f10fqxXPJKaM8zpaFFstve13OljomQaqpuXTe9MRTiyelvjjS7/dTT4+PK4rSCyKIAeroYXNIz16Z03Tm7/N04VI95Xyc6wCQBSAzlMvWb8xrqqlrpPLKKnp/xYd2AOn3m8P9fsjy8vKkzwoKlmcv/2D10qysRGdLS5fzqqOTS/LAJMFgf2JS0iMREcMMh48cathTWlK8csWKErPZrIUw6AFAxhgRETc+Orxo7Zr1OQkJCTpJku69yoBAoBeOZkfgu2+27Vh1vW3dVsZESF0a0rFpYI9Gx8abcseNS0lgnN0zeQ5QkKjxckNzm9u1jQ2I8cA38B91VE3EWfvnTwAAAABJRU5ErkJggg==" },
    Spotted = { [12] = "iVBORw0KGgoAAAANSUhEUgAAAAwAAAAMCAYAAABWdVznAAACSUlEQVR42j3RW0hTcQDH8d85mw9KodgFTcuEI3PMS1ZmyxAyUlI3L2eVoC1XQkkpYVhCD4IPBVaUL8mmYKgR6Lyg6TZB6YJ7sM3b0WliDxXYSlBq7hx3+/97sT6P39cvAwCcQsGXlOnyRFEkNpulY215eQ4AEjguXaPRVkdEhMtHR0bGXYJgxim1Wmefdm7TXRXXDA+xS3+9uulft0/PeE6oz+pkVyr19Tf0lVldb/omHjQ2ji0IS/5KfVVuplp9zj41Ra2W8fkgWG9R/vnkldW1P/IdyRfyBwna203uwouFMV3dhtuRUZEMBeD1bMNkMplfdXa6yy+VQZLEIJOSkZF2cH/MrQKNpuRebU1s/7DVvbgoBAFAlaJiddqCQy/aOtyjgwODX9e/GQEA+UWldf4QpT3mITunTDWub2wFvv/cCiQmq4yve4emfEFK8zQldwBADgAsy4ZEaQcBfwCUEuoVd0AIBcuwoKCMKEkgJAQAkB1NUqWHseTCr83fCYYqgzI6el+cxTrmmZ1xbPM8r9RqS5UtT5/9WF0SNsL37llH+dUq45xrjaZlnu6uqavve2d3kBnhM3UsrND3dgetrb/fezIru2fe9YWWXq5okxMCWcDng7awKNZqGXWZ+/uas9XZbIgS6vw0TQ7Hx0dpi4tTJUkEQGQ4win4x0+ee8cnP9KBERs9k5P7f1xObl7TW+sktU18oM2PWjyJHMczAJgDcXH8sdTj+b6AL+hyCe0vW1vnAeBuQ0NaEqe4KQ8Lk806nbbNDXf/X+yIIqmsxsJnAAAAAElFTkSuQmCC", [16] = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAADuElEQVR42k2TbUxbdRyFz//2tpTSSztuRZg4WLRm7UzIaAARtwTFgRmZGuNLzDTG+LK4sBCyqBMdUWeWZYiMlSyGbEzExJgN3Jagk9khSlvEuoGmQKGMlsECoqVvtPTe3p8fhoknOZ9PTvI8KtyJCsBOQRR3EeN3KFIqBWAFANsoAFjVOmFPVrbwYCqRMABYAECwWq0aW2l5U//3A0s+/821ueD8+qHD713T6/V3EREjIqbX601vN73vCMzPr/v8N9cuf3fldkXlzg9sNpua93q9ZZf7rzQ8UVNt8gcW1gHS6HT6RCwWizDGaGM9lqHRrisK1JyKp7ra3XnpNNU/VVd7jWUZjft+G/29U8WruerHHzsanPH9CUAotpWJ95vNZo5jNOuf9XtGnCEA4Xu3mrc5HI4j6ykJZeUlr/MEqBjHazkVT8EZ32JVde19DQ0HDzxc+UiRySgAAFbCcQz/MjTX2tJqHxq8usyrNRmSrADpNKeSksmULttgHnQ4FgWD0fJlT/f+0h3Fxpm5hcj53r7bo57rq6Ipl9tVUXr3o7trdntujOmmfVO3Jia904NXB86AMQYAgkara570BxMyEX3SctK5yZR77tC7Td7Gd5q8Ym5e14m2DqdERN6ZYJLX6poBGBhjABExa4E151hLu4uI6PTZr64DqG7r6ByijXxq7xwCUHX6TI+HiOj4Z3ZXcXGxkYgYDwCryipTQCoASMspAqBIsswkAAoBSloGALWKA68AUBRFFQqF7vCxcSE7UxA+HB4dS6xEktR89Lgze5PY9WZ9o3d/faNXNOV2fXTshPOvcIKGRm4kswyGjwFkM8bAAFjeeOtgeyQSVvt8Pqm17VS11WLB+PhYxO1y/s1xjD1UUSlaLNuFySkfmg43/lhUtJXXZgrS2c9PNTC1TvfSxW/7uxUi1NVUvWYrrzA+/8K++pKSksL8/HykFQWLi4sYGx8L9F34psP980//DAwOd8bicfbcs8+8wgNgsVg0KacVLidvc55nxDXhGXE1Fz6wLadwS6FZliS6NT8/FZydDgGIm/IKrPFYLBVaXSUACi+trc2O/zEeq9tTZ7K324/Iclp96dLFH85/3fN0wDeZ2EBZ++LLr/bt3ftkDUApURQzXC73irQWDfAAfu3+4tzJeDx+oGDzPUZOxcvxRFyj1+uzotFoEgAEQRDC4XDG8vKSlEpJ5Ha7l3p7L9itVqv7P1V5AJVqnW5LWlKYIiVHAUz8T2UCsB2culSbqZWT8WgAgAuA/C8tF8jAuf76vwAAAABJRU5ErkJggg==", [20] = "iVBORw0KGgoAAAANSUhEUgAAABQAAAAUCAYAAACNiR0NAAAFLUlEQVR42nVVaUxUZxQ933sPMsorSHEYZBBQcAGllk2t1GK6IBq1WuLG0oA0tVGTNmmbdLNRC+JSm0qtKaUlxmogQatQOyOxLAIigrZAWBTQzoAswwgzzMaA897tD4eEJu39dX/ce+5ybs5lABhjjIiIB7AAgAiAAzAIYBj/bfMABLh9KwAdY8xFRIwxxkBEAb5K5YHs7HcS1UFBXhxjXGVlta7819IviKiDMcYAgGNMlomiNm1NyUlKej1UkmTp8eMBW9FPhXWmUeMZxtgQIiMjPVVqdc6txmYrzbC6xntTALJ5ngcRMSJiPMcBHJd9526La2ZsfWOzTR0UnBMbG+shdHZ2hnz4yefr1qyKE1s7e0Yrb1T08QKvqK2rv6/09r5ptFjAGPNwjzfl7e1989jxY78lJiYucblck+uTk+cnrIrzS9m5+5X8U8dDBADPqQMDvVwul6zVavo//eiDzwDo3LtcERq+ODN0wUIVZBk6vc6g6+1uu1JaknOltMQOIFT65nReRNg+X7VaLQIQBQAExnGCIHCKWQoPlUrVbzAYQtIyMt9PTU+PW7Zsmd9cpT9HRBh9YpTbOzpGiy9euHPx/LnvVSrVY4VC4cELAicIAu8mE/M2p2wvb2hssm56860yxvN5hUXneyelZ/sZMTukzh69uethn9k4PiEREU3KRAVFv/SCsbxt23eVNzQ2WZM3bS0DEDh9BssBZAA4XHShuIeIaMBokb49W9gSviSiGIy7BE64vChyecnpsz+2Do9aJSKignMXewAccudGTYNxgiAgQBSVWe/t1066iPpHTK6M7L0aAFkvxq8urm1sHqhuaBpYEb+yBEBW5rv7NMOj466JKZmy9u7XiqKoFAQB0yNzRMQBSLteVWsmIvnL3BNtAGJniT7bbtTcGpeISCIizR+1llmizzYAsQe/OtZKRHL59SoTgN1uDF4AwAAQAEw4nTIAOCec9Kx5Cc7JKTYlAZIMPHW5CJAAgHGMMRnA5OQUTXc2jcPxPA9RFJU70jM1hjEr9fQNSTvSMzUAMqNi4ouvaioHy7RVA1Ex8SUA9qRm7tE+6h929RvMtPPtLG2AKCp5nscMYERNk3L06/zuEZOD2h/8LR0+erIleOGiEoBdBmOXQ8PCi4+fym/t6tXL/QYz5Z36rhfAEQDpbmIBAAGJbySVXSrT2hJfSy4DWO7BI3m9bV0PadA4Tn+1P5Cq6xrNNfV3zC0d3VK/YYyaW7vocO7Jh7yHR27Sxs3lpVc11rWvJpUBmMcDWLwrNSMzLS19fndPj6u7q/1QhfZa/SO97nmb3eEj8ILXbC8vBRinGBwaQm1tjbGw4IeanwvOHPKdM6d+y9aUvWmpaer73d3Optv1lQIAeWLCIRlHRuRxs+mpyWQKAqCruFZ+sOJaeUhAcGicv9LfnzHGjE+MhkHdoz8B6AHYx8bGQsYtlknDiEF2TjhkAEwA4NDr+xx2u41bl7huvrfodVQGFK0tLQ9a7zV9PNynuzLcp/OcIQ7h0fGrT8RExyyVJcm5JuHlYINhhDMMGRwArEJkZKSupvJGdUx0THRCQoLfwrAwP09PT8yd67+47mbV7xzH9UqS9BQAeJ6HxWJL3LBh45akpPW81WqFzW5HVVWlo662qhqAnk0rsJeP74HVLyWs9fGdI3oKAtfZ1aFru9v8L4FljMlEtPyF2JW5EUsjQiRZki0Wi/12w606q2k0H8Awm3HYAoAwALPdRQYBGP7nBQQCULnzbM/kjrkAYv8AkbKeCy0MZFoAAAAASUVORK5CYII=" },
}
end)()
local GLOW = (function()
return {
    Player = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFJElEQVR42u2b3ZLbKBCFATGeZDeV58ll3v+FsiMLOjdSVVfn9A9Cds1mxlUUGtlj63x0Q9NAph8/00d+lfTBXx8eQH3y7+Xg5+hvAZBPAngakPpg0ZFrJDQboum9ApACs7g/AoBfEwNC7H/pPQHIinAPhAWB19IyyLGSpwGwxGbjvgdAiicgnK5wizop3hJcDAjIErSWP0oHwqf7hjop3hNeHGvQACDxGYCYtoR6kfgC6hKAoJm/FF/2+gDR2XtTllAnxUvB6G8NhAeAi+zs/4hBSAoIegQAJF4KXoB4CUKDgFpeK0jsKQh1Urwsi1JrEKzW56WxWna8XPgwhHqR+EWIXsA9aTEJBDXS7BvrAw7xvEavIQhXuIAUXME9zRLkg6KWb+D/mtJ/5NFIsU62PhJexTWyhgwe9ihNiG8ppU1Ay07v38Vn6AyAHICwCNFa0SxBmm43xG+B/kOzBDVsrpNmjyC8iBqBKIoFdCF8A50n6jQXcD8HZpYqABS2FgVEFeJ5qeK6gg4xgY7vEH93ACQlYixg7gBBjLqA5f8Swk1cVwBBAuDiN8VdrDmCFJ5nXMCL+BAELlgWbgkegDto/QTchZfCAHR2bY4KdWCWV4zhrwIruKWUXkXNIfCWPUQc4qsYLVIgOuRzhqJYwR8g6olJT3FGAmkFX3YAEsIiHqqxll+NPoL3FQuIE4qYO+SZUcADsShucGMt/7pD+CIgVGEBGxO/KCMEHyX477bBWWdoFMiBjtCKB7gbHAC+CggcwCG+Gn3D8d2bMfGynt0dBbKRyo5GhcgVXnfxXwWEY/xuu/g3BoXAkFid0NpLuvzRD9SJzA8HsQxA+IdBOH5/28UvwCVeFPGLYfZhN6iBfN9oTqAYQ+MB4d+9vu3fu7JnacwdXoxWz8E8QxpxgRQEgnzMihUqgPBtr1NK6RezhBXEC1Z2yXu+p6XFIymzA8ZtF/+dfdeqhMqj2eX0uTr8xIWRaC5fTnRWZvaHC6z7e4193kqD0xVLZHVAKDmrN92I2HiQ88Z+d2X1r/29df+shKFB8Z7vFADtC7TMLSkJjU2Et3yo28AwKCFwEE0BYS2UuEBqsOWt0kEaawPieejbWMgrAyENggTRFPEUAKICINCzUjBv35TITcb2nQU4KBQegdAdKyDPEmqg5VNgwaKBZMZdmfdvwCI66Cf+A32CB6E7z36qEySj9RtIYGppLD7ljUyH31hZQefYAIgh8/cAUHC5SmZvi5Hz24IJEQ5hHXSFIRA1sE9HW6XliQhPPAkLiabEVtD6yBW82EEdCWowyOHL0tmAgDK3WrorkhRdBYy74gZerEBnXSAraWe+UGnNxvhDnU2L38H15kDwRoPQKCBTyh1cN2VSgjrLswsjHMamQJDCezRkroMbljqYdjZj1Ua26tmlsc3w/x4YDdKsC0hRSVml1YbKKxZHmxC/BcyfZhZH0cbF7mx2JODTVyyPIxhtMCqcng5rlpCcVZt2wQYJJPi02Z+JBK0dGPxzC4BQxHA5u0WmGwFQvzISjELQAo4i1uyu3CTVTk6LL3EBCSGD+4/YJqflHujRLuBByGBjggyfZzdKkiL41ARoNidIys6sLNbou7FQeWarLDmih8XPJEVJ2Z3Fo8cC3rtqs3RoovPorDAFw+irt8unkUDnWWnxpGxIuPLABCmA3sWJEetYyxVHZtKVhyQedWbIO9ZyFkB6hPBHnhrz+oaICPo/H5u74sHpbz05Sil9nh3+BPCeXr8BxOc7Zz3MrAUAAAAASUVORK5CYII=",
    Npc = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFJElEQVR42u2bbZLbKBCGATGeZDeVI+T+p8i1siMLOn+kqq7O2x8I2TWbGVdRaGSPrfehG5oGMv38kT7yq6QP/vrwAOqTfy8HP0d/C4B8EsDTgNQHi45cI6HZEE3vFYAUmMX9EQD8mhgQYv9L7wlAVoR7ICwIvJaWQY6VPA2AJTYb9z0AUjwB4XSFW9RJ8ZbgYkBAlqC1/FE6ED7dN9RJ8Z7w4liDBgCJzwDEtCXUi8QXUJcABM38pfiy1weIzt6bsoQ6KV4KRn9rIDwAXGRn/0cMQlJA0CMAIPFS8ALESxAaBNTyWkFiT0Gok+JlWZRag2C1Pi+N1bLj5cKHIdSLxC9C9ALuSYtJIKiRZt9YH3CI5zV6DUG4wgWk4AruaZYgHxS1fAP/15T+I49GinWy9ZHwKq6RNWTwsEdpQnxLKW0CWnZ6/y4+Q2cA5ACERYjWimYJ0nS7IX4L9B+aJahhc500ewThRdQIRFEsoAvhG+g8Uae5gPs5MLNUAaCwtSggqhDPSxXXFXSICXR8h/i7AyApEWMBcwcIYtQFLP+XEG7iugIIEgAXvynuYs0RpPA84wJexIcgcMGycEvwANxB6yfgLrwUBqCza3NUqAOzvGIMfxVYwS2l9CpqDoG37CHiEF/FaJEC0SGfMxTFCv4AUU9MeoozEkgr+LIDkBAW8VCNtfxq9BG8r1hAnFDE3CHPjAIeiEVxgxtr+dcdwhcBoQoL2Jj4RRkh+CjBf7cNzjpDo0AOdIRWPMDd4ADwVUDgAA7x1egbju/ejImX9ezuKJCNVHY0KkSu8LqL/yogHON328W/MSgEhsTqhNZe0uWPfqBOZH44iGUAwj8MwvH72y5+AS7xoohfDLMPu0EN5PtGcwLFGBoPCP/u9W3/3pU9S2Pu8GK0eg7mGdKIC6QgEORjVqxQAYRve51SSr+YJawgXrCyS97zPS0tHkmZHTBuu/jv7LtWJVQezS6nz9XhJy6MRHP5cqKzMrM/XGDd32vs81YanK5YIqsDQslZvelGxMaDnDf2uyurf+3vrftnJQwNivd8pwBoX6BlbklJaGwivOVD3QaGQQmBg2gKCGuhxAVSgy1vlQ7SWBsQz0PfxkJeGQhpECSIpoinABAVAIGelYJ5+6ZEbjK27yzAQaHwCITuWAF5llADLZ8CCxYNJDPuyrx/AxbRQT/xH+gTPAjdefZTnSAZrd9AAlNLY/Epb2Q6/MbKCjrHBkAMmb8HgILLVTJ7W4yc3xZMiHAI66ArDIGogX062iotT0R44klYSDQltoLWR67gxQ7qSFCDQQ5fls4GBJS51dJdkaToKmDcFTfwYgU66wJZSTvzhUprNsYf6mxa/A6uNweCNxqERgGZUu7guimTEtRZnl0Y4TA2BYIU3qMhcx3csNTBtLMZqzayVc8ujW2G//fAaJBmXUCKSsoqrTZUXrE42oT4LWD+NLM4ijYudmezIwGfvmJ5HMFog1Hh9HRYs4TkrNq0CzZIIMGnzf5MJGjtwOCfWwCEIobL2S0y3QiA+pWRYBSCFnAUsWZ35SapdnJafIkLSAgZ3H/ENjkt90CPdgEPQgYbE2T4PLtRkhTBpyZAszlBUnZmZbFG342FyjNbZckRPSx+JilKyu4sHj0W8N5Vm6VDE51HZ4UpGEZfvV0+jQQ6z0qLJ2VDwpUHJkgB9C5OjFjHWq44MpOuPCTxqDND3rGWswDSI4Q/8tSY1zdERND/+djcFQ9Of+vJUUrp8+zwJ4D39PoN3rg7y/oNgCkAAAAASUVORK5CYII=",
    Zombie = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFJ0lEQVR42u2b3ZLbKBCFATGeZHcrz5Fnyvvf5QGyIwt6b6Sqrs7pH4Tsms2Mqyg0ssfW+eiGpoH8/eeP9JFfJX3w14cHUJ/8ezn4OfpTAOSTAJ4GpD5YdOQaCc2GaHqvAKTALO6PAODXxIAQ+196TwCyItwDYUHgtbQMcqzkaQAssdm47wGQ4gkIpyvcok6KtwQXAwKyBK3lj9KB8Om+oU6K94QXxxo0AEh8BiCmLaFeJL6AugQgaOYvxZe9PkB09t6UJdRJ8VIw+lsD4QHgIjv7P2IQkgKCHgEAiZeCFyBegtAgoJbXChJ7CkKdFC/LotQaBKv1eWmslh0vFz4MoV4kfhGiF3BPWkwCQY00+8b6gEM8r9FrCMIVLiAFV3BPswT5oKjlG/i/pvQfeTRSrJOtj4RXcY2sIYOHPUoT4ltKaRPQstP7d/EZOgMgByAsQrRWNEuQptsN8Vug/9AsQQ2b66TZIwgvokYgimIBXQjfQOeJOs0F3M+BmaUKAIWtRQFRhXheqriuoENMoOM7xN8dAEmJGAuYO0AQoy5g+b+EcBPXFUCQALj4TXEXa44ghecZF/AiPgSBC5aFW4IH4A5aPwF34aUwAJ1dm6NCHZjlFWP4q8AKbimlV1FzCLxlDxGH+CpGixSIDvmcoShW8BuIemLSU5yRQFrBlx2AhLCIh2qs5Vejj+B9xQLihCLmDnlmFPBALIob3FjLv+4QvggIVVjAxsQvygjBRwn+u21w1hkaBXKgI7TiAe4GB4CvAgIHcIivRt9wfPdmTLysZ3dHgWyksqNRIXKF1138VwHhGL/bLv6NQSEwJFYntPaSLr/1A3Ui88NBLAMQ/mIQjt/fdvELcIkXRfximH3YDWog3zeaEyjG0HhA+Huvb/v3ruxZGnOHF6PVczDPkEZcIAWBIB+zYoUKIPyz1yml9ItZwgriBSu75D3f09LikZTZAeO2i//GvmtVQuXR7HL6XB1+4sJINJcvJzorM/vDBdb9vcY+b6XB6YolsjoglJzVm25EbDzIeWO/u7L61/7eun9WwtCgeM93CoD2BVrmlpSExibCWz7UbWAYlBA4iKaAsBZKXCA12PJW6SCNtQHxPPRtLOSVgZAGQYJoingKAFEBEOhZKZi3b0rkJmP7zgIcFAqPQOiOFZBnCTXQ8imwYNFAMuOuzPs3YBEd9BP/gj7Bg9CdZz/VCZLR+g0kMLU0Fp/yRqbDb6ysoHNsAMSQ+XsAKLhcJbO3xcj5bcGECIewDrrCEIga2KejrdLyRIQnnoSFRFNiK2h95Ape7KCOBDUY5PBl6WxAQJlbLd0VSYquAsZdcQMvVqCzLpCVtDNfqLRmY/yhzqbF7+B6cyB4o0FoFJAp5Q6umzIpQZ3l2YURDmNTIEjhPRoy18ENSx1MO5uxaiNb9ezS2Gb4fw+MBmnWBaSopKzSakPlFYujTYjfAuZPM4ujaONidzY7EvDpK5bHEYw2GBVOT4c1S0jOqk27YIMEEnza7M9EgtYODP65BUAoYric3SLTjQCoXxkJRiFoAUcRa3ZXbpJqJ6fFl7iAhJDB/Udsk9NyD/RoF/AgZLAxQYbPsxslSRF8agI0mxMkZWdWFmv03VioPLNVlhzRw+JnkqKk7M7i0WMB7121WTo00Xl0VpiCYfTV2+XTSKDzrLR4UjYkXHlgghRA7+LEiHWs5YojM+nKQxKPOjPkHWs5CyA9QvgjT415fUNEBP2fj81d8eD0p54cpZQ+zw5/AnhPr/8AQWw7XUtEmgQAAAAASUVORK5CYII=",
}
end)()

-- ── Syllinse loader integration (start / buildUI) ─────────────────────────────────────────────────────
-- Shared state comes from library.lua (module #1) as getgenv().__nxLoader.
local M = { Defaults = function() return deepCopy(DEFAULT_CONFIG) end }

local function createESP(nx, config)
    return factory(nx.core, { Icons = ICONS, Glow = GLOW, Config = config })
end

-- font, size, outline and palette are cached by ESP: changing them replaces only the ESP object
local function rebuildESP(nx)
    if nx.stopped then return end
    local running = nx.esp:IsRunning()
    local replacement = createESP(nx, nx.copy(nx.esp:Config()))
    nx.esp:Stop()
    nx.esp = replacement
    if running then replacement:Start() end
end

function M.start()
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        nx.esp = createESP(nx, nx.seeds.esp)
        nx.esp:Start()
    end)
end

function M.buildUI(ctx)
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        local H = nx.ui(ctx, "esp", function() return nx.esp:Config() end)
        local function rebuild() H.defer(function() rebuildESP(nx) end, 0.15) end

        local s = H.card("Visuals", "ESP")
        H.main(s, "Enabled")

        H.head(s, "Targets")
        H.toggle(s, "Players", "Players.On")
        H.slider(s, "Player Distance", "Players.Dist", 50, 5000, 0, nil, " st")
        H.toggle(s, "NPCs", "Bots.On")
        H.slider(s, "NPC Distance", "Bots.Dist", 50, 5000, 0, nil, " st")
        H.toggle(s, "Zombies", "Zombies.On")
        H.slider(s, "Zombie Distance", "Zombies.Dist", 50, 5000, 0, nil, " st")

        H.head(s, "Filters")
        H.toggle(s, "Visibility Check", "VisCheck", "Colors targets by line of sight.", rebuild)
        H.toggle(s, "Show Allies", "ShowAllies")
        H.toggle(s, "Show Captives", "Captives")
        H.advanced(s, "esp", function()
            H.slider(s, "Max Zombies", "Zombies.Max", 5, 100, 0, "Only the nearest ones are drawn.")
        end)

        -- one card per target class: its own box, labels and colors (zombies carry no weapons or gear)
        local BOX_STYLES = { "Corners", "Full", "Off" }
        local function classCard(title, key, armed)
            local c = H.card("Visuals", title)
            H.choice(c, "Box Style", key .. ".Box", BOX_STYLES)
            H.head(c, "Labels")
            H.toggle(c, "Name", key .. ".Name")
            H.toggle(c, "Distance", key .. ".Distance")
            H.toggle(c, "Health Bar", key .. ".Health")
            H.toggle(c, "State Icons", key .. ".States")
            if armed then
                H.toggle(c, "Weapon", key .. ".Weapons")
                H.toggle(c, "Ammo", key .. ".Ammo")
                H.toggle(c, "Equipment", key .. ".Gear")
            end
            H.head(c, "Colors")
            H.color(c, "Visible Color", key .. ".Visible")
            H.color(c, "Hidden Color", key .. ".Hidden")
        end
        classCard("Player ESP", "Players", true)
        classCard("NPC ESP", "Bots", true)
        classCard("Zombie ESP", "Zombies", false)

        s = H.card("Visuals", "Skeleton ESP")
        H.toggle(s, "Enabled", "Skeleton.On")

        H.head(s, "Targets")
        H.toggle(s, "Players", "Skeleton.Player")
        H.toggle(s, "NPCs", "Skeleton.Npc")
        H.toggle(s, "Zombies", "Skeleton.Zombie")
        H.advanced(s, "skeleton", function()
            H.slider(s, "Min Box Height", "Skeleton.MinPx", 0, 60, 0, "Smaller targets get no skeleton.", " px")
        end)

        s = H.card("Visuals", "Offscreen Arrows")
        H.main(s, "Arrows")

        H.head(s, "Show For")
        H.toggle(s, "Players", "ArrowFor.Player")
        H.toggle(s, "NPCs", "ArrowFor.Npc")
        H.toggle(s, "Zombies", "ArrowFor.Zombie")
        H.toggle(s, "Visible Only", "ArrowVisibleOnly", "Only enemies with a clear line of sight. Needs Visibility Check.")

        H.head(s, "Appearance")
        H.slider(s, "Arrow Size", "ArrowSize", 6, 30, 0, nil, " px")
        H.toggle(s, "Glow", "ArrowGlow", "Soft halo behind the arrow. Turn it off to save FPS with many arrows.")
        H.toggle(s, "Outline", "ArrowOutline")
        H.toggle(s, "Distance Labels", "ArrowDistance")
        H.override(s, "Max Arrows", "MaxArrows", 12, { switch = "Limit Arrows", off = math.huge, lo = 1, hi = 40 }, "Fewer arrows draw faster.")
        H.advanced(s, "arrows", function()
            H.slider(s, "Screen Radius", "ArrowRadius", 0.2, 1, 2)
            H.slider(s, "Glow Size", "ArrowGlowPx", 20, 120, 0, nil, " px", rebuild)
            H.slider(s, "Player Distance", "ArrowRange.Player", 50, 5000, 0, "Capped by the target distance above.", " st")
            H.slider(s, "NPC Distance", "ArrowRange.Npc", 50, 5000, 0, nil, " st")
            H.slider(s, "Zombie Distance", "ArrowRange.Zombie", 50, 5000, 0, nil, " st")
        end)

        s = H.card("Visuals", "ESP Style")
        H.slider(s, "Thickness", "BoxThickness", 1, 5, 1, nil, " px")
        H.slider(s, "Corner Length", "CornerSize", 0.15, 0.5, 2, "Corners style only.")
        H.toggle(s, "Outline", "BoxOutline", "Dark edge around the box lines.")
        H.toggle(s, "Fill", "BoxFill")
        H.slider(s, "Fill Opacity", "BoxFillAlpha", 0.02, 0.5, 2)

        H.head(s, "Colors")
        H.color(s, "Captive Color", "Colors.Neutral")

        H.head(s, "States")
        H.toggle(s, "Reload Timer", "ReloadTimer", "Ring and countdown around the reload icon of enemies.")

        H.head(s, "Text")
        H.slider(s, "Text Size", "TextSize", 8, 24, 0, nil, nil, rebuild)
        H.toggle(s, "Fade Animations", "Animate")
        H.advanced(s, "style", function()
            H.choice(s, "Font", "Font", { "UI", "System", "Plex", "Monospace" }, nil, rebuild, {
                encode = function(label) return table.find({ "UI", "System", "Plex", "Monospace" }, label) - 1 end,
                decode = function(value) return ({ "UI", "System", "Plex", "Monospace" })[value + 1] end,
            })
            H.slider(s, "Outline Strength", "OutlineMix", 0, 1, 2, nil, nil, rebuild)
            H.color(s, "Panel Color", "Colors.Paper")
            H.color(s, "Equipped Weapon Color", "Colors.Equipped")
            H.color(s, "Carried Equipment Color", "Colors.Carried")
            H.color(s, "Health Trail Color", "Colors.Trail")
            H.color(s, "Health Number Color", "Colors.TextDim")
            H.color(s, "Low HP Color", "Colors.HpLow", rebuild)
            H.color(s, "Mid HP Color", "Colors.HpMid", rebuild)
            H.color(s, "High HP Color", "Colors.HpHigh", rebuild)
        end)
        H.finish()
    end)
end

return setmetatable(M, { __call = function(_, ...) return factory(...) end })
