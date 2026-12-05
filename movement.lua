local function defaults()
    return {
        Enabled = true,
        Speed = { On = false, Multiplier = 1.5 },
        Fly = { On = false, Speed = 28 },
        NoClip = { On = false, Floor = true },
        Strafer = { On = false },
        AutoSprint = { On = false },
        Jump = { On = false, Velocity = 55 },
        InfiniteJump = { On = false },
        BunnyHop = { On = false },
        AntiVoid = { On = false, MinY = -50 },
        SpinBot = { On = false, RPS = 6 },
        ThirdPerson = { On = false, Distance = 16 },
        LeanLock = { On = false, Value = 1 },
        LeanSprint = { On = false, Degrees = 4 },
        VehicleSpeed = { On = false, Speed = 100, Acceleration = 60 },
        VehicleFly = { On = false, Speed = 60, Acceleration = 120, Stabilize = true },
        NoFall = { On = false },
        FreeGun = { On = false },
        Binds = {
            On = true, Hud = true, X = 18, Y = 180,
            Speed = "F1", Fly = "F2", NoClip = "F3", Strafer = "F4",
            ThirdPerson = "F5", SpinBot = "F6", VehicleSpeed = "F7", VehicleFly = "Insert",
            NoFall = "F10", FreeGun = "Ctrl+F10",
            AutoSprint = "Ctrl+F1", Jump = "Ctrl+F2", InfiniteJump = "Ctrl+F3",
            BunnyHop = "Ctrl+F4", AntiVoid = "Ctrl+F5",
            LeanLock = "Ctrl+F6", LeanSprint = "Ctrl+F7",
            Master = "Home", AllOff = "End",
        },
    }
end

