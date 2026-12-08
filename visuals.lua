local function defaults()
    return {
        Enabled = true,
        Brightness = false,
        Exposure = false,
        Ambient = false,
        Time = false,
        NoFog = false,
        FovOffset = 0,
        Arms = false,
        ArmColor = Color3.fromRGB(0, 200, 255),
        ArmMaterial = "ForceField",
        ArmTransparency = 0,
        ArmGradient = false,
        Gun = false,
        GunColor = Color3.fromRGB(0, 170, 255),
        GunMaterial = "ForceField",
        GunGradient = false,
        GunTP = true,
        Body = false,
        BodyColor = Color3.fromRGB(120, 200, 255),
        BodyMaterial = "ForceField",
        BodyTransparency = 0,
        BodyGradient = false,
        GradientA = Color3.fromRGB(190, 150, 255),
        GradientB = Color3.fromRGB(120, 210, 255),
        GradientSpeed = 0.35,
        GradientSpread = 0.6,
        GradientRate = 30,
        StripTextures = true,
    }
end

local function factory(core, opts)
    opts = opts or {}
    local cfg = defaults()
    for k, v in opts.Config or {} do cfg[k] = v end

    local RunService, Lighting = game:GetService("RunService"), game:GetService("Lighting")
    local scope = core:NewScope("visuals")
    local pp = core.Modules:Need("PostProcessingService")
    local env = core.Modules:Need("EnvironmentService")
    local vs = core.Modules:Need("ViewmodelService")
    local vmClass = core.Modules:Need("ViewmodelClass")
    local actorClass = core.Modules:Need("ActorClass")

    local KINDS = {
        Enabled = "boolean",
        Brightness = "numfalse",
        Exposure = "numfalse",
        Ambient = "colorfalse",
        Time = "numfalse",
        NoFog = "boolean",
        FovOffset = "number",
        Arms = "boolean",
        ArmColor = "color",
        ArmMaterial = "material",
        ArmTransparency = "number",
        ArmGradient = "boolean",
        Gun = "boolean",
        GunColor = "color",
        GunMaterial = "material",
        GunGradient = "boolean",
        GunTP = "boolean",
        Body = "boolean",
        BodyColor = "color",
        BodyMaterial = "material",
        BodyTransparency = "number",
        BodyGradient = "boolean",
        GradientA = "color",
        GradientB = "color",
        GradientSpeed = "number",
        GradientSpread = "number",
        GradientRate = "number",
        StripTextures = "boolean",
    }
    local ARM_FIELDS = { "_leftArm", "_rightArm", "_leftSleeve", "_rightSleeve", "_leftGlove", "_rightGlove", "_wrist" }
    local OPAQUE = 0.99
    local TAU = math.pi * 2
    local ATTR_C, ATTR_M, ATTR_T, ATTR_X = "nxc", "nxm", "nxt", "nxx"
    local GUN_SKIP_MATERIAL = { [Enum.Material.Neon] = true, [Enum.Material.Glass] = true, [Enum.Material.ForceField] = true }
    local GUN_SKIP_NAME = { glass = true, lens = true, reticle = true, laser = true, flash = true, strobe = true }

    local stats = { steps = 0, stepMs = 0, stepWorstMs = 0, paints = 0, hooks = 0, overrides = 0, layerSwaps = 0, rebinds = 0 }
    local held = { bright = nil, exposure = nil }
    local ownAmbient, ownZoom
    local override = {
        ShowUnderWater = true,
        LunarPhase = 1,
        CloudDensity = 0.7,
        CloudCover = 0.5,
        ClockTime = 12,
        FogDensity = 0,
        RainDensity = 0,
    }
    local overrideOn, overrideNoColors = false, false
    local gradientNext = 0
    local attrDirty = true
    local LIGHTING_ATTRS = { "ClockTime", "LunarPhase", "CloudDensity", "CloudCover", "FogDensity", "RainDensity", "Skybox" }

    local function wants(key)
        if not cfg.Enabled then return key == "FovOffset" and 0 or false end
        return cfg[key]
    end

    local function gradient(index, now)
        local phase = now * cfg.GradientSpeed * TAU + index * cfg.GradientSpread
        return cfg.GradientA:Lerp(cfg.GradientB, (math.sin(phase) + 1) * 0.5)
    end

    local function gunSkip(part, material)
        if GUN_SKIP_MATERIAL[material] then return true end
        if GUN_SKIP_NAME[string.lower(part.Name)] then return true end
        for _, child in part:GetChildren() do
            if child:IsA("Light") or child:IsA("SurfaceGui") or child:IsA("Beam") or child:IsA("ParticleEmitter") then return true end
        end
        return false
    end

    local function bodySkip(part, _, transparency)
        if transparency >= OPAQUE then return "hidden" end
        local model = part:FindFirstAncestorOfClass("Model")
        return model == nil or model:FindFirstChildOfClass("Humanoid") == nil
    end

    local function newSkin(prefix, skip, withAlpha)
        local colorKey, materialKey, alphaKey, gradKey = prefix .. "Color", prefix .. "Material", prefix .. "Transparency", prefix .. "Gradient"
        local seen = setmetatable({}, { __mode = "k" })
        local ignored = setmetatable({}, { __mode = "k" })
        local counter = 0
        local live = {}
        local skin = {}
        local holder = Instance.new("Folder")
        local stripped = {}

        local function strip(part)
            if not cfg.StripTextures then return end
            for _, child in part:GetChildren() do
                if child:IsA("SurfaceAppearance") then
                    local conn
                    conn = part.Destroying:Connect(function()
                        conn:Disconnect()
                        stripped[child] = nil
                        child:Destroy()
                    end)
                    stripped[child] = { part = part, conn = conn }
                    child.Parent = holder
                end
            end
        end

        local function unstrip()
            for sa, e in stripped do
                e.conn:Disconnect()
                if sa.Parent == holder then sa.Parent = e.part end
            end
            table.clear(stripped)
        end

        function skin.paint(part)
            if ignored[part] then return end
            local o = seen[part]
            if not o then
                local color, material, alpha = part.Color, part.Material, part.Transparency
                local texture = part:IsA("MeshPart") and part.TextureID or nil
                local savedColor = part:GetAttribute(ATTR_C)
                if savedColor ~= nil then
                    color, material, alpha = savedColor, Enum.Material[part:GetAttribute(ATTR_M)], part:GetAttribute(ATTR_T)
                    texture = part:GetAttribute(ATTR_X) or texture
                end
                local verdict = skip and skip(part, material, alpha)
                if verdict then
                    if verdict ~= "hidden" then ignored[part] = true end
                    return
                end
                counter += 1
                o = { color, material, alpha, nil, nil, nil, counter, false, texture }
                seen[part] = o
                part:SetAttribute(ATTR_C, color)
                part:SetAttribute(ATTR_M, material.Name)
                part:SetAttribute(ATTR_T, alpha)
                part:SetAttribute(ATTR_X, texture)
            end
            if o[9] and o[9] ~= "" then part.TextureID = "" end
            local color = cfg[gradKey] and gradient(o[7], os.clock()) or cfg[colorKey]
            local material = Enum.Material[cfg[materialKey]]
            part.Color = color
            part.Material = material
            o[4], o[5] = part.Color, material
            if withAlpha then
                part.Transparency = cfg[alphaKey]
                o[6] = part.Transparency
            end
            strip(part)
            if not o[8] then
                o[8] = true
                live[#live + 1] = part
            end
            stats.paints += 1
        end

        function skin.clearLive()
            for i = 1, #live do
                local o = seen[live[i]]
                if o then o[8] = false end
            end
            table.clear(live)
        end

        function skin.late(sa)
            local part = sa.Parent
            if part and seen[part] then strip(part) end
        end

        function skin.sync()
            if cfg.StripTextures then
                for part in seen do strip(part) end
            else
                unstrip()
            end
        end

        function skin.stripped()
            local n = 0
            for _ in stripped do n += 1 end
            return n
        end

        function skin.tree(root)
            if typeof(root) ~= "Instance" then return end
            if root:IsA("BasePart") then skin.paint(root) end
            for _, d in root:GetDescendants() do
                if d:IsA("BasePart") then skin.paint(d) end
            end
        end

        function skin.shimmer(now)
            for i = 1, #live do
                local part = live[i]
                local o = seen[part]
                if o and o[4] ~= nil then
                    part.Color = gradient(o[7], now)
                    o[4] = part.Color
                end
            end
        end

        function skin.restore()
            unstrip()
            for part, o in seen do
                if o[4] ~= nil and part.Color == o[4] then part.Color = o[1] end
                if o[5] ~= nil and part.Material == o[5] then part.Material = o[2] end
                if o[6] ~= nil and part.Transparency == o[6] then part.Transparency = o[3] end
                if o[9] and o[9] ~= "" and part.TextureID == "" then part.TextureID = o[9] end
                part:SetAttribute(ATTR_C, nil)
                part:SetAttribute(ATTR_M, nil)
                part:SetAttribute(ATTR_T, nil)
                part:SetAttribute(ATTR_X, nil)
            end
            table.clear(seen)
            table.clear(live)
        end

        function skin.count()
            local n = 0
            for _ in seen do n += 1 end
            return n
        end

        return skin
    end

    local arms = newSkin("Arm", nil, true)
    local gun = newSkin("Gun", gunSkip, false)
    local gunTP = newSkin("Gun", gunSkip, false)
    local body = newSkin("Body", bodySkip, true)
    local skins = { gun = gun, gunTP = gunTP, body = body }
    local bound, conns = { gun = nil, gunTP = nil, body = nil }, { gun = nil, gunTP = nil, body = nil }

    local function unbind(slot)
        if skins[slot] then skins[slot].clearLive() end
        local c = conns[slot]
        if c then
            c:Disconnect()
            conns[slot] = nil
        end
        bound[slot] = nil
    end

    local function bind(slot, root)
        unbind(slot)
        if typeof(root) ~= "Instance" then return end
        local skin = skins[slot]
        bound[slot] = root
        stats.rebinds += 1
        skin.tree(root)
        conns[slot] = root.DescendantAdded:Connect(function(d)
            if d:IsA("BasePart") then
                skin.paint(d)
            elseif d:IsA("SurfaceAppearance") then
                task.defer(skin.late, d)
            end
        end)
    end

    local function isLocalViewmodel(vm)
        local actor = vm.Actor
        return actor ~= nil and actor.IsLocalPlayer == true
    end

    local function paintArms(vm)
        if not wants("Arms") or not isLocalViewmodel(vm) then return end
        arms.clearLive()
        for _, field in ARM_FIELDS do
            local part = rawget(vm, field)
            if part then arms.paint(part) end
        end
    end

    local function bindGun(vm)
        if bound.gun ~= vm.CurrentModel then bind("gun", vm.CurrentModel) end
        if wants("GunTP") then
            local tp = rawget(vm, "_tpModel")
            if bound.gunTP ~= tp then bind("gunTP", tp) end
        else
            unbind("gunTP")
            gunTP.restore()
        end
    end

    local function setLayer(slot, add, size)
        local current = held[slot]
        if current and current.size == size then return end
        if current then
            current.handle.Destroy()
            held[slot] = nil
        end
        if size then
            held[slot] = { size = size, handle = add({ Size = size }, -1) }
            stats.layerSwaps += 1
        end
    end

    local function syncOverride()
        attrDirty = false
        local attr = Lighting.GetAttribute
        override.ClockTime = wants("Time") or attr(Lighting, "ClockTime") or Lighting.ClockTime
        override.LunarPhase = attr(Lighting, "LunarPhase") or 1
        override.CloudDensity = attr(Lighting, "CloudDensity") or 0.7
        override.CloudCover = attr(Lighting, "CloudCover") or 0.5
        override.FogDensity = attr(Lighting, "FogDensity") or 0
        override.RainDensity = attr(Lighting, "RainDensity") or 0
        override.Skybox = attr(Lighting, "Skybox")
    end

    local function refresh()
        setLayer("bright", function(...) return pp:AddBrightness(...) end, wants("Brightness") or nil)
        setLayer("exposure", function(...) return pp:AddExposure(...) end, wants("Exposure") or nil)

        local wantOverride = wants("Time") ~= false or wants("NoFog")
        local current = rawget(env, "_weatherOverride")
        if wantOverride then
            if current == nil or current == override then
                syncOverride()
                local noColors = wants("NoFog")
                if not overrideOn or overrideNoColors ~= noColors or current == nil then
                    override.NoColors = noColors or nil
                    env:SetOverride(override)
                    overrideOn, overrideNoColors = true, noColors
                    stats.overrides += 1
                end
            end
        elseif overrideOn then
            if current == override then env:SetOverride() end
            overrideOn, overrideNoColors = false, false
        end

        local vm = vs.Viewmodel
        local mine = vm ~= nil and isLocalViewmodel(vm)
        if wants("Arms") then
            if mine then paintArms(vm) end
        else
            arms.restore()
        end
        if wants("Gun") then
            if mine then bindGun(vm) end
        else
            unbind("gun")
            unbind("gunTP")
            gun.restore()
            gunTP.restore()
        end
        if wants("Body") then
            local actor = core.Actors:GetLocal()
            if actor and bound.body ~= actor.Character then bind("body", actor.Character) end
        else
            unbind("body")
            body.restore()
        end
    end

    local function idle()
        if ownAmbient ~= nil or ownZoom ~= nil then return false end
        if not cfg.Enabled then return true end
        return not (cfg.Ambient or cfg.FovOffset ~= 0 or cfg.Body or cfg.Time or cfg.NoFog
            or (cfg.Arms and cfg.ArmGradient) or (cfg.Gun and cfg.GunGradient))
    end

    local function step()
        if idle() then return end
        local t0 = os.clock()
        local ambient = wants("Ambient")
        if ambient then
            if pp.Ambient == nil or (pp.Ambient == ownAmbient and ambient ~= ownAmbient) then
                pp.Ambient = ambient
                ownAmbient = ambient
            end
        elseif ownAmbient ~= nil then
            if pp.Ambient == ownAmbient then pp.Ambient = nil end
            ownAmbient = nil
        end

        local actor = core.Actors:GetLocal()
        if actor then
            local zoom = -wants("FovOffset")
            if zoom ~= 0 then
                local now = actor.CameraZoom
                if now == nil or now == ownZoom then
                    actor.CameraZoom = zoom
                    ownZoom = zoom
                end
            elseif ownZoom ~= nil then
                if actor.CameraZoom == ownZoom then actor.CameraZoom = nil end
                ownZoom = nil
            end
            if wants("Body") and bound.body ~= actor.Character then bind("body", actor.Character) end
        end

        if wants("Time") ~= false or wants("NoFog") then
            local current = rawget(env, "_weatherOverride")
            if overrideOn and current ~= override then overrideOn = false end
            if not overrideOn and current == nil then
                refresh()
            elseif overrideOn and attrDirty then
                syncOverride()
            end
        end

        if cfg.Enabled and t0 >= gradientNext then
            local armsOn, gunOn, bodyOn = cfg.Arms and cfg.ArmGradient, cfg.Gun and cfg.GunGradient, cfg.Body and cfg.BodyGradient
            if armsOn or gunOn or bodyOn then
                gradientNext = t0 + 1 / math.max(cfg.GradientRate, 1)
                if armsOn then arms.shimmer(t0) end
                if gunOn then
                    gun.shimmer(t0)
                    gunTP.shimmer(t0)
                end
                if bodyOn then body.shimmer(t0) end
            end
        end

        local ms = (os.clock() - t0) * 1000
        stats.steps += 1
        stats.stepMs += ms
        if ms > stats.stepWorstMs then stats.stepWorstMs = ms end
    end

    for _, name in { "_setUniform", "_setGloves", "_setWrist" } do
        local original = rawget(vmClass, name)
        local function tail(self, ...)
            stats.hooks += 1
            paintArms(self)
            return ...
        end
        scope:Patch(vmClass, name, function(self, ...) return tail(self, original(self, ...)) end)
    end

    do
        local original = rawget(vmClass, "SetModel")
        local function tail(self, ...)
            stats.hooks += 1
            if wants("Gun") and isLocalViewmodel(self) then bindGun(self) end
            return ...
        end
        scope:Patch(vmClass, "SetModel", function(self, ...) return tail(self, original(self, ...)) end)
    end

    do
        local original = rawget(actorClass, "_updateSkin")
        local function tail(self, ...)
            if wants("Body") and self.IsLocalPlayer then
                local parts = self.Parts
                local torso = parts and parts.UpperTorso
                if torso then
                    stats.hooks += 1
                    body.paint(torso)
                end
            end
            return ...
        end
        scope:Patch(actorClass, "_updateSkin", function(self, ...) return tail(self, original(self, ...)) end)
    end

    scope:Connect(RunService.RenderStepped, step)
    for _, name in LIGHTING_ATTRS do
        scope:Connect(Lighting:GetAttributeChangedSignal(name), function() attrDirty = true end)
    end

    scope:Defer(function()
        unbind("gun")
        unbind("gunTP")
        unbind("body")
        setLayer("bright", nil, nil)
        setLayer("exposure", nil, nil)
        if ownAmbient ~= nil and pp.Ambient == ownAmbient then pp.Ambient = nil end
        local actor = core.Actors:GetLocal()
        if actor and ownZoom ~= nil and actor.CameraZoom == ownZoom then actor.CameraZoom = nil end
        if overrideOn and rawget(env, "_weatherOverride") == override then env:SetOverride() end
        arms.restore()
        gun.restore()
        gunTP.restore()
        body.restore()
    end)

    local api = {}

    function api:Config() return cfg end

    function api:Set(key, value)
        local kind = KINDS[key]
        assert(kind, "unknown key " .. tostring(key))
        if kind == "boolean" then assert(type(value) == "boolean", key .. " needs boolean")
        elseif kind == "number" then assert(type(value) == "number", key .. " needs number")
        elseif kind == "numfalse" then assert(value == false or type(value) == "number", key .. " needs number or false")
        elseif kind == "color" then assert(typeof(value) == "Color3", key .. " needs Color3")
        elseif kind == "colorfalse" then assert(value == false or typeof(value) == "Color3", key .. " needs Color3 or false")
        elseif kind == "material" then assert(type(value) == "string" and Enum.Material[value], key .. " needs Enum.Material name") end
        cfg[key] = value
        refresh()
        if key == "StripTextures" then
            arms.sync()
            gun.sync()
            gunTP.sync()
            body.sync()
        elseif key:sub(1, 3) == "Arm" then
            local vm = vs.Viewmodel
            if vm then paintArms(vm) end
        elseif key:sub(1, 3) == "Gun" then
            if bound.gun then gun.tree(bound.gun) end
            if bound.gunTP then gunTP.tree(bound.gunTP) end
        elseif key:sub(1, 4) == "Body" and bound.body then
            body.tree(bound.body)
        end
    end

    function api:Fullbright(on)
        cfg.Brightness = on and 3 or false
        cfg.Ambient = on and Color3.fromRGB(215, 215, 215) or false
        refresh()
    end

    function api:Refresh() refresh() end

    function api:Stats()
        local connections = 0
        for _, c in conns do
            if c then connections += 1 end
        end
        return {
            steps = stats.steps,
            stepAvgUs = stats.steps > 0 and stats.stepMs / stats.steps * 1000 or 0,
            stepWorstUs = stats.stepWorstMs * 1000,
            paints = stats.paints,
            hooks = stats.hooks,
            overrides = stats.overrides,
            layerSwaps = stats.layerSwaps,
            rebinds = stats.rebinds,
            overrideOn = overrideOn,
            layers = { bright = held.bright and held.bright.size, exposure = held.exposure and held.exposure.size },
            ownAmbient = ownAmbient ~= nil,
            ownZoom = ownZoom,
            tracked = { arms = arms.count(), gun = gun.count(), gunTP = gunTP.count(), body = body.count() },
            stripped = { arms = arms.stripped(), gun = gun.stripped(), gunTP = gunTP.stripped(), body = body.stripped() },
            connections = connections,
        }
    end

    function api:Stop() scope:Destroy() end

    refresh()
    return api
end

local M = { Defaults = defaults }

function M.start()
    local nx = getgenv().__nxLoader
    nx.whenReady(function() nx.vis = factory(nx.core, { Config = nx.seeds.vis }) end)
end

function M.buildUI(ctx)
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        local H = nx.ui(ctx, "vis", function() return nx.vis:Config() end, function(path, value) nx.vis:Set(path, value) end)
        local materials = H.materials()

        local s = H.card("Misc", "World")
        H.override(s, "Clock Time", "Time", 12, { switch = "Enabled", lo = 0, hi = 24, prec = 1 }, "Locks the time of day to this hour.")
        H.head(s, "Fog")
        H.toggle(s, "Remove Fog", "NoFog", "Clears fog and haze at any distance.")

        s = H.card("Misc", false)
        H.head(s, "Brightness", true)
        H.override(s, "Level", "Brightness", 3, { switch = "Enabled", lo = 0, hi = 10, prec = 2 }, "Raises the overall picture brightness.")
        H.head(s, "Exposure")
        H.override(s, "Level", "Exposure", 0, { switch = "Enabled", lo = -3, hi = 3, prec = 2 }, "Camera exposure: lower is darker, higher is brighter.")
        H.head(s, "Ambient Color")
        H.override(s, "Color", "Ambient", Color3.fromRGB(215, 215, 215), { switch = "Enabled", color = true }, "Sets the ambient light color.")

        s = H.card("Visuals", "Arms Chams")
        H.toggle(s, "Enabled", "Arms")
        H.color(s, "Color", "ArmColor")
        H.choice(s, "Material", "ArmMaterial", materials)
        H.slider(s, "Transparency", "ArmTransparency", 0, 1, 2)
        H.toggle(s, "Gradient", "ArmGradient")

        s = H.card("Visuals", "Weapon Chams")
        H.toggle(s, "Enabled", "Gun")
        H.color(s, "Color", "GunColor")
        H.choice(s, "Material", "GunMaterial", materials)
        H.toggle(s, "Gradient", "GunGradient")
        H.toggle(s, "Third Person Model", "GunTP")

        s = H.card("Visuals", "Body Chams")
        H.toggle(s, "Enabled", "Body")
        H.color(s, "Color", "BodyColor")
        H.choice(s, "Material", "BodyMaterial", materials)
        H.slider(s, "Transparency", "BodyTransparency", 0, 1, 2)
        H.toggle(s, "Gradient", "BodyGradient")

        s = H.card("Visuals", "Chams Settings")
        H.toggle(s, "Strip Clothing Textures", "StripTextures", "Needed for Color and Material to show on arms and body.")

        H.head(s, "Gradient")
        H.color(s, "Gradient Color A", "GradientA")
        H.color(s, "Gradient Color B", "GradientB")
        H.slider(s, "Gradient Speed", "GradientSpeed", 0.05, 2, 2)
        H.advanced(s, "gradient", function()
            H.slider(s, "Gradient Spread", "GradientSpread", 0, 2, 2)
            H.slider(s, "Update Rate", "GradientRate", 5, 60, 0, nil, " Hz")
        end)

        s = H.card("Visuals", "FOV Changer", "Positive = wider view.")
        H.override(s, "Offset", "FovOffset", 10, { switch = "Enabled", off = 0, lo = -30, hi = 30 })
        H.finish()
    end)
end

return setmetatable(M, { __call = function(_, ...) return factory(...) end })
