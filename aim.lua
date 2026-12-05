local function defaults()
    return {
        Enabled = true,
        Fov = 40,
        Distance = 1200,
        ResolveBudget = 72,
        OriginMultiPoint = true,
        OriginMax = 12,
        Ring = true, Marker = true, Bolt = true,
        MuzzleAlpha = 0.32,
        PeekBudget = 160,
        TracerFade = 0.95,
        LabKey = Enum.KeyCode.L,
        Hit = "SHARDS", TargetFx = "STRICT", TargetAnim = "SLIDE", PortalSize = 5.5, CubeFront = 0.92, CubeBack = 0.5, CoverCoast = 0.12, Muzzle = "PEEK", MuzzleDim = 0.85,
    }
end

local function factory(core, opts)
    opts = opts or {}
    local cfg = defaults()
    for k, v in opts.Config or {} do cfg[k] = v end

    local RunService, UserInputService, Workspace = game:GetService("RunService"), game:GetService("UserInputService"), game:GetService("Workspace")
    local sin, cos, floor, sqrt, tan, rad, clamp, min, max, abs = math.sin, math.cos, math.floor, math.sqrt, math.tan, math.rad, math.clamp, math.min, math.max, math.abs
    local scope = core:NewScope("aim")
    local class = core.Modules:Need("FirearmInventory")
    local combat = core.Combat.New()
    local flight = core.Flight
    local project = core.View.Project

    local PAPER, INK, WHITE = Color3.fromRGB(236, 244, 240), Color3.fromRGB(8, 10, 14), Color3.new(1, 1, 1)
    local D = core.Draw.new({ TextSize = 13, Font = 2, OutlineColor = INK })

    local linePool, quadPool = {}, {}
    local lu, qu, hiL, hiQ = 0, 0, 0, 0
    local triPool, tu, hiT = {}, 0, 0
    local topLines, topTris, tlu, ttu, hiTL, hiTT = {}, {}, 0, 0, 0, 0
    local TOPZ = 1900000000
    local PXK = 700
    local pace = { k = 1, v0 = 0, r0 = 0 }
    local function clock()
        if pace.k == 1 then return os.clock() end
        return pace.v0 + (os.clock() - pace.r0) * pace.k
    end
    local function flat(x1, y1, x2, y2, col, th, a)
        lu += 1
        local w = linePool[lu]
        if not w then w = D.newLine(220000 + lu) linePool[lu] = w end
        D.line(w, x1, y1, x2, y2, col, th, a)
    end
    local function quadS(ax, ay, bx, by, cx, cy, dx, dy, col, a)
        qu += 1
        local w = quadPool[qu]
        if not w then w = D.newQuad(200000 + qu) quadPool[qu] = w end
        D.quad(w, ax, ay, bx, by, cx, cy, dx, dy, col, a)
    end
    local function finishPens()
        for i = lu + 1, hiL do D.hide(linePool[i]) end
        for i = qu + 1, hiQ do D.hide(quadPool[i]) end
        for i = tu + 1, hiT do D.hide(triPool[i]) end
        hiL, hiQ, hiT, lu, qu, tu = lu, qu, tu, 0, 0, 0
        for i = tlu + 1, hiTL do D.hide(topLines[i]) end
        for i = ttu + 1, hiTT do D.hide(topTris[i]) end
        hiTL, hiTT, tlu, ttu = tlu, ttu, 0, 0
    end

    local TRACE_HI, PEEK_COL = Color3.fromRGB(255, 244, 222), Color3.fromRGB(110, 205, 245)
    local HOT = Color3.fromRGB(255, 196, 92)
    local TIER_PLAYER, TIER_NPC = Color3.fromRGB(255, 70, 70), Color3.fromRGB(184, 96, 255)
    local function thin(a, b, col, alpha, width)
        local ax, ay, az = project(a)
        local bx, by, bz = project(b)
        if az <= 0.1 or bz <= 0.1 then return end
        flat(ax, ay, bx, by, INK, width + 1.6, alpha * 0.55)
        flat(ax, ay, bx, by, col, width, alpha)
    end
    local function hn(i, k, sd)
        local x = sin(i * 12.9898 + k * 78.233 + sd * 37.719) * 43758.5453
        return (x - floor(x)) * 2 - 1
    end
    local function irid(u, t, sat, val)
        local h = 0.5 + 0.5 * (0.5 + 0.5 * sin((u + t * 0.22) * 6.2832))
        return Color3.fromHSV(h % 1, sat or 0.55, val or 1)
    end
    local rounds, roundCursor, hits, hitCursor = {}, 0, {}, 0
    local uidRows = {}
    local boltPts, forkPts = {}, {}
    local S = { x = {}, y = {}, nx = {}, ny = {}, k = {}, ok = {} }
    local function boltProject(pts, n)
        local x, y, nx, ny, k, ok = S.x, S.y, S.nx, S.ny, S.k, S.ok
        for i = 1, n + 1 do
            local sx, sy, sz = project(pts[i])
            x[i], y[i], ok[i] = sx, sy, sz > 0.1
            k[i] = sz > 0.1 and PXK / sz or 0
        end
        for i = 1, n + 1 do
            local i0, i1 = max(i - 1, 1), min(i + 1, n + 1)
            local dx, dy = x[i1] - x[i0], y[i1] - y[i0]
            local m = sqrt(dx * dx + dy * dy)
            if m < 1e-4 then nx[i], ny[i] = 0, 1 else nx[i], ny[i] = -dy / m, dx / m end
        end
    end
    local function boltStrip(n, w, alpha, now, hue, sat, mix)
        local x, y, nx, ny, k, ok = S.x, S.y, S.nx, S.ny, S.k, S.ok
        local lx, ly, rx, ry, was
        for i = 1, n + 1 do
            local u = (i - 1) / n
            local half = max(w * (sin(math.pi * u) ^ 1.25) * 0.575 * k[i], 0.12)
            local ax, ay, bx, by = x[i] + nx[i] * half, y[i] + ny[i] * half, x[i] - nx[i] * half, y[i] - ny[i] * half
            if was and ok[i] then
                local col = irid((u + hue) % 1, now, sat)
                if mix > 0 then col = col:Lerp(WHITE, mix) end
                quadS(lx, ly, rx, ry, bx, by, ax, ay, col, alpha)
            end
            lx, ly, rx, ry, was = ax, ay, bx, by, ok[i]
        end
    end
    local function boltTracer(A, B, fade, elapsed, now, opacity)
        local Dv = B - A
        local L = Dv.Magnitude
        if L < 1 then return end
        local live = (1 - fade) ^ 1.3
        local alpha = live * (fade > 0 and (0.78 + 0.22 * sin(now * 55)) or 1) * (opacity or 1)
        if alpha <= 0.01 then return end
        local camPos, camLook, camRight = core.View.Basis()
        local side = Dv:Cross(camLook)
        side = side.Magnitude < 1e-3 and camRight or side.Unit
        local up2 = Dv.Unit:Cross(side)
        local k = clamp((B - camPos).Magnitude / 120, 1, 1.6)
        local n = clamp(floor(L / 8), 8, 32)
        local rate = elapsed * 24
        local blk = floor(rate)
        local frac = rate - blk
        local e = frac * frac * (3 - 2 * frac)
        local amp = 0.14 * k
        for i = 0, n do
            local u = i / n
            local env = sin(math.pi * u) ^ 0.6
            local a1 = hn(i, blk, 1.3)
            local n1 = a1 + (hn(i, blk + 1, 1.3) - a1) * e
            local a2 = hn(i, blk, 4.1)
            local n2 = a2 + (hn(i, blk + 1, 4.1) - a2) * e
            boltPts[i + 1] = A + Dv * u + side * (amp * env * n1) + up2 * (amp * 0.6 * env * n2)
        end
        local guide = opacity ~= nil
        local w = (guide and 0.018 or 0.045) * k * (1 - 0.5 * fade)
        local drift = now * 0.05
        boltProject(boltPts, n)
        if not guide then boltStrip(n, w * 1.8, 0.20 * alpha, now, drift, 0.6, 0.15) end
        boltStrip(n, w, 0.9 * alpha, now, drift, 0.35, 0.5)
        for j = 0, (guide and -1 or 1) do
            local u0 = (elapsed * 1.6 + j * 0.5) % 1
            local i0, i1 = floor(u0 * n) + 1, floor(min(u0 + 0.06, 1) * n) + 1
            if i1 > i0 and i1 <= n + 1 and S.ok[i0] and S.ok[i1] then
                local h0, h1 = max(w * 0.5 * S.k[i0], 0.6), max(w * 0.5 * S.k[i1], 0.6)
                quadS(S.x[i0] + S.nx[i0] * h0, S.y[i0] + S.ny[i0] * h0, S.x[i0] - S.nx[i0] * h0, S.y[i0] - S.ny[i0] * h0,
                    S.x[i1] - S.nx[i1] * h1, S.y[i1] - S.ny[i1] * h1, S.x[i1] + S.nx[i1] * h1, S.y[i1] + S.ny[i1] * h1, WHITE, 0.63 * alpha)
            end
        end
        local forks = guide and 0 or min(3, 1 + floor(L / 200))
        for f = 1, forks do
            if abs(hn(f, blk, 9.1)) > 0.25 then
                local u0 = 0.08 + 0.84 * abs(hn(f, blk, 1.7))
                local origin = boltPts[clamp(floor(u0 * n) + 1, 1, n + 1)]
                local dirf = Dv.Unit * (0.35 + 0.4 * hn(f, blk, 2.9)) + side * hn(f, blk, 3.3) + up2 * hn(f, blk, 4.4)
                if dirf.Magnitude > 0.05 then
                    dirf = dirf.Unit
                    local fl = clamp(L * 0.03, 2, 8) * (0.4 + 0.6 * abs(hn(f, blk, 6.6)))
                    for i = 0, 6 do
                        local u = i / 6
                        local jit = side * (hn(i + f * 7, blk, 7.7) * fl * 0.12) + up2 * (hn(i + f * 7, blk, 8.8) * fl * 0.12)
                        forkPts[i + 1] = origin + dirf * (fl * u) + jit * sin(math.pi * u)
                    end
                    boltProject(forkPts, 6)
                    boltStrip(6, w * 0.55, 0.35 * alpha, now, drift + 0.2, 0.7, 0.35)
                end
            end
        end
    end
    local function tri3(a, b, c, col, alpha)
        local ax, ay, az = project(a)
        local bx, by, bz = project(b)
        local cx, cy, cz = project(c)
        if az <= 0.1 or bz <= 0.1 or cz <= 0.1 then return end
        tu += 1
        local w = triPool[tu]
        if not w then w = D.newTri(210000 + tu) triPool[tu] = w end
        D.tri(w, ax, ay, bx, by, cx, cy, col, alpha)
    end
    local HEAD_COL = Color3.fromRGB(255, 64, 84)
    local function eo(x) x = clamp(x, 0, 1) return 1 - (1 - x) ^ 3 end
    local function ob(x) x = clamp(x, 0, 1) - 1 return 1 + x * x * (2.70158 * x + 1.70158) end
    local function glow(x1, y1, x2, y2, col, th, a)
        flat(x1, y1, x2, y2, col, th * 3.4, a * 0.1)
        flat(x1, y1, x2, y2, col, th * 1.9, a * 0.26)
        flat(x1, y1, x2, y2, col:Lerp(WHITE, 0.45), th, a)
    end
    local function tri2(ax, ay, bx, by, cx, cy, col, alpha)
        tu += 1
        local w = triPool[tu]
        if not w then w = D.newTri(210000 + tu) triPool[tu] = w end
        D.tri(w, ax, ay, bx, by, cx, cy, col, alpha)
    end
    local function tflat(x1, y1, x2, y2, col, th, a)
        tlu += 1
        local w = topLines[tlu]
        if not w then w = D.newLine(TOPZ + tlu) topLines[tlu] = w end
        D.line(w, x1, y1, x2, y2, col, th, a)
    end
    local function ttri(ax, ay, bx, by, cx, cy, col, a)
        ttu += 1
        local w = topTris[ttu]
        if not w then w = D.newTri(TOPZ + 40000 + ttu) topTris[ttu] = w end
        D.tri(w, ax, ay, bx, by, cx, cy, col, a)
    end
    local function tglow(x1, y1, x2, y2, col, th, a)
        tflat(x1, y1, x2, y2, col, th * 2.8, a * 0.16)
        tflat(x1, y1, x2, y2, INK, th + 2.2, a * 0.6)
        tflat(x1, y1, x2, y2, col, th, a)
    end
    local function traceOrigin(muzzle)
        if muzzle then return muzzle end
        local pos, look, right, up = core.View.Basis()
        return pos + right * 0.85 - up * 0.65 + look * 1.4
    end

    local CORNER = {}
    for i = 0, 7 do CORNER[i + 1] = Vector3.new(i % 2 == 0 and -1 or 1, floor(i / 2) % 2 == 0 and -1 or 1, i < 4 and -1 or 1) end
    local EDGES = { { 1, 2 }, { 3, 4 }, { 5, 6 }, { 7, 8 }, { 1, 3 }, { 2, 4 }, { 5, 7 }, { 6, 8 }, { 1, 5 }, { 2, 6 }, { 3, 7 }, { 4, 8 } }
    local frameCorners = {}
    for q = 0, 3 do
        for j = 0, 4 do
            local a = math.pi / 4 + q * math.pi / 2 + (j / 4 - 0.5) * rad(52)
            local x, y = cos(a), sin(a)
            frameCorners[q * 5 + j + 1] = { math.sign(x) * sqrt(abs(x)), math.sign(y) * sqrt(abs(y)) }
        end
    end
    local frameCorners4 = {}
    for q = 0, 3 do
        for j = 0, 3 do
            local a = math.pi / 4 + q * math.pi / 2 + (j / 3 - 0.5) * rad(52)
            local x, y = cos(a), sin(a)
            frameCorners4[q * 4 + j + 1] = { math.sign(x) * sqrt(abs(x)), math.sign(y) * sqrt(abs(y)) }
        end
    end
    local FX_NAMES, ANIM_NAMES, HIT_NAMES = { "STRICT", "BASE", "GLOW", "TAPER", "DASH" }, { "SLIDE", "DRAW", "GLITCH" }, { "CROSS", "SHARDS", "BOLT", "SPLINTER", "OFF" }
    local MUZZLE_NAMES = { "ALWAYS", "PEEK", "OFF" }
    local function anim(kind, p, appearing, q, t)
        if kind == "DRAW" then
            if appearing then
                local u = eo(p * 1.4 - q * 0.1)
                return 1, (1 - u) * 0.5, 0, clamp(p * 6, 0, 1), u, 0, 0
            end
            local u = eo(p * 1.3 - (3 - q) * 0.08)
            return 1, u * 0.4, 0, 1 - clamp((p - 0.75) / 0.25, 0, 1), 1 - u, 0, 0
        elseif kind == "SLIDE" then
            local dir = q % 2 == 0 and 1 or -1
            if appearing then
                local u = eo(p * 1.2 - q * 0.06)
                return 1, (1 - u) * 2.6 * dir, (1 - u) * 0.5, clamp(u * 3, 0, 1), 1, 0, 1 - u
            end
            local u = eo(p * 1.2 - (3 - q) * 0.05)
            return 1, -u * 2.6 * dir, u * 0.7, 1 - u, 1, 0, u
        end
        local blk = floor(t * 30)
        if appearing then
            local k = clamp(p / 0.75, 0, 1)
            local on = k >= 1 or hn(q, blk, 2.1) > 0.6 - 1.4 * k
            return 1, 0, 0, on and 1 or 0, 1, (1 - k) * 0.35, 0
        end
        local on = p < 0.85 and hn(q, blk, 2.1) > -0.8 + 1.6 * p
        return 1, 0, 0, on and 1 or 0, 1, p * 0.35, 0
    end
    local PX, PY, CHX, CHY, CNX, CNY, CUM, SX, SY = {}, {}, {}, {}, {}, {}, {}, {}, {}
    local function chaikin(n)
        local m = 1
        CHX[1], CHY[1] = PX[1], PY[1]
        for i = 1, n - 1 do
            CHX[m + 1], CHY[m + 1] = PX[i] * 0.75 + PX[i + 1] * 0.25, PY[i] * 0.75 + PY[i + 1] * 0.25
            CHX[m + 2], CHY[m + 2] = PX[i] * 0.25 + PX[i + 1] * 0.75, PY[i] * 0.25 + PY[i + 1] * 0.75
            m += 2
        end
        CHX[m + 1], CHY[m + 1] = PX[n], PY[n]
        return m + 1
    end
    local function clipCorner(n, g)
        if g >= 0.999 then return end
        local lo = (1 - g) * 0.5
        for k = 0, n - 1 do
            local u = (lo + g * k / (n - 1)) * (n - 1)
            local i = min(floor(u), n - 2)
            local f = u - i
            SX[k + 1] = CHX[i + 1] + (CHX[i + 2] - CHX[i + 1]) * f
            SY[k + 1] = CHY[i + 1] + (CHY[i + 2] - CHY[i + 1]) * f
        end
        for k = 1, n do CHX[k], CHY[k] = SX[k], SY[k] end
    end
    local RW = {}
    local function ribbonPrep(n)
        for i = 1, n do
            local i0, i1 = max(i - 1, 1), min(i + 1, n)
            local dx, dy = CHX[i1] - CHX[i0], CHY[i1] - CHY[i0]
            local m = sqrt(dx * dx + dy * dy)
            if m < 1e-4 then CNX[i], CNY[i] = 0, 1 else CNX[i], CNY[i] = -dy / m, dx / m end
        end
        local prof = RW[n]
        if not prof then
            prof = {}
            for i = 1, n do prof[i] = sin(math.pi * (i - 1) / (n - 1)) ^ 0.7 end
            RW[n] = prof
        end
        return prof
    end
    local function ribbon(n, hw, col, a, prof)
        for i = 1, n - 1 do
            local w0, w1 = hw * prof[i], hw * prof[i + 1]
            quadS(CHX[i] + CNX[i] * w0, CHY[i] + CNY[i] * w0, CHX[i] - CNX[i] * w0, CHY[i] - CNY[i] * w0,
                CHX[i + 1] - CNX[i + 1] * w1, CHY[i + 1] - CNY[i + 1] * w1, CHX[i + 1] + CNX[i + 1] * w1, CHY[i + 1] + CNY[i + 1] * w1, col, a)
        end
    end
    local function dashAt(s, total)
        local d = s * total
        for i = 1, 4 do
            if d <= CUM[i + 1] then
                local f = (d - CUM[i]) / max(CUM[i + 1] - CUM[i], 1e-4)
                return PX[i] + (PX[i + 1] - PX[i]) * f, PY[i] + (PY[i + 1] - PY[i]) * f
            end
        end
        return PX[5], PY[5]
    end
    local function frameFx(center, ax, ay, radius, t, tint, kind, animKind, p, appearing)
        local cxs, cys, sz = project(center)
        if sz <= 0.1 then return end
        local R = radius * PXK / sz
        local blk = floor(t * 30)
        local _, _, _, al0, g0 = anim(animKind, p, appearing, 0, t)
        local hw = clamp(R * 0.12, 2, 4.2)
        local NS = kind == "DASH" and 5 or 4
        local fcs = NS == 5 and frameCorners or frameCorners4
        for q = 0, 3 do
            local scale, spinAdd, off, alpha, grow, jit, trail = anim(animKind, p, appearing, q, t)
            if alpha > 0.01 and grow > 0.02 then
                local jx, jy = hn(q, blk, 3.3) * jit * radius, hn(q, blk, 4.4) * jit * radius
                local dqx, dqy = cos(math.pi / 4 + q * math.pi / 2), sin(math.pi / 4 + q * math.pi / 2)
                local lag = (appearing and 1 or -1) * (spinAdd >= 0 and 1 or -1)
                for gi = 0, (trail > 0.05 and 3 or 0) do
                    local ga = gi == 0 and alpha or alpha * 0.45 / gi
                    local spin = t * 2.6 + spinAdd + lag * gi * 0.13 * trail
                    local cs, sn = cos(spin), sin(spin)
                    local visible = true
                    for j = 0, NS - 1 do
                        local c = fcs[q * NS + j + 1]
                        local X, Y = (c[1] * scale + dqx * off) * radius + jx, (c[2] * scale + dqy * off) * radius + jy
                        local x, y, z = project(center + ax * (X * cs - Y * sn) + ay * (X * sn + Y * cs))
                        PX[j + 1], PY[j + 1] = x, y
                        if z <= 0.1 then visible = false end
                    end
                    if visible then
                        if kind == "DASH" then
                            local total = 0
                            CUM[1] = 0
                            for j = 1, 4 do
                                total += sqrt((PX[j + 1] - PX[j]) ^ 2 + (PY[j + 1] - PY[j]) ^ 2)
                                CUM[j + 1] = total
                            end
                            if total > 1 then
                                for j = 1, 4 do flat(PX[j], PY[j], PX[j + 1], PY[j + 1], tint, 1, ga * 0.22) end
                                for k = 0, 2 do
                                    local s0 = 0.72 * (0.5 + 0.5 * sin(t * 2.2 + k * 2.09))
                                    local dcol = irid((q * 3 + k) / 12, t):Lerp(tint, 0.2)
                                    local lx, ly = dashAt(s0, total)
                                    for s = 1, 3 do
                                        local x, y = dashAt(s0 + 0.28 * s / 3, total)
                                        glow(lx, ly, x, y, dcol, 1.7, ga)
                                        lx, ly = x, y
                                    end
                                end
                            end
                        else
                            local n = chaikin(NS)
                            clipCorner(n, grow)
                            local prof = kind ~= "BASE" and ribbonPrep(n) or nil
                            if kind == "BASE" then
                                for i = 1, n - 1 do
                                    flat(CHX[i], CHY[i], CHX[i + 1], CHY[i + 1], INK, 4.6, ga * 0.6)
                                    flat(CHX[i], CHY[i], CHX[i + 1], CHY[i + 1], irid((q * 4 + (i - 1) * 4 / (n - 1) - 0.5) / 16, t):Lerp(tint, 0.25), 2.2, ga)
                                end
                            elseif kind == "STRICT" then
                                local scol = irid((q * 4 + 2) / 16, t, 0.4, 1):Lerp(tint, 0.35)
                                ribbon(n, hw * 1.75, INK, ga * 0.85, prof)
                                ribbon(n, hw * 1.2, scol:Lerp(WHITE, 0.55), ga * 0.6, prof)
                                ribbon(n, hw * 0.95, scol, ga, prof)
                            elseif kind == "GLOW" then
                                local col = irid((q * 4 + 2) / 16, t):Lerp(tint, 0.25)
                                ribbon(n, hw * 2.8, col, ga * 0.11, prof)
                                ribbon(n, hw * 1.6, col, ga * 0.26, prof)
                                ribbon(n, hw, col:Lerp(WHITE, 0.3), ga, prof)
                                for i = 1, n - 1 do flat(CHX[i], CHY[i], CHX[i + 1], CHY[i + 1], WHITE, 0.9, ga * 0.65) end
                            else
                                local col = irid((q * 4 + 2) / 16, t):Lerp(tint, 0.25)
                                ribbon(n, hw * 2.4, col, ga * 0.16, prof)
                                ribbon(n, hw, col:Lerp(WHITE, 0.2), ga, prof)
                            end
                        end
                    end
                end
            end
        end
        if al0 > 0.01 and g0 > 0.02 then
            local ir = R * 0.2 * g0
            local lx, ly
            for k = 0, 12 do
                local a = k / 12 * 6.2832
                local x, y = cxs + cos(a) * ir, cys + sin(a) * ir
                if lx then
                    local col = irid(k / 12, t)
                    if kind == "BASE" or kind == "STRICT" then flat(lx, ly, x, y, col, 1.2, 0.5 * al0) else glow(lx, ly, x, y, col, 1, 0.5 * al0) end
                end
                lx, ly = x, y
            end
            local cr = R * 0.05 * (1 + 0.3 * sin(t * 9)) * g0
            tri2(cxs + cr, cys, cxs, cys + cr, cxs - cr, cys, TRACE_HI, 0.6 * al0)
            tri2(cxs + cr, cys, cxs, cys - cr, cxs - cr, cys, TRACE_HI, 0.6 * al0)
        end
    end
    local APPEAR, OUT = 0.32, 0.28
    local function shardAt(px, py, dx, dy, len, w, col, a)
        local tx, ty = px + dx * len * 0.6, py + dy * len * 0.6
        local bx, by = px - dx * len * 0.4, py - dy * len * 0.4
        ttri(tx, ty, bx - dy * w, by + dx * w, bx + dy * w, by - dx * w, INK, a * 0.5)
        ttri(tx, ty, bx - dy * w * 0.65, by + dx * w * 0.65, bx + dy * w * 0.65, by - dx * w * 0.65, col, a)
    end
    local function grad(u, t, col, whiten)
        return irid(u % 1, t, 0.4, 1):Lerp(col, 0.45):Lerp(WHITE, whiten)
    end
    local function thick(th, S) return max(th * S / 14, 0.7) end
    local HITFX = {
        CROSS = function(cx, cy, e, S, col, head, a)
            local q = ob(e / 0.14)
            local r1, len = S * (1.15 - 0.85 * min(q, 1)), S * (0.95 - 0.45 * min(q, 1))
            for k = 0, 3 do
                local ang = math.pi / 4 + k * math.pi / 2
                shardAt(cx + cos(ang) * (r1 + len * 0.4), cy + sin(ang) * (r1 + len * 0.4), cos(ang), sin(ang), len, len * 0.18, grad(k / 4, e, col, 0.1), a)
            end
        end,
        SHARDS = function(cx, cy, e, S, col, head, a, seed)
            local n = head and 14 or 10
            if e < 0.1 then
                for k = 0, 3 do
                    local ang = k * math.pi / 4
                    tglow(cx - cos(ang) * S * 0.8, cy - sin(ang) * S * 0.8, cx + cos(ang) * S * 0.8, cy + sin(ang) * S * 0.8, WHITE, thick(1.1, S), a * (1 - e / 0.1))
                end
            end
            for i = 0, n - 1 do
                local ang = i / n * 6.2832 + hn(i, 3, seed) * 0.35
                local v = 0.6 + 0.4 * abs(hn(i, 5, seed))
                local life = 0.5 + 0.2 * abs(hn(i, 7, seed))
                local k = clamp(e / life, 0, 1)
                local dx, dy = cos(ang), sin(ang)
                local function at(time)
                    local r = S * (0.4 + 3 * v * eo(clamp(time / life, 0, 1)))
                    return cx + dx * r, cy + dy * r + S * 1.3 * time * time
                end
                local px, py = at(e)
                local tx, ty = at(max(e - 0.06, 0))
                local c = WHITE:Lerp(grad(i / n + e * 0.7, 0, col, 0), eo(e / 0.1))
                local fa = a * (1 - k) ^ 0.7
                tglow(tx, ty, px, py, c, thick(1.1, S), fa * 0.6)
                local len = S * (0.9 + 0.5 * v) * (1 - k * 0.8)
                shardAt(px, py, dx, dy, len, len * 0.13, c, fa)
            end
        end,
        BOLT = function(cx, cy, e, S, col, head, a, seed)
            local n = head and 9 or 6
            local blk = floor(e * 28)
            local grow = eo(e / 0.12)
            local fade = 1 - clamp((e - 0.18) / 0.4, 0, 1)
            for i = 0, n - 1 do
                local ang = i / n * 6.2832 + hn(i, 2, seed) * 0.5
                local L = S * (1.3 + 1.4 * abs(hn(i, 4, seed))) * grow
                local dx, dy = cos(ang), sin(ang)
                local nx, ny = -dy, dx
                local lx, ly = cx, cy
                for s = 1, 6 do
                    local u = s / 6
                    local j = hn(i * 11 + s, blk, seed) * S * 0.3 * sin(math.pi * u) ^ 0.5
                    local x, y = cx + dx * L * u + nx * j, cy + dy * L * u + ny * j
                    tglow(lx, ly, x, y, grad(u * 0.6 + i / n + e * 1.5, 0, col, 0.55 * (1 - u)), thick(2 - 1.1 * u, S), a * fade)
                    if s == 3 and hn(i, blk, 9.1) > 0 then
                        local fang = ang + (hn(i, blk, 7.7) > 0 and 0.7 or -0.7)
                        local fx, fy = cos(fang), sin(fang)
                        local bx, by = x, y
                        for f = 1, 3 do
                            local fj = hn(i * 5 + f, blk, 3.9) * S * 0.18
                            local ex, ey = x + fx * L * 0.14 * f - fy * fj, y + fy * L * 0.14 * f + fx * fj
                            tglow(bx, by, ex, ey, grad(0.6 + i / n + f * 0.1, 0, col, 0.3), thick(1.1, S), a * fade * 0.8)
                            bx, by = ex, ey
                        end
                    end
                    lx, ly = x, y
                end
            end
        end,
        SPLINTER = function(cx, cy, e, S, col, head, a, seed)
            local n = head and 20 or 14
            local k = clamp(e / 0.32, 0, 1)
            for i = 0, n - 1 do
                local ang = i / n * 6.2832 + hn(i, 3, seed) * 0.4
                local v = 0.55 + 0.45 * abs(hn(i, 5, seed))
                local rHead = S * (0.3 + 4.2 * v * eo(k))
                local rTail = max(rHead - S * (0.8 + 2.2 * v) * (1 - k) ^ 0.8, S * 0.2)
                local dx, dy = cos(ang), sin(ang)
                for s = 0, 2 do
                    local u0, u1 = s / 3, (s + 1) / 3
                    local r0, r1 = rTail + (rHead - rTail) * u0, rTail + (rHead - rTail) * u1
                    tglow(cx + dx * r0, cy + dy * r0, cx + dx * r1, cy + dy * r1, grad(i / n + u1 * 0.5 + e * 1.5, 0, col, 0.7 * u1 * u1), thick(0.7 + 1.3 * u1, S), a * (0.25 + 0.75 * u1) * (1 - k * 0.6))
                end
            end
        end,
    }
    local function drawHits(now)
        for i = 1, 8 do
            local h = hits[i]
            if h then
                local e = now - h.at
                if e >= 0.75 then hits[i] = nil
                elseif e >= 0 then
                    local fx = HITFX[h.v or cfg.Hit]
                    local cx, cy, z = project(h.pos)
                    if fx and z > 0.1 then
                        local a = clamp(e / 0.025, 0, 1) * (1 - clamp((e - 0.3) / 0.45, 0, 1))
                        fx(cx, cy, e, clamp(PXK * 0.55 / z, 5, 15) * (h.head and 1.3 or 1), h.head and HEAD_COL or HOT, h.head, a, h.seed or 0)
                    end
                end
            end
        end
    end

    local function drawShot(row, tip, now)
        local fade = row.landedAt and clamp((now - row.landedAt) / cfg.TracerFade, 0, 1) or 0
        boltTracer(row.from, tip, fade, now - row.born, now)
    end
    local function drawRounds(now)
        local budget = 5
        for offset = 1, 24 do
            local i = (roundCursor - offset) % 24 + 1
            local row = rounds[i]
            if row and row.from then
                local landed = row.landedAt
                if now - row.born > 4 or (landed and now - landed >= cfg.TracerFade) then
                    if uidRows[row.uid] == row then uidRows[row.uid] = nil end
                    row.from = nil
                elseif budget > 0 then
                    local tip
                    if row.landed and row.landed.pos then tip = row.landed.pos
                    else
                        local x, y, z = flight.Position(row.dir.X, row.dir.Y, row.dir.Z, row.speed, now - row.born)
                        tip = row.origin + Vector3.new(x, y, z)
                    end
                    if (tip - row.from).Magnitude > 0.02 then
                        budget -= 1
                        drawShot(row, tip, now)
                    end
                end
            end
        end
    end

    local ring = D.newRing(96, 90)
    local function ringRadius(vp, fov)
        return clamp(PXK * tan(rad(cfg.Fov * 0.5)), 8, min(vp.X, vp.Y) * 0.48)
    end

    local history = setmetatable({}, { __mode = "k" })
    local selected, selPart, selLocal, selPoint, candidate
    local peekOrigin, peekTarget = nil, nil
    local rankedActors, rankedScores, resume = {}, {}, 1
    local shotCF, inside, lastScan = nil, false, 0
    local stateName = "idle"
    local coast = { at = nil, key = nil, n = 0, origin = Vector3.zero }
    local stats = { scans = 0, redirects = 0, misses = 0, lastReason = "not_scanned", lastResidual = 0,
        peekRays = 0, peekHits = 0, coasted = 0, scanMs = 0, scanWorstMs = 0, frames = 0, renderMs = 0, renderWorstMs = 0, penLines = 0, penQuads = 0, penTris = 0, penTop = 0 }
    local log = {}
    local originalDischarge, originalMuzzle = class.Discharge, class.GetMuzzleCFrame
    local bulletService = core.Modules:Need("BulletService")
    local originalBulletDischarge = bulletService.Discharge
    local activeEntry

    local function velocity(actor, now)
        local p, h = actor.Position, history[actor]
        if not h then h = { p = p, t = now, v = Vector3.zero } history[actor] = h return h.v end
        local dt = now - h.t
        if dt >= 0.04 then
            local delta = p - h.p
            h.v = (dt <= 0.3 and delta.Magnitude / dt < 80) and delta / dt or Vector3.zero
            h.p, h.t = p, now
        end
        return h.v
    end

    local function tryPeek(a, origin, budget)
        local head = a.Parts and a.Parts.Head
        if not head or (head.Position - a.Position).Magnitude > 7 then return false, 0 end
        local shifted, spent = combat:Peek(origin, head.Position, head, cfg.OriginMax, budget)
        stats.peekRays += spent
        if not shifted then return false, spent end
        selected, selPart, selLocal, selPoint = a, head, Vector3.zero, head.Position
        peekOrigin, peekTarget = shifted, a
        stats.lastReason, stateName, resume = "peek", "lock", 1
        stats.peekHits += 1
        return true, spent
    end

    local function scan(origin, now, vp, radius, fresh)
        stats.scans += 1
        peekOrigin = nil
        local coastAt = coast.at
        coast.at = nil
        local n, cx, cy, r2 = 0, vp.X * 0.5, vp.Y * 0.5, radius * radius
        for _, a in core.Actors:GetAll() do
            if (a.Zombie ~= true or a.UseClient) and core.Actors:IsTarget(a) then
                velocity(a, now)
                if (a.Position - origin).Magnitude <= cfg.Distance then
                    local x, y, z = project(a.Position + Vector3.new(0, 1.5, 0))
                    local score = (x - cx) ^ 2 + (y - cy) ^ 2
                    if z > 0 and score < r2 then
                        n += 1
                        local at = n
                        while at > 1 and rankedScores[at - 1] > score do
                            rankedActors[at], rankedScores[at] = rankedActors[at - 1], rankedScores[at - 1]
                            at -= 1
                        end
                        rankedActors[at], rankedScores[at] = a, score
                    end
                end
            end
        end
        for i = #rankedActors, n + 1, -1 do rankedActors[i], rankedScores[i] = nil, nil end
        candidate = rankedActors[1]
        selected, selPart, selLocal, selPoint = nil, nil, nil, nil
        if n == 0 then stats.lastReason, stateName, resume = "no_enemy_in_fov", "idle", 1 return end
        local peekLeft = cfg.PeekBudget
        if cfg.OriginMultiPoint and peekTarget == candidate then
            local head = candidate.Parts and candidate.Parts.Head
            if head and (head.Position - candidate.Position).Magnitude < 7 then
                if combat:Clear(origin, head.Position, head) then
                    selected, selPart, selLocal, selPoint = candidate, head, Vector3.zero, head.Position
                    peekTarget = nil
                    stats.lastReason, stateName, resume = "centre", "lock", 1
                    return
                end
                local found, spent = tryPeek(candidate, origin, peekLeft)
                peekLeft -= spent
                if found then return end
            end
        end
        peekTarget = nil
        local left = cfg.ResolveBudget
        if resume > n then resume = 1 end
        local worst
        for k = 1, n do
            local i = (resume + k - 2) % n + 1
            local a = rankedActors[i]
            local part, point, why, spent, lp = combat:Resolve(a, origin, max(1, floor(left / (n - k + 1))))
            left -= spent
            worst = why
            if part then
                selected, selPart, selLocal, selPoint = a, part, lp, point
                stats.lastReason, stateName, resume = why, "lock", 1
                return
            end
            if left <= 0 then resume = i % n + 1 break end
        end
        stats.lastReason = worst
        stateName = worst == "rig_parked" and "far" or "covered"
        if cfg.OriginMultiPoint then
            if not fresh and coastAt and now - coastAt < cfg.CoverCoast and coast.key == candidate and coast.n == n and (origin - coast.origin).Magnitude < 3 then
                coast.at = coastAt
                stats.coasted += 1
                return
            end
            for i = 1, min(n, 2) do
                local found, spent = tryPeek(rankedActors[i], origin, floor(peekLeft / (min(n, 2) - i + 1)))
                peekLeft -= spent
                if found then return end
            end
            coast.at, coast.key, coast.n, coast.origin = now, candidate, n, origin
        end
    end

    local function measuredScan(origin, now, vp, radius, fresh)
        local t0 = os.clock()
        scan(origin, now, vp, radius, fresh)
        local ms = (os.clock() - t0) * 1000
        stats.scanMs += ms
        stats.scanWorstMs = max(stats.scanWorstMs, ms)
    end

    local function solve(handler, origin)
        local vp, fov = core.View.Update()
        if not vp then return nil end
        PXK = vp.Y * 0.5 / tan(rad(fov * 0.5))
        combat:Refresh()
        measuredScan(origin, os.clock(), vp, ringRadius(vp, fov), true)
        if peekOrigin then origin = peekOrigin end
        if not selected then stats.misses += 1 return nil end
        local point = selPart.CFrame:PointToWorldSpace(selLocal)
        if not combat:Clear(origin, point, selPart) then stats.lastReason = "closed_at_fire" return nil end
        local b = core.Inventory:GetBallistics()
        if not b or (point - origin).Magnitude > b.Range then stats.lastReason = "outside_weapon_range" return nil end
        local v = history[selected] and history[selected].v or Vector3.zero
        local d = point - origin
        local ux, uy, uz, t, res = flight.Solve(d.X, d.Y, d.Z, v.X, v.Y, v.Z, b.Speed, 3)
        if not ux then stats.lastReason = "no_ballistic_root" return nil end
        stats.lastResidual = res
        local previous = origin
        local steps = max(2, math.ceil(t / 0.035))
        for i = 1, steps do
            local x, y, z = flight.Position(ux, uy, uz, b.Speed, t * i / steps)
            local p = origin + Vector3.new(x, y, z)
            if not combat:Clear(previous, p, selPart) then stats.lastReason = "flight_obstructed" return nil end
            previous = p
        end
        local cf = CFrame.lookAt(origin, origin + Vector3.new(ux, uy, uz))
        local actor = handler._actor
        local zero = actor and actor.ADS and actor.ViewModel and actor.ViewModel.Zero
        if zero then
            if typeof(zero) == "table" then zero = zero[4] end
            if type(zero) == "number" then cf = cf * CFrame.Angles(-math.asin(zero * 32.2 / b.Speed ^ 2) * 0.5, 0, 0) end
        end
        stats.lastReason = "client_redirect_ready"
        return cf, point, peekOrigin
    end

    scope:Patch(class, "GetMuzzleCFrame", function(self, ...)
        local cf, b, c = originalMuzzle(self, ...)
        if inside and shotCF then return shotCF, b, c end
        return cf, b, c
    end)
    scope:Patch(bulletService, "Discharge", function(self, launch, caliber, barrel, ...)
        local uid = originalBulletDischarge(self, launch, caliber, barrel, ...)
        if inside and activeEntry and type(uid) == "string" then
            local speed = self:GetInfo(caliber, barrel)
            roundCursor = roundCursor % 24 + 1
            local row = rounds[roundCursor] or {}
            if row.uid and uidRows[row.uid] == row then uidRows[row.uid] = nil end
            rounds[roundCursor] = row
            row.uid, row.from, row.origin, row.dir = uid, launch.Position, launch.Position, launch.LookVector
            row.speed, row.born, row.entry = speed, clock(), activeEntry
            row.landed, row.landedAt = nil, nil
            uidRows[uid] = row
            activeEntry.pellets[uid] = { launch = launch, speed = speed, tracerOrigin = row.from }
        end
        return uid
    end)
    scope:Patch(class, "Discharge", function(self, ...)
        if not cfg.Enabled or self ~= core.Inventory:GetFirearm() then return originalDischarge(self, ...) end
        local cf = originalMuzzle(self)
        local point
        shotCF = nil
        if cf then shotCF, point = solve(self, cf.Position) end
        local entry = { t = os.clock(), redirected = false, reason = stats.lastReason, part = selPart and selPart.Name, target = selected, aimed = point, hp0 = selected and selected.Health, muzzle = cf and cf.Position, pellets = {} }
        if shotCF then
            stats.redirects += 1
            entry.redirected = true
        end
        log[#log + 1] = entry

        if #log > 60 then table.remove(log, 1) end
        task.delay(1.5, function()
            if not scope:IsAlive() then return end
            local a = entry.target
            entry.hp1 = a and a.Health
            entry.observedHpDelta = (entry.hp0 and entry.hp1) and entry.hp0 - entry.hp1 or nil

        end)
        activeEntry, inside = entry, true
        local results = table.pack(pcall(originalDischarge, self, ...))
        inside, shotCF, activeEntry = false, nil, nil
        if not results[1] then error(results[2], 0) end
        return table.unpack(results, 2, results.n)
    end)
    core.Net:ObserveLocalBullet(scope, function(uid, _, position, part)
        local now = clock()
        local row = uidRows[uid]
        if row and not row.landed then
            local e = row.entry
                row.landed = { uid = uid, part = part and part.Name or "none", pos = position, err = (e.aimed and position) and (position - e.aimed).Magnitude or nil }
                row.landedAt = now
                e.pellets[uid].landed = row.landed
                e.landed = row.landed
                e.landedAt = now
                if part and part:GetAttribute("ActorUID") ~= nil then
                    hitCursor = hitCursor % 8 + 1
                    hits[hitCursor] = { pos = position, at = now, head = part.Name == "Head", seed = math.random() * 50 }
                end
        end
    end)

    local esp = { key = nil, at = 0, lostAt = nil, raw = nil, base = nil, out = nil }
    local function drawTarget(raw, base, now, p, appearing, kind, animKind)
        local _, _, sz = project(raw)
        if sz <= 0.1 then return end
        local _, _, ax, ay = core.View.Basis()
        frameFx(raw, ax, ay, clamp(0.7 * PXK / sz, 12, 24) * sz / PXK, now, base, kind or cfg.TargetFx, animKind or cfg.TargetAnim, p, appearing)
    end
    local function guideBolt(a0, raw, now)
        local Dv = raw - a0
        local len = Dv.Magnitude
        if len < 0.5 then return end
        local _, look = core.View.Basis()
        local _, _, sz = project(raw)
        if sz <= 0.1 then return end
        local inner = clamp(0.7 * PXK / sz, 12, 24) * sz / PXK * 0.2
        local du = Dv / len
        local stop = len > inner * 3 and raw - du * (inner * 1.4) or raw
        local alpha = clamp(cfg.MuzzleAlpha, 0, 1)
        boltTracer(a0, stop, 0, now, now, alpha)
        local side = du:Cross(look)
        if side.Magnitude > 0.01 and len > inner * 3 then
            side = side.Unit * (inner * 0.7)
            tri3(stop + du * (inner * 0.45), stop - du * (inner * 0.35) + side, stop - du * (inner * 0.35) - side, irid(1, now), alpha * 0.95)
        end
    end
    local function tether(raw, enemy, now)
        if enemy and (raw - enemy).Magnitude > 0.7 then
            local d = enemy - raw
            for i = 0, 4 do thin(raw + d * (i / 5), raw + d * ((i + 0.5) / 5), irid(i / 5, now, 0.35), 0.75, 1.1) end
        end
    end
    local CUBE = table.create(8)
    local function warpCube(p, h, ui, uo, env, now)
        local _, _, pz = project(p)
        if pz <= 0.1 then return p, p end
        local d = ui + uo
        d = d.Magnitude > 0.2 and d.Unit or ui
        local ref = abs(d.Y) < 0.95 and Vector3.yAxis or Vector3.xAxis
        local e1 = d:Cross(ref).Unit
        local e2 = d:Cross(e1)
        local stretch = env * (1.1 + 0.15 * sin(now * 4))
        local across = h * (1 - 0.38 * stretch)
        local tipIn, tipOut = ui * (h * stretch), uo * (h * stretch)
        for i = 1, 8 do
            local c = CORNER[i]
            CUBE[i] = p + (e1 * c.X + e2 * c.Y) * across + d * (c.Z * h) + (c.Z > 0 and tipOut or -tipIn)
        end
        local depthScale = 0.5 / (h * 2.2)
        local frontA, backA = cfg.CubeFront, cfg.CubeBack
        for k = 1, 12 do
            local e = EDGES[k]
            local A, B = CUBE[e[1]], CUBE[e[2]]
            local long = CORNER[e[1]].Z ~= CORNER[e[2]].Z
            local mid = (A + B) * 0.5
            local radial = mid - p
            local rm = radial.Magnitude
            local ctrl = rm > 1e-4 and mid + radial * (h * (long and 1 or 0.4) * env / rm) or mid
            local _, _, mz = project(mid)
            local w = clamp(0.5 - (mz - pz) * depthScale, 0, 1)
            local col = PEEK_COL:Lerp(WHITE, 0.22 * w)
            local alpha, th, inkA = backA + (frontA - backA) * w, 1 + 0.5 * w, 0.5 * w
            local lx, ly, lz
            for step = 0, 3 do
                local t = step / 3
                local u = 1 - t
                local x, y, z = project(A * (u * u) + ctrl * (2 * u * t) + B * (t * t))
                if lx and z > 0.1 and lz > 0.1 then
                    if inkA > 0.12 then flat(lx, ly, x, y, INK, th + 1.5, inkA) end
                    flat(lx, ly, x, y, col, th, alpha)
                end
                lx, ly, lz = x, y, z
            end
        end
        return p - d * h - ui * (h * stretch), p + d * h + uo * (h * stretch)
    end
    local function braid(from, to, dir, converge, env, now, alpha, R0)
        local ref = abs(dir.Y) < 0.95 and Vector3.yAxis or Vector3.xAxis
        local e1 = dir:Cross(ref).Unit
        local e2 = dir:Cross(e1)
        local sgn = converge and 1 or -1
        local blk = floor(now * 24)
        for s = 0, 2 do
            local lx, ly, lz
            for k = 0, 10 do
                local u = k / 10
                local ang = s * 2.094 + sgn * (u * 5 - now * 3)
                local env2 = sin(math.pi * u)
                local pt = from:Lerp(to, u) + (e1 * cos(ang) + e2 * sin(ang)) * (R0 * env * env2 ^ 0.8)
                    + (e1 * hn(k + s * 13, blk, 1.3) + e2 * hn(k + s * 13, blk, 4.1)) * (R0 * 0.22 * env * env2 ^ 0.6)
                local x, y, z = project(pt)
                if lx and z > 0.1 and lz > 0.1 then
                    local a = alpha * (0.35 + 0.65 * env2)
                    flat(lx, ly, x, y, INK, 1.8, a * 0.5)
                    flat(lx, ly, x, y, irid((u + now * 0.05) % 1, now, 0.35):Lerp(WHITE, 0.5), 1, a)
                end
                lx, ly, lz = x, y, z
            end
        end
    end
    local function portal(a0, p, raw, now, age)
        local _, _, sz = project(p)
        if sz <= 0.1 then return end
        local din, dout = p - a0, raw - p
        local l1, l2 = din.Magnitude, dout.Magnitude
        if l1 < 0.3 or l2 < 0.3 then guideBolt(a0, raw, now) return end
        local h = clamp(cfg.PortalSize * sz / PXK, 0.02, 0.3)
        local env = eo(age / 0.25)
        local ui, uo = din / l1, dout / l2
        local entry, exit = warpCube(p, h, ui, uo, env, now)
        local alpha = clamp(cfg.MuzzleAlpha * 1.8, 0, 1)
        thin(entry, exit, irid(0.5, now, 0.35):Lerp(WHITE, 0.5), alpha, 1)
        local s1 = entry - ui * min(l1 * 0.45, h * 16)
        local s2 = exit + uo * min(l2 * 0.35, h * 16)
        if (s1 - a0).Magnitude > 0.5 then boltTracer(a0, s1, 0, now, now, alpha) end
        braid(s1, entry, ui, true, env, now, alpha * env, h * 2.6)
        braid(exit, s2, uo, false, env, now, alpha * env, h * 2.6)
        guideBolt(s2, raw, now)
    end
    local function needle(tip, dir, len, now, gain)
        local x0, y0, z0 = project(tip)
        local x1, y1, z1 = project(tip + dir * len)
        if z0 <= 0.1 or z1 <= 0.1 then return end
        local dx, dy = x1 - x0, y1 - y0
        local m = sqrt(dx * dx + dy * dy)
        if m < 2 then return end
        local nx, ny = -dy / m, dx / m
        local blk = floor(now * 24)
        local lx, ly = x0, y0
        for i = 1, 6 do
            local u = i / 6
            local j = i < 6 and hn(i, blk, 2.7) * 2.2 * sin(math.pi * u) or 0
            local x, y = x0 + dx * u + nx * j, y0 + dy * u + ny * j
            local fade = (1 - u) ^ 0.8
            flat(lx, ly, x, y, INK, 2.2 * fade + 0.6, 0.45 * gain * fade)
            flat(lx, ly, x, y, irid(u * 0.5 + 0.1, now, 0.3):Lerp(WHITE, 0.5), 0.5 + 1.1 * fade, gain * fade)
            lx, ly = x, y
        end
    end
    local LENS_STEPS = 6
    local function muzzleLens(a0, raw, look, now)
        local _, _, sz = project(a0)
        if sz <= 0.1 then return end
        local dir = look
        if raw and (raw - a0).Magnitude > 0.5 then dir = (raw - a0).Unit end
        local _, camLook, camRight = core.View.Basis()
        local side = dir:Cross(camLook)
        side = side.Magnitude > 0.05 and side.Unit or camRight
        local k = sz / PXK
        local L, W = cfg.PortalSize * 1.7 * k, cfg.PortalSize * 0.55 * k
        local gain = clamp(cfg.MuzzleDim, 0, 1)
        local sweep = ((now * 0.8) % 1) * 2 - 1
        local pux, puy, uz, pdx, pdy
        for step = 0, LENS_STEPS do
            local t = step / LENS_STEPS * 2 - 1
            local w = W * (1 - t * t)
            local c = a0 + dir * (L * t)
            local x1, y1, z1 = project(c + side * w)
            local x2, y2, z2 = project(c - side * w)
            if pux and z1 > 0.1 and z2 > 0.1 and uz > 0.1 then
                local u = (step - 0.5) / LENS_STEPS
                local col = irid(u * 0.6 + 0.2, now, 0.3):Lerp(WHITE, 0.4)
                flat(pux, puy, x1, y1, INK, 2.6, 0.55 * gain)
                flat(pdx, pdy, x2, y2, INK, 2.6, 0.55 * gain)
                flat(pux, puy, x1, y1, col, 1.2, gain)
                flat(pdx, pdy, x2, y2, col, 1.2, gain)
            end
            pux, puy, uz, pdx, pdy = x1, y1, z1, x2, y2
        end
        local ta, tb = a0 - dir * L, a0 + dir * L
        thin(ta, tb, irid(0.5, now, 0.3):Lerp(WHITE, 0.55), 0.4 * gain, 1)
        local hot = clamp(1 - abs(sweep), 0, 1)
        local hc = a0 + dir * (L * sweep)
        local hw = W * (1 - sweep * sweep)
        local hx, hy, hz = project(hc + side * hw)
        local gx, gy, gz = project(hc - side * hw)
        if hz > 0.1 then flat(hx - 1, hy, hx + 1, hy, WHITE, 2.2, gain * hot) end
        if gz > 0.1 then flat(gx - 1, gy, gx + 1, gy, WHITE, 2.2, gain * hot) end
        if raw then
            guideBolt(tb, raw, now)
        else
            needle(tb, dir, L * 4.5, now, gain)
        end
    end
    local muz = { peeking = false, at = 0 }
    local function drawMuzzle(now, cf, raw, peeking)
        local style = cfg.Muzzle
        if style == "OFF" or (style == "PEEK" and not peeking) then return false end
        local a0 = traceOrigin(cf and cf.Position)
        if peeking ~= muz.peeking then muz.peeking, muz.at = peeking, now end
        if peeking then portal(a0, peekOrigin, raw, now, now - muz.at)
        else muzzleLens(a0, raw, cf and cf.LookVector or select(2, core.View.Basis()), now) end
        return true
    end
    local function drawMarker(now, cf)
        if cfg.Marker and selected and selPart and selLocal then
            local raw = selPart.CFrame:PointToWorldSpace(selLocal)
            local base = peekOrigin and PEEK_COL or (selected.Owner and TIER_PLAYER or TIER_NPC)
            if selected ~= esp.key then esp.key, esp.at, esp.out = selected, now, nil end
            esp.lostAt, esp.raw, esp.base = nil, raw, base
            if not drawMuzzle(now, cf, raw, peekOrigin ~= nil) then guideBolt(traceOrigin(cf and cf.Position), raw, now) end
            drawTarget(raw, base, now, (now - esp.at) / APPEAR, true)
            tether(raw, selPart.Position, now)
            return
        end
        if cfg.Marker then drawMuzzle(now, cf, nil, false) end
        if esp.key then
            esp.lostAt = esp.lostAt or now
            if now - esp.lostAt < 0.12 then drawTarget(esp.raw, esp.base, now, (now - esp.at) / APPEAR, true) return end
            esp.out, esp.key = { at = now, raw = esp.raw, base = esp.base }, nil
        end
        if esp.out then
            local p = (now - esp.out.at) / OUT
            if p >= 1 then esp.out = nil else drawTarget(esp.out.raw, esp.out.base, now, p, false) end
        end
    end
    local lab = { open = false, folder = nil, stations = {}, simRows = {}, t0 = 0, hold = nil, name = {}, sub = {} }
    local function block(name, size, cf, color, material, parent)
        local p = Instance.new("Part")
        p.Name, p.Size, p.CFrame, p.Anchored, p.CanCollide, p.CanTouch, p.CanQuery = name, size, cf, true, false, false, false
        p.Material, p.Color, p.CastShadow, p.Parent = material or Enum.Material.Neon, color, false, parent
        return p
    end
    local BODY_COLOR, HEAD_COLOR, MINT_EDGE = Color3.fromRGB(104, 122, 140), Color3.fromRGB(206, 182, 156), Color3.fromRGB(90, 255, 70)
    local PAPER_DIM = Color3.fromRGB(150, 166, 180)
    local function mannequin(base, model)
        local parts = {}
        local function limb(name, size, x, y) parts[name] = block(name, size, base * CFrame.new(x, y, 0), name == "Head" and HEAD_COLOR or BODY_COLOR, nil, model) end
        limb("Head", Vector3.new(1.2, 1.2, 1.2), 0, 5.5)
        limb("UpperTorso", Vector3.new(2, 2, 1), 0, 4)
        limb("LowerTorso", Vector3.new(1.6, 0.5, 0.9), 0, 2.85)
        for _, side in { "Left", "Right" } do
            local s = side == "Left" and -1 or 1
            limb(side .. "UpperArm", Vector3.new(0.65, 1.7, 0.65), s * 1.45, 4.2)
            limb(side .. "LowerArm", Vector3.new(0.6, 1, 0.6), s * 1.45, 2.85)
            limb(side .. "UpperLeg", Vector3.new(0.7, 1.9, 0.75), s * 0.5, 1.55)
            limb(side .. "LowerLeg", Vector3.new(0.65, 1.2, 0.7), s * 0.5, 0.35)
        end
        return parts
    end
    local function destroyLab()
        lab.open = false
        pace.k = 1
        for _, w in lab.name do D.hide(w) end
        for _, w in lab.sub do D.hide(w) end
        if lab.folder then lab.folder:Destroy() end
        lab.folder, lab.stations, lab.simRows = nil, {}, {}
    end

    local ROW_X = { { -10.75, -6.45, -2.15, 2.15, 6.45, 10.75 }, { -8.6, -4.3, 0, 4.3, 8.6 } }
    local STATIONS = {
        { row = 1, kind = "mp", name = "SERVER MUZZLE", note = "idle / direct / peek" },
        { row = 1, kind = "trace", name = "TRACER", note = "lightning" },
        { row = 1, kind = "hit", v = "SHARDS", name = "HIT SHARDS" },
        { row = 1, kind = "hit", v = "BOLT", name = "HIT BOLT" },
        { row = 1, kind = "hit", v = "SPLINTER", name = "HIT SPLINTER" },
        { row = 1, kind = "hit", v = "CROSS", name = "HIT CROSS" },
        { row = 2, kind = "esp", fx = "STRICT", name = "ESP STRICT" },
        { row = 2, kind = "esp", fx = "GLOW", name = "ESP GLOW" },
        { row = 2, kind = "esp", fx = "TAPER", name = "ESP TAPER" },
        { row = 2, kind = "esp", fx = "BASE", name = "ESP BASE" },
        { row = 2, kind = "esp", fx = "DASH", name = "ESP DASH" },
    }
    local function findSpot(actor, look, filter, eye)
        local rp = RaycastParams.new()
        rp.FilterType, rp.FilterDescendantsInstances = Enum.RaycastFilterType.Exclude, filter
        local op = OverlapParams.new()
        op.FilterType, op.FilterDescendantsInstances = Enum.RaycastFilterType.Exclude, filter
        local sights = {}
        for row, xs in ROW_X do
            for _, x in xs do sights[#sights + 1] = Vector3.new(x, 5.5, row == 1 and 0 or -11) end
        end
        local full = 10 + #sights
        local best, bestScore
        for _, dist in { 19, 16, 13, 10 } do
            for _, deg in { 0, 20, -20, 40, -40 } do
                local dir = CFrame.Angles(0, rad(deg), 0):VectorToWorldSpace(look)
                local spot = actor.Position + dir * dist
                local hit = Workspace:Raycast(spot + Vector3.new(0, 6, 0), Vector3.new(0, -40, 0), rp)
                if hit and hit.Normal.Y > 0.9 then
                    local frame = CFrame.lookAt(Vector3.new(spot.X, hit.Position.Y, spot.Z), Vector3.new(spot.X, hit.Position.Y, spot.Z) + dir)
                    local score = #Workspace:GetPartBoundsInBox(frame * CFrame.new(0, 4.6, -6.5), Vector3.new(27, 8, 21), op) == 0 and 10 or 0
                    for _, p in sights do
                        local target = frame:PointToWorldSpace(p)
                        if not Workspace:Raycast(eye, target - eye, rp) then score += 1 end
                    end
                    if score == full then return frame, true, score, full end
                    if not bestScore or score > bestScore then best, bestScore = frame, score end
                end
            end
        end
        return best, false, bestScore, full
    end
    local function buildLab(demo)
        local actor = core.Actors:GetLocal()
        if not actor and not demo then warn("[aim] lab needs a spawned character (aim:Lab(true, true) previews it without one)") return false end
        destroyLab()
        core.View.Update()
        local eye, look = core.View.Basis()
        if not look then warn("[aim] lab: camera is not ready") return false end
        local flatLook = Vector3.new(look.X, 0, look.Z)
        flatLook = flatLook.Magnitude > 0.01 and flatLook.Unit or Vector3.zAxis
        local frame
        if demo then
            local at = eye + flatLook * 22 - Vector3.new(0, 3.8, 0)
            frame = CFrame.lookAt(at, at + flatLook)
        else
            local free, score, full
            frame, free, score, full = findSpot(actor, flatLook, { Workspace.CurrentCamera, actor.Character }, eye)
            if not frame or score < full * 0.6 then
                local at = eye + flatLook * 22 - Vector3.new(0, 3.8, 0)
                frame = CFrame.lookAt(at, at + flatLook)
                warn(("[aim] lab: no open floor here (best spot %s/%s), built floating in front of you"):format(tostring(score), tostring(full)))
            elseif not free then
                warn((" [aim] lab: no perfect spot (score %d/%d: map geometry is in the box or in the line of sight). Built at the best one; turn toward open ground and press L twice for a cleaner view"):format(score, full))
            end
        end
        local folder = Instance.new("Folder")
        folder.Name = "BRM5_AimLab_LOCAL"
        folder.Parent = Workspace
        lab.folder, lab.stations, lab.simRows = folder, {}, {}
        local function pad(f, w, d)
            block("Pad", Vector3.new(w, 0.3, d), f * CFrame.new(0, 0.05, 0), Color3.fromRGB(20, 24, 30), Enum.Material.SmoothPlastic, folder)
            for _, e in { { 0, d / 2 - 0.1, w, 0.1 }, { 0, -d / 2 + 0.1, w, 0.1 }, { w / 2 - 0.1, 0, 0.1, d }, { -w / 2 + 0.1, 0, 0.1, d } } do
                block("Edge", Vector3.new(e[3], 0.12, e[4]), f * CFrame.new(e[1], 0.22, e[2]), MINT_EDGE, nil, folder)
            end
        end
        pad(frame, 26, 7)
        pad(frame * CFrame.new(0, 0, -11), 26, 7)
        local count = { 0, 0 }
        for idx, def in STATIONS do
            count[def.row] += 1
            local base = frame * CFrame.new(ROW_X[def.row][count[def.row]], 0.2, def.row == 1 and 0 or -11)
            local model = Instance.new("Model")
            model.Name = def.name
            model.Parent = folder
            local parts = mannequin(base, model)
            lab.stations[idx] = { def = def, base = base, head = parts.Head, chest = parts.UpperTorso }
            for _, set in { lab.name, lab.sub } do
                set[idx] = set[idx] or D.newText(230000 + idx)
                set[idx].raw.Center = true
            end
        end
        lab.t0, lab.open = clock(), true
        return true
    end

    local ANIM_CYCLE = 3.4
    local function pushHit(pos, at, head, v)
        hitCursor = hitCursor % 8 + 1
        hits[hitCursor] = { pos = pos, at = at, head = head, v = v, seed = math.random() * 50 }
    end
    local function fireTrace(st, muzzle, now)
        local target = st.chest.Position
        lab.simRows[#lab.simRows + 1] = { from = muzzle, born = now, pos = target, flightT = 0.05, landedAt = now + 0.05 }
        pushHit(target, now + 0.05, false)
    end
    local function drawLab(vp, now)
        local _, camLook, camRight, camUp = core.View.Basis()
        local handler = core.Inventory:GetFirearm()
        local mcf = handler and originalMuzzle(handler)
        local muzzle = traceOrigin(mcf and mcf.Position)
        local clock = lab.hold or (now - lab.t0)
        for i, st in lab.stations do
            local def = st.def
            local sub = def.note or ""
            local live = (def.v and def.v == cfg.Hit) or (def.fx and def.fx == cfg.TargetFx)
            if def.kind == "esp" then sub = ANIM_NAMES[floor(clock / ANIM_CYCLE) % 3 + 1]
            elseif def.kind == "hit" then sub = (floor(clock / 2.6) % 2 == 1) and "HEAD" or "CHEST" end
            local lx, ly, lz = project(st.base:PointToWorldSpace(Vector3.new(0, 0.1, 3.4)))
            if lz > 0.1 then
                D.text(lab.name[i], def.name .. (live and "  [LIVE]" or ""), lx, ly, PAPER, 1, 14)
                D.text(lab.sub[i], sub, lx, ly + 16, PAPER_DIM, 1, 13)
            else D.hide(lab.name[i]) D.hide(lab.sub[i]) end
            if def.kind == "mp" then
                local cyc = clock % 9
                local phase = floor(cyc / 3)
                local ph = cyc - phase * 3
                local head = st.head.Position
                if phase == 0 then
                    muzzleLens(muzzle, nil, camLook, now)
                elseif ph >= 0.2 and ph < 2.8 then
                    if phase == 2 then portal(muzzle, muzzle + camRight * 2 + camUp * 0.7, head, now, ph - 0.2)
                    else muzzleLens(muzzle, head, camLook, now) end
                    drawTarget(head, phase == 2 and PEEK_COL or TIER_PLAYER, now, 1, true)
                end
            elseif def.kind == "trace" then
                local idx = floor(clock / 3)
                if st.idx ~= idx then st.idx = idx fireTrace(st, muzzle, now) end
            elseif def.kind == "hit" then
                local idx = floor(clock / 2.6)
                if st.idx ~= idx then
                    st.idx = idx
                    local head = idx % 2 == 1
                    pushHit((head and st.head or st.chest).Position, now, head, def.v)
                end
            else
                local cyc = clock % ANIM_CYCLE
                local kind = ANIM_NAMES[floor(clock / ANIM_CYCLE) % 3 + 1]
                local raw = st.chest.Position + Vector3.new(0, 0.5, 0)
                if cyc < APPEAR then drawTarget(raw, TIER_PLAYER, now, cyc / APPEAR, true, def.fx, kind)
                elseif cyc < 2.4 then drawTarget(raw, TIER_PLAYER, now, 1, true, def.fx, kind)
                elseif cyc < 2.4 + OUT then drawTarget(raw, TIER_PLAYER, now, (cyc - 2.4) / OUT, false, def.fx, kind) end
            end
        end
        local rows = lab.simRows
        for i = #rows, 1, -1 do
            local row = rows[i]
            if now - row.landedAt > cfg.TracerFade + 0.05 then table.remove(rows, i)
            else drawShot(row, row.from:Lerp(row.pos, clamp((now - row.born) / row.flightT, 0, 1)), now) end
        end
    end

    local function render()
        local vp, fov = core.View.Update()
        if not vp then return end
        PXK = vp.Y * 0.5 / tan(rad(fov * 0.5))
        local now = clock()
        local localActor = core.Actors:GetLocal()
        local handler = core.Inventory:GetFirearm()
        local active = cfg.Enabled and localActor and core.Actors:IsAlive(localActor) and handler ~= nil
        if lab.open then drawLab(vp, now) end
        if cfg.Bolt then drawRounds(now) end
        if cfg.Hit ~= "OFF" then drawHits(now) end
        if not active then
            D.hideRing(ring)
            esp.key, esp.out = nil, nil
            return
        end
        local radius = ringRadius(vp, fov)
        local due = now - lastScan >= 0.05
        local cf = (due or selected or cfg.Muzzle == "ALWAYS") and originalMuzzle(handler) or nil
        if cf and due then
            lastScan = now
            combat:Refresh()
            measuredScan(cf.Position, now, vp, radius)
        end
        if cfg.Ring then D.ring(ring, vp.X * 0.5, vp.Y * 0.5, radius, PAPER, 1, 0.65) else D.hideRing(ring) end
        drawMarker(now, cf)
    end
    scope:Defer(function() destroyLab() D.removeAll() end)
    scope:Connect(RunService.RenderStepped, function()
        local t0 = os.clock()
        render()
        stats.penLines, stats.penQuads, stats.penTris, stats.penTop = lu, qu, tu, tlu + ttu
        finishPens()
        local ms = (os.clock() - t0) * 1000
        stats.frames += 1
        stats.renderMs += ms
        if ms > stats.renderWorstMs then stats.renderWorstMs = ms end
    end)
    scope:Connect(UserInputService.InputBegan, function(input, processed)
        if not processed and not UserInputService:GetFocusedTextBox() and input.KeyCode == cfg.LabKey then
            if lab.open then destroyLab() else buildLab() end
        end
    end)

    local api = {}
    function api:Stop() scope:Destroy() end
    function api:Config() return cfg end
    function api:Stats()
        local s = table.clone(stats)
        s.state, s.lab = stateName, lab.open
        s.scanAvgMs = s.scans > 0 and s.scanMs / s.scans or 0
        s.renderAvgMs = s.frames > 0 and s.renderMs / s.frames or 0
        s.drawings = D.count()
        return s
    end
    function api:Combat() return combat end
    function api:Shots() return log end
    function api:Target() return selected, selPart, selPoint end
    function api:Look(key, value)
        local lists = { Hit = HIT_NAMES, TargetFx = FX_NAMES, TargetAnim = ANIM_NAMES, Muzzle = MUZZLE_NAMES }
        if key ~= nil then
            assert(lists[key], "unknown look key " .. tostring(key))
            assert(table.find(lists[key], value), "unknown value " .. tostring(value))
            cfg[key] = value
        end
        return cfg.Hit, cfg.TargetFx, cfg.TargetAnim, cfg.Muzzle
    end
    function api:Lab(on, demo)
        if on == nil then on = not lab.open end
        if on then return lab.open or buildLab(demo) end
        destroyLab()
        return false
    end
    function api:LabHold(seconds) lab.hold = seconds end
    function api:LabSpeed(k)
        pace.v0, pace.r0, pace.k = clock(), os.clock(), clamp(k or 1, 0.05, 1)
        return pace.k
    end
    function api:DryRun()
        local h = core.Inventory:GetFirearm()
        if not h then return nil, "not_firearm" end
        local cf = originalMuzzle(h)
        if not cf then return nil, "no_muzzle" end
        local result = solve(h, cf.Position)
        return result, stats.lastReason
    end
    return api
end

-- ── Syllinse loader integration (start / buildUI) ─────────────────────────────────────────────────────
-- Shared state comes from library.lua (module #1) as getgenv().__nxLoader.
local M = { Defaults = defaults }

function M.start()
    local nx = getgenv().__nxLoader
    nx.whenReady(function() nx.aim = factory(nx.core, { Config = nx.seeds.aim }) end)
end

-- enum looks go through Look(); everything else is a live config leaf
local LOOK = { Hit = true, TargetFx = true, TargetAnim = true, Muzzle = true }

function M.buildUI(ctx)
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        local function setter(path, value)
            if LOOK[path] then nx.aim:Look(path, value) else nx.aim:Config()[path] = value end
        end
        local H = nx.ui(ctx, "aim", function() return nx.aim:Config() end, setter)

        local s = H.card("Combat", "Silent Aim")
        H.main(s, "Enabled")
        H.number(s, "FOV (degrees)", "Fov", { positive = true })
        H.number(s, "Max Distance", "Distance", { min = 0 })
        H.advanced(s, "silent", function()
            H.head(s, "Body Multipoint")
            H.number(s, "Ray Budget", "ResolveBudget", { min = 1, integer = true })
        end)

        s = H.card("Combat", "Origin Multipoint", "Moves the shot origin around cover so a hidden target can still be hit. Client route only: server acceptance is unproven.")
        H.main(s, "OriginMultiPoint")
        H.number(s, "Max Offset", "OriginMax", { min = 0 })
        H.advanced(s, "origin", function()
            H.number(s, "Ray Budget", "PeekBudget", { min = 1, integer = true })
            H.number(s, "Retry Cooldown (s)", "CoverCoast", { min = 0 }, "Wait after a failed search before searching again. 0 = always search.")
        end)

        s = H.card("Combat", "FOV Circle")
        H.main(s, "Ring")

        s = H.card("Combat", "Target Marker")
        H.main(s, "Marker")
        H.choice(s, "Frame Style", "TargetFx", { "STRICT", "BASE", "GLOW", "TAPER", "DASH" })
        H.choice(s, "Animation", "TargetAnim", { "SLIDE", "DRAW", "GLITCH" })

        s = H.card("Combat", "Bullet Tracers")
        H.main(s, "Bolt")
        H.number(s, "Fade Time (s)", "TracerFade", { positive = true })

        s = H.card("Combat", "Hit Markers", "Shown for hits the client saw land, not a damage confirmation.")
        H.choice(s, "Style", "Hit", { "CROSS", "SHARDS", "BOLT", "SPLINTER", "OFF" })

        s = H.card("Combat", "Muzzle Visual")
        H.choice(s, "Mode", "Muzzle", { "ALWAYS", "PEEK", "OFF" }, "PEEK = only while an offset origin is used.")
        H.slider(s, "Opacity", "MuzzleAlpha", 0, 1, 2)
        H.advanced(s, "muzzle", function()
            H.slider(s, "Lens Brightness", "MuzzleDim", 0, 1, 2)
            H.number(s, "Portal Size (px)", "PortalSize", { positive = true })
            H.number(s, "Front Edge Brightness", "CubeFront", { min = 0 })
            H.number(s, "Back Edge Brightness", "CubeBack", { min = 0 })
        end)

        -- built last so the preview sits at the bottom of the Combat tab
        nx.late[#nx.late + 1] = function()
            local keyCodes = {}
            for _, key in Enum.KeyCode:GetEnumItems() do keyCodes[key.Name] = key end
            local p = H.card("Combat", "Local Preview", "Shows the Silent Aim visuals on a test scene. Local only, nothing is sent.")
            H.button(p, "Open Preview", function() nx.aim:Lab(true, true) end)
            H.button(p, "Close Preview", function() nx.aim:Lab(false) end)
            local speed = p:Slider({ Name = "Preview Speed", Default = 1, Minimum = 0.05, Maximum = 1, Precision = 2,
                Callback = function(v) if not nx.stopped then nx.aim:LabSpeed(v) end end })
            speed.IgnoreConfig = true
            H.input(p, "Preview Key", "LabKey", function(raw)
                local key = keyCodes[raw]
                if not key or raw == "RightShift" or raw == "RightControl" then return nil, "Use an Enum.KeyCode name; RightShift / RightControl are reserved" end
                return key
            end, function(v) return v.Name end)
        end
        H.finish()
    end)
end

return setmetatable(M, { __call = function(_, ...) return factory(...) end })
