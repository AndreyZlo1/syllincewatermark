local Core = {}
local UNIVERSE_ID = 1054526971
local VERSION = "nextgen-core/0.1.0"

local function defaultRuntime()
    return {
        Game = game,
        GetLoadedModules = getloadedmodules,
        Require = require,
        GetUpvalues = debug.getupvalues,
        Typeof = typeof,
        Warn = warn,
    }
end

local function expect(value, message)
    if not value then error("[BRM5 core] " .. message, 3) end
    return value
end

local function makeModules(rt, rs)
    expect(type(rt.GetLoadedModules) == "function", "getloadedmodules is required")
    local loaded = {}
    local list = rt.GetLoadedModules()
    for _, instance in list do loaded[instance] = true end
    local packages = rs:FindFirstChild("Packages")
    if not packages then return nil, "Packages is not ready" end
    local resolverModule = packages:FindFirstChild("require")
    if not resolverModule then return nil, "Packages.require is missing" end
    if not loaded[resolverModule] then return nil, "game module registry has not initialized" end
    local resolver = rt.Require(resolverModule)
    local registry = expect(type(resolver) == "table" and rawget(resolver, "_modules"), "invalid game registry")
    expect(type(registry) == "table", "invalid registry._modules")
    local cache, api = {}, {}

    local function getInstance(name)
        if name == "Enum" or name == "server" or name == "signal" then
            return packages:FindFirstChild(name)
        end
        return registry[name]
    end

    function api:Get(name)
        expect(type(name) == "string", "module name must be a string")
        if cache[name] ~= nil then return cache[name] end
        local instance = getInstance(name)
        if not instance then return nil, "module_missing:" .. name end
        if not loaded[instance] then return nil, "not_loaded_at_boot:" .. name end
        local value = rt.Require(instance)
        if value == nil then return nil, "nil_export:" .. name end
        cache[name] = value
        return value
    end

    function api:Need(name)
        local value, reason = self:Get(name)
        return expect(value ~= nil and value, reason or ("invalid module:" .. name))
    end

    function api:Has(name)
        local instance = getInstance(name)
        return instance ~= nil and loaded[instance] == true
    end

    function api:CachedCount()
        local count = 0
        for _ in cache do count += 1 end
        return count
    end

    return table.freeze(api)
end

local function findNetwork(rt, replicator)
    expect(type(rt.GetUpvalues) == "function", "debug.getupvalues is required")
    expect(type(replicator.Update) == "function", "ReplicatorService.Update is missing")
    local found
    for _, value in rt.GetUpvalues(replicator.Update) do
        if type(value) == "table" then
            local mt = getmetatable(value)
            if type(mt) == "table"
                and type(rawget(value, "_events")) == "table"
                and type(rawget(value, "_functions")) == "table"
                and type(rawget(value, "_key")) == "table"
                and type(rawget(value, "_code")) == "string"
                and type(mt.FireServer) == "function"
                and type(mt.FireUnreliableServer) == "function"
                and type(mt.InvokeServer) == "function" then
                expect(found == nil or found == value, "ambiguous network upvalues")
                found = value
            end
        end
    end
    return expect(found, "network not found in ReplicatorService.Update; unsupported build")
end