local function factory(core, opts)
    opts = opts or {}
    local cfg = defaults()
    for k, v in opts.Config or {} do
        if type(v) == "table" and type(cfg[k]) == "table" then
            for key, value in v do cfg[k][key] = value end
        else cfg[k] = v end
    end

    cfg.Strafer.Instant = nil
    local runtime = opts.Runtime or {}
    local clock = runtime.Clock or os.clock
    local V = runtime.Vector3 or Vector3
    local CF = runtime.CFrame or CFrame
    local ws = runtime.Workspace or game:GetService("Workspace")
    local scope = core:NewScope("movement")
    local class = core.Modules:Need("CharacterController")
    local controllers = core.Modules:Need("ControllerService")
    local cameras = core.Modules:Need("CameraService")
    local cameraClass = core.Modules:Need("CharacterCamera")
    local inputs = core.Modules:Need("InputService")
    local vehicles = core.Modules:Need("VehicleService")
    local physicsClass = core.Modules:Need("PhysicsSolver")
    local groundClass = core.Modules:Need("GroundController")
    local boatClass = core.Modules:Need("BoatController")
    local helicopterClass = core.Modules:Need("HelicopterController")
    local hs = core.Modules:Need("Enum").CharacterHeightState
    local settings = core.World:GetSettings()
    local inventory = core.Modules:Need("InventoryService")
    local replicator = core.Modules:Need("ReplicatorService")
    local zero, up = V.new(0, 0, 0), V.new(0, 1, 0)
    local function number(value, default, low, high)
        if type(value) ~= "number" or value ~= value then return default end
        return math.clamp(value, low, high)
    end
    local function menuOpen()
        return inputs.PauseOpen or inputs.InventoryOpen or inputs.RadialOpen
    end
    local function direction(input, vertical)
        local camera = ws.CurrentCamera
        if not camera then return zero end
        local cf = camera.CFrame
        local move = cf.RightVector * input.X - cf.LookVector * input.Y + up * vertical
        return move.Magnitude > 1 and move.Unit or move
    end

    local stats = {
        frames = 0, skipped = 0, errors = 0,
        avgUs = 0, worstUs = 0, totalUs = 0,
        free = false, reason = "idle", lastError = nil,
        spinning = false, vehicleSteps = 0, vehicleReason = "idle", jumping = 0,
        noFallPackets = 0, freeGunChecks = 0, lastToggle = "",
    }

    local function blocked(controller, actor)
        if controllers.Controller ~= controller or core.Actors:GetLocal() ~= actor then return "inactive" end
        if controller._startPhysics then return "start_physics" end
        if settings.FREEZE_PLAYERS then return "frozen_server" end
        if actor.Seat or actor.OldSeat then return "seated" end
        if not actor.Alive then return "dead" end
        if actor.Downed then return "downed" end
        if actor.CurrentState.Dragged then return "dragged" end
        if actor.Rappelling then return "rappelling" end
        if controller._forceCFrame or actor.Forced then return "force_cframe" end
        if controller._isEjecting and controller:_isEjecting() then return "ejecting" end
        if actor.Ladder then return "ladder" end
        if actor.Frozen then return "frozen_actor" end
        if controller.Goal then return "interaction_goal" end
        if controller.HeightState == hs.Vaulting or controller.HeightState == hs.Climbing then return "special_pose" end
        if menuOpen() then return "menu" end
        if controller._emoting then return "emote" end
        return nil
    end

    local active, flyDelta
    local strafeActor, strafeDirection
    local function canStrafe(c)
        local height = c.HeightState
        return not (c.IsSliding or c.IsSwimming or c._localActor.Swimming)
            and (height == hs.Standing or height == hs.Crouching or height == hs.Proning or height == hs.Falling)
    end
    local safeActor, safePosition, safeRevision
    local scales = setmetatable({}, { __mode = "k" })
    local sprints = setmetatable({}, { __mode = "k" })
    local jumpHeld = setmetatable({}, { __mode = "k" })
    local function unscale(c)
        local r = scales[c]
        if r then
            if c.MoveSpeed == r.value then c.MoveSpeed /= r.factor end
            scales[c] = nil
        end
        local sprint = sprints[c]
        if sprint then
            if c.TrySprinting == true then c.TrySprinting = sprint.before end
            sprints[c] = nil
        end
    end
    local accelerate = class._accelerate
    scope:Patch(class, "_accelerate", function(self, dt, magnitude)
        local result = accelerate(self, dt, magnitude)
        if active == self and not flyDelta and cfg.Speed.On and self.MoveSpeed > 0 then
            local factor = number(cfg.Speed.Multiplier, 1, 0.1, 20)
            if type(factor) == "number" and factor > 0 and factor < math.huge then
                self.MoveSpeed *= factor
                scales[self] = { factor = factor, value = self.MoveSpeed }
            end
        end
        return result
    end)
    local process = class._processNewPosition
    scope:Patch(class, "_processNewPosition", function(self, proposed)
        if active ~= self then return process(self, proposed) end
        if flyDelta then proposed = self._position + flyDelta end
        if cfg.NoClip.On then
            if cfg.NoClip.Floor and not flyDelta and self.VelocityGravity <= 0 then
                local offset, hit = self:_getFeetCollisions(proposed, -0.05, false)
                if hit and hit.Normal.Y >= 0.5 and offset.Magnitude <= 1.5 then
                    local position = proposed + up * offset.Y
                    return position, true, hit.Normal, vehicles:QueryHitbox(hit.Instance), self._ejectionVelocity
                end
            end
            return proposed, false, up, nil, self._ejectionVelocity
        end
        return process(self, proposed)
    end)
    local movementInput = class._processMovementInput
    scope:Patch(class, "_processMovementInput", function(self, input, dt)
        local strafe = active == self and cfg.Strafer.On and canStrafe(self)
        if strafe and input.Magnitude > 0 then self._groundedInputDirection = input end
        local result = movementInput(self, input, dt)
        if strafe and input.Magnitude > 0 then strafeActor, strafeDirection = self._localActor, result end
        return result
    end)
    local jump = class.Jump
    scope:Patch(class, "Jump", function(self)
        local a = self._localActor
        if not cfg.Enabled or not a or blocked(self, a) then return jump(self) end
        if cfg.Fly.On then return end
        if cfg.InfiniteJump.On and not (self.IsGrounded or self.IsSwimming or a.Swimming) then
            self.VelocityGravity = number(cfg.Jump.On and cfg.Jump.Velocity or 25, 25, 1, 200)
            stats.jumping += 1
            return
        end
        local grounded = self.IsGrounded and self.HeightState == hs.Standing
        local result = jump(self)
        if cfg.Jump.On and grounded and self.VelocityGravity == 25 then
            self.VelocityGravity = number(cfg.Jump.Velocity, 55, 1, 200)
        end
        return result
    end)
    local original
    original = scope:Patch(class, "Update", function(self, input, dt)
        unscale(self)
        active, flyDelta = nil, nil
        strafeActor, strafeDirection = nil, nil
        stats.flying = false
        if not cfg.Enabled then return original(self, input, dt) end
        local actor = self._localActor
        local reason
        if actor then reason = blocked(self, actor) else reason = "no_actor" end
        stats.free, stats.reason = actor ~= nil and reason == nil, reason or "free"
        if reason then stats.skipped += 1 end
        if actor ~= safeActor or actor and actor.TeleportRevision ~= safeRevision then
            safeActor, safePosition, safeRevision = actor, nil, actor and actor.TeleportRevision
        end
        if not cfg.AntiVoid.On or reason then safePosition = nil end
        active, flyDelta = nil, nil
        stats.flying = false
        if actor and not reason then
            active = self
            if cfg.AntiVoid.On then
                local position = self._groundHitbox and self._groundHitbox.CFrame:PointToWorldSpace(self._position) or self._position
                if self.IsGrounded and not (cfg.Fly.On or cfg.NoClip.On) then safePosition = position end
                if safePosition and position.Y < number(cfg.AntiVoid.MinY, -50, -10000, 10000) then
                    self:Teleport(CF.new(safePosition + up * 0.5), true)
                    safePosition = nil
                end
            end
            if cfg.AutoSprint.On and input.Y < -0.5 and self.IsGrounded and not (actor.ADS or actor.CurrentState.Dragging or settings.NO_SPRINT) then
                sprints[self] = { before = self.TrySprinting }
                self.TrySprinting = true
            end
            if cfg.Strafer.On and canStrafe(self) then self._lastMovement = input end
            local held = self._up == true
            if cfg.InfiniteJump.On and held and not jumpHeld[self] and not self.IsGrounded then self:Jump() end
            jumpHeld[self] = held
            if cfg.BunnyHop.On and held and self.IsGrounded and self.HeightState == hs.Standing then
                local callback = inputs._mounts.Jump
                if callback then callback(true, false) end
            end
            if cfg.Fly.On then
                local camera = ws.CurrentCamera
                local speed = number(cfg.Fly.Speed, 28, 1, 500)
                if camera and type(speed) == "number" and speed > 0 and speed < math.huge then
                    local cf = camera.CFrame
                    local vertical = (self._up and 1 or 0) - (self._shiftKeyDown and 1 or 0)
                    local move = cf.RightVector * input.X - cf.LookVector * input.Y + V.new(0, vertical, 0)
                    if move.Magnitude > 1 then move = move.Unit end
                    flyDelta = move * speed * math.min(dt, 0.1)
                    self.VelocityGravity = 0
                    stats.flying = true
                end
            end
        end
        local t0 = clock()
        local result = original(self, input, dt)
        if flyDelta then self.VelocityGravity = 0 end
        active, flyDelta = nil, nil
        local us = (clock() - t0) * 1e6
        stats.frames += 1
        stats.totalUs += us
        stats.avgUs = stats.totalUs / stats.frames
        if us > stats.worstUs then stats.worstUs = us end
        return result
    end)

    local destroy = class.Destroy
    scope:Patch(class, "Destroy", function(self)
        unscale(self)
        jumpHeld[self] = nil
        if safeActor == self._localActor then safeActor, safePosition, safeRevision = nil, nil, nil end
        if active == self then active, flyDelta = nil, nil end
        if strafeActor == self._localActor then strafeActor, strafeDirection = nil, nil end
        return destroy(self)
    end)
    local spinActor, spinBefore, spinWritten, phaseActor
    local zoomActor, zoomBefore, zoomWritten
    local leanActor, leanBefore, leanWritten
    local phase = 0
    local function releaseSpin()
        if spinActor and spinActor.Orientation == spinWritten then spinActor.Orientation = spinBefore end
        spinActor, spinBefore, spinWritten = nil, nil, nil
    end
    local function releaseZoom()
        if zoomActor and zoomActor.Zoom == zoomWritten then zoomActor.Zoom = zoomBefore end
        zoomActor, zoomBefore, zoomWritten = nil, nil, nil
    end
    local function releaseLean()
        if leanActor and leanActor.LeanGoal == leanWritten then leanActor.LeanGoal = leanBefore end
        leanActor, leanBefore, leanWritten = nil, nil, nil
    end
    local cameraDestroy = cameraClass.Destroy
    scope:Patch(cameraClass, "Destroy", function(self)
        local a = self._localActor
        if spinActor == a then releaseSpin() end
        if zoomActor == a then releaseZoom() end
        if leanActor == a then releaseLean() end
        if phaseActor == a then phaseActor, phase = nil, 0 end
        return cameraDestroy(self)
    end)
    local cameraUpdate = cameraClass.Update
    scope:Patch(cameraClass, "Update", function(self, input, dt)
        local a, c = self._localActor, controllers.Controller
        local owned = cameras.Camera == self and core.Actors:GetLocal() == a
        local free = cfg.Enabled and owned and c and getmetatable(c) == class and not blocked(c, a)
        local client = core.Actors:GetLocalClient()
        local forceFP = settings.FIRST_PERSON == true or settings.FIRST_PERSON == 2 and client and client.Survivor
        local tp = free and cfg.ThirdPerson.On and not (forceFP or self._lockedFP or a.UsingBinoculars)
        if not tp or zoomActor ~= a then releaseZoom() end
        if tp then
            if not zoomActor then zoomActor, zoomBefore = a, a.Zoom end
            zoomWritten = number(cfg.ThirdPerson.Distance, 16, 0.5, self._zoomLimit)
            a.Zoom = zoomWritten
        end
        releaseSpin()
        releaseLean()
        local result = cameraUpdate(self, input, dt)
        if tp then
            zoomWritten = a.Zoom
            if input.Z ~= 0 and not (a.CQB or a.ADS) then cfg.ThirdPerson.Distance = math.max(0.5, a.Zoom) end
        end
        stats.spinning = false
        if free and not (a.Turret or a.Bipod or a.GoalOrientation or a.CurrentState.Dragging) then
            if cfg.Strafer.On and not cfg.SpinBot.On and canStrafe(c) and strafeActor == a and strafeDirection
                and a.Zoom > 0 and (a.Sprinting or not a.Equipped)
                and strafeDirection.X * strafeDirection.X + strafeDirection.Z * strafeDirection.Z > 1e-8 then
                local yaw = math.atan2(-strafeDirection.X, -strafeDirection.Z)
                a.Orientation, self._lastWalkAngle = yaw, yaw
            end
            if cfg.SpinBot.On then
                if phaseActor ~= a then phaseActor, phase = a, 0 end
                phase = (phase + dt * number(cfg.SpinBot.RPS, 6, -30, 30) * math.pi * 2) % (math.pi * 2)
                spinActor, spinBefore, spinWritten = a, a.Orientation, phase
                a.Orientation = phase
                stats.spinning = true
            end
            if cfg.LeanLock.On then
                leanActor, leanBefore = a, a.LeanGoal
                leanWritten = number(cfg.LeanLock.Value, 1, -1, 1)
                a.LeanGoal = leanWritten
            end
        end
        return result
    end)
    local render = cameraClass.Render
    scope:Patch(cameraClass, "Render", function(self, dt, ...)
        local result = render(self, dt, ...)
        local a = self._localActor
        if cfg.Enabled and cfg.LeanSprint.On and cameras.Camera == self and core.Actors:GetLocal() == a
            and a.Alive and a.Sprinting and not (a.Seat or a.OldSeat) then
            ws.CurrentCamera.CFrame *= CF.Angles(0, 0, math.rad(number(cfg.LeanSprint.Degrees, 4, -30, 30)))
        end
        return result
    end)
    local vehicleOwner, vehicleInput, vehicleVertical
    local function vehicleGate(physics)
        local c = controllers.Controller
        if not c or vehicleOwner ~= c then return nil, "not_driver" end
        local a, v, solver = c._localActor, c._vehicle, c._solver
        if core.Actors:GetLocal() ~= a or not a.Alive or a.Downed then return nil, "actor_inactive" end
        if a.Controller ~= c or not solver or solver._solver ~= physics then return nil, "solver_inactive" end
        if not v or vehicles.Vehicles[v.UID] ~= v or not v.Controlling then return nil, "vehicle_inactive" end
        if not v.Alive then return nil, "vehicle_dead" end
        if not (v.Model and v.Model.Parent and v.Hitbox and v.Hitbox.Parent) then return nil, "model_missing" end
        if menuOpen() or settings.FREEZE_PLAYERS then return nil, "menu_or_freeze" end
        return c, "active"
    end
    local integratePosition = physicsClass._calcNewPositions
    scope:Patch(physicsClass, "_calcNewPositions", function(self, dt, nextState)
        if cfg.Enabled and (cfg.VehicleSpeed.On or cfg.VehicleFly.On) and nextState.Position == nil then
            local c, reason = vehicleGate(self)
            stats.vehicleReason = reason
            if c then
                local target, acceleration, velocity
                if cfg.VehicleFly.On then
                    target = direction(vehicleInput, vehicleVertical) * number(cfg.VehicleFly.Speed, 60, 1, 500)
                    acceleration = number(cfg.VehicleFly.Acceleration, 120, 1, 1000)
                    velocity = self.State.Velocity
                    if cfg.VehicleFly.Stabilize then nextState.AngularVelocity *= math.max(0, 1 - dt * 6) end
                elseif getmetatable(c) == groundClass or getmetatable(c) == boatClass then
                    local control = c._solver._inputs
                    if math.abs(control.Throttle) > 0.01 and control.Handbrake < 0.1 then
                        local forward = c._vehicle.CFrame.LookVector * V.new(1, 0, 1)
                        if forward.Magnitude > 0.001 then
                            target = forward.Unit * control.Throttle * number(cfg.VehicleSpeed.Speed, 100, 1, 500)
                            target += up * nextState.Velocity.Y
                            acceleration = number(cfg.VehicleSpeed.Acceleration, 60, 1, 1000)
                            velocity = nextState.Velocity
                        end
                    end
                end
                if target then
                    local change = target - velocity
                    local limit = acceleration * math.clamp(dt, 0, 0.1)
                    if change.Magnitude > limit then change = change.Unit * limit end
                    nextState.Velocity = velocity + change
                    stats.vehicleSteps += 1
                end
            end
        end
        return integratePosition(self, dt, nextState)
    end)
    for _, vehicleClass in { groundClass, boatClass, helicopterClass } do
        local vehicleUpdate = vehicleClass.Update
        scope:Patch(vehicleClass, "Update", function(self, input, dt, ...)
            vehicleOwner, vehicleInput = self, input
            vehicleVertical = 0
            if cfg.Enabled and cfg.VehicleFly.On then
                if runtime.VerticalInput then vehicleVertical = runtime.VerticalInput()
                else
                    local uis = game:GetService("UserInputService")
                    vehicleVertical = (uis:IsKeyDown(Enum.KeyCode.Space) and 1 or 0) - (uis:IsKeyDown(Enum.KeyCode.LeftControl) and 1 or 0)
                end
            end
            local result, effects = vehicleUpdate(self, input, dt, ...)
            vehicleOwner, vehicleInput, vehicleVertical = nil, nil, nil
            return result, effects
        end)
    end
    local canEquip = inventory._canEquip
    scope:Patch(inventory, "_canEquip", function(self, actor, ...)
        if cfg.Enabled and cfg.FreeGun.On and actor and actor == core.Actors:GetLocal()
            and actor.Alive and actor.Seat and actor.HeightState == hs.Sitting then
            local seatView = setmetatable({ SeatCanEquip = true }, { __index = actor })
            stats.freeGunChecks += 1
            return canEquip(self, seatView, ...)
        end
        return canEquip(self, actor, ...)
    end)
    local net = core.Net:Get()
    local send = net.FireUnreliableServer
    local fallActor, fallRevision, lastGroundState
    scope:Patch(net, "FireUnreliableServer", function(self, name, ...)
        if cfg.Enabled and cfg.NoFall.On and name == "ReplicateMovement" then
            local actor, c = core.Actors:GetLocal(), controllers.Controller
            if actor and c and c._localActor == actor and getmetatable(c) == class and not blocked(c, actor)
                and select("#", ...) >= 12 and select(1, ...) == replicator._uid then
                if fallActor ~= actor or fallRevision ~= actor.TeleportRevision then
                    fallActor, fallRevision, lastGroundState = actor, actor.TeleportRevision, hs.Standing
                end
                local height = select(7, ...)
                if height == hs.Standing or height == hs.Crouching or height == hs.Proning then lastGroundState = height end
                if c.VelocityGravity < -18
                    and (height == hs.Falling or height == hs.Skydiving) then
                    local args = table.pack(...)
                    args[7] = lastGroundState
                    stats.noFallPackets += 1
                    return send(self, name, table.unpack(args, 1, args.n))
                end
            end
        end
        return send(self, name, ...)
    end)
    local uis = runtime.UserInputService or game:GetService("UserInputService")
    local run = runtime.RunService or game:GetService("RunService")
    local kc = runtime.KeyCode or Enum.KeyCode
    local rgb = runtime.Color3 or Color3
    local order = {
        "Speed", "Fly", "NoClip", "Strafer", "ThirdPerson", "SpinBot", "VehicleSpeed", "VehicleFly",
        "NoFall", "FreeGun", "AutoSprint", "Jump", "InfiniteJump", "BunnyHop", "AntiVoid", "LeanLock", "LeanSprint",
    }
    local down, focused = {}, true
    local function matches(spec, name)
        if type(spec) ~= "string" then return false end
        local modifier, key = spec:match("^(%w+)%+(%w+)$")
        key = key or spec
        if key ~= name then return false end
        local right, left = uis:IsKeyDown(kc.RightControl), uis:IsKeyDown(kc.LeftControl)
        if modifier == "Ctrl" then
            if not (right or left) then return false end
        elseif modifier == "RightControl" then
            if not right then return false end
        elseif modifier == "LeftControl" then
            if not left then return false end
        elseif modifier or right or left then return false end
        return not (uis:IsKeyDown(kc.LeftShift) or uis:IsKeyDown(kc.RightShift)
            or uis:IsKeyDown(kc.LeftAlt) or uis:IsKeyDown(kc.RightAlt))
    end
    scope:Connect(uis.InputBegan, function(input, processed)
        local name = input.KeyCode.Name
        if down[name] then return end
        down[name] = true
        if processed or not focused or not cfg.Binds.On or uis:GetFocusedTextBox() or menuOpen() then return end
        if matches(cfg.Binds.AllOff, name) then
            for _, feature in order do cfg[feature].On = false end
            stats.lastToggle = "ALL OFF"
        elseif matches(cfg.Binds.Master, name) then
            cfg.Enabled = not cfg.Enabled
            stats.lastToggle = "MASTER " .. (cfg.Enabled and "ON" or "OFF")
        else
            for _, feature in order do
                if matches(cfg.Binds[feature], name) then
                    cfg[feature].On = not cfg[feature].On
                    stats.lastToggle = feature .. " " .. (cfg[feature].On and "ON" or "OFF")
                    break
                end
            end
        end
    end)
    scope:Connect(uis.InputEnded, function(input) down[input.KeyCode.Name] = nil end)
    scope:Connect(uis.WindowFocusReleased, function() focused = false table.clear(down) end)
    scope:Connect(uis.WindowFocused, function() focused = true end)
    local hud, hudText, nextHud
    nextHud = 0
    scope:Connect(run.RenderStepped, function()
        if not cfg.Binds.Hud then if hudText then hud.hide(hudText) end return end
        local now = clock()
        if now < nextHud then return end
        nextHud = now + 0.1
        if not hud then hud = core.Draw.new() hudText = hud.newText(2000000000) end
        local names = {}
        for _, feature in order do if cfg[feature].On then names[#names + 1] = feature end end
        local lines = { "MOV " .. (cfg.Enabled and "ON" or "PAUSED") .. " | " .. cfg.Binds.Master .. ": pause | " .. cfg.Binds.AllOff .. ": all off" }
        if #names == 0 then lines[#lines + 1] = "No movement modes enabled" end
        for i = 1, #names, 4 do lines[#lines + 1] = table.concat(names, " / ", i, math.min(i + 3, #names)) end
        lines[#lines + 1] = stats.lastToggle
        if cfg.NoFall.On then lines[#lines + 1] = "NoFall STATE: experimental, packets " .. stats.noFallPackets end
        hud.text(hudText, table.concat(lines, "\n"), cfg.Binds.X, cfg.Binds.Y, rgb.fromRGB(205, 230, 245), 0.95, 13)
    end)
    scope:Defer(function() if hud then hud.removeAll() end end)
    scope:Defer(function()
        fallActor, fallRevision, lastGroundState = nil, nil, nil
        for c in scales do unscale(c) end
        for c in sprints do unscale(c) end
        releaseSpin()
        releaseZoom()
        releaseLean()
        active, flyDelta, vehicleOwner, vehicleInput = nil, nil, nil, nil
        strafeActor, strafeDirection = nil, nil
        safeActor, safePosition, safeRevision = nil, nil, nil
        stats.free, stats.flying, stats.spinning, stats.reason = false, false, false, "stopped"
    end)
    return cfg, stats, scope
end

-- ── Syllinse loader integration (start / buildUI) ─────────────────────────────────────────────────────
-- Shared state comes from library.lua (module #1) as getgenv().__nxLoader.
local M = { Defaults = defaults }

function M.start()
    local nx = getgenv().__nxLoader
    nx.whenReady(function() nx.mov, nx.movStats, nx.movScope = factory(nx.core, { Config = nx.seeds.mov }) end)
end

function M.buildUI(ctx)
    local nx = getgenv().__nxLoader
    nx.whenReady(function()
        local H = nx.ui(ctx, "mov", function() return nx.mov end)
        local keyCodes = {}
        for _, key in Enum.KeyCode:GetEnumItems() do keyCodes[key.Name] = key end

        -- movement owns the desktop keys itself, so the hotkey is also editable as text (F1, Ctrl+F1, ...)
        local function hotkeyText(s, name, label)
            local usage = "Use F1, Ctrl+F1, LeftControl+F1, RightControl+F1, or leave empty"
            H.input(s, label or "Hotkey Text", "Binds." .. name, function(raw)
                if raw == "" then return "" end
                local modifier, key = raw:match("^(%w+)%+(%w+)$")
                if modifier and modifier ~= "Ctrl" and modifier ~= "LeftControl" and modifier ~= "RightControl" then
                    return nil, usage
                end
                key = key or raw
                if not keyCodes[key] or key == "Unknown" or key == "RightShift" or key == "RightControl" then
                    return nil, usage
                end
                return raw
            end, function(v) return v end)
        end
        -- one card per feature: Enabled + Toggle key + its settings; the hotkey text sits under Advanced
        local function feature(tab, title, text, name, build)
            local s = H.card(tab, title, text)
            H.main(s, name .. ".On", name)
            if build then build(s) end
            H.advanced(s, name, function() hotkeyText(s, name) end)
        end

        feature("Movement", "Speed", nil, "Speed", function(s)
            H.slider(s, "Multiplier", "Speed.Multiplier", 0.1, 20, 2)
        end)
        feature("Movement", "Fly", "Space goes up, the game's Sprint key goes down.", "Fly", function(s)
            H.slider(s, "Speed", "Fly.Speed", 1, 500, 2)
        end)
        feature("Movement", "No Clip", nil, "NoClip", function(s)
            H.toggle(s, "Keep Floor", "NoClip.Floor", "Keeps real ground under your feet. Off = you fall through it.")
        end)
        feature("Movement", "Auto Sprint", nil, "AutoSprint")
        feature("Movement", "Jump Boost", nil, "Jump", function(s)
            H.slider(s, "Jump Velocity", "Jump.Velocity", 1, 200, 2)
        end)
        feature("Movement", "Infinite Jump", nil, "InfiniteJump")
        feature("Movement", "Bunny Hop", nil, "BunnyHop")
        feature("Movement", "Strafer", "Instant direction changes on the ground and in the air, without input smoothing.", "Strafer")
        feature("Movement", "Anti Void", nil, "AntiVoid", function(s)
            H.slider(s, "Minimum World Y", "AntiVoid.MinY", -10000, 10000, 2)
        end)
        feature("Movement", "No Fall", "Experimental: swaps the fall state in outgoing movement packets. Not proven to prevent damage.", "NoFall")
        feature("Movement", "Free Gun", "Lets you equip weapons while seated. Client check only; server permission is unproven.", "FreeGun")

        local s = H.card("Movement", "Movement Control")
        H.toggle(s, "Enabled", "Enabled")
        H.toggle(s, "Keyboard Hotkeys", "Binds.On")
        H.button(s, "All Movement Off", function()
            for key, value in nx.mov do
                if key ~= "Binds" and type(value) == "table" and value.On ~= nil then value.On = false end
            end
        end)
        H.advanced(s, "control", function()
            hotkeyText(s, "Master", "Pause Hotkey")
            hotkeyText(s, "AllOff", "All Off Hotkey")
        end)

        s = H.card("Movement", "Movement HUD")
        H.toggle(s, "Enabled", "Binds.Hud")
        H.number(s, "X", "Binds.X")
        H.number(s, "Y", "Binds.Y")

        feature("Camera", "Third Person", nil, "ThirdPerson", function(s)
            H.number(s, "Distance", "ThirdPerson.Distance", { min = 0.5 })
        end)
        feature("Camera", "Spin Bot", "Rotates your character while the camera stays still.", "SpinBot", function(s)
            H.slider(s, "Rotations / Second", "SpinBot.RPS", -30, 30, 2)
        end)
        feature("Camera", "Lean Lock", nil, "LeanLock", function(s)
            H.slider(s, "Lean", "LeanLock.Value", -1, 1, 2, "-1 = full left, 1 = full right.")
        end)
        feature("Camera", "Lean Sprint", nil, "LeanSprint", function(s)
            H.slider(s, "Roll (degrees)", "LeanSprint.Degrees", -30, 30, 2)
        end)
        feature("Vehicles", "Vehicle Speed", "Ground vehicles and boats only; helicopters are not affected.", "VehicleSpeed", function(s)
            H.slider(s, "Speed", "VehicleSpeed.Speed", 1, 500, 2)
            H.slider(s, "Acceleration", "VehicleSpeed.Acceleration", 1, 1000, 2)
        end)
        feature("Vehicles", "Vehicle Fly", "Space goes up, Ctrl goes down.", "VehicleFly", function(s)
            H.slider(s, "Speed", "VehicleFly.Speed", 1, 500, 2)
            H.slider(s, "Acceleration", "VehicleFly.Acceleration", 1, 1000, 2)
            H.toggle(s, "Stabilize", "VehicleFly.Stabilize")
        end)
        H.finish()
    end)
end

return setmetatable(M, { __call = function(_, ...) return factory(...) end })
