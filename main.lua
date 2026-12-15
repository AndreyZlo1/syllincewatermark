--[[
Main для Fight In A Town (то, что не поместилось в autododge.lua).
Movement: Speed, High Jump, Fly, Auto Sprint. Visuals: ESP + Combat Focus. Misc: Atmosphere, Fog, Post Effects, Unlock Emotes, Flips (Unlock, Perfect).
Запуск через лоадер: чанк возвращает функцию (Lib, Core) → { buildUI(ctx), stop }.

Мувмент строится только на CFrame и Velocity корня: они реплицируются штатно и не выдают себя флагами.
Anchored и WalkSpeed не трогаем: якорь выводит корень из симуляции владельца (сервер перестаёт видеть движение).
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer
local V3, V2, C3 = Vector3.new, Vector2.new, Color3.new
local ZERO = V3(0, 0, 0)

local M = { conns = {} }

-- повторный запуск без выгрузки: гасим прошлый экземпляр, иначе его Drawing-объекты и привязки остаются висеть
local genv = getgenv()
if genv.__FIATMainStop then
	genv.__FIATMainStop()
end

-- ===================================================== игра
local Shared = ReplicatedStorage:WaitForChild("Shared")
local Emotes = require(Shared:WaitForChild("Emotes"))
local PlayerData = require(Shared:WaitForChild("PlayerData"))
local Styles = require(Shared:WaitForChild("Styles"))
local Packets = require(Shared:WaitForChild("Packets"))
-- в прыжке игра падает со своей гравитацией (Movement.Jump.Gravity), а не с Workspace.Gravity: на 196 прыжок выходил в 2 раза выше заданного
local Config = require(Shared:WaitForChild("Config"))
local JUMP_GRAVITY = Config.Movement.Jump.Gravity
-- пасс, за который игра продаёт трюки (Flips)
local FLIP_PASS = Config.Movement.Tricks.Pass

-- Игра убирает PlayerScripts после старта: контроллеры берём из уже загруженных модулей
local function controller(name)
	for _, m in getloadedmodules() do
		if m.Name == name and m:IsA("ModuleScript") then
			return require(m)
		end
	end
	error("[Main] controller not loaded: " .. name)
end
local Move = controller("MovementController")
local Combat = controller("CombatController")
local EmoteCtl = controller("EmoteController")
local Gangs = controller("GangController")
local Passes = controller("Passes")

-- begin(эмоция, true): проигрыш без пакета на сервер (так игра показывает эмоции, которые ей прислал сервер)
local function findUpvalue(fn, name)
	for _, v in debug.getupvalues(fn) do
		if type(v) == "function" and debug.getinfo(v).name == name then
			return v
		end
	end
	error("[Main] upvalue not found: " .. name)
end
local beginEmote = findUpvalue(EmoteCtl.play, "begin")

-- ===================================================== настройки
local cfg = {
	speed = { mode = "CFrame", value = 24, wall = true },
	jump = { height = 10, once = true },
	fly = { speed = 30, vertical = 25, wall = true },
	sprint = { moving = true, fighting = false },
	esp = {
		enabled = false,
		colorBy = "gang",
		distance = 600,
		opacity = 1,
		size = 13,
		boxStyle = "corners",
		corner = 0.3,
		outline = true,
		name = true,
		gang = true,
		kills = true,
		cash = true,
		style = true,
		dist = true,
		health = true,
		none = C3(0.85, 0.85, 0.85),
		fixed = C3(1, 1, 1),
		own = C3(0.3, 1, 0.4),
		ally = C3(0.35, 0.7, 1),
		enemy = C3(1, 0.3, 0.3),
	},
	focus = { enabled = true, range = 25, opacity = 0.5 },
	light = {
		enabled = false,
		time = Lighting.ClockTime,
		cycle = false,
		speed = 60,
		brightness = Lighting.Brightness,
		exposure = Lighting.ExposureCompensation,
		ambient = Lighting.Ambient,
		outdoor = Lighting.OutdoorAmbient,
		shadows = Lighting.GlobalShadows,
	},
	fog = { enabled = false, density = 0.3, offset = 0, color = C3(0.78, 0.78, 0.78), decay = C3(0.45, 0.5, 0.6), glare = 0, haze = 0 },
	bloom = { enabled = false, intensity = 0.4, size = 24, threshold = 0.9 },
	rays = { enabled = false, intensity = 0.25, spread = 1 },
	grade = { enabled = false, brightness = 0, contrast = 0, saturation = 0, tint = C3(1, 1, 1) },
}

-- ===================================================== персонаж
local function body()
	local char = LocalPlayer.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if root and hum and hum.Health > 0 then
		return char, root, hum
	end
	return nil
end

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.RespectCanCollide = true

-- шаг по прямой, но не сквозь стены: возвращает допустимое смещение
local function stepTo(char, root, delta)
	rayParams.FilterDescendantsInstances = { char }
	rayParams.CollisionGroup = root.CollisionGroup
	local hit = Workspace:Raycast(root.Position, delta + delta.Unit * 1.6, rayParams)
	if hit then
		local free = (hit.Position - root.Position).Magnitude - 1.6
		return free > 0 and delta.Unit * math.min(free, delta.Magnitude) or ZERO
	end
	return delta
end

local function bind(signal, fn)
	local c = signal:Connect(fn)
	M.conns[#M.conns + 1] = c
	return c
end

local function horizontal(v)
	return V3(v.X, 0, v.Z)
end

-- ===================================================== Movement: Speed, Fly, Auto Sprint, High Jump
M.fly = { on = false }
M.speedOn, M.jumpOn, M.sprintOn = false, false, false

-- второй апвэлью isSprinting — тумблер спринта игры (тот же, что у геймпадной кнопки)
local SPRINT_TOGGLE = 2
local sprintSet = false
local function setSprint(on)
	if debug.getupvalue(Move.isSprinting, SPRINT_TOGGLE) ~= on then
		debug.setupvalue(Move.isSprinting, SPRINT_TOGGLE, on)
	end
end

-- при своём прыжке игра сама добавляет ~1.65 студа сверх расчёта (измерено на высотах 10 и 25)
local HOLD_GAIN = 1.65
local jumpFrom = { at = 0, y = 0, boosted = false }

bind(RunService.PreSimulation, function(dt)
	local char, root, hum = body()
	if not char then
		return
	end
	local md = hum.MoveDirection
	local v = root.AssemblyLinearVelocity

	if M.sprintOn then
		local want = (md.Magnitude > 0.1 or not cfg.sprint.moving) and (cfg.sprint.fighting or not Combat.isFighting())
		if want then
			setSprint(true)
			sprintSet = true
		elseif sprintSet then
			setSprint(false)
			sprintSet = false
		end
	end

	-- High Jump: ловим момент отрыва от земли и поднимаем скорость до нужной высоты (клавишу не слушаем: работает и с тачем)
	if M.jumpOn and not cfg.jump.once then
		local now = os.clock()
		if hum.FloorMaterial ~= Enum.Material.Air then
			jumpFrom.at, jumpFrom.y, jumpFrom.boosted = now, root.Position.Y, false
		elseif not jumpFrom.boosted and now - jumpFrom.at < 0.15 and v.Y > 12 then
			jumpFrom.boosted = true
			-- высота над землёй = уже набранная + v²/2g: набранную вычитаем, иначе прыжок выходит выше заданного
			local left = math.max(cfg.jump.height - HOLD_GAIN - (root.Position.Y - jumpFrom.y), 0)
			root.AssemblyLinearVelocity = V3(v.X, math.max(v.Y, math.sqrt(2 * JUMP_GRAVITY * left)), v.Z)
		end
	end

	if M.fly.on then
		-- корень остаётся обычным физическим телом. Вертикаль задаём скоростью (это же держит в воздухе),
		-- горизонталь докладываем шагом сверх ходьбы гуманоида.
		local up = (UserInputService:IsKeyDown(Enum.KeyCode.Space) and 1 or 0)
			- (UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) and 1 or 0)
		root.AssemblyLinearVelocity = V3(v.X, up * cfg.fly.vertical, v.Z)
		local delta = (md * cfg.fly.speed - horizontal(v)) * dt
		if md.Magnitude < 0.1 then
			delta = -horizontal(v) * dt -- нет ввода: гасим остаточный снос
		end
		if delta.Magnitude > 0 then
			if cfg.fly.wall then
				delta = stepTo(char, root, delta)
			end
			root.CFrame += delta
		end
	elseif M.speedOn and md.Magnitude > 0.1 then
		local dir = md.Unit
		if cfg.speed.mode == "Velocity" then
			root.AssemblyLinearVelocity = dir * cfg.speed.value + V3(0, v.Y, 0)
		else
			-- докладываем только недостающее до целевой скорости: игровое движение не удваивается
			local add = cfg.speed.value - math.max(horizontal(v):Dot(dir), 0)
			if add > 0 then
				local delta = dir * add * dt
				if cfg.speed.wall then
					delta = stepTo(char, root, delta)
				end
				root.CFrame += delta
			end
		end
	end
end)

-- один прыжок по включению: игра в этот момент не в прыжке и тянет вниз сильнее, замером теряется ~2.7 студа
local ONCE_LOSS = 2.7
local function boostOnce()
	local _, root, hum = body()
	if root and hum.FloorMaterial ~= Enum.Material.Air then
		local v = root.AssemblyLinearVelocity
		root.AssemblyLinearVelocity = V3(v.X, math.sqrt(2 * JUMP_GRAVITY * (cfg.jump.height + ONCE_LOSS)), v.Z)
	end
end

-- ===================================================== ESP
-- Язык оформления из BRM5 ESP: угловые скобки на тёмной подложке, сегментный HP-бар со шлейфом урона,
-- обводка текста = цвет, смешанный с чёрным, подписи без плашек, компактный режим на дальних целях.
-- Стоимость: игроки, персонажи и все строки кэшируются (строки пересобираются раз в полсекунды при обновлении
-- данных), на игрока один WorldToViewportPoint, а свойства Drawing пишутся только при изменении.
local ESP = { items = {}, list = {}, fade = 1, info = 0, slots = 0, myGang = nil }

local INK = C3(0.03, 0.03, 0.05)
local PAPER = C3(0.94, 0.96, 0.97)
local DIM = C3(0.66, 0.7, 0.75)
local CASH = C3(0.45, 1, 0.55)
local TRAIL = C3(0.84, 0.36, 0.26)
local OUTLINE_MIX = 0.75
local SEGMENTS, HP_STEPS = 5, 32
local CORNER = { { 0, 0, 1, 1 }, { 1, 0, -1, 1 }, { 0, 1, 1, -1 }, { 1, 1, -1, -1 } }
-- рост цели в студах от корня: вверх 3, вниз 3.2
local TOP_STUDS, BOTTOM_STUDS = 3, 3.2

local hpLut = {}
do
	local low, mid, high = C3(1, 0.22, 0.22), C3(1, 0.8, 0.24), C3(0.27, 1, 0.47)
	for i = 0, HP_STEPS do
		local f = i / HP_STEPS
		hpLut[i] = f < 0.5 and low:Lerp(mid, f * 2) or mid:Lerp(high, (f - 0.5) * 2)
	end
end
local function hpColor(f)
	return hpLut[math.floor(f * HP_STEPS + 0.5)]
end

-- у банды в игре нет цвета: берём из палитры по id, чтобы одна банда всегда красилась одинаково
local GANG_COLORS = {
	C3(1, 0.47, 0.47), C3(1, 0.72, 0.38), C3(1, 0.91, 0.5), C3(0.74, 1, 0.5), C3(0.5, 1, 0.68),
	C3(0.45, 0.96, 0.92), C3(0.55, 0.82, 1), C3(0.67, 0.72, 1), C3(0.83, 0.68, 1), C3(1, 0.65, 0.9),
}
local function gangColor(id)
	return GANG_COLORS[math.floor(id * 0.61803398875 % 1 * #GANG_COLORS) + 1]
end

local outlineOf = {}
local function outlineFor(col)
	local o = outlineOf[col]
	if not o then
		o = col:Lerp(INK, OUTLINE_MIX)
		outlineOf[col] = o
	end
	return o
end

local function thousands(n)
	local s = tostring(math.floor(n)):reverse():gsub("(%d%d%d)", "%1,"):reverse()
	return (s:gsub("^,", ""))
end

-- тонкая обёртка над Drawing: пишет свойство только когда оно поменялось
local function wrap(kind, z)
	local o = Drawing.new(kind)
	o.Visible = false
	o.ZIndex = z
	return { raw = o, c = {}, on = false }
end
local function show(w)
	if not w.on then
		w.raw.Visible = true
		w.on = true
	end
end
local function hide(w)
	if w.on then
		w.raw.Visible = false
		w.on = false
	end
end
local function paint(w, col, a)
	local c, r = w.c, w.raw
	if c.col ~= col then
		r.Color = col
		c.col = col
	end
	if c.a ~= a then
		r.Transparency = a
		c.a = a
	end
	show(w)
end
local function line(w, x1, y1, x2, y2, col, th, a)
	local c, r = w.c, w.raw
	if c.x1 ~= x1 or c.y1 ~= y1 then
		r.From = V2(x1, y1)
		c.x1, c.y1 = x1, y1
	end
	if c.x2 ~= x2 or c.y2 ~= y2 then
		r.To = V2(x2, y2)
		c.x2, c.y2 = x2, y2
	end
	if c.th ~= th then
		r.Thickness = th
		c.th = th
	end
	paint(w, col, a)
end
local function rect(w, x, y, wd, ht, col, a)
	local c, r = w.c, w.raw
	if c.px ~= x or c.py ~= y then
		r.Position = V2(x, y)
		c.px, c.py = x, y
	end
	if c.sx ~= wd or c.sy ~= ht then
		r.Size = V2(wd, ht)
		c.sx, c.sy = wd, ht
	end
	paint(w, col, a)
end
-- текст: сначала задать строку и размер (получить ширину), потом поставить
local function measure(w, str, size)
	local c, r = w.c, w.raw
	if c.str ~= str or c.sz ~= size then
		r.Text = str
		r.Size = size
		c.str, c.sz = str, size
		c.tw = r.TextBounds.X
	end
	return c.tw
end
local function place(w, x, y, col, a)
	local c, r = w.c, w.raw
	if c.px ~= x or c.py ~= y then
		r.Position = V2(x, y)
		c.px, c.py = x, y
	end
	local oc = outlineFor(col)
	if c.oc ~= oc then
		r.OutlineColor = oc
		c.oc = oc
	end
	paint(w, col, a)
end

local function newLine(z)
	local w = wrap("Line", z)
	w.raw.Thickness = 1
	return w
end
local function newRect(z)
	local w = wrap("Square", z)
	w.raw.Filled = true
	return w
end
local function newText(z)
	local w = wrap("Text", z)
	w.raw.Outline = true
	w.raw.Font = 2
	return w
end

local function espNew()
	ESP.slots += 1
	local z = ESP.slots * 64
	local it = {
		bed = {},
		core = {},
		seg = {},
		hpBack = newRect(z + 30),
		hpTrail = newRect(z + 31),
		hpNum = newText(z + 50),
		name = newText(z + 52),
		dist = newText(z + 53),
		style = newText(z + 54),
		kills = newText(z + 55),
		cash = newText(z + 56),
		widgets = nil,
		char = nil,
		root = nil,
		hum = nil,
		killsN = -1,
		cashN = -1,
		killsStr = "",
		cashStr = "",
		styleId = nil,
		styleStr = nil,
		styleCol = PAPER,
		gang = 0,
		gangName = "",
		label = nil,
		labelKey = nil,
		col = PAPER,
		distN = -1,
		distS = "",
		hpN = -1,
		hpS = "",
		fresh = true,
		shown = false,
		compact = false,
		trail = 1,
		born = 0,
	}
	for i = 1, 8 do
		it.bed[i] = newLine(z + i)
		it.core[i] = newLine(z + 8 + i)
	end
	for i = 1, SEGMENTS do
		it.seg[i] = newRect(z + 31 + i)
	end
	local all = { it.hpBack, it.hpTrail, it.hpNum, it.name, it.dist, it.style, it.kills, it.cash }
	for i = 1, 8 do
		all[#all + 1] = it.bed[i]
		all[#all + 1] = it.core[i]
	end
	for i = 1, SEGMENTS do
		all[#all + 1] = it.seg[i]
	end
	it.widgets = all
	return it
end

local function espDestroy(pl)
	local it = ESP.items[pl]
	if it then
		for _, w in it.widgets do
			w.raw:Remove()
		end
		ESP.items[pl] = nil
	end
	local at = table.find(ESP.list, pl)
	if at then
		table.remove(ESP.list, at)
	end
end

local function espHide(it)
	if it.shown then
		it.shown = false
		for _, w in it.widgets do
			hide(w)
		end
	end
end

local function espAdd(pl)
	if pl ~= LocalPlayer and not table.find(ESP.list, pl) then
		ESP.list[#ESP.list + 1] = pl
	end
end
for _, pl in Players:GetPlayers() do
	espAdd(pl)
end
bind(Players.PlayerAdded, espAdd)
bind(Players.PlayerRemoving, espDestroy)

local function espColor(it, myGang)
	local c = cfg.esp
	if c.colorBy == "gang" then
		return it.gang ~= 0 and gangColor(it.gang) or c.none
	elseif c.colorBy == "relation" then
		if it.gang ~= 0 then
			if it.gang == myGang then
				return c.own
			elseif Gangs.isAlly(it.gang) then
				return c.ally
			end
		end
		return c.enemy
	end
	return c.fixed
end

-- данные игрока меняются редко: читаем и собираем строки раз в полсекунды
local function espRefresh(it, pl)
	local c = cfg.esp
	it.fresh = false
	local kills = PlayerData.get(pl, "Kills") or 0
	if kills ~= it.killsN then
		it.killsN = kills
		it.killsStr = thousands(kills) .. " kills"
	end
	local cash = PlayerData.get(pl, "Cash") or 0
	if cash ~= it.cashN then
		it.cashN = cash
		it.cashStr = thousands(cash) .. "$"
	end
	local id = PlayerData.get(pl, "Style") or ""
	if id ~= it.styleId then
		it.styleId = id
		if id == "" then
			it.styleStr = nil
		else
			it.styleStr = "[" .. Styles.name(id):sub(1, 24) .. "]"
			it.styleCol = Styles.rarity(id).color:Lerp(PAPER, 0.35)
		end
	end
	local gang = Gangs.tagOf(pl.UserId)
	if gang ~= it.gang then
		it.gang = gang
		local brief = gang ~= 0 and Gangs.briefOf(gang) or nil
		it.gangName = brief and brief.name or ""
	end
	it.col = espColor(it, ESP.myGang)
	-- подпись над рамкой: [банда] ник
	local key = (c.name and 1 or 0) .. (c.gang and 1 or 0) .. it.gangName
	if key ~= it.labelKey then
		it.labelKey = key
		local label = c.name and pl.Name or nil
		if c.gang and it.gangName ~= "" then
			label = "[" .. it.gangName:sub(1, 14) .. "]" .. (label and " " .. label or "")
		end
		it.label = label
	end
end

-- сегмент рамки: тёмная подложка шире цветной линии на 2.2 px
local function seg(it, i, x1, y1, x2, y2, col, th, a, bed)
	if bed then
		line(it.bed[i], x1, y1, x2, y2, INK, th + 2.2, a * 0.55)
	else
		hide(it.bed[i])
	end
	line(it.core[i], x1, y1, x2, y2, col, th, a)
	return i + 1
end

local function drawBox(it, style, x0, y0, x1, y1, col, th, a, bed, size)
	local i = 1
	if style == "full" then
		i = seg(it, i, x0, y0, x1, y0, col, th, a, bed)
		i = seg(it, i, x1, y0, x1, y1, col, th, a, bed)
		i = seg(it, i, x1, y1, x0, y1, col, th, a, bed)
		i = seg(it, i, x0, y1, x0, y0, col, th, a, bed)
	else
		local w, h = x1 - x0, y1 - y0
		local arm = math.min(math.clamp(math.min(w, h) * size, 3, 34), w * 0.5, h * 0.5)
		for _, d in CORNER do
			local cx, cy = d[1] == 0 and x0 or x1, d[2] == 0 and y0 or y1
			i = seg(it, i, cx + d[3] * arm, cy, cx, cy, col, th, a, bed)
			i = seg(it, i, cx, cy, cx, cy + d[4] * arm, col, th, a, bed)
		end
	end
	for k = i, 8 do
		hide(it.bed[k])
		hide(it.core[k])
	end
end

-- ближайший игрок в радиусе, пока кулаки подняты (цель Combat Focus)
local function focusTarget(myRoot)
	local best, target = cfg.focus.range, nil
	for _, pl in ESP.list do
		local it = ESP.items[pl]
		local r = it and it.root
		if r and r.Parent then
			local d = (r.Position - myRoot.Position).Magnitude
			if d < best then
				best, target = d, pl
			end
		end
	end
	return target
end

local function espStep(dt)
	local c = cfg.esp
	local cam = Workspace.CurrentCamera
	if not c.enabled or not cam then
		for _, it in ESP.items do
			espHide(it)
		end
		return
	end
	local cf = cam.CFrame
	local camPos = cf.Position
	-- пикселей на стад на глубине 1: по нему и по глубине цели считаем высоту рамки без второй проекции
	local pxPerStud = cam.ViewportSize.Y / (2 * math.tan(math.rad(cam.FieldOfView) / 2))
	local upY = math.abs(cf.UpVector.Y)
	local _, myRoot = body()
	local now = os.clock()
	local refresh = now - ESP.info > 0.5
	if refresh then
		ESP.info = now
		local mine = Gangs.mine()
		ESP.myGang = mine and mine.id or nil
	end

	local target, goal = nil, 1
	if cfg.focus.enabled and myRoot and Combat.isFighting() then
		target = focusTarget(myRoot)
		if target then
			goal = cfg.focus.opacity
		end
	end
	ESP.fade += (goal - ESP.fade) * math.min(1, dt * 8)

	for _, pl in ESP.list do
		local it = ESP.items[pl]
		if not it then
			it = espNew()
			ESP.items[pl] = it
		end
		local char = pl.Character
		if char ~= it.char or (char and not it.root) then
			it.char = char
			it.root = char and char:FindFirstChild("HumanoidRootPart")
			it.hum = char and char:FindFirstChildOfClass("Humanoid")
		end
		local root, hum = it.root, it.hum
		local v, onScreen, dist
		if root and hum and root.Parent and hum.Health > 0 then
			local p = root.Position
			dist = (p - camPos).Magnitude
			if dist <= c.distance then
				v, onScreen = cam:WorldToViewportPoint(p)
			end
		end
		if not (v and onScreen) then
			espHide(it)
		else
			if refresh or it.fresh then
				espRefresh(it, pl)
			end
			if not it.shown then
				it.shown = true
				it.born = now
				it.trail = 1
			end
			local a = c.opacity * (pl == target and 1 or ESP.fade) * math.clamp((now - it.born) / 0.15, 0, 1)
			local col = it.col

			-- рамка по пикселям, без дробей
			local scale = pxPerStud / v.Z * upY
			local h = math.max(math.floor((TOP_STUDS + BOTTOM_STUDS) * scale + 0.5), 8)
			local w = math.floor(h * 0.56 + 0.5)
			local x0, y0 = math.floor(v.X - w / 2 + 0.5), math.floor(v.Y - TOP_STUDS * scale + 0.5)
			local x1, y1 = x0 + w, y0 + h
			local cx = x0 + w / 2

			-- далеко: тоньше линии, мельче текст, без подложки
			if it.compact then
				if h > 76 then
					it.compact = false
				end
			elseif h < 54 then
				it.compact = true
			end
			local compact = it.compact
			local size = compact and c.size - 2 or c.size

			if c.boxStyle == "off" then
				for k = 1, 8 do
					hide(it.bed[k])
					hide(it.core[k])
				end
			else
				drawBox(it, c.boxStyle, x0, y0, x1, y1, col, compact and 1 or 2, a, c.outline and not compact, c.corner)
			end

			if c.health then
				local frac = math.clamp(hum.Health / math.max(hum.MaxHealth, 1), 0, 1)
				if frac >= it.trail then
					it.trail = frac
				else
					it.trail = math.max(frac, it.trail - dt * 0.6)
				end
				local bw = compact and 3 or 4
				local bx = x0 - bw - 4
				rect(it.hpBack, bx - 1, y0 - 1, bw + 2, h + 2, INK, a * 0.8)
				if it.trail > frac + 0.004 then
					rect(it.hpTrail, bx, y0 + h * (1 - it.trail), bw, math.max(h * it.trail, 1), TRAIL, a * 0.75)
				else
					hide(it.hpTrail)
				end
				for i = 1, SEGMENTS do
					local lo, hi = (i - 1) / SEGMENTS, math.min(frac, i / SEGMENTS)
					if hi > lo + 0.001 then
						rect(it.seg[i], bx, y0 + h * (1 - hi), bw, (hi - lo) * h, hpColor((lo + hi) * 0.5), a)
					else
						hide(it.seg[i])
					end
				end
				if frac < 1 and not compact then
					local n = math.floor(hum.Health + 0.5)
					if n ~= it.hpN then
						it.hpN = n
						it.hpS = tostring(n)
					end
					local tw = measure(it.hpNum, it.hpS, size - 2)
					place(it.hpNum, bx - 4 - tw, y1 - size, DIM, a)
				else
					hide(it.hpNum)
				end
			else
				hide(it.hpBack)
				hide(it.hpTrail)
				hide(it.hpNum)
				for i = 1, SEGMENTS do
					hide(it.seg[i])
				end
			end

			-- над рамкой одной строкой: [банда] имя  дистанция
			local label = it.label
			local nameW, distW = 0, 0
			if label then
				nameW = measure(it.name, label, size)
			end
			if c.dist then
				local n = math.floor(dist + 0.5)
				if n ~= it.distN then
					it.distN = n
					it.distS = n .. " st"
				end
				distW = measure(it.dist, it.distS, size - 1)
			end
			local total = nameW + distW + ((label and c.dist) and 4 or 0)
			local px, ty = math.floor(cx - total / 2 + 0.5), y0 - size - 5
			if label then
				place(it.name, px, ty, col, a)
				px += nameW + 4
			else
				hide(it.name)
			end
			if c.dist then
				place(it.dist, px, ty + 1, DIM, a * 0.9)
			else
				hide(it.dist)
			end

			-- под рамкой: [стиль] цветом редкости, ниже убийства и деньги
			local y = y1 + 3
			if c.style and it.styleStr then
				place(it.style, math.floor(cx - measure(it.style, it.styleStr, size) / 2 + 0.5), y, it.styleCol, a)
				y += size + 1
			else
				hide(it.style)
			end
			local kw = c.kills and measure(it.kills, it.killsStr, size) or 0
			local cw = c.cash and measure(it.cash, it.cashStr, size) or 0
			local rowX = math.floor(cx - (kw + cw + ((c.kills and c.cash) and 8 or 0)) / 2 + 0.5)
			if c.kills then
				place(it.kills, rowX, y, PAPER, a)
				rowX += kw + 8
			else
				hide(it.kills)
			end
			if c.cash then
				place(it.cash, rowX, y, CASH, a)
			else
				hide(it.cash)
			end
		end
	end
end

-- ===================================================== Atmosphere
local ATM = { saved = {} }

local function capture(key, inst, props)
	if not ATM.saved[key] then
		local s = { inst = inst, props = props, values = {} }
		for _, p in props do
			s.values[p] = inst[p]
		end
		ATM.saved[key] = s
	end
end

local function release(key)
	local s = ATM.saved[key]
	if s then
		ATM.saved[key] = nil
		if s.created then
			s.inst:Destroy()
		else
			for p, v in s.values do
				s.inst[p] = v
			end
		end
	end
end

-- существующий эффект игры правим на месте; если его нет — создаём свой и удаляем при выключении
local function effect(key, class, name, props)
	if not ATM.saved[key] then
		local inst = name and Lighting:FindFirstChild(name) or (not name and Lighting:FindFirstChildOfClass(class))
		local created = false
		if not inst then
			inst = Instance.new(class)
			inst.Name = name or ("Main" .. class)
			inst.Parent = Lighting
			created = true
		end
		capture(key, inst, props)
		ATM.saved[key].created = created
	end
	return ATM.saved[key].inst
end

local function put(inst, prop, value)
	if inst[prop] ~= value then
		inst[prop] = value
	end
end

local function atmStep(dt)
	local L, F, B, R, G = cfg.light, cfg.fog, cfg.bloom, cfg.rays, cfg.grade

	if L.enabled then
		capture("light", Lighting, { "ClockTime", "Brightness", "ExposureCompensation", "Ambient", "OutdoorAmbient", "GlobalShadows" })
		if L.cycle then
			L.time = (L.time + dt * L.speed / 3600) % 24
		end
		put(Lighting, "ClockTime", L.time)
		put(Lighting, "Brightness", L.brightness)
		put(Lighting, "ExposureCompensation", L.exposure)
		put(Lighting, "Ambient", L.ambient)
		put(Lighting, "OutdoorAmbient", L.outdoor)
		put(Lighting, "GlobalShadows", L.shadows)
	end

	if F.enabled then
		local a = effect("fog", "Atmosphere", nil, { "Density", "Offset", "Color", "Decay", "Glare", "Haze" })
		put(a, "Density", F.density)
		put(a, "Offset", F.offset)
		put(a, "Color", F.color)
		put(a, "Decay", F.decay)
		put(a, "Glare", F.glare)
		put(a, "Haze", F.haze)
	end

	if B.enabled then
		local e = effect("bloom", "BloomEffect", nil, { "Enabled", "Intensity", "Size", "Threshold" })
		put(e, "Enabled", true)
		put(e, "Intensity", B.intensity)
		put(e, "Size", B.size)
		put(e, "Threshold", B.threshold)
	end

	if R.enabled then
		local e = effect("rays", "SunRaysEffect", nil, { "Enabled", "Intensity", "Spread" })
		put(e, "Enabled", true)
		put(e, "Intensity", R.intensity)
		put(e, "Spread", R.spread)
	end

	if G.enabled then
		local e = effect("grade", "ColorCorrectionEffect", "MainGrade", { "Enabled", "Brightness", "Contrast", "Saturation", "TintColor" })
		put(e, "Enabled", true)
		put(e, "Brightness", G.brightness)
		put(e, "Contrast", G.contrast)
		put(e, "Saturation", G.saturation)
		put(e, "TintColor", G.tint)
	end

end

-- EMOTE UNLOCK FUCK SAKE
local EMO = { on = false, owned = {} }

local function playForced(id)
	local entry = Emotes.find(id)
	if entry.body then
		return false, "NEEDS A BODY"
	end
	local function go()
		local ok, why = EmoteCtl.can()
		if not ok then
			return false, why
		end
		EmoteCtl.stop(true)
		return beginEmote(entry, true), "NOT NOW"
	end
	if Combat.isFighting() then
		Combat.toggleFists()
		task.spawn(function()
			local from = os.clock()
			while Combat.isFighting() and os.clock() - from < 1.5 do
				task.wait()
			end
			if not Combat.isFighting() then
				go()
			end
		end)
		return true
	end
	return go()
end

local function emoteUnlock(on)
	if on == EMO.on then
		return
	end
	EMO.on = on
	local v = PlayerData.object(LocalPlayer, "Emotes")
	if on then
		local all = {}
		for _, e in Emotes.List do
			all[e.id] = true
		end
		EMO.full = Emotes.ownedText(all)
		EMO.real = v.Value
		EMO.owned = Emotes.ownedOf(v.Value)
		EMO.play = EmoteCtl.play
		EmoteCtl.play = function(id)
			if EMO.owned[id] then
				return EMO.play(id)
			end
			return playForced(id)
		end
		-- колесо серверу не отправляем, пока в нём есть чужие эмоции: у него это значение не меняется
		local wheel = Packets.EmoteWheel
		EMO.send = wheel.send
		wheel.send = function(self, slots)
			for _, place in slots do
				local e = Emotes.at(place)
				if e and not EMO.owned[e.id] then
					return
				end
			end
			return EMO.send(self, slots)
		end
		EMO.conn = v.Changed:Connect(function()
			if v.Value ~= EMO.full then
				EMO.real = v.Value
				EMO.owned = Emotes.ownedOf(v.Value)
				v.Value = EMO.full
			end
		end)
		v.Value = EMO.full
	else
		EMO.conn:Disconnect()
		local playing = EmoteCtl.playing()
		if playing and not EMO.owned[playing.id] then
			EmoteCtl.stop(true)
		end
		EmoteCtl.play = EMO.play
		Packets.EmoteWheel.send = nil
		v.Value = EMO.real
	end
end

-- ===================================================== Unlock Flips
-- Трюки гейтит пасс: TrickController.begin выходит, если Passes.owns(Tricks.Pass) ложно, а клавиши и HUD смотрят на тот же Passes.owns.
-- Passes.lend(id, true) помечает пасс одолженным (так игра сама даёт потрогать трюки в туториале) и рассылает changed, поэтому
-- всё, что слушает Passes.observe, включая MovementController.tricksLocked, открывается без нашего кода в игровых функциях.
local FLIP = { on = false }

local function flipUnlock(on)
	if on == FLIP.on then
		return
	end
	FLIP.on = on
	if on then
		Passes.lend(FLIP_PASS, true)
		-- туториал снимает одолженный пасс на выходе: возвращаем
		FLIP.conn = Passes.changed:Connect(function(id, owned)
			if id == FLIP_PASS and not owned then
				Passes.lend(FLIP_PASS, true)
			end
		end)
	else
		FLIP.conn:Disconnect()
		Passes.lend(FLIP_PASS, false)
	end
end

-- ===================================================== Perfect Flips
-- Флип делается зажатием клавиши: после Tricks.Window зажатие группирует тело и крутит его (TrickPhysics.spin), отпускание раскрывает,
-- а на касании земли игра смотрит наклон от вертикали (tilt): больше CleanAngle даёт спотыкание, больше LandAngle даёт падение.
-- Время зажатия считаем сами: клон вращения (то же TrickPhysics, что у игры) гоняем вперёд до предсказанного касания и берём момент отпускания,
-- при котором ровно один оборот и наименьший наклон с запасом +-0.04 с на касание. Выполняет это сама игра через state.auto
-- (штатные «нажать в окне и держать hold секунд», как в её отладочной команде trick auto), пакеты уходят те же, что при ручном зажатии.
local PF = { on = false }
local TrickCtl = controller("TrickController")
local TrickPhysics = require(Shared:WaitForChild("TrickPhysics"))
local FallModel = require(Shared:WaitForChild("FallModel"))
local TRICKS = Config.Movement.Tricks
local flightParams = RaycastParams.new()
flightParams.FilterType = Enum.RaycastFilterType.Exclude
flightParams.RespectCanCollide = true
if Config.Collision.Mode ~= "Engine" then
	flightParams.CollisionGroup = Config.Collision.Group
end

-- первый апвэлью TrickController._touched это текущий трюк игрока (nil вне трюка), второй touchDown
assert(type(debug.getupvalue(TrickCtl._touched, 2)) == "function", "[Main] TrickController: upvalue layout changed")
-- таблица «клавиша зажата» (Flip/Left/Right): InputEnded зовёт onKey(false) только если там true
for _, v in debug.getupvalues(TrickCtl.Start) do
	if type(v) == "table" and type(rawget(v, "Flip")) == "boolean" and rawget(v, "Left") ~= nil then
		PF.keys = v
		break
	end
end
assert(PF.keys, "[Main] TrickController: key table not found")

-- сколько секунд до земли: тот же счёт, что у airLeft в игре
local function flightLeft(st)
	local root = st.root
	flightParams.FilterDescendantsInstances = { st.show.model }
	local hit = Workspace:Raycast(root.Position, V3(0, -500, 0), flightParams)
	local height = hit and root.Position.Y - st.feet - hit.Position.Y or 500
	local vy, t = root.AssemblyLinearVelocity.Y, 0
	while height > 0 and t < 3 do
		vy -= FallModel.gravity(-vy) / 60
		height += vy / 60
		t += 1 / 60
	end
	return t
end

local function cloneSpin(spin)
	local c = table.clone(spin)
	c.times = table.clone(spin.times)
	c.states = table.clone(spin.states)
	return c
end

-- через сколько секунд после начала зажатия отпускать; nil, если чистого оборота до касания не выходит
local function perfectHold(st)
	local show = st.show
	local press = st.takeoffAt - st.startedAt + TRICKS.Window
	local land = os.clock() - st.startedAt + flightLeft(st)
	local base, from
	if show.spin then
		base, from = cloneSpin(show.spin), show.spinAt -- клавиша была зажата ещё на земле: вращение уже идёт без группировки
	else
		base, from = TrickPhysics.spin(show.trick, show.side, show.speed, show.yaw + show.turn, 1, false), press
	end
	local on, T = press - from, land - from
	TrickPhysics.toggle(base, on, true)

	local function scan(lo, hi, dt)
		local run = cloneSpin(base)
		local bestT, bestScore
		local t = lo
		while t <= hi do
			TrickPhysics.advance(run, t)
			local try = cloneSpin(run)
			TrickPhysics.toggle(try, t, false)
			local worst, turns = 0, 0
			for i, at in { T - 0.04, T, T + 0.04 } do
				TrickPhysics.advance(try, at)
				worst = math.max(worst, TrickPhysics.tilt(try))
				if i == 2 then
					turns = TrickPhysics.turns(try)
				end
			end
			if turns >= 0.9 and turns <= 1.25 and (not bestScore or worst < bestScore) then
				bestT, bestScore = t, worst
			end
			t += dt
		end
		return bestT, bestScore
	end

	local lo, hi = on + 0.1, T - 0.06
	local t = scan(lo, hi, 0.03)
	if not t then
		return nil
	end
	local fine, score = scan(math.max(t - 0.03, lo), math.min(t + 0.03, hi), 0.006)
	if not fine or score > TRICKS.CleanAngle * 0.7 then
		return nil
	end
	return fine - on
end

local function perfectStep()
	local st = debug.getupvalue(TrickCtl._touched, 1)
	if not st then
		PF.seen, PF.auto = nil, nil
		return
	end
	if st.phase ~= "air" then
		return
	end
	if st ~= PF.seen then
		PF.seen = st
		PF.auto = nil
		-- только флип с земли и только когда игра сама ничего не ведёт (цепочки, отладка)
		if st.key == "Flip" and st.show.startup > 0 and not st.auto then
			local hold = perfectHold(st)
			if hold then
				PF.auto = { pressed = false, released = false, stop = 0, press = TRICKS.Window, hold = hold }
				st.auto = PF.auto
			end
		end
	end
	-- пока держим сами, отпускание клавиши игроком не должно обрывать зажатие
	if PF.auto and st.auto == PF.auto and not PF.auto.released then
		PF.keys[st.key] = false
	end
end

-- ===================================================== шаг рендера (после игровых обновлений камеры и Lighting)
RunService:BindToRenderStep("MainStep", Enum.RenderPriority.Last.Value, function(dt)
	espStep(dt)
	atmStep(dt)
	if PF.on then
		perfectStep()
	end
end)

-- ===================================================== UI
function M.buildUI(ctx)
	local tabs = ctx.tabs
	local titles = {}
	local function flag(s, name)
		return ctx.flag("Main_" .. titles[s] .. "_" .. name:gsub("%s", ""))
	end
	local function note(s, text)
		if text then
			s:SubLabel({ Text = text })
		end
	end
	local function card(tab, side, title, text)
		local s = tabs[tab]:Section({ Side = side })
		titles[s] = (title:gsub("%s", ""))
		s:Header({ Name = title })
		note(s, text)
		return s
	end
	local function group(s, title)
		s:Divider()
		s:Header({ Name = title })
	end
	local function toggle(s, name, tbl, key, text, after)
		local el = s:Toggle({
			Name = name,
			Default = tbl[key] == true,
			Callback = function(v)
				tbl[key] = v
				if after then
					after(v)
				end
			end,
		}, flag(s, name))
		note(s, text)
		return el
	end
	-- scale: во сколько раз значение на слайдере больше значения в cfg (проценты)
	local function slider(s, name, tbl, key, lo, hi, suffix, text, scale, precision)
		scale = scale or 1
		precision = precision or 0
		local step = 10 ^ precision
		local el = s:Slider({
			Name = name,
			Default = tbl[key] * scale,
			Minimum = lo,
			Maximum = hi,
			Precision = precision,
			Suffix = suffix,
			Callback = function(v)
				tbl[key] = math.floor(v * step + 0.5) / step / scale -- MacLib отдаёт дробное при любой Precision
			end,
		}, flag(s, name))
		note(s, text)
		return el
	end
	local function choice(s, name, options, tbl, key, text, after, values)
		values = values or options
		s:Dropdown({
			Name = name,
			Options = options,
			Default = table.find(values, tbl[key]), -- у одиночного дропдауна MacLib это номер, не строка
			Required = true,
			Callback = function(v)
				tbl[key] = values[table.find(options, v)] or v
				if after then
					after(tbl[key])
				end
			end,
		}, flag(s, name))
		note(s, text)
	end
	local function color(s, name, tbl, key)
		return s:Colorpicker({
			Name = name,
			Default = tbl[key],
			Callback = function(c)
				tbl[key] = c
			end,
		}, flag(s, name))
	end
	-- главный тумблер функции и клавиша к нему
	local function master(s, get, set)
		local el
		el = s:Toggle({
			Name = "Enabled",
			Default = get(),
			Callback = set,
		}, flag(s, "Enabled"))
		ctx.keybind(s, {
			Name = "Keybind",
			Flag = flag(s, "Keybind"),
			Toggle = function()
				el:UpdateState(not get())
			end,
		})
		return el
	end

	local s, el

	-- ================================================== Movement (первыми: выше макросов AutoDodge)
	s = card("Movement", "Left", "Speed")
	master(s, function()
		return M.speedOn
	end, function(v)
		M.speedOn = v
	end)
	choice(s, "Mode", { "CFrame", "Velocity" }, cfg.speed, "mode", "CFrame is the safe one. Velocity fights the game's own speed.")
	slider(s, "Speed", cfg.speed, "value", 8, 50, " st/s", "Above 45 the server rolls you back.")
	toggle(s, "Wall Check", cfg.speed, "wall")

	s = card("Movement", "Right", "High Jump")
	el = master(s, function()
		return M.jumpOn
	end, function(v)
		M.jumpOn = v
		if v and cfg.jump.once then
			boostOnce()
			task.defer(function()
				el:UpdateState(false)
			end)
		end
	end)
	slider(s, "Height", cfg.jump, "height", 4, 40, " st")
	toggle(s, "Auto Disable", cfg.jump, "once", "Off: every jump you make is boosted.")

	s = card("Movement", "Left", "Fly", "Space goes up, Left Shift goes down.")
	master(s, function()
		return M.fly.on
	end, function(v)
		M.fly.on = v
		if not v then
			local _, root = body()
			if root then
				root.AssemblyLinearVelocity = ZERO
			end
		end
	end)
	slider(s, "Speed", cfg.fly, "speed", 8, 50, " st/s")
	slider(s, "Vertical Speed", cfg.fly, "vertical", 4, 50, " st/s")
	toggle(s, "Wall Check", cfg.fly, "wall")

	s = card("Movement", "Right", "Auto Sprint")
	master(s, function()
		return M.sprintOn
	end, function(v)
		M.sprintOn = v
		if not v and sprintSet then
			setSprint(false)
			sprintSet = false
		end
	end)
	toggle(s, "Only When Moving", cfg.sprint, "moving")
	toggle(s, "Sprint While Fighting", cfg.sprint, "fighting")

	-- ================================================== Visuals: ESP
	s = card("Visuals", "Left", "ESP")
	master(s, function()
		return cfg.esp.enabled
	end, function(v)
		cfg.esp.enabled = v
	end)
	choice(s, "Color By", { "Gang", "Relation", "Fixed" }, cfg.esp, "colorBy", nil, nil, { "gang", "relation", "fixed" })
	slider(s, "Max Distance", cfg.esp, "distance", 50, 2000, " st")
	slider(s, "Opacity", cfg.esp, "opacity", 10, 100, "%", nil, 100)
	group(s, "Box")
	choice(s, "Style", { "Corners", "Full", "Off" }, cfg.esp, "boxStyle", nil, nil, { "corners", "full", "off" })
	toggle(s, "Outline", cfg.esp, "outline")
	slider(s, "Corner Length", cfg.esp, "corner", 15, 50, "%", nil, 100)
	group(s, "Health")
	toggle(s, "Health Bar", cfg.esp, "health")

	s = card("Visuals", "Left", "ESP Colors", "In Gang mode every gang gets its own color automatically.")
	color(s, "No Gang", cfg.esp, "none")
	color(s, "Own Gang", cfg.esp, "own")
	color(s, "Ally", cfg.esp, "ally")
	color(s, "Enemy", cfg.esp, "enemy")
	color(s, "Fixed", cfg.esp, "fixed")

	s = card("Visuals", "Right", "Combat Focus", "Fades other players' ESP while you fight.")
	toggle(s, "Enabled", cfg.focus, "enabled")
	slider(s, "Range", cfg.focus, "range", 5, 80, " st", "The nearest player inside this range is your target.")
	slider(s, "Faded Opacity", cfg.focus, "opacity", 0, 100, "%", nil, 100)

	s = card("Visuals", "Right", "ESP Labels")
	slider(s, "Text Size", cfg.esp, "size", 10, 20, " px")
	toggle(s, "Name", cfg.esp, "name")
	toggle(s, "Gang Tag", cfg.esp, "gang")
	toggle(s, "Distance", cfg.esp, "dist")
	group(s, "Under the Box")
	toggle(s, "Fighting Style", cfg.esp, "style")
	toggle(s, "Kills", cfg.esp, "kills")
	toggle(s, "Cash", cfg.esp, "cash")

	-- Misc строится позже: лоадер зовёт buildUILate после всех buildUI, чтобы Whitelist из AutoDodge шёл первым в списке
	M.late = function()
		-- ================================================== Misc: Unlock Emotes
		s = card("Misc", "Right", "Unlock Emotes", "Opens every emote in the game's emote menu so you can add and play them. Only you see the ones you don't own.")
		s:Toggle({
			Name = "Enabled",
			Default = false,
			Callback = emoteUnlock,
		}, flag(s, "Enabled"))

		-- ================================================== Misc: Flips
		s = card("Misc", "Right", "Flips")
		s:Toggle({
			Name = "Unlock Flips",
			Default = false,
			Callback = flipUnlock,
		}, flag(s, "UnlockFlips"))
		note(s, "Opens the Flips pass: flip, open flip, twists and shuriken on their keys.")
		s:Toggle({
			Name = "Perfect Flips",
			Default = false,
			Callback = function(v)
				PF.on = v
			end,
		}, flag(s, "PerfectFlips"))
		note(s, "Tap the flip key from the ground: it holds and lets go for you, one clean flip.")

		-- ================================================== Misc: Atmosphere
		local lightEls = {}
		local PRESETS = {
			Noon = { 13, 3, 0, C3(0.47, 0.47, 0.49), C3(0.55, 0.59, 0.65) },
			Sunset = { 17.9, 2.2, 0.1, C3(0.35, 0.24, 0.27), C3(0.63, 0.39, 0.35) },
			Dawn = { 6, 2, 0, C3(0.39, 0.31, 0.35), C3(0.59, 0.43, 0.43) },
			Overcast = { 12, 1.8, -0.2, C3(0.39, 0.41, 0.43), C3(0.47, 0.49, 0.51) },
			Night = { 0, 1, -0.3, C3(0.12, 0.14, 0.24), C3(0.18, 0.22, 0.35) },
		}

		s = card("Misc", "Left", "Atmosphere", "Turning it off restores the original lighting.")
		master(s, function()
			return cfg.light.enabled
		end, function(v)
			cfg.light.enabled = v
			if not v then
				release("light")
			end
		end)
		s:Dropdown({
			Name = "Preset",
			Options = { "Noon", "Sunset", "Dawn", "Overcast", "Night" },
			Required = false,
			Callback = function(name)
				local p = PRESETS[name]
				if not p then
					return
				end
				local L = cfg.light
				L.time, L.brightness, L.exposure, L.ambient, L.outdoor = p[1], p[2], p[3], p[4], p[5]
				lightEls.time:UpdateValue(p[1])
				lightEls.brightness:UpdateValue(p[2])
				lightEls.exposure:UpdateValue(p[3])
				lightEls.ambient:SetColor(p[4])
				lightEls.outdoor:SetColor(p[5])
			end,
		}, flag(s, "Preset"))
		note(s, "Fills the values below.")
		group(s, "Time")
		lightEls.time = slider(s, "Clock Time", cfg.light, "time", 0, 24, " h", nil, 1, 1)
		toggle(s, "Time Cycle", cfg.light, "cycle")
		slider(s, "Cycle Speed", cfg.light, "speed", 5, 600, " min/min")
		group(s, "Light")
		lightEls.brightness = slider(s, "Brightness", cfg.light, "brightness", 0, 10, nil, nil, 1, 1)
		lightEls.exposure = slider(s, "Exposure", cfg.light, "exposure", -3, 3, nil, nil, 1, 1)
		lightEls.ambient = color(s, "Ambient", cfg.light, "ambient")
		lightEls.outdoor = color(s, "Outdoor Ambient", cfg.light, "outdoor")
		toggle(s, "Shadows", cfg.light, "shadows")

		s = card("Misc", "Right", "Fog")
		toggle(s, "Enabled", cfg.fog, "enabled", nil, function(v)
			if not v then
				release("fog")
			end
		end)
		slider(s, "Density", cfg.fog, "density", 0, 100, "%", nil, 100)
		slider(s, "Offset", cfg.fog, "offset", 0, 100, "%", "How far from the camera the fog starts.", 100)
		slider(s, "Glare", cfg.fog, "glare", 0, 10, nil, nil, 1, 1)
		slider(s, "Haze", cfg.fog, "haze", 0, 10, nil, nil, 1, 1)
		color(s, "Color", cfg.fog, "color")
		color(s, "Decay Color", cfg.fog, "decay")

		s = card("Misc", "Right", "Post Effects")
		toggle(s, "Bloom", cfg.bloom, "enabled", nil, function(v)
			if not v then
				release("bloom")
			end
		end)
		slider(s, "Bloom Intensity", cfg.bloom, "intensity", 0, 300, "%", nil, 100)
		slider(s, "Bloom Size", cfg.bloom, "size", 0, 60)
		slider(s, "Bloom Threshold", cfg.bloom, "threshold", 0, 300, "%", nil, 100)
		group(s, "Sun Rays")
		toggle(s, "Sun Rays", cfg.rays, "enabled", nil, function(v)
			if not v then
				release("rays")
			end
		end)
		slider(s, "Rays Intensity", cfg.rays, "intensity", 0, 100, "%", nil, 100)
		slider(s, "Rays Spread", cfg.rays, "spread", 0, 100, "%", nil, 100)
		group(s, "Color Grading")
		toggle(s, "Color Grading", cfg.grade, "enabled", nil, function(v)
			if not v then
				release("grade")
			end
		end)
		slider(s, "Grade Brightness", cfg.grade, "brightness", -50, 50, "%", nil, 100)
		slider(s, "Contrast", cfg.grade, "contrast", -100, 100, "%", nil, 100)
		slider(s, "Saturation", cfg.grade, "saturation", -100, 200, "%", nil, 100)
		color(s, "Tint", cfg.grade, "tint")

	end
end

function M.buildUILate()
	if M.late then
		M.late()
	end
end

function M.stop()
	-- ESP первым: дальнейшие шаги лезут в код игры, и их сбой не должен оставить рамки на экране
	for pl in ESP.items do
		espDestroy(pl)
	end
	if genv.__FIATMainStop == M.stop then
		genv.__FIATMainStop = nil
	end
	M.speedOn, M.jumpOn, M.sprintOn = false, false, false
	if sprintSet then
		setSprint(false)
		sprintSet = false
	end
	if M.fly.on then
		M.fly.on = false
		local _, root = body()
		if root then
			root.AssemblyLinearVelocity = ZERO
		end
	end
	RunService:UnbindFromRenderStep("MainStep")
	for _, c in M.conns do
		c:Disconnect()
	end
	table.clear(M.conns)
	for key in ATM.saved do
		release(key)
	end
	-- игровой EmoteController.stop лезет в код игры и урезает права потока: в отдельный, чтобы остальные модули выгрузились целиком
	task.spawn(emoteUnlock, false)
	task.spawn(flipUnlock, false)
	PF.on = false
end

return function()
	genv.__FIATMainStop = M.stop
	return { buildUI = M.buildUI, buildUILate = M.buildUILate, stop = M.stop }
end
