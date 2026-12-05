local POSE = {
    [0] = { 3.30, 2.70 }, [1] = { 2.05, 2.70 }, [3] = { 4.10, 0.60 }, [5] = { 3.30, 2.70 }, [6] = { 3.30, 2.70 },
    [7] = { 3.30, 2.70 }, [9] = { 3.30, 2.70 },
}
local LYING = { [2] = true, [4] = true, [8] = true }
local STYLES = { ORBIT = true, ORBITFLOW = true, ORBIT2 = true, HELIX2 = true }

local function visualDefaults()
    return {
        Enabled = true,
        Style = "ORBIT2",
        Size = 1,
        Speed = 1,
        Pulse = true,
        Occlude = true,
    }
end

local function visual(core, kaStats, opts)
    opts = opts or {}
    local cfg = visualDefaults()
    for k, v in opts.Config or {} do cfg[k] = v end
    assert(type(kaStats) == "table", "kavis needs ka stats")

    local rt = opts.Runtime or {}
    local RunService = rt.RunService or game:GetService("RunService")
    local Vector3 = rt.Vector3 or Vector3
    local Color3 = rt.Color3 or Color3
    local clock = rt.Clock or os.clock
    local tasks = rt.Task or task
    local warnf = rt.Warn or warn
    local sin, cos, clamp, max, sqrt = math.sin, math.cos, math.clamp, math.max, math.sqrt
    local tan, rad = math.tan, math.rad
    local PI, TAU = math.pi, math.pi * 2
    local scope = core:NewScope("kavis")
    local D = core.Draw.new({})
    local project = core.View.Project
    local WHITE = Color3.new(1, 1, 1)
    local CYAN, MAGENTA = Color3.fromRGB(70, 230, 255), Color3.fromRGB(190, 80, 255)
    local TINT = { player = Color3.fromRGB(255, 70, 70), npc = Color3.fromRGB(184, 96, 255), zombie = Color3.fromRGB(60, 235, 100) }
    local ZQ = 150000

    local quads, qu, hiQ = {}, 0, 0
    local function quad(ax, ay, bx, by, cx, cy, dx, dy, col, a)
        if a <= 0.004 then return end
        qu += 1
        local w = quads[qu]
        if not w then w = D.newQuad(ZQ + qu) quads[qu] = w end
        D.quad(w, ax, ay, bx, by, cx, cy, dx, dy, col, a)
    end
    local lines, lu, hiL = {}, 0, 0
    local function seg(x1, y1, x2, y2, col, th, a)
        if a <= 0.004 then return end
        lu += 1
        local w = lines[lu]
        if not w then w = D.newLine(ZQ + 5000 + lu) lines[lu] = w end
        D.line(w, x1, y1, x2, y2, col, th, a)
    end
    local function finish()
        for i = qu + 1, hiQ do D.hide(quads[i]) end
        hiQ, qu = qu, 0
        for i = lu + 1, hiL do D.hide(lines[i]) end
        hiL, lu = lu, 0
    end

    local focal, camLook = 1, Vector3.zAxis
    local dcX, dcY, dcZ, dr = 0, 0, 0, 1
    local function depthK(p)
        local d = ((p.X - dcX) * camLook.X + (p.Y - dcY) * camLook.Y + (p.Z - dcZ) * camLook.Z) / dr
        return clamp(0.5 - 0.5 * d, 0, 1)
    end

    local function eo(x) x = clamp(x, 0, 1) return 1 - (1 - x) ^ 3 end
    local function irid(u, t)
        local h = 0.5 + 0.5 * (0.5 + 0.5 * sin((u + t * 0.22) * TAU))
        return Color3.fromHSV(h % 1, 0.55, 1)
    end
    local function grad2(u)
        u %= 1
        return CYAN:Lerp(MAGENTA, 0.5 - 0.5 * cos(u * TAU))
    end

    local RX, RY, RZ, NX, NY, WD, AL, CO = {}, {}, {}, {}, {}, {}, {}, {}
    local PT = {}
    local function strip(n, wMul, aMul, upto)
        for i = 1, n do
            local i0, i1 = i > 1 and i - 1 or 1, i < n and i + 1 or n
            local dx, dy = RX[i1] - RX[i0], RY[i1] - RY[i0]
            local m = sqrt(dx * dx + dy * dy)
            if m < 1e-6 then m = 1 end
            NX[i], NY[i] = -dy / m, dx / m
        end
        local last = upto and math.ceil((n - 1) * upto) or n - 1
        for i = 1, last do
            local j = i + 1
            local w0, w1 = WD[i] * wMul, WD[j] * wMul
            quad(RX[i] + NX[i] * w0, RY[i] + NY[i] * w0, RX[i] - NX[i] * w0, RY[i] - NY[i] * w0,
                RX[j] - NX[j] * w1, RY[j] - NY[j] * w1, RX[j] + NX[j] * w1, RY[j] + NY[j] * w1, CO[i], AL[i] * aMul)
        end
    end
    local function projectPts(n)
        for i = 1, n do
            local x, y, z = project(PT[i])
            if z < 0.1 then return false end
            RX[i], RY[i], RZ[i] = x, y, z
        end
        return true
    end

    local function sparkle(p, rStud, rot, col, a)
        local x, y, z = project(p)
        if z < 0.1 then return end
        local R = rStud * focal / z
        local w = R * 0.11
        for k = 0, 1 do
            local an = rot + k * PI * 0.5
            local dx, dy = cos(an), sin(an)
            quad(x + dx * R, y + dy * R, x - dy * w, y + dx * w, x - dx * R, y - dy * R, x + dy * w, y - dx * w, col, a)
        end
    end
    local function star(p, rStud, rot, col, a)
        sparkle(p, rStud, rot, col, a)
        sparkle(p, rStud * 0.5, rot, col:Lerp(WHITE, 0.75), a)
    end
    local function spiritAt(bx, by, bz, s, tau, pulse, R0, HT)
        local th = s * 1.5708 + 2.3 * tau + 0.65 * sin(1.3 * tau + s * 1.7)
        local r = R0 * (1 + 0.22 * sin(1.9 * tau + s * 2.3)) * (1 + 0.55 * pulse)
        local y = HT * (0.5 + 0.3 * sin(1.05 * tau + s * 1.3) + 0.07 * sin(3.1 * tau + s))
        return Vector3.new(bx + cos(th) * r, by + y, bz + sin(th) * r)
    end

    local function orbit2(bx, by, bz, t, a, pulse, tint, R0, HT)
        local N = 16
        for s = 0, 3 do
            local cc = irid(s / 4 + 0.1, t):Lerp(tint, 0.3)
            for i = 1, N do PT[i] = spiritAt(bx, by, bz, s, t - (i - 1) * 0.04, pulse, R0, HT) end
            if projectPts(N) then
                for i = 1, N do
                    local f = (i - 1) / (N - 1)
                    local k = depthK(PT[i])
                    WD[i] = 0.035 * (1 - f) * (0.65 + 0.55 * k) * focal / RZ[i]
                    AL[i] = a * (1 - f) ^ 1.2 * (0.28 + 0.72 * k)
                    CO[i] = cc:Lerp(WHITE, max(0, 0.45 - f))
                end
                strip(N, 1, 0.95)
            end
            local h = PT[1]
            star(h, 0.3 * (1 + 0.5 * pulse), t * 2.5 + s * 0.8, cc, a * (0.28 + 0.72 * depthK(h)))
        end
    end

    local function soulTwist(off, t, u, wi)
        return off + t * 1.15 + u * 0.55 + 0.55 * sin(u * 2.4 + t * 0.9 + wi) + (1 - u) * 0.55 * sin(t * 0.9 + wi)
    end
    local function helix2(bx, by, bz, t, a, pulse, tint, R0, HT)
        local steps = 18
        local n = steps + 1
        local top, bot = HT + 0.45, -0.4
        for wi = 1, 5 do
            local off = wi * 1.2566
            for s = 0, steps do
                local u = s / steps
                local tw = soulTwist(off, t, u, wi)
                local flare = 1.08 + 0.12 * (1 - u) + 0.15 * pulse
                local r = R0 * 0.85 * flare * (0.85 + 0.12 * sin(u * PI))
                PT[s + 1] = Vector3.new(bx + cos(tw) * r, by + bot + (top - bot) * u, bz + sin(tw) * r)
            end
            if projectPts(n) then
                local pl = 0.55 + 0.45 * sin(t * 1.4 + wi)
                for i = 1, n do
                    local f = (i - 1) / (n - 1)
                    local k = depthK(PT[i])
                    local body = sin(f * PI)
                    AL[i] = a * (0.3 + 0.7 * pl) * (0.2 + 0.8 * k) * (0.45 + 0.55 * body)
                    CO[i] = grad2(f + t * 0.22 + wi * 0.12):Lerp(tint, 0.18):Lerp(WHITE, 0.25 * k)
                end
                for i = 1, n - 1 do
                    seg(RX[i], RY[i], RX[i + 1], RY[i + 1], CO[i], 1, AL[i])
                end
            end
        end
    end

    local function lineTrail(n, a, cc)
        if not projectPts(n) then return end
        for i = 1, n - 1 do
            local f = (i - 1) / (n - 1)
            local k = depthK(PT[i])
            local th = i <= 2 and 2 or 1
            local col = i <= 2 and cc:Lerp(WHITE, 0.55) or cc:Lerp(WHITE, 0.2 * (1 - f))
            seg(RX[i], RY[i], RX[i + 1], RY[i + 1], col, th, a * (1 - f) ^ 0.9 * (0.3 + 0.7 * k))
        end
    end

    local function orbit(bx, by, bz, t, a, pulse, tint, R0, HT)
        local cyc = (t % 1.5) / 1.5
        local yy = HT * (0.5 + 0.5 * cos(cyc * TAU))
        local spin = t * 5.33 + pulse * 2
        local N = 16
        for arm = 0, 3 do
            local cc = irid(arm / 4, t):Lerp(tint, 0.3)
            for i = 1, N do
                local ang = spin - (i - 1) * 0.075 + arm * 1.5708
                PT[i] = Vector3.new(bx + cos(ang) * R0, by + yy + 0.05, bz + sin(ang) * R0)
            end
            lineTrail(N, a, cc)
        end
    end

    local function orbitFlow(bx, by, bz, t, a, pulse, tint, R0, HT)
        local N = 16
        for s = 0, 3 do
            local cc = irid(s / 4 + 0.1, t):Lerp(tint, 0.3)
            for i = 1, N do PT[i] = spiritAt(bx, by, bz, s, t - (i - 1) * 0.04, pulse, R0, HT) end
            lineTrail(N, a, cc)
        end
    end

    local RENDER = { ORBIT = orbit, ORBITFLOW = orbitFlow, ORBIT2 = orbit2, HELIX2 = helix2 }

    local cur, ap, lostAt = nil, 0, nil
    local shownX, shownY, shownZ = nil, nil, nil
    local slideX, slideY, slideZ, slideAt = nil, nil, nil, 0
    local frozenX, frozenY, frozenZ, frozenH = 0, 0, 0, 5
    local hitCount, pulseAt = nil, -9
    local occ, occTarget, occAt = 1, 1, -9
    local lastT = clock()
    local visOn = core.Visibility.Init()
    local HOLD, FADE_IN, FADE_OUT, SLIDE = 0.25, 0.25, 0.2, 0.22

    local function baseOf(actor)
        local cf = actor.CFrame
        if not cf then return nil end
        local p = cf.Position
        if LYING[actor.HeightState] then return p.X, p.Y - 1.9, p.Z, 1.6 end
        local ext = POSE[actor.HeightState] or POSE[0]
        return p.X, p.Y - ext[2], p.Z, ext[1] + ext[2] - 0.8
    end

    local function frame()
        local now = clock()
        local dt = math.min(now - lastT, 0.1)
        lastT = now

        local focus = cfg.Enabled and STYLES[cfg.Style] and kaStats.focus or nil
        if focus and not core.Actors:IsAlive(focus) then focus = nil end
        if focus then
            lostAt = nil
            if focus ~= cur then
                if cur and shownX and ap > 0.05 then
                    slideX, slideY, slideZ, slideAt = shownX, shownY, shownZ, now
                else
                    ap = 0
                end
                cur = focus
            end
        elseif cur and not lostAt then
            lostAt = now
        end
        local want = cur ~= nil and (lostAt == nil or now - lostAt < HOLD)
        if want then ap = math.min(1, ap + dt / FADE_IN) else ap = max(0, ap - dt / FADE_OUT) end
        if ap <= 0 and not want then cur, lostAt, shownX, slideX = nil, nil, nil, nil end
        if not cur or ap <= 0.01 or not cfg.Enabled then finish() return end

        local vp, fov = core.View.Update()
        if not vp then finish() return end
        local camPos
        camPos, camLook = core.View.Basis()
        focal = vp.Y * 0.5 / tan(rad(fov * 0.5))

        local bx, by, bz, h
        if core.Actors:IsAlive(cur) then bx, by, bz, h = baseOf(cur) end
        if bx then frozenX, frozenY, frozenZ, frozenH = bx, by, bz, h else bx, by, bz, h = frozenX, frozenY, frozenZ, frozenH end
        if slideX then
            local k = eo((now - slideAt) / SLIDE)
            bx, by, bz = slideX + (bx - slideX) * k, slideY + (by - slideY) * k, slideZ + (bz - slideZ) * k
            if k >= 1 then slideX = nil end
        end
        shownX, shownY, shownZ = bx, by, bz

        local sent = (kaStats.direct or 0) + (kaStats.steered or 0)
        if hitCount and sent ~= hitCount then pulseAt = now end
        hitCount = sent
        local pulse = cfg.Pulse and clamp(1 - (now - pulseAt) / 0.5, 0, 1) ^ 2 or 0

        local size = cfg.Size
        local R0, HT = 1.55 * size, h
        dcX, dcY, dcZ, dr = bx, by + HT * 0.5, bz, R0 * 1.3

        if cfg.Occlude and visOn then
            if now - occAt >= 0.1 then
                occAt = now
                local me = core.Actors:GetLocal()
                core.Visibility.Refresh(me and me.Character or nil)
                occTarget = core.Visibility.Reach(camPos, Vector3.new(bx, by + HT * 0.6, bz)) and 1 or 0.45
            end
        else
            occTarget = 1
        end
        occ += (occTarget - occ) * clamp(dt * 12, 0, 1)

        local tint = TINT[core.Actors:Kind(cur)] or TINT.npc
        RENDER[cfg.Style](bx, by, bz, now * cfg.Speed, eo(ap) * occ, pulse, tint, R0, HT)
        finish()
    end

    scope:Defer(function()
        D.removeAll()
        table.clear(quads) table.clear(lines)
        qu, hiQ, lu, hiL = 0, 0, 0, 0
    end)
    local failed = false
    scope:Connect(RunService.RenderStepped, function()
        if failed then return end
        local ok, err = xpcall(frame, debug.traceback)
        if not ok then
            failed = true
            warnf("[nextgen kavis] frame error, visuals stopped:\n" .. tostring(err))
            tasks.defer(function() scope:Destroy() end)
        end
    end)

    return cfg