local function makeLifecycle(rt, alive)
    local scopes, owners = {}, setmetatable({}, { __mode = "k" })
    local lifecycle = {}

    function lifecycle:NewScope(name)
        expect(alive(), "core is destroyed")
        expect(type(name) == "string" and name ~= "", "scope needs a name")
        expect(scopes[name] == nil, "duplicate scope:" .. name)
        local stack, destroyed = {}, false
        local scope = {}
        scopes[name] = scope

        function scope:IsAlive() return not destroyed end

        function scope:Defer(cleanup)
            expect(not destroyed, "scope is destroyed:" .. name)
            expect(type(cleanup) == "function", "cleanup must be a function")
            stack[#stack + 1] = cleanup
            return cleanup
        end

        function scope:Connect(signal, callback)
            expect(not destroyed, "scope is destroyed:" .. name)
            expect(type(callback) == "function", "callback must be a function")
            local connection = signal:Connect(callback)
            self:Defer(function() connection:Disconnect() end)
            return connection
        end

        function scope:Patch(holder, key, replacement)
            expect(not destroyed, "scope is destroyed:" .. name)
            expect(type(holder) == "table", "Patch only accepts table slots")
            expect(key ~= nil, "Patch key is nil")
            local slots = owners[holder]
            if not slots then slots = {} owners[holder] = slots end
            expect(slots[key] == nil, "slot already owned:" .. tostring(key))
            expect(not table.isfrozen(holder), "cannot patch a frozen table")
            local previous = rawget(holder, key)
            slots[key] = scope
            rawset(holder, key, replacement)
            self:Defer(function()
                slots[key] = nil
                if rawget(holder, key) == replacement then
                    rawset(holder, key, previous)
                else
                    rt.Warn("[BRM5 core] slot changed by another writer; not overwriting: " .. tostring(key))
                end
            end)
            return previous
        end

        function scope:Destroy()
            if destroyed then return true end
            destroyed = true
            scopes[name] = nil
            local errors = {}
            for i = #stack, 1, -1 do
                local ok, err = pcall(stack[i])
                if not ok then errors[#errors + 1] = tostring(err) end
            end
            table.clear(stack)
            if #errors > 0 then rt.Warn("[BRM5 core] cleanup " .. name .. ": " .. table.concat(errors, "; ")) end
            return #errors == 0, errors
        end

        return table.freeze(scope)
    end

    function lifecycle:Count()
        local count = 0
        for _ in scopes do count += 1 end
        return count
    end

    function lifecycle:Destroy()
        local pending = {}
        for _, scope in scopes do pending[#pending + 1] = scope end
        local success = true
        for _, scope in pending do
            if not scope:Destroy() then success = false end
        end
        return success
    end

    return table.freeze(lifecycle)
end

function Core.bootProbe(runtime)
    local rt = runtime or defaultRuntime()
    expect(rt.Game.GameId == UNIVERSE_ID, "wrong universe (expected BRM5)")
    local rs = rt.Game:GetService("ReplicatedStorage")
    local rf = rt.Game:GetService("ReplicatedFirst")
    local modules
    local names = {
        "ReplicatorService", "ClientService", "InventoryService", "BulletService",
        "FirearmInventory", "MeleeInventory", "ControllerService", "CameraService", "server",
    }
    return function()
        if not modules then
            local reason
            modules, reason = makeModules(rt, rs)
            if not modules then return false, reason end
        end
        for _, name in names do
            local value, reason = modules:Get(name)
            if value == nil then modules = nil return false, reason end
        end
        local rep = modules:Need("ReplicatorService")
        local actor = rep.LocalActor
        if not actor or actor.Alive ~= true then return false, "waiting for deployment" end
        local inventory = modules:Need("InventoryService")
        if inventory._inventory == nil or inventory._localActor ~= actor then return false, "waiting for inventory" end
        expect(type(inventory._inventory) == "table", "InventoryService._inventory is invalid")
        local controller = modules:Need("ControllerService").Controller
        if not controller or actor.Controller ~= controller then return false, "waiting for controller" end
        if not modules:Need("CameraService").Camera then return false, "waiting for camera" end
        local event = modules:Need("BulletService")._bulletEvent
        if not event then return false, "waiting for bullet event" end
        expect(event == rf:FindFirstChild("BulletEvent"), "BulletEvent holder mismatch")
        return true
    end
end

function Core.new(runtime)
    local rt = runtime or defaultRuntime()
    expect(rt.Game.GameId == UNIVERSE_ID, "wrong universe (expected BRM5)")
    expect(type(rt.Require) == "function", "require is required")
    expect(type(rt.Typeof) == "function", "typeof is required")
    expect(type(rt.Warn) == "function", "warn is required")
    local rs = rt.Game:GetService("ReplicatedStorage")
    local rf = rt.Game:GetService("ReplicatedFirst")
    local players = rt.Game:GetService("Players")
    local ws = rt.Game:GetService("Workspace")
    local discovered, discoveryReason = makeModules(rt, rs)
    local modules = expect(discovered, discoveryReason)
    local rep = modules:Need("ReplicatorService")
    local clients = modules:Need("ClientService")
    local inventory = modules:Need("InventoryService")
    local bullets = modules:Need("BulletService")
    local firearmClass = modules:Need("FirearmInventory")
    local meleeClass = modules:Need("MeleeInventory")
    local controllerService = modules:Need("ControllerService")
    local cameraService = modules:Need("CameraService")
    local settings = modules:Need("server")
    expect(type(rep.Actors) == "table", "ReplicatorService.Actors is missing")
    expect(type(clients.Clients) == "table", "ClientService.Clients is missing")
    expect(type(inventory._inventory) == "table", "InventoryService._inventory is missing")
    local network = findNetwork(rt, rep)
    local bulletEvent = expect(bullets._bulletEvent, "BulletService._bulletEvent is not ready")
    expect(bulletEvent == rf:FindFirstChild("BulletEvent"), "BulletEvent holder mismatch")

    local destroyed = false
    local function guard() expect(not destroyed, "core is destroyed") end
    local lifecycle = makeLifecycle(rt, function() return not destroyed end)
    local actors, items, world, net, api = {}, {}, {}, {}, {}

    function actors:GetAll()
        guard()
        return rep.Actors
    end

    function actors:Get(uid) guard() return rep.Actors[uid] end
    function actors:GetLocal() guard() return rep.LocalActor end
    function actors:GetLocalClient() guard() return clients.LocalClient end
    function actors:GetClient(player) guard() return clients.Clients[player] end

    function actors:IsAlive(actor)
        guard()
        if actor == nil or actor.Alive ~= true then return false end
        local health = actor.Health
        if actor.Zombie == true then return health ~= nil and health ~= false end
        return type(health) == "number" and health > 0
    end

    function actors:Hp(actor)
        guard()
        local health = actor and actor.Health
        if type(health) == "number" then return health end
        return nil
    end

    function actors:GetPosition(actor)
        guard()
        if not actor then return nil, "no_actor" end
        local position
        if actor.UseClient then position = actor.Position else position = actor.ServerPosition end
        if rt.Typeof(position) ~= "Vector3" then return nil, "no_actor_position" end
        return position
    end

    function actors:GetPart(actor, name)
        guard()
        if not actor or not actor.Parts then return nil, "no_actor_parts" end
        local part = actor.Parts[name]
        if part == nil then return nil, "part_missing:" .. tostring(name) end
        return part
    end

    function actors:Kind(actor)
        guard()
        if not actor then return "unknown" end
        if actor == rep.LocalActor then return "self" end
        if actor.Owner ~= nil then return "player" end
        if actor.Zombie == true then return "zombie" end
        return "npc"
    end

    function actors:Team(actor)
        guard()
        local kind = self:Kind(actor)
        if kind == "self" then return "self", "local_actor" end
        if kind ~= "player" then return "enemy", kind end
        local pvp = settings.IS_PVP
        if pvp ~= true and pvp ~= false then return "unknown", "pvp_flag_missing" end
        local localClient, client = clients.LocalClient, clients.Clients[actor.Owner]
        local mine, theirs = localClient and localClient.Squad, client and client.Squad
        if pvp == false then
            local ff = settings.FRIENDLY_FIRE
            if type(ff) == "number" and ff >= 1 and mine ~= nil and theirs ~= nil and mine ~= theirs then
                return "enemy", "other_squad_ff"
            end
            return "ally", "co_op_player"
        end
        if mine == nil or theirs == nil then return "unknown", "squad_not_assigned" end
        if mine == theirs then return "ally", "same_squad" end
        return "enemy", "other_squad"
    end

    function actors:Relation(actor)
        guard()
        local kind = self:Kind(actor)
        if kind == "self" then return "self", "local_actor" end
        if kind == "zombie" then return "hostile", "zombie_class" end
        if kind == "player" then
            local team, why = self:Team(actor)
            if team == "ally" then return "friendly", why end
            return "hostile", team == "unknown" and why or "pvp_not_in_squad"
        end
        if self:IsCaptive(actor) then return "neutral", "captive" end
        return "hostile", "npc_default"
    end

    function actors:IsSquadmate(actor)
        guard()
        local owner = actor and actor.Owner
        if owner == nil or actor == rep.LocalActor then return false end
        local localClient, client = clients.LocalClient, clients.Clients[owner]
        local squad = localClient and localClient.Squad
        return squad ~= nil and client ~= nil and client.Squad == squad
    end

    function actors:IsShootable(actor)
        guard()
        if not actor or actor == rep.LocalActor then return false end
        if actor.Owner == nil then return true end
        local ff = settings.FRIENDLY_FIRE
        local squadmate = self:IsSquadmate(actor)
        if settings.IS_PVP == true then
            return not squadmate or (type(ff) == "number" and ff >= 1)
        end
        return type(ff) == "number" and ff >= 1
    end

    function actors:Flags(actor, out)
        guard()
        local state = actor.CurrentState
        local inventory = actor._inventory
        local item = inventory and actor._equipped and inventory[actor._equipped] or nil
        out.reloading = item ~= nil and item._reloading == true
        local track = out.reloading and item._reload or nil
        out.reloadLen = track and track.Length > 0 and track.Length or nil
        out.reloadPos = track and track.TimePosition or 0
        out.ammo = item and type(item._bulletsLoaded) == "number" and item._bulletsLoaded or nil
        out.downed = actor.Downed == true
        out.medical = state.Medical ~= nil and state.Medical ~= false
        out.tool = state.Tool ~= nil and state.Tool ~= false
        out.emote = type(state.Emote) == "string" and state.Emote ~= "" and state.Emote ~= "Surrender"
        out.radio = actor.Radioing == true or (state.Radio ~= nil and state.Radio ~= false)
        out.dragging = (state.Dragging ~= nil and state.Dragging ~= false) or (state.Dragged ~= nil and state.Dragged ~= false)
        out.takedown = state.TakeDown ~= nil and state.TakeDown ~= false
        out.lockpick = state.LockPick ~= nil and state.LockPick ~= false
        return out
    end

    function actors:IsTarget(actor)
        guard()
        return actor ~= nil and self:IsAlive(actor) and self:Team(actor) == "enemy" and not self:IsCaptive(actor)
    end

    function actors:IsCaptive(actor)
        guard()
        local state = actor and actor.CurrentState
        if not state then return false end
        if state.Emote == "Surrender" then return true end
        local hostage = state.Hostage
        return type(hostage) == "table" and (hostage.InCustody == true or hostage.Ziptied == true)
    end

    function actors:Pose(actor)
        guard()
        return actor and actor.HeightState or 0
    end

    local kitBase, kitAim = {}, {}
    function actors:Kit(actor)
        guard()
        local kit = actor and actor.AnimationKit
        if type(kit) ~= "string" then return nil, false end
        local base = kitBase[kit]
        if base == nil then
            base = string.gsub(kit, "Aiming$", "")
            kitBase[kit], kitAim[kit] = base, base ~= kit
        end
        return base, kitAim[kit]
    end

    function actors:HeldName(actor)
        guard()
        local entry = self:GetReplicatedItem(actor)
        return entry and entry.Name or nil
    end

    local function loadoutOrder(a, b)
        if a.group ~= b.group then return a.group < b.group end
        return a.uid < b.uid
    end
    local function trimTo(out, n)
        for i = #out, n + 1, -1 do out[i] = nil end
    end
    function actors:Loadout(actor, out)
        guard()
        local state = actor and actor.CurrentState
        local inventory = state and state.Inventory
        if type(inventory) ~= "table" then trimTo(out, 0) return out end
        local equipped = actor._equipped
        local n = 0
        for uid, entry in inventory do
            local def = type(entry) == "table" and entry.Layout
            if type(def) == "table" and type(def.Name) == "string" then
                local meta = type(entry.MetaData) == "table" and entry.MetaData or nil
                local mag = meta and type(meta.Mag) == "table" and meta.Mag or nil
                local build = meta and type(meta.Build) == "table" and type(meta.Build[3]) == "table" and meta.Build[3] or nil
                n += 1
                local row = out[n]
                if not row then row = {} out[n] = row end
                row.uid, row.name, row.group, row.handler = uid, def.Name, def.InventoryGroup or 9, def.Handler
                row.equipped = uid == equipped
                row.caliber, row.capacity = mag and mag.Caliber or nil, mag and mag.Capacity or nil
                row.optic = build ~= nil and build.Topmount ~= nil
            end
        end
        trimTo(out, n)
        table.sort(out, loadoutOrder)
        return out
    end

    function actors:Gear(actor, out)
        guard()
        if not actor then return nil end
        local helmet = actor.Helmet
        out = out or {}
        out.Vest = actor.Vest
        out.Helmet = type(helmet) == "table" and helmet.Model or nil
        out.NVG = type(helmet) == "table" and helmet.NVGActive == true
        out.Backpack = actor.Backpack
        return out
    end

    function actors:GetReplicatedItem(actor)
        guard()
        if not actor or not actor.CurrentState then return nil, "no_actor_state" end
        local uid = actor._equipped
        local entries = actor.CurrentState.Inventory
        return uid and entries and entries[uid] or nil
    end

    function items:GetEquipped()
        guard()
        local entry = inventory.Equipped
        if not entry then return nil, nil, "none" end
        local handler = entry.Handler
        if not handler then return entry, nil, "none" end
        local class = getmetatable(handler)
        local kind = class == firearmClass and "firearm" or class == meleeClass and "melee" or "other"
        return entry, handler, kind
    end

    function items:GetFirearm()
        local _, handler, kind = self:GetEquipped()
        if kind ~= "firearm" then return nil, "not_firearm" end
        return handler
    end

    function items:GetMelee()
        local _, handler, kind = self:GetEquipped()
        if kind ~= "melee" then return nil, "not_melee" end
        return handler
    end

    function items:GetItem(uid) guard() return inventory._inventory[uid] end
    function items:GetInventories() guard() return inventory.Inventories end

    function items:GetBallistics()
        guard()
        local handler, reason = self:GetFirearm()
        if not handler then return nil, reason end
        local tune = handler._firearm.Tune
        local speed, dropoffOffset, range = bullets:GetInfo(tune.Caliber, tune.Barrel)
        return {
            Caliber = tune.Caliber,
            Barrel = tune.Barrel,
            Speed = speed,
            DropoffOffset = dropoffOffset,
            Range = range,
            Definition = handler._caliber,
        }
    end

    function world:GetCamera() guard() return ws.CurrentCamera end
    function world:GetGameCamera() guard() return cameraService.Camera end
    function world:GetController() guard() return controllerService.Controller end
    function world:GetLocalPlayer() guard() return players.LocalPlayer end
    function world:GetSettings() guard() return settings end

    function net:Get()
        guard()
        return network
    end

    function net:ObserveLocalBullet(scope, callback)
        guard()
        expect(type(callback) == "function", "bullet observer needs a callback")
        return scope:Connect(bulletEvent.Event, function(op, uid, replicate, ...)
            if op == 1 and replicate then callback(uid, replicate, ...) end
        end)
    end

    local view = {}
    local vPos, vLook, vRight, vUp
    local vK, vHX, vHY, vOX, vOY = 1, 0, 0, 0, 0
    local tan, rad = math.tan, math.rad
    function view.Project(p)
        local d = p - vPos
        local z = d:Dot(vLook)
        if z > -1e-3 and z < 1e-3 then z = 1e-3 end
        return d:Dot(vRight) / z * vK + vHX + vOX, -d:Dot(vUp) / z * vK + vHY + vOY, z
    end
    local offFov, offW, offH, offAt = nil, nil, nil, 0
    function view.Update()
        guard()
        local cam = ws.CurrentCamera
        if not cam then return nil end
        local vp, fov, cf = cam.ViewportSize, cam.FieldOfView, cam.CFrame
        vPos, vLook, vRight, vUp = cf.Position, cf.LookVector, cf.RightVector, cf.UpVector
        vK = vp.Y * 0.5 / tan(rad(fov * 0.5))
        vHX, vHY = vp.X * 0.5, vp.Y * 0.5
        local at = os.clock()
        if fov ~= offFov or vp.X ~= offW or vp.Y ~= offH or at - offAt > 0.5 then
            vOX, vOY = 0, 0
            local ref = vPos + vLook * 20 + vRight * 2 + vUp
            local mx, my = view.Project(ref)
            local real = cam:WorldToViewportPoint(ref)
            vOX, vOY = real.X - mx, real.Y - my
            offFov, offW, offH, offAt = fov, vp.X, vp.Y, at
        end
        return vp, fov
    end
    function view.Basis() return vPos, vLook, vRight, vUp end

    local visibility = {}
    local rayParams, rayFilterFor, rayReady = nil, nil, nil
    local function bulletParams(ignoreWater)
        local params = RaycastParams.new()
        params.FilterType = Enum.RaycastFilterType.Exclude
        params.IgnoreWater = ignoreWater
        local enum = modules:Get("Enum")
        local group = enum and enum.PhysicsGroup and enum.PhysicsGroup.BulletCast
        if not group then return nil, params end
        local physics = rt.Game:GetService("PhysicsService")
        local ok, registered = pcall(physics.IsCollisionGroupRegistered, physics, tostring(group))
        if not (ok and registered == true) then return nil, params end
        params.CollisionGroup = tostring(group)
        return params, params
    end
    function visibility.Init()
        guard()
        if rayReady ~= nil then return rayReady end
        local grouped, plain = bulletParams(true)
        rayReady = grouped ~= nil
        if not rayReady then rt.Warn("[BRM5 core] BulletCast collision group is not registered: visibility checks are unavailable") end
        rayParams = plain
        return rayReady
    end
    function visibility.Refresh(character)
        if not rayParams then return end
        if rayFilterFor ~= character then
            rayFilterFor = character
            rayParams.FilterDescendantsInstances = character and { character, ws.CurrentCamera } or { ws.CurrentCamera }
        end
    end
    function visibility.Reach(origin, target)
        local delta = target - origin
        local hit = ws:Raycast(origin, delta, rayParams)
        return hit == nil or hit.Distance >= delta.Magnitude - 2
    end

    local draw = {}
    function draw.new(opts)
        guard()
        expect(typeof(Drawing) == "table" or type(Drawing) == "userdata" or type(Drawing) == "function", "Drawing library is required")
        opts = opts or {}
        local L, all, count = {}, {}, 0
        function L.wrap(kind, z)
            local raw = Drawing.new(kind)
            local w = { raw = raw, c = {}, on = false }
            raw.Visible = false
            raw.ZIndex = z or 10
            all[w] = true
            count += 1
            return w
        end
        function L.show(w) if not w.on then w.raw.Visible = true w.on = true end end
        function L.hide(w) if w.on then w.raw.Visible = false w.on = false end end
        local show = L.show
        local function setColor(w, col, a)
            local c, r = w.c, w.raw
            if c.col ~= col then r.Color = col c.col = col end
            if c.a ~= a then r.Transparency = a c.a = a end
        end
        L.setColor = setColor
        function L.line(w, x1, y1, x2, y2, col, th, a)
            local c, r = w.c, w.raw
            if c.x1 ~= x1 or c.y1 ~= y1 then r.From = Vector2.new(x1, y1) c.x1, c.y1 = x1, y1 end
            if c.x2 ~= x2 or c.y2 ~= y2 then r.To = Vector2.new(x2, y2) c.x2, c.y2 = x2, y2 end
            if c.th ~= th then r.Thickness = th c.th = th end
            setColor(w, col, a)
            show(w)
        end
        function L.rect(w, x, y, wd, ht, col, a)
            local c, r = w.c, w.raw
            if c.px ~= x or c.py ~= y then r.Position = Vector2.new(x, y) c.px, c.py = x, y end
            if c.sx ~= wd or c.sy ~= ht then r.Size = Vector2.new(wd, ht) c.sx, c.sy = wd, ht end
            setColor(w, col, a)
            show(w)
        end
        function L.tri(w, ax, ay, bx, by, cx, cy, col, a)
            local c, r = w.c, w.raw
            if c.ax ~= ax or c.ay ~= ay then r.PointA = Vector2.new(ax, ay) c.ax, c.ay = ax, ay end
            if c.bx ~= bx or c.by ~= by then r.PointB = Vector2.new(bx, by) c.bx, c.by = bx, by end
            if c.cx ~= cx or c.cy ~= cy then r.PointC = Vector2.new(cx, cy) c.cx, c.cy = cx, cy end
            setColor(w, col, a)
            show(w)
        end
        function L.text(w, str, x, y, col, a, size)
            local c, r = w.c, w.raw
            if c.str ~= str then r.Text = str c.str = str end
            if c.sz ~= size then r.Size = size c.sz = size end
            if c.px ~= x or c.py ~= y then r.Position = Vector2.new(x, y) c.px, c.py = x, y end
            setColor(w, col, a)
            show(w)
        end
        function L.newLine(z) local w = L.wrap("Line", z) w.raw.Thickness = 1 return w end
        function L.newRect(z) local w = L.wrap("Square", z) w.raw.Filled = true return w end
        function L.newTri(z) local w = L.wrap("Triangle", z) w.raw.Filled = true return w end
        function L.newCircle(z, filled, sides)
            local w = L.wrap("Circle", z)
            w.raw.Filled, w.raw.NumSides, w.raw.Thickness = filled ~= false, sides or 20, 1
            return w
        end
        function L.circle(w, x, y, radius, col, a, th)
            local c, r = w.c, w.raw
            if c.px ~= x or c.py ~= y then r.Position = Vector2.new(x, y) c.px, c.py = x, y end
            if c.rad ~= radius then r.Radius = radius c.rad = radius end
            if th and c.th ~= th then r.Thickness = th c.th = th end
            setColor(w, col, a)
            show(w)
        end
        function L.newQuad(z) local w = L.wrap("Quad", z) w.raw.Filled = true w.raw.Thickness = 0 return w end
        function L.quad(w, ax, ay, bx, by, cx, cy, dx, dy, col, a)
            local r = w.raw
            r.PointA, r.PointB, r.PointC, r.PointD = Vector2.new(ax, ay), Vector2.new(bx, by), Vector2.new(cx, cy), Vector2.new(dx, dy)
            setColor(w, col, a)
            show(w)
        end
        function L.newRing(n, z)
            local ring = { n = n, lines = {}, sig = nil, on = false }
            for i = 1, n do ring.lines[i] = L.newLine(z) end
            return ring
        end
        function L.ring(ring, cx, cy, radius, col, th, a)
            local sig = ring.sig
            if ring.on and sig and sig[1] == cx and sig[2] == cy and sig[3] == radius and sig[4] == col and sig[5] == th and sig[6] == a then return end
            ring.sig = { cx, cy, radius, col, th, a }
            ring.on = true
            local n, lines = ring.n, ring.lines
            local tau = math.pi * 2
            for k = 0, n - 1 do
                local a0, a1 = k / n * tau, (k + 1) / n * tau
                L.line(lines[k + 1], cx + math.cos(a0) * radius, cy + math.sin(a0) * radius, cx + math.cos(a1) * radius, cy + math.sin(a1) * radius, col, th, a)
            end
        end
        function L.hideRing(ring)
            if not ring.on then return end
            ring.on, ring.sig = false, nil
            for i = 1, ring.n do L.hide(ring.lines[i]) end
        end
        function L.newText(z)
            local w = L.wrap("Text", z)
            local r = w.raw
            r.Size, r.Font, r.Outline, r.Center = opts.TextSize or 13, opts.Font or 2, true, false
            if opts.OutlineColor then r.OutlineColor = opts.OutlineColor end
            return w
        end
        function L.removeAll()
            for w in all do pcall(function() w.raw:Remove() end) end
            table.clear(all)
            count = 0
        end
        function L.count() return count end
        return L
    end

    local flight = { Gravity = 32.2 }
    function flight.Solve(dx, dy, dz, vx, vy, vz, speed, maxTime)
        if speed <= 0 or maxTime <= 0 then return nil end
        local h = flight.Gravity * 0.5
        local t = math.sqrt(dx * dx + dy * dy + dz * dz) / speed
        if t < 1e-6 then return nil end
        for _ = 1, 12 do
            local x, y, z = dx + vx * t, dy + vy * t + h * t * t, dz + vz * t
            local len = math.sqrt(x * x + y * y + z * z)
            local f = len - speed * t
            if math.abs(f) < 0.0001 then
                if t > maxTime then return nil end
                return x / len, y / len, z / len, t, math.abs(f)
            end
            local df = (x * vx + y * (vy + 2 * h * t) + z * vz) / math.max(len, 1e-9) - speed
            if math.abs(df) < 1e-8 then return nil end
            t = t - f / df
            if t <= 0 or t > maxTime then return nil end
        end
        return nil
    end
    function flight.Position(ux, uy, uz, speed, t)
        return ux * speed * t, uy * speed * t - flight.Gravity * 0.5 * t * t, uz * speed * t
    end

    local penetration = {}
    local penConfig
    local PEN_RAYS = 48
    local function loadPenConfig()
        if penConfig ~= nil then return penConfig or nil end
        local materials, calibers = modules:Get("PenetrationMaterials"), modules:Get("Calibers")
        if type(materials) ~= "table" or type(calibers) ~= "table" then
            penConfig = false
            return nil
        end
        local resistance, props = {}, {}
        for material, value in materials.Materials or {} do resistance[tostring(material)] = value end
        for name, value in materials.MaterialVariants or {} do resistance[name] = value end
        for name, value in materials.Props or {} do
            if #name > 0 then
                local isTable = type(value) == "table"
                props[#props + 1] = { Name = name, Strength = isTable and value.Density or value, Solid = isTable and value.Solid == true }
            end
        end
        table.sort(props, function(a, b)
            if #a.Name == #b.Name then return a.Name < b.Name end
            return #a.Name > #b.Name
        end)
        penConfig = { resistance = resistance, props = props, calibers = calibers }
        return penConfig
    end
    local function resistanceOf(cfg, material, part)
        local value = part and part:GetAttribute("Penetration")
        local solid = false
        if part and string.lower(part.Name) == "main" then
            local parent = part.Parent
            if parent and parent:IsA("Model") then
                for _, prop in cfg.props do
                    if string.find(parent.Name, prop.Name, 1, true) then
                        if value == nil then value = prop.Strength end
                        solid = prop.Solid
                        break
                    end
                end
            end
        end
        if value == nil and part then value = cfg.resistance[part.MaterialVariant] end
        if value == nil then value = cfg.resistance[tostring(material)] end
        if type(value) ~= "number" or value < 0 then return math.huge, solid end
        return value, solid
    end
    local function axisExit(p, d, half)
        if math.abs(d) <= 1e-6 then return math.huge end
        if d <= 0 then half = -half end
        return (half - p) / d
    end
    local function boxExit(part, point, dir)
        local cf = part.ExtentsCFrame
        local p, d, half = cf:PointToObjectSpace(point), cf:VectorToObjectSpace(dir), part.ExtentsSize * 0.5
        return math.max(0, math.min(axisExit(p.X, d.X, half.X), axisExit(p.Y, d.Y, half.Y), axisExit(p.Z, d.Z, half.Z)))
    end
    local function partExit(part, from, dir, maxDist, st, solid, io)
        local step = maxDist
        if not solid and part:IsA("TriangleMeshPart") and part.CollisionFidelity ~= Enum.CollisionFidelity.Box and part.CollisionFidelity ~= Enum.CollisionFidelity.Hull then step = 0.25 end
        for i = 1, math.ceil(maxDist / step) do
            local distance = math.min(i * step, maxDist)
            if st.rays >= st.max then
                st.truncated = true
                return nil
            end
            st.rays += 1
            local hit = io.exitRay(part, from + dir * distance, -dir * (distance + 0.001))
            if hit and hit.Normal:Dot(dir) > 0 then return hit end
        end
        return nil
    end
    local function passable(inst)
        local parent = inst.Parent
        if parent and parent:HasTag("PreventPlayerFire") then return true end
        if inst:GetAttribute("VehicleVisual") == true then return true end
        return inst:HasTag("Prefab") and inst:GetAttribute("Prefab") == "Glass"
    end
    local FREE_PASS = 4
    local function penetrationOf(shot, st, hit, dir, io)
        local inst = hit.Instance
        if inst == ws.Terrain or st.count >= 32 or inst:GetAttribute("ActorUID") ~= nil then return nil end
        local rangeLeft = shot.Range - st.total
        local remaining = shot.Power * math.max(0, 1 - st.total / shot.Range) - st.spent
        if remaining <= 0 or rangeLeft <= 0.001 then return nil end
        local res, solid = resistanceOf(shot.Config, hit.Material, inst)
        local mult = 1.5 ^ st.count
        local thickness = boxExit(inst, hit.Position, dir) + 0.002
        if not solid then thickness = math.min(math.min(64, rangeLeft), remaining / (res * mult + shot.Power / shot.Range), thickness) end
        if thickness <= 0.001 then return nil end
        local exit = partExit(inst, hit.Position, dir, thickness, st, solid, io)
        if not exit then return nil end
        local depth = (exit.Position - hit.Position):Dot(dir)
        if depth < -0.001 then return nil end
        depth = math.max(depth, 0.001)
        if rangeLeft <= depth or depth > 64 then return nil end
        local cost = res * depth * mult
        if remaining > cost + shot.Power * depth / shot.Range then
            return { Exit = exit, Distance = st.total + depth + 0.001, Cost = cost }
        end
        return nil
    end
    function penetration.Disabled() return settings.DISABLE_PENETRATION == true end
    function penetration.Shot(caliber, speed, range, force)
        if not force and settings.DISABLE_PENETRATION == true then return nil, "penetration_disabled" end
        local cfg = loadPenConfig()
        if not cfg then return nil, "pen_config_missing" end
        local def = cfg.calibers[caliber]
        if type(def) ~= "table" then return nil, "unknown_caliber" end
        if def.AoE or not def.Weight or not def.Sharpness then return nil, "no_penetration" end
        if type(speed) ~= "number" or type(range) ~= "number" or range <= 0 then return nil, "no_ballistics" end
        local power = def.Weight * def.Sharpness * speed / (math.max(def.Bullets or 1, 1) * 1000)
        if power <= 0 then return nil, "no_power" end
        return { Power = power, Range = range, Caliber = caliber, Config = cfg }
    end
    local shotMemo = {}
    function penetration.Equipped()
        guard()
        if settings.DISABLE_PENETRATION == true then return nil, "penetration_disabled" end
        local b, reason = items:GetBallistics()
        if not b then return nil, reason end
        local key = tostring(b.Caliber) .. ":" .. tostring(b.Barrel)
        if shotMemo.key ~= key then
            shotMemo.key = key
            shotMemo.shot, shotMemo.why = penetration.Shot(b.Caliber, b.Speed, b.Range)
        end
        return shotMemo.shot, shotMemo.why
    end
    function penetration.Trace(shot, points, part, io)
        local st = { total = 0, spent = 0, count = 0, rays = 0, max = io.maxRays or PEN_RAYS }
        local ignored, entered, excluded, version = {}, {}, {}, 0
        local function rebuild()
            excluded = table.clone(ignored)
            for inst in entered do excluded[#excluded + 1] = inst end
            version += 1
        end
        for index = 1, #points - 1 do
            local from, delta = points[index], points[index + 1] - points[index]
            local length = delta.Magnitude
            if length > 1e-6 then
                local dir = delta / length
                local limit = math.min(length, math.max(0, shot.Range - st.total))
                local pos, walked, guardCount = from, 0, 0
                while true do
                    guardCount += 1
                    if guardCount > 64 then return false, st.rays, "loops" end
                    local remainingLen = limit - walked
                    local exitPart, want = nil, remainingLen
                    for inst, entry in entered do
                        local d = math.max(0, entry.Distance - st.total)
                        if d <= want then exitPart, want = inst, d end
                    end
                    local hit
                    if remainingLen > 0 then
                        if st.rays >= st.max then return false, st.rays, "truncated" end
                        st.rays += 1
                        hit = io.ray(pos, dir * remainingLen, excluded, version, st)
                    end
                    local hitDistance = hit and math.max(0, (hit.Position - pos):Dot(dir)) or math.huge
                    if hit and hitDistance > want + 0.001 then hit = nil end
                    local moved = hit and hitDistance or want
                    pos += dir * moved
                    st.total += moved
                    walked += moved
                    if hit then
                        local inst = hit.Instance
                        if passable(inst) then
                            ignored[#ignored + 1] = inst
                            rebuild()
                        elseif inst == part then
                            return true, st.rays, "reached", st.spent / shot.Power
                        else
                            local entry = penetrationOf(shot, st, hit, dir, io)
                            if not entry then return false, st.rays, st.truncated and "truncated" or "blocked", inst end
                            st.spent += entry.Cost
                            st.count += 1
                            entered[inst] = entry
                            rebuild()
                        end
                    else
                        if not exitPart or remainingLen - want <= 0.001 then break end
                        entered[exitPart] = nil
                        rebuild()
                    end
                end
                if limit < length then return false, st.rays, "range" end
            end
        end
        return true, st.rays, "clear", st.spent / shot.Power
    end

    local combat = {}
    local BODY = { "Head", "UpperTorso", "LowerTorso", "LeftUpperArm", "RightUpperArm", "LeftLowerArm", "RightLowerArm", "LeftHand", "RightHand",
        "LeftUpperLeg", "RightUpperLeg", "LeftLowerLeg", "RightLowerLeg", "LeftFoot", "RightFoot" }
    local FACE = { { 0, 0 }, { 0, 0.86 }, { -0.86, 0 }, { 0.86, 0 }, { 0, -0.86 }, { -0.86, 0.86 }, { 0.86, 0.86 }, { -0.86, -0.86 }, { 0.86, -0.86 } }
    local SCHEDULE = {}
    for _, pass in ipairs({ { 1 }, { 2, 3, 4, 5 }, { 6, 7, 8, 9 } }) do
        for bone = 2, #BODY do
            for _, face in ipairs(pass) do SCHEDULE[#SCHEDULE + 1] = { bone, face } end
        end
    end
    local function facePoint(cf, half, origin, face)
        if face == 1 then return Vector3.zero end
        local d = cf:PointToObjectSpace(origin)
        local ax, ay, az = math.abs(d.X) / half.X, math.abs(d.Y) / half.Y, math.abs(d.Z) / half.Z
        local uv = FACE[face]
        if ax >= ay and ax >= az then return Vector3.new((d.X >= 0 and 1 or -1) * half.X * 0.9, uv[1] * half.Y, uv[2] * half.Z) end
        if ay >= az then return Vector3.new(uv[1] * half.X, (d.Y >= 0 and 1 or -1) * half.Y * 0.9, uv[2] * half.Z) end
        return Vector3.new(uv[1] * half.X, uv[2] * half.Y, (d.Z >= 0 and 1 or -1) * half.Z * 0.9)
    end

    function combat.New(opts)
        guard()
        opts = opts or {}
        local stats = { rays = 0, cacheHits = 0, searches = 0, rejectedRig = 0, passed = 0 }
        local cast, params, owner, camera = opts.Cast, nil, nil, nil
        if not cast then
            params = bulletParams(false)
            expect(params ~= nil, "BulletCast collision group is not registered: combat needs it")
            cast = function(origin, delta)
                local hit = ws:Raycast(origin, delta, params)
                if not hit or not passable(hit.Instance) then return hit end
                local length = delta.Magnitude
                local dir = delta / length
                for _ = 1, FREE_PASS do
                    stats.passed += 1
                    local walked = (hit.Position - origin):Dot(dir) + 0.01
                    if walked >= length then return nil end
                    stats.rays += 1
                    local nextHit = ws:Raycast(origin + dir * walked, dir * (length - walked), params)
                    if not nextHit then return nil end
                    hit = { Instance = nextHit.Instance, Position = nextHit.Position, Normal = nextHit.Normal, Material = nextHit.Material, Distance = nextHit.Distance + walked }
                    if not passable(hit.Instance) then return hit end
                end
                return hit
            end
        end
        local penRay, penExit = opts.PenRay, opts.PenExit
        if params and not penRay then
            local rayParams, exitParams = RaycastParams.new(), RaycastParams.new()
            rayParams.FilterType, rayParams.IgnoreWater, rayParams.CollisionGroup = Enum.RaycastFilterType.Exclude, params.IgnoreWater, params.CollisionGroup
            exitParams.FilterType, exitParams.IgnoreWater, exitParams.CollisionGroup = Enum.RaycastFilterType.Include, params.IgnoreWater, params.CollisionGroup
            local lastTrace, lastVersion
            penRay = function(origin, delta, excluded, version, trace)
                if trace ~= lastTrace or version ~= lastVersion then
                    lastTrace, lastVersion = trace, version
                    local filter = table.clone(params.FilterDescendantsInstances)
                    for _, inst in excluded do filter[#filter + 1] = inst end
                    rayParams.FilterDescendantsInstances = filter
                end
                return ws:Raycast(origin, delta, rayParams)
            end
            penExit = function(target, origin, delta)
                exitParams.FilterDescendantsInstances = { target }
                return ws:Raycast(origin, delta, exitParams)
            end
        end
        local R, cache = {}, setmetatable({}, { __mode = "k" })
        function R:Refresh()
            if not params then return end
            local localActor = rep.LocalActor
            local character, cam = localActor and localActor.Character, ws.CurrentCamera
            if character ~= owner or cam ~= camera then
                owner, camera = character, cam
                params.FilterDescendantsInstances = character and { character, cam } or { cam }
            end
        end
        function R:Clear(origin, point, part)
            stats.rays += 1
            local delta = point - origin
            if delta.Magnitude < 0.001 then return false end
            local hit = cast(origin, delta)
            return hit == nil or hit.Instance == part
        end
        function R:Resolve(actor, origin, budget)
            local start = stats.rays
            local parts = actor.Parts
            local head = parts and parts.Head
            if not head or (head.Position - actor.Position).Magnitude > 7 then
                stats.rejectedRig += 1
                return nil, nil, "rig_parked", 0
            end
            local st = cache[actor]
            if not st then st = { cursor = 1 } cache[actor] = st end
            if budget <= 0 then return nil, nil, "budget", 0 end
            local hcf, half = head.CFrame, head.Size * 0.5
            local probes = math.min(9, math.max(1, budget - 1))
            local nextHead = st.headCursor or 1
            if probes == 9 then nextHead = 1 end
            for _ = 1, probes do
                local face = nextHead
                nextHead = face % 9 + 1
                local lp = facePoint(hcf, half, origin, face)
                local wp = hcf:PointToWorldSpace(lp)
                if self:Clear(origin, wp, head) then
                    st.part, st.localPoint, st.headCursor, st.cursor = head, lp, 1, 1
                    return head, wp, face == 1 and "centre" or "edge", stats.rays - start, lp
                end
            end
            st.headCursor = nextHead
            local held = st.part
            if held and held ~= head and stats.rays - start < budget then
                if parts[held.Name] == held then
                    local point = held.CFrame:PointToWorldSpace(st.localPoint)
                    if self:Clear(origin, point, held) then
                        stats.cacheHits += 1
                        return held, point, "cached_revalidated", stats.rays - start, st.localPoint
                    end
                end
                st.part = nil
            end
            stats.searches += 1
            local total, tried = #SCHEDULE, 0
            local lastPart, cf, half
            while stats.rays - start < budget and tried < total do
                local step = SCHEDULE[st.cursor]
                st.cursor = st.cursor % total + 1
                tried += 1
                local part = parts[BODY[step[1]]]
                if part then
                    if part ~= lastPart then lastPart, cf, half = part, part.CFrame, part.Size * 0.5 end
                    local localPoint = facePoint(cf, half, origin, step[2])
                    local point = cf:PointToWorldSpace(localPoint)
                    if self:Clear(origin, point, part) then
                        st.part, st.localPoint = part, localPoint
                        st.cursor, st.swept = 1, 0
                        return part, point, step[2] == 1 and "centre" or "edge", stats.rays - start, localPoint
                    end
                end
            end
            st.swept = (st.swept or 0) + tried
            if st.swept >= total then st.swept, st.cycled = 0, os.clock() end
            return nil, nil, (st.cycled and os.clock() - st.cycled < 0.6) and "covered" or "budget", stats.rays - start
        end
        function R:Invalidate(actor) cache[actor] = nil end
        function R:PenReach(origin, point, part, shot, maxRays)
            if not (penRay and shot) then return false, 0, "pen_unavailable" end
            local ok, used, why, extra = penetration.Trace(shot, { origin, point }, part, { ray = penRay, exitRay = penExit, maxRays = maxRays })
            stats.rays += used
            return ok, used, why, extra
        end
        function R:PenPath(points, part, shot, maxRays)
            if not (penRay and shot) then return false, 0, "pen_unavailable" end
            local ok, used, why, extra = penetration.Trace(shot, points, part, { ray = penRay, exitRay = penExit, maxRays = maxRays })
            stats.rays += used
            return ok, used, why, extra
        end
        local penCache = setmetatable({}, { __mode = "k" })
        function R:PenResolve(actor, origin, shot, budget)
            local start = stats.rays
            local parts = actor.Parts
            local head = parts and parts.Head
            if not head or (head.Position - actor.Position).Magnitude > 7 then return nil, nil, "rig_parked", 0 end
            if budget <= 0 then return nil, nil, "budget", 0 end
            local st = penCache[actor]
            if not st then st = { cursor = 2 } penCache[actor] = st end
            local function try(part)
                local left = budget - (stats.rays - start)
                if left <= 0 then return false, "truncated" end
                local ok, _, why = self:PenReach(origin, part.Position, part, shot, left)
                return ok, why
            end
            local ok, why = try(head)
            if ok then st.part = head return head, head.Position, "pen", stats.rays - start end
            local held = st.part
            if held and held ~= head and parts[held.Name] == held and why ~= "truncated" then
                ok, why = try(held)
                if ok then return held, held.Position, "pen_held", stats.rays - start end
                st.part = nil
            end
            local total, tried = #BODY, 0
            while why ~= "truncated" and tried < total - 1 and stats.rays - start < budget do
                local index = st.cursor
                st.cursor = index % total + 1
                if st.cursor == 1 then st.cursor = 2 end
                tried += 1
                local part = parts[BODY[index]]
                if part and part ~= held then
                    ok, why = try(part)
                    if ok then
                        st.part = part
                        return part, part.Position, "pen", stats.rays - start
                    end
                    if why == "truncated" then st.cursor = index end
                end
            end
            return nil, nil, why == "truncated" and "budget" or "pen_blocked", stats.rays - start
        end
        local peekCache = setmetatable({}, { __mode = "k" })
        local lastHit = setmetatable({}, { __mode = "k" })
        local penPeekCache = setmetatable({}, { __mode = "k" })
        local penLastHit = setmetatable({}, { __mode = "k" })
        local REUSE_WINDOW = 0.5
        local function posesHold(seen)
            for blocker, pose in seen do
                if not blocker.Parent or blocker.CFrame ~= pose[1] or blocker.Size ~= pose[2] then return false end
            end
            return true
        end
        local boxEdges = { {1,2}, {1,3}, {1,5}, {2,4}, {2,6}, {3,4},
            {3,7}, {4,8}, {5,6}, {5,7}, {6,8}, {7,8} }
        local fanRings = { 0.5, 1, 1.5, 2, 3, 4, 5.5, 7.5, 10, 12 }
        local function heapPush(st, key, value)
            local keys, values = st.qk, st.qv
            local i = st.qn + 1
            st.qn = i
            while i > 1 do
                local parent = i // 2
                local pk = keys[parent]
                if pk <= key then break end
                keys[i], values[i] = pk, values[parent]
                i = parent
            end
            keys[i], values[i] = key, value
        end
        local function heapPop(st)
            local keys, values, n = st.qk, st.qv, st.qn
            local topKey, topValue = keys[1], values[1]
            local lastKey, lastValue = keys[n], values[n]
            keys[n], values[n] = nil, nil
            n -= 1
            st.qn = n
            if n > 0 then
                local i = 1
                while true do
                    local c = i * 2
                    if c > n then break end
                    if c < n and keys[c + 1] < keys[c] then c += 1 end
                    if keys[c] >= lastKey then break end
                    keys[i], values[i] = keys[c], values[c]
                    i = c
                end
                keys[i], values[i] = lastKey, lastValue
            end
            return topKey, topValue
        end
        local corners = table.create(8)
        function R:Peek(origin, point, part, maxOffset, budget, shot)
            local start = stats.rays
            if maxOffset <= 0 or budget <= 0 then return nil, 0 end
            local pcache, hits = peekCache, lastHit
            if shot then pcache, hits = penPeekCache, penLastHit end
            local function open(from)
                if budget - (stats.rays - start) < 1 then return "truncated" end
                stats.rays += 1
                local obstruction = cast(from, point - from)
                if not obstruction or obstruction.Instance == part then return true end
                if shot then
                    local ok, _, why = self:PenReach(from, point, part, shot, budget - (stats.rays - start))
                    if ok then return true end
                    if why == "truncated" then return "truncated", obstruction end
                end
                return false, obstruction
            end
            local direct, hit = open(origin)
            if direct == true then
                pcache[part] = nil
                return origin, stats.rays - start
            end
            if direct == "truncated" then return nil, stats.rays - start end
            local st = pcache[part]
            if st and not posesHold(st.seen) then st = nil end
            local last = hits[part]
            if last then
                if last.max == maxOffset and os.clock() - last.at < REUSE_WINDOW and posesHold(last.seen) then
                    local candidate = origin + last.offset
                    local reuse = open(candidate)
                    if reuse == true then return candidate, stats.rays - start end
                    if reuse == "truncated" then return nil, stats.rays - start end
                end
                hits[part] = nil
            end
            if not st or st.max ~= maxOffset or (st.origin - origin).Magnitude > 0.1 or (st.point - point).Magnitude > 0.1 then
                st = { origin = origin, point = point, max = maxOffset, qk = {}, qv = {}, qn = 0, seen = {} }
                pcache[part] = st
            end
            local function remember(candidate)
                hits[part] = { offset = candidate - origin, max = maxOffset, at = os.clock(), seen = st.seen }
                return candidate
            end
            local reach2 = (maxOffset + 0.15) * (maxOffset + 0.15)
            local function enqueue(p)
                local delta = p - origin
                local d2 = delta:Dot(delta)
                if d2 <= reach2 then heapPush(st, d2, p) end
            end
            local function expand(blocker)
                if st.seen[blocker] or not blocker:IsA("BasePart") then return end
                local cf, size = blocker.CFrame, blocker.Size
                st.seen[blocker] = { cf, size }
                local half = size * 0.5
                local hx, hy, hz = half.X, half.Y, half.Z
                local lp = cf:PointToObjectSpace(origin)
                local cx, cy, cz = math.clamp(lp.X, -hx, hx), math.clamp(lp.Y, -hy, hy), math.clamp(lp.Z, -hz, hz)
                enqueue(cf:PointToWorldSpace(Vector3.new(hx + 0.06, cy, cz)))
                enqueue(cf:PointToWorldSpace(Vector3.new(-hx - 0.06, cy, cz)))
                enqueue(cf:PointToWorldSpace(Vector3.new(cx, hy + 0.06, cz)))
                enqueue(cf:PointToWorldSpace(Vector3.new(cx, -hy - 0.06, cz)))
                enqueue(cf:PointToWorldSpace(Vector3.new(cx, cy, hz + 0.06)))
                enqueue(cf:PointToWorldSpace(Vector3.new(cx, cy, -hz - 0.06)))
                local n = 0
                for x = -1, 1, 2 do
                    for y = -1, 1, 2 do
                        for z = -1, 1, 2 do
                            n += 1
                            corners[n] = cf:PointToWorldSpace(Vector3.new(x * hx, y * hy, z * hz))
                        end
                    end
                end
                for e = 1, 12 do
                    local edge = boxEdges[e]
                    local a, b = corners[edge[1]], corners[edge[2]]
                    local cross = (a - point):Cross(b - point)
                    local magnitude = cross.Magnitude
                    if magnitude > 0.00001 then
                        local normal = cross / magnitude
                        local an = a:Dot(normal)
                        local lo, hi = math.huge, -math.huge
                        for k = 1, 8 do
                            local signed = corners[k]:Dot(normal) - an
                            if signed < lo then lo = signed end
                            if signed > hi then hi = signed end
                        end
                        if lo >= -0.001 or hi <= 0.001 then
                            if hi > 0.001 then normal = -normal end
                            enqueue(origin + normal * (0.06 - (origin - a):Dot(normal)))
                        end
                    end
                end
            end
            expand(hit.Instance)
            local limit2 = maxOffset * maxOffset
            while stats.rays - start < budget and st.qn > 0 do
                local key, candidate = heapPop(st)
                local delta = candidate - origin
                if delta:Dot(delta) <= limit2 then
                    local ok, obstruction = open(candidate)
                    if ok == true then
                        pcache[part] = nil
                        return remember(candidate), stats.rays - start
                    end
                    if ok == "truncated" then
                        heapPush(st, key, candidate)
                        break
                    end
                    expand(obstruction.Instance)
                end
            end
            if st.qn > 0 or st.exhausted then return nil, stats.rays - start end
            if shot then
                st.exhausted = true
                return nil, stats.rays - start
            end
            local fan = st.fan
            if not fan then
                local axis = origin - point
                local length = axis.Magnitude
                if length < 0.5 then
                    st.exhausted = true
                    return nil, stats.rays - start
                end
                axis /= length
                local e1 = axis:Cross(math.abs(axis.Y) < 0.95 and Vector3.yAxis or Vector3.xAxis).Unit
                fan = { length = length, e1 = e1, e2 = axis:Cross(e1), ring = 1, k = 0 }
                st.fan = fan
            end
            while stats.rays - start + 2 <= budget do
                local rho = fanRings[fan.ring]
                local bound = rho and rho * fan.length / math.sqrt(fan.length * fan.length + rho * rho)
                if not rho or rho > maxOffset or (fan.best and bound >= fan.bestDistance) then
                    st.exhausted = true
                    pcache[part] = nil
                    return fan.best and remember(fan.best), stats.rays - start
                end
                local phi = (fan.k + (fan.ring % 2) * 0.5) * math.pi / 4
                local q = origin + (fan.e1 * math.cos(phi) + fan.e2 * math.sin(phi)) * rho
                local toQ = q - point
                stats.rays += 1
                local reach = cast(point, toQ)
                local p = reach and point + toQ.Unit * math.max(reach.Distance - 0.06, 0) or q
                local d = (p - origin).Magnitude
                if d <= maxOffset and (not fan.best or d < fan.bestDistance) then
                    stats.rays += 1
                    local forward = cast(p, point - p)
                    if not forward or forward.Instance == part then fan.best, fan.bestDistance = p, d end
                end
                fan.k += 1
                if fan.k == 8 then
                    fan.k = 0
                    fan.ring += 1
                    if fan.best then
                        st.exhausted = true
                        pcache[part] = nil
                        return remember(fan.best), stats.rays - start
                    end
                end
            end
            return fan.best and remember(fan.best), stats.rays - start
        end
        function R:Stats() return table.clone(stats) end
        return R
    end

    function api:IsAlive() return not destroyed end
    function api:NewScope(name) guard() return lifecycle:NewScope(name) end

    function api:Diagnostics()
        guard()
        local count = 0
        for _ in rep.Actors do count += 1 end
        local _, _, kind = items:GetEquipped()
        return {
            Version = VERSION,
            UniverseId = rt.Game.GameId,
            PlaceId = rt.Game.PlaceId,
            Actors = count,
            HasLocalActor = rep.LocalActor ~= nil,
            HasLocalClient = clients.LocalClient ~= nil,
            EquippedKind = kind,
            CachedModules = modules:CachedCount(),
            Scopes = lifecycle:Count(),
            DiscoveryPasses = 1,
        }
    end

    function api:Destroy()
        if destroyed then return true end
        destroyed = true
        return lifecycle:Destroy()
    end

    api.Version = VERSION
    api.Modules = modules
    api.Actors = table.freeze(actors)
    api.Inventory = table.freeze(items)
    api.World = table.freeze(world)
    api.Net = table.freeze(net)
    api.View = table.freeze(view)
    api.Visibility = table.freeze(visibility)
    api.Draw = table.freeze(draw)
    api.Flight = table.freeze(flight)
    api.Penetration = table.freeze(penetration)
    api.Combat = table.freeze(combat)
    return table.freeze(api)
end

table.freeze(Core)

local function lockpickDefaults()
    return {
        Enabled = false,
        Margin = 0.04,
        StartDelay = 0.4,
        Jitter = 0.15,
    }
end

local function lockpick(core, opts)
    opts = opts or {}
    local cfg = lockpickDefaults()
    for k, v in opts.Config or {} do cfg[k] = v end

    local runtime = opts.Runtime or {}
    local RunService = runtime.RunService or game:GetService("RunService")
    local clock = runtime.Tick or tick
    local scope = core:NewScope("lockpick")
    local controllers = core.Modules:Need("ControllerService")
    local input = core.Modules:Need("InputService")
    local rng = (runtime.Random or Random).new()

    local stats = { sessions = 0, presses = 0, hits = 0, misses = 0, completed = 0, steps = 0 }
    local session, readyAt, probeLeft = nil, 0, 0
    local PROBE_INTERVAL = 0.1

    local function step(dt)
        if not cfg.Enabled then return end
        if session == nil then
            probeLeft -= dt or 1 / 60
            if probeLeft > 0 then return end
            probeLeft = PROBE_INTERVAL
        end
        local controller = controllers.Controller
        if type(controller) ~= "table" or rawget(controller, "_picks") == nil then
            session = nil
            return
        end
        stats.steps += 1
        local now = clock()
        if controller ~= session then
            session = controller
            stats.sessions += 1
            readyAt = now + cfg.StartDelay + rng:NextNumber(0, cfg.Jitter)
        end
        if rawget(controller, "_cancelled") or input.PauseOpen then return end
        local actor = core.Actors:GetLocal()
        if actor == nil or rawget(controller, "_localActor") ~= actor then return end
        if now < readyAt or now < (rawget(controller, "_lastTick") or 0) then return end
        local at = rawget(controller, "_at")
        if type(at) ~= "number" then return end
        if math.abs(math.sin(at)) / 2 > cfg.Margin then return end
        local mounts = rawget(input, "_mounts")
        local press = mounts and mounts.PickLock
        if not press then return end
        local before = rawget(controller, "_picks")
        press(true, false, true)
        stats.presses += 1
        if rawget(controller, "_picks") > before then
            stats.hits += 1
        else
            stats.misses += 1
        end
        if rawget(controller, "_cancelled") then stats.completed += 1 end
        readyAt = clock() + rng:NextNumber(0, cfg.Jitter)
    end

    scope:Connect(RunService.Heartbeat, step)

    local api = {}

    function api:Config() return cfg end

    function api:Set(key, value)
        assert(cfg[key] ~= nil, "unknown key " .. tostring(key))
        if key == "Enabled" then
            assert(type(value) == "boolean", "Enabled needs boolean")
        elseif key == "Margin" then
            assert(type(value) == "number" and value >= 0 and value <= 0.05, "Margin must be 0..0.05: the game window always contains 0.45..0.55")
        else
            assert(type(value) == "number" and value >= 0, key .. " needs number >= 0")
        end
        cfg[key] = value
    end

    function api:Stats()
        local copy = table.clone(stats)
        copy.active = session ~= nil
        return copy
    end

    function api:Stop() scope:Destroy() end

    return api
end

-- Auto Heal: uses medical items from the inventory when health drops. The client only sends the request
-- ("UseMedical", item); the server owns the item timer, so the module reacts instantly but cannot shorten it.
local heal = (function()
    local ITEMS = { "Bandage", "Dressing", "Vitamins" }
    local GRACE = 0.6
    local SETTLE = 0.15
    local CHAIN = 10
    local RISE_IDLE = 1
    local SCAN = 0.25
    local NOTICE = 30
    local RETRY = 1
    local VITAMINS_MISSING = 50

    local function defaults()
        return {
            Enabled = false,
            Threshold = 50,
            Vitamins = true,
            HideAnimation = false,
            KeepWeapon = false,
            Overlap = false,
            Combat = { On = false, Timer = 10, Range = 50 },
        }
    end

    -- Dressing first, then the bandage: the bandage heals 25 instead of 10 right after a dressing.
    local function choose(have, missing, chained, vitamins)
        if vitamins and have.Vitamins > 0 and missing >= VITAMINS_MISSING then return "Vitamins" end
        if chained and have.Bandage > 0 then return "Bandage" end
        if have.Dressing > 0 and have.Bandage > 0 then return "Dressing" end
        if have.Bandage > 0 then return "Bandage" end
        if have.Dressing > 0 then return "Dressing" end
        if vitamins and have.Vitamins > 0 then return "Vitamins" end
        return nil
    end

    local function new(core, opts)
        opts = opts or {}
        local cfg = defaults()
        for key, value in opts.Config or {} do
            if type(value) == "table" then
                for field, inner in value do cfg[key][field] = inner end
            else
                cfg[key] = value
            end
        end

        local runtime = opts.Runtime or {}
        local clock = runtime.Clock or os.clock
        local RunService = runtime.RunService or game:GetService("RunService")
        local scope = core:NewScope("heal")
        local actors = core.Actors
        local network = core.Net:Get()
        local inventory = core.Modules:Need("InventoryService")
        local class = core.Modules:Need("ActorClass")

        local flags = {}
        local have = { Bandage = 0, Dressing = 0, Vitamins = 0 }
        local lastHp, lastHit, lastRise = nil, -math.huge, -math.huge
        local readyAt, lastItem, lastUse = 0, nil, -math.huge
        local ticking = false
        local scannedAt, enemyNear = -math.huge, false
        local noticeAt = -math.huge

        local function count()
            for _, name in ITEMS do have[name] = 0 end
            for _, storage in inventory.Inventories[inventory.Primary].Storages do
                for _, section in storage.Sections do
                    for _, item in section do
                        local owned = have[item.Name]
                        if owned then have[item.Name] = owned + 1 end
                    end
                end
            end
        end

        local function enemiesNear(me, now)
            if now - scannedAt < SCAN then return enemyNear end
            scannedAt, enemyNear = now, false
            local range = cfg.Combat.Range
            if range <= 0 then return false end
            local origin = actors:GetPosition(me)
            for _, actor in actors:GetAll() do
                if actors:IsTarget(actor) then
                    local position = actors:GetPosition(actor)
                    if position and (position - origin).Magnitude <= range then
                        enemyNear = true
                        break
                    end
                end
            end
            return enemyNear
        end

        local api = { Notify = function() end }

        local function step()
            local me = actors:GetLocal()
            if not actors:IsAlive(me) then
                lastHp = nil
                return
            end
            local now, hp = clock(), me.Health
            if lastHp then
                if hp < lastHp - 0.01 then lastHit = now elseif hp > lastHp + 0.01 then lastRise = now end
            end
            lastHp = hp
            if not cfg.Enabled or hp > cfg.Threshold then return end
            actors:Flags(me, flags)
            if flags.medical and not cfg.Overlap then
                readyAt = math.max(readyAt, now + SETTLE)
                return
            end
            if now < readyAt or flags.lockpick or flags.dragging then return end
            -- vitamins restore health over several seconds: wait until it stops rising, or a hit lands
            if ticking then
                if lastHit < lastUse and now - math.max(lastRise, lastUse) <= RISE_IDLE then return end
                ticking = false
            end
            local combat = cfg.Combat
            if combat.On and now - lastHit > combat.Timer and not enemiesNear(me, now) then return end
            count()
            local item = choose(have, 100 - hp, lastItem == "Dressing" and now - lastUse < CHAIN, cfg.Vitamins)
            if not item then
                readyAt = now + RETRY
                if now - noticeAt >= NOTICE then
                    noticeAt = now
                    api.Notify("No medical items left")
                end
                return
            end
            network:FireServer("UseMedical", item, nil)
            lastItem, lastUse, ticking = item, now, item == "Vitamins"
            readyAt = now + GRACE
        end
        scope:Connect(RunService.Heartbeat, step)

        -- cosmetic only: the local first-person animation, held model and sound of the medical state are skipped
        local setMedical
        setMedical = scope:Patch(class, "_setMedical", function(self, item)
            if cfg.HideAnimation and self.IsLocalPlayer then return end
            return setMedical(self, item)
        end)

        -- the game holsters the weapon while the Medical state is on (EvalEquip -> _canEquip) and draws it again
        -- afterwards, paying the equip delay: EvalEquip runs with the state hidden so the weapon stays out
        local evalEquip
        evalEquip = scope:Patch(inventory, "EvalEquip", function(self, dt)
            local me = cfg.KeepWeapon and self._localActor
            local state = me and me.CurrentState
            local medical = state and state.Medical
            if not medical then return evalEquip(self, dt) end
            state.Medical = nil
            local result = evalEquip(self, dt)
            state.Medical = medical
            return result
        end)

        function api:Config() return cfg end
        function api:Stop() scope:Destroy() end
        return api
    end

    return { Defaults = defaults, Choose = choose, new = new }
end)()

-- ── Syllinse loader integration ──────────────────────────────────────────────────────────────────────
-- This file is module #1 of the loader: it boots the nextgen core once the match is ready and publishes the
-- shared runtime state as getgenv().__nxLoader. Feature modules read their objects from it (nx.esp, nx.aim, ...)
-- and build their cards with nx.ui. Auto Lockpick and Auto Heal live here too.
local Entry = {}
do
    local function copy(t)
        local out = {}
        for key, value in t do out[key] = type(value) == "table" and copy(value) or value end
        return out
    end
    local nx = { ready = false, stopped = false, seeds = {}, copy = copy, sides = {}, late = {} }
    local queue, draining = {}, false
    local function drain()
        if draining then return end
        draining = true
        task.spawn(function()
            while #queue > 0 and not nx.stopped do
                local ok, err = xpcall(table.remove(queue, 1), debug.traceback)
                if not ok then warn("[nextgen] " .. err) end
            end
            draining = false
        end)
    end
    -- feature creation and UI building run in call order, only after the game is ready
    function nx.whenReady(fn)
        if nx.stopped then return end
        queue[#queue + 1] = fn
        if nx.ready then drain() end
    end
    function nx:Destroy()
        if self.destroyed then return end
        self.destroyed, self.stopped = true, true
        local env = getgenv()
        for _, name in { "lock", "vis", "aim", "esp", "gun", "heal" } do
            if self[name] then self[name]:Stop() end
        end
        if self.movScope then self.movScope:Destroy() end
        if self.core then self.core:Destroy() end
        if env.__nx == self then env.__nx = nil end
        if env.__nxLoader == self then env.__nxLoader = nil end
    end

    -- Card helpers for every module's buildUI. Paths are dotted ("Skeleton.On") into the live config table that
    -- getCfg() returns; setter(path, value), when given, replaces direct writes for features with their own API.
    function nx.ui(ctx, tag, getCfg, setter)
        local RunService = game:GetService("RunService")
        local RESERVED = { RightShift = true, RightControl = true }

        local H = { ready = false }
        local titles = setmetatable({}, { __mode = "k" })
        local toggles, group, pending = {}, nil, nil

        local function flag(path) return ctx.flag("nx." .. tag .. "." .. path) end
        local function keep(el)
            if group then group[#group + 1] = el end
            return el
        end
        local function read(path)
            local t = getCfg()
            for _, key in string.split(path, ".") do t = t[key] end
            return t
        end
        local function write(path, value)
            if setter then return setter(path, value) end
            local t, keys = getCfg(), string.split(path, ".")
            for i = 1, #keys - 1 do t = t[keys[i]] end
            t[keys[#keys]] = value
        end
        -- callbacks that fire while the build unloads are ignored
        local function muted() return nx.stopped end
        local function say(text)
            if H.ready then ctx.notify("BRM5", text) end
        end
        -- one-line hint under a control; only for settings that are not obvious from their name
        function H.note(s, text) return keep(s:SubLabel({ Text = text })) end
        local function hint(s, text)
            if text then H.note(s, text) end
        end

        -- title = false: a bundle of several features, the first H.head is the card's only header
        function H.card(tab, title, text)
            local page = ctx.tabs[tab]
            assert(page, "the loader has no '" .. tab .. "' tab: use the BRM5 Tabs list from the current loaderv10main.lua")
            nx.sides[tab] = not nx.sides[tab]
            local s = page:Section({ Side = nx.sides[tab] and "Left" or "Right" })
            titles[s] = title or nil
            if title then s:Header({ Name = title }) end
            hint(s, text)
            return s
        end
        -- sub-group inside a card: divider + header (no divider when it opens the card)
        -- the group name also titles the notifications of the "Enabled" toggles that follow it
        function H.head(s, name, first)
            titles[s] = name
            if not first then keep(s:Divider()) end
            return keep(s:Header({ Name = name }))
        end

        function H.toggle(s, name, path, text, after)
            local title = titles[s]
            local el = keep(s:Toggle({ Name = name, Default = read(path) == true, Callback = function(v)
                if muted() or read(path) == v then return end
                write(path, v)
                if after then after(v) end
                if H.ready and name == "Enabled" then ctx.notify(title, v and "Enabled" or "Disabled") end
            end }, flag(path)))
            toggles[path] = el
            hint(s, text)
            return el
        end
        function H.slider(s, name, path, lo, hi, prec, text, suffix, after)
            local el = keep(s:Slider({ Name = name, Default = math.clamp(read(path), lo, hi), Minimum = lo, Maximum = hi,
                Precision = prec or 0, Suffix = suffix, Callback = function(v)
                    if muted() or read(path) == v then return end
                    write(path, v)
                    if after then after(v) end
                end }, flag(path)))
            hint(s, text)
            return el
        end
        -- codec = { encode = label -> value, decode = value -> label } when the config stores something other than the label
        function H.choice(s, name, path, options, text, after, codec)
            local function decode(v)
                if codec then return codec.decode(v) end
                return v
            end
            local el = keep(s:Dropdown({ Name = name, Options = options, Default = decode(read(path)), Required = true,
                Search = #options > 8, Callback = function(label)
                    if muted() then return end
                    local v = label
                    if codec then v = codec.encode(label) end
                    if read(path) == v then return end
                    write(path, v)
                    if after then after(v) end
                end }, flag(path)))
            hint(s, text)
            return el
        end
        function H.color(s, name, path, after)
            return keep(s:Colorpicker({ Name = name, Default = read(path), Callback = function(c)
                if muted() or read(path) == c then return end
                write(path, c)
                if after then after(c) end
            end }, flag(path)))
        end
        function H.materials()
            local list = {}
            for _, item in Enum.Material:GetEnumItems() do list[#list + 1] = item.Name end
            table.sort(list)
            return list
        end

        -- a control with its own switch; while the switch is off the config holds `off` (default false)
        -- o = { switch = "switch name", off = value, lo, hi, prec } for a slider, { switch, color = true } for a color
        function H.override(s, name, path, default, o, text)
            local off = o.off
            if off == nil then off = false end
            local current = read(path)
            local stored = current ~= off and current or default
            keep(s:Toggle({ Name = o.switch, Default = current ~= off, Callback = function(v)
                if muted() then return end
                write(path, v and stored or off)
            end }, flag(path) .. ".override"))
            local function apply(v)
                stored = v
                if read(path) ~= off then write(path, v) end
            end
            if o.color then
                keep(s:Colorpicker({ Name = name, Default = stored, Callback = function(c)
                    if not muted() then apply(c) end
                end }, flag(path)))
            else
                keep(s:Slider({ Name = name, Default = math.clamp(stored, o.lo, o.hi), Minimum = o.lo, Maximum = o.hi,
                    Precision = o.prec or 0, Callback = function(v)
                        if not muted() then apply(v) end
                    end }, flag(path)))
            end
            hint(s, text)
        end

        -- rarely changed settings behind one "Advanced" switch (hidden by default, not saved in configs)
        function H.advanced(s, key, build)
            local els = {}
            local switch = s:Toggle({ Name = "Advanced", Default = false, Callback = function(v)
                for _, el in els do el:SetVisibility(v) end
            end }, flag("advanced." .. key))
            switch.IgnoreConfig = true
            group = els
            build()
            group = nil
            for _, el in els do el:SetVisibility(false) end
        end

        -- "Toggle key" of a boolean path; the action sits in the keybind Callback (PC key and MacLib mobile button).
        function H.key(s, path)
            local el
            el = keep(ctx.keybind(s, { Name = "Toggle key", Flag = flag("key." .. path),
                Toggle = function()
                    if nx.stopped or nx.core.Modules:Need("InputService").PauseOpen then return end
                    toggles[path]:UpdateState(not read(path))
                end,
                OnBinded = function(keyCode)
                    if not muted() and RESERVED[keyCode.Name] then
                        el:Bind(Enum.KeyCode.Unknown)
                        say("Reserved key; use another keyboard key")
                    end
                end,
            }))
            return el
        end
        function H.main(s, path)
            H.toggle(s, "Enabled", path)
            H.key(s, path)
        end

        -- run fn once after `delay` seconds (debounced); for settings that rebuild a feature
        function H.defer(fn, delay) pending = { fn = fn, at = os.clock() + delay } end
        function H.button(s, name, fn) return keep(s:Button({ Name = name, Callback = function()
            if not nx.stopped then fn() end
        end })) end

        -- call after the last card: notifications start, and deferred rebuilds get their timer
        function H.finish()
            H.ready = true
            nx.core:NewScope("ui." .. tag):Connect(RunService.Heartbeat, function()
                if pending and os.clock() >= pending.at then
                    local fn = pending.fn
                    pending = nil
                    fn()
                end
            end)
        end
        return H
    end

    local function boot()
        local env = getgenv()
        local probe = Core.bootProbe()
        local lastReason
        while true do
            if nx.stopped then return end
            local ready, reason = probe()
            if ready then break end
            nx.reason = reason
            if reason ~= lastReason then print("[nextgen] " .. tostring(reason)) lastReason = reason end
            task.wait(0.5)
        end
        local previous = env.__nx
        if previous == nx then previous = nil end
        local seeds = {}
        for name, global in { esp = "ESP", aim = "AIM", vis = "VIS", lock = "LOCK", ka = "KA", kaVis = "KAVIS", mov = "MOV", gun = "GUN", heal = "HEAL" } do
            local old = previous and previous[name]
            local cfg
            if old then cfg = old.Config and old:Config() or old
            else cfg = env["BRM5_" .. global .. "_CONFIG"] end
            seeds[name] = cfg and copy(cfg) or nil
        end
        if previous then previous:Destroy() end
        nx.seeds = seeds
        nx.core = Core.new()
        env.__nx = nx
        nx.reason, nx.ready = nil, true
        drain()
    end

    function Entry.start()
        local env = getgenv()
        if env.__nxLoader then env.__nxLoader:Destroy() end
        env.__nxLoader = nx
        nx.whenReady(function()
            nx.lock = lockpick(nx.core, { Config = nx.seeds.lock })
            nx.heal = heal.new(nx.core, { Config = nx.seeds.heal })
        end)
        task.spawn(function()
            local ok, err = xpcall(boot, debug.traceback)
            if not ok then
                nx.failed = err
                warn("[nextgen] boot failed: " .. err)
            end
        end)
    end
    function Entry.stop() nx:Destroy() end
    function Entry.buildUI(ctx)
        nx.whenReady(function()
            local H = nx.ui(ctx, "lock", function() return nx.lock:Config() end, function(path, value) nx.lock:Set(path, value) end)
            -- last in BuildOrder: cards that modules queued in nx.late land at the bottom of their tabs
            for _, build in nx.late do build() end
            table.clear(nx.late)
            local HH = nx.ui(ctx, "heal", function() return nx.heal:Config() end)
            nx.heal.Notify = function(text) ctx.notify("Auto Heal", text) end
            local s = HH.card("Misc", "Auto Heal", "Uses bandages, dressings and vitamins from your inventory.")
            HH.main(s, "Enabled")
            HH.slider(s, "Heal Below", "Threshold", 10, 95, 0, nil, " hp")
            HH.toggle(s, "Use Vitamins", "Vitamins", "Vitamins heal over time and are used for big wounds.")
            HH.toggle(s, "Hide Animation", "HideAnimation", "Hides your own healing animation. The server timer is unchanged.")
            HH.toggle(s, "Keep Weapon", "KeepWeapon", "Stops the game from holstering your weapon while healing. Server acceptance is unproven.")
            HH.toggle(s, "Fast Chain", "Overlap", "Uses the next item without waiting for the animation to end. Server acceptance is unproven.")
            HH.head(s, "Combat")
            HH.toggle(s, "Only In Combat", "Combat.On", "Heals only after a hit or with an enemy nearby.")
            HH.slider(s, "Combat Timer", "Combat.Timer", 3, 30, 0, "How long after the last hit you count as in combat.", " s")
            HH.slider(s, "Enemy Range", "Combat.Range", 0, 150, 0, "Enemies this close also count as combat. 0 = hits only.", " st")
            HH.finish()
            s = H.card("Misc", "Auto Lockpick", "Solves the lockpicking minigame for you.")
            H.main(s, "Enabled")
            H.slider(s, "Start Delay", "StartDelay", 0, 2, 2, nil, "s")
            H.advanced(s, "lock", function()
                H.slider(s, "Random Delay", "Jitter", 0, 1, 2, nil, "s")
                H.slider(s, "Press Window", "Margin", 0, 0.05, 3, "Smaller = the press lands closer to the center.")
            end)
            H.finish()
        end)
    end
end

Entry.Lockpick = setmetatable({ Defaults = lockpickDefaults }, { __call = function(_, ...) return lockpick(...) end })
Entry.Heal = heal
-- the loader gets start / stop / buildUI from this table; core.spec and the other tests still see Core through __index
return setmetatable(Entry, { __index = Core })