end

local function killAuraDefaults()
    return {
        Enabled = true,
        Mode = "ASSIST",
        ForceSprint = true,
        MeleeMods = false,
        SwingSpeed = 1,
        HitMode = "DIRECT",
        PredictSeconds = 0.1,
        Wallbang = true,
        Focus = true,
        FocusExtra = 2,
        Force = true,
        Tolerance = 4,
        NeedLine = true,
        ForcePart = false,
        Steer = true,
        Parts = { "Head", "UpperTorso", "LowerTorso" },
        Tick = 0.05,
        Players = true,
        Npcs = true,
        Zombies = true,
        IgnoreDowned = false,
        Order = "PLAYERS",
        AssistFov = 360,
    }
end

-- AUTO attacks the first class of this list that has a target in reach, nearest first inside the class
local ORDERS = {
    NEAREST = { player = 1, npc = 1, zombie = 1 },
    PLAYERS = { player = 1, npc = 2, zombie = 3 },
    NPCS = { npc = 1, player = 2, zombie = 3 },
    ZOMBIES = { zombie = 1, player = 2, npc = 3 },
}

local function killAura(core, opts)
    opts = opts or {}
    local cfg = killAuraDefaults()
    for k, v in opts.Config or {} do cfg[k] = v end
    assert(cfg.Mode == "ASSIST" or cfg.Mode == "AUTO", "invalid Mode")
    assert(cfg.HitMode == "DIRECT" or cfg.HitMode == "Predicate", "invalid HitMode")
    assert(ORDERS[cfg.Order], "invalid Order")
    assert(type(cfg.SwingSpeed) == "number" and cfg.SwingSpeed > 0, "SwingSpeed must be > 0")
    assert(type(cfg.Tolerance) == "number" and cfg.Tolerance >= 0, "Tolerance must be >= 0")
    assert(type(cfg.PredictSeconds) == "number" and cfg.PredictSeconds >= 0, "PredictSeconds must be >= 0")

    local runtime = opts.Runtime or {}
    local RunService = runtime.RunService or game:GetService("RunService")
    local ws = runtime.Workspace or game:GetService("Workspace")
    local scope = core:NewScope("ka")
    local input = core.Modules:Need("InputService")
    local replicatorClass = core.Modules:Need("MeleeInventoryReplicator")
    local meleeClass = core.Modules:Need("MeleeInventory")
    local vector3toTable = core.Modules:Need("vector3toTable")
    local inventoryAction = core.Modules:Need("Enum").ActionType.Inventory
    local network = core.Net:Get()

    local stats = {
        steps = 0, swings = 0, forced = 0, steered = 0, passthrough = 0,
        casts = 0, blocked = 0, throughWall = false, focus = nil, focusPart = nil, driving = false, direct = 0, directMiss = 0, lastDist = nil,
        target = nil, part = nil, reason = "idle",
    }
    local driving, drivenHandler = false, nil
    local tickLeft = 0
    local originalImpact, originalUse
    local clock = runtime.Clock or os.clock
    local tasks = runtime.Task or task
    local Vector3 = runtime.Vector3 or Vector3
    local paramsFactory = runtime.RaycastParams or RaycastParams
    local mods = setmetatable({}, { __mode = "k" })
    local samples = setmetatable({}, { __mode = "k" })
    local running = {}
    local fields = { "_distance", "_timer", "_delay" }
    stats.predicted, stats.walls, stats.predictionUnavailable = 0, 0, 0
    local includeType = runtime.IncludeType or Enum.RaycastFilterType.Include
    local wallCache = setmetatable({}, { __mode = "k" })
    local focusLeft = 0

    local function restoreMods(handler, state)
        for _, field in fields do
            if state.written[field] ~= nil and handler[field] == state.written[field] then
                handler[field] = state.base[field]
            end
        end
        mods[handler] = nil
    end

    local function syncMods(handler)
        for holder, state in mods do
            if holder ~= handler or not cfg.MeleeMods then restoreMods(holder, state) end
        end
        if not handler or not cfg.MeleeMods then return end
        local state = mods[handler]
        if not state then
            state = { base = {}, written = {} }
            for _, field in fields do state.base[field] = handler[field] end
            mods[handler] = state
        end
        for _, field in fields do
            if state.written[field] ~= nil and handler[field] ~= state.written[field] then
                state.base[field] = handler[field]
            end
        end
        local speed = math.max(0.01, cfg.SwingSpeed)
        local values = {
            _distance = state.base._distance + math.max(0, cfg.Tolerance),
            _timer = state.base._timer / speed,
            _delay = state.base._delay / speed,
        }
        for _, field in fields do
            handler[field] = values[field]
            state.written[field] = values[field]
        end
        stats.clientReach, stats.clientTimer, stats.clientDelay = handler._distance, handler._timer, handler._delay
    end

    local function effectiveReach(handler)
        local state = mods[handler]
        return (state and state.base._distance or handler._distance) + (cfg.MeleeMods and cfg.Tolerance or 0)
    end

    local function sample()
        local now = clock()
        for _, actor in core.Actors:GetAll() do
            local root = actor.UseClient and actor.Parts and actor.Parts.UpperTorso
            if root then
                local pos, record = root.Position, samples[actor]
                if record then
                    local dt = now - record.time
                    record.velocity = (dt >= 0.001 and dt <= 0.25) and (pos - record.pos) / dt or nil
                    record.pos, record.time = pos, now
                else
                    samples[actor] = { pos = pos, time = now }
                end
            elseif samples[actor] then
                samples[actor] = nil
            end
        end
    end

    local function prediction(actor)
        if cfg.HitMode ~= "Predicate" then return Vector3.zero end
        local state = samples[actor]
        if not state or not state.velocity or clock() - state.time > 0.25 then
            stats.predictionUnavailable += 1
            return nil
        end
        return state.velocity * math.max(0, cfg.PredictSeconds)
    end

    local KIND_FLAG = { player = "Players", zombie = "Zombies" }
    local function allowedKind(actor)
        local kind = core.Actors:Kind(actor)
        if cfg[KIND_FLAG[kind] or "Npcs"] then return kind end
        return nil
    end

    local function origin(actor)
        return actor.CFrame:PointToWorldSpace(Vector3.new(0, 2.5, 0))
    end

    local function victimInstances(victim)
        local character = victim.Character
        if character then return character, { character } end
        local list = {}
        for _, part in victim.Parts or {} do list[#list + 1] = part end
        return nil, list
    end

    local function wallParams(replicator, victim)
        local character, instances = victimInstances(victim)
        local record = wallCache[victim]
        if not record or record.character ~= character or record.count ~= #instances then
            local source = replicator._params
            local params = paramsFactory.new()
            params.FilterType = includeType
            params.FilterDescendantsInstances = instances
            params.CollisionGroup = source.CollisionGroup
            params.IgnoreWater = source.IgnoreWater
            params.RespectCanCollide = source.RespectCanCollide
            record = { params = params, character = character, count = #instances }
            wallCache[victim] = record
        end
        return record.params
    end

    local function cast(replicator, from, dir, victim)
        local params = cfg.Wallbang and victim and wallParams(replicator, victim) or replicator._params
        stats.casts += 1
        return ws:Raycast(from, dir, params) or ws:Spherecast(from, 1, dir, params)
    end

    local function hitsActor(replicator, hit, victim)
        if not hit then return false end
        local uid, hitActor = replicator.Replicator:GetFromBodyPart(hit.Instance)
        return uid ~= nil and (hitActor == victim or uid == victim.UID)
    end

    local function localReplicator(me)
        local bag = me._inventory
        local uid = me._equipped
        return bag and uid and bag[uid] or nil
    end

    local function pick(replicator, me, length, probe, byAngle, visualOnly)
        local from = origin(me)
        local look = ws.CurrentCamera.CFrame.LookVector
        local candidates = {}
        local priority = ORDERS[cfg.Order]
        local cone = math.cos(math.rad(cfg.AssistFov * 0.5)) - 1e-6
        for _, actor in core.Actors:GetAll() do
            local kind = actor ~= me and actor.UseClient and allowedKind(actor)
            if kind and core.Actors:IsTarget(actor) and core.Actors:IsShootable(actor) and not (cfg.IgnoreDowned and actor.Downed) then
                local root = actor.Parts and actor.Parts.UpperTorso
                local shift = visualOnly and Vector3.zero or prediction(actor)
                if root and shift then
                    local delta = root.Position + shift - from
                    local dist = delta.Magnitude
                    if dist > 0.001 and dist <= length then
                        local facing = delta.Unit:Dot(look)
                        if not byAngle or facing >= cone then
                            candidates[#candidates + 1] = { actor = actor, shift = shift,
                                rank = byAngle and 0 or priority[kind],
                                score = byAngle and -facing or dist }
                        end
                    end
                end
            end
        end
        table.sort(candidates, function(a, b)
            if a.rank ~= b.rank then return a.rank < b.rank end
            return a.score < b.score
        end)
        for _, candidate in candidates do
            local victim = candidate.actor
            local names = cfg.ForcePart and { cfg.ForcePart } or cfg.Parts
            for _, name in names do
                local part = victim.Parts[name]
                if part then
                    local point = part.Position + candidate.shift
                    local delta = point - from
                    if delta.Magnitude > 0.001 and delta.Magnitude <= length then
                        local hit
                        if cfg.NeedLine and not visualOnly then
                            local actual = part.Position - from
                            if actual.Magnitude > 0.001 then hit = cast(replicator, from, actual.Unit * length, victim) end
                        end
                        if visualOnly or not cfg.NeedLine or hitsActor(replicator, hit, victim) then
                            if cfg.Wallbang and hit then
                                local plain = ws:Raycast(from, part.Position - from, replicator._params)
                                local walled = plain ~= nil and not hitsActor(replicator, plain, victim)
                                stats.throughWall = walled
                                if walled and not probe then stats.walls += 1 end
                            else
                                stats.throughWall = false
                            end
                            local pos = point
                            if hit and cfg.HitMode ~= "Predicate" and not cfg.ForcePart then pos = hit.Position end
                            local sent = cfg.ForcePart or (cfg.HitMode == "Predicate" and name) or (hit and hit.Instance.Name or name)
                            return victim, "ok", sent, delta.Unit * length, pos
                        end
                    end
                end
            end
        end
        if not probe then stats.blocked += #candidates > 0 and 1 or 0 end
        return nil, #candidates > 0 and "no_line" or "no_target"
    end

    local function blockedState(me)
        return input.RadialOpen or input.PauseOpen or input.InventoryOpen or not core.Actors:IsAlive(me) or me.Locked or (me.Sprinting and not cfg.ForceSprint)
    end

    local function release()
        if driving and drivenHandler then drivenHandler:_use(false) end
        driving, drivenHandler = false, nil
        stats.driving = false
    end

    local function sendDirect(self)
        local me = self._actor
        local replicator = localReplicator(me)
        if not replicator then return false end
        local victim, reason, name, _, pos = pick(replicator, me, effectiveReach(self), false, cfg.Mode ~= "AUTO")
        stats.reason = reason
        if not victim then return false end
        stats.direct += 1
        if cfg.HitMode == "Predicate" then stats.predicted += 1 end
        stats.target, stats.part, stats.lastDist = victim.UID, name, (pos - origin(me)).Magnitude
        network:FireServer("InventoryAction", "Impact", vector3toTable(pos), victim.UID, name)
        return true
    end

    local function forcedLoop(self)
        local actor = self._actor
        while scope:IsAlive() and cfg.Enabled and self._swinging and not blockedState(actor) and core.Inventory:GetMelee() == self do
            syncMods(self)
            local n = math.random(1, 3)
            actor:Action(inventoryAction, "Slash", n)
            network:FireServer("InventoryAction", "Slash", n)
            local activeReplica = localReplicator(actor)
            tasks.delay(self._delay, function()
                if not scope:IsAlive() or not cfg.Enabled or not core.Actors:IsAlive(actor)
                    or core.Inventory:GetMelee() ~= self or localReplicator(actor) ~= activeReplica then return end
                if cfg.Force and sendDirect(self) then return end
                if cfg.Force then stats.directMiss += 1 end
                local pos, uid, part = actor:Action(inventoryAction, "Impact", ws.CurrentCamera.CFrame.LookVector * self._distance)
                if pos then
                    network:FireServer("InventoryAction", "Impact", vector3toTable(pos), uid, part)
                end
            end)
            tasks.wait(self._timer)
        end
        self._swinging = false
    end

    originalUse = scope:Patch(meleeClass, "_use", function(self, on)
        if not (cfg.Enabled and (cfg.ForceSprint or cfg.Force) and self._actor == core.Actors:GetLocal()) then
            return originalUse(self, on)
        end
        self._swinging = on
        syncMods(self)
        if on and not (self._looping or self._actor.Locked or (self._actor.Sprinting and not cfg.ForceSprint)) then
            if self._actor.Sprinting then stats.forced += 1 end
            self._looping = true
            running[self] = true
            local ok, err = pcall(forcedLoop, self)
            running[self] = nil
            self._looping = false
            if not ok then error(err, 0) end
        end
        return nil
    end)

    originalImpact = scope:Patch(replicatorClass, "Impact", function(self, dir)
        local me = core.Actors:GetLocal()
        local handler = core.Inventory:GetMelee()
        if cfg.Enabled and cfg.Steer and self._actor == me and handler then
            local length = dir.Magnitude
            if length > 1e-3 then
                local victim, reason, name, steered = pick(self, me, effectiveReach(handler), false, cfg.Mode ~= "AUTO")
                stats.reason = reason
                if victim then
                    stats.steered += 1
                    stats.target, stats.part = victim.UID, name
                    if cfg.Wallbang then
                        local saved, forced = self._params, wallParams(self, victim)
                        self._params = forced
                        local ok, pos, uid, part = pcall(originalImpact, self, steered)
                        if self._params == forced then self._params = saved end
                        if not ok then error(pos, 0) end
                        return pos, uid, part
                    end
                    return originalImpact(self, steered)
                end
            end
            stats.passthrough += 1
        end
        return originalImpact(self, dir)
    end)

    local function refreshFocus()
        local me, handler = core.Actors:GetLocal(), core.Inventory:GetMelee()
        local replicator = me and handler and core.Actors:IsAlive(me) and localReplicator(me)
        if not replicator or replicator._params == nil then
            stats.focus, stats.focusPart = nil, nil
            return
        end
        local victim, _, name = pick(replicator, me, effectiveReach(handler) + math.max(0, cfg.FocusExtra), true, cfg.Mode ~= "AUTO", true)
        stats.focus, stats.focusPart = victim, victim and name or nil
    end

    local function step(dt)
        syncMods(core.Inventory:GetMelee())
        if cfg.Enabled and cfg.HitMode == "Predicate" then sample() end
        if cfg.Enabled and cfg.Focus then
            focusLeft -= dt or 1 / 60
            if focusLeft <= 0 then
                focusLeft = cfg.Tick
                refreshFocus()
            end
        else
            stats.focus, stats.focusPart = nil, nil
        end
        if not cfg.Enabled or cfg.Mode ~= "AUTO" then
            if driving then release() end
            return
        end
        tickLeft -= dt or 1 / 60
        if tickLeft > 0 then return end
        tickLeft = cfg.Tick
        stats.steps += 1
        local me = core.Actors:GetLocal()
        local handler = core.Inventory:GetMelee()
        if not me or not handler or not core.Actors:IsAlive(me) or blockedState(me) then
            if driving then release() end
            stats.reason = not handler and "not_melee" or "blocked"
            stats.focus, stats.focusPart = nil, nil
            return
        end
        local replicator = localReplicator(me)
        if not replicator or replicator._params == nil then
            stats.reason = "no_replicator"
            return
        end
        local victim, reason, name = pick(replicator, me, effectiveReach(handler), false, false)
        stats.reason = reason
        if victim then
            stats.target, stats.part = victim.UID, name
            if driving and drivenHandler ~= handler then release() end
            if not handler._swinging and not handler._looping then
                driving, drivenHandler = true, handler
                stats.driving = true
                stats.swings += 1
                tasks.spawn(handler._use, handler, true)
            end
        elseif driving then
            release()
        end
    end

    scope:Connect(RunService.Heartbeat, step)
    scope:Defer(function()
        if driving and drivenHandler then pcall(drivenHandler._use, drivenHandler, false) end
        driving, drivenHandler = false, nil
        stats.focus, stats.focusPart = nil, nil
        for handler in running do handler._swinging = false end
        for handler, state in mods do restoreMods(handler, state) end
    end)

    return cfg, stats
end

-- ── Syllinse loader integration (start / buildUI) ─────────────────────────────────────────────────────
-- Shared state comes from library.lua (module #1) as getgenv().__nxLoader.
local M = { Defaults = killAuraDefaults }
M.Visual = setmetatable({ Defaults = visualDefaults }, { __call = function(_, ...) return visual(...) end })

function M.start()
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        nx.ka, nx.kaStats = killAura(nx.core, { Config = nx.seeds.ka })
        nx.kaVis = visual(nx.core, nx.kaStats, { Config = nx.seeds.kaVis })
    end)
end

function M.buildUI(ctx)
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        local H = nx.ui(ctx, "ka", function() return nx.ka end)

        -- { config value, shown label } rows -> dropdown options and the codec between them
        local function labelled(rows)
            local byLabel, byValue = {}, {}
            for _, row in rows do byLabel[row[2]], byValue[row[1]] = row[1], row[2] end
            return { encode = function(label) return byLabel[label] end, decode = function(value) return byValue[value] end }
        end
        local function labels(rows)
            local list = {}
            for i, row in rows do list[i] = row[2] end
            return list
        end
        local MODES = { { "ASSIST", "Assist" }, { "AUTO", "Auto" } }
        local HIT_MODES = { { "DIRECT", "Direct" }, { "Predicate", "Predicted" } }
        local PARTS = { { false, "Auto" }, { "Head", "Head" }, { "UpperTorso", "Chest" }, { "LowerTorso", "Waist" } }
        local ORDER_LABELS = { { "PLAYERS", "Players First" }, { "NPCS", "NPCs First" }, { "ZOMBIES", "Zombies First" }, { "NEAREST", "Nearest" } }
        local LOOKS = { { "ORBIT", "Orbit" }, { "ORBITFLOW", "Orbit Flow" }, { "ORBIT2", "Orbit 2" }, { "HELIX2", "Helix" } }

        local s = H.card("KillAura", "Kill Aura")
        H.main(s, "Enabled")
        H.choice(s, "Mode", "Mode", labels(MODES), "Assist hits on your own swings. Auto swings by itself.", nil, labelled(MODES))

        H.head(s, "Targets")
        H.toggle(s, "Players", "Players")
        H.toggle(s, "NPCs", "Npcs")
        H.toggle(s, "Zombies", "Zombies")
        H.toggle(s, "Ignore Downed", "IgnoreDowned")

        H.head(s, "Selection")
        H.choice(s, "Priority", "Order", labels(ORDER_LABELS), "Auto mode only.", nil, labelled(ORDER_LABELS))
        H.slider(s, "Assist FOV", "AssistFov", 10, 360, 0, "Assist mode only.", "°")

        -- cards alternate between the two columns: Kill Aura / Hit Registration / Target Visual / Melee Mods
        s = H.card("KillAura", "Hit Registration")
        H.toggle(s, "Melee Aim", "Steer", "Your swing hits the target in reach, wherever you look.")
        H.toggle(s, "Instant Hit", "Force", "Sends the hit right after the swing instead of waiting for contact.")

        H.head(s, "Hit Point")
        H.choice(s, "Hit Part", "ForcePart", labels(PARTS), nil, nil, labelled(PARTS))
        H.choice(s, "Hit Position", "HitMode", labels(HIT_MODES), "Predicted leads a moving target.", nil, labelled(HIT_MODES))
        H.slider(s, "Prediction Lead", "PredictSeconds", 0, 0.5, 2, nil, " s")

        H.head(s, "Checks")
        H.toggle(s, "Through Walls", "Wallbang")
        H.toggle(s, "Wall Check", "NeedLine", "Skips targets behind walls. Needs Through Walls off.")
        H.toggle(s, "Attack While Sprinting", "ForceSprint")
        H.advanced(s, "ka", function()
            H.slider(s, "Scan Interval", "Tick", 0.02, 0.3, 2, "Auto mode only.", " s")
        end)

        local V = nx.ui(ctx, "kavis", function() return nx.kaVis end)
        s = V.card("KillAura", "Target Visual")
        V.toggle(s, "Enabled", "Enabled", nil, function(on) nx.ka.Focus = on end)
        V.choice(s, "Style", "Style", labels(LOOKS), nil, nil, labelled(LOOKS))
        V.slider(s, "Size", "Size", 0.25, 3, 2)
        V.slider(s, "Animation Speed", "Speed", 0.1, 3, 2)
        V.head(s, "Behavior")
        V.toggle(s, "Pulse On Hit", "Pulse")
        V.toggle(s, "Dim Behind Walls", "Occlude")
        H.advanced(s, "focus", function()
            H.slider(s, "Display Range Bonus", "FocusExtra", 0, 10, 1, "Shows targets slightly beyond reach.", " st")
        end)

        -- Melee Mods live in the Gun Mods tab; library.lua builds late cards after every module's own cards
        s = H.card("GunMods", "Melee Mods")
        H.main(s, "MeleeMods")
        H.slider(s, "Swing Speed", "SwingSpeed", 0.5, 5, 2, nil, "x")
        H.slider(s, "Extra Reach", "Tolerance", 0, 15, 1, "Added to the weapon reach.", " st")
        H.finish()
        V.finish()
    end)
end

return setmetatable(M, { __call = function(_, ...) return killAura(...) end })
