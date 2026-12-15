--!nonstrict
--[[
    AutoDodge — "fight in a town"

    Всё из клиентского дампа. Сервер в дампе отсутствует, поэтому всё про него — контракт, а не факт.

    Контракт
      CombatSwung{entity,kind,index,pitch}   единственный tell удара (S->C, broadcast)
      CombatLooked{entity,pitch}             обновления pitch прицела атакующего
      CombatHit{attacker,target,flags,...}   broadcast: видим удары ЧУЖИХ пар -> размеченная выборка
      Styles.windows[kind][index]/Speed      окна claim'а, секунды анимации
      CombatWeave(way) -> неуязвимость Config.Combat.Weave.Time после РЕГИСТРАЦИИ на сервере

    Часы. Все времена — одни глобальные часы (os.clock). S = момент приёма Swing сервером.
      Swung дошёл до нас:       tRecv = S + Ld                      Ld = RTT/2
      Server time T на экране:  T + Ld + PD                         PD = Repl.stats.playbackDelay
      Атакующий в момент S+ts:  экран, часы  tRecv + ts + PD
      Цель-чужой (откат на PD): экран, часы  tRecv + ts             (откат атакующего ≈ наш PD)
      Мы (откат на PD):         наша позиция в часы  tRecv - Ld + ts - PD
      Weave доходит до сервера в S + A  =>  шлём в  tRecv + A - RTT

    Запуск: сам по себе (loadfile) — клавиши из cfg.keys; через лоадер — чанк возвращает функцию (Lib, Core) с buildUI/stop,
    клавиши выключаются, их заменяют кейбинды UI.

    Дебаг. cfg.logFile пишет JSONL в workspace executor'а (путь печатается при загрузке):
      boot / ping / swing / decision / hit / swingEnd / weave
    swingEnd содержит post-hoc геометрию по ФАКТИЧЕСКИМ траекториям против фактических CombatHit —
    по нему видно, где ошибается геометрия, а где предикт/тайминг.
]]

-- перезапуск: прошлый экземпляр кладёт в getgenv().__AutoDodge функцию выгрузки
local ENV = getgenv()
if ENV.__AutoDodge then
	ENV.__AutoDodge()
	ENV.__AutoDodge = nil
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local StatsService = game:GetService("Stats")
local Workspace = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")

local LocalPlayer = Players.LocalPlayer
while not LocalPlayer:GetAttribute("ClientStarted") do
	task.wait(0.25) -- до старта клиента игры контроллеров ещё нет (лоадер может запустить нас раньше)
end

local clock = os.clock
local huge = math.huge
local mmax, mmin, msqrt, mrad, mdeg = math.max, math.min, math.sqrt, math.rad, math.deg
local mcos, msin, matan2 = math.cos, math.sin, math.atan2
local mabs, mfloor, mceil = math.abs, math.floor, math.ceil
local band = bit32.band
local V3 = Vector3.new

-- ============================================================ game modules

local function need(parent, name)
	local inst = parent:WaitForChild(name, 10)
	assert(inst, "[AutoDodge] missing " .. name)
	return inst
end

local Shared = need(ReplicatedStorage, "Shared")

-- Игра убирает PlayerScripts после старта: контроллеры берём из загруженных модулей
local function controller(name)
	for _, m in getloadedmodules() do
		if m.Name == name and m:IsA("ModuleScript") then
			return require(m)
		end
	end
	error("[AutoDodge] controller not found: " .. name)
end

local Packets = require(need(Shared, "Packets"))
local Styles = require(need(Shared, "Styles"))
local Config = require(need(Shared, "Config"))
local PlayerData = require(need(Shared, "PlayerData"))
local Codec = require(need(Shared, "CharacterCodec"))
local Net = require(need(need(ReplicatedStorage, "Packages"), "Net"))

local Combat = controller("CombatController")
local Repl = controller("CharacterReplicationController")
local Move = controller("MovementController")

local CC = Config.Combat
local WEAVE = CC.Weave
local REPL_STATS = Repl.stats

-- ============================================================ tunables

local cfg = {
	enabled = true,
	model = "New", -- веса логистической модели: "New" | "Old" (см. MODEL)
	chance = 1, -- доля замахов по нам, на которые реагируем (weave и уход)
	fov = { angle = 360 }, -- уворот только от атакующих в этом секторе перед персонажем; 360 = от всех
	panel = true, -- панель статистики (видна, пока идёт фарм)
	dryRun = false, -- считать и логировать, weave не слать (ворота canAct/кулдаун тоже не режут)

	logLevel = 3, -- 0 выкл, 1 decision/hit, 2 + swing/swingEnd, 3 + посэмпловая геометрия по нам
	logFile = true,
	logMaxBytes = 40 * 1024 * 1024,

	watchRange = 150, -- чужие драки дальше этого от нас не разбираем (XZ)
	horizon = 40, -- swing ближе этого (XZ, + lunge) может вызвать weave

	hitRadius = 1.0, -- радиус тела сверх sweepR (подгонка оракулом по чужим дракам); нужен Agent'у для зазора
	pDodge = 0.4, -- порог P(contact) для weave; выбирается по цене (FP = кулдаун 0.7с, FN = урон), см. train_dodge.py
	-- порог по цене пропуска: M1 6 урона (в голову 9), тяжёлый 15 (23), граб-слэм 22-25 + контроль. Из pDodge=0.4 для M1 цена
	-- ложного weave ~4 урона-эквивалента -> по формуле P/(1-P) = цена/урон порог тяжёлого ~0.21, граба ~0.14; берём мягче
	-- (кулдаун 0.7с сам по себе открывает под следующий удар): тяжёлые и грабы доджим раньше
	profile = { reflex = 0.30, feint = 0.18, danger = 0.35, minN = 4 }, -- пороги иконок профиля врага (Reflex: реакция с; Feint: доля отмен; Danger: сдвиг atkBias.b)
	reserveBand = 0.15, -- M1 с P в [порог, порог+band) не тратит weave, если следом (за Weave.Every) идёт тяжёлый/граб по нам
	whitelist = { enabled = true, names = {}, gang = true, allies = false, dodgeGrabs = true },
	stunBuffer = 0.145, -- додж в слоу-мо (наш стан после увёрнутого нашего удара): weave принимается, если до конца стана <= stunBuffer + rtt/2 (по логам: остаток <=0.2с -> 70-88% slip, >0.2с -> почти всегда хит)
	pDodgeHeavy = 0.25,
	pDodgeGrab = 0.22,
	diveWindow = { 0.04, 0.30 }, -- окно claim дайв-граба от tell (с), по логам
	grabWatch = 14, -- радиус слежения за грабером без tell (Dive.From = 16 — скорость, а не радиус)
	reserveGrabBand = 0.3, -- M1 с P в [порог, порог+band) не тратит weave, если рядом бежит враг с готовым грабом
	meLag = 1.0, -- множитель RTT в откате НАШЕЙ истории на сервере (гипотеза: сервер ставит сэмплы по min-смещению)
	dampTau = 0.25, -- затухание скорости при экстраполяции позиций (с)
	shieldRadius = 1.0, -- Spherecast бьёт первого на луче: ближний противник в этом зазоре закрывает дальнего
	bodyLow = 2.4, -- HRP -> ноги
	bodyHigh = 1.5, -- HRP -> голова
	lungeScale = 0.8,

	marginBase = 0.02, -- запас прихода weave до окна: base + k * jitter
	marginJitter = 0.5,
	claimLagHi = 0.11, -- claim ложится в [ws, ws+lag]; p95 по выборке чужих драк (analyze_dodge.py), не гипотеза

	trackLog = true, -- непрерывные треки пар в отдельный файл (_tk.jsonl): обучение модели «замахнётся через 0.2-0.4с»
	trackEvery = 0.1,
	trackRange = 30, -- пишем сущности, у которых есть сосед ближе этого (XZ)
	grabs = true, -- Grab/dive как отдельный источник угроз (tell = GrabTried)
	metaEvery = 0.5, -- обновление Protected/SafeZone/стилей (Roblox-вызовы вне горячего пути)
	dodgeWhilePunching = true, -- weave рвёт собственный удар

	-- Фейк = weave атакующего после начала замаха и до claim: удар отменяется (по логам хит 0-6% вместо ~58%).
	-- Наш weave нужно слать как можно ПОЗЖЕ (последний безопасный приход), чтобы успеть увидеть чужой weave.
	stunBypass = true, -- ЭКСПЕРИМЕНТ: в стане (наш удар увернули) игра запрещает weave на клиенте; снимаем клиентский запрет на вызов, сервер решит сам
	lateFire = true,
	holdBack = 0.08, -- приход нашего weave не позже ws - holdBack (самый ранний claim = ws-0.04, + запас на кадр/джиттер)
	cancelSlack = 0.03, -- чужой weave, увиденный не позже ws+slack, отменяет окно (по данным срез на ~ws+0.02..0.03)
	biasEta = 0.25, -- онлайн-сдвиг logit(P) на атакующего: ловит систематических байтеров (по логам: у них резидуал -0.25..-0.29)
	biasMinN = 5, -- применяем после стольких наблюдений
	fakePrior = 0.07, -- априорная доля отменённых замахов (по выборке), вес prior в наблюдениях
	fakePriorN = 6,
	agent = {
		enabled = true, -- уход/стрейф вместо weave: решение weave принимается поздно и видит уже сдвинутую позицию
		pTrigger = 0.35, -- P(contact) от которого Agent вообще рассматривает уход
		margin = 0.6, -- запас сверх радиуса попадания (неточность прицела/прогноза), стады
		minGain = 0.3, -- уходим и без полного спасения (clr > 0), если курс даёт хотя бы столько стадов зазора против «стоять»
		replanEvery = 0.05, -- пересчёт курса, с
		tau = 0.2, -- постоянная разгона (замер: спринт 21 ст/с даёт 16.6 стада за 1с), с
		sprint = true, -- форсировать спринт на время ухода (флаг u21 в MovementController)
		latency = 0.04, -- от решения до начала движения (кадр + ввод), с
		turnRate = 14, -- рад/с: плавный поворот курса, чтобы не дёргаться как бот
		-- Стрейф = нелинейное движение (джук): курс не прямая, а зигзаг со случайным ритмом поверх плана/подхода
		juke = true,
		jukeAmp = 0.6, -- рад (~34°): отклонение курса в сторону
		jukeMin = 0.14, -- с: как часто меняется сторона (случайно между min и max)
		jukeMax = 0.34,
		jukeSlack = 0.5, -- при уходе джук только если зазор плана (стады) заметно > 0.2; на пороге идём прямо
		overrideUser = false, -- ассист: когда игрок сам жмёт WASD, курс не перехватываем
		edgeCheck = true, -- не уводить с обрыва / в стену
	},
	autoEquip = true, -- weave невозможен без кулаков (canAct = false): при предсказанной угрозе достаём их

	-- Контратака: punch() ставит СВОЙ кулдаун (u15 в CombatController) в момент замаха, а не в момент claim —
	-- значит он срабатывает и на фейк/байт (weave-отмену). До конца этого кулдауна атаковать он физически не может
	-- (ни тем же, ни новым замахом), поэтому пунш на нём в этом окне гарантированно безответный. Формула кулдауна —
	-- точная копия punch() (Config.Combat.Light/Heavy.Rest|Next + Out, не оценка).
	counter = {
		enabled = true,
		range = 7, -- автонацеливание punch() берёт ближайшего в конусе взгляда на Reach+1.5 ~ 7.1
		minGap = 0.35, -- не долбить punch() каждый кадр, пока окно открыто
		heavy = true, -- тяжёлый, если успеваем его claim до того, как у врага вернётся додж (см. AS.pickKind)
		heavyMargin = 0.05,
		pursue = 22, -- враг в окне контратаки дальше chase.range, но ближе этого: начинаем бежать к нему сразу (не ждём замаха)
		combo = true, -- длинное окно: M1, затем тяжёлый (21 урона вместо 15), если второй удар после кулдауна M1 ещё успевает
		iframeMargin = 0.02, -- запас после i-frame его weave (его пинг неизвестен)
		lockMargin = 0.05, -- M1 по noDodge-окну только если наш claim придёт раньше конца его кулдауна на столько (его пинг неизвестен)
		rotate = "instant", -- разворот скриптового удара: "snap" = один раз выставить CFrame (игра может вернуть yaw), "instant" = ещё и удерживать (Move.face) до твоего движения
		instantHold = 4, -- предохранитель instant: максимум секунд удержания без твоего ввода
		approach = false, -- цель вне досягаемости: идём к ней ВО ВРЕМЯ замаха (ходьба 8 ст/с), claim уйдёт с уже сокращённой дистанции
		face = { enabled = false, range = 9, hold = 0.5 }, -- опция: ассист-поворот к цели на время ТВОЕГО замаха (Move.face; yaw решает клиент); скриптовые удары не трогает
		chase = {
			enabled = true, -- ассист-подход к цели, ПОКА ты сам атакуешь (интент), а не сам по себе
			range = 14, -- дальше не подходим
			stopDist = 3.0, -- у цели останавливаемся
			intent = 0.7, -- сколько секунд после последнего удара (твоего или скрипта) считается «атакую»
			cone = 0.35, -- dot взгляда: цель должна быть более-менее перед тобой
		},
	},

	-- Бэктрэк атаки: CombatClaim.viewTime = АБСОЛЮТНОЕ серверное время (мс), на которое сервер берёт позицию цели (родной
	-- claim шлёт getViewTime() = время показанной картинки). Луч (origin, direction) шлём мы: берём точку истории цели и честно
	-- называем её время. Claim доходит через rtt, сервер откатывает не дальше Config.Hitbox.MaxRewind, а время новее последнего
	-- снапшота = его «настоящее», которого мы ещё не видели (экстраполяция).
	-- Круг радиуса твоих атак на уровне ног
	radius = { enabled = true, size = CC.Reach, alpha = 0.32, marker = false }, -- marker: звёздочка на краю по взгляду корпуса
	-- Кейбинды (InputBegan, не при открытом чате/UI): стиль бэктрэка, стиль TargetESP, круг радиуса
	keys = { style = Enum.KeyCode.F6, esp = Enum.KeyCode.F7, radius = Enum.KeyCode.F8, limit = Enum.KeyCode.F9, icons = Enum.KeyCode.F10, hitfx = Enum.KeyCode.RightBracket, farm = Enum.KeyCode.P, panel = Enum.KeyCode.F4, whitelist = Enum.KeyCode.BackSlash, grab = Enum.KeyCode.U, strafe = Enum.KeyCode.Y, hitSound = Enum.KeyCode.Semicolon, dodgeSound = Enum.KeyCode.Quote, bait = Enum.KeyCode.J, spin = Enum.KeyCode.K, assist = Enum.KeyCode.L, kite = Enum.KeyCode.N },
	-- автограб (работает и без фарма) родным GrabController: из стойки досягаемость ~6 стадов, дайв с разбега ~13. Перезарядка 30с,
	-- после нажатия нельзя weave (Miss 0.9 / Rest 1.7с), поэтому только когда по нам не бьют
	grab = {
		auto = true,
		counter = true, -- вместо контры: враг не может увернуться всё окно захвата (стан, weave на кулдауне, без кулаков)
		finish = true, -- добивать захватом
		killHp = 22, -- HP, с которых slam убивает: после обновления захваты бьют 22-27
		comboHp = 36, -- до стольких HP берём ради связки «граб + тяжёлый по лежачему», если украсть килл некому
		thiefRange = 16, -- столько стадов вокруг жертвы должно быть пусто для связки
		downFor = 1.42, -- запасное значение, пока нет пакета GrabBegan: до обновления 1631 лежачего бить можно было с ~1.35с после слэма (Grab.Down = 1.4); теперь см. AS.grabDown
		dive = false, -- дайв с разбега по убегающему: по логам дошло до захвата 3 из 33 (из стойки — 54 из 54)
		diveCut = 1.6, -- потолок, на сколько стадов укорачиваем клиентский хитбокс дайва (сервер видит нас позади на rtt/2)
		forge = true, -- если родной хитбокс граба никого не поймал, слать свой GrabClaim с откатом/прогнозом
	},
	-- «чужой удар, наш килл»: держимся у раненого, которого бьёт кто-то другой, замах начинаем под чужой, claim шлём в момент,
	-- когда чужой удар подтверждён
	snipe = {
		enabled = true,
		hold = 4.5, -- дистанция ожидания (стадов): в досягаемости, но не вплотную
		spare = 12, -- ждём, пока у жертвы HP не больше «наш тяжёлый + это» (один чужой удар доведёт до нашего)
		maxWait = 6, -- с, дольше не караулим
	},
	-- сейф в банке (Packets.BankMove): сервер проверяет дистанцию до кассира (из 136 стадов отвечает code 2, телепорт откатывает),
	-- поэтому идём пешком; после смерти спавнимся у банка. Банк закрывается на 5 минут каждые 15
	bank = {
		enabled = true,
		walkMin = 1500, -- столько «лишних» денег на руках — идём в банк прямо сейчас
		near = 40, -- банк ближе этого: сдаём мимоходом (если никто не на нас или своего HP мало)
		detour = 8, -- по пути в банк отвлекаемся на раненого, только если он ближе этого
		min = 300, -- после смерти: если на руках было хотя бы столько, спавнимся у банка и сдаём
	},
	-- Финт/отмена своего удара через weave (CombatController.weave: стопит анимацию, чистит буфер клика u19, ставит кулдаун 0.7с).
	-- double: второй клик в течение doubleWindow, пока замах ещё до окна claim, = отмена. Для врага (и чужого скрипта) это замах, которого не будет.
	feint = {
		enabled = true,
		double = false, -- отмена вторым кликом
		follow = true, -- после отмены сразу бить снова, как только отпустит кулдаун punch(); если враг доджнул — тяжёлый, когда успевает
		doubleWindow = 0.3,
		way = "auto", -- "auto" = в сторону твоего движения (влево/вправо/назад; стоишь или идёшь вперёд — назад); или 1 лево / 2 право / 3 назад
		lead = 0.03, -- запас до открытия окна claim: swing и weave идут одним путём (rtt сокращается), нужен лишь запас на джиттер
	},
	-- AutoBuy: ролл за игровой кэш (Packets.RollBuy what=0; what>0 — это Robux-продукты, их не трогаем никогда)
	autoBuy = { enabled = true },
	-- помощник ручной игры (работает, когда фарм выключен): финт на твоих лёгких ударах "smart" (по тем, кто доджит) | "always" | "off",
	-- прыжок с вынутыми кулаками (убрать, прыгнуть, достать обратно)
	assist = { feint = "smart", jumpMacro = true },
	-- стрейф вокруг цели, пока идёт твоя или скриптовая атака (ручная игра; клавиша Y). Держишь WASD — не вмешивается
	strafe = { enabled = true, range = 8, keep = 3.6 },
	-- свои звуки попадания и удачного уворота; muteHit/muteDodge: глушить игровой звук того же события ближе muteRange стадов
	sound = { hitVolume = 3, dodgeVolume = 3, muteHit = false, muteDodge = false, muteRange = 9 },
	-- AutoFarm (выключен при загрузке, включается клавишей/тумблером): сам выбирает цель, подходит, давит и бьёт, после смерти спавнится
	farm = {
		enabled = false, -- включать клавишей P (cfg.keys.farm)
		-- цель выбирается по «секундам до его смерти» = добежать + доколоть HP; раненый рядом выигрывает у целого
		dps = 10, -- наш урон в секунду по одной цели (замер по логу: 11.2 за попадание, раз в 1.16с)
		runSpeed = 20, -- с какой скоростью мы реально догоняем
		-- добивание: килл = деньги, раненого не отпускаем
		hunterKeep = 180, -- с: банду, которая бьёт только нас, обходим столько после последнего подтверждения
		hunterNear = 18, -- охотник ближе этого считается «вплотную» (для отхода), даже если смотрит не на нас
		finishHp = 0.35, -- доля HP, ниже которой враг «на добивании»
		finishGiveUp = 20, -- с без сближения, прежде чем всё-таки бросить
		engage = 3.6, -- дистанция давления (досягаемость удара 5.6): ближе не лезем, кружим
		openDelay = 0.2, -- сколько стоим в досягаемости без окна, прежде чем начать самим
		-- доли увёрнутых контактов по всем нашим и чужим ударам (99k контактов: в среднем 0.12; у кого было 0, дальше 0.055; у кого >=0.25, дальше 0.26)
		dodger = 0.15, -- от такой доли: фейк, затем удар в кулдаун его weave
		easy = 0.05, -- меньше этой: открываем сразу тяжёлым
		holdTime = 3, -- с: минимум держим выбранную цель
		foes = 3, -- столько нападающих сразу -> не деремся при любом HP
		pairHp = 0.5, -- двое нападающих: бежим только если своего HP меньше
		retreatHp = 0.25, -- своё HP ниже -> бегаем и хилимся до +0.1; деремся только если он один и не здоровее нас
		respawn = true,
		respawnDelay = 1.2,
		pathfind = true, -- обход стен через PathfindingService, когда цель не видно
		fightWindow = 8, -- с: кто замахивался/получал удар недавно — "дерётся"; не дерущихся берём, только если таких нет
		maxClimb = 14, -- цель выше нас на столько стадов (высотка) — не берём
		giveUp = 8, -- с без приближения к цели -> откладываем её на ignore секунд (дом, крыша, забор)
		loot = true, -- деньги с убитого (LootOffer) забираем раньше любой драки
		ignore = 30,
		doors = true, -- открывать двери (Packets.DoorUse), когда путь не находится или застряли у двери
	},
	-- Breadcrumbs: частицы или лента там, где субъект только что был. target — текущая цель (TargetESP), self — ты
	crumbs = {
		target = { enabled = false, style = "particles", at = "head", range = 12, shape = "stars", motion = "scatter", size = 1, count = 150, density = 1, life = 1, speed = 1 },
		self = { enabled = false, style = "particles", at = "feet", range = 12, shape = "stars", motion = "scatter", size = 1, count = 150, density = 1, life = 1, speed = 1 },
	},
	backtrack = {
		enabled = true,
		dropNative = true, -- глотать родной claim, пока ждёт форжженый (скриптовый удар)
		maxAge = 0, -- 0 = MaxRewind - margin; > 0 = тест лимита отката (с), см. AS.maxAge
		extrapolate = true, -- бить в прогноз (серверное «сейчас» на момент прихода claim'а)
		lead = "auto", -- у бегущего: false = сначала прошлая позиция, true = сначала прогнозная, "auto" = по ситуации и попаданиям (AS.leadFor)
		leadSpeed = 8,
		slack = 0.35, -- предпочитаем точку с запасом до края досягаемости (стад): на самом краю удар срывается от джиттера
		reachBoost = 3, -- на сколько стадов дальше Reach можно бить: origin claim'а сдвигается к цели (сервер допускает Config.Hitbox.OriginTolerance = 6; в логе 1631 принят сдвиг 3.8: 4 из 6 дошли)
		searchStep = 0.03, -- шаг перебора истории цели, с (меньше = точнее и дороже)
		margin = 0.05, -- запас под MaxRewind (задержка кадра/флаша не должна вытолкнуть нас за кламп)
		visualize = true,
		visTime = 0.85,
		ghostRange = 12, -- дальше (стад до цели) призраки скрыты и не стоят ничего
		ghostCount = 5, -- призраков всего (1..10): прошлое и серверное будущее делятся по длине окон; цена линейна (4 шт ~ -30 fps при 100)
		ghostHz = 20, -- частота обновления поз призраков, Гц (замер 4 призраков: 30 Гц -> 10 Гц = -0.8 мс)
		ghostAccessories = true, -- клонировать и аксессуары (+draw call'ы)
		esp = true, -- TargetESP вокруг цели
		hitParticles = true,
		hitCount = 1, -- множители HitParticles: сколько штук, скорость разлёта, сколько живут
		hitSpeed = 1,
		hitLife = 1,
		icons = { NoDodge = true, Rewind = true, Reflex = true, Feint = true, Danger = true }, -- какие состояния врага показывать
		ghosts = true, -- постоянные призраки истории цели (0..MaxRewind) + прицел "куда бить"
		espMode = "stars", -- TargetESP: "stars" (звёзды кружат) | "circle" (Jello: кольцо от головы до ног и обратно) | "starorbit" (звёзды на орбите, соединённые тонкой линией)
		outline = true, -- Highlight-контур цели (-2..3 fps)
		espBlur = false, -- размытие маркера TargetESP вдоль движения
		espBlurLen = 1, -- длина размытия (множитель выдержки)
		espStroke = false, -- тонкий тёмный контур маркера, чтобы не сливался с остальной отрисовкой
		iconStyle = "glass", -- иконки состояний: "tile" = 3D-плитки в ViewportFrame, "glass" = стеклянные капли (Drawing Image, без ViewportFrame; падают без деформаций; F10)
		ghostDelay = 0.25, -- призраков новой цели клонируем только после стольких секунд её удержания (в толпе цель мигает: клон+destroy = просадка)
		hitFx = "drops", -- HitParticles: drops | shards | stars | comets | sparks | confetti | embers | lightning | shockwave | mix (клавиша ])
		style = "ghost", -- стиль бэктрэка: "ghost" (чамсы) | "box" (3D-рамки) | "both"
		ghostMinMove = 2.0, -- призрак ближе этого (стадов, по XYZ) к ЛЮБОМУ уже показанному (в т.ч. к живой модели) не рисуем: слои ViewportFrame друг на друге = overdraw и провал FPS; 0 = всегда все
		espSize = 1.0,
		espSpeed = 1.0,
		assistMine = true, -- бэктрэк и на ТВОИ удары: если локальный claim не ушёл, а цель недавно была в досягаемости — досылаем
		mineDelay = 0.012, -- ждём родной claim столько секунд от начала окна (1-2 кадра), потом форжим
	},
}

-- ============================================================ util / log

local function r3(x)
	if x ~= x or x == huge or x == -huge then
		return 0
	end
	return math.floor(x * 1000 + 0.5) / 1000
end

local function r2(x)
	if x ~= x or x == huge or x == -huge then
		return 0
	end
	return math.floor(x * 100 + 0.5) / 100
end

-- r3 для необязательного поля лога: nil остаётся nil (ключ в JSON не пишется)
local function r3n(x)
	if x then
		return r3(x)
	end
	return nil
end

local function v3(x, y, z)
	return { r3(x), r3(y), r3(z) }
end

local logPath, tkPath = nil, nil
local tkBuf, tkBytes = {}, 0
local logBuf, logBytes, logDropped = {}, 0, 0
local nextFlushAt = clock() + 1 -- первая запись не раньше, чем лоадер успеет выставить свои настройки логов

local function openLogs()
	if #logBuf > 0 and not logPath then
		logPath = string.format("autododge_%d.jsonl", os.time())
		writefile(logPath, "")
		print("[AutoDodge] log -> workspace/" .. logPath)
	end
	if #tkBuf > 0 and not tkPath then
		tkPath = string.format("autododge_%d_tk.jsonl", os.time())
		writefile(tkPath, "")
	end
end

local function emit(level, ev, data)
	if level > cfg.logLevel or not cfg.logFile then
		return
	end
	if logBytes > cfg.logMaxBytes then
		logDropped += 1
		return
	end
	data.ev = ev
	data.t = r3(clock())
	local line = HttpService:JSONEncode(data)
	logBuf[#logBuf + 1] = line
	logBytes += #line + 1
end

local function emitTk(data)
	if not (cfg.trackLog and cfg.logFile and cfg.logLevel > 0) or tkBytes > 200 * 1024 * 1024 then
		return
	end
	local line = HttpService:JSONEncode(data)
	tkBuf[#tkBuf + 1] = line
	tkBytes += #line + 1
end

local function flush()
	openLogs()
	if tkPath and #tkBuf > 0 then
		local chunk = table.concat(tkBuf, "\n") .. "\n"
		table.clear(tkBuf)
		appendfile(tkPath, chunk)
	end
	if logPath and #logBuf > 0 then
		local chunk = table.concat(logBuf, "\n") .. "\n"
		table.clear(logBuf)
		appendfile(logPath, chunk)
	end
end

local stats = {
	swings = 0,
	windows = 0,
	predictedHit = 0,
	fired = 0,
	failed = 0,
	yielded = 0,
	shielded = 0,
	skipNoHit = 0,
	skipCooldown = 0,
	skipLate = 0,
	skipFake = 0,
	skipBlocked = 0,
	slipped = 0,
	hurt = 0,
	hits = 0, -- CombatHit любых пар
	grabTried = 0,
	grabbed = 0, -- нас схватили (GrabBegan victim = мы)
	equipped = 0, -- автоэкип кулаков
	errors = 0, -- исключения в слушателях (текст в логе, ev=error)
	swungSeen = 0,
	noTrack = 0,
	tooFar = 0,
	countered = 0, -- панч в их гарантированный кулдаун (см. counterConsider)
	backtracked = 0, -- форжженый CombatClaim с инфлированным viewTime (см. processBacktrack)
}

-- ============================================================ trajectory tracker

local RING = 256
local tracks = {}
local myId = nil

local function newTrack()
	return {
		n = 0,
		h = 0,
		t = table.create(RING, 0),
		x = table.create(RING, 0),
		y = table.create(RING, 0),
		z = table.create(RING, 0),
		lx = table.create(RING, 0),
		lz = table.create(RING, 0),
		ag = table.create(RING, 0), -- возраст записи в снапшоте, мс (только src == snap)
		ageEma = nil, -- EMA возраста: оценка upstream-задержки игрока
		seen = 0,
	}
end

local function push(ent, now, root)
	local tr = tracks[ent]
	if not tr then
		tr = newTrack()
		tracks[ent] = tr
	end
	local cf = root.CFrame
	local p, lv = cf.Position, cf.LookVector
	local h = tr.h % RING + 1
	tr.h = h
	tr.t[h], tr.x[h], tr.y[h], tr.z[h], tr.lx[h], tr.lz[h] = now, p.X, p.Y, p.Z, lv.X, lv.Z
	if tr.n < RING then
		tr.n += 1
	end
	tr.seen = now
end

-- скорость и угловая скорость по хвосту истории (окно >= 0.1с)
local function tailRates(tr)
	local h, n = tr.h, tr.n
	local T = tr.t
	local j = h
	for _ = 2, n do
		j = (j - 2) % RING + 1
		if T[h] - T[j] >= 0.1 then
			break
		end
	end
	local span = T[h] - T[j]
	if span < 0.02 then
		return 0, 0, 0
	end
	local vx, vz = (tr.x[h] - tr.x[j]) / span, (tr.z[h] - tr.z[j]) / span
	local ax, az, bx, bz = tr.lx[j], tr.lz[j], tr.lx[h], tr.lz[h]
	local w = matan2(ax * bz - az * bx, ax * bx + az * bz) / span
	w = w > 12 and 12 or (w < -12 and -12 or w)
	return vx, vz, w
end

-- позиция/взгляд/скорость сущности в часы c (интерполяция по истории, экстраполяция вперёд)
-- возвращает x,y,z, lx,lz (нормированный flat look), vx,vz  или nil
local function sampleAt(ent, c)
	local tr = tracks[ent]
	if not tr or tr.n == 0 then
		return nil
	end
	local h, T = tr.h, tr.t
	local x, y, z, lx, lz, vx, vz
	if c >= T[h] then
		local rvx, rvz, w = tailRates(tr)
		local dt = mmin(c - T[h], 0.6)
		local tau = cfg.dampTau
		local k = tau * (1 - math.exp(-dt / tau)) -- интеграл затухающей скорости
		x, y, z = tr.x[h] + rvx * k, tr.y[h], tr.z[h] + rvz * k
		local th = w * dt
		local cs, sn = mcos(th), msin(th)
		lx, lz = tr.lx[h] * cs - tr.lz[h] * sn, tr.lx[h] * sn + tr.lz[h] * cs
		vx, vz = rvx, rvz
	else
		local i = h
		local found = false
		for _ = 2, tr.n do
			local j = (i - 2) % RING + 1
			if T[j] <= c then
				local span = T[i] - T[j]
				local a = span > 1e-6 and (c - T[j]) / span or 1
				x, y, z = tr.x[j] + (tr.x[i] - tr.x[j]) * a, tr.y[j] + (tr.y[i] - tr.y[j]) * a, tr.z[j] + (tr.z[i] - tr.z[j]) * a
				lx, lz = tr.lx[j] + (tr.lx[i] - tr.lx[j]) * a, tr.lz[j] + (tr.lz[i] - tr.lz[j]) * a
				vx, vz = span > 1e-6 and (tr.x[i] - tr.x[j]) / span or 0, span > 1e-6 and (tr.z[i] - tr.z[j]) / span or 0
				found = true
				break
			end
			i = j
		end
		if not found then
			x, y, z, lx, lz, vx, vz = tr.x[i], tr.y[i], tr.z[i], tr.lx[i], tr.lz[i], 0, 0 -- глубже истории
		end
	end
	local m = msqrt(lx * lx + lz * lz)
	if m > 0.01 then
		lx, lz = lx / m, lz / m
	else
		lx, lz = 0, 1
	end
	return x, y, z, lx, lz, vx, vz
end

-- сырые снапшоты (CharacterSnapshots) приходят раньше отображения на playbackDelay (~90мс):
-- история по ним = позиции на время сервера в «оси прихода» (серверное время + мин. задержка)
local HEADER, RECSZ, AGESTEP = Codec.HeaderSize, Codec.RecordSize, Codec.AgeStep
local readRecord, unpackPosition, unpackYaw = Codec.readRecord, Codec.unpackPosition, Codec.unpackYaw
local breadu32 = buffer.readu32

local function onSnapshots(buf, off, len)
	local now = clock()
	local base = (breadu32(buf, off) + REPL_STATS.latency) * 0.001
	local p = off + HEADER
	for _ = 1, (len - HEADER) // RECSZ do
		local id, qx, qy, qz, qyaw, meta = readRecord(buf, p)
		p += RECSZ
		if id ~= myId then
			local t = base - (meta % 32 * AGESTEP) * 0.001
			local tr = tracks[id]
			if tr and tr.src ~= "snap" then
				tracks[id], tr = nil, nil -- переходим с экранных позиций на сетевые: ось другая
			end
			if not tr then
				tr = newTrack()
				tr.src = "snap"
				tracks[id] = tr
			end
			if tr.n == 0 or t > tr.t[tr.h] then
				local x, y, z = unpackPosition(qx, qy, qz)
				local yaw = unpackYaw(qyaw)
				local h = tr.h % RING + 1
				tr.h = h
				local age = meta % 32 * AGESTEP
				tr.t[h], tr.x[h], tr.y[h], tr.z[h], tr.lx[h], tr.lz[h] = t, x, y, z, -msin(yaw), -mcos(yaw)
				tr.ag[h] = age
				tr.ageEma = tr.ageEma and tr.ageEma + (age - tr.ageEma) * 0.03 or age
				if tr.n < RING then
					tr.n += 1
				end
			end
			tr.seen = now
		end
	end
end

local function trackStep(now)
	local l = Repl.getLocal()
	myId = l and l.id or nil
	if l and l.root and l.root.Parent then
		push(l.id, now, l.root)
	end
	for _, r in Repl.getRemotes() do
		local root = r.root
		local tr = tracks[r.id]
		if root and root.Parent and not (tr and tr.src == "snap") then
			push(r.id, now, root) -- запасной путь, пока нет снапшотов
		end
	end
end

-- ============================================================ geometry

local EPS = 1e-8

local function clamp01(x)
	return x < 0 and 0 or (x > 1 and 1 or x)
end

-- Квадрат расстояния между лучом атаки P(s) = a + d*s (s in [0,1]) и вертикальным отрезком тела
-- {x = tx, z = tz, y in [y0, y0+H]}. Скаляры, без аллокаций (Ericson 5.1.9, второй отрезок вертикален).
-- Возвращает d2 и s (доля луча до точки сближения).
local function raySeg2(ax, ay, az, dx, dy, dz, tx, y0, tz, H)
	local rx, ry, rz = ax - tx, ay - y0, az - tz
	local a = dx * dx + dy * dy + dz * dz
	local e = H * H
	local f = H * ry
	local c = dx * rx + dy * ry + dz * rz
	local b = H * dy
	local denom = a * e - b * b
	local s = denom > EPS and clamp01((b * f - c * e) / denom) or 0
	local t = (b * s + f) / e
	if t < 0 then
		t, s = 0, clamp01(-c / a)
	elseif t > 1 then
		t, s = 1, clamp01((b - c) / a)
	end
	local px, py, pz = rx + dx * s, ry + dy * s - H * t, rz + dz * s
	return px * px + py * py + pz * pz, s
end

-- ============================================================ model

-- Логистическая модель P(contact | признаки на момент решения). Генерируется train_dodge.py.
-- Порядок весов = порядок vec(); delta — глобальный приор отката цели (RTT атакующего + PD), с.
-- MODEL BEGIN
-- New: 53 282 строки после обновления игры (13.12). Old: 81 337 строк до него. b у New сдвинут на +0.419: при тех же порогах ловит
-- столько же, сколько Old (иначе слайдеры значили бы другое). На новых логах AUC 0.893 против 0.889
local MODEL = {
	delta = 0.25,
	New = {
		w = { -0.3577, -0.0076, -0.1699, -0.4611, 0.0469, 0.2748, -0.2538, 0.1105, -0.1931, 0.3140, 0.1755, -0.5740, 0.6750, -0.1930, 1.0069, -1.2097, 1.2207 },
		b = 0.5686,
	},
	Old = {
		w = { -0.3827, 0.0754, -0.1947, -0.3604, 0.0572, 0.2419, -0.2459, 0.0659, -0.2387, 0.1706, 0.2820, -0.3622, 0.0542, -0.2269, 0.9788, -1.3461, 0.6585 },
		b = 1.0001,
	},
}
-- MODEL END

local function clamp(x, lo, hi)
	return x < lo and lo or (x > hi and hi or x)
end

-- ============================================================ swing records

local swings = {} -- живые (до swingEnd)
local lastSwing = {} -- [ent] = последний sw
local swingSeq = 0
-- Суть сбива не в том, что он не сможет ударить в ответ, а в том, что ОН НЕ МОЖЕТ ЗАДОДЖИТЬ: додж = weave(),
-- у него свой кулдаун Config.Combat.Weave.Every (0.7с), ставится сразу по его CombatWeaved (который мы видим на
-- ЛЮБОМ, не только по нашим угрозам — см. onWeaved). Додж-байт = он только что потратил это окно.
local weaveLock = {} -- [ent] = момент, когда у него снова появится weave
local nextCounterAt = 0
-- состояние ассиста одной таблицей (у главного чанка Luau лимит 200 локалов — новые top-level local не плодим)
local AS = { toastMsg = nil, toastAt = -9, wAt = {}, swAt = {}, lastSwing = -9, lastPress = -9, hitByMe = {}, foughtAt = {}, farmFace = nil, faceCur = nil, faceAt = 0, follow = nil, farmOn = false, lockKind = {}, wObs = {}, fastWeave = {}, cloneCount = 0, nativeDropped = 0, forging = false, grabAt = {}, swingKind = nil, swingIndex = 1, swingSentAt = -9, cancelledAt = -9, react = {}, scriptUntil = 0, sweptAt = -9, first = 0, claimed = false, forged = false, target = nil, targetAt = -9, punchAt = -9, wasReady = true, pinEnt = nil, pinUntil = 0, facing = false, prof = { on = false, t = {}, n = {}, mx = {} } }
-- свои звуки попадания и удачного доджа (список из Gakuran/visuals); выбор клавишами ; и ' или кнопками в панели
AS.SOUND_ORDER = { "Off", "Fatality", "Minecraft XP", "Minecraft Hit", "Minecraft Egg", "Minecraft Bow", "Click", "Bell", "Neverlose", "Primordial", "uwu", "swish", "bone crack", "SuccessFX", "Boom Meme", "Satan nudge", "church bell", "tuff Shot" }
AS.SOUNDS = { Fatality = 115982072912004, ["Minecraft XP"] = 15181891182, ["Minecraft Hit"] = 73571339886360, ["Minecraft Egg"] = 134530432300459, ["Minecraft Bow"] = 111481862692779, Click = 95635059379804, Bell = 124010691633262, Neverlose = 139452805868562, Primordial = 97511223764004, uwu = 8323804973, swish = 9119689914, ["bone crack"] = 114739399228816, SuccessFX = 18448089848, ["Boom Meme"] = 5058160717, ["Satan nudge"] = 9125561684, ["church bell"] = 94148281549987, ["tuff Shot"] = 75930687498135 }
-- пиковая громкость самих записей (PlaybackLoudness): swish тише Bell в 4 раза и тонул в драке, поэтому выравниваем под 200
AS.LOUD = { Fatality = 159, ["Minecraft XP"] = 228, ["Minecraft Hit"] = 207, ["Minecraft Egg"] = 171, ["Minecraft Bow"] = 147, Click = 38, Bell = 208, Neverlose = 149, Primordial = 429, uwu = 139, swish = 57, ["bone crack"] = 352, SuccessFX = 55, ["Boom Meme"] = 637, ["Satan nudge"] = 239, ["church bell"] = 124, ["tuff Shot"] = 807 }
AS.sound = isfile("autododge_sound.json") and HttpService:JSONDecode(readfile("autododge_sound.json")) or { hit = "Fatality", dodge = "Minecraft XP" }
AS.sfx = function(kind)
	local name = AS.sound[kind]
	local id = AS.SOUNDS[name]
	if not id then
		return
	end
	local snd = Instance.new("Sound")
	snd.SoundId = "rbxassetid://" .. id
	snd.Volume = mmin(10, cfg.sound[kind .. "Volume"] * 200 / AS.LOUD[name])
	snd.Parent = game:GetService("SoundService")
	snd:Play()
	task.delay(4, snd.Destroy, snd)
end
AS.soundNext = function(kind, step)
	local i = table.find(AS.SOUND_ORDER, AS.sound[kind]) or 1
	AS.sound[kind] = AS.SOUND_ORDER[(i - 1 + step) % #AS.SOUND_ORDER + 1]
	writefile("autododge_sound.json", HttpService:JSONEncode(AS.sound))
	AS.sfx(kind)
end
AS.kickAt = {} -- [ent] = когда он начал удар ногой
AS.slamAt = {} -- [ent] = когда его последний раз швырнули: Grab.Immune секунд повторно не взять
AS.dmgOn = {} -- [ent] = { { at, att, dmg } } чужие удары по нему за последние секунды
ENV.__AD_prof = AS.prof -- замер из консоли: __AD_prof.on = true, читать t/n/mx
AS.skill = ENV.__AD_skill or {} -- [имя персонажа] = { n, s }: контакты и увёрнутые, см. AS.skillOf
ENV.__AD_skill = AS.skill

AS.fx = controller("CombatEffects") -- звук попадания для форжженых claim'ов (родной claim() играет его сразу)
-- опции muteHit/muteDodge: игра играет свой звук ровно в тот же момент, и наш под ним хуже слышно — рядом с нами заменяем
AS.fxOrig = AS.fx.sound
AS.fx.sound = function(name, pos, ...)
	local kind = name == "Slip" and "dodge" or (name == "Hit" or name == "HeavyHit" or name == "HeadHit" or name == "BloodHit") and "hit"
	if kind and cfg.sound[kind == "hit" and "muteHit" or "muteDodge"] and typeof(pos) == "Vector3" then
		local l = Repl.getLocal()
		if l and l.root.Parent and (l.root.Position - pos).Magnitude < cfg.sound.muteRange then
			return
		end
	end
	return AS.fxOrig(name, pos, ...)
end

local threats = {}
local nThreats = 0
local nextWeaveAt = 0
local nextEquipAt = 0
local lastFireAt = -1
local rtt = 0.12
-- ServerStatsItem у Stats.Network появляется не сразу (движок создаёт по обращению) — это настоящая опциональность, не защита
local statsItems = StatsService.Network:FindFirstChild("ServerStatsItem")
local pingItem = statsItems and statsItems:FindFirstChild("Data Ping")

-- откат цели по времени у конкретного атакующего: delta = RTT_att + PD_att.
-- Приор — глобальный (MODEL.delta); уточняется по его же попаданиям (learnDelta).
local viewLag = {} -- [ent] = { est, n }

-- память цели: кого атакующий бил последним (комбо продолжается на ту же цель)
local lastContact = {} -- [attacker] = { tgt, t }

local function viewLagOf(ent)
	local v = viewLag[ent]
	return v and v.est or MODEL.delta
end

local function styleOf(model)
	local player = model and Players:GetPlayerFromCharacter(model)
	local id = player and PlayerData.get(player, "Style")
	return Styles.get(id) or Styles.get(Styles.Default)
end

-- Меты сущностей (Protected/SafeZone/стиль) — Roblox-вызовы (HasTag, GetAttribute, PlayerData) вынесены из горячего пути:
-- обновляются раз в metaEvery секунд. Protected по тегу меняется редко (спавн/выход из защиты).
local PROT_TAG = Config.Protection.Tag
local meta = {} -- [ent] = { model, prot, sz, style }

-- ------------------------------------------------------------ whitelist: свои (банда/союзники/имена) не угроза и не цель
-- Друг: ник/DisplayName в списке (cfg.whitelist.names + файл autododge_wl.txt, клавиша cfg.keys.whitelist добавляет/снимает цель TargetESP),
-- либо тиммейт по банде (GangController.tagOf: одинаковый ненулевой id; allies = ещё и союзные банды). Скрипт не додж-ит их удары,
-- не бьёт их контратаками/ассистом и не берёт целью; их ГРАБЫ додж-ит, если whitelist.dodgeGrabs (в 2 на 1 грабом часто попадают в своего).
AS.wlNames = {}
AS.uiConns = {} -- подписки UI (список игроков), снимаются при выгрузке
AS.friendCache = {}
AS.hitMeAt = {} -- [ent] = когда он последний раз попал по нам
AS.dmgSeen = {} -- [ent] = { [1] = урон его M1, [2] = тяжёлого } по последним попаданиям
AS.hitDelay = { 0.3, 0.42 } -- с от получения замаха до подтверждения удара (медианы по 41k ударов), дальше подстраивается
AS.hurtAt = {} -- [ent] = когда по нему прошёл удар: после удара игра Combat.NoSprint секунд не даёт бежать и лезть
AS.aggro = {} -- [ent] = { me, other, at }: сколько его ударов пришлось по нам и по другим
AS.hunter = {} -- [ent] = до какого времени считаем охотником за нами

AS.gangCtlGet = function()
	if AS.gangCtl == nil then
		AS.gangCtl = false
		for _, mod in getloadedmodules() do
			if mod.Name == "GangController" and mod:IsA("ModuleScript") then
				AS.gangCtl = require(mod)
				break
			end
		end
	end
	return AS.gangCtl
end

AS.gangOf = function(ent)
	local m = meta[ent]
	local pl = m and m.model and Players:GetPlayerFromCharacter(m.model)
	local G = pl and AS.gangCtlGet()
	return G and G.tagOf(pl.UserId) or 0
end

AS.noteHit = function(att, onMe, now)
	local a = AS.aggro[att]
	if not a or now - a.at > 90 then
		a = { me = 0, other = 0 }
		AS.aggro[att] = a
	end
	a.at = now
	if onMe then
		a.me += 1
	else
		a.other += 1
	end
end

AS.isHunter = function(ent, now)
	return (AS.hunter[ent] or 0) > now
end

-- охотники = банда, двое и больше из которой били нас и у которой почти все удары по нам
AS.huntersUpdate = function(now)
	if now < (AS.huntersNext or 0) then
		return
	end
	AS.huntersNext = now + 1
	local gangs = {}
	for ent, a in AS.aggro do
		local g = now - a.at <= 90 and AS.gangOf(ent) or 0
		if g ~= 0 then
			local t = gangs[g] or { me = 0, other = 0, n = 0 }
			gangs[g] = t
			t.me += a.me
			t.other += a.other
			t.n += a.me > 0 and 1 or 0
		end
	end
	for g, t in gangs do
		if t.n >= 2 and t.me >= 4 and t.me >= 0.65 * (t.me + t.other) then
			for ent in meta do
				if ent ~= myId and AS.gangOf(ent) == g then
					if not AS.isHunter(ent, now) then
						emit(1, "hunters", { ent = ent, gang = g, me = t.me, other = t.other })
					end
					AS.hunter[ent] = now + cfg.farm.hunterKeep
				end
			end
		end
	end
end
if isfile and isfile("autododge_wl.txt") then
	for line in readfile("autododge_wl.txt"):gmatch("[^\r\n]+") do
		AS.wlNames[line:lower()] = true
	end
end
for _, n in cfg.whitelist.names do
	AS.wlNames[n:lower()] = true
end

AS.gangCtl = nil -- нет в list загруженных модулей до входа в игру: ищем лениво, false = не нашли
AS.isFriend = function(ent)
	local wl = cfg.whitelist
	if not wl.enabled or not ent then
		return false
	end
	local now = os.clock()
	local c = AS.friendCache[ent]
	if c and now - c.t < 2 then
		return c.v
	end
	local m = meta[ent]
	local pl = m and m.model and Players:GetPlayerFromCharacter(m.model)
	local v = false
	if pl then
		v = AS.wlNames[pl.Name:lower()] == true or AS.wlNames[pl.DisplayName:lower()] == true
		if not v and wl.gang then
			local G = AS.gangCtlGet()
			if G then
				local mine = G.tagOf(LocalPlayer.UserId)
				local theirs = G.tagOf(pl.UserId)
				v = mine ~= 0 and theirs ~= 0 and (mine == theirs or (wl.allies and G.isAlly(theirs) == true))
			end
		end
	end
	AS.friendCache[ent] = { v = v, t = now }
	return v
end

local function refreshMetaOne(id)
	local m = Repl.getModel(id)
	local e = meta[id]
	if not e then
		e = {}
		meta[id] = e
	end
	local pl = m and Players:GetPlayerFromCharacter(m)
	e.model = m
	e.dummy = m ~= nil and m:HasTag(Config.Dummy.Tag) -- манекен посреди карты: денег не даёт, в цели не берём
	e.prot = m ~= nil and m:HasTag(PROT_TAG)
	e.sz = pl ~= nil and pl:GetAttribute("SafeZone") ~= nil
	e.style = styleOf(m)
	return e
end

local function refreshMeta()
	for id in tracks do
		refreshMetaOne(id)
	end
end

-- pitch (град) атакующего на момент tArr: последний CombatLooked, иначе pitch из Swung
local function pitchAt(sw, tArr)
	local deg = sw.pitch0
	local looks = sw.looks
	for i = 1, #looks do
		local e = looks[i]
		if e[1] > tArr then
			break
		end
		deg = e[2]
	end
	return deg
end

-- Лаг цели относительно времени атакующего: сервер откатывает цель на viewTime атакующего.
--   чужая цель: её снапшот-история уже в серверном времени => сдвиг delta
--   мы:         наша история на сервере = наша позиция на Lu раньше (сервер ставит сэмплы по min-смещению) => delta + RTT
local function targetLag(sw, tgt, delta)
	if tgt == myId then
		return delta + sw.rtt * cfg.meLag
	end
	return delta
end

-- Oracle/post-hoc: расстояние оси удара до оси тела (мин. по окну wi) по фактическим траекториям.
-- ось времени атакующего: tRecv + ts (его claim происходит в S+ts, его история на «оси прихода»)
local function evalWindow(sw, wi, tgt, delta, detail)
	local ws, we = sw.ws[wi], sw.we[wi]
	local lag = targetLag(sw, tgt, delta)
	local best = huge
	local list = detail and {} or nil
	local low, bodyH, segLen = cfg.bodyLow, cfg.bodyLow + cfg.bodyHigh, sw.segLen
	for s = 0, 2 do
		local ts = ws + (we - ws) * (s * 0.5)
		local cA = sw.tRecv + ts
		local ax, ay, az, alx, alz = sampleAt(sw.ent, cA)
		if not ax then
			return nil
		end
		local tx, ty, tz = sampleAt(tgt, cA - lag)
		if not tx then
			return nil
		end
		local pr = mrad(pitchAt(sw, cA))
		local cp, sp = mcos(pr), msin(pr)
		local dx, dz = alx * cp, alz * cp
		local d = msqrt((raySeg2(ax - dx, ay + CC.Shoulder - sp, az - dz, dx * segLen, sp * segLen, dz * segLen, tx, ty - low, tz, bodyH)))
		if d < best then
			best = d
		end
		if list then
			list[#list + 1] = { ts = r3(ts), a = v3(ax, ay, az), look = { r3(alx), r3(alz) }, pitch = r3(mdeg(pr)), tg = v3(tx, ty, tz), d = r3(d) }
		end
	end
	return best, list
end

-- ============================================================ features / model

-- Признаки на момент решения (now, ось прихода). ТОЛЬКО история <= now: то, что знаем в момент решения.
-- Зеркало train_dodge.py:features — менять синхронно.
local SHOULDER = CC.Shoulder

-- f — предвыделенная таблица (пул): в горячем пути ни одной аллокации. Возвращает f или nil.
local function baseFeatures(sw, wi, tgt, now, f)
	local ent = sw.ent
	local atr, ttr = tracks[ent], tracks[tgt]
	if not (atr and ttr) then
		return nil
	end
	local lag = targetLag(sw, tgt, sw.delta)
	local pr = mrad(pitchAt(sw, now)) -- pitch: только то, что пришло к моменту решения
	local cp, sp = mcos(pr), msin(pr)
	local segLen = sw.segLen
	local low = cfg.bodyLow
	local bodyH = low + cfg.bodyHigh
	local tRecv = sw.tRecv

	local bestD2, bestH, bestS = huge, 0, 0
	for w = wi, sw.nWin do
		local ws = sw.ws[w]
		local span = sw.we[w] - ws
		for s = 0, 2 do
			local cA = tRecv + ws + span * (s * 0.5)
			local ax, ay, az, alx, alz = sampleAt(ent, cA)
			local tx, ty, tz = sampleAt(tgt, cA - lag)
			if not (ax and tx) then
				return nil
			end
			local dx, dz = alx * cp, alz * cp
			local d2, sr = raySeg2(ax - dx, ay + SHOULDER - sp, az - dz, dx * segLen, sp * segLen, dz * segLen, tx, ty - low, tz, bodyH)
			if d2 < bestD2 then
				bestD2, bestH, bestS = d2, mmax(cA - now, 0), sr * segLen
			end
		end
	end

	local ax, ay, az, alx, alz = sampleAt(ent, now)
	local tx, ty, tz = sampleAt(tgt, now - lag)
	local avx, avz, wa = tailRates(atr)
	local tvx, tvz = tailRates(ttr)
	local rx, rz = tx - ax, tz - az
	local dist = msqrt(rx * rx + rz * rz)
	local bx, bz = alx, alz
	if dist > 0.01 then
		bx, bz = rx / dist, rz / dist
	end
	local lc = lastContact[ent]
	f.clr = msqrt(bestD2) - sw.sweepR
	f.sray = bestS
	f.h = bestH
	f.dist = dist
	f.ang = mdeg(math.acos(clamp(alx * bx + alz * bz, -1, 1)))
	f.closing = -((tvx - avx) * bx + (tvz - avz) * bz)
	f.va = msqrt(avx * avx + avz * avz)
	f.vt = msqrt(tvx * tvx + tvz * tvz)
	f.wa = math.abs(wa)
	f.dy = ty - ay
	f.heavy = sw.kind == 2 and 1 or 0
	f.lunge = sw.lunge > 0 and 1 or 0
	f.age = sw.atkAge or 16
	f.prevHit = (lc and lc.tgt == tgt and lc.t < sw.tRecv and sw.tRecv - lc.t < 2.0) and 1 or 0
	return f
end

local function vec(f, x)
	local c = clamp(f.clr, -2, 8)
	x[1] = c
	x[2] = c * c / 8
	x[3] = mmin(f.dist, 15)
	x[4] = mmin(f.ang, 120) / 30
	x[5] = clamp(f.closing, -15, 15) / 5
	x[6] = mmin(f.va, 25) / 10
	x[7] = mmin(f.vt, 25) / 10
	x[8] = mmin(f.wa, 10) / 3
	x[9] = clamp(f.dy, -6, 6) / 3
	x[10] = f.heavy
	x[11] = f.lunge
	x[12] = f.h
	x[13] = mmin(f.age, 124) / 50
	x[14] = clamp(f.angGap, -90, 90) / 30
	x[15] = f.solo
	x[16] = f.shield
	x[17] = f.prevHit
end

local xbuf = table.create(17, 0)

-- Граб: модель punch-контактов к нему не применима. Логистика по clr, подогнанная по 919 кандидатам (GrabBegan = метка):
-- reach: P50 при clr 0.26, dive: P50 при clr 0.87; решение-time clr шумный (AUC 0.74 / 0.85), поэтому пологая.
-- weave против грабов работает (4 из 4 fire дали slip), так что порог — обычный pDodge.
local function grabProb(f, kind)
	if kind == 2 or kind == 3 then -- удар ногой ближе к дайву, чем к захвату стоя (своей модели пока нет)
		return 1 / (1 + math.exp(-(0.53 - 0.61 * f.clr)))
	end
	return 1 / (1 + math.exp(-(0.12 - 0.47 * f.clr)))
end

local function contactProb(f)
	vec(f, xbuf)
	local set = MODEL[cfg.model]
	local z = set.b
	local w = set.w
	for i = 1, #w do
		z += w[i] * xbuf[i]
	end
	return 1 / (1 + math.exp(-z))
end

-- Оценка всех кандидатов свинга на момент now: групповые признаки (кто лучше выровнен, кто ближе на луче)
-- + P(contact). Защищённые (Protected/SafeZone) исключены: клиент по ним claim не шлёт.
-- Результаты лежат в пуле (valid до следующего scoreAll); persistScores копирует их в sh.fw ПОСЛЕ решения.
local pool, poolSh = {}, {}
local poolN = 0

local function scoreAll(sw, wi, now)
	local n = 0
	for tgt, sh in sw.shadows do
		if sh.prot or sh.sz then
			continue
		end
		local f = pool[n + 1]
		if not f then
			f = {}
			pool[n + 1] = f
		end
		if baseFeatures(sw, wi, tgt, now, f) then
			n += 1
			poolSh[n] = sh
			f.tgt = tgt
		end
	end
	poolN = n

	local shieldR = cfg.shieldRadius
	local me = nil
	for i = 1, n do
		local f = pool[i]
		local minOther, shield = huge, 0
		local sray = f.sray
		for j = 1, n do
			if j == i then
				continue
			end
			local o = pool[j]
			if o.ang < minOther then
				minOther = o.ang
			end
			if o.clr <= shieldR and o.sray < sray - 0.3 then
				shield = 1
			end
		end
		f.solo = n == 1 and 1 or 0
		f.angGap = n > 1 and f.ang - minOther or 0
		f.shield = shield
		f.P = sw.grab and grabProb(f, sw.index) or contactProb(f)
		-- модель училась на ударах по прямой: у рывка с доворотом промах по взгляду на старте ничего не значит
		if sw.steer and f.ang <= sw.steer and f.dist <= sw.lunge + CC.Reach then
			f.P = mmax(f.P, 0.6)
		end
		if f.tgt == myId then
			me = f
		end
	end
	return me
end

local function persistScores(sw, wi)
	for i = 1, poolN do
		local sh = poolSh[i]
		local fw = sh.fw
		if not fw then
			fw = {}
			sh.fw = fw
		end
		fw[wi] = table.clone(pool[i])
	end
end

-- ============================================================ weave decision (только для нас)

local function flat(v)
	local f = V3(v.X, 0, v.Z)
	local m = f.Magnitude
	return m > 0.01 and f / m or V3(0, 0, 1)
end

-- Позиция от weave не влияет на ТЕКУЩИЙ удар (сервер откатывает нас на ~RTT+delta назад, неуязвимость — флаг).
-- Направление выбираем под СЛЕДУЮЩИЙ: боком от линии взгляда атакующего.
local function chooseWay(sw, now)
	local l = Repl.getLocal()
	local cf = l.root.CFrame
	local right = flat(cf.RightVector)
	local ax, _, az, alx, alz = sampleAt(sw.ent, now)
	local mp = cf.Position
	local away = flat(V3(mp.X - ax, 0, mp.Z - az))
	local look = V3(alx, 0, alz)
	local perp = away - look * away:Dot(look)
	if perp.Magnitude > 0.25 then
		return (-right):Dot(perp) > right:Dot(perp) and 1 or 2
	end
	return 3
end

-- фейки по атакующим: { n = замахов, c = отменённых его weave }; stunUntil — наш стан после чужого уворота нашей атаки
local fake = {}
local stunUntil = 0

local function fakeRate(ent)
	local f = fake[ent]
	if not f then
		return cfg.fakePrior
	end
	return (f.c + cfg.fakePrior * cfg.fakePriorN) / (f.n + cfg.fakePriorN)
end

-- Вероятность, что этот замах ещё отменят ПОСЛЕ el секунд от приёма: общая доля его отмен x доля его прошлых отмен, пришедших позже el.
-- Вместо равномерного затухания: финтёр, отменяющий поздно (за rtt до окна), по равномерной модели казался "уже не отменит" и ловил
-- нас на уворот впустую
local function fakeLeft(ent, el, ws)
	local f = fake[ent]
	if not f or not f.ts or #f.ts < 3 then
		return fakeRate(ent) * (1 - clamp(el / (ws + cfg.cancelSlack), 0, 1))
	end
	local later = 0
	for _, c in f.ts do
		if c > el then
			later += 1
		end
	end
	return fakeRate(ent) * later / #f.ts
end

-- клиентский стан = upvalue u20 в CombatController (единственный upvalue isStunned); на время вызова обнуляем и возвращаем
local function withoutStun(fn, ...)
	local orig = debug.getupvalue(Combat.isStunned, 1)
	if type(orig) ~= "number" then
		return fn(...)
	end
	debug.setupvalue(Combat.isStunned, 1, 0)
	local ok, a, b = pcall(fn, ...)
	debug.setupvalue(Combat.isStunned, 1, orig)
	if not ok then
		error(a, 0)
	end
	return a, b
end

-- онлайн-поправка модели на игрока: p1 = sigmoid(logit(P) + b + c * ang/30), ang = угол взгляда атакующего от цели (°, <=120).
-- b — общий сдвиг (байтер/читер), c — "умеет бить не глядя": игрок без шифтлока докручивается на цель уже в окне claim,
-- общая модель штрафует его за ang как всех (по логам: удары при ang 50-110°). Оба учатся по исходам его замахов.
local atkBias = {}

local function logit(p)
	p = clamp(p, 1e-4, 1 - 1e-4)
	return math.log(p / (1 - p))
end

local function biasP(ent, P, ang)
	local a = atkBias[ent]
	if not a or a.n < cfg.biasMinN or P <= 0 then
		return P
	end
	return 1 / (1 + math.exp(-(logit(P) + a.b + a.c * mmin(ang, 120) / 30)))
end

local function biasLearn(ent, P, ang, hit)
	local a = atkBias[ent]
	if not a then
		a = { b = 0, c = 0, n = 0 }
		atkBias[ent] = a
	end
	local an = mmin(ang, 120) / 30
	local err = (hit and 1 or 0) - 1 / (1 + math.exp(-(logit(P) + a.b + a.c * an)))
	a.b = clamp(a.b + cfg.biasEta * err, -2.5, 2.5)
	a.c = clamp(a.c + cfg.biasEta * 0.5 * err * an, -1.5, 1.5)
	a.n += 1
end

local function canWeaveNow()
	if Combat.isStunned() then
		if not cfg.stunBypass or not withoutStun(Combat.canAct) then
			return false
		end
	elseif not Combat.canAct() then
		return false
	end
	if not Move.isGrounded() then
		return false
	end
	if not cfg.dodgeWhilePunching and not Combat.ready() then
		return false
	end
	return true
end

local function fview(f)
	if not f then
		return nil
	end
	return {
		P = r3(f.P or 0),
		clr = r3(f.clr),
		dist = r3(f.dist),
		ang = r3(f.ang),
		h = r3(f.h),
		cl = r3(f.closing),
		va = r3(f.va),
		vt = r3(f.vt),
		wa = r3(f.wa),
		dy = r3(f.dy),
		gap = r3(f.angGap or 0),
		solo = f.solo,
		sh = f.shield,
		pv = f.prevHit,
	}
end

local function decide(th, now, f)
	local sw = th.sw
	local rec = { sw = sw.id, win = th.wi, rtt = r3(rtt) }
	local function done(act, fields)
		rec.act = act
		sw.dec[th.wi] = rec
		emit(1, "decision", {
			sw = sw.id,
			win = th.wi,
			act = act,
			ent = sw.ent,
			k = sw.kind,
			i = sw.index,
			ws = r3(th.ws),
			we = r3(th.we),
			A = r3(th.A),
			rtt = r3(rtt),
			delta = r3(sw.delta),
			P = f and r3(f.P) or nil,
			f = fview(f),
			x = fields,
			ms = r3((clock() - th.t0) * 1000), -- стоимость решения
			lat = r3((clock() - sw.tRecv) * 1000), -- от приёма Swung до решения, мс
		})
	end

	local arrive = now - sw.tRecv + rtt
	if arrive > th.ws + th.L + th.margin then
		stats.skipLate += 1
		return done("late", { arrive = r3(arrive), over = r3(arrive - th.ws - th.L) })
	end
	-- атакующий уже отменил замах своим weave (до окна claim): удар не придёт, наш weave = впустую
	if sw.canc and sw.canc <= th.ws + cfg.cancelSlack then
		stats.skipFake += 1
		return done("fake", { at = r3(sw.canc) })
	end
	if now < nextWeaveAt then
		stats.skipCooldown += 1
		return done("cooldown", { left = r3(nextWeaveAt - now) })
	end
	local P = f and f.P or 0
	if f and not sw.grab then
		P = biasP(sw.ent, P, f.ang)
	end
	-- ещё не видели его weave, но он мог бы быть: доля отменяемых замахов этого игрока, уменьшенная на уже прошедшую часть окна
	local q = 0
	if not sw.grab and P > 0 then
		q = fakeLeft(sw.ent, now - sw.tRecv, th.ws)
		P *= 1 - q
	end
	local gate = canWeaveNow()
	local thr = sw.grab and cfg.pDodgeGrab or (sw.kind == 2 and cfg.pDodgeHeavy or cfg.pDodge)
	-- в воздухе/на приземлении weave запрещён игрой (CombatController.weave: MovementController.isGrounded), но это проходит за
	-- считанные кадры: пока окно ещё достижимо, пересчитываем угрозу на следующем кадре, а не списываем её в blocked
	-- (в логе 127 из ~300 blocked = "не на земле", 16 = Landing)
	-- слоу-мо после нашего увёрнутого удара: bypass-weave принимается сервером, только если до конца серверного стана осталось <= T
	-- (стан + пинг). Раньше — вхолостую жёг weave (по логам остаток >0.2с: хит почти всегда). Ждём нужный момент ("пред-додж") или, если
	-- к тому моменту claim уже придёт, не тратим weave
	if P >= thr then
		sw.threatened = true -- по расчёту достал бы: уворот от такого замаха озвучиваем, даже если сервер ничего не пришлёт
	end
	local stunRem = stunUntil - now
	if cfg.stunBypass and stunRem > 0 and P >= thr and not cfg.dryRun then
		local T = cfg.stunBuffer + rtt * 0.5
		if stunRem > T then
			local wait = stunRem - T
			if now + wait - sw.tRecv + rtt <= th.ws + th.L + th.margin - 0.02 then
				th.fireAt = now + wait
				nThreats += 1
				threats[nThreats] = th
				return
			end
			return done("stunlate", { rem = r3(stunRem), T = r3(T), P = r3(P) })
		end
	end
	if not gate and P >= thr and not cfg.dryRun and not Combat.isStunned() and (Move.getMode() == "Landing" or not Move.isGrounded()) and arrive < th.ws + th.L + th.margin - 0.03 then
		th.fireAt = now + 0.016
		nThreats += 1
		threats[nThreats] = th
		return
	end
	if not gate then
		stats.skipBlocked += 1
		-- кулаки не в руках: этот удар уже не спасти (equip ~0.8с), но следующий — да
		if cfg.autoEquip and not cfg.dryRun and P >= cfg.pDodgeGrab and not Combat.isFighting() and now >= nextEquipAt then
			nextEquipAt = now + 2.0
			Combat.toggleFists()
			stats.equipped += 1
		end
		if not cfg.dryRun then
			return done("blocked", { canAct = Combat.canAct(), grounded = Move.isGrounded(), stun = Combat.isStunned(), fight = Combat.isFighting(), mode = Move.getMode(), hs = AS.humState(), P = r3(P) })
		end
	end

	-- грабы убивают: дайв бежит со скоростью >= Dive.From без предупреждения, tell приходит за ~0.09с до хита. Пока рядом есть враг с
	-- готовым грабом (после его попытки 30с кулдаун) и он сближается/вплотную — weave не тратим на слабый M1
	if sw.kind == 1 and not sw.grab and P >= thr and P < thr + cfg.reserveGrabBand and AS.grabThreat(now) then
		return done("reserve", { P = r3(P), why = "grab" })
	end
	-- резерв weave: слабый M1 (P чуть выше порога) не тратит додж, если за ближайшие Weave.Every на нас идёт тяжёлый/граб (мультитаргет)
	if sw.kind == 1 and not sw.grab and P < thr + cfg.reserveBand and P >= thr then
		for i = 1, nThreats do
			local o = threats[i]
			if o.me and o.sw ~= sw and (o.sw.grab or o.sw.kind == 2) and o.fireAt - now < WEAVE.Every - 0.1 and o.fireAt > now - 0.05 then
				return done("reserve", { P = r3(P), forEnt = o.sw.ent, forKind = o.sw.kind })
			end
		end
	end
	if P < thr then
		stats.skipNoHit += 1
		return done("nohit", { P = r3(P), q = r3(q) })
	end

	stats.predictedHit += 1
	local way = chooseWay(sw, now)
	if cfg.dryRun then
		return done("dry", { way = way, gate = gate })
	end
	-- успех = MovementController.dash подменён (проверено в рантайме)
	local dash0 = Move.dash
	local stunned = Combat.isStunned()
	if stunned then
		withoutStun(Combat.weave, way)
		Move.slow = 1 -- замедление стана не должно резать рывок
	else
		Combat.weave(way)
	end
	Net.flush() -- пакет иначе ждёт планового флаша очереди (до кадра лишней задержки)
	if Move.dash == dash0 then
		stats.failed += 1
		return done("rejected", { way = way })
	end
	nextWeaveAt = now + WEAVE.Every
	lastFireAt = now
	stats.fired += 1
	return done("fire", { way = way, q = r3(q), Pe = r3(P), stun = stunned or nil, sr = stunned and r3(stunUntil - now) or nil })
end

-- ============================================================ swing intake

local function spawnSwing(ent, model, p, spec)
	local now = clock()
	local am = meta[ent] or refreshMetaOne(ent)
	local style, w, speed, nWin, wider, longer, lungeLen, steer
	if spec then
		-- Grab/dive: окна и габариты из Config.Combat.Grab, а не из Styles
		style = { id = spec.id }
		w, speed, nWin = spec.w, 1, #spec.w // 2
		wider, longer, lungeLen = spec.sweepR - CC.Radius, spec.segLen - CC.Reach - 1, spec.lunge
	else
		-- kind 3 = Brutality (добивание: M1 рядом с врагом <= 25% HP у стилей Muay Thai/Egoist Fighter); окна свои, у остальных стилей
		-- игра берёт Heavy. Дальше по коду это тяжёлый удар
		local kindName = p.kind == 3 and "Brutality" or (p.kind == 2 and "Heavy" or "M1")
		style = am.style
		local set = style.windows[kindName] or style.windows.Heavy
		w = set[p.index] or set[#set]
		speed = mmax(style.stats.Speed, 0.2)
		nWin = #w // 2
		local move = Styles.moveOf(style.id, kindName, p.index)
		wider = move and move.hit and move.hit.wider or 0
		longer = move and move.hit and move.hit.longer or 0
		local lunge = move and move.lunge
		lungeLen = lunge and lunge.speed * lunge.time * cfg.lungeScale or 0
		steer = lunge and lunge.steer and lunge.steer * lunge.time * 0.8 or nil -- на сколько градусов он довернёт на цель
	end

	swingSeq += 1
	local gapPrev = AS.swAt[ent] and now - AS.swAt[ent] or nil
	AS.swAt[ent] = now
	local sw = {
		id = swingSeq,
		gapPrev = gapPrev,
		ent = ent,
		kind = (p.kind == 3 and not spec) and 2 or p.kind,
		index = p.index,
		grab = spec ~= nil,
		style = style.id,
		tRecv = now,
		friend = AS.isFriend(ent) and not (spec and cfg.whitelist.dodgeGrabs), -- whitelist: его замах нам не угроза (grab — по whitelist.dodgeGrabs)
		delta = viewLagOf(ent),
		rtt = rtt,
		pd = REPL_STATS.playbackDelay * 0.001,
		pitch0 = p.pitch / 100,
		looks = {},
		ws = {},
		we = {},
		nWin = nWin,
		sweepR = CC.Radius + wider,
		segLen = CC.Reach + longer + 1 + lungeLen,
		lunge = lungeLen,
		steer = steer,
		speed = speed,
		endAt = 0,
		shadows = {}, -- [tgt] = { prot, sz, age, fw = { [wi] = features } }
		hits = {},
		dec = {},
	}
	for i = 1, nWin do
		sw.ws[i] = w[i * 2 - 1] / speed
		sw.we[i] = w[i * 2] / speed
	end
	sw.endAt = now + sw.we[nWin] + 0.45

	-- кандидаты: все в зоне досягаемости атакующего, плюс мы
	local ax, _, az = sampleAt(ent, now)
	if not ax then
		return nil
	end
	local reach2 = (sw.segLen + 8) ^ 2
	for id, tr in tracks do
		if id == ent or tr.seen <= now - 2.5 then
			continue
		end
		local tx, tz = tr.x[tr.h], tr.z[tr.h]
		if id == myId or (tx - ax) ^ 2 + (tz - az) ^ 2 <= reach2 then
			local m = meta[id] or refreshMetaOne(id)
			sw.shadows[id] = { prot = m.prot, sz = m.sz, age = r3n(tr.ageEma) }
		end
	end

	local atr = tracks[ent]
	sw.atkAge = atr and atr.ageEma or nil
	sw.atkSz = am.sz
	sw.atkProt = am.prot
	swings[#swings + 1] = sw
	lastSwing[ent] = sw
	stats.swings += 1
	return sw
end

-- Наблюдаемые игровые состояния (Humanoid state, размеры, Busy, играющие анимации) и линия видимости.
-- Только для лога/обучения: вызывается ПОСЛЕ решения, в горячий путь не входит.
local losParams = RaycastParams.new()
losParams.FilterType = Enum.RaycastFilterType.Exclude
losParams.RespectCanCollide = true -- как RaycastParams_new_ret2 в CombatController (проверка стены перед claim)
losParams.CollisionGroup = Config.Collision.Group

local function observe(model)
	if not model then
		return nil
	end
	local hum = model:FindFirstChildOfClass("Humanoid")
	local o = { busy = model:GetAttribute("Busy") ~= nil or nil }
	if hum then
		o.hs = hum:GetState().Name
		o.hp = hum.Health > 0
		local an = hum:FindFirstChildOfClass("Animator")
		if an then
			local ids = {}
			for _, tr in an:GetPlayingAnimationTracks() do
				if tr.WeightCurrent > 0.2 and #ids < 5 then
					local a = tr.Animation
					ids[#ids + 1] = a and tostring(a.AnimationId):match("%d+") or "?"
				end
			end
			o.an = ids
		end
	end
	local _, size = model:GetBoundingBox()
	o.bbY = r2(size.Y)
	return o
end

-- доля пути луча атакующий -> цель до стены: 1 = свободно (по ней клиент отсёк бы claim)
local function lineOfSight(attModel, ax, ay, az, tx, ty, tz)
	if not attModel then
		return nil
	end
	losParams.FilterDescendantsInstances = { attModel }
	local ox, oy, oz = ax, ay + SHOULDER, az
	local v = V3(tx - ox, ty - oy, tz - oz)
	local len = v.Magnitude
	if len < 0.2 then
		return 1
	end
	local hit = Workspace:Raycast(V3(ox, oy, oz), v, losParams)
	return hit and r3(hit.Distance / len) or 1
end

-- выравнивание взгляда по скорости за последние 1.5с: ~1 = без шифтлока (AutoRotate за движением), ~0 = шифтлок/свободный
-- взгляд; nil — почти не бежал. Пишем в лог для обучения (ротация атакующего без шифтлока в окне claim'а не предсказуема по yaw)
local function alignOf(ent, now)
	local tr = tracks[ent]
	if not tr then
		return nil
	end
	local sum, n = 0, 0
	local i = tr.h
	for _ = 1, tr.n do
		if tr.t[i] < now - 1.5 then
			break
		end
		local j, found = i, false
		for _ = 2, tr.n do
			j = (j - 2) % RING + 1
			if tr.t[i] - tr.t[j] >= 0.1 then
				found = true
				break
			end
		end
		if not found then
			break
		end
		local dt = tr.t[i] - tr.t[j]
		local vx, vz = (tr.x[i] - tr.x[j]) / dt, (tr.z[i] - tr.z[j]) / dt
		local sp = msqrt(vx * vx + vz * vz)
		if sp > 3 then
			sum += (tr.lx[i] * vx + tr.lz[i] * vz) / sp
			n += 1
		end
		i = (i - 2) % RING + 1
	end
	if n < 3 then
		return nil
	end
	return sum / n
end

local function emitSwing(sw)
	local ax, ay, az, alx, alz, avx, avz = sampleAt(sw.ent, sw.tRecv)
	local mx, my, mz, mlx, mlz, mvx, mvz
	if myId then
		mx, my, mz, mlx, mlz, mvx, mvz = sampleAt(myId, sw.tRecv)
	end
	local sh = {}
	local amodel = meta[sw.ent] and meta[sw.ent].model
	for tgt, s in sw.shadows do
		local tm = meta[tgt] and meta[tgt].model
		local ob = observe(tm) or {}
		local tx, ty, tz = sampleAt(tgt, sw.tRecv)
		sh[#sh + 1] = {
			e = tgt,
			prot = s.prot,
			sz = s.sz,
			age = s.age,
			hs = ob.hs,
			hp = ob.hp,
			an = ob.an,
			bbY = ob.bbY,
			busy = ob.busy,
			los = (ax and tx) and lineOfSight(amodel, ax, ay, az, tx, ty, tz) or nil,
		}
	end
	local aob = observe(amodel)
	emit(2, "swing", {
		sw = sw.id,
		ent = sw.ent,
		style = sw.style,
		k = sw.kind,
		i = sw.index,
		pitch = r3(sw.pitch0),
		spd = r3(sw.speed),
		ws = sw.ws,
		we = sw.we,
		sweepR = r3(sw.sweepR),
		segLen = r3(sw.segLen),
		lunge = r3(sw.lunge),
		rtt = r3(rtt),
		pd = r3(sw.pd),
		delta = r3(sw.delta),
		nlag = viewLag[sw.ent] and viewLag[sw.ent].n or 0,
		gp = r3n(sw.gapPrev), -- пауза от его прошлого замаха (комбо/спам)
		aw = AS.wAt[sw.ent] and r3(sw.tRecv - AS.wAt[sw.ent]) or nil, -- сколько назад он делал weave
	ar = r3n(alignOf(sw.ent, sw.tRecv)), -- 1 = без шифтлока
	meCd = r3(mmax(0, nextWeaveAt - sw.tRecv)), -- наш weave на кулдауне (на момент замаха)
	meStun = stunUntil > sw.tRecv or nil,
	atkLock = weaveLock[sw.ent] ~= nil and weaveLock[sw.ent] > sw.tRecv or nil, -- у него додж в кулдауне/стане
		jit = r3(REPL_STATS.jitter * 0.001),
		atk = ax and { p = v3(ax, ay, az), l = { r3(alx), r3(alz) }, v = { r3(avx), r3(avz) }, age = r3n(sw.atkAge), sz = sw.atkSz, prot = sw.atkProt, ob = aob } or nil,
		me = mx and { p = v3(mx, my, mz), l = { r3(mlx), r3(mlz) }, v = { r3(mvx), r3(mvz) } } or nil,
		sh = sh,
	})
end

local function scheduleThreats(sw)
	local inRange = false
	if myId and sw.shadows[myId] then
		local mx, _, mz = sampleAt(myId, sw.tRecv)
		local ax, _, az = sampleAt(sw.ent, sw.tRecv)
		inRange = mx ~= nil and ax ~= nil and (mx - ax) ^ 2 + (mz - az) ^ 2 <= (cfg.horizon + sw.lunge) ^ 2
	end
	-- кулаки не в руках: достаём СРАЗУ по приёму замаха рядом (equip ~0.8с). Раньше — только в момент решения при P >= pDodge,
	-- то есть позже; в логе 74 из 287 решений = blocked (canAct = false), среди них граб-дайвы по нам
	local now = clock()
	-- решается один раз на замах: вне сектора FOV или не выпал шанс — по нам не реагируем ни weave, ни уходом
	if inRange then
		sw.ignored = math.random() >= cfg.chance
		if cfg.fov.angle < 360 and not sw.ignored then
			local look = Repl.getLocal().root.CFrame.LookVector
			local mx, _, mz = sampleAt(myId, sw.tRecv)
			local ax, _, az = sampleAt(sw.ent, sw.tRecv)
			local dx, dz = ax - mx, az - mz
			local len = msqrt(dx * dx + dz * dz) * msqrt(look.X * look.X + look.Z * look.Z)
			sw.ignored = len > 1e-3 and (dx * look.X + dz * look.Z) / len < mcos(mrad(cfg.fov.angle * 0.5))
		end
		inRange = not sw.ignored
	end
	if inRange and cfg.autoEquip and not cfg.dryRun and not Combat.isFighting() and now >= nextEquipAt then
		nextEquipAt = now + 2.0
		Combat.toggleFists()
		stats.equipped += 1
	end

	local margin = cfg.marginBase + cfg.marginJitter * REPL_STATS.jitter * 0.001
	for i = 1, sw.nWin do
		local ws, we = sw.ws[i], sw.we[i]
		-- Claim приходит на сервер в [ws-40мс, ws+L], L = min(we-ws, claimLagHi) (по hit'ам: у M1 до ~0.04с ДО ws).
		-- Приход weave раньше окна ничего не стоит, позже claim — стоит удара (разбор: проигрыши при приходе на 5-18мс позже).
		-- Поэтому самый ранний допустимый приход: не раньше RTT (x >= tRecv) и так, чтобы [A, A+T] накрыло ws+L+margin.
		local L = mmin(we - ws, cfg.claimLagHi)
		local A = mmax(rtt, ws + L + margin - WEAVE.Time)
		if cfg.lateFire then
			-- последний безопасный приход (до самого раннего claim): больше информации (чужой weave, свежая позиция/взгляд)
			A = mmax(A, ws - cfg.holdBack - cfg.marginJitter * REPL_STATS.jitter * 0.001)
		end

		nThreats += 1
		threats[nThreats] = {
			sw = sw,
			wi = i,
			ws = ws,
			we = we,
			L = L,
			A = A,
			margin = margin,
			me = cfg.enabled and inRange and not sw.friend,
			fireAt = sw.tRecv + A - rtt,
			expireAt = sw.tRecv + we + 0.3,
		}
		stats.windows += 1
	end
end

local processThreats -- forward: обрабатывает окна, у которых пора решать
local agentConsider -- forward: Agent оценивает угрозу сразу при приёме свинга (уход нужен ДО fireAt weave)

local function ingest(ent, model, p, spec)
	local sw = spawnSwing(ent, model, p, spec)
	if not sw then
		return nil
	end
	scheduleThreats(sw)
	-- решение сразу в слушателе (раньше ждали следующего Heartbeat: до кадра задержки), лог — после
	processThreats(clock())
	agentConsider(sw)
	emitSwing(sw)
	return sw
end

local lastErr = nil

-- профайл кусков внутри функции: t0 = clock() при AS.prof.on (иначе nil), возвращает метку для следующего куска
AS.profMark = function(name, t0)
	if not t0 then
		return nil
	end
	local P = AS.prof
	local t1 = clock()
	local d = t1 - t0
	P.t[name] = (P.t[name] or 0) + d
	P.n[name] = (P.n[name] or 0) + 1
	if d > (P.mx[name] or 0) then
		P.mx[name] = d
	end
	return t1
end

-- исключение в слушателе не должно пропадать молча: счётчик + ev=error (дедуп по тексту)
-- name != nil: при AS.prof.on копим время/вызовы/максимум по имени (профайл рантайма; в выключенном виде — один table-индекс)
local function guarded(fn, name)
	return function(...)
		local P = AS.prof
		local t0 = P.on and name and clock()
		local ok, err = xpcall(fn, function(e)
			return tostring(e) .. "\n" .. debug.traceback()
		end, ...)
		if t0 then
			local d = clock() - t0
			P.t[name] = (P.t[name] or 0) + d
			P.n[name] = (P.n[name] or 0) + 1
			if d > (P.mx[name] or 0) then
				P.mx[name] = d
			end
		end
		if not ok then
			stats.errors += 1
			if err ~= lastErr then
				lastErr = err
				emit(0, "error", { msg = tostring(err) })
				warn("[AutoDodge] " .. tostring(err))
			end
		end
	end
end

local function onSwung(p)
	stats.swungSeen += 1
	local ent = p.entity
	if ent == myId then
		return
	end
	AS.foughtAt[ent] = clock() -- кто дерётся (замахивается) — в приоритете у AutoFarm
	local at = tracks[ent]
	if not at then
		stats.noTrack += 1
		return
	end
	local me = tracks[myId]
	if me then
		local dx, dz = me.x[me.h] - at.x[at.h], me.z[me.h] - at.z[at.h]
		if dx * dx + dz * dz > cfg.watchRange ^ 2 then
			stats.tooFar += 1
			return
		end
	end
	local r = Repl.getRemote(ent)
	ingest(ent, r and r.model, p)
end

local function onLooked(p)
	local now = clock()
	local deg = p.pitch
	for i = 1, #swings do
		local sw = swings[i]
		if sw.ent == p.entity then
			sw.looks[#sw.looks + 1] = { now, deg }
		end
	end
end

-- ============================================================ hits / telemetry

local function windowOf(sw, dt)
	local bi, bd = 1, huge
	for i = 1, sw.nWin do
		local d = dt < sw.ws[i] and sw.ws[i] - dt or (dt > sw.we[i] and dt - sw.we[i] or 0)
		if d < bd then
			bi, bd = i, d
		end
	end
	return bi, bd == 0, dt - sw.we[bi]
end

local function onHit(p)
	stats.hits += 1
	local now = clock()
	-- частицы на КАЖДОЕ твоё попадание (раньше — только на бэктрэк-claim: "работает через раз")
	if p.attacker == myId and band(p.flags, 4) == 0 and cfg.backtrack.visualize and cfg.backtrack.hitParticles then
		AS.hitBurst(p.at, band(p.flags, 1) ~= 0, band(p.flags, 2) ~= 0)
	end
	local sw = lastSwing[p.attacker]
	local dt = sw and now - sw.tRecv or nil
	local win, inWin, past
	if sw and dt < sw.we[sw.nWin] + 0.5 then
		win, inWin, past = windowOf(sw, dt)
		sw.hits[#sw.hits + 1] = { tgt = p.target, win = win, dt = dt, flags = p.flags, dmg = p.damage }
	else
		sw = nil
	end

	lastContact[p.attacker] = { tgt = p.target, t = now }

	if p.attacker == myId then
		local w = AS.leadWait[p.target]
		if w then
			AS.leadWait[p.target] = nil
			if band(p.flags, 4) == 0 then -- увернулся = не про позицию, в счёт не идёт
				AS.leadResult(w, p.damage > 0)
			end
		end
	end
	if p.damage > 0 then
		local k = p.damage >= 14 and 2 or 1
		local d = AS.dmgSeen[p.attacker] or {}
		d[k], AS.dmgSeen[p.attacker] = p.damage, d
		local asw = lastSwing[p.attacker]
		if asw and AS.hitDelay[asw.kind] and p.attacker ~= myId and not asw.grab and now - asw.tRecv > 0.1 and now - asw.tRecv < 0.8 then
			AS.hitDelay[asw.kind] = AS.hitDelay[asw.kind] * 0.9 + (now - asw.tRecv) * 0.1
		end
		if AS.onAllyHit then
			AS.onAllyHit(p, now)
		end
		AS.hurtAt[p.target] = now
		if p.damage > 0 and p.attacker ~= myId and p.target ~= myId then
			local list = AS.dmgOn[p.target] or {}
			AS.dmgOn[p.target] = list
			list[#list + 1] = { at = now, att = p.attacker, dmg = p.damage }
		end
		if p.target == myId then
			AS.hitMeAt[p.attacker] = now
		end
	end
	if p.attacker ~= myId then
		AS.foughtAt[p.attacker] = now
		AS.noteHit(p.attacker, p.target == myId, now)
	elseif band(p.flags, 4) == 0 then
		AS.hitByMe[p.target] = now
		AS.session.hits += 1
	else
		AS.session.slips += 1
	end
	if p.target ~= myId then
		AS.foughtAt[p.target] = now
	end

	local slip = band(p.flags, 4) ~= 0
	local mine = p.target == myId
	if mine and slip then
		if sw then
			sw.sounded = true
		end
		AS.sfx("dodge")
	elseif p.attacker == myId and not slip and p.damage > 0 then
		AS.sfx("hit")
	end
	local tm = not mine and not (sw and sw.grab) and meta[p.target]
	if tm and tm.model then
		local k = AS.skill[tm.model.Name]
		if not k then
			k = { n = 0, s = 0 }
			AS.skill[tm.model.Name] = k
		end
		k.n += 1
		k.s += slip and 1 or 0
		if k.n > 40 then -- старое забываем: человек мог сесть за клавиатуру или отойти
			k.n, k.s = k.n * 0.5, k.s * 0.5
		end
	end
	if slip and p.attacker == myId then
		-- наш удар увернули: игра ставит стан (weave запрещён, скорость x0.3) — клиент делает stun() в своём слушателе
		stunUntil = now + WEAVE.Stun + 0.01
		emit(1, "stun", { until_ = r3(stunUntil), by = p.target })
	end
	if slip and p.attacker ~= myId then
		-- ЛЮБОЙ увернутый удар ставит АТАКУЮЩЕМУ тот же стан (Weave.Stun): weave запрещён, скорость x0.3 — додж невозможен
		local u = now + WEAVE.Stun
		weaveLock[p.attacker] = mmax(weaveLock[p.attacker] or u, u)
		AS.lockKind[p.attacker] = "stun" -- стан: i-frame у него нет, claim можно слать сразу (раньше ждал конца несуществующего i-frame)
		emit(2, "foeStun", { ent = p.attacker, until_ = r3(u) })
	end
	if mine then
		if slip then
			stats.slipped += 1
		else
			stats.hurt += 1
		end
	end
	local ax, ay, az, alx, alz = sampleAt(p.attacker, now)
	local tx, ty, tz = sampleAt(p.target, now)
	local sh = sw and sw.shadows[p.target]
	local fw = sh and sh.fw and sh.fw[win]
	emit(1, "hit", {
		sw = sw and sw.id or nil,
		att = p.attacker,
		tgt = p.target,
		mine = mine,
		fl = p.flags,
		slip = slip,
		dmg = p.damage,
		move = p.move,
		cnt = p.count,
		at = v3(p.at.X, p.at.Y, p.at.Z),
		dt = r3n(dt),
		win = win,
		inWin = inWin,
		past = r3n(past),
		ws = sw and sw.ws[win] and r3(sw.ws[win]) or nil,
		we = sw and sw.we[win] and r3(sw.we[win]) or nil,
		P = fw and r3(fw.P) or nil,
		atkPos = ax and v3(ax, ay, az) or nil,
		atkLook = ax and { r3(alx), r3(alz) } or nil,
		tgtPos = tx and v3(tx, ty, tz) or nil,
		sinceFire = r3(now - lastFireAt),
		dec = sw and sw.dec[win] and sw.dec[win].act or nil,
	})
end

local function onWeaved(p)
	local ent = p.entity
	if ent == myId then
		return
	end
	local now = clock()
	AS.wAt[ent] = now
	-- профиль реакции: через сколько после НАШЕГО замаха мы увидели его weave (в наших часах, включает оба пинга). Хранится 6 последних,
	-- берём минимум (консервативно: его случайный weave по чужому удару даёт заниженную задержку, а не завышенную)
	local since = now - AS.swingSentAt
	if since >= 0 and since < 0.9 then
		local r = AS.react[ent]
		if not r then
			r = { n = 0 }
			AS.react[ent] = r
		end
		r.n += 1
		r[r.n % 6 + 1] = since
		r.t = now
	end
	-- Профиль кулдауна: клиентский Every 0.7с, но сервер режет weave токен-бакетом (rate 3/s, burst 4): софт без клиентского кулдауна
	-- уворачивается каждые ~0.33с. Зазоры между его weave короче Every-0.04 = у него кулдаун меньше; держим минимум зазоров за 20с
	local prevW = AS.wObs[ent]
	if prevW then
		local gap = now - prevW
		if gap > 0.12 and gap < WEAVE.Every - 0.04 then
			local f = AS.fastWeave[ent]
			if not f or now - f.t > 20 then
				f = { cd = gap }
				AS.fastWeave[ent] = f
			end
			f.cd = mmin(f.cd, gap)
			f.t = now
		end
	end
	AS.wObs[ent] = now
	AS.lockKind[ent] = "weave"
	local fw = AS.fastWeave[ent]
	local cd = (fw and now - fw.t < 20) and clamp(fw.cd + 0.03, 0.25, WEAVE.Every) or WEAVE.Every
	weaveLock[ent] = now + cd -- он только что отдоджил (реальный удар или собственный байт) — додж в кулдауне
	local cancelled = nil
	for i = 1, #swings do
		local sw = swings[i]
		if sw.ent == ent and not sw.canc and not sw.grab then
			local dt = now - sw.tRecv
			if dt >= 0 and dt <= sw.ws[sw.nWin] + cfg.cancelSlack then
				sw.canc = dt
				cancelled = sw.id
			end
		end
	end
	emit(3, "weave", { ent = ent, way = p.way, canc = cancelled })
end

-- lastSwing[ent] держит только ПОСЛЕДНИЙ замах этой сущности. Если атакующий успел кинуть второй граб/удар до
-- того, как claim первого дошёл (частый кейс при спаме грабов), GrabBegan/CombatHit привязываются к ЧУЖОМУ
-- окну — decision/P теряются молча (баг, видимый в логах: began без dec). Ищем по реальному открытому окну.
local function findSwingFor(ent, now, wantGrab)
	local best
	for i = 1, #swings do
		local sw = swings[i]
		if sw.ent == ent and sw.grab == wantGrab and not sw.grabResolved then
			local age = now - sw.tRecv
			if age >= -0.05 and age <= sw.we[sw.nWin] + 0.6 and (not best or sw.tRecv < best.tRecv) then
				best = sw
			end
		end
	end
	return best
end

-- ---- грабы: tell = GrabTried{id, kind}; claim = GrabClaim -> GrabBegan{attacker, victim} / GrabMissed
local GR = CC.Grab

-- Жертва после броска не бьётся ровно столько, сколько держит её GrabController: letsGo + Grabs.down, где
-- down = max(Grab.Down, over - letsGo + Grab.Punish). До обновления это было Grab.Down = 1.4 у всех приёмов, теперь 1.4-2.7 с по приёму.
-- Считаем так же, как игра, по пакету GrabBegan (hit/release/ends в мс, roll). Plunge (падение с края) не учтён
AS.Grabs = require(need(Shared, "Grabs"))
AS.grabDown = function(p)
	local spec = GR.List[p.grab]
	if not spec or not AS.Grabs.down then
		return GR.Down
	end
	local G = AS.Grabs
	local hit = p.hit / 1000
	local release = mmax(p.release / 1000, hit)
	local ends = mmax(p.ends / 1000, release)
	local stop = spec.Stop or 0
	local letsGo = G.when(spec.Pace, release) + stop + ((spec.Roll and p.roll == 1) and spec.Roll.Time or 0)
	local over = G.when(spec.Pace, ends) + stop
	return G.down(GR, letsGo, over), letsGo, G.when(spec.Pace, hit)
end

local function grabSpec(kind)
	local d = GR.Dive
	local k = GR.Kick -- удар ногой с разбега (GrabTried kind 3, появился в обновлении): дальше и позже обычного захвата
	if kind == 3 and k and k.Enabled then
		-- окно и габариты из конфига игры; рывок — оценка со скорости дайва, по логам (ev grab k=kicked) ещё не подогнано
		return { id = "GrabKick", w = { k.Window[1] - 0.2, k.Window[2] - 0.05 }, -- первый замеренный пинок долетел через 0.31с, раньше конфигного окна
			sweepR = k.Radius, segLen = k.Length + 1, lunge = d.Speed * k.Window[2] }
	end
	if kind == 2 and d and d.Enabled then
		-- dive/тэкл: claim около приземления (Lands); габариты Dive; From — дистанция рывка (окно — оценка, не подтверждено)
		-- окно по данным: GrabBegan приходит через 0.003-0.27с (медиана 0.09, 1478 дайвов) после tell, а не около Lands (0.73) и не по
		-- Dive.Window (0.233-0.467): решение по старому окну принималось через ~0.33с, когда дайв уже приземлился
		return { id = "GrabDive", w = { cfg.diveWindow[1], cfg.diveWindow[2] }, sweepR = d.Radius, segLen = d.Length + 1, lunge = d.From * 0.35 }
	end
	return {
		id = "Grab",
		w = { GR.Window[1], GR.Window[2] },
		sweepR = GR.Radius,
		segLen = GR.Length + 1,
		lunge = GR.Lunge.Speed * GR.Lunge.Time * cfg.lungeScale,
	}
end

local function onGrabTried(p)
	local ent = p.id
	if ent == myId then
		AS.grabAt[myId] = clock() -- наша перезарядка: и от автограба, и от ручного
	end
	if ent == myId or not cfg.grabs then
		return
	end
	local at = tracks[ent]
	if not at then
		stats.noTrack += 1
		return
	end
	stats.grabTried += 1
	if p.kind == 3 then
		AS.kickAt[ent] = clock()
	end
	AS.grabAt[ent] = clock() -- Grab.Every 30с: следующую попытку этот игрок сделает не раньше
	local r = Repl.getRemote(ent)
	emit(1, "grab", { k = "tried", ent = ent, kind = p.kind })
	ingest(ent, r and r.model, { kind = 3, index = p.kind, pitch = 0 }, grabSpec(p.kind))
end

-- P(contact) первого окна для цели tgt по swing sw (nil, если не считали)
local function shadowP(sw, tgt)
	local sh = sw.shadows[tgt]
	if sh and sh.fw and sh.fw[1] then
		return r3(sh.fw[1].P)
	end
	return nil
end

local function onGrabBegan(p)
	local now = clock()
	local sw = findSwingFor(p.attacker, now, true) or lastSwing[p.attacker]
	if sw then
		sw.grabResolved = true
	end
	if sw and sw.grab and now - sw.tRecv < sw.we[sw.nWin] + 0.6 then
		sw.hits[#sw.hits + 1] = { tgt = p.victim, win = 1, dt = now - sw.tRecv, flags = 0, dmg = 0 }
	end
	lastContact[p.attacker] = { tgt = p.victim, t = now }
	if p.victim == myId then
		stats.grabbed += 1
	end
	if p.attacker == myId then
		local dn, lg, ln = AS.grabDown(p)
		AS.grabInfo = { victim = p.victim, at = now, grab = p.grab, down = dn, letsGo = lg, lands = ln }
	end
	emit(1, "grab", {
		k = "began",
		att = p.attacker,
		victim = p.victim,
		mine = p.victim == myId,
		dt = sw and r3(now - sw.tRecv) or nil,
		sinceFire = r3(now - lastFireAt),
		dec = sw and sw.dec[1] and sw.dec[1].act or nil,
		P = sw and shadowP(sw, p.victim),
	})
end

local function onGrabMissed(attacker)
	emit(1, "grab", { k = "missed", att = attacker })
end

local function onGrabSlam(p)
	AS.slamAt[p.victim] = clock()
	local info = AS.grabInfo
	if p.attacker == myId then
		info = info and info.victim == p.victim and clock() - info.at < 6 and info or nil
		-- наш граб попал: дальше добивание по лежачему (AS.okiStep). down = сколько его не бьют после слэма (по данным пакета GrabBegan)
		-- GrabSlam приходит в момент удара о землю (lands), жертву отпускают через letsGo + down от начала приёма. Проверено по
		-- логу 1631: первый принятый удар по лежачему через 1.9-3.8с после slam (минимум 1.92 при расчёте 1.8-2.0)
		local window = info and info.lands and info.letsGo and info.letsGo + info.down - info.lands
		AS.oki = { ent = p.victim, at = clock(), down = window or cfg.grab.downFor, info = info }
	end
	emit(1, "grab", { k = "slam", att = p.attacker, victim = p.victim, mine = p.victim == myId, dmg = p.damage, fl = p.flags,
		move = info and info.grab, down = info and r3(info.down), letsGo = info and r3(info.letsGo), lands = info and r3(info.lands),
		since = info and r3(clock() - info.at) })
end

-- сырые сэмплы трека в [t0, t1] (время относительно ref), без ресемплинга: [dt, x, y, z, lx, lz, age]
local function rawTrace(id, t0, t1, ref)
	local tr = tracks[id]
	if not tr then
		return nil
	end
	local pts = {}
	local i = (tr.h - tr.n) % RING + 1
	for _ = 1, tr.n do
		local t = tr.t[i]
		if t >= t0 and t <= t1 then
			pts[#pts + 1] = { r3(t - ref), r2(tr.x[i]), r2(tr.y[i]), r2(tr.z[i]), r3(tr.lx[i]), r3(tr.lz[i]), tr.src == "snap" and tr.ag[i] or nil }
		end
		i = i % RING + 1
	end
	return pts
end

-- Самообучение отката: по попаданию атакующего ищем delta, при котором геометрия сходится (центр плато d <= min+0.15)
local function learnDelta(sw, tgt)
	local ds = {}
	local lo, step, n = 0.10, 0.02, 21
	local minD = huge
	for k = 0, n - 1 do
		local dl = lo + step * k
		local d = huge
		for wi = 1, sw.nWin do
			local dd = evalWindow(sw, wi, tgt, dl, false)
			if dd and dd < d then
				d = dd
			end
		end
		ds[k] = d
		if d < minD then
			minD = d
		end
	end
	if minD - sw.sweepR > 1.0 then
		return -- геометрия не сходится ни при каком delta: метка шумная
	end
	local first, last
	for k = 0, n - 1 do
		if ds[k] <= minD + 0.15 then
			first = first or k
			last = k
		end
	end
	local best = lo + step * (first + last) * 0.5
	local v = viewLag[sw.ent]
	if not v then
		v = { est = MODEL.delta, n = 0 }
		viewLag[sw.ent] = v
	end
	-- приор весит как 2 наблюдения: одно попадание не двигает оценку целиком
	v.est = clamp(v.est + (best - v.est) * mmax(0.1, 1 / (v.n + 3)), 0.1, 0.5)
	v.n += 1
end

local function finishSwing(sw)
	-- post-hoc: те же формулы по ФАКТИЧЕСКИМ траекториям, против фактических CombatHit
	local hitBy = {}
	for _, h in sw.hits do
		local e = hitBy[h.tgt]
		if not e then
			e = { slip = false, wins = {}, dt = h.dt }
			hitBy[h.tgt] = e
		end
		e.wins[#e.wins + 1] = h.win
		e.slip = e.slip or band(h.flags, 4) ~= 0
	end

	local rows = {}
	for tgt, sh in sw.shadows do
		local post = {}
		local near = false
		for wi = 1, sw.nWin do
			local d = evalWindow(sw, wi, tgt, sw.delta, false)
			post[wi] = r3n(d)
			if d and d < 9 then
				near = true
			end
		end
		local hb = hitBy[tgt]
		if near or hb then
			local f1 = sh.fw and sh.fw[1]
			rows[#rows + 1] = {
				e = tgt,
				me = tgt == myId or nil,
				post = post,
				P = f1 and r3(f1.P) or nil,
				f = fview(f1),
				hit = hb and not hb.slip or false,
				slip = hb and hb.slip or false,
				hw = hb and hb.wins or nil,
				hdt = hb and r3(hb.dt) or nil,
				prot = sh.prot or nil,
				sz = sh.sz or nil,
				age = sh.age,
			}
			if hb and tgt ~= myId and not (sh.prot or sh.sz) then
				learnDelta(sw, tgt)
			end
			if f1 and f1.P >= 0.03 and not sw.grab and not sw.canc and not (sh.prot or sh.sz) then
				biasLearn(sw.ent, f1.P, f1.ang, hb ~= nil)
			end
		end
	end
	if not sw.grab then
		local fk = fake[sw.ent]
		if not fk then
			fk = { n = 0, c = 0 }
			fake[sw.ent] = fk
		end
		fk.n += 1
		fk.c += sw.canc and 1 or 0
		if sw.canc then
			-- времена его отмен (от приёма Swung): по ним решаем, придёт ли отмена ПОСЛЕ момента нашего решения
			fk.ts = fk.ts or {}
			fk.ts[#fk.ts + 1] = sw.canc
			if #fk.ts > 12 then
				table.remove(fk.ts, 1)
			end
		end
		if fk.n >= 40 then
			fk.n *= 0.5
			fk.c *= 0.5
		end
	end
	local decs = {}
	for wi, d in sw.dec do
		decs[#decs + 1] = { win = wi, act = d.act }
	end

	local trace
	if cfg.logLevel >= 3 then
		trace = {}
		local ids = { sw.ent }
		for _, row in rows do
			ids[#ids + 1] = row.e
		end
		local t0, t1 = sw.tRecv - 0.4, sw.tRecv + sw.we[sw.nWin] + 0.5
		for _, id in ids do
			trace[tostring(id)] = rawTrace(id, t0, t1, sw.tRecv)
		end
	end
	local looks = {}
	for _, l in sw.looks do
		looks[#looks + 1] = { r3(l[1] - sw.tRecv), l[2] }
	end
	local v = viewLag[sw.ent]
	emit(2, "swingEnd", {
		sw = sw.id,
		ent = sw.ent,
		rows = rows,
		dec = decs,
		trace = trace,
		looks = looks,
		canc = r3n(sw.canc),
		delta = r3(sw.delta),
		deltaNow = v and r3(v.est) or nil,
	})
end

-- ============================================================ agent (движение)

-- Игровая позиция «для сервера» = наша история на (delta + RTT) назад: уход меняет ТЕКУЩИЙ удар только если успевает
-- попасть в эту историю до момента claim. Поэтому Agent полезен против медленных окон (heavy, ws >= ~0.4с) и для
-- разрыва комбо; против M1 (ws ~0.17с) физически не успевает — там работает только weave.
-- Курс выбирается перебором 16 направлений по ТОЙ ЖЕ геометрии, что и модель: зазор до зоны удара по окнам угроз.
local UserInputService = game:GetService("UserInputService")
local AG = cfg.agent
local ag = { threats = {}, n = 0, active = false, dx = 0, dz = 0, cx = 0, cz = 0, untilT = 0, lastPlan = 0, lastCmd = 0, planned = 0, moved = 0, jukeSign = 1, jukeUntil = 0, jukeOff = 0, slack = 0, jukeScale = 1 }

local agRay = RaycastParams.new()
agRay.FilterType = Enum.RaycastFilterType.Exclude
agRay.IgnoreWater = true

local DIRS = table.create(16)
for i = 0, 15 do
	local a = i * math.pi / 8
	DIRS[i + 1] = { msin(a), mcos(a) }
end

local WASD = { Enum.KeyCode.W, Enum.KeyCode.A, Enum.KeyCode.S, Enum.KeyCode.D, Enum.KeyCode.Up, Enum.KeyCode.Down, Enum.KeyCode.Left, Enum.KeyCode.Right }

local function userMoving()
	for i = 1, #WASD do
		if UserInputService:IsKeyDown(WASD[i]) then
			return true
		end
	end
	return false
end

local function canMove(now)
	local l = Repl.getLocal()
	local hum = l and l.humanoid
	if not (hum and hum.Health > 0 and l.root.Parent) then
		return false
	end
	if Move.getMode() ~= "Normal" or not Move.isGrounded() or Combat.isStunned() then
		return false
	end
	local d = Move.dash
	return not (d and d.till and d.till > now)
end

-- спринт форсируем флагом u21 (upvalue #1 Move.wantsSprint; значение сохраняем и возвращаем)
local sprintPrev = nil

local function setSprint(on)
	if on then
		if sprintPrev == nil then
			sprintPrev = debug.getupvalue(Move.wantsSprint, 1)
		end
		debug.setupvalue(Move.wantsSprint, 1, true)
	elseif sprintPrev ~= nil then
		debug.setupvalue(Move.wantsSprint, 1, sprintPrev)
		sprintPrev = nil
	end
end

local function agentStop()
	if ag.active then
		ag.active = false
		ag.cx, ag.cz = 0, 0
	end
	ag.chaseEnt = nil
	setSprint(false)
end

-- безопасность курса: нет стены в 3 стадах и есть земля в 3.5 стадах по курсу
local function pathOk(px, py, pz, dx, dz)
	if not AG.edgeCheck then
		return true
	end
	if Workspace:Raycast(V3(px, py - 0.5, pz), V3(dx * 3, 0, dz * 3), agRay) then
		return false
	end
	return Workspace:Raycast(V3(px + dx * 3.5, py + 1, pz + dz * 3.5), V3(0, -9, 0), agRay) ~= nil
end

-- зазор (мин. по угрозам и сэмплам) для курса (dx,dz); > 0 = ни один claim не достанет нашу серверную позицию
local function agentClearance(dx, dz, now, speed, base)
	local worst = huge
	local low, bodyH = cfg.bodyLow, cfg.bodyLow + cfg.bodyHigh
	for i = 1, #base do
		local b = base[i]
		local mx, my, mz
		if b.g <= now then
			mx, my, mz = b.px, b.py, b.pz -- уже история: курс на неё не влияет
		else
			local t = mmax(0, b.g - now - AG.latency)
			local move = speed * (t - AG.tau * (1 - math.exp(-t / AG.tau))) -- экспоненциальный разгон до speed
			mx, my, mz = b.px + dx * move, b.py, b.pz + dz * move
		end
		local d2 = raySeg2(b.ox, b.oy, b.oz, b.dx, b.dy, b.dz, mx, my - low, mz, bodyH)
		local clr = msqrt(d2) - b.R
		if clr < worst then
			worst = clr
		end
	end
	return worst
end

-- сэмплы угроз: атакующий (прогноз), наша позиция в момент отката (история или база для курса)
local function agentBase(now)
	local base, n = {}, 0
	local l = Repl.getLocal()
	local mp = l.root.Position
	for i = 1, #ag.threats do
		local th = ag.threats[i]
		local sw = th.sw
		local lag = targetLag(sw, myId, sw.delta)
		local pr = mrad(pitchAt(sw, now))
		local cp, sp = mcos(pr), msin(pr)
		local ws, we = sw.ws[th.wi], sw.we[th.wi]
		for k = 0, 2 do
			local cA = sw.tRecv + ws + (we - ws) * (k * 0.5)
			local ax, ay, az, alx, alz = sampleAt(sw.ent, cA)
			local g = cA - lag
			if ax and g > now - 0.6 then
				local px, py, pz
				if g <= now then
					px, py, pz = sampleAt(myId, g)
				else
					px, py, pz = mp.X, mp.Y, mp.Z
				end
				if px then
					local dx, dz = alx * cp, alz * cp
					n += 1
					base[n] = {
						g = g,
						px = px, py = py, pz = pz,
						ox = ax - dx, oy = ay + SHOULDER - sp, oz = az - dz,
						dx = dx * sw.segLen, dy = sp * sw.segLen, dz = dz * sw.segLen,
						R = sw.sweepR + cfg.hitRadius + AG.margin,
					}
				end
			end
		end
	end
	return base
end

-- диагностика: зазор для «стоять» и каждого из 16 курсов по текущим угрозам
local function agentDebug(now)
	local l = Repl.getLocal()
	local base = agentBase(now)
	local speed = (AG.sprint and not Move.noSprint) and Config.Movement.SprintSpeed or Move.getPace()
	local out = { n = #base, speed = speed, stay = agentClearance(0, 0, now, 0, base), dirs = {} }
	local mp = l.root.Position
	agRay.FilterDescendantsInstances = { l.model }
	for i = 1, 16 do
		local d = DIRS[i]
		out.dirs[i] = string.format("%d:%s%.2f", i, pathOk(mp.X, mp.Y, mp.Z, d[1], d[2]) and "" or "X", agentClearance(d[1], d[2], now, speed, base))
	end
	local samples = {}
	for i = 1, #base do
		samples[i] = string.format("g-now=%.3f R=%.2f", base[i].g - now, base[i].R)
	end
	out.samples = samples
	return out
end

local function agentPlan(now)
	local l = Repl.getLocal()
	if not (l and l.root.Parent) then
		return
	end
	local base = agentBase(now)
	if #base == 0 then
		agentStop()
		return
	end
	local speed = (AG.sprint and not Move.noSprint) and Config.Movement.SprintSpeed or Move.getPace()
	local mp = l.root.Position
	agRay.FilterDescendantsInstances = { l.model }

	local stay = agentClearance(0, 0, now, 0, base)
	local best, bx, bz = stay, 0, 0
	for i = 1, 16 do
		local d = DIRS[i]
		if pathOk(mp.X, mp.Y, mp.Z, d[1], d[2]) then
			local c = agentClearance(d[1], d[2], now, speed, base)
			-- гистерезис: не дёргаем курс из-за пустяков
			if ag.active and d[1] * ag.dx + d[2] * ag.dz > 0.9 then
				c += 0.25
			end
			if c > best then
				best, bx, bz = c, d[1], d[2]
			end
		end
	end
	ag.planned += 1
	if (bx ~= 0 or bz ~= 0) and stay <= 0 and (best > 0 or best - stay >= AG.minGain) then
		if not ag.active then
			emit(2, "agent", { act = "go", stay = r3(stay), best = r3(best), dir = { r2(bx), r2(bz) }, n = #base, thr = #ag.threats })
		end
		ag.dx, ag.dz = bx, bz
		ag.slack = best
		ag.active = true
	elseif stay > 0 then
		if ag.active then
			emit(2, "agent", { act = "stop", stay = r3(stay) })
		end
		agentStop() -- и так не достанут
	end
end

-- Родное управление Roblox вызывает Humanoid:Move в RenderStepped (приоритет Input = 100); мы — после него.
ag.debug = agentDebug

-- Джук: смещение курса (рад), меняющее сторону через случайные 0.14–0.34 с (чаще чередуем, иногда повторяем сторону —
-- ритм не угадать). Смещённый курс проверяем pathOk при каждой смене; плавность даёт turnRate в agentStep.
-- Масштаб: подход — сильнее вдали, слабее у цели; уход — только если у плана есть запас по зазору.
local function jukeOffset(now, l)
	local scale = ag.chaseEnt and ag.jukeScale or clamp((ag.slack - 0.2) / AG.jukeSlack, 0, 1)
	if scale <= 0 then
		ag.jukeOff, ag.jukeUntil = 0, 0
		return 0
	end
	if now >= ag.jukeUntil then
		local s = math.random() < 0.7 and -ag.jukeSign or ag.jukeSign
		ag.jukeSign = s
		ag.jukeUntil = now + AG.jukeMin + math.random() * (AG.jukeMax - AG.jukeMin)
		local off = s * AG.jukeAmp * (0.55 + 0.45 * math.random())
		local a = matan2(ag.dx, ag.dz) + off
		local mp = l.root.Position
		agRay.FilterDescendantsInstances = { l.model }
		ag.jukeOff = pathOk(mp.X, mp.Y, mp.Z, msin(a), mcos(a)) and off or 0
	end
	return ag.jukeOff * scale
end

local function agentStep()
	if not ag.active then
		return
	end
	local now = clock()
	if now > ag.untilT or not canMove(now) or not cfg.enabled then
		agentStop()
		return
	end
	if not AG.overrideUser and userMoving() then
		return
	end
	local l = Repl.getLocal()
	-- плавный поворот курса: максимальная угловая скорость, без мгновенных разворотов
	local dt = mmin(now - ag.lastCmd, 0.1)
	ag.lastCmd = now
	local cur = matan2(ag.cx, ag.cz)
	local tgt = matan2(ag.dx, ag.dz)
	if AG.juke then
		tgt += jukeOffset(now, l)
	end
	if ag.cx == 0 and ag.cz == 0 then
		cur = tgt
	end
	local diff = (tgt - cur + math.pi) % (2 * math.pi) - math.pi
	local step = clamp(diff, -AG.turnRate * dt, AG.turnRate * dt)
	local a = cur + step
	ag.cx, ag.cz = msin(a), mcos(a)
	if AG.sprint then
		setSprint(true)
	end
	l.humanoid:Move(V3(ag.cx, 0, ag.cz), false)
	ag.moved += 1
end

local function agentAdd(th)
	for i = 1, #ag.threats do
		if ag.threats[i] == th then
			return
		end
	end
	ag.threats[#ag.threats + 1] = th
end

-- вызывается из step(): чистка угроз и пересчёт курса
local function agentTick(now)
	local i = 1
	while i <= #ag.threats do
		local th = ag.threats[i]
		local c = th.sw.canc
		if now > th.sw.tRecv + th.we + 0.15 or (c and c <= th.sw.ws[th.wi] + cfg.cancelSlack) then
			table.remove(ag.threats, i)
		else
			i += 1
		end
	end
	if #ag.threats == 0 then
		agentStop()
		return
	end
	local untilT = 0
	for _, th in ag.threats do
		untilT = mmax(untilT, th.sw.tRecv + th.we + 0.1)
	end
	ag.untilT = untilT
	if now - ag.lastPlan >= AG.replanEvery and canMove(now) then
		ag.lastPlan = now
		agentPlan(now)
	end
end

-- Цель для ассиста/ESP: ближайший живой враг в конусе взгляда (не Protected/SafeZone)
AS.pickTarget = function(now, maxDist)
	local me = tracks[myId]
	if not me then
		return nil
	end
	local mx, mz, lx, lz = me.x[me.h], me.z[me.h], me.lx[me.h], me.lz[me.h]
	local best, bestScore, bestD
	for ent, tr in tracks do
		if ent ~= myId and tr.seen > now - 0.5 then
			local m = meta[ent]
			if not (m and (m.prot or m.sz or m.dummy)) and not AS.isFriend(ent) then
				local dx, dz = tr.x[tr.h] - mx, tr.z[tr.h] - mz
				local d = msqrt(dx * dx + dz * dz)
				if d > 0.5 and d <= maxDist then
					local dot = (dx * lx + dz * lz) / d
					if dot >= cfg.counter.chase.cone then
						local score = d * (2 - dot)
						if not bestScore or score < bestScore then
							best, bestScore, bestD = ent, score, d
						end
					end
				end
			end
		end
	end
	return best, bestD
end

-- Ассист-подход: ТОЛЬКО пока ты (или скрипт) атакуешь — подводит в зону удара и останавливается. Сам по себе не ходит;
-- если ты жмёшь WASD — не мешает (AG.overrideUser = false).
local function chaseTick(now)
	local ct = cfg.counter
	if ag.active and not ag.chaseEnt then
		agentStop() -- хвост эвэйда: угроз уже нет (иначе сюда не попали бы), а это не наш курс
	end
	local function off()
		if ag.chaseEnt then
			agentStop()
		end
	end
	if AS.fleeing or not (ct.enabled and (ct.chase.enabled or cfg.strafe.enabled)) or not myId then
		off()
		return
	end
	if (now - AS.lastSwing > ct.chase.intent and now >= AS.pinUntil) or userMoving() then
		off()
		return
	end
	local l = Repl.getLocal()
	if not (l and l.root.Parent) or not canMove(now) then
		off()
		return
	end
	local mp = l.root.Position
	local ent, d = AS.pickTarget(now, ct.chase.range)
	if now < AS.pinUntil and tracks[AS.pinEnt] then
		-- скриптовый удар по конкретной цели: ведём к ней, а не к ближайшей в конусе
		ent = AS.pinEnt
		local pt = tracks[ent]
		d = msqrt((pt.x[pt.h] - mp.X) ^ 2 + (pt.z[pt.h] - mp.Z) ^ 2)
	end
	local st = cfg.strafe
	local strafing = st.enabled and ent and now - AS.lastSwing < 1 and d < st.range and d > 0.3
	if not ent or not strafing and (d <= ct.chase.stopDist or not ct.chase.enabled) then
		off()
		return
	end
	local tr = tracks[ent]
	local ndx, ndz = (tr.x[tr.h] - mp.X) / d, (tr.z[tr.h] - mp.Z) / d
	if strafing then
		-- по кругу с неровной сменой стороны; к цели или от неё, чтобы держать keep
		if now >= (AS.strafeFlip or 0) then
			AS.strafeSide, AS.strafeFlip = math.random() < 0.5 and 1 or -1, now + 0.4 + math.random() * 0.8
		end
		local radial = clamp((d - st.keep) * 0.8, -1, 1)
		local side = AS.strafeSide * (1 - mabs(radial) * 0.6)
		local dx, dz = ndx * radial - ndz * side, ndz * radial + ndx * side
		local m = msqrt(dx * dx + dz * dz)
		ndx, ndz = dx / m, dz / m
	end
	if not pathOk(mp.X, mp.Y, mp.Z, ndx, ndz) then
		off()
		return
	end
	if not ag.active then
		emit(2, "agent", { act = "close", ent = ent, dist = r3(d) })
	end
	ag.dx, ag.dz = ndx, ndz
	ag.jukeScale = strafing and 0 or clamp((d - ct.chase.stopDist) / 5, 0.25, 1)
	ag.active = true
	ag.chaseEnt = ent
	ag.untilT = now + 0.2
end

-- Ассист-поворот: yaw удара решает клиент (root.LookVector в момент claim; сервер получает только pitch), поэтому на время
-- ТВОЕГО замаха (и пока открыт хитбокс) разворачиваем корпус к цели через родной Move.face (как у слипа/граба) — иначе родной
-- cast() бьёт туда, куда смотрит тело (без шифтлока — по ходу движения). Цель: ближайший в конусе взгляда, как у ассист-подхода.
local function faceTick(now)
	-- граб: хитбокс идёт по развороту корпуса, поэтому всё окно смотрим на грабаемого (фарм мог вести взгляд на другую цель)
	if AS.spinHit and AS.spinFace(now) then
		return
	end
	local gl = AS.grabLock
	if gl then
		local m = meta[gl.ent]
		local rp = m and m.model and m.model:FindFirstChild("HumanoidRootPart")
		local l = Repl.getLocal()
		if now < gl.till and rp and l and l.root.Parent then
			local mp = l.root.Position
			local dx, dz = rp.Position.X - mp.X, rp.Position.Z - mp.Z
			local d = msqrt(dx * dx + dz * dz)
			if d > 0.5 then
				AS.faceCur, AS.faceAt = V3(dx / d, 0, dz / d), now
				Move.face(AS.faceCur)
				AS.facing = true
				return
			end
		else
			local gs = AS.grabStats()
			emit(1, "grab", { k = "res", ent = gl.ent, claimed = gs and gl.claimed and gs.claimed > gl.claimed })
			AS.grabLock = nil
		end
	end
	-- AutoFarm: поворот ведёт только фарм (плавно, к цели вблизи и по ходу движения в дороге). Удержание Instant здесь давало
	-- бег спиной: персонаж ещё секунды смотрел туда, где бил в прошлый раз
	if AS.farmOn or AS.kiteHeld then
		AS.holdDir = nil
		local want = AS.farmFace
		if want then
			local cur = AS.faceCur or want
			local a, b = matan2(cur.X, cur.Z), matan2(want.X, want.Z)
			local diff = (b - a + math.pi) % (2 * math.pi) - math.pi
			local stepMax = 11 * mmin(now - (AS.faceAt or now), 0.1) -- рад/с: разворот как мышью, не мгновенный
			a += clamp(diff, -stepMax, stepMax)
			AS.faceCur, AS.faceAt = V3(msin(a), 0, mcos(a)), now
			Move.face(AS.faceCur)
			AS.facing = true
		elseif AS.facing then
			Move.face(nil)
			AS.facing, AS.faceCur = false, nil
		end
		return
	end
	local fc = cfg.counter.face
	-- скриптовый удар (backtrackAttack) уже развернул корпус к точке бэктрэка: поворот к ТЕКУЩЕЙ позиции цели перебил бы его
	local want = fc.enabled and now >= AS.scriptUntil and canMove(now) and (now - AS.punchAt < fc.hold or now - AS.sweptAt < 0.12)
	local ent
	if want then
		ent = AS.pinEnt and now < AS.pinUntil and AS.pinEnt or AS.pickTarget(now, fc.range)
	end
	local hold = AS.holdDir
	if hold and (userMoving() or now > AS.holdUntil) then
		AS.holdDir, hold = nil, nil
	end
	local model = ent and meta[ent].model
	local rp = model and model:FindFirstChild("HumanoidRootPart")
	if rp then
		local mp = Repl.getLocal().root.Position
		local dx, dz = rp.Position.X - mp.X, rp.Position.Z - mp.Z
		local m = msqrt(dx * dx + dz * dz)
		if m > 0.5 then
			Move.face(V3(dx / m, 0, dz / m))
			AS.facing = true
			return
		end
	end
	if hold then
		Move.face(hold) -- Instant: держим последний разворот скриптового удара
		AS.facing = true
		return
	end
	if AS.facing then
		Move.face(nil) -- отпускаем: дальше yaw снова решает шифтлок/AutoRotate
		AS.facing = false
	end
end

-- Agent решает сразу при приёме свинга: уход должен начаться как можно раньше (weave ждёт своего fireAt)
agentConsider = function(sw)
	if not AG.enabled then
		return
	end
	local me = sw.shadows[myId]
	if not me or me.prot or me.sz or sw.friend or sw.ignored then
		return
	end
	-- ассист, не автопилот: уходим ногами только когда weave НЕ может сработать (кулдаун/стан/нет кулаков) и игрок сам не идёт
	if userMoving() or (clock() >= nextWeaveAt and canWeaveNow()) then
		return
	end
	local f = scoreAll(sw, 1, clock())
	if not (f and f.P * (1 - (sw.grab and 0 or fakeRate(sw.ent))) >= (sw.grab and cfg.pDodgeGrab or AG.pTrigger)) then
		return
	end
	for i = 1, sw.nWin do
		agentAdd({ sw = sw, wi = i, we = sw.we[i] })
	end
	ag.lastPlan = 0 -- планируем сразу, не ждём replanEvery
end

-- ============================================================ due windows

-- момент решения окна: оцениваем всех кандидатов (лог/обучение), решаем только за нас
local function onDue(th, now)
	th.t0 = clock()
	local f = scoreAll(th.sw, th.wi, now)
	if th.me and cfg.enabled then
		decide(th, now, f) -- weave уходит здесь
	end
	persistScores(th.sw, th.wi) -- копии для лога/обучения — уже после отправки
end

-- ============================================================ main loop

-- Непрерывные треки для модели намерения: [id,x,y,z,lx,lz] всех, у кого есть сосед рядом (бои), раз в trackEvery
local nextTkAt = 0
local tkIds, tkX, tkZ = {}, {}, {}

local function emitTracks(now)
	local n = 0
	for id, tr in tracks do
		if tr.seen > now - 0.5 and tr.n > 0 then
			n += 1
			tkIds[n], tkX[n], tkZ[n] = id, tr.x[tr.h], tr.z[tr.h]
		end
	end
	local r2sq = cfg.trackRange ^ 2
	local list, m = {}, 0
	for i = 1, n do
		local near = false
		for j = 1, n do
			if j ~= i then
				local dx, dz = tkX[i] - tkX[j], tkZ[i] - tkZ[j]
				if dx * dx + dz * dz <= r2sq then
					near = true
					break
				end
			end
		end
		if near then
			local tr = tracks[tkIds[i]]
			local h = tr.h
			m += 1
			list[m] = { tkIds[i], r2(tr.x[h]), r2(tr.y[h]), r2(tr.z[h]), r3(tr.lx[h]), r3(tr.lz[h]) }
		end
	end
	if m > 1 then
		emitTk({ t = r3(now), me = myId, e = list })
	end
end

processThreats = function(now)
	local i = 1
	while i <= nThreats do
		local th = threats[i]
		if now >= th.fireAt and (cfg.stunBypass or now >= stunUntil) then -- без bypass в стане weave запрещён игрой: ждём конца стана
			threats[i] = threats[nThreats]
			threats[nThreats] = nil
			nThreats -= 1
			onDue(th, now)
		elseif now > th.expireAt then
			threats[i] = threats[nThreats]
			threats[nThreats] = nil
			nThreats -= 1
		else
			i += 1
		end
	end
end

-- ============================================================ бэктрэк атаки

local MAX_REWIND = Config.Hitbox.MaxRewind
-- Предел отката: по умолчанию MaxRewind (0.4, серверный контракт из Config) минус запас; cfg.backtrack.maxAge > 0 — тест лимита (F9 листает
-- 0.45/0.6/0.8/1.2): что сервер делает с viewTime > MaxRewind (клэмпит/режет/игнорит) в дампе не видно — смотри по hit/slip в логе (поле maxAge в backtrack)
AS.maxAge = function()
	local m = cfg.backtrack.maxAge
	return m > 0 and m or (MAX_REWIND - cfg.backtrack.margin)
end
-- сколько реальной истории цели сервер ещё примет: из бюджета отката уходит путь claim'а (rtt)
AS.histSpan = function()
	return mmax(0.08, AS.maxAge() - rtt)
end
local pendingBT = {} -- форжженые CombatClaim, ждущие своего окна: { ent, kind, tHit, point, fireAt, deadline }
-- vfx живёт в собственной функции: у Luau лимит 200 локалов-регистров на функцию, главный чанк уже на пределе
local vfxAdd, visDestroy = (function()
local add, destroy, cleanup
local V2 = Vector2.new

-- ============================================================ визуализация (Drawing)
-- Идея: "шов во времени". Бэктрэк = мы бьём по ПРИЗРАКУ врага (там, где сервер считает его при откате age мс назад),
-- а не по живому телу. Рисуем: нить удара от плеча в голову призрака, призрака (вертикаль + кольцо головы), рябь на полу
-- под ним, натянутую нить-шов от призрака к живой позиции (длина = на сколько он ушёл) и дугу-запал: доля дуги =
-- доля бюджета MaxRewind, потраченная на откат (текста нет — читается геометрией). Палитра — наш ассист-ряд
-- (сталь -> мята -> белый-горячий), красный/янтарь остаются за врагом. Штрихи — LIP (тушь снизу) + GLOW (тушь, цвет, жилка).
-- Один рендерер для боя и (при желании) галереи: fxDraw(fx, now) не знает, откуда пришло состояние.

-- ICONS BEGIN (генерится tools_vfx_png.py: PNG base64 пяти оттенков кольца и звёзд; как BRM5/nextgen/esp/icons.lua)
local ICONS = {
	["Ring"] = { [128] = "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" },
	["S0o"] = { [64] = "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" }, -- тонкий контур по форме звезды/кольца (Edge Outline)
	["S45o"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFXklEQVR42u2aTWhcVRTHf+/Ny7SxoSYxadrUKhVTJKAxTSkauhC1CgWhIoguXSluXXThWsHuiiC40oWgiKUFoaDWICJVijaNYNBUFO1XEmtMYz/sZGaOi/lfvAyNyZu5MxnNe3Bp35uXc879n897zovMjLV8xazxKwMgAyADIAMgAyADIAMgAyDtlQOiFtpHJJlSX0mNoDlmBpRbQIkOgNTy1GIB3cBjQL8ATFZx845/v2TqbqQLJEA7sAc4CBwChoH1Qj9ustZz4j0sWQ5KtvY0SkmjvZL+nQKmgYeB7cCbwGHgDwlWkik22te7gKeA5yXHKcm26Mm6/GVmaVZsZu1mttfMpszsuplNm9khMxsxs41mljOzRO8SaMWimROPEfGclgxTkqk9Ld+ohn5AAmwAngFeBnqBG8BPwLvAEWBGzxa94OSv5bTsrxLQBqwD+oAngWeBu/TsN+AV4D3gKlBMZVI1NkQS4DbgNZnhDUXfIvAr8DHwKTAJXAcK2khZm1oqXpQFkPPxvHx6EHhEge4O8Y8FwGHgAPB72s3XA4ATcBh4Q9H3LeBO4FEJtigAvgQmZCEzAqPsbRYPlFib7pOGh4AHBUCbgD4O/AI8B8wBLwLjHsANrwPwNPkDcFRCbAZeBd4GHgL2AvcC9+lvisB54JzMdk7WgbTcLXe6HdjqyWbAj8AnwGfABeAlZYCjkqFcaz0S1dETdBq7B3hfFvG0InEO2KjN7wLuBwaAnhVUkAZcAs4Ap4GvgW+BBWl5h/iVxO/7egCop4hxVnAB+AJ4AhiVtopKlZf0W5sA6ZOl9ACd0jyyhHm9Py1XWZAbFUQvL2BHRetD8a6rGg1RxV0FjgH7gMeBDxSQTFr6C7gGXJYLxF7hFFWV1KUqbcZe5igIuH36/Zh4111KUqcVLKoImZWpb1dRVK4qSCIv8JX/xfz95QORyI2GZCGnxNtW8zhs2thl4KSi/5BMPr7Juw6U4hKrVJUdqrPOoIA4KZ7RagPgNFsAvpHwQ/LX0FdeFoZ4FUIcyUMA4LR6RvSclkqBegauGkxEOxKvUoijeAgAXLA7C1xRHu8OfDqMRXOreJwNdegKJWRJaewi0AFsCtg1cifATaJ9UbxKrdITdLV7WdEf5WkCAuDTdBkmbiULcNF4TvedDbCATt3PedmHVgKgLP8EuKUBWcDRvOJVoVlbvFUAcHGgQ/fXGiCro9kRyv9DAxB5Xdn5gL1B87IM4hG1EgCRF5W79GzBEz4EAD7NLi/rRK1iAS5Kb1GQmm2ABcyK9hYvy7SMBeSAbfLPc0pVISdGZdE8Lx7bQqXZOOCQYkCCTupklwtoATnRnNT9QKhhTKhKMA+MiN6ETmqhr4JaZIhXPgTASaAK8FZgN5Wu7YQaFeVl+v0raYhUnzidde0Wzz/rzQhxAAtqA3bqsHIa+NlrauS8Hn7kuYsbdKzXWqdnuap3E8+VijoGT1DpLe5covHS9J7gBvXpcsBHKljyMlk33Ki3KerczPUfd4nn5+oMrQoATlP9VKayC8AJaT9RwdKItvgJ/X+PeC94dUFTAYik/f3S5hH55Aj/DEbu9jbsxmYrHYyMat1sMHKcyoxwP/C6dwgjG401CYA1PRz9X43H1/wHEmmEiCTEoJmNmdm8mY2b2Qtm1qvfEr1Hg1bk8ekV73HJMibZUsmQpDzxtVGZzm4GxhQDvpOfN+OTOVcQxQqA7ygAHqAypd6hQoyVukItMaAHeECRfcYLfqzSZ3KxYsMQ8JVqiIYGwdib/LTah5LFtPIkdYzCyg38HK6W7xRoZh2QdYUzADIAMgAyADIAMgAyADIA/uvX386xHpKGI420AAAAAElFTkSuQmCC" },
	["Ringo"] = { [128] = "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" },
	["S0"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFEklEQVR42u1ba1PjSAxsgVmCQxJgubv//+e2il2OvMfAEfd9OA2n1c44sHFiHnaVaiYJsdOtlkYjGyGJz3wc4ZMfPQE9AT0BPQE9AT0BHR0kr0hefWYFDNU6O4qOCSi7DoGiY8Bl5v3wkQiw4MR9dpZ5vzwUGcUBgEsKJMkxgIHOJyKycETRnSe8FwJywP04MgoYAVhFbracN7xlAkoHVBpUMIwK0Lk47/vRXiO8xWWwNKCtHfmR5KWCPlMb6ntHme94K9+aAlLg0fDe2BAQFTAGsDTepvP8XpRQ7NHzKQPJkcZ8aQgoAYxIjkVk6QhggozWSCgOAN7L+ALAuXq9NAo418+CA12/4DeELggoXwj6eU7ywsjfK2AIYEyyEpGZ8/o2Mn6bhLZyQGPSU/ADAJcq/3O3DxgCqAA8Angk+SAi946AWs9lSWBXOaDckvAs+Di/Vu+PDAkxBM4BPAD4R+0JwDcD0IIXA152VUHRoudTYXCky96fGt8TAz6aJ2ADoCa5EZHv5lp1prbYSQnFjt5HDrQB/4dKf6IKGDsSIgGPEXw0khSRH4nfkFPCq1XQhgKySlDPXxrvR/CWhFgKPxkCnhPgfxzITeYaqUrxICHQVOzEhHdtgFvvT9wIAPcp8KZyPAZwKyJVAwm/FQrFDrV+ahsbl7pLB9KC9waN/00CvA2rguRURKYJZ9jvvCoMirbkrxXehcv0Vu4W9IUxaPzXDeCPAZwA+ELyDMBMt887h0HRQmNz4mI6VnUjM1oFRIVcAfiqp3nKgD824E8AfNEdZKmELxKK2D8B2swYmWJmaKq50pBwbkiw3r8CcE3yBABE5NrGvAFeKOhTtTNzvRGAiXaV1wCWIjJvnQC9QAQWy9eBG6OV5keWjgSrgK8RvF5jICJ/OcADPc9KLSjQSueVsXsAFcl783kAsBaRu/7GSFMie+UDEqV+Z9JSCAw0BO4B3AK4AzADMFdbGgWsVAHBjWsXAtz7KqAZeKVkXCaSYKVL24Nm+Fjk2LUeKnso+L8BTA0BC7VIwtKQEF/HJPiSbfN+VgFlfamJMS6Dj2Zjs2kocuL17xT81Hg/KiCSsDSv4zJYo8OOkF1/qZ2cQLIyBNja/pcKTxMe1OvR814BC/M6FkKbRL/gIAQEVw36LSlFZEbyQWWfAy+6zJ3qe/OELcx8ZkphJhxh5wfZDNGVoT+ZJrVvJDcNFd6xaYvPnacXRhVT3QzVDX1CdlUJMkeCEvGd/y8zHnxhOkI21hfG63e6HeYW8AfNAcHd/fFtK58kf5D0vYJjjf94N2hlwEcCpgq+TlhOAaELBfj5Lw1MEbnRLa3d2Jw6AiIJc83yN+Y8dYMK2MUqEBJ3fZsamKJrfWE2NqfGYyu3zN0a0H5MeZ5dd4Xp2lW+gSkiUpGcqvS/6J5hrZ/b4mZqsr0HXrfl+TYICA336FINTBGRqe7nB6ZihClrbWWXA52y0NWdofCCG5WejJnZLwSngJkWOXgB6J3BtxUCORKYujcoIgtzf9AqYKnlLTMEoG3wbeYATwITfXsbDgvdGVZGAQtXNKVAo03wbT8gsU0Jz6PmgitLgGtt5UhAm+D38YRITglMtLDX2smJczaAt2N4688IhS3PANKUv5WZ15m/43t7SCpHxE95QUTm2sNDopnJj/CYXAqAV0WV2dCEj/qkaMi8DsDnfFY44JM9K+yPNd5ZWxz9P0z0BPQE9AT0BPQE9AR8mONfwj+slEprYpoAAAAASUVORK5CYII=" },
	["S45"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAFHElEQVR42u2b22sbVxDGfyNLvshOcV1MSkIxxZTQpHXbkIdCS99K/+bSt5JCHkybNk1KCaaY4ODEyBdJlnzV9MHfmuPNaiXtri2CdmGwtGjnzPedOXPmzKzN3Znkq8KEXyUBJQElASUBJQElASUBJQEDL3dfel9AjWKrjZIKu/uKmW3msK0+5O86OcCPZKONehZw9/tm9iIjaBt2mCxkZLBtdAI00CMzWx8SuPUBbymgw+8+DBFD2lQMARrwBzP7dQTgNqQX+IC/nRFsuT4CNPBPwG9m1g7Ah0DTwKd5QBL48HNH4y8A35nZz1kx5CVgAfgR+N3MdhJA2wie4APAX/nu7svAQ+CXYAJuloAo6gLfA38Bb8ys24eELAS8A97d54DbwBrwOOeulJ8AoO7uq8C3wAugAeya2UkKAZay/hMJcPdpYAn4CLgPPDGzjTxbJkA1L3iBeSPwj4B/gUV3bwFtMzscwgv6zr67zwMLwC1gEbgHrGtMkw2dcRAQgTcz67p7Q+C/AV4CTaDj7kfAEXACHJvZaZoHuHsNmAGmgVlJHfgA+Az4A2jEllpmEvJ6QBjRdzVDL4GvgQ2gDXQF/gQ4c/dzoCfx4PmKZEp2TUvm5AGrwFNgX2NZQu5wYwTU425tZidy+6bAfwX8BxzKA06BM+A8AO+xuBASUNPszwOfAn9Kd0vxJR5IM3lBtYCZD6UtI9oC/yWwqXsnIxIwLVArwLOY7ngg9Zv0gHq//d7MDrXmu5r5TeAL4JXunQ5JQE2u/wnwt3R1gaNYUI3AZ44FRXhA3BOigHckY14BD4At3TsbQEBVrn8XeC4doc5wLM8bC6o5XT9pGUQB71R/uwL/AHite+d9CJiS698R+G5MV1Ju4Qnb6bURUB+QzxtwrFmO5FQz91okbOteEgE14GOBDwNnJMd9xgz1jLQMqgW7P2Z2qq0ulDPN3rZI2NG90PAqsCzwYcC8FOUQFLkMisoD4kb1EuRcM7rj7p+b2Z7uA1Tc/UMz+ycWKONiA1LpG40BpBjUSzjMRHJmZnsCHKV/iJCzlOd6KYRn9oIiPSCe26dJz8zo9S4wVSqVQaTF40VZFh/3EhhUzrIBUnH3aOajJVAZ4jmKyP+LICBcc55gVBqYqtb/ZRA0sygIbqeR1qd24HmIqRY8+5FUEiRKcZcV7a9sgwK/DLzVb5N09CN8LEsg0Qt0np+KSXS4iZKcfonQW/2moWeu6HH3mpmdFzX7WQjoxLJBTziVzUhvNXasvRMkOWmpcEO/3dOzoa4Zpcdp1eTOTcUAEjzAg0JGLSho3A3S22EOQ3t6Zj+ma7pfsXRcMSBpGcwG5ay6jrTPMxyH9/XsQUxnYe6flYBOrPsTlqznZeScKjkrOs9nLYgcSEdTOmfdfd7Mmn08oDMODwg/L4icBZWxnhVQEmtKVzPQfVDUjpCVgE6866u6/S1Vb1dVw3unKBo76AxbFG1KZwtouvu0mR3FSBhrVdjVtFhU6fppVBbX7BdRFm9Jd1tjbY07D7j0Anevc9Gxuae6/b4MHrkxon2+m9AYaQr8PaDl7rvS7eNqjIQk3OaiXbVedGtMAe8gaI21NFZUfh9rawx1adeAJ1xjc1RrfsvddwV+zd2beZuj1ZzgF7hoUT+OtceTMsRC2uNy+w13bwIP3b0xtvb4RL8gMdGvyEz0S1IT/ZrcRL8o6e5LZrbLe/Kq7LC2WvlfY5Rvi5cElASUBJQElASUBJQETOb1P5HZGY01rCJNAAAAAElFTkSuQmCC" },
}
-- 3D-плитки (tools_icons3d.py, глифы Lucide): PNG 128x128, при первой нужде пишутся в workspace и грузятся как Decal (getcustomasset)
local ICON3D = {
	NoDodge = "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",
	Rewind = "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",
	Reflex = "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",
	Feint = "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",
	Danger = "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"
}

-- капли HitParticles (tools_icons3d.py -> icon_drop_*.png): стеклянные шарики пяти оттенков iri, 64px
ICONS.Drop = { [64] = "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" }

-- liquid glass: стеклянные капли-иконки без плиты (tools_icons3d.py -> icon_glass_*.png): Drawing Image, без ViewportFrame
local ICON_GLASS = {
	NoDodge = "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",
	Rewind = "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",
	Reflex = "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",
	Feint = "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",
	Danger = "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",
}
-- ICONS END

local WHITE = Color3.new(1, 1, 1)
local PAL = {
	ink = Color3.fromRGB(8, 12, 18),
	steel = Color3.fromRGB(118, 154, 178),
	mint = Color3.fromRGB(92, 255, 192),
	hot = Color3.fromRGB(238, 255, 249),
}

-- Палитры визуалов (меняются из UI): у каждого эффекта два цвета и прозрачность. Перелив идёт по оттенку (mint -> orchid
-- проходит через голубой, а не через серый), таблица из 21 шага: Color пишется в объект только при смене шага
AS.paint = {
	esp = { a = PAL.mint, b = Color3.fromRGB(225, 160, 255), alpha = 1 },
	ghost = { a = PAL.mint, b = Color3.fromRGB(225, 160, 255), alpha = 1 },
	particles = { a = PAL.mint, b = Color3.fromRGB(225, 160, 255), alpha = 1 },
	radius = { a = PAL.mint, b = Color3.fromRGB(225, 160, 255) },
	icons = { a = PAL.mint, b = Color3.fromRGB(225, 160, 255), alpha = 1 },
	future = Color3.fromRGB(60, 255, 120), -- призрак «где цель будет на сервере»
	miss = PAL.steel, -- призраки и тропа, до которых не достать
	outline = { color = PAL.mint, alpha = 0.65 },
	trail = { a = PAL.mint, b = Color3.fromRGB(225, 160, 255), alpha = 1 },
	selfTrail = { a = Color3.fromRGB(255, 190, 110), b = Color3.fromRGB(255, 110, 190), alpha = 1 },
	stroke = PAL.ink, -- контур маркера TargetESP
}

function AS.grad(name, t)
	local p = AS.paint[name]
	local lut = p.lut
	if not lut then
		local h1, s1, v1 = p.a:ToHSV()
		local h2, s2, v2 = p.b:ToHSV()
		local dh = (h2 - h1 + 0.5) % 1 - 0.5
		lut = table.create(21)
		for i = 0, 20 do
			local u = i / 20
			lut[i + 1] = Color3.fromHSV((h1 + dh * u) % 1, s1 + (s2 - s1) * u, v1 + (v2 - v1) * u)
		end
		p.lut = lut
	end
	local u = t % 2
	return lut[mfloor((u < 1 and u or 2 - u) * 20 + 0.5) + 1]
end

local vis = {
	lines = {}, nLine = 0,
	imgs = {}, -- [имя] = { n = занято в кадре, list = Drawing Image }: у каждого объекта СВОЯ картинка навсегда (Data не перезаписываем)
	bytes = {}, -- [name][tier] = декодированный PNG
	fx = {}, -- живые вспышки бэктрэка
	trash = {}, -- вытесненные вспышки: их призраков убирает render-поток
	conn = nil,
	cf = nil, vpx = 0, vpy = 0, f = 1, -- камера кадра
	mul = 1, -- прозрачность эффекта, который сейчас рисуется
}

local function wrapDraw(class, z)
	local o = Drawing.new(class)
	o.ZIndex = z
	o.Visible = false
	return { o = o, vis = false, z = z }
end

local function showW(w)
	if not w.vis then
		w.o.Visible = true
		w.vis = true
	end
end

local function pLine(ax, ay, bx, by, col, th, alpha, z)
	alpha = mmin(1, alpha * vis.mul)
	local n = vis.nLine + 1
	vis.nLine = n
	local w = vis.lines[n]
	if not w then
		w = wrapDraw("Line", z)
		vis.lines[n] = w
	end
	local o = w.o
	if w.z ~= z then
		o.ZIndex = z
		w.z = z
	end
	if w.ax ~= ax or w.ay ~= ay then
		o.From = V2(ax, ay)
		w.ax, w.ay = ax, ay
	end
	if w.bx ~= bx or w.by ~= by then
		o.To = V2(bx, by)
		w.bx, w.by = bx, by
	end
	if w.col ~= col then
		o.Color = col
		w.col = col
	end
	if w.th ~= th then
		o.Thickness = th
		w.th = th
	end
	if w.a ~= alpha then
		o.Transparency = alpha
		w.a = alpha
	end
	showW(w)
end

local function pIcon(name, tier, x, y, alpha, size, z, sizeY, color)
	alpha = mmin(1, alpha * vis.mul)
	color = color or WHITE
	size = size or tier
	sizeY = sizeY or size
	local set = ICONS[name]
	if not (set and set[tier] and crypt and crypt.base64decode) then
		return
	end
	local byName = vis.bytes[name]
	if not byName then
		byName = {}
		vis.bytes[name] = byName
	end
	local data = byName[tier]
	if not data then
		data = crypt.base64decode(set[tier])
		byName[tier] = data
	end
	local pool = vis.imgs[name]
	if not pool then
		pool = { n = 0, list = {} }
		vis.imgs[name] = pool
	end
	local n = pool.n + 1
	pool.n = n
	local w = pool.list[n]
	if not w then
		w = wrapDraw("Image", 9)
		w.o.Data = data -- один раз на объект: повторная запись Data пересоздаёт текстуру (утечка/просадка при смене картинок в пуле)
		pool.list[n] = w
	end
	local o = w.o
	if w.z ~= (z or 9) then
		o.ZIndex = z or 9
		w.z = z or 9
	end
	if w.sz ~= size or w.sy ~= sizeY then
		o.Size = V2(size, sizeY)
		w.sz, w.sy = size, sizeY
	end
	local px, py = x - size * 0.5, y - sizeY * 0.5
	if w.x ~= px or w.y ~= py then
		o.Position = V2(px, py)
		w.x, w.y = px, py
	end
	if w.a ~= alpha then
		o.Transparency = alpha
		w.a = alpha
	end
	if w.col ~= color then
		o.Color = color
		w.col = color
	end
	showW(w)
end

-- звезда: два положения лучей (0° и 45°) перетекают друг в друга вместе с вращательным мерцанием (f2)
local function pStar(x, y, alpha, size, f2, z, color)
	pIcon("S0", 64, x, y, alpha * f2, size, z or 0, nil, color)
	pIcon("S45", 64, x, y, alpha * (1 - f2), size, z or 0, nil, color)
end

-- Видимы только объекты до n текущего или прошлого кадра, поэтому прячем диапазон (n, prev], а не весь пул
local function hideUnused()
	local lines = vis.lines
	for i = vis.nLine + 1, mmin(vis.prevLine or 0, #lines) do
		local w = lines[i]
		if w.vis then
			w.o.Visible = false
			w.vis = false
		end
	end
	vis.prevLine = vis.nLine
	for _, pool in vis.imgs do
		local list = pool.list
		for i = pool.n + 1, mmin(pool.prev or #list, #list) do
			local w = list[i]
			if w.vis then
				w.o.Visible = false
				w.vis = false
			end
		end
		pool.prev = pool.n
	end
end

-- проекция в камерном пространстве: сегмент, пересёкший near-плоскость, обрезается, а не выбрасывается целиком
local NEAR = 0.15
local function seg3(a, b, col, th, alpha, z)
	-- координаты камеры скалярными произведениями с её осями (то же, что CFrame:PointToObjectSpace, но без вызова и без Vector3)
	local cx, cy, cz = vis.cx, vis.cy, vis.cz
	local rx, ry, rz, ux, uy, uz, lx, ly, lz = vis.rx, vis.ry, vis.rz, vis.ux, vis.uy, vis.uz, vis.lx, vis.ly, vis.lz
	local ax, ay, az = a.X - cx, a.Y - cy, a.Z - cz
	local bx, by, bz = b.X - cx, b.Y - cy, b.Z - cz
	local xa, ya, za = ax * rx + ay * ry + az * rz, ax * ux + ay * uy + az * uz, ax * lx + ay * ly + az * lz
	local xb, yb, zb = bx * rx + by * ry + bz * rz, bx * ux + by * uy + bz * uz, bx * lx + by * ly + bz * lz
	if za < NEAR and zb < NEAR then
		return
	end
	if za < NEAR then
		local t = (NEAR - za) / (zb - za)
		xa, ya, za = xa + (xb - xa) * t, ya + (yb - ya) * t, NEAR
	elseif zb < NEAR then
		local t = (NEAR - zb) / (za - zb)
		xb, yb, zb = xb + (xa - xb) * t, yb + (ya - yb) * t, NEAR
	end
	local f, hx, hy = vis.f, vis.vpx * 0.5, vis.vpy * 0.5
	local depth = (za + zb) * 0.5
	local k = clamp(16 / depth, 0.6, 1.5) -- ближе = толще
	pLine(hx + xa / za * f, hy - ya / za * f, hx + xb / zb * f, hy - yb / zb * f, col, th * k, alpha, z)
end

local function pt3(v)
	local dx, dy, dz = v.X - vis.cx, v.Y - vis.cy, v.Z - vis.cz
	local z = dx * vis.lx + dy * vis.ly + dz * vis.lz
	if z < NEAR then
		return nil
	end
	return vis.vpx * 0.5 + (dx * vis.rx + dy * vis.ry + dz * vis.rz) / z * vis.f, vis.vpy * 0.5 - (dx * vis.ux + dy * vis.uy + dz * vis.uz) / z * vis.f, z
end

-- то же, что pt3, но от чисел: частицам не нужен Vector3 на каждую точку каждого кадра
local function pt3n(x, y, z)
	local dx, dy, dz = x - vis.cx, y - vis.cy, z - vis.cz
	local d = dx * vis.lx + dy * vis.ly + dz * vis.lz
	if d < NEAR then
		return nil
	end
	return vis.vpx * 0.5 + (dx * vis.rx + dy * vis.ry + dz * vis.rz) / d * vis.f, vis.vpy * 0.5 - (dx * vis.ux + dy * vis.uy + dz * vis.uz) / d * vis.f, d
end

local function easeOut(x)
	x = clamp(x, 0, 1)
	return 1 - (1 - x) ^ 3
end

-- ------------------------------------------------------------ ghost-оппонент (чамсы через ViewportFrame)
-- Концепт: бэктрэк бьёт по ПРИЗРАКУ врага (там, где сервер держит его при откате). Показываем его самого: клон
-- модели из Neon поверх мира (ViewportFrame с камерой, синхронной игровой, — не обрезается стенами), тает за время
-- жизни; под ним рябь на полу и искры в точке удара. Рядом живёт TargetESP на текущей цели.
local ghostGui, ghostVF, ghostCam, targetHL

local function ensureGui()
	if ghostGui then
		return true -- .Parent у инстанса в CoreGui из потока без Plugin-capability читать нельзя: просто помним, что создали
	end
	local g = Instance.new("ScreenGui")
	g.Name = "ADVfx"
	g.IgnoreGuiInset = true
	g.ResetOnSpawn = false
	g.DisplayOrder = 40
	local vf = Instance.new("ViewportFrame")
	vf.Size = UDim2.fromScale(1, 1)
	vf.Visible = false -- включается в visFrame, только когда есть что рисовать
	vf.BackgroundTransparency = 1
	vf.Ambient = Color3.new(1, 1, 1)
	vf.LightColor = Color3.new(1, 1, 1)
	local cam = Instance.new("Camera")
	cam.Parent = vf
	vf.CurrentCamera = cam
	vf.Parent = g
	local hl = Instance.new("Highlight")
	hl.FillTransparency = 1
	hl.OutlineColor = PAL.mint
	hl.OutlineTransparency = 0.35
	hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	hl.Parent = g
	targetHL = hl
	g.Parent = gethui()
	ghostGui, ghostVF, ghostCam = g, vf, cam
	return true
end

local DROP = { "Decal", "Texture", "SurfaceAppearance", "Shirt", "Pants", "ShirtGraphic", "BodyColors", "Script", "LocalScript", "Humanoid", "Sound", "ParticleEmitter", "Highlight", "BillboardGui", "SurfaceGui", "ForceField", "Animator", "JointInstance", "WeldConstraint" }

-- ------------------------------------------------------------ история цели: постоянные призраки (0..MaxRewind)
-- Пока цель выбрана, рядом с ней ВСЕГДА стоят GN призраков — где сервер держит её при откате age = maxAge*i/GN.
-- Поза каждого призрака = живая поза цели (CFrame частей берётся с живой модели каждый кадр), позиция = история треков.
-- Цвет/прозрачность гладко плывут (никакого мигания): стальные = сюда не достать, мятные = достать, белый-горячий = ТУДА БИТЬ
-- (ровно тот возраст, который выберет бэктрэк). На лучшем — скобки вокруг тела и прицел на голове; цепочка голов = тропа.
local GH = { ent = nil, model = nil, slots = {}, cache = {}, pos = {}, kept = table.create(33, 0), times = {}, lastTry = 0, n = 4, step = 1 / 30, shown = false }

local function ghostsDrop()
	for _, s in GH.slots do
		s.model:Destroy()
	end
	table.clear(GH.slots)
	for _, c in GH.cache do
		for _, s in c.slots do
			s.model:Destroy()
		end
	end
	table.clear(GH.cache)
	GH.ent, GH.model = nil, nil
end

-- Парковка: клоны текущей цели прячем (Parent = nil) в кэш на 6 целей. В толпе цель сменяется постоянно, а клон персонажа ~3 мс +
-- Destroy четырёх клонов на каждую смену — это и есть "просадка на больших серверах" (на малых цель стабильна)
local function ghostsPark()
	local ent, model = GH.ent, GH.model
	if #GH.slots > 0 and ent and model and model.Parent then
		for _, s in GH.slots do
			s.model.Parent = nil
			s.last, s.tr, s.placed = 1, 1, false
			for _, e in s.list do
				e[1].Transparency = 1
			end
		end
		local old = GH.cache[ent]
		if old then
			for _, s in old.slots do
				s.model:Destroy()
			end
		end
		GH.cache[ent] = { model = model, slots = GH.slots, at = clock() }
		GH.slots = {}
		local n, oldest, oe = 0, huge, nil
		for e, c in GH.cache do
			n += 1
			if c.at < oldest then
				oldest, oe = c.at, e
			end
		end
		if n > 6 then
			for _, s in GH.cache[oe].slots do
				s.model:Destroy()
			end
			GH.cache[oe] = nil
		end
		GH.ent, GH.model = nil, nil
	else
		for _, s in GH.slots do
			s.model:Destroy()
		end
		table.clear(GH.slots)
		GH.ent, GH.model = nil, nil
	end
end

-- клон живой модели: Neon-чамсы, без суставов (каждую часть двигаем сами), список пар {клон, оригинал}
local function cloneGhost(model)
	local was = model.Archivable
	model.Archivable = true
	local c = model:Clone()
	model.Archivable = was
	if not c then
		return nil
	end
	-- Clone() выбрасывает часть потомков (замер: 115 -> 105), поэтому пары ищем по пути относительно корня, не по индексу
	local live, rl = {}, #model:GetFullName()
	for _, d in model:GetDescendants() do
		if d:IsA("BasePart") then
			live[d:GetFullName():sub(rl + 1)] = d
		end
	end
	local rc = #c:GetFullName()
	local list, kill, root = {}, {}, nil
	for _, d in c:GetDescendants() do
		if d:IsA("BasePart") then
			local lp = live[d:GetFullName():sub(rc + 1)]
			if not lp then
				d.Transparency = 1
				d.Anchored = true
				continue
			end
			d.Anchored = true
			d.CanCollide = false
			d.CanQuery = false
			d.CanTouch = false
			d.CastShadow = false
			d.Material = Enum.Material.Neon
			d.Color = PAL.steel
			if d:IsA("MeshPart") then
				d.TextureID = ""
			end
			if d.Name == "HumanoidRootPart" then
				d.Transparency = 1
				root = lp
			elseif lp.Transparency < 0.95 and (lp.Parent == model or cfg.backtrack.ghostAccessories) then
				d.Transparency = 1 -- клон рождается скрытым: иначе до первой записи он непрозрачный и стоит там, где цель была при клонировании
				list[#list + 1] = { d, lp }
			else
				d.Transparency = 1
			end
		elseif d:IsA("SpecialMesh") then
			d.TextureId = ""
		else
			for _, cls in DROP do
				if d:IsA(cls) then
					kill[#kill + 1] = d
					break
				end
			end
		end
	end
	for _, d in kill do
		d:Destroy()
	end
	if not root then
		c:Destroy()
		return nil
	end
	c.Parent = ghostVF
	return { model = c, list = list, root = root, tr = 1, last = 1, col = nil, placed = false }
end

-- горизонтальное кольцо-спрайт в мире (zi — слой Drawing)
local function scanRing(x, yy, z, R, alpha, t, zi, stroke)
	local cx, cy, zc = pt3(V3(x, yy, z))
	if not cx or alpha <= 0.01 then
		return
	end
	local cp = vis.cf.Position
	local dx, dy, dz = x - cp.X, yy - cp.Y, z - cp.Z
	local sinE = mabs(dy) / msqrt(dx * dx + dy * dy + dz * dz)
	local w = R * vis.f / zc * 2.564 -- кольцо в PNG лежит на 0.78 полуразмера
	if stroke then
		pIcon("Ringo", 128, cx, cy, alpha * 0.75, w, zi - 1, w * clamp(sinE, 0.1, 1), stroke)
	end
	pIcon("Ring", 128, cx, cy, alpha, w, zi or 0, w * clamp(sinE, 0.1, 1), AS.grad("esp", t))
end

-- ------------------------------------------------------------ HitParticles (cfg.backtrack.hitFx)
-- Летят от места КАЖДОГО твоего попадания (CombatHit с attacker = ты, не slip), а не только от бэктрэк-удара. Брызги идут ОТ тебя и вверх.
--   drops     стеклянные капли: гравитация, отскок от пола, лужицей ползут и тают, три эха
--   shards    стеклянные осколки: штрихи по скорости (тушь, цвет, блик)
--   stars     четырёхлучевые звёзды BRM с мерцанием, лёгкие
--   comets    капля с длинным хвостом-лентой, цвет течёт по хвосту
--   sparks    классические искры: быстрые яркие штрихи с тушью, горячая сердцевина
--   confetti  кувыркающиеся цветные пластинки: тормозят в воздухе, планируют вниз
--   embers    светлячки: медленно поднимаются, дрожат, мерцают
--   lightning рваные молнии от точки удара (3-4 штуки на 0.22с)
--   shockwave три расходящихся кольца и лучи по земле
--   mix       случайный из drops/shards/sparks/confetti/stars на каждый удар
local sparks = {}
local hpRings = {} -- { p, t0, delay, R, life }
local hpBolts = {} -- { pts, t0, life, ci }
local HP_G = 22
local HP_MIX = { "drops", "shards", "sparks", "confetti", "stars" }

local HP_PARAMS = { -- n, life, drag/gravity задаются в burst и sparksDraw
	drops = { n = 16, life = 0.9 },
	shards = { n = 12, life = 0.6 },
	stars = { n = 10, life = 0.7 },
	comets = { n = 9, life = 0.85 },
	sparks = { n = 22, life = 0.3 },
	confetti = { n = 26, life = 0.9 },
	embers = { n = 14, life = 1.0 },
}

local function hpRing(pos, delay, R)
	hpRings[#hpRings + 1] = { p = pos, t0 = clock(), delay = delay, R = R, life = 0.45 * cfg.backtrack.hitLife }
end

local function burst(pos, from, ground, power, style)
	local st = style or cfg.backtrack.hitFx
	if st == "mix" then
		st = HP_MIX[math.random(1, #HP_MIX)]
	end
	local now = clock()
	local bt = cfg.backtrack
	local count, speed = bt.hitCount, bt.hitSpeed
	if st == "lightning" then
		for _ = 1, mmax(1, mfloor(3 * power * count + 0.5)) do
			local a = math.random() * 6.2831853
			local dir = V3(mcos(a) * 0.8, 0.5 + math.random() * 0.9, msin(a) * 0.8).Unit
			local pts, cur = { pos }, pos
			for k = 1, 6 do
				cur = cur + dir * ((0.3 + math.random() * 0.15) * speed) + V3(math.random() - 0.5, math.random() - 0.5, math.random() - 0.5) * 0.5
				pts[#pts + 1] = cur
			end
			hpBolts[#hpBolts + 1] = { pts = pts, t0 = now, life = 0.22 * bt.hitLife, ci = math.random(1, 5) }
		end
		hpRing(pos, 0, 1.0)
		return
	elseif st == "shockwave" then
		for k = 0, mmax(1, mfloor(3 * count + 0.5)) - 1 do
			hpRing(pos, k * 0.07, (1.6 + k * 0.5) * speed)
		end
		return
	end
	local prm = HP_PARAMS[st]
	local away = V3(pos.X - from.X, 0, pos.Z - from.Z)
	local base = away.Magnitude > 0.1 and away.Unit or V3(0, 0, 1)
	local fast = st == "sparks" and 1.8 or 1
	for _ = 1, mmax(1, mfloor(prm.n * power * count + 0.5)) do
		local a = math.random() * 6.2831853
		local out = base * ((2.5 + math.random() * 5) * fast) + V3(mcos(a), 0, msin(a)) * (1 + math.random() * 2.5)
		local up = 2.5 + math.random() * 5.5
		if st == "embers" then
			out, up = out * 0.3, 1 + math.random() * 2.2
		end
		sparks[#sparks + 1] = {
			st = st,
			p = pos,
			v = V3(out.X, up, out.Z) * speed,
			t0 = now,
			ground = ground,
			life = (prm.life + math.random() * prm.life * 0.45) * bt.hitLife,
			ci = math.random(1, 5),
			r = 0.07 + math.random() * 0.12,
			bounced = false,
			trail = {},
			lastT = now,
			len = 0.25 + math.random() * 0.35,
			ang = math.random() * 6.28,
			spin = (math.random() - 0.5) * 24,
			ph = math.random() * 6.28,
		}
	end
	hpRing(pos, 0, 1.2)
	while #sparks > 320 do
		table.remove(sparks, 1)
	end
end

local function hpDraw(s, u, a, now)
	local x, y, z = pt3(s.p)
	local st = s.st
	if st == "drops" then
		if not x then
			return
		end
		local size = clamp(s.r * 2 * vis.f / z, 4, 30) * (1 - 0.45 * u)
		pIcon("Drop", 64, x, y, a, size, 6, nil, AS.grad("particles", s.ci * 0.25))
		for j = 1, #s.trail do
			local tx, ty, tz = pt3(s.trail[j])
			if tx then
				pIcon("Drop", 64, tx, ty, a * 0.4 / j, clamp(s.r * 2 * vis.f / tz, 3, 26) * (1 - 0.45 * u) * (1 - j * 0.22), 5, nil, AS.grad("particles", s.ci * 0.25))
			end
		end
	elseif st == "shards" then
		local sp = s.v.Magnitude
		if sp > 0.3 then
			local tail = s.p - s.v / sp * s.len
			seg3(tail, s.p, PAL.ink, 4.6, a * 0.8, 5)
			seg3(tail, s.p, AS.grad("particles", s.t0 * 0.6 + s.ci * 0.2), 2.6, a, 6)
			seg3(tail:Lerp(s.p, 0.4), s.p, PAL.hot, 1, a * 0.85, 7)
		end
	elseif st == "stars" then
		if x then
			pStar(x, y, a, clamp(0.55 * vis.f / z, 7, 24) * (1 - 0.4 * u), 0.5 + 0.5 * msin(now * 10 + s.ci * 1.7), 6, AS.grad("particles", s.ci * 0.25))
		end
	elseif st == "sparks" then
		local sp = s.v.Magnitude
		if sp > 0.3 then
			local tail = s.p - s.v * 0.05
			seg3(tail, s.p, PAL.ink, 4.4, a * 0.8, 5)
			seg3(tail, s.p, AS.grad("particles", s.t0 * 0.9 + s.ci * 0.3), 2.4, a, 6)
			seg3(tail:Lerp(s.p, 0.5), s.p, PAL.hot, 1.2, a, 7)
		end
	elseif st == "confetti" then
		if x then
			-- кувырок: длина пластинки = |cos(ang)| (вид ребром/плашмя), поворот по экрану = ang
			local L = clamp(0.22 * vis.f / z, 4, 14)
			local flip = 0.25 + 0.75 * mabs(mcos(s.ang * 0.7))
			local dx, dy = mcos(s.ang) * L * flip, msin(s.ang) * L * flip
			pLine(x - dx, y - dy, x + dx, y + dy, PAL.ink, 4.6, a * 0.7, 5)
			pLine(x - dx, y - dy, x + dx, y + dy, AS.grad("particles", s.t0 * 0.3 + s.ci * 0.2), 3, a, 6)
		end
	elseif st == "embers" then
		if x then
			local fl = 0.55 + 0.45 * msin(now * 18 + s.ph)
			pIcon("Drop", 64, x, y, a * fl, clamp(s.r * 2.2 * vis.f / z, 3, 12), 6, nil, AS.grad("particles", s.ci * 0.25))
		end
	else -- comets
		local prev = s.p
		local n = #s.trail
		for j = 1, n do
			local f = 1 - j / (n + 1)
			seg3(prev, s.trail[j], AS.grad("particles", s.t0 * 0.5 + s.ci * 0.15 + j * 0.06), 3.2 * f + 0.6, a * f, 6)
			prev = s.trail[j]
		end
		if x then
			pIcon("Drop", 64, x, y, a, clamp(s.r * 2 * vis.f / z, 4, 22), 7, nil, AS.grad("particles", s.ci * 0.25))
		end
	end
end

local function sparksDraw(now, dt)
	local i = 1
	while i <= #sparks do
		local s = sparks[i]
		local u = (now - s.t0) / s.life
		if u >= 1 then
			table.remove(sparks, i)
		else
			i += 1
			local st = s.st
			local g = HP_G
			if st == "stars" then
				g = HP_G * 0.35
			elseif st == "sparks" then
				g = 15
			elseif st == "confetti" then
				g = 9
				local k = 1 - 1.8 * dt
				s.v = V3(s.v.X * k, s.v.Y, s.v.Z * k) -- воздух тормозит: пластинки планируют
				s.ang += s.spin * dt
			elseif st == "embers" then
				g = -2
				s.v += V3(msin(now * 5 + s.ph), msin(now * 3.1 + s.ph * 2), mcos(now * 4 + s.ph)) * 6 * dt -- дрожь
			end
			s.v = s.v - V3(0, g * dt, 0)
			local np = s.p + s.v * dt
			if st == "drops" and np.Y < s.ground + s.r then
				np = V3(np.X, s.ground + s.r, np.Z)
				if not s.bounced and s.v.Y < -2 then
					s.v = V3(s.v.X * 0.5, -s.v.Y * 0.38, s.v.Z * 0.5)
					s.bounced = true
				else
					s.v = V3(s.v.X * 0.2, 0, s.v.Z * 0.2) -- лежит и ползёт, пока не растает
				end
			end
			if now - s.lastT > 0.025 then
				table.insert(s.trail, 1, s.p)
				if #s.trail > (st == "comets" and 9 or 3) then
					table.remove(s.trail)
				end
				s.lastT = now
			end
			s.p = np
			hpDraw(s, u, 1 - u ^ 2.2, now)
		end
	end
	i = 1
	while i <= #hpRings do
		local r = hpRings[i]
		local u = (now - r.t0 - r.delay) / r.life
		if u >= 1 then
			table.remove(hpRings, i)
		else
			i += 1
			if u > 0 then
				scanRing(r.p.X, r.p.Y, r.p.Z, 0.25 + r.R * easeOut(u), (1 - u) * 0.6, now * 0.5, 8)
			end
		end
	end
	i = 1
	while i <= #hpBolts do
		local b = hpBolts[i]
		local u = (now - b.t0) / b.life
		if u >= 1 then
			table.remove(hpBolts, i)
		else
			i += 1
			local a = 1 - u
			local prev = b.pts[1]
			for k = 2, #b.pts do
				local pt = b.pts[k] + V3(msin(now * 90 + k), msin(now * 77 + k * 2), mcos(now * 83 + k)) * 0.04
				seg3(prev, pt, PAL.ink, 5, a * 0.8, 5)
				seg3(prev, pt, AS.grad("particles", b.t0 + b.ci * 0.2), 2.6, a, 6)
				seg3(prev, pt, PAL.hot, 1.1, a, 7)
				prev = pt
			end
		end
	end
end

-- ------------------------------------------------------------ TargetESP: три стиля на выбор (cfg.backtrack.espMode)
-- "stars":  пять 4-лучевых звёзд (язык BRM5 ka) кружат вокруг тела с двумя «эхо» позади по орбите.
-- "circle": Jello — горизонтальное кольцо ползёт вверх-вниз по телу (порт идеи Nursultan target_scan.frag), за ним шлейф.
-- "starorbit": звёзды на наклонной орбите, соединённые тонкой линией.
-- Звёзды и кольцо — картинки (Star/Ring), без сотен Line. Якорь — РЕАЛЬНАЯ модель цели (то, что видит игрок): трек
-- опережает экран на playbackDelay.
local TE = { ent = nil, a = 0, x = 0, y = 0, z = 0, t = 0, lastPick = 0, pick = nil, switchAt = 0 }

local function rootOf(ent)
	local m = meta[ent]
	return m and m.model and m.model:FindFirstChild("HumanoidRootPart")
end

-- TargetESP рисуется выше всего остального (тропа/рамки z 1-2, иконки 3, частицы 5-8, радиус 0-1)
local ESP_Z = 12

-- Motion Blur: путь point(u) за выдержку (u = 0 сейчас, 1 = конец выдержки) полосой, сужающейся и гаснущей к хвосту:
-- широкий слабый ореол + узкая жила. Копии мягкого спрайта тут не годятся: при малой альфе звезда растворяется целиком.
-- Выдержка в секундах TE.t: быстрее маркер (Speed) — длиннее след
local BLUR_N, BLUR_T = 9, 0.6

local function teStreak(point, a, col, width)
	local prev = point(0)
	for j = 1, BLUR_N do
		local cur = point(j / BLUR_N)
		local f = 1 - (j - 0.5) / BLUR_N
		seg3(prev, cur, col, width * 2.8 * f + 1, a * 0.3 * f, ESP_Z - 3)
		seg3(prev, cur, col, width * f + 0.5, a * 0.9 * f, ESP_Z - 2)
		prev = cur
	end
end

-- Edge Outline: волосяной контур по форме звезды. Сам спрайт под ним кладётся вторым слоем, иначе на ярком фоне
-- остаётся пустая рамка
local function pStarEdge(x, y, alpha, size, f2, color)
	local ink = AS.paint.stroke
	pIcon("S0o", 64, x, y, alpha * f2 * 0.7, size, ESP_Z - 1, nil, ink)
	pIcon("S45o", 64, x, y, alpha * (1 - f2) * 0.7, size, ESP_Z - 1, nil, ink)
	pStar(x, y, alpha, size, f2, ESP_Z, color)
end

local function teScan(x, feet, z, hgt, a, flash)
	local ph = TE.t * 3.1415927 -- период 2с, как в оригинале
	local sn, cs = msin(ph), mcos(ph)
	local yb = feet + hgt * 0.5 + sn * (hgt * 0.5 + 0.1)
	local dir, vm = cs > 0 and 1 or -1, mabs(cs)
	local R = (0.95 + 0.05 * msin(TE.t * 3)) * cfg.backtrack.espSize
	local boost = 0.8 + 0.2 * flash
	-- оттенок зависит от высоты полосы: пока она ползёт по телу, цвет перетекает; шлейф чуть позади по цвету
	local hue = TE.t * 0.12 + (yb - feet) / hgt * 0.5
	scanRing(x, yb, z, R, a * boost, hue, ESP_Z, cfg.backtrack.espStroke and AS.paint.stroke)
	if cfg.backtrack.espBlur then
		local exposure = BLUR_T * cfg.backtrack.espBlurLen
		for j = 1, BLUR_N do
			local u = j / (BLUR_N + 1)
			local y = feet + hgt * 0.5 + msin((TE.t - exposure * u) * 3.1415927) * (hgt * 0.5 + 0.1)
			scanRing(x, y, z, R * (1 - 0.06 * u), a * boost * 0.3 * (1 - u), hue, ESP_Z - 2)
		end
		return
	end
	for k = 1, 3 do
		scanRing(x, yb - dir * k * 0.2 * vm, z, R * (1 - 0.03 * k), a * boost * 0.5 * (1 - (k - 1) / 3) * (0.3 + 0.7 * vm), hue - dir * 0.05 * k, ESP_Z)
	end
end

local ECHO = { 1, 0.55, 0.3 } -- размер/яркость головы и двух эхо
local function teStars(x, feet, z, hgt, a, flash)
	local R = (1.15 + 0.06 * msin(TE.t * 2)) * cfg.backtrack.espSize
	for i = 0, 4 do
		local sp = (1.1 + 0.35 * (i % 3)) * (i % 2 == 0 and 1 or -1)
		local sy = feet + hgt * (0.5 + 0.4 * msin(TE.t * 0.9 + i * 1.7))
		local blur, edge = cfg.backtrack.espBlur, cfg.backtrack.espStroke
		if blur then
			local exposure = BLUR_T * cfg.backtrack.espBlurLen
			local _, _, pz = pt3(V3(x, sy, z))
			if pz then
				teStreak(function(u)
					local t = TE.t - exposure * u
					local th = t * sp + i * 1.2566
					return V3(x + mcos(th) * R, feet + hgt * (0.5 + 0.4 * msin(t * 0.9 + i * 1.7)), z + msin(th) * R)
				end, a, AS.grad("esp", TE.t * 0.3 + i * 0.4), clamp(0.8 * vis.f / pz, 9, 40) * cfg.backtrack.espSize * 0.3)
			end
		end
		for e = 1, blur and 1 or 3 do
			local th = TE.t * sp + i * 1.2566 - (e - 1) * 0.28 * (sp > 0 and 1 or -1)
			local px, py, pz = pt3(V3(x + mcos(th) * R, sy, z + msin(th) * R))
			if px then
				local k = ECHO[e]
				local tw = 0.6 + 0.4 * msin(TE.t * 4.5 + i * 1.9)
				local sz = clamp(0.8 * vis.f / pz, 9, 40) * cfg.backtrack.espSize * k * (0.75 + 0.35 * tw) * (1 + 0.25 * flash)
				local f2 = 0.5 + 0.5 * msin(TE.t * 3 + i) -- перелив между лучами 0° и 45° (и между двумя оттенками)
				pStar(px, py, a * k * tw, sz, f2, ESP_Z, AS.grad("esp", TE.t * 0.3 + i * 0.4))
				if edge and e == 1 then
					pStarEdge(px, py, a * tw, sz, f2, AS.grad("esp", TE.t * 0.3 + i * 0.4))
				end
			end
		end
	end
end

-- StarOrbit: шесть звёзд на одной наклонённой прецессирующей орбите вокруг тела; соседние соединены тонкой слабой линией (замкнутое кольцо
-- орбиты). Линия едва заметна рядом со звёздами: alpha 0.3, толщина 1.2; задняя половина орбиты тусклее (глубина относительно центра).
local ORB_N, ORB_SEG = 6, 36
local function teOrbit(x, feet, z, hgt, a, flash)
	local R = (1.3 + 0.05 * msin(TE.t * 2)) * cfg.backtrack.espSize
	local cy = feet + hgt * 0.55 + 0.06 * hgt * msin(TE.t * 1.3)
	local tilt = 0.5 + 0.12 * msin(TE.t * 0.7)
	local st, ct = msin(tilt), mcos(tilt)
	local yaw = TE.t * 0.45
	local cyw, syw = mcos(yaw), msin(yaw)
	local _, _, zc = pt3(V3(x, cy, z))
	local function orbit(th)
		local ox, oy, oz = mcos(th) * R, msin(th) * R * st, msin(th) * R * ct
		return V3(x + ox * cyw - oz * syw, cy + oy, z + ox * syw + oz * cyw)
	end
	local prev
	for i = 0, ORB_SEG do
		local cur = orbit(i / ORB_SEG * 6.2831853)
		if prev then
			local dz = zc and (vis.cf:PointToObjectSpace(cur).Z * -1 - zc) or 0
			local col, back = AS.grad("esp", TE.t * 0.2 + i / ORB_SEG), dz > 0
			if cfg.backtrack.espStroke then
				seg3(prev, cur, AS.paint.stroke, 3, a * (back and 0.2 or 0.45), ESP_Z - 2)
			end
			seg3(prev, cur, col, 1.2, a * (back and 0.15 or 0.32), ESP_Z - 1)
		end
		prev = cur
	end
	local blur, edge = cfg.backtrack.espBlur, cfg.backtrack.espStroke
	local exposure = BLUR_T * cfg.backtrack.espBlurLen
	for i = 0, ORB_N - 1 do
		if blur then
			local th = TE.t * 1.25 + i * (6.2831853 / ORB_N)
			local _, _, pz = pt3(orbit(th))
			if pz then
				teStreak(function(u)
					return orbit(th - exposure * 1.25 * u)
				end, a * (zc and pz > zc and 0.6 or 1), AS.grad("esp", TE.t * 0.3 + i * 0.33), clamp(0.8 * vis.f / pz, 9, 40) * cfg.backtrack.espSize * 0.3)
			end
		end
		for e = 1, blur and 1 or 3 do
			local th = TE.t * 1.25 + i * (6.2831853 / ORB_N) - (e - 1) * 0.22
			local px, py, pz = pt3(orbit(th))
			if px then
				local k = ECHO[e]
				local tw = 0.7 + 0.3 * msin(TE.t * 4.5 + i * 1.9)
				local back = zc and pz > zc and 0.6 or 1
				local sz = clamp(0.8 * vis.f / pz, 9, 40) * cfg.backtrack.espSize * k * (0.8 + 0.3 * tw) * (1 + 0.25 * flash)
				local f2 = 0.5 + 0.5 * msin(TE.t * 3 + i)
				pStar(px, py, a * k * tw * back, sz, f2, ESP_Z, AS.grad("esp", TE.t * 0.3 + i * 0.33))
				if edge and e == 1 then
					pStarEdge(px, py, a * back * tw, sz, f2, AS.grad("esp", TE.t * 0.3 + i * 0.33))
				end
			end
		end
	end
end

local function teDraw(flash)
	local a = TE.a
	if a <= 0.01 or not TE.ent or not cfg.backtrack.esp then
		return
	end
	local feet, hgt = TE.y - cfg.bodyLow, cfg.bodyLow + cfg.bodyHigh + 0.2
	local mode = cfg.backtrack.espMode
	if mode == "circle" then
		teScan(TE.x, feet, TE.z, hgt, a, flash) -- Jello: кольцо бегает от головы до ног и обратно
	elseif mode == "starorbit" then
		teOrbit(TE.x, feet, TE.z, hgt, a, flash)
	else
		teStars(TE.x, feet, TE.z, hgt, a, flash)
	end
end

local function teUpdate(now, dt)
	-- выбор цели: свежий удар (мой/скрипта) важнее, иначе ближайший в конусе; цель держим 250мс после потери (как у Zenith)
	local want
	if AS.target and now - AS.targetAt < 0.9 then
		want = AS.target
	elseif now - TE.lastPick > 0.1 then
		TE.lastPick = now
		TE.pick = AS.pickTarget(now, 18)
	end
	want = want or TE.pick
	if want and rootOf(want) then
		if want ~= TE.ent then
			TE.ent, TE.switchAt = want, now
		end
		TE.lost = nil
	elseif TE.ent then
		TE.lost = TE.lost or now
		if now - TE.lost > 0.25 then
			want = nil
		else
			want = TE.ent
		end
	end
	TE.a = clamp(TE.a + (want ~= nil and want == TE.ent and dt or -dt) / 0.25, 0, 1)
	if TE.a <= 0 then
		TE.ent = nil
	end
	if TE.ent then
		local rp = rootOf(TE.ent)
		if rp then
			local p = rp.Position
			if now - TE.switchAt < 0.3 then
				local k = 1 - math.exp(-dt * 14) -- ~220мс переезд между целями, дальше липнем к модели без лага
				TE.x, TE.y, TE.z = TE.x + (p.X - TE.x) * k, TE.y + (p.Y - TE.y) * k, TE.z + (p.Z - TE.z) * k
			else
				TE.x, TE.y, TE.z = p.X, p.Y, p.Z
			end
		end
	end
	TE.t += dt * cfg.backtrack.espSpeed
	AS.espEnt = TE.ent -- для клавиши whitelist
	if targetHL then
		local m = cfg.backtrack.esp and cfg.backtrack.outline and TE.ent and meta[TE.ent].model or nil
		if targetHL.Adornee ~= m then
			targetHL.Adornee = m
		end
		targetHL.OutlineColor = AS.paint.outline.color
		targetHL.OutlineTransparency = 1 - AS.paint.outline.alpha * easeOut(TE.a)
	end
end

local function reachOk(ox, oy, oz, px, py, pz, headY, maxPitch)
	local dx, dy, dz = px - ox, py + headY - oy, pz - oz
	local hd = msqrt(dx * dx + dz * dz)
	local reach = CC.Reach + (cfg.backtrack.enabled and cfg.backtrack.reachBoost or 0)
	if hd <= 0.05 or dx * dx + dy * dy + dz * dz > reach * reach then
		return false
	end
	return mabs(matan2(dy, hd)) <= maxPitch
end


local function nearestSlot(off)
	local best, bd = nil, 1e9
	local GN = GH.n
	for i = 1, GN do
		local d = mabs((GH.times[i] or 0) - off)
		if d < bd then
			bd, best = d, i
		end
	end
	return best
end

-- ------------------------------------------------------------ стиль бэктрэка "box": 3D-рамка на каждый момент истории
-- Рамка = объём попадания цели в тот момент (повёрнута по её взгляду тогда). Стальные — не достать, мятные — достать,
-- горячая и толстая — туда бить. Рёбра: нижнее кольцо с градиентом, верхняя "крышка" ярче, стойки тоньше; у лучшей ещё
-- диагональ-крест на верхней грани и яркие узлы в углах.
local BOX_HW, BOX_HD = 1.0, 0.8

local BOX_SIGNS = { { -1, -1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } }
local function boxCorners(px, py, pz, lx, lz, out)
	local y0, y1 = py - cfg.bodyLow, py + cfg.bodyHigh + 0.2
	local rx, rz = -lz, lx
	for i, sg in BOX_SIGNS do
		local x = px + lx * sg[1] * BOX_HD + rx * sg[2] * BOX_HW
		local z = pz + lz * sg[1] * BOX_HD + rz * sg[2] * BOX_HW
		out[i], out[i + 4] = V3(x, y0, z), V3(x, y1, z)
	end
end

local boxC = table.create(8)
-- state: 0 = не достать (сталь), 1 = достать (перелив по рёбрам), 2 = туда бить (горячая, с лёгким переливом)
local function drawBox(px, py, pz, lx, lz, state, alpha, t, slot)
	boxCorners(px, py, pz, lx, lz, boxC)
	local best = state == 2
	local th = best and 2.4 or 1.5
	for i = 1, 4 do
		local j = i % 4 + 1
		-- цвет бежит по рёбрам: каждое ребро со сдвигом по фазе, у каждой рамки свой стартовый сдвиг (slot)
		local c = state == 0 and AS.paint.miss or AS.grad("ghost", t * 0.25 + slot * 0.2 + i * 0.12)
		if best then
			c = PAL.hot:Lerp(c, 0.3)
			seg3(boxC[i], boxC[j], PAL.ink, th + 2.4, alpha * 0.8, 1)
			seg3(boxC[i + 4], boxC[j + 4], PAL.ink, th + 2.4, alpha * 0.8, 1)
		end
		seg3(boxC[i], boxC[j], c, th, alpha * 0.7, 2)
		seg3(boxC[i + 4], boxC[j + 4], c:Lerp(PAL.hot, 0.35), th, alpha, 2)
		seg3(boxC[i], boxC[i + 4], c, th * 0.7, alpha * 0.55, 2)
	end
	if best then
		seg3(boxC[5], boxC[7], PAL.hot, 1.2, alpha * 0.6, 2)
		seg3(boxC[6], boxC[8], PAL.hot, 1.2, alpha * 0.6, 2)
		for i = 5, 8 do
			local hx, hy, z = pt3(boxC[i])
			if hx then
				pStar(hx, hy, alpha, clamp(0.5 * vis.f / z, 8, 22), 0.5 + 0.5 * msin(t * 4 + i), nil, AS.grad("ghost", t * 0.25 + i * 0.2))
			end
		end
	end
end

-- ------------------------------------------------------------ тропа движения (breadcrumbs): лента голов от живой позиции в прошлое
-- Catmull-Rom по головам на возрастах 0..maxAge, толщина и яркость тают к старому; мятный/горячий там, куда достанем,
-- сталь — нет; на возрастах призраков — бусины-звёзды.
local TRAIL_PTS, TRAIL_SUB = 7, 3
local trailP, trailOk = table.create(TRAIL_PTS + 2), table.create(TRAIL_PTS + 2)

-- состояние двух следов: у каждого свои частицы, последняя точка выпуска и плавное появление (ramp)
AS.crumbs = {
	target = { list = {}, last = nil, ent = nil, ramp = 0 },
	self = { list = {}, last = nil, ent = nil, ramp = 0 },
}

-- смещение якоря от корня: голова (верх) или ноги
local function trailOff(tc)
	return tc.at == "feet" and -cfg.bodyLow + 0.1 or cfg.bodyHigh + 0.2
end

-- лента: Catmull-Rom по истории субъекта. ox == nil — свой след (без деления на «достанем / не достанем»).
-- k (0..1) — как много ленты уже показано: при смене цели она вырастает от живой точки, а не появляется целиком
local function drawTrail(ent, now, tc, grad, lx, ly, lz, ox, oy, oz, headY, maxPitch, a, k)
	local topY = trailOff(tc)
	local span = AS.histSpan() * tc.life * k
	local n = 0
	for j = 0, TRAIL_PTS - 1 do
		local qx, qy, qz
		if j == 0 then
			qx, qy, qz = lx, ly, lz
		else
			qx, qy, qz = sampleAt(ent, now - span * j / (TRAIL_PTS - 1))
		end
		if not qx then
			return
		end
		n += 1
		trailP[n] = V3(qx, qy + topY, qz)
		trailOk[n] = ox == nil or reachOk(ox, oy, oz, qx, qy, qz, headY, maxPitch)
	end
	if (trailP[1] - trailP[n]).Magnitude < 0.3 then
		return -- стоит: следа нет
	end
	local prev = trailP[1]
	local total = (n - 1) * TRAIL_SUB
	for i = 1, n - 1 do
		local p0, p1, p2, p3 = trailP[mmax(i - 1, 1)], trailP[i], trailP[i + 1], trailP[mmin(i + 2, n)]
		for s = 1, TRAIL_SUB do
			local t = s / TRAIL_SUB
			local t2, t3 = t * t, t * t * t
			local cur = 0.5 * ((2 * p1) + (p2 - p0) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2 + (3 * p1 - 3 * p2 + p3 - p0) * t3)
			local u = ((i - 1) * TRAIL_SUB + s) / total -- 0 = живая позиция, 1 = самое старое
			local ok = trailOk[i] or trailOk[i + 1]
			local fade = 1 - 0.85 * u
			local w = tc.size * 1.5
			if ok then
				-- волна цвета бежит вдоль ленты (голова ярче и белее)
				seg3(prev, cur, PAL.ink, (4.2 * fade + 1) * w, a * 0.7 * fade, 1)
				seg3(prev, cur, AS.grad(grad, TE.t * 0.4 - u * 1.3):Lerp(PAL.hot, (1 - u) ^ 3 * 0.5), (2.6 * fade + 0.4) * w, a * fade, 2)
			else
				seg3(prev, cur, AS.paint.miss, (1.2 * fade + 0.3) * w, a * 0.45 * fade, 2)
			end
			prev = cur
		end
	end
	for i = 2, n do
		local hx, hy, z = pt3(trailP[i])
		if hx then
			pStar(hx, hy, a * (trailOk[i] and 0.9 or 0.35) * (1 - 0.6 * (i - 1) / n), clamp(0.28 * vis.f / z * tc.size, 5, 40), 0.5 + 0.5 * msin(TE.t * 3 + i * 1.3), nil, AS.grad(grad, TE.t * 0.3 + i * 0.3))
		end
	end
end

local CRUMB_LIFE = 0.9

local function crumbEmit(st, tc, x, y, z, ok, floorY, now)
	local mode, sp = tc.motion, tc.speed
	local th = math.random() * 6.2831853
	local dx, dz = mcos(th), msin(th)
	local vx, vy, vz
	if mode == "rise" then
		local h = 0.3 + math.random() * 1.0
		vx, vy, vz = dx * h, 1.2 + math.random() * 2, dz * h
	elseif mode == "scatter" then
		local ph = math.acos(2 * math.random() - 1)
		local v = 2 + math.random() * 4
		vx, vy, vz = msin(ph) * dx * v, mabs(mcos(ph)) * v * 0.8 + 0.4, msin(ph) * dz * v
	else -- fall: разлетаются в стороны и падают
		local h = 0.8 + math.random() * 1.8
		vx, vy, vz = dx * h, 0.8 + math.random() * 2.2, dz * h
	end
	local list = st.list
	list[#list + 1] = {
		px = x,
		py = y,
		pz = z,
		vx = vx * sp,
		vy = vy * sp,
		vz = vz * sp,
		t0 = now,
		life = CRUMB_LIFE * tc.life * (0.75 + math.random() * 0.5),
		ok = ok,
		floor = floorY,
		ci = math.random(),
		r = (0.08 + math.random() * 0.12),
		ph = math.random() * 6.28,
	}
	while #list > tc.count do
		table.remove(list, 1)
	end
end

-- движение и отрисовка уже существующих частиц: без субъекта они просто догорают, а не пропадают
local function crumbsDraw(st, tc, grad, now, dt)
	local list = st.list
	local shape, mode = tc.shape, tc.motion
	local i = 1
	while i <= #list do
		local c = list[i]
		local u = (now - c.t0) / c.life
		if u >= 1 then
			table.remove(list, i)
		else
			i += 1
			u = mmax(u, 0)
			local vx, vy, vz = c.vx, c.vy, c.vz
			if mode == "fall" then
				local d = math.exp(-1.2 * dt)
				vx, vy, vz = vx * d, vy - 16 * dt, vz * d
			elseif mode == "rise" then
				vx, vz = vx + msin(now * 3 + c.ph) * 1.5 * dt, vz + mcos(now * 2.4 + c.ph) * 1.5 * dt
			else
				local d = math.exp(-1.8 * dt)
				vx, vy, vz = vx * d, vy * d, vz * d
			end
			local nx, ny, nz = c.px + vx * dt, c.py + vy * dt, c.pz + vz * dt
			if mode == "fall" and ny < c.floor then
				ny, vx, vy, vz = c.floor, vx * 0.3, 0, vz * 0.3 -- лежит и тает
			end
			c.px, c.py, c.pz, c.vx, c.vy, c.vz = nx, ny, nz, vx, vy, vz
			-- появление за первые 12% жизни и затухание к концу: частица не вспыхивает из ниоткуда
			local al = (1 - u ^ 1.6) * mmin(1, u / 0.12 + 0.15) * (c.ok and 1 or 0.45)
			local col = c.ok and AS.grad(grad, c.ci + now * 0.25) or AS.paint.miss
			if shape == "sparks" then
				local sp = msqrt(vx * vx + vy * vy + vz * vz)
				if sp > 0.2 then
					local k = mmin(sp * 0.07, 0.5) / sp
					local np, tail = V3(nx, ny, nz), V3(nx - vx * k, ny - vy * k, nz - vz * k)
					seg3(tail, np, PAL.ink, 4.6 * tc.size, al * 0.7, 3)
					seg3(tail, np, col, 2.8 * tc.size, al, 4)
				end
			else
				local x, y, z = pt3n(nx, ny, nz)
				if x then
					local size = clamp(c.r * 3.6 * tc.size * vis.f / z, 4, 90) * (1 - 0.35 * u)
					if shape == "drops" then
						pIcon("Drop", 64, x, y, al, size, 4, nil, col)
					else
						pStar(x, y, al, size * 1.4, 0.5 + 0.5 * msin(now * 8 + c.ph), 4, col)
					end
				end
			end
		end
	end
end

-- один кадр следа. valid — есть за кем рисовать (lx/ly/lz — его корень); ox == nil — свой след
local function runCrumbs(st, tc, grad, now, dt, valid, ent, lx, ly, lz, ox, oy, oz, headY, maxPitch)
	if not tc.enabled then
		if #st.list > 0 then
			table.clear(st.list)
		end
		st.last, st.ramp = nil, 0
		return
	end
	st.ramp = clamp(st.ramp + (valid and dt / 0.6 or -dt / 0.3), 0, 1)
	if tc.style ~= "particles" then
		if #st.list > 0 then
			table.clear(st.list)
		end
		st.last = nil
		if valid and st.ramp > 0.01 then
			local k = easeOut(st.ramp)
			drawTrail(ent, now, tc, grad, lx, ly + 0, lz, ox, oy, oz, headY, maxPitch, k, k)
		end
		return
	end
	if valid then
		-- частицы рождаются только за ходом субъекта; при смене цели старые не стираем, они догорают, а новые пойдут с места, где она стоит
		if st.ent ~= ent then
			st.ent, st.last = ent, nil
		end
		local live = V3(lx, ly + trailOff(tc), lz)
		if not st.last or (live - st.last).Magnitude > 6 then
			st.last = live
		end
		local spacing = 0.32 / mmax(tc.density, 0.1)
		local gap = live - st.last
		local dist = gap.Magnitude
		if dist >= spacing then
			local steps = mmin(mfloor(dist / spacing), 6)
			local ok = ox == nil or reachOk(ox, oy, oz, lx, ly, lz, headY, maxPitch)
			for q = 1, steps do
				local p = st.last + gap * (q * spacing / dist)
				crumbEmit(st, tc, p.X, p.Y, p.Z, ok, ly - cfg.bodyLow + 0.15, now)
			end
			st.last += gap * (steps * spacing / dist)
		end
	end
	crumbsDraw(st, tc, grad, now, dt)
end

local function targetCrumbs(now, dt)
	local tc, st = cfg.crumbs.target, AS.crumbs.target
	local l = Repl.getLocal()
	local ent = TE.ent
	local valid = false
	local ox, oy, oz
	if tc.enabled and l and ent and TE.a > 0.01 and l.root.Parent then
		local x, _, z = sampleAt(ent, now)
		local mp = l.root.Position
		if x and (x - mp.X) ^ 2 + (z - mp.Z) ^ 2 <= tc.range ^ 2 then
			valid = true
			ox, oy, oz = mp.X, mp.Y + SHOULDER, mp.Z
		end
	end
	runCrumbs(st, tc, "trail", now, dt, valid, ent, TE.x, TE.y, TE.z, ox, oy, oz, cfg.bodyHigh - 0.15, mrad(CC.Pitch))
end

local function selfCrumbs(now, dt)
	local tc, st = cfg.crumbs.self, AS.crumbs.self
	local l = Repl.getLocal()
	local valid = tc.enabled and l ~= nil and l.root.Parent ~= nil
	local p = valid and l.root.Position or V3()
	runCrumbs(st, tc, "selfTrail", now, dt, valid, myId, p.X, p.Y, p.Z, nil, nil, nil, 0, 0)
end

-- Preview: частицы по короткой дорожке перед персонажем. Без Repl.getLocal: вызов игровой функции из потока UI урезает его права
AS.trailPreview = function(who)
	local char = game:GetService("Players").LocalPlayer.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if not root then
		return
	end
	local tc, st = cfg.crumbs[who], AS.crumbs[who]
	local now = clock()
	local look, right = root.CFrame.LookVector, root.CFrame.RightVector
	local base = root.Position + look * 5
	local n = mmin(tc.count, 60)
	for k = 1, n do
		local p = base + right * ((k / n - 0.5) * 6) + V3(0, trailOff(tc), 0)
		crumbEmit(st, tc, p.X, p.Y, p.Z, true, root.Position.Y - cfg.bodyLow + 0.15, now)
	end
end

local function ghostsFrame(now, dt)
	local ent = TE.ent
	local style = cfg.backtrack.style -- "ghost" | "box" | "both"
	local useGhost, useBox = style ~= "box", style ~= "ghost"
	GH.shown = false
	local m = ent and TE.a > 0.4 and cfg.backtrack.ghosts and cfg.backtrack.enabled and meta[ent].model
	if not (m and m.Parent) or not useGhost then
		-- нет цели / стиль без чамсов: призраки таят и через 1.5с снимаются (повторный выбор той же цели не клонирует заново)
		if #GH.slots > 0 then
			GH.idle = GH.idle or now
			if not useGhost then
				ghostsDrop()
				GH.idle = nil
			elseif now - GH.idle > 1.5 then
				ghostsPark()
				GH.idle = nil
			else
				for _, s in GH.slots do
					if s.last < 1 then
						s.last, s.tr = 1, 1
						for _, e in s.list do
							e[1].Transparency = 1
						end
					end
				end
			end
		end
		if not (ent and TE.a > 0.4 and cfg.backtrack.ghosts and cfg.backtrack.enabled) then
			return
		end
	end
	if useGhost and not (m and m.Parent) then
		return
	end
	GH.idle = nil
	local GN = mmax(1, mmin(10, cfg.backtrack.ghostCount))
	if useGhost and GH.n ~= GN then
		ghostsDrop() -- число призраков сменилось: кэшированные наборы не того размера
	end
	if useGhost and GH.model ~= m then
		ghostsPark()
		for _, pos in GH.pos do
			pos.a, pos.x, pos.show = 0, nil, false -- позиции прошлой цели не должны тянуться на новую (призраки "где попало")
		end
		local c = GH.cache[ent]
		if c then
			GH.cache[ent] = nil
			if c.model == m and m.Parent then
				GH.slots = c.slots
				for _, s in GH.slots do
					s.model.Parent = ghostVF
				end
			else
				for _, s in c.slots do
					s.model:Destroy() -- модель за это время пересоздана (респавн): клоны от старой
				end
			end
		end
		GH.model, GH.n, GH.ent, GH.step = m, GN, ent, 1 / mmax(5, cfg.backtrack.ghostHz)
	end
	GH.n = GN
	-- клоны строим по одному за кадр: клон персонажа ~3мс, четыре сразу = заметный хитч при каждой смене цели
	if useGhost and #GH.slots < GN and now >= GH.lastTry and now - TE.switchAt >= cfg.backtrack.ghostDelay then
		GH.lastTry = now + 0.02
		if ensureGui() then
			local g = cloneGhost(m)
			if g then
				g.nextAt = now
				AS.cloneCount += 1
				GH.slots[#GH.slots + 1] = g
				GH.ent = ent
			else
				GH.lastTry = now + 0.5
			end
		end
	end
	local l = Repl.getLocal()
	local myRoot = l.root
	local lx, ly, lz = sampleAt(ent, now)
	if not (myRoot.Parent and lx) then
		return
	end
	local mp = myRoot.Position
	local ox, oy, oz = mp.X, mp.Y + SHOULDER, mp.Z
	local maxAge = AS.histSpan()
	local maxPitch, headY = mrad(CC.Pitch), cfg.bodyHigh - 0.15
	local a = TE.a
	-- призраки нужны в бою: дальше ghostRange они скрыты и ничего не стоят (ViewportFrame рисует только видимое)
	local active = (lx - mp.X) ^ 2 + (lz - mp.Z) ^ 2 <= cfg.backtrack.ghostRange ^ 2
	if not active then
		-- скрытые призраки и рамки гасим, тропу не рисуем
		for _, s in GH.slots do
			if s.last < 1 then
				s.last, s.tr = 1, 1
				for _, e in s.list do
					e[1].Transparency = 1
				end
			end
		end
		return
	end
	-- куда бить: тот самый возраст, который выберет бэктрэк (AS.findBT)
	-- призраки по времени: прошлое (maxAge назад) и серверное будущее (до прихода нашего claim'а, now + rtt) — число делится
	-- пропорционально длине окон; последний всегда стоит там, где цель будет на сервере, когда удар дойдёт
	local nFut = GN == 1 and 1 or clamp(mfloor(GN * rtt / (rtt + maxAge) + 0.5), 1, GN - 1)
	local nPast = GN - nFut
	for i = 1, GN do
		GH.times[i] = i <= nPast and -maxAge * i / nPast or rtt * (i - nPast) / nFut
	end
	local bestT = AS.findBT(ent, now, ox, oy, oz)
	local bestSlot = bestT and mabs(now - bestT) > 0.02 and nearestSlot(bestT - now) or nil
	-- вспышка отправленного claim'а: ближайший по возрасту
	local flash, flashSlot = 0, nil
	for _, fx in vis.fx do
		local f = 1 - (now - fx.t0) / 0.45
		if f > flash then
			flash, flashSlot = f, nearestSlot(-fx.age)
		end
	end
	local k = 1 - math.exp(-dt * 12)
	local minMove2 = cfg.backtrack.ghostMinMove ^ 2
	-- уже показанные позиции (живая модель + принятые призраки): новый призрак ближе minMove к любому из них перекрывал бы его
	-- почти целиком (тело ~2 стада) — это чистый overdraw в ViewportFrame, замер: ~0.5 мс на призрака и худший провал FPS
	-- именно когда цель чуть сдвинулась, а все 4 призрака стоят рядом
	local kept = GH.kept
	kept[1], kept[2], kept[3] = lx, ly, lz
	local nKept = 1
	for i = 1, GN do
		local px, py, pz, plx, plz = sampleAt(ent, now + GH.times[i])
		local pos = GH.pos[i]
		if not pos then
			pos = { a = 0 }
			GH.pos[i] = pos
		end
		local free = px ~= nil
		pos.future, pos.server = i > nPast, i == GN
		if free and not pos.server then -- серверный призрак показываем всегда, даже вплотную к модели
			for j = 0, nKept - 1 do
				local dx, dy, dz = px - kept[j * 3 + 1], py - kept[j * 3 + 2], pz - kept[j * 3 + 3]
				if dx * dx + dy * dy + dz * dz < minMove2 then
					free = false
					break
				end
			end
		end
		pos.show = free
		if pos.show then
			kept[nKept * 3 + 1], kept[nKept * 3 + 2], kept[nKept * 3 + 3] = px, py, pz
			nKept += 1
			pos.x, pos.y, pos.z, pos.lx, pos.lz = px, py, pz, plx, plz
			pos.ok = reachOk(ox, oy, oz, px, py, pz, headY, maxPitch)
			pos.best = i == bestSlot
		end
		local want = pos.show and ((pos.best or pos.server) and 1 or ((pos.ok or pos.future) and 0.6 or 0.3)) or 0
		if i == flashSlot then
			want = mmin(1, want + 0.3 * flash)
		end
		pos.a += (want - pos.a) * k
		if pos.a < 0.02 and want == 0 then
			pos.a = 0
		end
	end

	-- чамсы-призраки
	if useGhost then
		for i = 1, #GH.slots do
			local s, pos = GH.slots[i], GH.pos[i]
			if s.root.Parent and pos.x then
				-- запись CFrame частей — дорогая часть (движок пересобирает сцену ViewportFrame): только у видимых,
				-- с частотой ghostHz и только изменившиеся части (цель стоит, поза та же — ноль записей)
				if pos.a > 0.02 and now >= s.nextAt then
					s.nextAt = now + GH.step
					-- парные части ушли из модели цели (тул убрали в Backpack, аксессуар снят): клон-часть повисла бы в воздухе — удаляем
					local liveModel = GH.model
					for q = #s.list, 1, -1 do
						if not s.list[q][2]:IsDescendantOf(liveModel) then
							s.list[q][1]:Destroy()
							table.remove(s.list, q)
						end
					end
					local lp = s.root.Position
					local delta = V3(pos.x - lp.X, pos.y - lp.Y, pos.z - lp.Z)
					local dch = delta ~= s.delta
					s.delta = delta
					for _, e in s.list do
						local cf = e[2].CFrame
						if dch or cf ~= e[3] then
							e[3] = cf
							e[1].CFrame = cf + delta
						end
					end
					s.placed = true -- показывать можно только после первой записи позы на актуальное место
				end
				-- прозрачность: лучший .64, достижимый .82, остальные .93 (плавно, без мигания)
				local want = 1 - ((pos.a > 0.02 and s.placed) and (pos.server and 0.34 or (pos.best and 0.27 or (pos.future and 0.18 or (pos.ok and 0.13 or 0.05)))) or 0) * a
				if i == flashSlot then
					want -= 0.2 * flash
				end
				s.tr += (want - s.tr) * k
				local fin = s.tr
				if pos.a <= 0.02 and fin > 0.99 then
					fin = 1
				end
				GH.shown = GH.shown or fin < 0.999
				if mabs(fin - s.last) > 0.004 or (fin >= 1 and s.last < 1) then
					s.last = fin
					for _, e in s.list do
						e[1].Transparency = clamp(1 - (1 - fin) * AS.paint.ghost.alpha, 0, 1)
					end
				end
				if pos.show then
					-- каждый призрак со своим сдвигом перелива; лучший — горячий с намёком на оттенок
					local col
					if pos.future then
						col = AS.paint.future -- серверное будущее одним цветом: не путать с историей
					else
						col = pos.best and PAL.hot:Lerp(AS.grad("ghost", now * 0.12 + i * 0.22), 0.25) or (pos.ok and AS.grad("ghost", now * 0.12 + i * 0.22) or AS.paint.miss)
					end
					if s.col ~= col then
						s.col = col
						for _, e in s.list do
							e[1].Color = col
						end
					end
				end
			elseif s.last < 1 then
				-- позиции нет (смена цели/нет истории): слот спрятан, а не торчит там, где клонировали
				s.last, s.tr, s.placed = 1, 1, false
				for _, e in s.list do
					e[1].Transparency = 1
				end
			end
		end
	end

	-- рамки
	if useBox then
		for i = 1, GN do
			local pos = GH.pos[i]
			if pos.a > 0.02 and pos.x then
				drawBox(pos.x, pos.y, pos.z, pos.lx, pos.lz, pos.best and 2 or (pos.ok and 1 or 0), mmin(1, pos.a * a * 1.4), now, i)
			end
		end
	end

end

-- ------------------------------------------------------------ 3D-иконки состояний врага (того, на кого ты смотришь)
-- Плитка 1.1x1.1x0.12 в ViewportFrame (текстура = Decal из PNG, getcustomasset), реальная физика в мире:
--   висит справа от цели лицом к камере (стопка вниз), пока условие истинно, потом ПАДАЕТ на землю с кувырком,
--   подпрыгивает 1-2 раза, ложится плашмя, полежит и тонет под землю с прозрачностью.
-- NoDodge — у врага додж в кулдауне (дуга-запал вокруг = остаток Weave.Every). Rewind — наш удар ушёл по его прошлой позиции.
local ICN, ICN_DEAD = {}, {} -- висящие по ключу "ent..kind"; падающие/лежащие/тонущие списком
local ICN_KINDS = { "NoDodge", "Rewind", "Reflex", "Feint", "Danger" }
local TILE = V3(1.1, 1.1, 0.12)
local iconUrl = {}

local function easeOutBack(x)
	x = clamp(x, 0, 1)
	return 1 + 2.70158 * (x - 1) ^ 3 + 1.70158 * (x - 1) ^ 2
end

local function icnActive(kind, ent, now)
	if not cfg.backtrack.icons[kind] then
		return false
	end
	if kind == "NoDodge" then
		local w = weaveLock[ent]
		return w ~= nil and w > now
	end
	-- профиль врага (набирается по ходу боя): Reflex — реагирует на наши замахи быстро (AS.react), Feint — часто отменяет замахи (fakeRate),
	-- Danger — попадает чаще, чем думает модель (atkBias.b)
	local pf = cfg.profile
	if kind == "Reflex" then
		local m = AS.reactMin(ent)
		return m ~= nil and m < pf.reflex
	elseif kind == "Feint" then
		local f = fake[ent]
		return f ~= nil and f.n >= pf.minN and fakeRate(ent) >= pf.feint
	elseif kind == "Danger" then
		local a = atkBias[ent]
		return a ~= nil and a.n >= pf.minN and a.b >= pf.danger
	end
	for _, fx in vis.fx do
		if fx.ent == ent and now - fx.t0 < cfg.backtrack.visTime then
			return true
		end
	end
	return false
end

local tilePool = { NoDodge = {}, Rewind = {}, Reflex = {}, Feint = {}, Danger = {} } -- парковка плиток: Instance.new + Decal на каждое падение дороже, чем переиспользование

local function makeTile(kind)
	if cfg.backtrack.iconStyle == "glass" then
		return nil, nil -- плоский режим: Instance не нужен, рисуем Drawing Image по проекции (tileShow)
	end
	local pooled = table.remove(tilePool[kind])
	if pooled then
		pooled[1].Parent = ghostVF
		return pooled[1], pooled[2]
	end
	local url = iconUrl[kind]
	if not url then
		local file = "autododge_icon_" .. kind .. ".png"
		writefile(file, crypt.base64decode(ICON3D[kind]))
		url = getcustomasset(file)
		iconUrl[kind] = url
	end
	local p = Instance.new("Part")
	p.Anchored, p.CanCollide, p.CanQuery, p.CanTouch, p.CastShadow = true, false, false, false, false
	p.Material = Enum.Material.SmoothPlastic
	p.Color = PAL.ink
	local decals = {}
	for i, face in { Enum.NormalId.Front, Enum.NormalId.Back } do
		local d = Instance.new("Decal")
		d.Face, d.Texture = face, url
		d.Parent = p
		decals[i] = d
	end
	p.Parent = ghostVF
	return p, decals
end

local function setTileAlpha(e, tr)
	tr = clamp(1 - (1 - tr) * AS.paint.icons.alpha, 0, 1)
	if e.tr ~= tr then
		e.tr = tr
		if e.part then
			e.part.Transparency = tr
			for _, d in e.decals do
				d.Transparency = tr
			end
		end
	end
end

-- Стеклянная капля: Drawing Image по проекции; sx/sy — вытягивание/сплющивание, низ капли остаётся на месте (центр сдвигается вниз)
local GLASS = 0.62 -- размер капли в стадах
local function glassShow(e, pos, sx, sy, a)
	local hx, hy, z = pt3(pos)
	if not hx or a <= 0.01 then
		return
	end
	local name = "G_" .. e.kind
	if not ICONS[name] then
		ICONS[name] = { [128] = ICON_GLASS[e.kind] }
	end
	local base = clamp(GLASS * vis.f / z, 12, 58)
	pIcon(name, 128, hx, hy + base * (1 - sy) * 0.5, a, base * sx, 3, base * sy)
end

local function tileShow(e, cf, sc)
	if e.part then
		e.part.Size = TILE * mmax(sc, 0.01)
		e.part.CFrame = cf
	else
		glassShow(e, cf.Position, sc, sc, 1 - e.tr)
	end
end

-- Падение капли без деформаций: гравитация, два затухающих отскока, лежит и тает; от места удара расходится кольцо-рябь. Вместо кувырка
-- плитки (3D-режим tile остаётся прежним)
local function dropletStep(e, now, dt)
	local a, done = 1, false
	if e.st == "fall" then
		e.vel += V3(0, -48 * dt, 0)
		e.pos += e.vel * dt
		if e.pos.Y - e.ground <= 0 then
			e.pos = V3(e.pos.X, e.ground, e.pos.Z)
			local vy = -e.vel.Y
			e.ripple = now
			if vy > 3 and e.bounces < 2 then
				e.vel = V3(e.vel.X * 0.4, vy * 0.42, e.vel.Z * 0.4)
				e.bounces += 1
			else
				e.st, e.at = "rest", now
			end
		end
	else
		local u = (now - e.at) / 0.5
		a = 1 - clamp(u, 0, 1) ^ 1.2
		done = u >= 1
	end
	if e.ripple and now - e.ripple < 0.75 then
		local u = (now - e.ripple) / 0.75
		scanRing(e.pos.X, e.ground, e.pos.Z, 0.2 + 0.9 * easeOut(u), (1 - u) * 0.55, now * 0.3)
	end
	if not done then
		glassShow(e, e.pos + V3(0, GLASS * 0.5, 0), 1, 1, a)
	end
	return done
end

local function icnDrop(e, now)
	local rp = rootOf(e.ent)
	local feet = e.pos.Y - 1
	if rp then
		losParams.FilterDescendantsInstances = { meta[e.ent].model, Repl.getLocal().model }
		local hit = Workspace:Raycast(rp.Position, V3(0, -60, 0), losParams)
		feet = hit and hit.Position.Y or rp.Position.Y - cfg.bodyLow
	end
	e.ground = feet + TILE.Z * 0.5
	e.st, e.at, e.bounces = "fall", now, 0
	e.vel = V3((math.random() - 0.5) * 2, 4, (math.random() - 0.5) * 2)
	e.spin = V3((math.random() - 0.5) * 12, (math.random() - 0.5) * 8, (math.random() - 0.5) * 12)
	e.yaw = math.random() * 6.2831853
	e.rot = CFrame.new(-e.pos) * e.cf -- чистая ориентация
	ICN[e.ent .. e.kind] = nil
	ICN_DEAD[#ICN_DEAD + 1] = e
end

local function icnDestroy(e)
	if not e.part then
		return
	end
	local pool = tilePool[e.kind]
	if #pool < 4 then
		e.part.Parent = nil
		pool[#pool + 1] = { e.part, e.decals }
	else
		e.part:Destroy()
	end
end

local function icnFrame(now, dt)
	local focus = TE.a > 0.4 and TE.ent or nil
	for _, e in ICN do
		if not (e.ent == focus and icnActive(e.kind, e.ent, now)) then
			icnDrop(e, now)
		end
	end
	if focus and ensureGui() then
		for _, kind in ICN_KINDS do
			local key = focus .. kind
			if not ICN[key] and icnActive(kind, focus, now) then
				local part, decals = makeTile(kind)
				ICN[key] = { ent = focus, kind = kind, part = part, decals = decals, st = "in", born = now, slot = 0, tr = 1, pos = nil, cf = CFrame.new() }
			end
		end
	end
	local cam = vis.cf
	local rv = cam.RightVector * 1.45
	local slots = {}
	for key, e in ICN do
		local rp = rootOf(e.ent)
		if not rp then
			e.pos = e.pos or cam.Position
			icnDrop(e, now)
			continue
		end
		local idx = slots[e.ent] or 0
		slots[e.ent] = idx + 1
		e.slot += (idx - e.slot) * (1 - math.exp(-dt * 12))
		local anchor = rp.Position + rv + V3(0, 1.0 - e.slot * 1.2 + 0.05 * msin(now * 2.4 + e.born), 0)
		e.pos = e.pos and e.pos:Lerp(anchor, 1 - math.exp(-dt * 16)) or anchor
		local age = now - e.born
		local sc = easeOutBack(age / 0.25)
		e.cf = CFrame.lookAt(e.pos, cam.Position) * CFrame.Angles(0, 0, 0.07 * msin(now * 1.7 + e.born))
		setTileAlpha(e, 1 - clamp(age / 0.12, 0, 1))
		tileShow(e, e.cf, sc)
		if e.kind == "NoDodge" then
			-- дуга-запал вокруг иконки: доля = остаток кулдауна его weave
			local hx, hy, z = pt3(e.pos)
			if hx then
				local frac = clamp((weaveLock[e.ent] - now) / mmax(AS.wObs[e.ent] and weaveLock[e.ent] - AS.wObs[e.ent] or WEAVE.Every, 0.2), 0, 1)
				local segs = mmax(2, mceil(12 * frac))
				local R = clamp((e.part and 0.95 or 0.46) * vis.f / z, 12, 40)
				local px, py
				for i = 0, segs do
					local a = -1.5707963 + frac * 6.2831853 * (i / segs)
					local x, y = hx + R * mcos(a), hy + R * msin(a)
					if px then
						pLine(px, py, x, y, AS.grad("icons", now * 0.4 + i / segs * 0.6), 2.2, 1, 2)
					end
					px, py = x, y
				end
			end
		end
	end
	-- упавшие: падение с кувырком -> отскоки -> плашмя -> тонет
	local i = 1
	while i <= #ICN_DEAD do
		local e = ICN_DEAD[i]
		local done = false
		if not e.part then
			done = dropletStep(e, now, dt)
		elseif e.st == "fall" then
			e.vel += V3(0, -55 * dt, 0)
			e.pos += e.vel * dt
			e.rot = CFrame.fromEulerAnglesXYZ(e.spin.X * dt, e.spin.Y * dt, e.spin.Z * dt) * e.rot
			local flat = CFrame.Angles(0, e.yaw, 0) * CFrame.Angles(1.5707963, 0, 0)
			local h = e.pos.Y - e.ground
			e.rot = e.rot:Lerp(flat, clamp(dt * 14 * clamp(1 - h / 1.6, 0, 1) ^ 2, 0, 1))
			if h <= 0 then
				e.pos = V3(e.pos.X, e.ground, e.pos.Z)
				if e.vel.Y < -2.5 then
					e.vel = V3(e.vel.X * 0.5, -e.vel.Y * 0.38, e.vel.Z * 0.5)
					e.spin *= 0.5
					e.bounces += 1
				else
					e.st, e.at, e.rot = "rest", now, flat
				end
			end
		elseif e.st == "rest" then
			if now - e.at > 2.5 then
				e.st, e.at = "sink", now
			end
		else
			local u = (now - e.at) / 1.3
			if u >= 1 then
				done = true
			else
				setTileAlpha(e, u * u)
				e.pos = V3(e.pos.X, e.ground - 0.9 * u * u, e.pos.Z)
			end
		end
		if done then
			icnDestroy(e)
			ICN_DEAD[i] = ICN_DEAD[#ICN_DEAD]
			ICN_DEAD[#ICN_DEAD] = nil
		else
			if e.part then
				tileShow(e, CFrame.new(e.pos) * e.rot, 1)
			end
			i += 1
		end
	end
end

local function icnClear()
	for _, e in ICN do
		icnDestroy(e)
	end
	for _, e in ICN_DEAD do
		icnDestroy(e)
	end
	table.clear(ICN)
	table.clear(ICN_DEAD)
	for _, pool in tilePool do
		for _, t in pool do
			t[1]:Destroy()
		end
		table.clear(pool)
	end
end

-- ------------------------------------------------------------ круг радиуса атаки у ног (cfg.radius, кейбинд F8)
-- Кольцо на земле вокруг тебя радиусом Combat.Reach: показывает, откуда можно бить. Враг внутри — кольцо ярче и "дышит",
-- свой замах — короткая вспышка расширением; звёздочка на краю в направлении взгляда (куда смотрит удар).
-- Кольцо — честная 3D-ломаная по земле (а не спрайт-эллипс): каждая вершина ложится на поверхность своим лучом вниз, поэтому на
-- склонах/ступенях оно повторяет рельеф и не "наклоняется" вместе с камерой или корпусом. Лучи — по 9 вершин за кадр.
local RAD_N, RAD_PER_FRAME = 36, 5
local RAD_C, RAD_S = {}, {}
for i = 1, RAD_N do
	local ang = (i - 1) / RAD_N * 6.2831853
	RAD_C[i], RAD_S[i] = mcos(ang), msin(ang)
end
local RAD = { k = 0, y = nil, h = {}, cur = 0, params = RaycastParams.new(), filterAt = 0 }
RAD.params.FilterType = Enum.RaycastFilterType.Exclude
RAD.params.RespectCanCollide = true
RAD.params.CollisionGroup = Config.Collision.Group

local function radiusFrame(now, dt)
	local rc = cfg.radius
	if not rc.enabled then
		return
	end
	local root = Repl.getLocal().root
	if not root.Parent then
		return
	end
	local p = root.Position
	-- лучи не должны попадать в тела людей (иначе кольцо вскакивает на головы): фильтр = все известные модели, обновляем раз в 0.5с
	if now - RAD.filterAt > 0.5 then
		RAD.filterAt = now
		local f = { Repl.getLocal().model }
		for _, m in meta do
			if m.model then
				f[#f + 1] = m.model
			end
		end
		RAD.params.FilterDescendantsInstances = f
	end
	-- земля под корнем (корень болтается по высоте от анимаций, поэтому root.Y - const не годится), плавно
	local hit = Workspace:Raycast(p, V3(0, -10, 0), RAD.params)
	if hit then
		RAD.y = RAD.y and RAD.y + (hit.Position.Y - RAD.y) * (1 - math.exp(-dt * 25)) or hit.Position.Y
	end
	if not RAD.y then
		return
	end
	local R = rc.size
	local hs = RAD.h
	local cx0, cz0 = p.X, p.Z
	for _ = 1, RAD_PER_FRAME do
		RAD.cur = RAD.cur % RAD_N + 1
		local k = RAD.cur
		local vh = Workspace:Raycast(V3(cx0 + RAD_C[k] * R, RAD.y + 2.5, cz0 + RAD_S[k] * R), V3(0, -8, 0), RAD.params)
		local target = vh and vh.Position.Y or RAD.y
		hs[k] = hs[k] and hs[k] + (target - hs[k]) * 0.6 or target
	end
	local reach2 = (R + 0.85) ^ 2
	local near = 0
	for ent, tr in tracks do
		if ent ~= myId and tr.seen > now - 0.5 then
			local dx, dz = tr.x[tr.h] - p.X, tr.z[tr.h] - p.Z
			if dx * dx + dz * dz <= reach2 then
				near = 1
				break
			end
		end
	end
	RAD.k += (near - RAD.k) * (1 - math.exp(-dt * 10))
	local swing = clamp(1 - (now - AS.lastSwing) / 0.35, 0, 1)
	local a = rc.alpha * (1 + 0.9 * RAD.k) + 0.3 * swing
	-- тонкая линия + узкая тёмная подложка для контраста (без свечения); цвет перетекает вокруг кольца и медленно дрейфует
	local hue = now * 0.07
	local Rf = R * (1 + 0.04 * swing)
	local la = mmin(1, a * 1.8)
	local lift = 0.05
	local vcx, vcy, vcz = vis.cx, vis.cy, vis.cz
	local rx, ry, rz, ux, uy, uz, lx, ly, lz = vis.rx, vis.ry, vis.rz, vis.ux, vis.uy, vis.uz, vis.lx, vis.ly, vis.lz
	local focal, hx, hy = vis.f, vis.vpx * 0.5, vis.vpy * 0.5
	local psx, psy, pdepth, pwx, pwy, pwz
	for k = 0, RAD_N do
		local i = k % RAD_N + 1
		local wx, wy, wz = cx0 + RAD_C[i] * Rf, (hs[i] or RAD.y) + lift, cz0 + RAD_S[i] * Rf
		local dx, dy, dz = wx - vcx, wy - vcy, wz - vcz
		local depth = dx * lx + dy * ly + dz * lz
		local sx, sy
		if depth >= NEAR then
			sx, sy = hx + (dx * rx + dy * ry + dz * rz) / depth * focal, hy - (dx * ux + dy * uy + dz * uz) / depth * focal
		end
		if pwx then
			local col = AS.grad("radius", hue + mabs(1 - 2 * k / RAD_N)) -- симметрично вокруг кольца: на стыке нет скачка цвета
			if sx and psx then
				local kk = clamp(32 / (depth + pdepth), 0.6, 1.5) -- ближе = толще, как в seg3
				pLine(psx, psy, sx, sy, PAL.ink, 3.2 * kk, la * 0.35, 0)
				pLine(psx, psy, sx, sy, col, 1.5 * kk, la, 1)
			elseif sx or psx then
				local va, vb = V3(pwx, pwy, pwz), V3(wx, wy, wz) -- один конец за камерой: общий путь с отсечением по near-плоскости
				seg3(va, vb, PAL.ink, 3.2, la * 0.35, 0)
				seg3(va, vb, col, 1.5, la, 1)
			end
		end
		psx, psy, pdepth, pwx, pwy, pwz = sx, sy, depth, wx, wy, wz
	end
	local look = root.CFrame.LookVector
	local lm = msqrt(look.X * look.X + look.Z * look.Z)
	if rc.marker and lm > 0.05 then
		local sx, sy, sz = pt3(V3(p.X + look.X / lm * R, RAD.y + 0.05, p.Z + look.Z / lm * R))
		if sx then
			local sz2 = clamp(0.8 * vis.f / sz, 10, 28)
			pStar(sx, sy, mmin(1, a * 2), sz2, 0.5 + 0.5 * msin(now * 3), nil, AS.grad("radius", hue))
		end
	end
end

-- ------------------------------------------------------------ подсказка о смене стиля (Drawing Text)
local TOAST = { text = nil, t0 = 0, obj = nil }

local function toastFrame(now)
	local u = now - TOAST.t0
	if not TOAST.text or u > 1.8 then
		if TOAST.obj and TOAST.obj.Visible then
			TOAST.obj.Visible = false
		end
		return
	end
	local o = TOAST.obj
	if not o then
		o = Drawing.new("Text")
		o.Size, o.Center, o.Outline, o.ZIndex, o.Color = 18, true, true, 20, PAL.hot
		TOAST.obj = o
	end
	o.Text = TOAST.text
	o.Position = V2(vis.vpx * 0.5, vis.vpy * 0.84)
	o.Transparency = clamp(1 - (u - 1.3) / 0.5, 0, 1)
	o.Visible = true
end

-- Сообщения игроку. Через лоадер — его notify (ctx.notify), без лоадера — текст Drawing по центру экрана.
-- Одинаковое сообщение подряд не повторяем (ролл/депозит в цикле фарма не должен заваливать экран)
AS.toast = function(msg)
	local now = clock()
	if AS.toastMsg == msg and now - AS.toastAt < 1.5 then
		return
	end
	AS.toastMsg, AS.toastAt = msg, now
	if AS.notify then
		task.spawn(AS.notify, "AutoDodge", msg) -- новый поток: из потока, звавшего игровые функции, права урезаны
		return
	end
	TOAST.text, TOAST.t0 = msg, now
end

local function visFrame(dt)
	if vis.dying then
		cleanup()
		return
	end
	local cam = Workspace.CurrentCamera
	vis.nLine = 0
	for _, pool in vis.imgs do
		pool.n = 0
	end
	if cam and cfg.backtrack.visualize then
		local vp = cam.ViewportSize
		vis.cf, vis.vpx, vis.vpy = cam.CFrame, vp.X, vp.Y
		local cp, cr, cu, cl = vis.cf.Position, vis.cf.RightVector, vis.cf.UpVector, vis.cf.LookVector
		vis.cx, vis.cy, vis.cz = cp.X, cp.Y, cp.Z
		vis.rx, vis.ry, vis.rz = cr.X, cr.Y, cr.Z
		vis.ux, vis.uy, vis.uz = cu.X, cu.Y, cu.Z
		vis.lx, vis.ly, vis.lz = cl.X, cl.Y, cl.Z
		vis.f = vp.Y * 0.5 / math.tan(mrad(cam.FieldOfView) * 0.5)
		dt = mmin(dt, 0.1)
		local now = clock()
		local i = 1
		while i <= #vis.fx do
			if now - vis.fx[i].t0 < cfg.backtrack.visTime then
				i += 1
			else
				table.remove(vis.fx, i)
			end
		end
		local pm, t = AS.profMark, AS.prof.on and clock()
		vis.mul = AS.paint.particles.alpha
		sparksDraw(now, dt)
		vis.mul = 1
		t = pm("v.hitFx", t)
		if GH.iconStyle ~= cfg.backtrack.iconStyle then
			icnClear() -- смена стиля иконок: старые плитки/спрайты другого типа пересоздадутся сами
			GH.iconStyle = cfg.backtrack.iconStyle
		end
		if myId then
			teUpdate(now, dt)
			vis.mul = AS.paint.ghost.alpha
			t = pm("v.teUpdate", t)
			ghostsFrame(now, dt)
			t = pm("v.ghosts", t)
			vis.mul = AS.paint.trail.alpha
			targetCrumbs(now, dt)
			vis.mul = AS.paint.selfTrail.alpha
			selfCrumbs(now, dt)
			t = pm("v.crumbs", t)
			vis.mul = AS.paint.esp.alpha
			teDraw(clamp(1 - (now - AS.targetAt) / 0.35, 0, 1))
			t = pm("v.esp", t)
			vis.mul = AS.paint.icons.alpha
			icnFrame(now, dt)
			t = pm("v.icons", t)
			vis.mul = 1
			radiusFrame(now, dt)
			t = pm("v.radius", t)
		end
		toastFrame(now)
		-- ViewportFrame рисуется на каждый кадр, пока виден (камера двигается — перерисовка всего): без содержимого прячем целиком
		if ghostVF then
			local need = GH.shown or next(ICN) ~= nil or #ICN_DEAD > 0
			if ghostVF.Visible ~= need then
				ghostVF.Visible = need
			end
			if need and ghostCam then
				ghostCam.CFrame = cam.CFrame
				ghostCam.FieldOfView = cam.FieldOfView
			end
		end
	else
		if targetHL and targetHL.Adornee then
			targetHL.Adornee = nil -- Drawings выключены: подсветка тела (Instance, не Drawing) сама не гаснет
		end
		if #GH.slots > 0 then
			ghostsDrop()
		end
	end
	local t2 = AS.prof.on and clock()
	hideUnused()
	AS.profMark("v.hide", t2)
	if AS.prof.on then
		local nl, ni = vis.nLine, 0
		for _, pool in vis.imgs do
			ni += pool.n
		end
		AS.prof.t["v.drawn"] = (AS.prof.t["v.drawn"] or 0) + nl + ni -- сумма нарисованных объектов за кадры: делить на visFrame calls
		AS.prof.n["v.drawn"] = (AS.prof.n["v.drawn"] or 0) + 1
		if nl + ni > (AS.prof.mx["v.drawn"] or 0) then
			AS.prof.mx["v.drawn"] = nl + ni
		end
	end
end

-- Instance-операции над CoreGui допустимы только в потоке RenderStepped (из потока выгрузки: 'lacking capability Plugin'),
-- поэтому выгрузка лишь взводит флаг, а чистит visFrame на следующем кадре
cleanup = function()
	vis.conn:Disconnect()
	vis.conn = nil
	for _, w in vis.lines do
		w.o:Remove()
	end
	table.clear(vis.lines)
	for _, pool in vis.imgs do
		for _, w in pool.list do
			w.o:Remove()
		end
	end
	table.clear(vis.imgs)
	ghostsDrop()
	icnClear()
	if TOAST.obj then
		TOAST.obj:Remove()
		TOAST.obj = nil
	end
	table.clear(vis.fx)
	table.clear(sparks)
	table.clear(hpRings)
	table.clear(hpBolts)
	if ghostGui then
		ghostGui:Destroy()
		ghostGui = nil
	end
end

destroy = function()
	vis.dying = true
end

add = function(origin, head, ghostFeet, liveFeet, age, why, ent)
	-- add зовётся из Heartbeat-потока скрипта: у него нет capability на инстансы в CoreGui, поэтому здесь только
	-- математика/очередь, а клон и уничтожение призраков делает RenderStepped-поток (visFrame)
	if #vis.fx >= 3 then
		table.remove(vis.fx, 1)
	end
	vis.fx[#vis.fx + 1] = { t0 = clock(), origin = origin, head = head, feet = ghostFeet, live = liveFeet, age = age, why = why, ent = ent }
end

if Drawing then
	ensureGui()
	vis.conn = RunService.RenderStepped:Connect(guarded(visFrame, "visFrame"))
end
local function hitBurst(pos, heavy, head)
	local l = Repl.getLocal()
	local from = l and l.root.Position or pos
	burst(pos, from, pos.Y - 3.2, 1 + (heavy and 0.5 or 0) + (head and 0.25 or 0))
end

AS.hitBurst = hitBurst -- onHit (выше по файлу) зовёт через AS
-- кнопка Preview: всплеск в 5 стадах перед персонажем. Без Repl.getLocal: вызов игровой функции из потока UI урезает его права
AS.hitPreview = function()
	local char = game:GetService("Players").LocalPlayer.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if root then
		local from = root.Position
		burst(from + root.CFrame.LookVector * 5, from, from.Y - cfg.bodyLow, 1)
	end
end


return add, destroy
end)()

-- мгновенный горизонтальный разворот к точке удара: без этого и auto-lock punch(), и прицел форжженого claim'а
-- метят мимо того, кого скрипт реально пытается сбить (жалоба: "не смотрит на врага, дискоординация").
local function faceTarget(tx, tz)
	local l = Repl.getLocal()
	if not (l and l.root.Parent) then
		return
	end
	local p = l.root.Position
	local dx, dz = tx - p.X, tz - p.Z
	if dx * dx + dz * dz < 0.04 then
		return
	end
	if AS.farmOn then
		-- в фарме без мгновенного щелчка: claim всё равно форжженый, а корпус доворачивает faceTick
		local m = msqrt(dx * dx + dz * dz)
		AS.farmFace = V3(dx / m, 0, dz / m)
		return
	end
	l.root.CFrame = CFrame.new(p, V3(tx, p.Y, tz))
	if cfg.counter.rotate == "instant" then
		-- Instant: разворот остаётся, пока ты сам не пойдёшь (faceTick держит Move.face); Snap — CFrame один раз, дальше решает игра
		local m = msqrt(dx * dx + dz * dz)
		AS.holdDir, AS.holdUntil = V3(dx / m, 0, dz / m), clock() + cfg.counter.instantHold
	end
end

-- Треки лежат на «оси прихода»: t = серверное время + latency. Claim, отправленный сейчас, доходит в точке now+rtt той же оси,
-- сервер принимает времена [now+rtt-maxRewind, now+rtt]. Сначала реальные снапшоты от свежего к старому, потом прогноз
-- вперёд. Целимся в голову (Combat.Head = 1.5x), дистанция/питч как в игре. Возвращает t точки (на оси треков) и саму точку.
-- ---- бить в прошлую позицию или в серверную (будущую): Thompson sampling по ситуациям. Ситуация = куда бежит цель
-- относительно нас; у каждой два варианта, у варианта счёт попаданий/промахов (переживает перезагрузку, autododge_lead.json).
-- Стартовые значения из замера: по истории 37/45, с прогнозом 33/54
AS.leadPick, AS.leadWait = {}, {}
AS.leadStats = isfile("autododge_lead.json") and HttpService:JSONDecode(readfile("autododge_lead.json")) or {}

AS.leadArms = function(ctx)
	local c = AS.leadStats[ctx]
	if not c then
		c = { past = { 8, 2 }, future = { 6, 4 } }
		AS.leadStats[ctx] = c
	end
	return c
end

-- выборка из Beta(a, b) нормальным приближением
local function betaDraw(arm)
	local a, b = arm[1], arm[2]
	local n = a + b
	local g = msqrt(-2 * math.log(1 - math.random())) * mcos(6.2831853 * math.random())
	return a / n + g * msqrt(a * b / (n * n * (n + 1)))
end

-- true = брать прогнозную позицию. Решение на цель держится секунду: рендер и claim должны видеть одно и то же
AS.leadFor = function(ent, now, vx, vz)
	local mode = cfg.backtrack.lead
	if mode ~= "auto" then
		return mode == true, "fixed"
	end
	local me, tr = tracks[myId], tracks[ent]
	local radial = 0
	if me and tr then
		local dx, dz = tr.x[tr.h] - me.x[me.h], tr.z[tr.h] - me.z[me.h]
		local d = msqrt(dx * dx + dz * dz)
		radial = d > 0.5 and (vx * dx + vz * dz) / d or 0
	end
	local ctx = radial > 6 and "away" or (radial < -6 and "toward" or "side")
	local c = AS.leadPick[ent]
	if c and c.ctx == ctx and now - c.at < 1 then
		return c.lead, ctx
	end
	local arms = AS.leadArms(ctx)
	local lead = betaDraw(arms.future) > betaDraw(arms.past)
	AS.leadPick[ent] = { ctx = ctx, lead = lead, at = now }
	return lead, ctx
end

AS.leadResult = function(w, ok)
	local arm = AS.leadArms(w.ctx)[w.lead and "future" or "past"]
	arm[ok and 1 or 2] += 1
	local n = arm[1] + arm[2]
	if n > 60 then -- старое забываем: сервер и пинг меняются
		arm[1], arm[2] = arm[1] * 60 / n, arm[2] * 60 / n
	end
	emit(1, "lead", { ctx = w.ctx, future = w.lead, ok = ok, hit = arm[1], miss = arm[2] })
	writefile("autododge_lead.json", HttpService:JSONEncode(AS.leadStats))
end

-- не дождались подтверждения = промах
AS.leadStep = function(now)
	for ent, w in AS.leadWait do
		if now - w.at > 1 then
			AS.leadWait[ent] = nil
			AS.leadResult(w, false)
		end
	end
end

-- Дальше Reach бьём, сдвигая origin claim'а к цели: сервер сверяет origin с ожидаемым плечом с допуском OriginTolerance (6 стад).
-- Сдвиг берём минимальный (+0.2 стада запаса до края), pitch проверяем уже от нового origin. nil — не дотянуться
AS.shiftOrigin = function(ox, oy, oz, point)
	local dx, dy, dz = point.X - ox, point.Y - oy, point.Z - oz
	local d = msqrt(dx * dx + dy * dy + dz * dz)
	if d <= CC.Reach then
		return ox, oy, oz
	end
	local boost = cfg.backtrack.reachBoost
	local need = d - CC.Reach + 0.2
	if need > boost then
		return nil
	end
	local k = need / d
	local nx, ny, nz = ox + dx * k, oy + dy * k, oz + dz * k
	local hd = msqrt((point.X - nx) ^ 2 + (point.Z - nz) ^ 2)
	if hd < 0.05 or mabs(matan2(point.Y - ny, hd)) > mrad(CC.Pitch) then
		return nil
	end
	return nx, ny, nz
end

local function findBacktrack(ent, now, ox, oy, oz)
	local tr = tracks[ent]
	if not (tr and tr.src == "snap" and tr.n > 0) then
		return nil
	end
	local h = tr.h
	if (tr.x[h] - ox) ^ 2 + (tr.z[h] - oz) ^ 2 > 24 * 24 then
		return nil -- за окно отката столько не пробежать, историю можно не перебирать
	end
	local arrive = now + rtt
	local oldest = arrive - AS.maxAge()
	local bt = cfg.backtrack
	local _, _, _, _, _, vx, vz = sampleAt(ent, arrive)
	-- бегущий на сервере уже впереди того, что мы видим: идём от прогноза назад в историю, а не наоборот
	local lead = bt.extrapolate and vx * vx + vz * vz > bt.leadSpeed * bt.leadSpeed and AS.leadFor(ent, clock(), vx, vz)
	local start = lead and arrive or mmax(oldest, mmin(tr.t[tr.h], arrive))
	local maxPitch = mrad(CC.Pitch)
	local headY = cfg.bodyHigh - 0.15
	local comfort = CC.Reach - cfg.backtrack.slack
	local bestT, bestPoint, bestD = nil, nil, huge
	local reachMax = CC.Reach + (bt.reachBoost > 0 and bt.reachBoost - 0.2 or 0)
	local stepAbs = mmax(0.01, bt.searchStep)
	local t, step = start, -stepAbs
	while true do
		if step < 0 and t < oldest then
			if not cfg.backtrack.extrapolate then
				break
			end
			t, step = start + stepAbs, stepAbs
		end
		if step > 0 and t > arrive then
			break
		end
		local px, py, pz = sampleAt(ent, t)
		local dx, dy, dz = px - ox, py + headY - oy, pz - oz
		local hd2 = dx * dx + dz * dz
		local dist = msqrt(hd2 + dy * dy)
		if hd2 > 0.0025 and dist <= reachMax and dist < bestD and (dist > CC.Reach or mabs(matan2(dy, msqrt(hd2))) <= maxPitch) then
			bestT, bestPoint, bestD = t, V3(px, py + headY, pz), dist
			if dist <= comfort then
				break
			end
		end
		t += step
	end
	return bestT, bestPoint, lead
end

AS.findBT = findBacktrack -- рендерер (IIFE выше) зовёт его для "куда бить"

-- окно НАШЕГО замаха выбранного вида: ws, we (с, с учётом скорости стиля)
-- Индекс комбо следующего punch(): точная копия CombatController.punch (u16/u17/u18): тот же вид и не позже Reset/Speed -> idx % n + 1,
-- иначе 1. Последний замах видим по хуку CombatSwing.send (AS.swingKind/Index/SentAt). Окна у индексов разные: считать по [1] было неверно.
-- Есть ли рядом тот, кто может нырнуть/схватить прямо сейчас: грабер с готовым кулдауном (Grab.Every), в grabWatch стадах, вплотную
-- (<=5) или со скоростью сближения >= 6 ст/с
AS.grabThreat = function(now)
	local l = Repl.getLocal()
	if not l then
		return false
	end
	local mp = l.root.Position
	local every = CC.Grab.Every
	for ent, tr in tracks do
		if ent ~= myId and tr.seen > now - 0.4 and now - (AS.grabAt[ent] or -1e9) > every and (cfg.whitelist.dodgeGrabs or not AS.isFriend(ent)) then
			local x, z = tr.x[tr.h], tr.z[tr.h]
			local dx, dz = mp.X - x, mp.Z - z
			local d = msqrt(dx * dx + dz * dz)
			if d <= 5 then
				return true
			elseif d <= cfg.grabWatch then
				local x2, _, z2 = sampleAt(ent, now - 0.15)
				if x2 and ((x - x2) * dx + (z - z2) * dz) / d / 0.15 >= 6 then
					return true
				end
			end
		end
	end
	return false
end

AS.nextIndex = function(kind, style)
	local set = style.windows[kind == 2 and "Heavy" or "M1"]
	local reset = (kind == 2 and CC.Heavy or CC.Light).Reset / mmax(style.stats.Speed, 0.2)
	if AS.swingKind ~= kind or clock() - AS.swingSentAt > reset then
		return 1
	end
	return AS.swingIndex % #set + 1
end

AS.myWin = function(kind, idx)
	local style = (meta[myId] or refreshMetaOne(myId)).style
	local set = style.windows[kind == 3 and "Brutality" or (kind == 2 and "Heavy" or "M1")] or style.windows.Heavy -- 3 = Brutality: наш M1 стал добиванием
	if not set then
		return nil
	end
	local w = set[idx or AS.nextIndex(kind, style)] or set[#set]
	local speed = mmax(style.stats.Speed, 0.2)
	return w[1] / speed, w[2] / speed
end

-- Тяжёлый (15 урона, голова x1.5) бьём, только если его claim ДОЙДЁТ до сервера раньше, чем у врага вернётся додж.
-- Кулдаун считаем от момента, когда мы увидели его weave (сервер поставил его раньше на ~rtt/2, claim идёт ещё rtt/2):
-- нужно ws + rtt + запас <= остаток окна. Иначе — M1 (ws короче), а если и он не успевает — nil: к приходу удара у врага уже
-- будет додж (+ пинг), бить в этот момент = нарваться на уворот и стан (раньше тут было "всё равно M1").
-- Минимальная замеренная реакция врага на наши замахи (с) или nil: меньше 3 замеров/устарело — профиля нет
AS.reactMin = function(ent)
	local r = AS.react[ent]
	if not r or r.n < 3 or clock() - r.t > 120 then
		return nil
	end
	local m = huge
	for i = 1, 6 do
		if r[i] and r[i] < m then
			m = r[i]
		end
	end
	return m
end

-- Окно, в которое наш claim безопасен, в секундах от сейчас (момент ОТПРАВКИ claim): после его weave идёт i-frame (Weave.Time 0.34с,
-- удар в нём = slip), до конца кулдауна (Weave.Every) — додж недоступен. lo = нижняя граница (конец i-frame), remaining = остаток
-- кулдауна; react = минимальная замеренная задержка его weave после наших замахов (AS.react) — если он заведомо реагирует позже
-- нашего claim, верхняя граница кулдауна не нужна. Возвращает вид и КОГДА слать claim (>= ws, не позже конца окна).
-- Замер по логам (noDodge M1): сразу после его weave (остаток 0.6-0.75) 34% slip, 0.4-0.6 — 22%, <0.4 — 65%; тяжёлый 129/129 без slip.
AS.pickKind = function(remaining, lo, react)
	local ct = cfg.counter
	local function fit(kind, margin)
		local ws, we = AS.myWin(kind)
		if not ws then
			return nil
		end
		local send = (lo and lo > ws) and lo or ws
		local hi = remaining - rtt - margin
		if react then
			hi = mmax(hi, react - 0.05 - rtt)
		end
		if send <= hi and send <= we - 0.02 then
			return send
		end
		return nil
	end
	if ct.heavy then
		local send = fit(2, ct.heavyMargin)
		if send then
			if ct.combo then
				local s1 = fit(1, ct.lockMargin)
				local ws1, we1 = AS.myWin(1)
				local wsH = AS.myWin(2, 1)
				if s1 and ws1 and wsH then
					local sp = mmax((meta[myId] or refreshMetaOne(myId)).style.stats.Speed, 0.2)
					-- тяжёлый после M1 готов через max(Light.Next, we + Out)/Speed (копия punch()), его claim — ещё через ws тяжёлого
					local ready1 = mmax(CC.Light.Next / sp, we1 + CC.Out / sp)
					local second = ready1 + wsH
					if second <= remaining - rtt - ct.heavyMargin and (not lo or second >= lo) then
						return 1, s1
					end
				end
			end
			return 2, send
		end
	end
	local send = fit(1, ct.lockMargin)
	if send then
		return 1, send
	end
	return nil
end

-- ------------------------------------------------------------ финт / отмена своего замаха
-- Сколько секунд осталось до последнего безопасного момента отмены (weave должен дойти до сервера раньше открытия окна, иначе
-- удар уйдёт и увёрнутый даст нам стан); nil — замаха нет.
AS.cancelLeft = function(now)
	local kind = AS.swingKind
	if not kind or now - AS.swingSentAt > 1.5 or AS.swingSentAt < AS.cancelledAt then
		return nil
	end
	-- родной claim уже ушёл (хитбокс открылся и поймал цель) — отменять поздно
	if AS.claimed and AS.sweptAt >= AS.swingSentAt then
		return nil
	end
	local ws = AS.myWin(kind, AS.swingIndex)
	if not ws then
		return nil
	end
	-- swing и weave идут одним путём до сервера, rtt сокращается: weave должен прийти не позже ws (+ slack ~0.03 у сервера)
	return AS.swingSentAt + ws - cfg.feint.lead - now
end

-- состояние Humanoid для лога блокировок; у мёртвого/загружающегося персонажа getLocal() или humanoid пусты — это реальная опциональность
AS.humState = function()
	local l = Repl.getLocal()
	local h = l and l.humanoid
	return h and h:GetState().Name or nil
end

-- Направление отмены-додж: по движению игрока относительно корпуса (weave 1 = влево, 2 = вправо, 3 = назад; вперёд weave нет)
AS.feintWay = function()
	local way = cfg.feint.way
	if way ~= "auto" then
		return way
	end
	local l = Repl.getLocal()
	local md = l and l.humanoid and l.humanoid.MoveDirection
	if not md or md.Magnitude < 0.1 then
		return 3
	end
	local cf = l.root.CFrame
	local r, f = md:Dot(cf.RightVector), md:Dot(cf.LookVector)
	if f < -0.5 and mabs(r) < 0.8 then
		return 3 -- идёшь назад
	elseif mabs(r) >= 0.35 then
		return r < 0 and 1 or 2
	end
	return 3 -- идёшь прямо: вперёд weave нет, уходим назад
end

AS.cancelSwing = function(why, way)
	local now = clock()
	local left = AS.cancelLeft(now)
	if not left then
		AS.toast("Feint: too late") -- claim уже ушёл: удар засчитан, отменять нечего
		return false
	end
	if now < nextWeaveAt or not canWeaveNow() then
		AS.toast("Feint: weave unavailable")
		return false
	end
	if left <= 0 then
		-- окно отмены на сервере прошло, но наш claim ещё не отправлен: не отправляем его вовсе, и удар не засчитается
		AS.eatUntil = now + 0.6
	end
	local dash0 = Move.dash
	Combat.weave(way or AS.feintWay())
	Net.flush()
	if Move.dash == dash0 then
		AS.toast("Feint: weave rejected")
		return false
	end
	nextWeaveAt = now + WEAVE.Every
	lastFireAt = now
	AS.cancelledAt = now
	AS.scriptUntil = now + 0.3 -- в этом окне onSwept не досылает "mine"-claim за отменённый удар
	if cfg.feint.follow then
		AS.follow = { at = now, untilT = now + 2 } -- повторная атака, см. followTick
	end
	emit(1, "feint", { why = why, left = r3(left) })
	AS.toast("Feint (" .. why .. ")")
	return true
end

-- отправка форжженого CombatClaim (общий путь: скриптовый удар и твой ручной, оба с откатом цели на age)
AS.send = function(ent, kind, point, tView, why)
	local l = Repl.getLocal()
	if not (l and l.root.Parent) then
		return false
	end
	local p = l.root.Position
	local now = clock()
	local ox, oy, oz = p.X, p.Y + SHOULDER, p.Z
	local dist = (point - V3(ox, oy, oz)).Magnitude
	local rewind = now + rtt - tView -- на столько сервер откатит цель, когда claim дойдёт
	local sx, sy, sz = AS.shiftOrigin(ox, oy, oz, point)
	if not sx or rewind < -0.02 or rewind > AS.maxAge() + 0.01 then
		emit(0, "btSkip", { ent = ent, dist = r3(dist), rewind = r3(rewind), why = why })
		return false
	end
	local shifted = (V3(sx, sy, sz) - V3(ox, oy, oz)).Magnitude
	ox, oy, oz = sx, sy, sz
	local dv = point - V3(ox, oy, oz)
	AS.forging = true -- хук CombatClaim.send пропускает только наши claim'ы
	Packets.CombatClaim:send({
		viewTime = mfloor(tView * 1000 - REPL_STATS.latency + 0.5),
		origin = V3(ox, oy, oz),
		direction = dv.Unit,
		window = 1,
	})
	AS.forging = false
	Net.flush()
	-- родной claim() сразу играет звук попадания (CombatEffects.sound), форжженый — нет: отклик приходил только с CombatHit (+RTT)
	AS.fx.sound(kind == 2 and "HeavyHit" or "HeadHit", point)
	stats.backtracked += 1
	AS.target, AS.targetAt = ent, now
	local lag = now - tView
	local tr = tracks[ent]
	local _, _, _, _, _, vx, vz = sampleAt(ent, tView)
	emit(1, "backtrack", { ent = ent, kind = kind, shift = shifted > 0.01 and r3(shifted) or nil, rewind = r3(rewind), lag = r3(lag), ext = r3(mmax(0, tView - tr.t[tr.h])), spd = r2(msqrt(vx * vx + vz * vz)), dist = r3(dist), why = why, lead = AS.leadPick[ent] and AS.leadPick[ent].lead })
	local pick = AS.leadPick[ent]
	if pick and vx * vx + vz * vz > cfg.backtrack.leadSpeed ^ 2 and now - pick.at < 1 then
		AS.leadWait[ent] = { ctx = pick.ctx, lead = pick.lead, at = now }
	end
	if cfg.backtrack.visualize then
		local feetOff = V3(0, cfg.bodyHigh - 0.15 + cfg.bodyLow, 0)
		local lx, ly, lz = sampleAt(ent, now)
		local live = lx and V3(lx, ly - cfg.bodyLow, lz) or (point - feetOff)
		vfxAdd(V3(ox, oy, oz), point, point - feetOff, live, mmax(0, lag), why, ent)
	end
	return true
end

-- Скриптовая форсированная атака (контратака): разворот + прицел в голову + форжженый claim на открытии окна.
-- kind-замах реально отправляем (Combat.punch), claim дошлём на САМОМ РАННЕМ легитимном моменте (ws).
local function backtrackAttack(ent, kind, why, sendIn)
	local bt = cfg.backtrack
	if AS.fleeing or not myId or ent == myId or not Combat.ready() or AS.isFriend(ent) or (meta[ent] and meta[ent].dummy) then
		return false
	end
	local now = clock()
	local l = Repl.getLocal()
	if not (l and l.root.Parent) then
		return false
	end
	if not bt.enabled then
		-- бэктрэк выключен: claim родной, поэтому бьём только того, кто достаётся сейчас
		local m = meta[ent]
		local rp = m and m.model and m.model:FindFirstChild("HumanoidRootPart")
		if not rp or ((rp.Position - l.root.Position) * V3(1, 0, 1)).Magnitude > CC.Reach then
			return false
		end
		faceTarget(rp.Position.X, rp.Position.Z)
		Combat.punch(kind)
		AS.lastSwing = now
		AS.pinEnt, AS.pinUntil = ent, now + 0.3
		return true
	end
	local ws, we = AS.myWin(kind)
	if not ws then
		return false
	end
	local p = l.root.Position
	local oy = p.Y + SHOULDER
	local fireIn = (sendIn and sendIn > ws) and sendIn or ws
	-- достижимость проверяем на МОМЕНТ отправки claim, а не сейчас: по бегущему на нас замах начинаем раньше
	local tView, point = findBacktrack(ent, now + fireIn, p.X, oy, p.Z)
	if not tView and cfg.counter.approach and canMove(now) then
		-- вне досягаемости сейчас: к открытию окна (ws) пройдём pace*ws к цели (после punch спринт снят — идём шагом)
		local tx, _, tz = sampleAt(ent, now + ws)
		local dx, dz = tx - p.X, tz - p.Z
		local dist = msqrt(dx * dx + dz * dz)
		if dist > 0.5 and pathOk(p.X, p.Y, p.Z, dx / dist, dz / dist) then
			local adv = mmin(Config.Movement.WalkSpeed * 0.9 * ws, dist)
			tView, point = findBacktrack(ent, now + fireIn, p.X + dx / dist * adv, oy, p.Z + dz / dist * adv)
		end
	end
	if not tView then
		return false
	end
	faceTarget(point.X, point.Z)
	-- pitch в CombatSwing считает родной aim() по КАМЕРЕ (u23); у скриптового удара камера смотрит не на цель, поэтому рука на
	-- чужих экранах била бы мимо головы. Подменяем pitch на угол плечо -> голова точки бэктрэка (хук в unlisten)
	local hd = msqrt((point.X - p.X) ^ 2 + (point.Z - p.Z) ^ 2)
	AS.swingPitch = mdeg(matan2(point.Y - oy, mmax(hd, 0.5)))
	AS.lastPitch = r2(AS.swingPitch)
	Combat.punch(kind)
	AS.swingPitch = nil
	AS.scriptUntil = now + we + 0.3
	AS.lastSwing = now
	-- chaseTick ведёт к ЭТОЙ цели (держит в радиусе) до самой отправки claim, а не только при подходе
	AS.pinEnt, AS.pinUntil = ent, now + fireIn + 0.15
	pendingBT[#pendingBT + 1] = { ent = ent, kind = kind, why = why, fireAt = now + fireIn, minAt = now + ws, deadline = now + we + CC.Lenience }
	return true
end

-- claim уходит с ФАКТИЧЕСКОЙ позиции на момент окна (а не с той, что прикинули при решении): после подхода она другая
local function processBacktrack(now)
	local i = 1
	while i <= #pendingBT do
		local b = pendingBT[i]
		local sent = false
		if now > b.deadline then
			sent = true
		elseif now >= b.fireAt then
			local p = Repl.getLocal().root.Position
			local tView, point = findBacktrack(b.ent, now, p.X, p.Y + SHOULDER, p.Z)
			if tView then
				AS.send(b.ent, b.kind, point, tView, b.why)
				sent = true
			end
		end
		if sent then
			pendingBT[i] = pendingBT[#pendingBT]
			pendingBT[#pendingBT] = nil
		else
			i += 1
		end
	end
end

-- Бэктрэк на ТВОИ удары. Combat.swept стреляет каждый кадр, пока открыт хитбокс (claimed=false — луч ушёл, но никого
-- не поймал; claimed=true — родной claim ушёл). Если спустя mineDelay родной claim так и не ушёл, а кто-то был в
-- досягаемости на возрасте > 0 (т.е. уже отошёл) и между нами нет стены — досылаем claim с откатом.
AS.onSwept = function(origin, _dir, claimed)
	local now = clock()
	if now - AS.sweptAt > 0.35 then
		AS.first, AS.claimed, AS.forged, AS.nativeNoted = now, false, false, false
	end
	AS.sweptAt = now
	AS.lastSwing = now
	if claimed then
		AS.claimed = true
		-- родной claim ушёл за скриптовым ударом (цель оказалась на луче в момент открытия окна): он бьёт по ТЕКУЩЕЙ позиции, мимо бэктрэка
		if now < AS.scriptUntil and not AS.nativeNoted then
			AS.nativeNoted = true
			emit(1, "nativeDuring", { pending = #pendingBT })
		end
		return
	end
	local bt = cfg.backtrack
	if AS.claimed or AS.forged or now < AS.scriptUntil or not (bt.assistMine and bt.enabled) or now - AS.first < bt.mineDelay then
		return
	end
	-- родной cast() ничего не поймал: ищем ближайшего, кто достижим ХОТЬ на каком-то возрасте (включая 0 — родной луч мог
	-- промазать из-за взгляда, а не из-за отхода цели; наш claim целится в голову независимо от yaw)
	local bestEnt, bestT, bestPoint, bestD
	for ent in tracks do
		local m = meta[ent]
		if m and ent ~= myId and not (m.prot or m.sz or m.dummy) and not AS.isFriend(ent) then
			local tView, point = findBacktrack(ent, now, origin.X, origin.Y, origin.Z)
			if tView then
				local d = (point - origin).Magnitude
				if not bestD or d < bestD then
					bestEnt, bestT, bestPoint, bestD = ent, tView, point, d
				end
			end
		end
	end
	if not bestEnt then
		return
	end
	local l = Repl.getLocal()
	losParams.FilterDescendantsInstances = { l.model, meta[bestEnt].model }
	if Workspace:Raycast(origin, bestPoint - origin, losParams) then
		emit(1, "mineWall", { ent = bestEnt, lag = r3(now - bestT) })
		AS.forged = true -- в этом окне стена не исчезнет
		return
	end
	AS.forged = true
	AS.send(bestEnt, 1, bestPoint, bestT, "mine")
end

-- ============================================================ контратака (сбив)

-- "Сбив": бьём того, кто НЕ МОЖЕТ ЗАДОДЖИТЬ (weaveLock): додж = weave(),
-- кулдаун Weave.Every=0.7с ставится сразу по его CombatWeaved (включая байт/фейк), а любой увернутый удар ставит
-- атакующему Weave.Stun=0.8с со слоу x0.3 (см. onHit). Пока окно открыто, удар прододжить нельзя — бьём форсированной
-- атакой (разворот + голова + форжженый claim). Тяжёлый — если успеваем до возврата его доджа (AS.pickKind).
local function counterConsider(now)
	if AS.fleeing then
		return -- отходим: ни ударов, ни подхода к «окну»
	end
	local ct = cfg.counter
	if not ct.enabled or now < nextCounterAt or not myId then
		return
	end
	if not Combat.canAct() or Combat.isStunned() or not Combat.ready() then
		return
	end
	local me = tracks[myId]
	if not me then
		return
	end
	local mx, mz = me.x[me.h], me.z[me.h]
	local chase2 = ct.chase.range * ct.chase.range
	local pursue2 = ct.pursue * ct.pursue

	-- окна разбираем от самого раненого: если окон несколько, удар уходит тому, кого быстрее добить
	local order = {}
	for ent, until_ in weaveLock do
		if now >= until_ then
			weaveLock[ent] = nil
		elseif not AS.finishEnt or ent == AS.finishEnt then
			local m = meta[ent]
			local hum = m and m.model and m.model:FindFirstChildOfClass("Humanoid")
			order[#order + 1] = { ent, hum and hum.Health or huge }
		end
	end
	table.sort(order, function(a, b)
		return a[2] < b[2]
	end)
	for _, o in order do
		local ent = o[1]
		local until_ = weaveLock[ent]
		local tr = tracks[ent]
		if not tr or tr.seen <= now - 1 or AS.isFriend(ent) then
			continue
		end
		local dx, dz = tr.x[tr.h] - mx, tr.z[tr.h] - mz
		if dx * dx + dz * dz > chase2 then
			if dx * dx + dz * dz <= pursue2 then
				AS.pinEnt, AS.pinUntil = ent, now + 0.25 -- окно живо, а он далеко: бежим сразу, не ждём замаха
			end
			continue
		end
		-- i-frame его weave: наш claim должен прийти ПОСЛЕ него (слать позже ws можно, пока окно не закрылось). У стана i-frame нет.
		local lo = nil
		if AS.lockKind[ent] == "weave" then
			lo = (AS.wObs[ent] or until_ - WEAVE.Every) + WEAVE.Time + ct.iframeMargin - rtt - now
		end
		if AS.counterGrab(ent, now) then
			nextCounterAt = now + ct.minGap
			return
		end
		local kind, sendIn = AS.pickKind(until_ - now, lo, AS.reactMin(ent))
		if kind and backtrackAttack(ent, kind, "noDodge", sendIn) then
			nextCounterAt = now + ct.minGap
			stats.countered += 1
			emit(1, "counter", { ent = ent, why = "noDodge", left = r3(until_ - now), kind = kind, pitch = AS.lastPitch })
			return
		end
		AS.pinEnt, AS.pinUntil = ent, now + 0.25 -- не достаём или рано: идём к нему, пока окно живо
	end
end

local nextPingAt, nextCleanAt, nextMetaAt = 0, 0, 0
local fpsEma = 60

-- ============================================================ повторная атака после отмены + AutoFarm
;(function()
local PathfindingService = game:GetService("PathfindingService")
local CollectionService = game:GetService("CollectionService")

local buy = { at = 0, busy = false }
AS.buyTick = function(now)
	if not cfg.autoBuy.enabled or not Config.Rolls.Enabled or buy.busy or now < buy.at then
		return
	end
	buy.at = now + 1
	local ls = LocalPlayer:FindFirstChild("leaderstats")
	local cash = ls and ls:FindFirstChild("Cash")
	if not (cash and cash.Value >= Config.Rolls.Cash) then
		return
	end
	buy.busy = true
	local had = cash.Value
	task.spawn(function()
		local ok, code = Packets.RollBuy:call(0) -- 0 = 1 ролл за кэш; ответ 0 куплено, 1 не хватает, иначе отказ
		buy.busy = false
		buy.at = clock() + ((ok and code == 0) and 0.6 or 30)
		emit(1, "buy", { ok = ok, code = code, cash = had })
		if ok and code == 0 then
			AS.session.rolls += 1
			AS.toast("Roll bought ($" .. Config.Rolls.Cash .. ")")
		end
	end)
end

-- После отмены (weave) кулдаун punch() никуда не девается: бьём в первый же кадр, когда он отпустил. Если враг потратил weave на
-- наш замах — это окно noDodge: тяжёлый, когда успевает, и claim с бэктрэком; иначе обычный M1
-- доля увёрнутых контактов этого персонажа или nil, пока контактов меньше шести
AS.skillOf = function(ent)
	local m = meta[ent]
	local k = m and m.model and AS.skill[m.model.Name]
	if k and k.n >= 6 then
		return k.s / k.n, k.n
	end
	return nil
end

AS.followTick = function(now)
	local f = AS.follow
	if not f then
		return
	end
	if now > f.untilT or AS.swingSentAt > f.at then
		AS.follow = nil -- не вышло вовремя, либо новый замах уже ушёл (контратака/твой клик)
		return
	end
	local ready = Combat.ready()
	f.readyAt = f.readyAt or (ready and now or nil)
	if AS.fleeing then
		AS.follow = nil
		return
	end
	if not (myId and ready and Combat.canAct() and not Combat.isStunned()) then
		return
	end
	AS.follow = nil
	-- после фейка: когда игра отпустила punch и когда реально пошли бить (с от отмены)
	emit(1, "follow", { ready = r3(f.readyAt - f.at), go = r3(now - f.at), sinceSwing = r3(now - AS.swingSentAt) })
	local ent = f.ent and tracks[f.ent] and f.ent or AS.pickTarget(now, 9)
	local lock = ent and weaveLock[ent]
	if lock and lock > now and AS.lockKind[ent] == "weave" then
		local lo = (AS.wObs[ent] or lock - WEAVE.Every) + WEAVE.Time + cfg.counter.iframeMargin - rtt - now
		local kind, sendIn = AS.pickKind(lock - now, lo, AS.reactMin(ent))
		if kind and backtrackAttack(ent, kind, "followup", sendIn) then
			emit(1, "counter", { ent = ent, why = "followup", left = r3(lock - now), kind = kind })
			return
		end
	end
	if not (ent and backtrackAttack(ent, 1, "followup")) then
		Combat.punch(1)
	end
end

local F = {
	target = nil,
	prof = {}, -- [ent] = { turn, noBite }: чем открывали и клюёт ли на фейк
	baitFor = {}, -- [ent] = F.pend[ent], если тот замах был фейком
	pend = {}, -- [ent] = когда замахнулись, итог через 0.8с
	inRange = nil,
	approaching = false,
	cancelAt = nil,
	strafe = 1,
	strafeAt = 0,
	low = false, -- мало своего HP: бегаем и хилимся
	deadAt = nil,
	spawned = false,
	path = nil,
	wp = 1,
	pathAt = 0,
	pathGoal = nil,
	computing = false,
	markPos = nil, -- детект застревания: где были markAt назад
	markAt = 0,
	stuck = 0,
	navUntil = 0, -- после застревания идём по пути, даже если цель видно
	sideUntil = 0,
	side = 1,
	pickedAt = 0,
	pickNext = 0,
	finish = nil,
	frame = 0,
	seenFrame = -1,
	seenEnt = nil,
	seen = false,
	loot = {}, -- [body] = { amount, till, nextTry, busy }
	prog = {}, -- [ent] = { best, at, seen }: прогресс сближения (не сбрасывается сменой состояний/целей)
	stuckOn = {}, -- [ent] = застреваний, пока шли к нему
	doorTries = {}, -- [id] = открывали, а дверь не открылась
	fleeX = nil,
	fleeZ = nil,
	fleeUntil = 0,
	preySkip = {}, -- [ent] = до какого времени не караулить
	info = {}, -- [ent] = { at, cash, kd }: деньги и K/D врага
	picked = nil, -- последний выбор по оценке
	trapUntil = 0, -- до какого времени считаем, что уйти не дают
	locked = false, -- идёт драка с целью вплотную: цель не меняем
	doorBad = {}, -- [id] = до какого времени не идти к этой двери (прошли / не вышло)
	doorUntil = 0,
	doorPass = false,
	doorOut = nil,
	doorMid = nil,
	spawnAt = nil, -- точка, которую просили у сервера
	exploring = false,
	exploreStart = 0,
	exploreUntil = 0,
	exploreX = 0,
	exploreZ = 0,
	visit = {}, -- [клетка 5x5] = сколько раз там были, пока выбирались
	cell = nil,
	skip = {}, -- [ent] = до какого времени не брать (не смогли дойти)
	chaseEnt = nil,
	chaseBest = 0,
	chaseAt = 0,
	pathFail = false,
	door = nil,
	doorAt = 0,
	roamGoal = nil,
	roamUntil = 0,
	jumpAt = 0,
	onJump = nil,
	equipAt = 0,
	state = "off",
}

local function setState(st, ent)
	if F.state ~= st then
		F.state = st
		emit(1, "farm", { state = st, ent = ent })
	end
end

local function stopMove()
	if ag.chaseEnt == "farm" then
		agentStop()
	end
end

local function drive(now, dx, dz, juke)
	local m = msqrt(dx * dx + dz * dz)
	if m < 0.05 then
		stopMove()
		return
	end
	ag.dx, ag.dz = dx / m, dz / m
	ag.jukeScale = juke
	ag.active = true
	ag.chaseEnt = "farm"
	ag.untilT = now + 0.25
end

-- прямой курс с обходом края/стены: не вышло прямо — пробуем повернуть на 45/90 градусов
local function steer(now, mp, dx, dz, juke)
	local m = msqrt(dx * dx + dz * dz)
	if m < 0.05 then
		stopMove()
		return
	end
	dx, dz = dx / m, dz / m
	for _, a in { 0, 0.8, -0.8, 1.6, -1.6 } do
		local c, sn = mcos(a), msin(a)
		local rx, rz = dx * c - dz * sn, dx * sn + dz * c
		if pathOk(mp.X, mp.Y, mp.Z, rx, rz) then
			drive(now, rx, rz, juke)
			return
		end
	end
	stopMove()
end

local function hpOf(ent)
	local m = meta[ent]
	local hum = m and m.model and m.model:FindFirstChildOfClass("Humanoid")
	if not hum or hum.MaxHealth <= 0 then
		return nil
	end
	return hum.Health / hum.MaxHealth
end

local function valid(ent, now)
	local tr, m = tracks[ent], meta[ent]
	if ent == myId or not tr or tr.seen <= now - 5 or not (m and m.model) or m.prot or m.sz or m.dummy or AS.isFriend(ent) then
		return false
	end
	local hp = hpOf(ent)
	if not (hp and hp > 0) or (F.skip[ent] or 0) > now then
		return false
	end
	local me = tracks[myId]
	return not me or tr.y[tr.h] - me.y[me.h] <= cfg.farm.maxClimb
end

local function fighting(ent, now)
	return now - (AS.foughtAt[ent] or -1e9) < cfg.farm.fightWindow
end

-- что клиент знает о враге: деньги (с убитого достаётся Loot.Share), киллы и смерти из его папки данных
AS.foeInfo = function(ent, now)
	local c = F.info[ent]
	if c and now - c.at < 2 then
		return c
	end
	local m = meta[ent]
	local pl = m and m.model and Players:GetPlayerFromCharacter(m.model)
	local folder = pl and pl:FindFirstChild(PlayerData.FolderName)
	local cash = folder and folder:FindFirstChild("Cash")
	local kills = folder and folder:FindFirstChild("Kills")
	local deaths = folder and folder:FindFirstChild("Deaths")
	c = { at = now, cash = cash and cash.Value or 0, kd = kills and deaths and (kills.Value + 5) / (deaths.Value + 5) or 1 }
	F.info[ent] = c
	return c
end

-- сколько стоит пойти за этим врагом: ожидаемые деньги в секунду минус риск умереть с деньгами на руках.
-- Два режима. Подсос: его уже бьют другие, важно успеть и чтобы последним был наш удар. Дуэль: он свободен, важно выиграть 1 на 1.
AS.worth = function(ent, mp, now)
	local tr = tracks[ent]
	local hp = AS.hpAbs(ent)
	local dx, dy, dz = tr.x[tr.h] - mp.X, tr.y[tr.h] - mp.Y, tr.z[tr.h] - mp.Z
	local d = msqrt(dx * dx + dz * dz)
	local _, _, _, _, _, vx, vz = sampleAt(ent, now)
	local away = d > 1 and mmax(0, (vx * dx + vz * dz) / d) or 0 -- убегающего догонять дольше
	if now - (AS.hurtAt[ent] or -1e9) < CC.NoSprint then
		away = mmin(away, Config.Movement.WalkSpeed) -- только что получил: не убежит и не залезет
	end
	local travel = mmax(0, d - cfg.farm.engage) / mmax(AS.mySpeed() - away, 4) + mabs(dy) * 0.1 + (dy > 4 and 6 or 0)

	-- сколько урона в секунду ему сейчас вливают другие и кто это
	local theirs, busy = 0, {}
	local list = AS.dmgOn[ent]
	if list then
		while list[1] and now - list[1].at > 4 do
			table.remove(list, 1)
		end
		for _, h in list do
			theirs += h.dmg
			busy[h.att] = true
		end
	end
	theirs /= 4
	-- посторонние рядом с ним: могут переключиться на нас
	local extra = 0
	for other, o in tracks do
		if other ~= ent and other ~= myId and not busy[other] and (o.x[o.h] - tr.x[tr.h]) ^ 2 + (o.z[o.h] - tr.z[tr.h]) ^ 2 < 14 * 14 and valid(other, now) then
			extra += AS.isHunter(other, now) and 2 or 1
		end
	end

	local info = AS.foeInfo(ent, now)
	local money = 40 + Config.Loot.Share * info.cash -- 40: килл чего-то стоит и без денег
	local dodge = AS.skillOf(ent) or 0.12
	local mine = cfg.farm.dps * (1 - dodge)
	local l = Repl.getLocal()
	local myHp = l.humanoid.Health
	local mode, chance, time, risk
	if theirs > 0 then
		mode = "steal"
		local left = hp / theirs -- за сколько его добьют без нас
		if travel + 0.5 > left then
			chance, time, risk = 0.05, travel + 0.5, 0.1 * extra
		else
			local need = hp - AS.myDmg(2) -- пока он выше одного нашего тяжёлого, гонка: чей удар последний
			chance = need <= 0 and 0.8 or mine / (mine + theirs)
			time = travel + hp / (theirs + mine) + 0.5
			risk = 0.05 + 0.1 * extra -- он занят другими, нам от него достаётся мало
		end
	else
		mode = "duel"
		local power = clamp(0.45 + 0.25 * info.kd, 0.45, 1.3) * (1 + dodge) -- мы с доджем сильнее среднего, K/D и его уклонения это съедают
		local our, foe = myHp * myHp, (hp * power) ^ 2
		chance = our / (our + foe)
		time = travel + hp / mine
		risk = (1 - chance) * 0.5 + 0.12 * extra -- половину проигрышей спасает отход
	end
	-- может ли он просто уйти: спринт не снят ударом и он сейчас несётся
	local speed = msqrt(vx * vx + vz * vz)
	if d > 6 and speed > 15 and now - (AS.hurtAt[ent] or -1e9) >= CC.NoSprint then
		chance *= 0.35
	end
	if theirs == 0 and not fighting(ent, now) then
		money *= 0.3 -- не дерётся (бегает по своим делам, стоит с бандой): идти к нему в последнюю очередь
	end
	if d > 60 then
		money *= 60 / d
	end
	local value = chance * money / (time + 2) - 0.012 * risk * (AS.bankSpare() + 300) - 0.4 * travel -- путь сам по себе стоит: это время без драки
	if now - (AS.hitByMe[ent] or -1e9) < 6 then
		value += mabs(value) * 0.25 -- уже начали: не бросать из-за мелочи
	end
	return value, mode, chance, money, d
end

local function pick(now, mp)
	-- F.target обнуляют банк и прочие ветки: свой выбор помним отдельно, иначе цель мигает 5 раз в секунду
	local cur = F.target or F.picked
	if cur and (not valid(cur, now) or AS.avoid(cur, mp, now)) then
		cur = nil
	end
	-- уже дерёмся с ним вплотную: не бросаем ради чужого раненого, который может просто убежать.
	-- Единственное исключение — кто-то под самым кулаком на один удар и не бежит
	F.locked = false
	if cur then
		local tr = tracks[cur]
		if (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 < 10 * 10 and (now - (AS.hitByMe[cur] or -1e9) < 4 or now - (AS.hitMeAt[cur] or -1e9) < 4) then
			F.locked = true
			for ent, o in tracks do
				if ent ~= cur and (o.x[o.h] - mp.X) ^ 2 + (o.z[o.h] - mp.Z) ^ 2 < CC.Reach ^ 2 and valid(ent, now) and AS.hpAbs(ent) <= AS.myDmg(1) and AS.hpAbs(cur) > AS.myDmg(2) then
					local _, _, _, _, _, vx, vz = sampleAt(ent, now)
					if vx * vx + vz * vz < 8 * 8 then
						F.locked = false
						F.pickedAt = now
						return ent
					end
				end
			end
			return cur
		end
	end
	-- оценки всех целей 5 раз в секунду достаточно: каждый кадр это 27 треков с поиском соседей
	if now < F.pickNext and cur then
		return cur
	end
	F.pickNext = now + 0.2
	local best, bs, bm, bc, bmoney, bd
	for ent in tracks do
		if valid(ent, now) and not AS.avoid(ent, mp, now) then
			local v, mode, chance, money, d = AS.worth(ent, mp, now)
			if (not bs or v > bs) and not (mode == "steal" and chance <= 0.05) then -- добить не успеем: не бежать туда вовсе
				best, bs, bm, bc, bmoney, bd = ent, v, mode, chance, money, d
			end
		end
	end
	if cur and best and best ~= cur then
		-- оценки дрожат: меняем цель, только когда новая заметно выгоднее
		local cv = AS.worth(cur, mp, now)
		if bs < cv + mmax(2, mabs(cv) * (now - F.pickedAt < cfg.farm.holdTime and 1 or 0.35)) then
			return cur
		end
	end
	if best ~= F.picked then
		F.picked, F.pickedAt = best, now
		if best then
			emit(1, "pick", { ent = best, mode = bm, v = r2(bs), p = r2(bc), money = mfloor(bmoney), hp = r3(AS.hpAbs(best)), d = r3(bd) })
		end
	end
	return best
end

-- охотника не преследуем: только если он уже под рукой
AS.avoid = function(ent, mp, now)
	local tr = tracks[ent]
	if F.pressed and (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 > 12 * 12 then
		return true
	end
	return AS.isHunter(ent, now) and (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 > (CC.Reach + 4) ^ 2
end

-- где перехватить бегущего: его позиция на сервере сейчас + скорость, время встречи из |r + v*T| = s*T
local function intercept(now, ent, mp)
	local px, _, pz, _, _, vx, vz = sampleAt(ent, now + rtt)
	local rx, rz = px - mp.X, pz - mp.Z
	local sp = AS.mySpeed()
	local a, b, c = vx * vx + vz * vz - sp * sp, 2 * (rx * vx + rz * vz), rx * rx + rz * rz
	local T = 0.8 -- не догоняем: ведём с фиксированным упреждением
	if a < -1 then
		T = mmin((-b - msqrt(b * b - 4 * a * c)) / (2 * a), 0.8)
	end
	return px + vx * T, pz + vz * T, msqrt(vx * vx + vz * vz)
end

-- ---- двери: модели с тегом Door (атрибуты Door = id, Hinge, Way = 0 закрыта, LockedBy). Открытие — тот же пакет, что у R в игре
local function doorLeaf(model)
	local kind = Config.Doors.Kinds[model.Name]
	return kind and model:FindFirstChild(kind.Leaf)
end

-- выбитую дверь (Broken) открыть нельзя: у неё Way остаётся 0 навсегда (бот долбился в дверь 98 каждые 1.2с). Плюс дверь, не
-- открывшуюся после двух попыток, больше не трогаем
local function doorOpenable(model)
	local id = model:GetAttribute("Door")
	return id ~= nil
		and model:GetAttribute("Way") == 0
		and (model:GetAttribute("LockedBy") or 0) == 0
		and (model:GetAttribute("Broken") or 0) == 0
		and (F.doorTries[id] or 0) < 2
		and (F.doorBad[id] or 0) <= clock()
end

local function openDoor(now, mp, model)
	local leaf = doorLeaf(model)
	if not leaf or now - F.doorAt < 1.2 or not doorOpenable(model) then
		return
	end
	local rel = leaf.Position - model:GetAttribute("Hinge")
	local normal = V3(0, 1, 0):Cross(V3(rel.X, 0, rel.Z))
	local side = (mp - leaf.Position):Dot(normal) >= 0 and 1 or -1 -- как DoorController.nearest: створка открывается от нас
	F.doorAt = now
	local id = model:GetAttribute("Door")
	F.doorTries[id] = (F.doorTries[id] or 0) + 1 -- открывшаяся дверь (Way ~= 0) всё равно перестаёт проходить doorOpenable
	task.delay(1, function()
		if model:GetAttribute("Way") ~= 0 then
			F.doorTries[id] = nil
		end
	end)
	Packets.DoorUse:send({ door = id, act = side >= 0 and 0 or 1 })
	emit(1, "farm", { state = "door", door = model:GetAttribute("Door") })
end

local function nearestDoor(mp, radius)
	local best, bd = nil, radius
	for _, model in CollectionService:GetTagged("Door") do
		local leaf = doorLeaf(model)
		if leaf then
			local d = (leaf.Position - mp).Magnitude
			if d < bd and doorOpenable(model) then
				best, bd = model, d
			end
		end
	end
	return best
end

-- проход наружу/внутрь: ближайшая по пути к цели дверь (закрытая незапертая, открытая или выбитая). Идём к ней, открываем и
-- проходим на ТУ сторону; старый код после открытия шёл прямо на цель и упирался в стену рядом с проёмом
AS.doorWay = function(now, mp, goal)
	local d = F.door
	if d then
		local leaf = d.Parent and doorLeaf(d)
		local shut = leaf and d:GetAttribute("Way") == 0 and (d:GetAttribute("Broken") or 0) == 0
		if not leaf or now > F.doorUntil or (shut and now - F.doorAt > 0.6 and not doorOpenable(d)) then
			if leaf then
				F.doorBad[d:GetAttribute("Door")] = now + 30
			end
			F.door = nil
		end
	end
	if not F.door then
		losParams.FilterDescendantsInstances = { Repl.getLocal().model }
		local best, bs, bn
		for _, model in CollectionService:GetTagged("Door") do
			local leaf = doorLeaf(model)
			local id = model:GetAttribute("Door")
			if leaf and id and (F.doorBad[id] or 0) <= now then
				local lp = leaf.Position
				local open = model:GetAttribute("Way") ~= 0 or (model:GetAttribute("Broken") or 0) ~= 0
				local flat = V3(lp.X - mp.X, 0, lp.Z - mp.Z).Magnitude
				if flat < 45 and mabs(lp.Y - mp.Y) < 6 and (open or doorOpenable(model)) then
					local hit = Workspace:Raycast(mp, lp - mp, losParams)
					local sc = flat + (lp - goal).Magnitude + ((hit == nil or hit.Instance:IsDescendantOf(model)) and 0 or 25)
					if not bs or sc < bs then
						local n
						if open then
							n = V3(lp.X - mp.X, 0, lp.Z - mp.Z)
						else
							local rel = lp - model:GetAttribute("Hinge")
							n = V3(0, 1, 0):Cross(V3(rel.X, 0, rel.Z))
							if (mp - lp):Dot(n) > 0 then
								n = -n
							end
						end
						if n.Magnitude > 0.1 then
							best, bs, bn = model, sc, n.Unit
						end
					end
				end
			end
		end
		if not best then
			return false
		end
		F.door, F.doorOut, F.doorUntil, F.doorPass = best, bn, now + 9, false
		emit(1, "farm", { state = "exit", door = best:GetAttribute("Door") })
	end
	local lp = doorLeaf(F.door).Position
	local flat = V3(lp.X - mp.X, 0, lp.Z - mp.Z).Magnitude
	if F.door:GetAttribute("Way") == 0 and flat < Config.Doors.Reach - 1 then
		openDoor(now, mp, F.door)
	end
	if flat < 3.5 then
		F.doorPass, F.doorMid = true, F.doorMid or lp
	end
	if F.doorPass then
		local out = F.doorMid + F.doorOut * 5
		if V3(out.X - mp.X, 0, out.Z - mp.Z).Magnitude < 2 then
			F.doorBad[F.door:GetAttribute("Door")] = now + 12 -- не бегать туда-обратно через одну дверь
			F.door, F.doorMid, F.path, F.pathFail = nil, nil, nil, false
			return true
		end
		drive(now, out.X - mp.X, out.Z - mp.Z, 0)
		return true
	end
	F.doorMid = nil
	losParams.FilterDescendantsInstances = { Repl.getLocal().model, F.door }
	if flat < 10 or not Workspace:Raycast(mp, lp - mp, losParams) then
		steer(now, mp, lp.X - mp.X, lp.Z - mp.Z, 0)
	elseif not AS.followPath(now, mp, lp - F.doorOut * 3) then
		steer(now, mp, lp.X - mp.X, lp.Z - mp.Z, 0)
	end
	return true
end

-- другие враги вплотную, смотрящие на нас; возвращает число и направление ОТ них
local function crowd(now, mp)
	local n, ax, az = 0, 0, 0
	for ent, tr in tracks do
		local dx, dz = mp.X - tr.x[tr.h], mp.Z - tr.z[tr.h]
		local hunter = AS.isHunter(ent, now)
		local r = hunter and cfg.farm.hunterNear or 9
		if (hunter or ent ~= F.target) and dx * dx + dz * dz < r * r and valid(ent, now) then
			local d = msqrt(dx * dx + dz * dz)
			if d > 0.1 and (hunter or (dx * tr.lx[tr.h] + dz * tr.lz[tr.h]) / d > 0.5) then
				n += 1
				ax += dx / d
				az += dz / d
			end
		end
	end
	return n, ax, az
end

-- сколько врагов сейчас заняты нами: недавно попали по нам или стоят вплотную лицом к нам
AS.foes = function(now, mp)
	local n, near, nearD = 0, nil, 1e9 -- сколько их, кто из них ближе всех и на каком расстоянии
	for ent, tr in tracks do
		local dx, dz = mp.X - tr.x[tr.h], mp.Z - tr.z[tr.h]
		local d = msqrt(dx * dx + dz * dz)
		if d < 12 and valid(ent, now) then
			local sw = lastSwing[ent]
			if
				now - (AS.hitMeAt[ent] or -1e9) < 3
				or sw and now - sw.tRecv < 2 and sw.shadows[myId] and d < 9 and d > 0.1 and (dx * tr.lx[tr.h] + dz * tr.lz[tr.h]) / d > 0.6
			then
				n += 1
				if d < nearD then
					near, nearD = ent, d
				end
			end
		end
	end
	return n, near, nearD
end

-- дают ли нам уйти. Не дают: спринт снят, а он вплотную; или бежим уже секунду с лишним, а отрыв не растёт.
-- Тогда отход — это бесплатные удары в спину, надо разворачиваться и драться
AS.noEscape = function(now, chaser, d)
	if not chaser or d > 12 then
		F.gapAt = nil
		return false
	end
	if now < F.trapUntil then
		return true
	end
	local canRun = not Move.noSprint and now - (AS.hurtAt[myId] or -1e9) >= CC.NoSprint
	if not canRun and d < 8 then
		F.trapUntil, F.gapAt = now + 3, nil
		return true
	end
	if not F.fleeSince then
		F.gapAt = nil
	elseif not F.gapAt then
		F.gap, F.gapAt = d, now + 1.2
	elseif now >= F.gapAt then
		local gained = d - F.gap
		F.gap, F.gapAt = d, now + 1.2
		if gained < 2 then
			F.trapUntil, F.gapAt = now + 4, nil
			emit(1, "trapped", { ent = chaser, d = r3(d), gained = r3(gained) })
			return true
		end
	end
	return false
end

local function visible(mp, tp, ent)
	-- за кадр спрашивают до трёх раз с теми же аргументами: луч один
	if F.seenFrame ~= F.frame or F.seenEnt ~= ent then
		losParams.FilterDescendantsInstances = { Repl.getLocal().model, meta[ent].model }
		F.seenFrame, F.seenEnt, F.seen = F.frame, ent, Workspace:Raycast(mp, tp - mp, losParams) == nil
	end
	return F.seen
end

local function computePath(now, from, to)
	F.computing, F.pathAt, F.pathGoal = true, now, to
	task.spawn(function()
		local path = PathfindingService:CreatePath({ AgentRadius = 2, AgentHeight = 5, AgentCanJump = true })
		path:ComputeAsync(from, to)
		F.path = path.Status == Enum.PathStatus.Success and path:GetWaypoints() or nil
		F.pathFail = F.path == nil
		F.wp, F.computing = 2, false
	end)
end

-- заперты ли мы: есть ли путь хоть до одной точки спавна на нашем уровне. nil = ещё считается
AS.trapped = function(now, mp)
	if F.trapAt and now - F.trapAt < 3 and (mp - F.trapPos).Magnitude < 15 then
		return F.trapRes, F.trapGoal
	end
	if F.trapBusy then
		return nil
	end
	local sp = ReplicatedStorage:FindFirstChild("SpawnPoints")
	local first, second, d1, d2 = nil, nil, 1e9, 1e9
	local i = 1
	while sp do
		local at = sp:GetAttribute("P" .. i)
		if at == nil then
			break
		end
		local d = (at - mp).Magnitude
		if d > 45 and mabs(at.Y - mp.Y) < 8 then
			if d < d1 then
				first, second, d1, d2 = at, first, d, d1
			elseif d < d2 then
				second, d2 = at, d
			end
		end
		i += 1
	end
	if not first then
		return nil
	end
	F.trapBusy = true
	task.spawn(function()
		local goal, shut = first, true
		for _, at in { first, second } do
			local path = PathfindingService:CreatePath({ AgentRadius = 2, AgentHeight = 5, AgentCanJump = true })
			path:ComputeAsync(mp, at)
			if path.Status == Enum.PathStatus.Success then
				goal, shut = at, false
				break
			end
		end
		F.trapRes, F.trapGoal, F.trapAt, F.trapPos, F.trapBusy = shut, goal, clock(), mp, false
		if shut then
			emit(1, "farm", { state = "trapped" })
		end
	end)
	return nil
end

-- сейчас нам нельзя бежать (после удара/промаха граба): скорость пешая, лезть тоже не выйдет
AS.mySpeed = function()
	return Move.barSprint() > 0 and Config.Movement.WalkSpeed or cfg.farm.runSpeed
end

-- Родной прыжок: humanoid.Jump в этой игре не работает (JumpPower = 0), а с кулаками в руках MovementController прыжок запрещает
-- (u4.fighting). Берём onJump из апвалью подключения JumpRequest, кулаки убираем и прыгаем на следующих кадрах
local function findJump()
	for _, c in getconnections(game:GetService("UserInputService").JumpRequest) do
		local fn = c.Function
		if fn then
			for _, u in debug.getupvalues(fn) do
				if type(u) == "function" and debug.info(u, "n") == "onJump" then
					return u
				end
			end
		end
	end
	return nil
end

local function jump(now)
	if now < F.jumpAt then
		return
	end
	-- с вынутыми кулаками игра не даёт прыгать, значит прыжок = убрать кулаки. В бою (кто-то в 20 стадах или недавний обмен
	-- ударами) этого не делаем, разве что застряли намертво (пробник: оба снятия кулаков в драке были отсюда)
	local l = Repl.getLocal()
	local mp = l and l.root.Position
	if mp and F.stuck < 4 and Combat.isFighting() then
		for ent, tr in tracks do
			if ent ~= myId and valid(ent, now) then
				local d2 = (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2
				if d2 < 20 * 20 or d2 < 40 * 40 and (now - (AS.hitMeAt[ent] or -1e9) < 6 or now - (AS.hitByMe[ent] or -1e9) < 6) then
					return
				end
			end
		end
	end
	F.jumpAt = now + 1.2
	F.onJump = F.onJump or findJump()
	if not F.onJump then
		return
	end
	if Combat.isFighting() then
		Combat.toggleFists()
	end
	F.equipAt = now + 0.8 -- пока в воздухе, кулаки не берём
	task.delay(0.2, F.onJump)
end

-- идём по точкам пути; true = рулим по пути (прямой курс не нужен)
local function followPath(now, mp, tp)
	if F.computing and now - F.pathAt > 3 then
		F.computing = false -- ComputeAsync не вернулся
	end
	local moved = F.pathGoal and (tp - F.pathGoal).Magnitude or 1e9
	if not F.computing and (not F.path and now - F.pathAt > 0.5 or moved > 8 and now - F.pathAt > 0.7) then
		computePath(now, mp, tp)
	end
	if cfg.farm.doors and now >= (F.doorScan or 0) then
		F.doorScan = now + 0.3 -- маршрут навмеша идёт и сквозь закрытые двери: открываем ту, к которой подошли
		local door = nearestDoor(mp, 5.5)
		if door then
			openDoor(now, mp, door)
		end
	end
	local wps = F.path
	while wps and wps[F.wp] do
		local w = wps[F.wp]
		local dx, dz = w.Position.X - mp.X, w.Position.Z - mp.Z
		local rise = w.Position.Y - (mp.Y - 3)
		if dx * dx + dz * dz > 6 or rise > 2.5 then
			if w.Action == Enum.PathWaypointAction.Jump or rise > 2.5 and dx * dx + dz * dz < 25 then
				jump(now)
			end
			drive(now, dx, dz, 0)
			return true
		end
		F.wp += 1
	end
	if wps then
		F.path = nil -- путь пройден
	end
	return false
end

AS.followPath = followPath
AS.findJump = findJump

-- застревание: ведём, а за 0.8с сместились меньше 1.5 стада. Первое — перестроить путь; повторное — прыжок и шаг вбок
local function watchStuck(now, mp)
	if not F.markPos or now - F.markAt > 1.6 then
		F.markPos, F.markAt = mp, now
		return
	end
	if now - F.markAt < 0.8 then
		return
	end
	local dx, dz = mp.X - F.markPos.X, mp.Z - F.markPos.Z
	if dx * dx + dz * dz < 2.25 then
		local door = cfg.farm.doors and nearestDoor(mp, 8)
		if door then
			openDoor(now, mp, door)
		end
		F.stuck += 1
		if F.target then
			F.stuckOn[F.target] = (F.stuckOn[F.target] or 0) + 1
		end
		F.navUntil = now + 5
		F.path, F.pathAt = nil, 0
		if F.stuck >= 2 then
			jump(now)
			F.side = math.random() < 0.5 and 1 or -1
			F.sideUntil = now + 0.7
		end
		emit(1, "farm", { state = "stuck", n = F.stuck })
	else
		F.stuck = 0
	end
	F.markPos, F.markAt = mp, now
end

-- ---- выход из тупика: внутри зданий PathfindingService отвечает NoPath (интерьера нет в навмеше, двери закрыты). Обходим лучами:
-- 16 направлений, предпочитаем свободные, в сторону цели и туда, где ещё не были (клетки 5x5); низ закрыт, а верх открыт — это
-- окно/перила, прыгаем. Путь пересчитываем, и как только он строится — возвращаемся к нему
local function cellKey(x, z)
	return mfloor(x / 5) * 100000 + mfloor(z / 5)
end

local function freeDist(from, dx, dz)
	local hit = Workspace:Raycast(from, V3(dx * 24, 0, dz * 24), losParams) -- losParams: только коллидящее (декор не стена)
	return hit and hit.Distance or 24
end

local function explore(now, mp, goal)
	if not F.exploring then
		F.exploring, F.exploreStart, F.exploreUntil = true, now, 0
		table.clear(F.visit)
		emit(1, "farm", { state = "explore" })
	end
	local cell = cellKey(mp.X, mp.Z)
	if cell ~= F.cell then
		F.cell = cell
		F.visit[cell] = (F.visit[cell] or 0) + 1
	end
	if now >= F.exploreUntil then
		losParams.FilterDescendantsInstances = { Repl.getLocal().model }
		local gx, gz = goal.X - mp.X, goal.Z - mp.Z
		local gm = mmax(msqrt(gx * gx + gz * gz), 0.1)
		local best, bs, bfree, bjump = nil, -1e9, 0, false
		for i = 0, 15 do
			local a = i * 0.3926991
			local dx, dz = mcos(a), msin(a)
			local low = freeDist(mp - V3(0, 1.8, 0), dx, dz)
			local mid = freeDist(mp + V3(0, 0.5, 0), dx, dz)
			local high = freeDist(mp + V3(0, 2.6, 0), dx, dz)
			local free = mmin(low, mid)
			local window = free < 4 and high > 8 -- проём выше препятствия
			if window then
				free = high
			end
			if free >= 2.5 then
				local probe = mmin(free - 1, 10)
				local seenN = F.visit[cellKey(mp.X + dx * probe, mp.Z + dz * probe)] or 0
				local score = mmin(free, 16) + 6 * (dx * gx + dz * gz) / gm - 7 * seenN - (window and 4 or 0) + math.random()
				if score > bs then
					best, bs, bfree, bjump = a, score, free, window
				end
			end
		end
		if not best then
			best, bfree = math.random() * 6.2831853, 3
		end
		F.exploreX, F.exploreZ = mcos(best), msin(best)
		F.exploreUntil = now + clamp(bfree / 20, 0.25, 0.9)
		if bjump then
			jump(now)
		end
	end
	drive(now, F.exploreX, F.exploreZ, 0)
end

-- подход: видно цель и она на нашем уровне — прямо; иначе (стена, уступ, только что застревали) — по точкам пути
local function approach(now, l, mp, tp, ent)
	watchStuck(now, mp)
	local dx, dz = tp.X - mp.X, tp.Z - mp.Z
	if now < F.sideUntil then
		drive(now, -dz * F.side - dx * 0.3, dx * F.side - dz * 0.3, 0) -- отлипаем: вбок и чуть назад
		return
	end
	local seen = visible(mp, tp, ent)
	-- он над нами и пути нет (или мы после удара и залезть не можем): берём другого, а не топчемся под ним
	if tp.Y - mp.Y > 4 and (F.pathFail and F.pathGoal and (F.pathGoal - tp).Magnitude < 10 or (F.stuckOn[ent] or 0) >= 2 or tp.Y - mp.Y > 6 and Move.barSprint() > 0) then
		AS.giveUp(now, ent, "above", (tp - mp).Magnitude)
		return
	end
	-- пути до цели нет: сначала выясняем, заперты ли МЫ. Если наружу путь есть — недостижима цель (другой этаж, крыша), берём
	-- другую; раньше бот в этом случае по 40с ходил по внутренним дверям здания
	local noPath = F.pathFail and not F.computing and F.pathGoal and (F.pathGoal - tp).Magnitude < 10
	if seen then
		F.door = nil
	elseif F.door or noPath then
		local trapped, out = AS.trapped(now, mp)
		if trapped == false then
			F.door = nil
			if noPath then
				AS.giveUp(now, ent, "noPath", (tp - mp).Magnitude)
				return
			end
		elseif trapped and cfg.farm.doors and AS.doorWay(now, mp, out) then
			return
		end
	end
	if cfg.farm.pathfind and (now < F.navUntil or mabs(tp.Y - mp.Y) > 2 or not seen) then
		if followPath(now, mp, tp) then
			F.exploring = false
			return
		end
		if F.pathFail and not seen then
			explore(now, mp, tp)
			return
		end
	else
		F.path, F.pathFail = nil, false
	end
	F.exploring = false
	local lx, lz, speed = intercept(now, ent, mp)
	steer(now, mp, lx - mp.X, lz - mp.Z, speed > 8 and 0 or 0.5) -- за бегущим без виляний: они съедают скорость
end

-- не приближаемся giveUp секунд (дом без двери, крыша без подъёма, забор) — откладываем цель, берём другую

AS.giveUp = function(now, ent, why, d)
	F.skip[ent] = now + cfg.farm.ignore
	F.prog[ent], F.stuckOn[ent] = nil, nil
	F.path, F.door, F.pathFail = nil, nil, false
	emit(1, "farm", { state = "giveUp", ent = ent, why = why, d = r3(d) })
end

-- прогресс по 3D-дистанции (этаж выше не приближается, даже если по горизонтали рядом). Не сбрасывается сменой состояний: раньше
-- мигание approach/pressure обнуляло счётчик, и бот бесконечно топтался у двери. Сбрасывают: приблизились на 4 стада, мы по нему
-- попали, или он уже вплотную на виду
local function watchChase(now, ent, d3, close, limit)
	local pr = F.prog[ent]
	if not pr or now - pr.seen > 3 then
		pr = { best = d3, at = now, seen = now }
		F.prog[ent] = pr
	end
	pr.seen = now
	if F.exploring and now - F.exploreStart < 45 then
		pr.at = now -- выбираемся из здания: это не вина цели
		F.stuckOn[ent] = nil
	end
	if d3 < pr.best - 4 or close or (AS.hitByMe[ent] or -1e9) > now - 3 then
		pr.best, pr.at = mmin(d3, pr.best), now
		F.stuckOn[ent] = nil
	elseif now - pr.at > limit or (F.stuckOn[ent] or 0) >= 4 then
		AS.giveUp(now, ent, (F.stuckOn[ent] or 0) >= 4 and "stuck" or "noProgress", d3)
	end
end

-- ---- деньги с убитого: сервер шлёт LootOffer{body, amount, secs}; забрать можно в Loot.Reach от тела (кнопка LOOT = RPC Packets.Loot)
local Ragdoll = controller("RagdollController")
AS.isDown = function(model)
	return Ragdoll.isDown(model) -- клиентский claim граба отбрасывает лежачих, а кулдаун уже потрачен
end

AS.onLoot = function(p)
	F.loot[p.body] = { amount = p.amount, till = clock() + p.secs, nextTry = 0, busy = false }
	emit(1, "loot", { state = "offer", body = p.body, amount = p.amount, secs = p.secs })
end

local function bodyPart(id)
	local model = Repl.getModel(id)
	if not model then
		return nil
	end
	return Ragdoll.getBody(model) or model:FindFirstChild("Torso") or model:FindFirstChild("HumanoidRootPart")
end

local function lootTarget(now, mp)
	local best, bd, bpos = nil, nil, nil
	for id, o in F.loot do
		if now >= o.till then
			F.loot[id] = nil
		else
			local part = bodyPart(id)
			if part then
				local d = (part.Position - mp).Magnitude
				if not bd or d < bd then
					best, bd, bpos = id, d, part.Position
				end
			end
		end
	end
	return best, bpos, bd
end

local function takeLoot(now, id)
	local o = F.loot[id]
	if o.busy or now < o.nextTry then
		return
	end
	o.busy = true
	task.spawn(function()
		local ok, got = Packets.Loot:call({ body = id })
		o.busy, o.nextTry = false, clock() + 0.5
		if ok and type(got) == "number" and got >= 1 then
			F.loot[id] = nil
			emit(1, "loot", { state = "taken", body = id, amount = got })
		end
	end)
end

local function lootLeft(now)
	local left = huge
	for _, o in F.loot do
		left = mmin(left, o.till - now)
	end
	return left
end

local function lootStep(now, l, mp)
	if not cfg.farm.loot then
		return false
	end
	local id, pos, d = lootTarget(now, mp)
	if not id then
		return false
	end
	setState("loot")
	AS.farmFace = V3(pos.X - mp.X, 0, pos.Z - mp.Z).Magnitude > 0.5 and V3(pos.X - mp.X, 0, pos.Z - mp.Z).Unit or nil
	if d < Config.Loot.Reach - 1.5 then
		stopMove()
		takeLoot(now, id)
		return true
	end
	watchStuck(now, mp)
	if now < F.sideUntil then
		drive(now, -(pos.Z - mp.Z) * F.side, (pos.X - mp.X) * F.side, 0)
	elseif not (cfg.farm.pathfind and (now < F.navUntil or mabs(pos.Y - mp.Y) > 3) and followPath(now, mp, pos)) then
		if F.pathFail then
			explore(now, mp, pos)
		else
			steer(now, mp, pos.X - mp.X, pos.Z - mp.Z, 0)
		end
	end
	return true
end

-- целей нет (все защищены/в safe zone/не видны репликации): не стоим, обходим точки спавна — там появляются люди
-- дойти до неподвижной точки: двери, путь, выход из тупика
AS.goTo = function(now, mp, goal)
	watchStuck(now, mp)
	if now < F.sideUntil then
		drive(now, -(goal.Z - mp.Z) * F.side, (goal.X - mp.X) * F.side, 0)
		return
	end
	losParams.FilterDescendantsInstances = { Repl.getLocal().model }
	local seen = not Workspace:Raycast(mp, goal - mp, losParams)
	if seen then
		F.door, F.exploring = nil, false
	else
		if F.door and AS.doorWay(now, mp, goal) then
			return
		end
		if cfg.farm.pathfind then
			if followPath(now, mp, goal) then
				return
			end
			if F.pathFail then
				local trapped, out = AS.trapped(now, mp)
				if trapped == false then
					F.roamGoal = nil -- недостижима точка: берём другую
				elseif trapped and cfg.farm.doors and AS.doorWay(now, mp, out) then
					return
				end
				explore(now, mp, goal)
				return
			end
		end
	end
	steer(now, mp, goal.X - mp.X, goal.Z - mp.Z, 0.3)
end

AS.teller = function()
	for _, t in CollectionService:GetTagged("Teller") do
		if t:GetAttribute("Desk") then
			return t
		end
	end
	return nil
end

AS.bankOpen = function()
	for _, b in CollectionService:GetTagged("Bank") do
		return b:GetAttribute("BankOpen") == true
	end
	return false
end

-- данные игрока читаем прямо из его папки: вызов игрового PlayerData.get срезает права потока (дальше Instance недоступен)
AS.data = function(name)
	local folder = LocalPlayer:FindFirstChild(PlayerData.FolderName)
	local v = folder and folder:FindFirstChild(name)
	return v and v.Value
end

-- сколько денег на руках (всё это теряется вместе с телом)
AS.bankSpare = function()
	local c = AS.data("Cash")
	return type(c) == "number" and mfloor(c) or 0
end

-- что сделать у кассира: сдать всё; а если с сейфом уже набирается на ролл и автопокупка включена, оставить/снять ровно на ролл
AS.bankMoveFor = function()
	local cash, saved = AS.bankSpare(), AS.data("Bank")
	local price = cfg.autoBuy.enabled and Config.Rolls.Enabled and Config.Rolls.Cash
	local want = price and type(saved) == "number" and cash + saved >= price and price or 0
	return cash > want and 1 or 0, mfloor(mabs(cash - want))
end

-- драка не закончена: мы недавно били кого-то рядом, или вплотную раненый / тот, кто только что попал по нам
AS.engaged = function(now, mp)
	for ent, tr in tracks do
		local d2 = (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2
		if d2 < 25 * 25 and valid(ent, now) then
			if now - (AS.hitByMe[ent] or -1e9) < 6 or d2 < 14 * 14 and (hpOf(ent) < 0.6 or now - (AS.hitMeAt[ent] or -1e9) < 4) then
				return true
			end
		end
	end
	return false
end

-- Решение «бежим в банк и не передумываем»: прошли полпути, либо оказались рядом с деньгами на руках
AS.bankLock = function(now, mp, hp)
	local teller = cfg.bank.enabled and AS.teller()
	if not (teller and AS.bankOpen() and AS.bankSpare() >= cfg.bank.min) or now < (F.bankAfter or 0) then
		F.bankCommit = nil
		return false
	end
	if F.bankCommit then
		if now - F.bankCommit > 30 then
			F.bankCommit, F.bankTrip, F.bankAfter = nil, nil, now + 30 -- не дошли: не долбимся вечно
			return false
		end
		return true
	end
	local dist = (teller:GetAttribute("Desk") - mp).Magnitude
	local half = F.bankTrip and F.bankFrom and (dist < F.bankFrom * 0.6 or dist < 50)
	local passing = dist < cfg.bank.near and (hp < 0.5 or AS.foes(now, mp) == 0)
	if half or passing then
		F.bankCommit = now
		if not F.bankTrip then
			F.bankTrip, F.bankFrom = now, dist
			emit(1, "bankGo", { why = hp < 0.5 and "lowhp" or "passing", d = r3(dist), spare = AS.bankSpare() })
		end
		return true
	end
	return false
end

-- true = заняты банком (идём или сдаём)
AS.bankStep = function(now, mp)
	local bk = cfg.bank
	if not bk.enabled or now < (F.bankAfter or 0) then
		return false
	end
	if F.pressed and not F.bankCommit then
		F.bankTrip = nil -- по нам бьют в начале пути: поход отменяем целиком, а не ставим на паузу
		return false
	end
	if not F.bankTrip and not F.bankCommit and AS.engaged(now, mp) then
		return false
	end
	local spare = AS.bankSpare()
	local teller = AS.teller()
	if spare < ((F.bankTrip or F.bankCommit) and bk.min or bk.walkMin) or not teller or not AS.bankOpen() then
		F.bankTrip, F.bankCommit = nil, nil
		return false
	end
	local desk = teller:GetAttribute("Desk")
	if not F.bankTrip then
		F.bankTrip, F.bankFrom = now, (desk - mp).Magnitude
	end
	setState("bank")
	AS.farmFace = ag.active and V3(ag.dx, 0, ag.dz) or nil
	if (desk - mp).Magnitude < Config.Bank.Tellers.Reach - 1 then
		stopMove()
		local act, amount = AS.bankMoveFor()
		if amount < 1 then
			F.bankTrip, F.bankCommit, F.bankAfter = nil, nil, now + 60
		elseif not F.banking then
			F.banking = true
			task.spawn(function()
				local ok, code = Packets.BankMove:call({ teller = teller:GetAttribute("Teller"), act = act, amount = amount })
				emit(1, "bank", { act = act, amount = amount, code = ok and code or -1 })
				if ok and code == 0 then
					AS.toast((act == 1 and "Deposited $" or "Withdrew $") .. amount)
				else
					F.bankAfter = clock() + 60
				end
				F.banking, F.bankTrip, F.bankCommit = false, nil, nil
			end)
		end
	elseif now - F.bankTrip > 75 then
		F.bankTrip, F.bankCommit, F.bankAfter = nil, nil, now + 90 -- не дошли: не зацикливаемся
		return false
	else
		AS.goTo(now, mp, desk)
	end
	return true
end

local function roam(now, l, mp)
	local goal = F.roamGoal
	if not goal or now > F.roamUntil or (goal - mp).Magnitude < 6 then
		local sp = ReplicatedStorage:FindFirstChild("SpawnPoints")
		local points = {}
		local i = 1
		while sp do
			local at = sp:GetAttribute("P" .. i)
			if at == nil then
				break
			end
			if (at - mp).Magnitude > 20 then
				points[#points + 1] = at
			end
			i += 1
		end
		if #points == 0 then
			stopMove()
			return
		end
		goal = points[math.random(1, #points)]
		F.roamGoal, F.roamUntil, F.path, F.pathAt = goal, now + 25, nil, 0
		emit(1, "farm", { state = "roam" })
	end
	AS.goTo(now, mp, goal)
end

local function profile(ent)
	local p = F.prof[ent]
	if not p then
		p = { turn = false, noBite = 0 }
		F.prof[ent] = p
	end
	return p
end

local function settle(now)
	for ent, at in F.pend do
		if now - at > 0.8 then
			if F.baitFor[ent] == at then
				-- клюнул на фейк или нет: два раза подряд нет — перестаём фейковать именно этого
				local p, bit = profile(ent), (AS.wObs[ent] or -1) > at
				p.noBite = bit and 0 or p.noBite + 1
				F.baitFor[ent] = nil
				emit(1, "bait", { ent = ent, bit = bit, noBite = p.noBite })
			end
			F.pend[ent] = nil
		end
	end
end

-- отмена нашего фейка; отдельно от farmStep: тот пропускается, пока по нам идут угрозы, а дедлайн отмены жёсткий
AS.baitStep = function(now)
	if not F.cancelAt or now < F.cancelAt then
		return
	end
	F.cancelAt = nil
	local l = Repl.getLocal()
	if not (l and l.root.Parent) then
		return
	end
	-- вбок, а назад только если враг вплотную (отойдём назад — потеряем момент для удара)
	local tr = tracks[F.baitEnt]
	local mp = l.root.Position
	local close = tr and (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 < 9
	if AS.cancelSwing("farm", close and 3 or math.random(1, 2)) and AS.follow then
		AS.follow.ent = F.baitEnt
	end
end

-- он сейчас сам замахивается по нам: не начинаем, защита и контратака сделают своё
local function incoming(ent, now)
	local sw = lastSwing[ent]
	return sw ~= nil and now < sw.tRecv + sw.we[sw.nWin] + 0.05
end

local function open(now, ent, d, n, finishing)
	local p = profile(ent)
	local rate = AS.skillOf(ent)
	local free = not finishing and n == 0 -- на добивании и в толпе только быстрый удар
	-- фейк только лёгким: после тяжёлого игра не даёт бить 1.05с (Heavy.Next), и окно после его weave (0.34..0.7с) уже закрыто;
	-- после M1 следующий claim приходит через ~0.8с от фейка, это как раз наказывает weave, сделанный на 0.1..0.45с
	local turn = p.turn
	p.turn = not turn
	if free and rate and rate >= cfg.farm.dodger and math.random() < 0.35 then
		local ws = AS.myWin(1)
		if ws and backtrackAttack(ent, 1, "farm") then
			AS.spinStart(ent, now, now + ws - 0.04)
			F.pend[ent] = now
			nextCounterAt = now + cfg.counter.minGap
			emit(1, "farmOpen", { ent = ent, how = "spin", rate = r3n(rate), d = r3(d) })
			return
		end
	end
	local bait = free and p.noBite < 2 and now >= nextWeaveAt and canWeaveNow() and (rate and rate >= cfg.farm.dodger or (not rate and turn))
	if bait then
		local ws = AS.myWin(1)
		if not ws then
			return
		end
		local tr = tracks[ent]
		faceTarget(tr.x[tr.h], tr.z[tr.h])
		Combat.punch(1)
		if Combat.ready() then
			return
		end
		AS.scriptUntil = now + ws + 0.4 -- на байт не досылаем "mine"-claim
		F.cancelAt = now + mmax(0.05, ws - cfg.feint.lead - 0.03) -- 0.03 запаса на кадр: дедлайн отмены = ws - lead
		F.baitEnt, F.baitFor[ent], F.pend[ent] = ent, now, now
		nextCounterAt = now + cfg.counter.minGap
		emit(1, "farmOpen", { ent = ent, how = "bait", rate = r3n(rate), d = r3(d) })
	else
		-- тяжёлый открывает только по тому, кто не уворачивается: у него замах вдвое дольше
		local kind = (free and rate and rate < cfg.farm.easy) and 2 or 1
		if backtrackAttack(ent, kind, "farm") then
			p.noBite = mmax(0, p.noBite - 1) -- после пары прямых ударов можно снова пробовать фейк
			F.pend[ent] = now
			nextCounterAt = now + cfg.counter.minGap
			emit(1, "farmOpen", { ent = ent, how = kind == 2 and "heavy" or "m1", rate = r3n(rate), d = r3(d) })
		end
	end
end

-- добивание после граба: тяжёлый с таким расчётом, чтобы claim дошёл, как только жертву снова можно бить
AS.okiStep = function(now)
	local o = AS.oki
	if not o then
		return
	end
	local m = meta[o.ent]
	local hum = m and m.model and m.model:FindFirstChildOfClass("Humanoid")
	if not (cfg.grab.auto and hum and hum.Health > 0 and tracks[o.ent]) or now - o.at > o.down + 1.2 then
		AS.oki = nil
		return
	end
	if o.fired or AS.isFriend(o.ent) then
		return
	end
	local kind = hum.Health <= 11 and 1 or 2
	local ws = AS.myWin(kind)
	if ws and now >= o.at + o.down + 0.02 - rtt - ws and Combat.ready() and Combat.canAct() and not Combat.isStunned() then
		if backtrackAttack(o.ent, kind, "oki") then
			o.fired = true
			emit(1, "oki", { ent = o.ent, kind = kind, hp = r3(hum.Health), after = r3(now - o.at), down = r3(o.down), move = o.info and o.info.grab })
		end
	end
end

-- ---- чужой удар, наш килл. Наши claim'ы целят в голову: урон = базовый * Combat.Head
AS.myDmg = function(kind)
	return (kind == 2 and CC.Heavy.Damage or CC.Light.Damage) * CC.Head
end

AS.hpAbs = function(ent)
	local m = meta[ent]
	local hum = m and m.model and m.model:FindFirstChildOfClass("Humanoid")
	return hum and hum.Health or 0
end

AS.onAllyHit = function(p, now)
	if not cfg.snipe.enabled or p.attacker == myId or p.target == myId then
		return
	end
	-- замах под этот удар уже идёт: claim уходит сразу, не дожидаясь своего времени
	for _, b in pendingBT do
		if b.why == "snipe" and b.ent == p.target then
			b.fireAt = mmax(now, b.minAt)
		end
	end
	local t, me = tracks[p.target], tracks[myId]
	if t and me and (t.x[t.h] - me.x[me.h]) ^ 2 + (t.z[t.h] - me.z[me.h]) ^ 2 < 9 * 9 then
		AS.killNow = { ent = p.target, at = now } -- HP реплицируется следом: проверяем в ближайших кадрах
	end
end

local function canHit()
	return Combat.isFighting() and Combat.ready() and Combat.canAct() and not Combat.isStunned()
end

local function snipeHit(ent, kind, sendIn, how, hp)
	if AS.isFriend(ent) or not backtrackAttack(ent, kind, "snipe", sendIn) then
		return false
	end
	emit(1, "snipe", { ent = ent, how = how, kind = kind, hp = r3(hp) })
	return true
end

AS.snipeStep = function(now)
	if not cfg.snipe.enabled or not myId then
		return
	end
	local me = tracks[myId]
	if not me then
		return
	end
	local mx, mz = me.x[me.h], me.z[me.h]
	local k = AS.killNow
	if k then
		local hp = AS.hpAbs(k.ent)
		if now - k.at > 0.6 or hp <= 0 then
			AS.killNow = nil
		elseif hp <= AS.myDmg(2) and tracks[k.ent] and canHit() then
			if snipeHit(k.ent, hp <= AS.myDmg(1) and 1 or 2, nil, "after", hp) then
				AS.killNow = nil
				return
			end
		end
	end
	-- предикт: кто-то замахнулся на раненого рядом с нами
	for att, sw in lastSwing do
		local at = tracks[att]
		local tHit = sw.tRecv + AS.hitDelay[sw.kind == 2 and 2 or 1]
		if at and att ~= myId and not sw.grab and not sw.sniped and now < tHit then
			local theirs = AS.dmgSeen[att] and AS.dmgSeen[att][sw.kind] or (sw.kind == 2 and CC.Heavy.Damage or CC.Light.Damage)
			for ent, tr in tracks do
				if ent ~= att and ent ~= myId then
					local dx, dz = tr.x[tr.h] - at.x[at.h], tr.z[tr.h] - at.z[at.h]
					local d = msqrt(dx * dx + dz * dz)
					if d > 0.1 and d < 7 and (dx * at.lx[at.h] + dz * at.lz[at.h]) / d > 0.4 and (tr.x[tr.h] - mx) ^ 2 + (tr.z[tr.h] - mz) ^ 2 < 9 * 9 then
						local hp = AS.hpAbs(ent)
						local after = hp - theirs
						-- после его удара нам хватит одного; если хватает уже сейчас — это обычное добивание, не ждём
						if hp > AS.myDmg(1) and after > 0 and after <= AS.myDmg(2) then
							local kind = after <= AS.myDmg(1) and 1 or 2
							local ws, we = AS.myWin(kind)
							if ws and now >= tHit - ws - 0.08 and canHit() then
								if snipeHit(ent, kind, we - 0.02, "predict", hp) then
									sw.sniped = true
									return
								end
							end
						end
					end
				end
			end
		end
	end
end

-- отход: курс от ВСЕХ врагов рядом (ближние и охотники весят больше) туда, где свободно. Пятясь лицом к врагу бежать нельзя
-- (игра снимает спринт при движении назад), поэтому, пока никто не вплотную, разворачиваемся и бежим
-- Куда шагнуть, когда на нас давят. Для 16 курсов прикидываем, где окажемся мы и они через полсекунды, и считаем, у скольких
-- будет чистый удар: хитбокс берёт первое тело на пути, так что выстроенные в линию бьют друг друга. Плюс уводим по кругу
-- (направление кручения меняется случайно) и чуть шумим, чтобы нас нельзя было предугадать
AS.kite = function(now, l, mp, foes, speed)
	local T = 0.5
	local cx, cz = 0, 0
	for _, f in foes do
		cx += f.x - mp.X
		cz += f.z - mp.Z
	end
	local cm = msqrt(cx * cx + cz * cz)
	if cm > 0.001 then
		cx, cz = cx / cm, cz / cm
	end
	if now >= (F.orbitAt or 0) then
		F.orbit, F.orbitAt = math.random() < 0.5 and 1 or -1, now + 1.5 + math.random() * 2
	end
	local tx, tz = -cz * F.orbit, cx * F.orbit
	losParams.FilterDescendantsInstances = { l.model }
	local best, bs
	for i = 0, 15 do
		local a = i * 0.3926991
		local dx, dz = mcos(a), msin(a)
		if pathOk(mp.X, mp.Y, mp.Z, dx, dz) then
			local free = freeDist(mp, dx, dz)
			local reach = mmin(speed * T, free)
			local mx, mz = mp.X + dx * reach, mp.Z + dz * reach
			for _, f in foes do
				local ex, ez = mx - f.x, mz - f.z
				local d = msqrt(ex * ex + ez * ez)
				local go = mmin(f.v * T, mmax(0, d - 2.5))
				f.px, f.pz = f.x + (d > 0.1 and ex / d * go or 0), f.z + (d > 0.1 and ez / d * go or 0)
			end
			local sc = free / 24 * 0.6 + 0.3 * (dx * tx + dz * tz) + (math.random() - 0.5) * 0.15
			if F.fleeX then
				sc += 0.3 * (dx * F.fleeX + dz * F.fleeZ)
			end
			for _, f in foes do
				local ex, ez = mx - f.px, mz - f.pz
				local d = msqrt(ex * ex + ez * ez)
				local open = 1
				if d > 0.1 then
					local ux, uz = ex / d, ez / d
					for _, g in foes do
						local gx, gz = g.px - f.px, g.pz - f.pz
						local along = gx * ux + gz * uz
						if g ~= f and along > 0.5 and along < d - 1 and mabs(gx * uz - gz * ux) < 1.8 then
							-- у своей банды friendly fire может быть выключен: тогда удар проходит сквозь своих
							open = mmin(open, f.gang ~= 0 and f.gang == g.gang and 0.8 or 0.25)
						end
					end
				end
				sc -= f.w * open / (1 + (d / 6) ^ 2)
			end
			if not bs or sc > bs then
				best, bs = a, sc
			end
		end
	end
	return best
end

AS.retreat = function(now, l, mp, face)
	local foes, near, nx, nz = {}, 1e9, 0, 0
	for ent, tr in tracks do
		if ent ~= myId and valid(ent, now) then
			local dx, dz = tr.x[tr.h] - mp.X, tr.z[tr.h] - mp.Z
			local d = msqrt(dx * dx + dz * dz)
			if d < 35 and d > 0.1 then
				local _, _, _, _, _, vx, vz = sampleAt(ent, now)
				foes[#foes + 1] = { x = tr.x[tr.h], z = tr.z[tr.h], v = clamp(msqrt(vx * vx + vz * vz), 10, 25), w = AS.isHunter(ent, now) and 2 or 1, gang = AS.gangOf(ent) }
				if d < near then
					near, nx, nz = d, dx / d, dz / d
				end
			end
		end
	end
	if near > 1e8 then
		stopMove()
		return
	end
	local canRun = not Move.noSprint and now - (AS.hurtAt[myId] or -1e9) >= CC.NoSprint
	if now >= (F.fleeUntil or 0) or not pathOk(mp.X, mp.Y, mp.Z, F.fleeX, F.fleeZ) then
		local best = AS.kite(now, l, mp, foes, canRun and cfg.farm.runSpeed or Config.Movement.WalkSpeed)
		if not best then
			F.fleeUntil = 0
			stopMove()
			return
		end
		F.fleeX, F.fleeZ, F.fleeUntil = mcos(best), msin(best), now + 0.25
	end
	drive(now, F.fleeX, F.fleeZ, near < 9 and 1 or 0)
	-- спринт есть: смотрим, куда бежим; после пропущенного удара игра его не даёт — смотрим на ближнего (видно замахи, можно отвечать)
	AS.farmFace = face or canRun and V3(F.fleeX, 0, F.fleeZ) or V3(nx, 0, nz)
end

local function respawn(now)
	if not cfg.farm.respawn then
		return
	end
	F.deadAt = F.deadAt or now
	if F.spawned or now - F.deadAt < cfg.farm.respawnDelay then
		return
	end
	F.spawned = true
	-- где дерутся не охотники (ReplicatedStorage.SpawnPoints: атрибуты P1..Pn, как в DeathController); с деньгами — у банка
	local sp = ReplicatedStorage:FindFirstChild("SpawnPoints")
	local teller = cfg.bank.enabled and AS.bankSpare() >= cfg.bank.min and AS.bankOpen() and AS.teller()
	local desk = teller and teller:GetAttribute("Desk")
	local best, bs, bn, bh, at
	local i = 1
	while sp do
		local pos = sp:GetAttribute("P" .. i)
		if pos == nil then
			break
		end
		local n, hunters = 0, 0
		for ent, tr in tracks do
			if ent ~= myId and tr.seen > now - 3 and (tr.x[tr.h] - pos.X) ^ 2 + (tr.z[tr.h] - pos.Z) ^ 2 < 80 * 80 then
				if AS.isHunter(ent, now) then
					hunters += 1
				elseif not AS.isFriend(ent) then
					n += fighting(ent, now) and 1 or 0.4
				end
			end
		end
		local sc = desk and -(pos - desk).Magnitude or n - 10 * hunters
		if not bs or sc > bs then
			best, bs, bn, bh, at = i, sc, n, hunters, pos
		end
		i += 1
	end
	if best then
		Packets.SpawnAt:send({ at = best })
		F.spawnAt, F.bankTrip = at, desk and now or nil
		emit(1, "farm", { state = "spawn", point = best, near = bn, hunters = bh, bank = desk ~= nil })
	end
end


AS.farmStep = function(now)
	local l = Repl.getLocal()
	local hum = l and l.humanoid
	if not (hum and hum.Health > 0 and l.root.Parent) then
		stopMove()
		F.cancelAt = nil
		setState("dead")
		AS.fleeing, F.bankCommit = false, nil
		respawn(now)
		return
	end
	F.deadAt, F.spawned = nil, false
	F.frame += 1
	AS.fleeing = false
	settle(now)
	if userMoving() or not myId then
		stopMove()
		setState("paused")
		AS.farmFace = nil
		return
	end
	local mp = l.root.Position
	if F.spawnAt then
		-- проверка, что сервер взял нашу точку, а не свою
		emit(1, "farm", { state = "spawned", off = r3((mp - F.spawnAt).Magnitude) })
		F.spawnAt = nil
	end
	AS.huntersUpdate(now)
	-- «прижаты»: кто-то вплотную попадал по нам только что
	-- вход с 10 стадов, выход с 16: на одной границе банк и отход менялись каждые пару кадров
	local near = F.pressed and 16 or 10
	F.pressed = false
	for ent, at in AS.hitMeAt do
		local tr = tracks[ent]
		if now - at < 2.5 and tr and (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 < near * near then
			F.pressed = true
			break
		end
	end
	-- кулаки держим всегда, кроме окна прыжка (jump ставит equipAt): экипировка «когда враг уже рядом» опаздывала
	if not Combat.isFighting() and now >= F.equipAt and not LocalPlayer.Character:HasTag(Config.SafeZones.Tag) then
		F.equipAt = now + 0.5
		Combat.toggleFists()
	end
	local best = pick(now, mp)
	-- раненая цель: давим плотнее и без пауз; по пути в банк сворачиваем только на ту, что под боком
	local fin = best and (hpOf(best) or 1) <= cfg.farm.finishHp and best or nil
	if fin and F.bankTrip and (tracks[fin].x[tracks[fin].h] - mp.X) ^ 2 + (tracks[fin].z[tracks[fin].h] - mp.Z) ^ 2 > cfg.bank.detour ^ 2 then
		fin = nil
	end
	AS.finishEnt = fin
	-- раненый уже под рукой: сначала удар-два по нему, деньги лежат ещё несколько секунд
	local atHand = fin and (tracks[fin].x[tracks[fin].h] - mp.X) ^ 2 + (tracks[fin].z[tracks[fin].h] - mp.Z) ^ 2 <= (CC.Reach + 1) ^ 2
	if AS.bankLock(now, mp, hum.Health / hum.MaxHealth) then
		AS.fleeing = true -- бежим и не бьём: удар снимает спринт
		F.target = nil
		if AS.bankStep(now, mp) then
			return
		end
		AS.fleeing = false
	end
	if not (atHand and lootLeft(now) > 3) and lootStep(now, l, mp) then
		return -- деньги в приоритете: быстро забрали и дальше драться (додж и контратаки работают параллельно)
	end
	-- только что грабнули: стоим над ним и ждём, не отвлекаясь на деньги и других (если рядом не бьют нас)
	local oki = not F.pressed and AS.oki and tracks[AS.oki.ent]
	if oki then
		local dx, dz = oki.x[oki.h] - mp.X, oki.z[oki.h] - mp.Z
		local d = msqrt(dx * dx + dz * dz)
		F.target = AS.oki.ent
		AS.target, AS.targetAt = F.target, now
		setState("oki", F.target)
		AS.farmFace = d > 0.3 and V3(dx / d, 0, dz / d) or AS.farmFace
		if d > 3.5 then
			steer(now, mp, dx, dz, 0)
		else
			stopMove()
		end
		return
	end
	-- раненый, которому нашего удара ещё мало, а рядом его бьёт кто-то другой: ждём в досягаемости, не тратим замах на других
	local prey, preyD = nil, 14 * 14
	if cfg.snipe.enabled then
		local need = AS.myDmg(2)
		for ent, tr in tracks do
			local d2 = (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2
			if d2 < preyD and (F.preySkip[ent] or 0) < now and valid(ent, now) then
				local hp = AS.hpAbs(ent)
				if hp > need and hp <= need + cfg.snipe.spare then
					for other, o in tracks do
						if other ~= ent and other ~= myId and now - (AS.foughtAt[other] or -1e9) < 2 and (o.x[o.h] - tr.x[tr.h]) ^ 2 + (o.z[o.h] - tr.z[tr.h]) ^ 2 < 7 * 7 then
							prey, preyD = ent, d2
							break
						end
					end
				end
			end
		end
	end
	if prey and F.pressed and preyD > CC.Reach ^ 2 then
		prey = nil -- нас бьют, а жертва не под рукой: сначала отбиваемся
	elseif prey and F.bankTrip and preyD > cfg.bank.detour ^ 2 then
		prey = nil
	end
	if prey and (F.low or AS.foes(now, mp) >= 2 or F.locked and prey ~= F.target) then
		prey = nil -- мало HP или их двое: не стоим караулить
	end
	if prey then
		if F.prey ~= prey then
			F.prey, F.preyAt = prey, now
		elseif now - F.preyAt > cfg.snipe.maxWait then
			F.preySkip[prey], F.prey = now + 15, nil
			prey = nil
		end
	else
		F.prey = nil
	end
	if prey then
		local tr = tracks[prey]
		local dx, dz = tr.x[tr.h] - mp.X, tr.z[tr.h] - mp.Z
		local d = msqrt(dx * dx + dz * dz)
		F.target = prey
		AS.target, AS.targetAt = prey, now
		setState("wait", prey)
		if d > 0.3 then
			AS.farmFace = V3(dx / d, 0, dz / d)
		end
		if d > cfg.snipe.hold + 0.5 then
			steer(now, mp, dx, dz, 0)
		elseif d < cfg.snipe.hold - 1.5 then
			steer(now, mp, -dx, -dz, 0)
		else
			stopMove()
		end
		return
	end
	if not fin and AS.bankStep(now, mp) then
		F.target = nil
		return
	end
	local ent = best
	-- counterConsider уже нашёл окно у конкретного врага: идём к нему
	if not fin and not F.locked and now < AS.pinUntil and AS.pinEnt and AS.pinEnt ~= ent and valid(AS.pinEnt, now) and not AS.avoid(AS.pinEnt, mp, now) and (not ent or AS.worth(AS.pinEnt, mp, now) >= AS.worth(ent, mp, now)) then
		ent = AS.pinEnt -- окно у него, и он не заметно здоровее выбранной цели
	end
	local myHp = hum.Health / hum.MaxHealth
	if myHp < cfg.farm.retreatHp then
		F.low = true
	elseif myHp > cfg.farm.retreatHp + 0.1 then
		F.low = false
	end
	local foes, chaser, chaserD = AS.foes(now, mp)
	-- догнал один: убегать уже незачем (спиной только получаем бесплатные удары) — разворачиваемся на него.
	-- Вход с 8 стадов, выход с 12, чтобы на границе не метаться
	F.stand = F.low and foes == 1 and chaserD < (F.stand and 12 or 8)
	local trapped = AS.noEscape(now, chaser, chaserD)
	F.brawl = trapped and foes >= 2 -- толпа не отпускает: крутим их и бьём
	if (F.stand or trapped) and chaser and not fin then
		ent = chaser
	end
	F.target = ent
	if not ent then
		AS.farmFace = ag.active and V3(ag.dx, 0, ag.dz) or nil
		setState("idle")
		roam(now, l, mp)
		return
	end
	AS.target, AS.targetAt = ent, now -- TargetESP показывает цель фарма
	-- всю дистанционную логику считаем от позиции цели на сервере, а не от той, что пришла снапшотом с опозданием
	local px, py, pz, _, _, tvx, tvz = sampleAt(ent, now + rtt)
	local tp = V3(px, py, pz)
	local dx, dz = tp.X - mp.X, tp.Z - mp.Z
	local d = msqrt(dx * dx + dz * dz)
	local tspd = msqrt(tvx * tvx + tvz * tvz)

	local n = crowd(now, mp)
	-- добивание одним тяжёлым вплотную не бросаем: это деньги сразу
	local finishNow = fin and d < 8 and AS.hpAbs(fin) <= AS.myDmg(2) and myHp > 0.12
	local outnumbered = foes >= cfg.farm.foes or foes == 2 and myHp < cfg.farm.pairHp
	-- мало HP: уходим от того, кто на нас или уже под боком; от далёкой цели «отходить» незачем
	local weak = F.low and (foes == 1 or d < 12) and (hpOf(ent) or 1) > myHp + 0.05
	if outnumbered or weak then
		F.fleeWant = now
		F.fleeSince = F.fleeSince or now
	elseif F.fleeSince and now - F.fleeWant > 0.8 and now - F.fleeSince > 1 then
		F.fleeSince = nil
	end
	if F.fleeSince and not trapped and not finishNow and not (F.stand and not outnumbered) then
		AS.fleeing = true -- пока уходим, сами не атакуем: удар снимает спринт и тянет обратно
		setState(outnumbered and "crowd" or "retreat", ent)
		AS.retreat(now, l, mp)
		return
	end

	if F.brawl and d < 14 and visible(mp, tp, ent) then
		-- ходим по кругу так, чтобы они перекрывали друг друга, смотрим на ближнего и бьём, когда он в досягаемости
		setState("brawl", ent)
		AS.retreat(now, l, mp, V3(dx / mmax(d, 0.1), 0, dz / mmax(d, 0.1)))
		if d <= CC.Reach and not F.cancelAt and not AS.follow and now >= nextCounterAt and Combat.ready() and Combat.canAct() and not Combat.isStunned() and not incoming(ent, now) and not F.pend[ent] then
			open(now, ent, d, mmax(n, 1), fin ~= nil)
		end
		return
	end

	local d3 = (tp - mp).Magnitude
	local engage = fin and cfg.farm.engage - 1 or cfg.farm.engage
	watchChase(now, ent, d3, d <= engage + 1 and mabs(tp.Y - mp.Y) < 3 and visible(mp, tp, ent), fin and cfg.farm.finishGiveUp or cfg.farm.giveUp)
	if (F.skip[ent] or 0) > now then
		stopMove()
		return
	end

	-- гистерезис: на границе дистанции состояние иначе дребезжит approach/pressure каждые пару кадров
	if d > engage + (F.approaching and 1.2 or 2.5) or mabs(tp.Y - mp.Y) > 4 or not visible(mp, tp, ent) then
		F.approaching = true
		F.inRange = nil
		setState("approach", ent)
		approach(now, l, mp, tp, ent)
		-- в дороге смотрим туда, куда идём; вблизи и на виду — уже на цель
		if d < 14 and visible(mp, tp, ent) then
			AS.farmFace = V3(dx / mmax(d, 0.1), 0, dz / mmax(d, 0.1))
		elseif ag.active then
			AS.farmFace = V3(ag.dx, 0, ag.dz)
		end
		return
	end

	-- давление: держим engage и кружим; чем дальше от engage, тем сильнее радиальная составляющая
	F.approaching = false
	setState("pressure", ent)
	if d > 0.1 then
		-- лёгкое "дыхание" прицела, чтобы не держать цель идеально по центру
		local ang = matan2(dx, dz) + 0.07 * msin(now * 2.3) + 0.04 * msin(now * 5.1)
		AS.farmFace = V3(msin(ang), 0, mcos(ang))
	end
	if now >= F.strafeAt then
		F.strafe = -F.strafe
		F.strafeAt = now + 0.5 + math.random() * 0.9
	end
	if d > 0.1 then
		local ux, uz = dx / d, dz / d
		local radial = clamp((d - engage) * 0.8, -1, 1)
		local side = tspd > 8 and 0 or F.strafe * (fin and 0.6 or 1) * (1 - mabs(radial) * 0.6)
		local run = cfg.farm.runSpeed
		steer(now, mp, ux * radial - uz * side + tvx / run, uz * radial + ux * side + tvz / run, (fin or tspd > 8) and 0 or 0.6)
	end

	if d > CC.Reach + 0.5 then
		F.inRange = nil
		return
	end
	F.inRange = F.inRange or now
	if
		now - F.inRange >= ((fin or tspd > 8) and 0 or cfg.farm.openDelay) -- у бегущего/раненого окно не ждём
		and not F.cancelAt
		and not AS.follow
		and now >= nextCounterAt
		and Combat.ready()
		and Combat.canAct()
		and not Combat.isStunned()
		and not incoming(ent, now)
		and not F.pend[ent]
	then
		open(now, ent, d, n, fin ~= nil)
	end
end

AS.farmSet = function(on)
	AS.farmOn = on
	AS.fleeing = false
	F.bankTrip, F.spawnAt = nil, nil
	AS.finishEnt = nil
	AS.farmFace, AS.faceCur = nil, nil
	if AS.facing then
		Move.face(nil)
		AS.facing = false
	end
	F.door, F.pathFail = nil, false
	table.clear(F.skip)
	table.clear(F.prog)
	table.clear(F.stuckOn)
	table.clear(F.doorTries)
	F.exploring = false
	F.picked, F.bankCommit, F.trapUntil = nil, nil, 0
	F.target, F.cancelAt, F.inRange, F.low, F.deadAt, F.spawned, F.path = nil, nil, nil, false, nil, false, nil
	F.fleeSince, F.fleeX, F.fleeZ, F.fleeUntil = nil, nil, nil, 0
	F.markPos, F.stuck, F.navUntil, F.sideUntil, F.pathGoal = nil, 0, 0, 0, nil
	table.clear(F.pend)
	stopMove()
	setState(on and "on" or "off")
end
end)()

-- ============================================================ панель статистики (Instance в gethui; F4 прячет; таскается за шапку)
-- Фон = сам заработок: кривая денег за сессию ползёт влево, поверх цифры-одометр. Счётчики живут в getgenv и переживают перезагрузку.
;(function()
local UIS = game:GetService("UserInputService")
local S = ENV.__AD_session
if not S then
	S = { start = os.time(), earned = 0, kills = 0, deaths = 0, rolls = 0, hits = 0, slips = 0, farm = 0, curve = { 0 } }
	ENV.__AD_session = S
end
AS.session = S

local W, H, GH = 312, 172, 88
local BUCKET, COLS = 5, 48
local BG, MINT, INK, STEEL, AMBER = Color3.fromRGB(10, 14, 18), Color3.fromRGB(92, 255, 192), Color3.fromRGB(234, 248, 242), Color3.fromRGB(126, 146, 162), Color3.fromRGB(255, 198, 96)

local function mk(class, props, parent)
	local o = Instance.new(class)
	for k, v in props do
		o[k] = v
	end
	o.Parent = parent
	return o
end
local function box(props, parent)
	props.BorderSizePixel = 0
	return mk("Frame", props, parent)
end
local function text(parent, x, y, w, h, size, color, font, align)
	return mk("TextLabel", {
		BackgroundTransparency = 1, Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, h), Font = font or Enum.Font.GothamMedium,
		TextSize = size, TextColor3 = color, TextXAlignment = align or Enum.TextXAlignment.Left, Text = "", ZIndex = 5,
	}, parent)
end
local function round(o, r)
	mk("UICorner", { CornerRadius = UDim.new(0, r) }, o)
end

local gui = mk("ScreenGui", { Name = "ad_panel", ResetOnSpawn = false, IgnoreGuiInset = true, ZIndexBehavior = Enum.ZIndexBehavior.Sibling, DisplayOrder = 40 }, gethui())
local card = box({ Size = UDim2.fromOffset(W, H), Position = UDim2.new(1, 20, 1, -H - 24), BackgroundColor3 = BG, BackgroundTransparency = 0.08, ClipsDescendants = true, Active = true }, gui)
round(card, 12)
mk("UIGradient", { Rotation = 115, Color = ColorSequence.new(Color3.fromRGB(255, 255, 255), Color3.fromRGB(150, 170, 190)) }, card)
-- обводка с бегущим бликом
local stroke = mk("UIStroke", { Thickness = 1.2, Color = Color3.new(1, 1, 1), ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, card)
local rim = mk("UIGradient", {
	Color = ColorSequence.new({ ColorSequenceKeypoint.new(0, MINT), ColorSequenceKeypoint.new(0.5, Color3.fromRGB(40, 60, 70)), ColorSequenceKeypoint.new(1, MINT) }),
}, stroke)

-- фон: кривая заработка. Столбики стоят в одном контейнере, прокрутка = один сдвиг контейнера
local graph = box({ Position = UDim2.fromOffset(0, H - GH), Size = UDim2.fromOffset(W, GH), BackgroundTransparency = 1, ClipsDescendants = true, ZIndex = 1 }, card)
local lane = box({ Size = UDim2.fromOffset(W, GH), BackgroundTransparency = 1 }, graph)
local colW = W / (COLS - 1)
local cols = table.create(COLS)
local fadeDown = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0.66), NumberSequenceKeypoint.new(1, 0.97) })
for i = 1, COLS do
	local c = box({ AnchorPoint = Vector2.new(0, 1), Position = UDim2.fromOffset((i - 1) * colW, GH), Size = UDim2.fromOffset(math.ceil(colW), 3), BackgroundColor3 = MINT, ZIndex = 1 }, lane)
	mk("UIGradient", { Rotation = 90, Transparency = fadeDown }, c)
	local cap = box({ Size = UDim2.new(1, 0, 0, 2), BackgroundColor3 = MINT, BackgroundTransparency = 0.66, ZIndex = 2 }, c)
	cols[i] = { f = c, cap = cap, h = 3, shown = 3 }
end
-- медленные искры вверх (три «глубины»)
local sparks = table.create(16)
for i = 1, 16 do
	local depth = 1 + i % 3
	local f = box({ AnchorPoint = Vector2.new(0.5, 0.5), Size = UDim2.fromOffset(1 + depth, 1 + depth), Rotation = 45, BackgroundColor3 = MINT, BackgroundTransparency = 0.9 - depth * 0.12, ZIndex = 3 }, card)
	sparks[i] = { f = f, x = math.random() * W, y = math.random() * H, v = 5 + depth * 6 + math.random() * 4, ph = math.random() * 6.28, depth = depth }
end

local head = box({ Size = UDim2.new(1, 0, 0, 30), BackgroundTransparency = 1, Active = true, ZIndex = 4 }, card)
local dot = box({ AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(17, 17), Size = UDim2.fromOffset(7, 7), Rotation = 45, BackgroundColor3 = MINT, ZIndex = 5 }, card)
text(card, 28, 9, 90, 16, 13, INK, Enum.Font.GothamBold).Text = "Stats"

-- одометр: каждый разряд — своя лента 0..9,0 в окне-клипе, крутится только вверх
local DH, DW, SLOTS = 34, 19, 7
local sign = text(card, 8, 34, 26, DH, 24, MINT, Enum.Font.GothamBold, Enum.TextXAlignment.Right)
sign.Text = "$"
local digits = table.create(SLOTS)
for i = 1, SLOTS do
	local clip = box({ Size = UDim2.fromOffset(DW, DH), BackgroundTransparency = 1, ClipsDescendants = true, ZIndex = 5 }, card)
	local strip = box({ Size = UDim2.fromOffset(DW, DH * 11), BackgroundTransparency = 1, ZIndex = 5 }, clip)
	for n = 0, 10 do
		text(strip, 0, n * DH, DW, DH, 30, INK, Enum.Font.GothamBold, Enum.TextXAlignment.Center).Text = tostring(n % 10)
	end
	digits[i] = { clip = clip, strip = strip, pos = 0, vel = 0, goal = 0 }
end
local caption = text(card, 15, 68, 190, 14, 11, STEEL)
caption.Text = "net this session"
local safe = text(card, W - 164, 73, 150, 14, 11, MINT, Enum.Font.GothamBold, Enum.TextXAlignment.Right)
local rate = text(card, W - 114, 44, 100, 14, 12, MINT, Enum.Font.GothamBold, Enum.TextXAlignment.Right)
local rateCap = text(card, W - 114, 58, 100, 12, 10, STEEL, Enum.Font.GothamMedium, Enum.TextXAlignment.Right)
rateCap.Text = "per hour"

local cells = {}
for i, name in { "KILLS", "DEATHS", "ACCURACY", "ROLLS" } do
	local cw = (W - 24) / 4
	local host = box({ Position = UDim2.fromOffset(12 + (i - 1) * cw, 92), Size = UDim2.fromOffset(cw - 6, 46), BackgroundColor3 = Color3.fromRGB(18, 26, 33), BackgroundTransparency = 0.25, ClipsDescendants = true, ZIndex = 4 }, card)
	round(host, 7)
	local v = text(host, 0, 5, cw - 6, 22, 19, INK, Enum.Font.GothamBold, Enum.TextXAlignment.Center)
	text(host, 0, 28, cw - 6, 12, 9, STEEL, Enum.Font.GothamMedium, Enum.TextXAlignment.Center).Text = name
	cells[i] = { host = host, v = v, last = nil, pop = 0 }
end
local foot = text(card, 14, H - 26, W - 28, 14, 11, INK)
foot.TextStrokeTransparency, foot.TextStrokeColor3 = 0.4, BG

local fx = {} -- живые эффекты: всплывающие суммы и круги
local function floatText(str, color)
	local l = text(card, 14, 30, 140, 16, 14, color, Enum.Font.GothamBold)
	l.Text, l.ZIndex = str, 8
	fx[#fx + 1] = { o = l, t = 0, life = 1.2, kind = "float", x = 40 + math.min(150, #str * 12) }
end
local function ripple(cell, color)
	local c = box({ AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5), Size = UDim2.fromOffset(8, 8), BackgroundColor3 = color, BackgroundTransparency = 0.55, ZIndex = 4 }, cell.host)
	round(c, 100)
	fx[#fx + 1] = { o = c, t = 0, life = 0.55, kind = "ripple" }
	cell.pop = 1
end

local shownValue = -1
local function setNumber(v)
	v = math.floor(math.max(v, 0))
	if v == shownValue then
		return
	end
	shownValue = v
	local len = math.min(#tostring(v), SLOTS)
	local x = 36
	for i = 1, SLOTS do
		local d = digits[i]
		local place = len - i -- i = 1: старший разряд
		d.clip.Visible = place >= 0
		if place >= 0 then
			d.clip.Position = UDim2.fromOffset(x, 34)
			x += DW + (place > 0 and place % 3 == 0 and 7 or 0)
			local digit = math.floor(v / 10 ^ place) % 10
			d.goal += (digit - d.goal) % 10
		end
	end
end

local function clockText(sec)
	sec = math.floor(sec)
	if sec >= 3600 then
		return string.format("%d:%02d:%02d", sec // 3600, sec // 60 % 60, sec % 60)
	end
	return string.format("%d:%02d", sec // 60, sec % 60)
end

S.lost = S.lost or 0 -- сессия могла начаться до того, как потери стали считаться
local prevCash, prevKills, wasAlive = nil, nil, true
local nextPoll, nextBucket, bucketAt = 0, os.clock() + BUCKET, os.clock()
local slide, slideVel = 0, 0 -- позиция после перетаскивания лежит в S.pos
local owed = 0

local function poll()
	local ls = LocalPlayer:FindFirstChild("leaderstats")
	local kills = ls and ls:FindFirstChild("Kills")
	-- заработок по сумме «на руках + сейф»: вклад и снятие денег не доход. Убыль = потеря, если рядом по времени смерть
	-- (ролл за Rolls.Cash — покупка, не потеря)
	local cash, saved = AS.data("Cash"), AS.data("Bank")
	if type(cash) == "number" and type(saved) == "number" then
		local total = cash + saved
		if not AS.farmOn then
			S.pending = nil -- ручная игра в стату фарма не идёт
		elseif prevCash and total > prevCash then
			S.earned += total - prevCash
			floatText("+$" .. math.floor(total - prevCash), MINT)
		elseif prevCash and total < prevCash and prevCash - total ~= Config.Rolls.Cash then
			local drop = prevCash - total
			if os.clock() - (S.deathAt or -1e9) < 10 then
				S.lost += drop
				floatText("-$" .. math.floor(drop), AMBER)
			else
				S.pending, S.pendingAt = drop, os.clock() -- деньги списались раньше, чем мы увидели смерть
			end
		end
		prevCash = total
		local digitsText = tostring(math.floor(saved)):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
		safe.Text = "safe $" .. digitsText
	end
	if kills then
		if prevKills and kills.Value > prevKills and AS.farmOn then
			S.kills += kills.Value - prevKills
			ripple(cells[1], MINT)
		end
		prevKills = kills.Value
	end
	local l = Repl.getLocal()
	local alive = l ~= nil and l.humanoid ~= nil and l.humanoid.Health > 0
	if wasAlive and not alive then
		S.deaths += 1
		S.deathAt = os.clock()
		if S.pending and os.clock() - S.pendingAt < 3 then
			S.lost += S.pending
			floatText("-$" .. math.floor(S.pending), AMBER)
		end
		S.pending = nil
		ripple(cells[2], AMBER)
	end
	wasAlive = alive

	local net = S.earned - S.lost
	sign.Text = net < 0 and "-$" or "$"
	setNumber(math.abs(net))
	rate.Text = (net < 0 and "-$" or "$") .. math.floor(math.abs(net) / math.max(S.farm, 60) * 3600)
	caption.Text = "net · +$" .. math.floor(S.earned) .. "  -$" .. math.floor(S.lost)
	local total = S.hits + S.slips
	local values = { S.kills, S.deaths, total > 0 and math.floor(S.hits / total * 100 + 0.5) .. "%" or "—", S.rolls }
	for i, c in cells do
		if c.last ~= values[i] then
			if c.last ~= nil and i == 4 then
				ripple(c, AMBER)
			end
			c.last = values[i]
			c.v.Text = tostring(values[i])
		end
	end
	foot.Text = "played " .. clockText(os.time() - S.start) .. "   ·   farming " .. clockText(S.farm)
end

local function frame(dt)
	local now = os.clock()
	if AS.farmOn then
		S.farm += dt
	end
	owed += dt
	if owed < 1 / 61 then
		return -- на 100+ fps анимации панели чаще 60 раз в секунду не нужны
	end
	dt, owed = math.min(owed, 0.1), 0
	if now >= nextBucket then
		nextBucket, bucketAt = now + BUCKET, now
		S.curve[#S.curve + 1] = S.earned
		if #S.curve > COLS then
			table.remove(S.curve, 1)
		end
	end
	-- выезд/уезд панели
	local goal = cfg.panel and AS.farmOn and 1 or 0 -- панель — стата фарма: выключен фарм, уезжает
	slideVel += ((goal - slide) * 180 - slideVel * 22) * dt
	slide += slideVel * dt
	card.Visible = slide > 0.01 or goal == 1
	if S.pos then
		card.Position = UDim2.fromOffset(S.pos.X + (1 - slide) * (gui.AbsoluteSize.X - S.pos.X + 20), S.pos.Y)
	else
		card.Position = UDim2.new(1, 20 - (W + 34) * slide, 1, -H - 24) -- справа снизу: слева кнопки игры, сверху лидерборд
	end
	if now >= nextPoll then
		nextPoll = now + 0.25
		poll()
	end
	if not card.Visible then
		return
	end

	rim.Rotation = now * 45 % 360
	dot.BackgroundColor3 = AS.farmOn and MINT or AMBER
	dot.Rotation = AS.farmOn and now * 120 % 360 or 45

	for _, d in digits do
		if d.clip.Visible and (math.abs(d.goal - d.pos) > 0.001 or math.abs(d.vel) > 0.01) then
			d.vel += ((d.goal - d.pos) * 120 - d.vel * 19) * dt
			d.pos += d.vel * dt
			d.strip.Position = UDim2.fromOffset(0, -(d.pos % 10) * DH)
		end
	end

	-- кривая: последние столбики = история, крайний = прямо сейчас
	local n = #S.curve
	local lo, hi = S.curve[1], math.max(S.earned, S.curve[n])
	local span = math.max(hi - lo, 400)
	lane.Position = UDim2.fromOffset(-math.min((now - bucketAt) / BUCKET, 1) * colW, 0)
	local k = 1 - math.exp(-dt * 7)
	for i = 1, COLS do
		local c = cols[i]
		local j = i - (COLS - n - 1)
		local v = j > n and S.earned or (j >= 1 and S.curve[j] or lo)
		-- пока денег нет, по нулевой линии бежит лёгкая волна, чтобы фон не стоял мёртвым
		local target = 6 + (v - lo) / span * (GH - 40) + 3 * math.sin(now * 1.6 + i * 0.45) -- выше не лезем: там цифры
		c.h += (target - c.h) * k
		if math.abs(c.h - c.shown) >= 0.5 then
			c.shown = c.h
			c.f.Size = UDim2.fromOffset(math.ceil(colW), c.h)
		end
	end

	for _, p in sparks do
		p.y -= p.v * dt
		if p.y < -4 then
			p.y, p.x = H + 4, math.random() * W
		end
		p.f.Position = UDim2.fromOffset(p.x + math.sin(now * 0.8 + p.ph) * 4 * p.depth, p.y)
	end

	for i = #fx, 1, -1 do
		local e = fx[i]
		e.t += dt
		local a = e.t / e.life
		if a >= 1 then
			e.o:Destroy()
			table.remove(fx, i)
		elseif e.kind == "float" then
			e.o.Position = UDim2.fromOffset(e.x, 40 - 24 * (1 - (1 - a) ^ 3))
			e.o.TextTransparency = a * a
		else
			local size = 8 + 90 * (1 - (1 - a) ^ 3)
			e.o.Size = UDim2.fromOffset(size, size)
			e.o.BackgroundTransparency = 0.55 + 0.45 * a
		end
	end
	for _, c in cells do
		if c.pop > 0 then
			c.pop = math.max(0, c.pop - dt * 3)
			c.v.TextSize = 19 + math.floor(c.pop * 6 + 0.5)
		end
	end
end

local drag, grab = false, nil
local conns = {
	RunService.RenderStepped:Connect(guarded(frame, "panel")),
	head.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			drag = true
			grab = Vector2.new(input.Position.X, input.Position.Y) - (card.AbsolutePosition - gui.AbsolutePosition)
		end
	end),
	UIS.InputChanged:Connect(function(input)
		if drag and input.UserInputType == Enum.UserInputType.MouseMovement then
			S.pos = Vector2.new(input.Position.X, input.Position.Y) - grab
		end
	end),
	UIS.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			drag = false
		end
	end),
	UIS.InputBegan:Connect(function(input, processed)
		if AS.hosted then
			return
		end
		if not processed and input.KeyCode == cfg.keys.panel then
			cfg.panel = not cfg.panel
		end
		for kind, key in { hit = cfg.keys.hitSound, dodge = cfg.keys.dodgeSound } do
			if not processed and input.KeyCode == key then
				AS.soundNext(kind, 1)
				AS.toast(kind .. " sound: " .. AS.sound[kind])
			end
		end
	end),
}

AS.panelDestroy = function()
	for _, c in conns do
		c:Disconnect()
	end
	gui:Destroy()
end
end)()

-- пока по нам замахиваются, farmStep пропускается — раньше взгляд замирал там, куда смотрели до этого
AS.faceFight = function(now)
	local l = Repl.getLocal()
	if not (l and l.root.Parent) then
		return
	end
	local mp = l.root.Position
	local best, bd = nil, 14 * 14
	for ent, sw in lastSwing do
		local tr = tracks[ent]
		if tr and ent ~= myId and now < sw.tRecv + sw.we[sw.nWin] then
			local d = (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2
			if d < bd and not AS.isFriend(ent) then
				best, bd = ent, d
			end
		end
	end
	-- наша цель вплотную важнее чужого замаха издалека
	local cur = AS.target and tracks[AS.target]
	if cur and (cur.x[cur.h] - mp.X) ^ 2 + (cur.z[cur.h] - mp.Z) ^ 2 < mmin(bd, 7 * 7) then
		best = AS.target
	end
	local tr = tracks[best or AS.target]
	if tr then
		local dx, dz = tr.x[tr.h] - mp.X, tr.z[tr.h] - mp.Z
		local m = msqrt(dx * dx + dz * dz)
		if m > 0.5 and m < 14 then
			AS.farmFace = V3(dx / m, 0, dz / m)
		end
	end
end

AS.diveCut = function()
	return mmin(cfg.grab.diveCut, CC.Grab.Dive.Speed * rtt * 0.5)
end

-- родной claim граба уходит при первом касании хитбокса, то есть с самого края. Для дайва укорачиваем длину,
-- которую GrabController передаёт в reach; заодно запоминаем дистанцию касания для лога
AS.reachOrig = Combat.reach
Combat.reach = function(origin, dir, radius, length)
	local G = CC.Grab
	local dive = radius == G.Dive.Radius and length == G.Dive.Length
	local stand = radius == G.Radius and length == G.Length
	if dive then
		length -= AS.diveCut()
	end
	local v, pos = AS.reachOrig(origin, dir, radius, length)
	if v and (dive or stand) then
		AS.reachSeen = { d = msqrt((pos.X - origin.X) ^ 2 + (pos.Z - origin.Z) ^ 2), dive = dive }
	end
	return v, pos
end

-- достанет ли граб: прогоняем окно хитбокса, сдвигая нас по курсу рывка и цель по её скорости
AS.grabFits = function(rx, ry, rz, vx, vz, hx, hz, dive, run)
	local G = CC.Grab
	if mabs(ry) > (dive and 3 or 2) then
		return false
	end
	if not dive then
		local ax, az = rx + vx * 0.3 - hx * 1.3, rz + vz * 0.3 - hz * 1.3
		local ahead = ax * hx + az * hz
		return ahead > 0.3 and ahead < 4.6 and mabs(ax * hz - az * hx) < 1.2
	end
	local D = G.Dive
	local lag = AS.diveCut() -- сервер видит нас позади отображаемой позиции
	for i = 2, 8 do
		local t = i * 0.05
		local sm = run * mmin(t, D.Off) + D.Speed * mmax(0, t - D.Off) - lag
		local ax, az = rx + vx * t - hx * sm, rz + vz * t - hz * sm
		local ahead = ax * hx + az * hz
		if ahead > -0.3 and ahead < 2.6 and mabs(ax * hz - az * hx) < 1.4 then
			return true
		end
	end
	return false
end

-- счётчики GrabController (апвалью press): сервер не присылает нам наш же GrabTried, поэтому бросок видим только по ним
AS.grabStats = function()
	if AS.grabTable == nil then
		AS.grabTable = false
		for _, u in debug.getupvalues(Combat.grab) do
			if type(u) == "table" and rawget(u, "thrown") then
				AS.grabTable = u
			end
		end
	end
	return AS.grabTable
end

-- Родной claim граба бьёт по ОТОБРАЖАЕМОЙ позиции и без выбора времени. Если он к моменту окна ничего не поймал, шлём свой:
-- viewTime из истории или прогноза (тот же выбор, что у ударов), направление на эту точку
AS.grabForge = function(now)
	local gl = AS.grabLock
	if not (gl and cfg.grab.forge and cfg.backtrack.enabled) or gl.sent then
		return
	end
	local age = now - gl.at
	local D = CC.Grab.Dive
	if age < 0.27 or age > (gl.dive and D.Window[2] or CC.Grab.Window[2]) then
		return
	end
	local gs = AS.grabStats()
	if not gs or gs.claimed > gl.claimed then
		gl.sent = true -- родной уже ушёл
		return
	end
	local l = Repl.getLocal()
	local tr = tracks[gl.ent]
	if not (l and l.root.Parent and tr and tr.src == "snap") then
		return
	end
	local origin = l.root.Position + V3(0, 0.5, 0)
	local reach = (gl.dive and D.Length + D.Radius - AS.diveCut() or CC.Grab.Length + CC.Grab.Radius) + 0.3
	local level = gl.dive and D.Level or CC.Grab.Level
	local arrive = now + rtt
	local _, _, _, _, _, vx, vz = sampleAt(gl.ent, arrive)
	local lead = vx * vx + vz * vz > cfg.backtrack.leadSpeed ^ 2 and AS.leadFor(gl.ent, now, vx, vz)
	local oldest = arrive - AS.maxAge()
	-- от прогноза назад в историю или от свежего снапшота назад, потом вперёд
	local order = {}
	for i = 0, 14 do
		local t = (lead and arrive or tr.t[tr.h]) - i * 0.025
		if t >= oldest then
			order[#order + 1] = t
		end
	end
	if not lead then
		for i = 1, 10 do
			local t = tr.t[tr.h] + i * 0.025
			if t <= arrive then
				order[#order + 1] = t
			end
		end
	end
	for _, t in order do
		local px, py, pz = sampleAt(gl.ent, t)
		local dx, dz = px - origin.X, pz - origin.Z
		local d = msqrt(dx * dx + dz * dz)
		if d > 0.05 and d <= reach and mabs(py - origin.Y + 0.5) <= level then
			gl.sent = true
			Packets.GrabClaim:send({
				viewTime = mfloor(t * 1000 - REPL_STATS.latency + 0.5),
				origin = origin,
				direction = V3(dx / d, 0, dz / d),
			})
			Net.flush()
			emit(1, "grab", { k = "forge", ent = gl.ent, rewind = r3(arrive - t), ext = r3(mmax(0, t - tr.t[tr.h])), d = r3(d), lead = lead, dive = gl.dive })
			return
		end
	end
end

-- хитбокс граба берёт первого на пути (spherecast): жертва должна быть открыта на всё время окна
AS.grabClear = function(ent, mp, hx, hz, dist, now)
	for other, tr in tracks do
		local m = meta[other]
		if other ~= ent and other ~= myId and m and m.model and tr.seen > now - 0.5 then
			local rp = m.model:FindFirstChild("HumanoidRootPart")
			if rp and (rp.Position - mp).Magnitude < dist + 6 then
				local rel = rp.Position - mp
				local _, _, _, _, _, vx, vz = sampleAt(other, now)
				for _, t in { 0, 0.35 } do
					local ax, az = rel.X + vx * t, rel.Z + vz * t
					local ahead = ax * hx + az * hz
					if ahead > -1 and ahead < dist + 0.5 and mabs(ax * hz - az * hx) < 2.2 and mabs(rel.Y) < 4 then
						return false
					end
				end
			end
		end
	end
	return true
end

-- рядом с жертвой никого: килл после граба некому забрать
AS.noThief = function(ent, pos, now)
	for other, tr in tracks do
		local m = meta[other]
		if other ~= ent and other ~= myId and m and m.model and not (m.prot or m.sz or m.dummy) and tr.seen > now - 1 then
			if (tr.x[tr.h] - pos.X) ^ 2 + (tr.z[tr.h] - pos.Z) ^ 2 < cfg.grab.thiefRange ^ 2 then
				local hum = m.model:FindFirstChildOfClass("Humanoid")
				if hum and hum.Health > 0 then
					return false
				end
			end
		end
	end
	return true
end

-- стоячий граб (claim через 0.25-0.4с после нажатия) против того, кто уворачивается, жмём только пока увернуться нечем:
-- он в стане, или недавно сделал weave (i-frame 0.34с уже кончатся, кулдаун 0.7с ещё идёт). Дайву с разбега окно не ждём
AS.grabOpen = function(ent, now, dive)
	-- клиент шлёт weave только с вынутыми кулаками: без них увернуться нечем
	local m = meta[ent]
	local tool = m and m.model and m.model:FindFirstChild(CC.Tool)
	if not (tool and tool:IsA("Tool")) then
		return true
	end
	if dive then
		return true
	end
	local w = weaveLock[ent]
	if w and w > now + 0.4 and (AS.lockKind[ent] == "stun" or w <= now + 0.63) then
		return true
	end
	local rate = AS.skillOf(ent)
	if rate then
		return rate < 0.1
	end
	return now - (AS.wObs[ent] or -1e9) > 30 -- профиля нет и weave за полминуты не видели
end

-- не увернётся ни в один момент окна стоячего захвата (claim через 0.233-0.4с после нажатия)
AS.helpless = function(ent, now)
	local m = meta[ent]
	local tool = m and m.model and m.model:FindFirstChild(CC.Tool)
	if not (tool and tool:IsA("Tool")) then
		return true -- без кулаков weave не отправить
	end
	local w = weaveLock[ent]
	local claimAt = now + CC.Grab.Window[1]
	if not w or w < claimAt + 0.1 then
		return false
	end
	-- после своего weave он ещё WEAVE.Time неуязвим: claim должен прийти уже после
	return AS.lockKind[ent] == "stun" or w - WEAVE.Every + WEAVE.Time <= claimAt + rtt * 0.5
end

-- нажать можно: перезарядка прошла, кулаки в руках, мы не в стане и по нам вблизи никто не замахивается
-- (после нажатия weave закрыт на 0.9-1.7с)
AS.grabReady = function(now, l, target)
	if AS.fleeing or not cfg.grab.auto or not myId or now < (AS.grabTryAt or 0) or #ag.threats > 0 then
		return false
	end
	if now - (AS.grabAt[myId] or -1e9) < CC.Grab.Every or not (Combat.isFighting() and Combat.ready() and Combat.canAct()) or Combat.isStunned() then
		return false
	end
	if not (l and l.root.Parent and l.humanoid and l.humanoid.Health > 0) then
		return false
	end
	local mp = l.root.Position
	for ent, sw in lastSwing do
		local tr = tracks[ent]
		-- замах самой цели не в счёт: по ней жмём, когда он уже сорван (увернулись, стан)
		if tr and ent ~= myId and ent ~= target and now < sw.tRecv + sw.we[sw.nWin] and (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 < 9 * 9 then
			return false
		end
	end
	return true
end

-- захват по одной цели. Стоячий летит по взгляду корпуса, поэтому сначала разворачиваемся на неё; дайв — по курсу бега
AS.tryGrab = function(ent, now, l, dive, why)
	local m = meta[ent]
	if not (m and m.model) or m.prot or m.sz or m.dummy or AS.isFriend(ent) then
		return false
	end
	local hum = m.model:FindFirstChildOfClass("Humanoid")
	local rp = m.model:FindFirstChild("HumanoidRootPart")
	if not (hum and rp) or hum.Health <= 0 or AS.isDown(m.model) or now - (AS.slamAt[ent] or -1e9) <= CC.Grab.Immune then
		return false
	end
	local root = l.root
	local mp, vel = root.Position, root.AssemblyLinearVelocity
	local rel = rp.Position - mp
	local d = msqrt(rel.X * rel.X + rel.Z * rel.Z)
	if d < 0.1 or d > (dive and 16 or 6) then -- стоячий достаёт ~6: дальше был только расчёт на набегающего, и он мазал
		return false
	end
	local sp = msqrt(vel.X * vel.X + vel.Z * vel.Z)
	local hx, hz = rel.X / d, rel.Z / d
	if dive then
		hx, hz = vel.X / sp, vel.Z / sp
	end
	local _, _, _, _, _, vx, vz = sampleAt(ent, now)
	if not AS.grabFits(rel.X, rel.Y, rel.Z, vx, vz, hx, hz, dive, clamp(sp, Config.Movement.JogSpeed, CC.Grab.Dive.Speed)) then
		return false
	end
	losParams.FilterDescendantsInstances = { l.model, m.model }
	if Workspace:Raycast(mp, rel, losParams) or not AS.grabClear(ent, mp, hx, hz, d, now) then
		return false
	end
	AS.grabTryAt = now + 1
	local gs = AS.grabStats()
	AS.grabLock = { ent = ent, till = now + 0.55, claimed = gs and gs.claimed, at = now, dive = dive }
	if not dive then
		root.CFrame = CFrame.lookAlong(mp, V3(hx, 0, hz))
	end
	task.spawn(Combat.grab, dive and "dive" or "stand") -- отдельный поток: игровой код срезает права вызвавшего
	emit(1, "autograb", { ent = ent, dive = dive, why = why, hp = r3(hum.Health), d = r3(d), sp = r3(sp) })
	return true
end

-- вместо контратаки: захват (22-28 урона и нокдаун) по тому, кто всё равно не увернётся. Добивать тычком дешевле
AS.counterGrab = function(ent, now)
	if not cfg.grab.counter then
		return false
	end
	local l = Repl.getLocal()
	if not (AS.grabReady(now, l, ent) and AS.helpless(ent, now)) or AS.hpAbs(ent) <= AS.myDmg(1) then
		return false
	end
	if AS.tryGrab(ent, now, l, false, "counter") then
		return true
	end
	-- дальше стоячего: дайв с разбега, но только по застаненному на всё окно (он ползёт на 30% скорости, дайв по нему не мажет мимо)
	local vel = l.root.AssemblyLinearVelocity
	if AS.lockKind[ent] == "stun" and weaveLock[ent] and weaveLock[ent] >= now + CC.Grab.Dive.Window[2]
		and CC.Grab.Dive.Enabled and msqrt(vel.X * vel.X + vel.Z * vel.Z) >= CC.Grab.Dive.From then
		return AS.tryGrab(ent, now, l, true, "stunDive")
	end
	return false
end

AS.autoGrab = function(now)
	local gr = cfg.grab
	local gs = AS.grabStats()
	if gs and gs.claimed ~= AS.claimedSeen then
		local r = AS.reachSeen
		if AS.claimedSeen and r then
			emit(1, "grab", { k = "claim", d = r3(r.d), dive = r.dive, cut = r.dive and r3(AS.diveCut()) or nil })
		end
		AS.claimedSeen = gs.claimed
	end
	if gs and gs.thrown ~= AS.thrownSeen then
		if AS.thrownSeen then
			AS.grabAt[myId] = now -- брошен (автограбом или руками): перезарядка пошла
			emit(1, "grab", { k = "mine", thrown = gs.thrown, claimed = gs.claimed, missed = gs.missed })
		end
		AS.thrownSeen = gs.thrown
	end
	local l = Repl.getLocal()
	if not (gr.finish and AS.grabReady(now, l)) then
		return
	end
	local mp, vel = l.root.Position, l.root.AssemblyLinearVelocity
	local dive = gr.dive and CC.Grab.Dive.Enabled and msqrt(vel.X * vel.X + vel.Z * vel.Z) >= CC.Grab.Dive.From
	for ent, tr in tracks do
		local m = meta[ent]
		if ent ~= myId and m and m.model and tr.seen > now - 0.5 and (tr.x[tr.h] - mp.X) ^ 2 + (tr.z[tr.h] - mp.Z) ^ 2 < 16 * 16 then
			local hum = m.model:FindFirstChildOfClass("Humanoid")
			local rp = m.model:FindFirstChild("HumanoidRootPart")
			local hp = hum and hum.Health or 0
			if rp and hp > 0 and (hp <= gr.killHp or hp <= gr.comboHp and AS.noThief(ent, rp.Position, now)) then
				local d = (rp.Position - mp) * V3(1, 0, 1)
				-- вплотную и на один тычок — хватит M1, он не отбирает weave
				if not (hp <= AS.myDmg(1) and d.Magnitude <= CC.Reach) and AS.grabOpen(ent, now, dive) and AS.tryGrab(ent, now, l, dive, "finish") then
					return
				end
			end
		end
	end
end

AS.canSwing = function()
	return Combat.isFighting() and Combat.ready() and Combat.canAct() and not Combat.isStunned()
end

-- фейк по клавише: замах и отмена ровно к дедлайну. Двойным кликом на быстрых стилях (окно 0.1-0.17с) рукой не успеть
AS.bait = function()
	if not AS.canSwing() then
		return
	end
	if clock() < nextWeaveAt or not canWeaveNow() then
		AS.toast("Bait: weave unavailable")
		return
	end
	local ws = AS.myWin(1)
	if ws then
		task.spawn(Combat.punch, 1)
		AS.cancelDue = clock() + mmax(0, ws - cfg.feint.lead - 0.035)
	end
end

-- удар с закруткой: во время замаха взгляд плавно уходит в сторону и возвращается на цель к окну (yaw удара решает клиент в момент
-- claim). Дуга по синусу, без щелчка: угол такой, чтобы скорость доворота выглядела как мышь (~900 град/с)
AS.spinStart = function(ent, now, turn)
	local dur = turn - now
	if dur < 0.06 then
		return false
	end
	AS.spinHit = { ent = ent, t0 = now, turn = turn, till = turn + 0.3, side = math.random() < 0.5 and 1 or -1, amp = mmin(mrad(65), mrad(900) * dur / math.pi) }
	emit(1, "spin", { ent = ent, dur = r3(dur) })
	return AS.spinFace(now)
end

AS.spin = function()
	if not AS.canSwing() then
		return
	end
	local now = clock()
	local ent = AS.pickTarget(now, 9)
	local ws = AS.myWin(1)
	if ent and ws then
		AS.spinStart(ent, now, now + ws - 0.04)
	end
	task.spawn(Combat.punch, 1)
end

AS.spinFace = function(now)
	local sp = AS.spinHit
	local tr = sp and tracks[sp.ent]
	local l = Repl.getLocal()
	if not (tr and now < sp.till and l and l.root.Parent) then
		AS.spinHit = nil
		return false
	end
	local mp = l.root.Position
	local ang = matan2(tr.x[tr.h] - mp.X, tr.z[tr.h] - mp.Z)
	if now < sp.turn then
		ang += sp.side * sp.amp * msin(math.pi * (now - sp.t0) / (sp.turn - sp.t0))
	end
	local dir = V3(msin(ang), 0, mcos(ang))
	-- Move.face крутит с отставанием, поэтому корпус ставим сами, face лишь держит
	l.root.CFrame = CFrame.lookAt(mp, mp + dir)
	task.spawn(Move.face, dir)
	AS.facing = true
	return true
end

-- отложенная отмена (фейк по клавише и умный финт) + решение по твоему замаху
AS.assistStep = function(now)
	if AS.cancelDue and now >= AS.cancelDue then
		AS.cancelDue = nil
		AS.cancelSwing("assist")
	end
	if AS.reequipAt and now >= AS.reequipAt then
		local l = Repl.getLocal()
		local grounded = l and l.humanoid and l.humanoid.FloorMaterial ~= Enum.Material.Air
		if grounded or now > AS.reequipAt + 1.5 then
			AS.reequipAt = nil
			if not Combat.isFighting() then
				task.spawn(Combat.toggleFists)
			end
		end
	end
	if AS.swingSentAt == AS.assistSeen then
		return
	end
	AS.assistSeen = AS.swingSentAt
	local mode = cfg.assist.feint
	-- только твой лёгкий удар с клика: не фарм, не скриптовая контратака и не то, что уже запланировано
	if AS.farmOn or mode == "off" or AS.swingKind ~= 1 or now - AS.swingSentAt > 0.1 or AS.swingSentAt - AS.lastPress > 0.2 then
		return
	end
	if now < AS.scriptUntil or AS.cancelDue or AS.spinHit then
		return
	end
	local ent = AS.pickTarget(now, 9)
	if not ent then
		return
	end
	local rate = AS.skillOf(ent)
	-- smart: только по тем, кто уворачивается, и не каждый раз, чтобы не читалось
	if mode == "smart" and not (rate and rate >= cfg.farm.dodger and math.random() < 0.6) then
		return
	end
	local ws = AS.myWin(1, AS.swingIndex)
	if ws then
		-- два разных фейка вперемешку: отмена (замах, которого не будет) или увод взгляда (замах, который выглядит мимо)
		local how = math.random() < 0.5 and AS.spinStart(ent, now, AS.swingSentAt + ws - 0.04) and "spin" or "cancel"
		if how == "cancel" then
			AS.cancelDue = AS.swingSentAt + mmax(0, ws - cfg.feint.lead - 0.035)
		end
		emit(1, "assist", { ent = ent, how = how, rate = rate and r3(rate) or nil, ws = r3(ws) })
	end
end

-- прыжок с кулаками: игра не даёт прыгать, пока они в руках. Убираем, прыгаем родным onJump и достаём после приземления
AS.jumpMacro = function()
	if not (cfg.assist.jumpMacro and not AS.farmOn and Combat.isFighting()) then
		return
	end
	local l = Repl.getLocal()
	if not (l and l.humanoid and l.humanoid.FloorMaterial ~= Enum.Material.Air) then
		return
	end
	AS.onJump = AS.onJump or AS.findJump()
	if AS.onJump then
		AS.reequipAt = clock() + 0.45
		task.spawn(Combat.toggleFists)
		task.delay(0.12, AS.onJump)
	end
end

local function step(dt)
	local now = clock()
	if dt > 0 then
		fpsEma = fpsEma + (1 / dt - fpsEma) * 0.05
	end
	trackStep(now)

	if now >= nextPingAt then
		nextPingAt = now + 2
		local ms = pingItem and pingItem:GetValue() or 0
		if ms > 0 then
			rtt = rtt + (ms * 0.001 - rtt) * 0.3
		end
		local netPing = LocalPlayer:GetNetworkPing()
		emit(1, "ping", {
			dataPing = r3(ms * 0.001),
			rtt = r3(rtt),
			netPing = r3(netPing),
			pd = r3(REPL_STATS.playbackDelay * 0.001),
			lat = r3(REPL_STATS.latency * 0.001),
			jit = r3(REPL_STATS.jitter * 0.001),
			fps = r3(fpsEma),
			gc = AS.cloneCount,
			nd = AS.nativeDropped,
			ents = (function()
				local c = 0
				for _ in tracks do
					c += 1
				end
				return c
			end)(),
		})
	end

	if cfg.trackLog and cfg.logLevel > 0 and now >= nextTkAt then
		nextTkAt = now + cfg.trackEvery
		emitTracks(now)
	end

	if now >= nextMetaAt then
		nextMetaAt = now + cfg.metaEvery
		refreshMeta()
	end

	if now >= nextCleanAt then
		nextCleanAt = now + 3
		for ent, tr in tracks do
			if tr.seen < now - 6 then
				tracks[ent] = nil
				meta[ent] = nil -- держит ссылку на модель ушедшего игрока (не даёт собрать мусор)
				end
		end
	end

	-- начало ЛЮБОГО нашего замаха = переход готовности punch в "не готов": подход и поворот стартуют сразу, не с первого sweep
	local ready = Combat.ready()
	if AS.wasReady and not ready then
		AS.punchAt, AS.lastSwing = now, now
	end
	AS.wasReady = ready

	processThreats(now)
	processBacktrack(now)
	AS.buyTick(now)
	AS.baitStep(now)
	AS.assistStep(now)
	if AS.kiteHeld and not AS.farmOn then
		local l = Repl.getLocal()
		if l and l.root.Parent then
			AS.retreat(now, l, l.root.Position)
		end
	end
	AS.followTick(now)
	counterConsider(now)
	if #ag.threats > 0 then
		agentTick(now)
	elseif not AS.farmOn and not AS.kiteHeld then
		chaseTick(now)
	end
	AS.okiStep(now)
	AS.grabForge(now)
	AS.leadStep(now)
	AS.snipeStep(now)
	AS.autoGrab(now)
	if AS.farmOn then
		if #ag.threats == 0 then
			AS.farmStep(now)
		else
			AS.faceFight(now)
		end
	end
	faceTick(now)

	-- закрытие swing'ов
	local j = 1
	while j <= #swings do
		local sw = swings[j]
		-- промах мимо нас после нашего weave: CombatHit не приходит (треть удачных уворотов), поэтому решаем по концу окна
		if sw.weaved and sw.threatened and not sw.sounded and now >= sw.tRecv + sw.we[sw.nWin] + mmin(rtt, 0.25) + 0.12 then
			sw.sounded = true
			if not sw.canc and #sw.hits == 0 then
				AS.sfx("dodge")
			end
		end
		if now >= sw.endAt then
			swings[j] = swings[#swings]
			swings[#swings] = nil
			if lastSwing[sw.ent] == sw then
				lastSwing[sw.ent] = nil
			end
			finishSwing(sw)
		else
			j += 1
		end
	end

	if now >= nextFlushAt then
		nextFlushAt = now + 1
		flush()
	end
end

-- ============================================================ UI лоадера (MacLib): Main / AutoDodge / AutoFarm / Movement / Visuals / Misc / Debug
AS.buildUI = function(ctx)
	AS.notify = ctx.notify
	local tabs = ctx.tabs
	local titles = {} -- название карточки входит во флаг, иначе все "Enabled" делили бы один ключ конфига
	local function flag(s, name)
		return ctx.flag("FIAT_" .. titles[s] .. "_" .. name)
	end
	local function note(s, text)
		if text then
			s:SubLabel({ Text = text })
		end
	end
	-- своя карточка на каждую функцию
	local function card(tab, side, title, text)
		local s = tabs[tab]:Section({ Side = side })
		titles[s] = title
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
	-- scale: во сколько раз значение на слайдере больше значения в cfg (проценты, миллисекунды)
	local function slider(s, name, tbl, key, lo, hi, suffix, text, scale, precision)
		scale = scale or 1
		s:Slider({
			Name = name,
			Default = tbl[key] * scale,
			Minimum = lo,
			Maximum = hi,
			Precision = precision or 0,
			Suffix = suffix,
			Callback = function(v)
				local step = 10 ^ (precision or 0) -- MacLib отдаёт дробное при любой Precision: дробное число призраков роняло ghostsFrame
				tbl[key] = mfloor(v * step + 0.5) / step / scale
			end,
		}, flag(s, name))
		note(s, text)
	end
	-- values: что писать в cfg вместо подписи варианта
	local function choice(s, name, options, tbl, key, text, after, values)
		values = values or options
		s:Dropdown({
			Name = name,
			Options = options,
			Default = table.find(values, tbl[key]), -- у одиночного дропдауна MacLib это номер, не строка
			Required = true,
			Callback = function(v)
				tbl[key] = values[table.find(options, v)]
				if after then
					after(v)
				end
			end,
		}, flag(s, name))
		note(s, text)
	end
	-- tbl.lut: кэш перелива эффекта, после смены цвета строится заново
	local function color(s, name, tbl, key)
		s:Colorpicker({
			Name = name,
			Default = tbl[key],
			Callback = function(c)
				tbl[key] = c
				tbl.lut = nil
			end,
		}, flag(s, name))
	end
	-- пара цветов перелива и прозрачность эффекта
	local function colors(s, paint, maxAlpha)
		group(s, "Colors")
		color(s, "Color 1", paint, "a")
		color(s, "Color 2", paint, "b")
		if maxAlpha then
			slider(s, "Opacity", paint, "alpha", 0, maxAlpha, "%", nil, 100)
		end
	end
	local function keybind(s, fn)
		ctx.keybind(s, { Name = "Keybind", Flag = flag(s, "Keybind"), Toggle = fn })
	end
	-- главный тумблер функции и клавиша к нему
	local function master(s, tbl, key)
		local el = toggle(s, "Enabled", tbl, key)
		keybind(s, function()
			el:UpdateState(not tbl[key])
		end)
		return el
	end
	local function forgetFriends()
		table.clear(AS.friendCache)
	end
	local s

	-- ================================================== Main
	s = card("Main", "Left", "Backtrack", "Sends hits against the target's earlier or predicted position.")
	master(s, cfg.backtrack, "enabled")
	group(s, "Aiming")
	toggle(s, "Assist Own Hits", cfg.backtrack, "assistMine", "Covers your own swings too.")
	toggle(s, "Prediction", cfg.backtrack, "extrapolate", "Leads runners to where the server will see them.")
	choice(s, "Runners", { "Auto", "Past First", "Predicted First" }, cfg.backtrack, "lead", "Which claim to try first on a running target.", nil, { "auto", false, true })
	slider(s, "Runner Speed", cfg.backtrack, "leadSpeed", 4, 16, " st/s", "Faster than this counts as running.")
	slider(s, "Edge Slack", cfg.backtrack, "slack", 0, 1, " st", "Prefer points with this much reach to spare.", 1, 2)
	choice(s, "Rewind Limit", { "Default", "0.45 s", "0.6 s", "0.8 s", "1.2 s" }, cfg.backtrack, "maxAge", nil, nil, { 0, 0.45, 0.6, 0.8, 1.2 })
	toggle(s, "Replace Native Hit", cfg.backtrack, "dropNative", "Scripted swings send only the backtracked hit.")
	group(s, "Reach")
	slider(s, "Reach Boost", cfg.backtrack, "reachBoost", 0, 5, " st", "Hits this much beyond normal reach: the claim origin moves toward the target.", 1, 1)
	slider(s, "Search Step", cfg.backtrack, "searchStep", 10, 60, " ms", "History sampling step. Lower finds more points and costs more.", 1000)

	s = card("Main", "Right", "Counter Attack", "Hits enemies who cannot dodge right now.")
	master(s, cfg.counter, "enabled")
	group(s, "Attack")
	toggle(s, "Use Heavy", cfg.counter, "heavy", "When it lands before the dodge is back.")
	toggle(s, "Combo", cfg.counter, "combo", "M1, then heavy, if both fit in the window.")
	group(s, "Movement")
	toggle(s, "Approach", cfg.counter, "approach", "Steps in while the swing winds up.")
	slider(s, "Pursue Range", cfg.counter, "pursue", 8, 40, " st")
	slider(s, "Counter Gap", cfg.counter, "minGap", 100, 1000, " ms", "Minimum pause between two counters.", 1000)
	choice(s, "Turn", { "instant", "snap" }, cfg.counter, "rotate", "instant holds the turn until you move.")

	s = card("Main", "Left", "AutoGrab", "22-28 damage and a knockdown, every 30 s.")
	master(s, cfg.grab, "auto")
	group(s, "When")
	toggle(s, "Instead Of Counter", cfg.grab, "counter", "Enemy stunned, out of fists or weave on cooldown.")
	toggle(s, "Finisher", cfg.grab, "finish")
	slider(s, "Finish HP", cfg.grab, "killHp", 5, 30, " hp")
	slider(s, "Combo HP", cfg.grab, "comboHp", 20, 60, " hp", "Grab, then finish on the ground.")
	slider(s, "Steal Radius", cfg.grab, "thiefRange", 4, 40, " st", "Combo only if nobody else is this close to the victim.")
	group(s, "Method")
	toggle(s, "Dive Grab", cfg.grab, "dive", "Grab from a sprint. Usually misses.")
	toggle(s, "Forged Grab Hit", cfg.grab, "forge", "Uses Backtrack when the native hitbox finds nobody. Needs Backtrack on.")

	s = card("Main", "Right", "Attack Assist", "Walks you to the target while you are attacking.")
	master(s, cfg.counter.chase, "enabled")
	group(s, "Settings")
	slider(s, "Range", cfg.counter.chase, "range", 6, 30, " st")
	slider(s, "Stop Distance", cfg.counter.chase, "stopDist", 1, 6, " st", nil, 1, 1)
	slider(s, "Stays Active", cfg.counter.chase, "intent", 0.2, 3, " s", "After your last swing.", 1, 1)

	s = card("Main", "Left", "Aim Assist", "Turns you to the target during your own swing.")
	master(s, cfg.counter.face, "enabled")
	group(s, "Settings")
	slider(s, "Range", cfg.counter.face, "range", 5, 20, " st")
	slider(s, "Hold", cfg.counter.face, "hold", 0.1, 1.5, " s", nil, 1, 1)

	s = card("Main", "Right", "Feint", "Cancels your own swing to bait a weave.")
	master(s, cfg.feint, "enabled")
	group(s, "Manual")
	toggle(s, "Follow Up", cfg.feint, "follow", "Attacks again right after the cancel.")
	choice(s, "Weave Direction", { "Auto", "Left", "Right", "Back" }, cfg.feint, "way", nil, nil, { "auto", 1, 2, 3 })
	group(s, "Automatic")
	choice(s, "Auto Feint", { "smart", "always", "off" }, cfg.assist, "feint", "smart: only against players who dodge.")

	-- ================================================== AutoDodge
	s = card("AutoDodge", "Left", "AutoDodge", "Weaves incoming punches, heavies and grabs.")
	master(s, cfg, "enabled")
	choice(s, "Weights", { "New (53k samples)", "Old (81k samples)" }, cfg, "model", "Hit prediction model. New is trained on the current game version.", nil, { "New", "Old" })
	group(s, "Filter")
	slider(s, "Dodge Chance", cfg, "chance", 0, 100, "%", "Share of attacks it reacts to.", 100)
	slider(s, "FOV", cfg.fov, "angle", 30, 360, " deg", "Only dodges attackers within this angle of where you face. 360: all.")
	group(s, "Behaviour")
	toggle(s, "Auto Equip Fists", cfg, "autoEquip", "Weave needs fists out.")
	toggle(s, "Dodge Grabs", cfg, "grabs")
	toggle(s, "Dodge While Punching", cfg, "dodgeWhilePunching", "Weave cancels your own swing.")
	toggle(s, "Dodge While Stunned", cfg, "stunBypass", "Weaves through the stun after your hit was slipped.")

	s = card("AutoDodge", "Right", "Thresholds", "Hit chance needed to weave. Lower dodges more and wastes more.")
	slider(s, "Punch", cfg, "pDodge", 10, 80, "%", nil, 100)
	slider(s, "Heavy", cfg, "pDodgeHeavy", 10, 80, "%", nil, 100)
	slider(s, "Grab", cfg, "pDodgeGrab", 10, 80, "%", nil, 100)
	group(s, "Saving The Weave")
	slider(s, "Weak Punch Band", cfg, "reserveBand", 0, 40, "%", "A doubtful M1 yields to a heavy coming next.", 100)
	slider(s, "Grab Ready Band", cfg, "reserveGrabBand", 0, 50, "%", "Same, while an enemy has a grab ready.", 100)

	s = card("AutoDodge", "Left", "Timing", "When the weave is sent.")
	toggle(s, "Late Weave", cfg, "lateFire", "Waits to see feints before committing.")
	slider(s, "Hold Back", cfg, "holdBack", 20, 200, " ms", "Latest arrival before the hit window.", 1000)
	slider(s, "Safety Margin", cfg, "marginBase", 0, 100, " ms", nil, 1000)

	s = card("AutoDodge", "Right", "Dodge Movement", "Walks out of hit range when weaving cannot.")
	master(s, cfg.agent, "enabled")
	group(s, "Behaviour")
	toggle(s, "Sprint", cfg.agent, "sprint")
	toggle(s, "Juke", cfg.agent, "juke", "Zig-zag instead of a straight line.")
	toggle(s, "Override WASD", cfg.agent, "overrideUser", "Steer even while you are moving yourself.")
	toggle(s, "Edge Check", cfg.agent, "edgeCheck", "Do not walk off ledges or into walls.")
	group(s, "Tuning")
	slider(s, "Trigger Chance", cfg.agent, "pTrigger", 10, 80, "%", nil, 100)
	slider(s, "Extra Distance", cfg.agent, "margin", 0, 2, " st", nil, 1, 1)
	slider(s, "Juke Angle", cfg.agent, "jukeAmp", 0, 90, " deg", nil, 180 / math.pi)
	slider(s, "Turn Speed", cfg.agent, "turnRate", 4, 30, " rad/s")

	s = card("AutoDodge", "Left", "Detection", "Which attacks are looked at.")
	slider(s, "Swing Range", cfg, "horizon", 10, 80, " st")
	slider(s, "Watch Range", cfg, "watchRange", 50, 300, " st", "Fights of others, used for learning.")
	slider(s, "Grab Watch", cfg, "grabWatch", 6, 30, " st")

	-- ================================================== AutoFarm
	s = card("AutoFarm", "Left", "AutoFarm", "Picks targets, fights, loots and respawns.")
	local farmEl = s:Toggle({
		Name = "Enabled",
		Default = AS.farmOn,
		Callback = function(v)
			if v ~= AS.farmOn then
				task.spawn(AS.farmSet, v) -- игровые функции урезают права потока, поэтому не в потоке UI
			end
		end,
	}, flag(s, "Enabled"))
	keybind(s, function()
		farmEl:UpdateState(not AS.farmOn)
	end)
	group(s, "Behaviour")
	toggle(s, "Auto Respawn", cfg.farm, "respawn")
	slider(s, "Respawn Delay", cfg.farm, "respawnDelay", 0, 10, " s", nil, 1, 1)
	toggle(s, "Auto Loot", cfg.farm, "loot", "Takes the cash from kills first.")
	toggle(s, "Open Doors", cfg.farm, "doors")
	toggle(s, "Pathfinding", cfg.farm, "pathfind")

	s = card("AutoFarm", "Right", "Targeting", "Who to fight and how long to chase.")
	slider(s, "Finish Below", cfg.farm, "finishHp", 10, 70, "%", "Wounded enemies are not let go.", 100)
	slider(s, "Finish Patience", cfg.farm, "finishGiveUp", 5, 60, " s")
	slider(s, "Keep Target", cfg.farm, "holdTime", 0, 10, " s")
	slider(s, "Give Up", cfg.farm, "giveUp", 3, 30, " s", "No progress toward the target.")
	slider(s, "Ignore For", cfg.farm, "ignore", 5, 120, " s")
	slider(s, "Max Climb", cfg.farm, "maxClimb", 4, 40, " st", "Skips targets higher than this.")
	group(s, "Fighting")
	slider(s, "Press Distance", cfg.farm, "engage", 2, 5.5, " st", nil, 1, 1)
	slider(s, "Open Delay", cfg.farm, "openDelay", 0, 1, " s", "Wait in range before opening.", 1, 2)
	slider(s, "Feint Dodgers", cfg.farm, "dodger", 0, 50, "%", "Feint first against players who slip this often.", 100)

	s = card("AutoFarm", "Right", "Survival", "When to fight and when to back off.")
	slider(s, "Retreat HP", cfg.farm, "retreatHp", 0, 60, "%", "Below this it runs and heals.", 100)
	slider(s, "Two Attackers HP", cfg.farm, "pairHp", 0, 100, "%", nil, 100)
	slider(s, "Max Attackers", cfg.farm, "foes", 2, 6, "", "This many on you: kite instead of fighting.")
	group(s, "Hunters")
	slider(s, "Avoid Gang For", cfg.farm, "hunterKeep", 0, 600, " s", "A gang that only attacks you.")
	slider(s, "Close Hunter", cfg.farm, "hunterNear", 6, 40, " st")

	s = card("AutoFarm", "Left", "Auto Bank", "Deposits carried cash.")
	master(s, cfg.bank, "enabled")
	group(s, "Settings")
	slider(s, "Deposit At", cfg.bank, "walkMin", 300, 10000, " $", "Walks to the bank once you carry this much.")
	slider(s, "Minimum", cfg.bank, "min", 0, 3000, " $", "Deposits after respawn from this amount.")
	slider(s, "Pass By Range", cfg.bank, "near", 10, 100, " st")
	slider(s, "Detour", cfg.bank, "detour", 0, 40, " st", "Fights on the way only this close.")

	s = card("AutoFarm", "Right", "Kill Steal", "Waits by a wounded enemy and takes the last hit.")
	master(s, cfg.snipe, "enabled")
	group(s, "Settings")
	slider(s, "Wait Distance", cfg.snipe, "hold", 3, 12, " st", nil, 1, 1)
	slider(s, "HP Spare", cfg.snipe, "spare", 0, 40, " hp", "Victim HP above your heavy that is still worth waiting for.")
	slider(s, "Max Wait", cfg.snipe, "maxWait", 1, 20, " s")

	s = card("AutoFarm", "Left", "Auto Roll", "Spends in-game cash on rolls as soon as you can afford one.")
	master(s, cfg.autoBuy, "enabled")

	s = card("AutoFarm", "Right", "Stats Panel", "Money, kills and hits while farming. Drag it by the header.")
	master(s, cfg, "panel")

	-- ================================================== Movement
	s = card("Movement", "Left", "Jump Macro", "Space with fists out: hides them, jumps, equips again.")
	master(s, cfg.assist, "jumpMacro")

	s = card("Movement", "Right", "Attack Strafe", "Circles the target while your attack is running.")
	master(s, cfg.strafe, "enabled")
	group(s, "Settings")
	slider(s, "Start Range", cfg.strafe, "range", 4, 16, " st")
	slider(s, "Keep Distance", cfg.strafe, "keep", 2, 6, " st", nil, 1, 1)

	s = card("Movement", "Left", "Kite", "Hold the key to run circles away from attackers.")
	s:Keybind({
		Name = "Keybind",
		Callback = function() end,
		onBindHeld = function(held)
			AS.kiteHeld = held and not UserInputService:GetFocusedTextBox()
			if not held then
				AS.farmFace = nil
			end
		end,
	}, flag(s, "Keybind"))

	s = card("Movement", "Right", "Feint Punch", "A swing that cancels itself just before the hit.")
	keybind(s, function()
		task.spawn(AS.bait)
	end)
	toggle(s, "Double Click Feint", cfg.feint, "double", "Clicking attack twice quickly cancels the swing. Needs Feint (Main) on.")
	slider(s, "Double Click Window", cfg.feint, "doubleWindow", 100, 600, " ms", "Max pause between the two clicks.", 1000)

	s = card("Movement", "Left", "Spin Punch", "Looks away mid-swing and snaps back for the hit.")
	keybind(s, function()
		task.spawn(AS.spin)
	end)

	-- ================================================== Visuals
	local bt = cfg.backtrack
	local paint = AS.paint
	s = card("Visuals", "Left", "Drawings", "Master switch for the drawings on this tab.")
	master(s, bt, "visualize")

	s = card("Visuals", "Right", "Target ESP", "Marks the current target.")
	master(s, bt, "esp")
	group(s, "Style")
	choice(s, "Mode", { "stars", "circle", "starorbit" }, bt, "espMode")
	slider(s, "Size", bt, "espSize", 30, 300, "%", "Marker radius and star size.", 100)
	slider(s, "Speed", bt, "espSpeed", 25, 300, "%", nil, 100)
	colors(s, paint.esp, 100)
	group(s, "Readability")
	toggle(s, "Motion Blur", bt, "espBlur", "Smears the marker along its movement.")
	slider(s, "Blur Length", bt, "espBlurLen", 50, 250, "%", nil, 100)
	toggle(s, "Edge Outline", bt, "espStroke", "Thin edge, so it does not blend with other drawings.")
	color(s, "Edge Color", paint, "stroke")
	group(s, "Body Highlight")
	toggle(s, "Body Highlight", bt, "outline")
	color(s, "Highlight Color", paint.outline, "color")
	slider(s, "Highlight Opacity", paint.outline, "alpha", 0, 100, "%", nil, 100)

	s = card("Visuals", "Left", "Backtrack Ghosts", "Where the backtracked hit will land. Shown only while Backtrack (Main) is on.")
	master(s, bt, "ghosts")
	group(s, "Style")
	choice(s, "Shape", { "ghost", "box", "both" }, bt, "style")
	slider(s, "Ghost Count", bt, "ghostCount", 1, 10, "", "Drawn copies only, the hit does not change. Fewer = more FPS.")
	slider(s, "Ghost Distance", bt, "ghostRange", 6, 40, " st", "Ghosts hide when the target is farther.")
	slider(s, "Show Delay", bt, "ghostDelay", 0, 1, " s", "Ghosts of a new target appear after this long.", 1, 2)
	slider(s, "Minimum Gap", bt, "ghostMinMove", 0, 6, " st", "Overlapping ghosts are not drawn.", 1, 1)
	slider(s, "Update Rate", bt, "ghostHz", 5, 60, " Hz")
	toggle(s, "Accessories", bt, "ghostAccessories")
	colors(s, paint.ghost, 200)
	color(s, "Server Position", paint, "future")
	color(s, "Out Of Reach", paint, "miss")

	local function crumbCard(side, title, text, tc, pk, who, withRange)
		s = card("Visuals", side, title, text)
		master(s, tc, "enabled")
		group(s, "Style")
		choice(s, "Style", { "line", "particles" }, tc, "style", "Ribbon, or particles left behind.")
		choice(s, "Position", { "head", "feet" }, tc, "at", "Where on the body it is drawn.")
		if withRange then
			slider(s, "Distance", tc, "range", 6, 40, " st", "Not drawn when the target is farther.")
		end
		colors(s, paint[pk], 100)
		group(s, "Particles")
		choice(s, "Particle", { "stars", "drops", "sparks" }, tc, "shape")
		choice(s, "Motion", { "fall", "rise", "scatter" }, tc, "motion", "fall drops down, rise floats up, scatter flies apart.")
		slider(s, "Size", tc, "size", 25, 300, "%", "Also the ribbon width.", 100)
		slider(s, "Speed", tc, "speed", 25, 300, "%", "How fast they fly apart.", 100)
		slider(s, "Count", tc, "count", 10, 400, "", "Most particles alive at once.")
		slider(s, "Density", tc, "density", 25, 300, "%", "Particles per distance moved.", 100)
		slider(s, "Lifetime", tc, "life", 25, 300, "%", nil, 100)
		s:Button({
			Name = "Preview",
			Callback = function()
				if not (bt.visualize and tc.style == "particles") then
					AS.toast("Breadcrumbs: particles are off")
				else
					AS.trailPreview(who)
				end
			end,
		})
	end
	crumbCard("Left", "Target Breadcrumbs", "Where the target has just been.", cfg.crumbs.target, "trail", "target", true)
	crumbCard("Right", "Self Breadcrumbs", "Where you have just been.", cfg.crumbs.self, "selfTrail", "self", false)

	s = card("Visuals", "Right", "Enemy States", "Icons above the target.")
	toggle(s, "Cannot Dodge", bt.icons, "NoDodge", "Weave on cooldown or stunned.")
	toggle(s, "Backtrack Hit", bt.icons, "Rewind", "You just hit through the past.")
	toggle(s, "Fast Reflex", bt.icons, "Reflex", "Weaves your swings quickly.")
	toggle(s, "Feinter", bt.icons, "Feint", "Often cancels swings.")
	toggle(s, "Dangerous", bt.icons, "Danger", "Lands more than the model expects.")
	choice(s, "Icon Style", { "glass", "tile" }, bt, "iconStyle")
	slider(s, "Hit Icon Time", bt, "visTime", 0.3, 3, " s", "How long Backtrack Hit stays after your hit.", 1, 2)
	colors(s, paint.icons, 100)
	group(s, "Profile Thresholds")
	slider(s, "Reflex Time", cfg.profile, "reflex", 100, 600, " ms", nil, 1000)
	slider(s, "Feint Share", cfg.profile, "feint", 10, 80, "%", nil, 100)
	slider(s, "Danger Bias", cfg.profile, "danger", 0.1, 2, "", nil, 1, 1)
	slider(s, "Min Samples", cfg.profile, "minN", 2, 20, "")

	s = card("Visuals", "Left", "Hit Particles", "Burst where your hit lands.")
	master(s, bt, "hitParticles")
	group(s, "Style")
	choice(s, "Particles", { "drops", "shards", "stars", "comets", "sparks", "confetti", "embers", "lightning", "shockwave", "mix" }, bt, "hitFx")
	colors(s, paint.particles, 100)
	slider(s, "Count", bt, "hitCount", 25, 300, "%", nil, 100)
	slider(s, "Speed", bt, "hitSpeed", 25, 300, "%", "How fast they fly out.", 100)
	slider(s, "Lifetime", bt, "hitLife", 25, 300, "%", nil, 100)
	s:Button({
		Name = "Preview",
		Callback = function()
			if not (bt.visualize and bt.hitParticles) then
				AS.toast("Hit Particles are off")
			else
				AS.hitPreview()
			end
		end,
	})

	s = card("Visuals", "Right", "Attack Radius", "Ring showing your punch reach.")
	master(s, cfg.radius, "enabled")
	group(s, "Style")
	slider(s, "Radius", cfg.radius, "size", 3, 14, " st", nil, 1, 1)
	toggle(s, "Facing Marker", cfg.radius, "marker")
	colors(s, paint.radius)
	slider(s, "Opacity", cfg.radius, "alpha", 5, 100, "%", nil, 100)

	local function sound(side, title, kind, mute, text)
		local c = card("Visuals", side, title, text)
		choice(c, "Sound", AS.SOUND_ORDER, AS.sound, kind, "Off disables it.")
		slider(c, "Volume", cfg.sound, kind .. "Volume", 0, 10, "", nil, 1, 1)
		c:Button({
			Name = "Preview",
			Callback = function()
				AS.sfx(kind)
			end,
		})
		toggle(c, "Mute Game Sound", cfg.sound, mute, "Silences the game's own sound for this near you.")
	end
	sound("Left", "Hit Sound", "hit", "muteHit", "Plays when your punch lands.")
	sound("Right", "Dodge Sound", "dodge", "muteDodge", "Plays when you weave an attack that would have hit.")

	-- ================================================== Misc
	s = card("Misc", "Left", "Whitelist", "Friends are never attacked and their punches are ignored.")
	master(s, cfg.whitelist, "enabled")
	group(s, "Players")
	local function playerNames()
		local names, picked = {}, {}
		for _, pl in Players:GetPlayers() do
			if pl ~= LocalPlayer then
				names[#names + 1] = pl.Name
			end
		end
		table.sort(names)
		for _, name in names do
			if AS.wlNames[name:lower()] then
				picked[#picked + 1] = name
			end
		end
		return names, picked
	end
	local shown, picked = playerNames()
	local list = s:Dropdown({
		Name = "Players",
		Options = shown,
		Default = picked,
		Multi = true,
		Search = true,
		Callback = function(sel)
			-- трогаем только тех, кто сейчас на сервере: вышедшие остаются в списке друзей
			for _, pl in Players:GetPlayers() do
				AS.wlNames[pl.Name:lower()] = sel[pl.Name] or nil
			end
			forgetFriends()
			AS.wlSave()
		end,
	}, flag(s, "Players"))
	list.IgnoreConfig = true -- список друзей живёт в autododge_wl.txt, конфиг не должен его затирать
	AS.wlRefresh = function()
		local names, sel = playerNames()
		list:ClearOptions()
		list:InsertOptions(names)
		list:UpdateSelection(sel)
	end
	local function later()
		task.defer(function()
			if AS.wlRefresh then
				AS.wlRefresh()
			end
		end)
	end
	AS.uiConns[#AS.uiConns + 1] = Players.PlayerAdded:Connect(later)
	AS.uiConns[#AS.uiConns + 1] = Players.PlayerRemoving:Connect(later)
	group(s, "Who Else")
	toggle(s, "Gang Members", cfg.whitelist, "gang", nil, forgetFriends)
	toggle(s, "Gang Allies", cfg.whitelist, "allies", nil, forgetFriends)
	toggle(s, "Still Dodge Their Grabs", cfg.whitelist, "dodgeGrabs")

	s = card("Misc", "Right", "Whitelist Target", "Adds or removes the current Target ESP player.")
	keybind(s, function()
		AS.toggleWhitelist()
	end)

	-- ================================================== Debug
	s = card("Debug", "Right", "AutoDodge Debug", "Off by default. Logs go to the executor workspace.")
	local LEVELS = { "Off", "Events", "Swings", "Full" }
	choice(s, "Log Level", LEVELS, cfg, "logLevel", nil, nil, { 0, 1, 2, 3 })
	toggle(s, "Movement Track Log", cfg, "trackLog", "Large second file, only for training the model.")
	toggle(s, "Dry Run", cfg, "dryRun", "Decides and logs, never weaves.")
	toggle(s, "Profiler", AS.prof, "on")
	s:Button({
		Name = "Print Profile",
		Callback = function()
			for name, t in AS.prof.t do
				print(("[AutoDodge] %s: %d calls, %.1f ms total, max %.2f ms"):format(name, AS.prof.n[name], t * 1000, AS.prof.mx[name] * 1000))
			end
		end,
	})
end

-- ============================================================ lifecycle

local hb = RunService.Heartbeat:Connect(guarded(step, "step"))
RunService:BindToRenderStep("AutoDodgeAgent", Enum.RenderPriority.Input.Value + 2, guarded(agentStep, "agentStep"))
local unlisten = {
	Packets.CombatSwung:listen(guarded(onSwung, "onSwung")),
	Packets.CombatHit:listen(guarded(onHit, "onHit")),
	Packets.CombatLooked:listen(guarded(onLooked, "onLooked")),
	Packets.CombatWeaved:listen(guarded(onWeaved, "onWeaved")),
	Packets.CharacterSnapshots:listen(guarded(onSnapshots, "onSnapshots")),
	(function()
		local c = Combat.swept:Connect(guarded(AS.onSwept, "AS.onSwept"))
		return function()
			c:Disconnect()
		end
	end)(),
	Packets.GrabTried:listen(guarded(onGrabTried, "onGrabTried")),
	Packets.GrabKicked:listen(guarded(function(p)
		local at = AS.kickAt[p.attacker]
		emit(1, "grab", { k = "kicked", att = p.attacker, victim = p.victim, mine = p.victim == myId, dmg = p.damage, after = at and r3(clock() - at) or nil })
	end, "onGrabKicked")),
	Packets.GrabBegan:listen(guarded(onGrabBegan, "onGrabBegan")),
	Packets.GrabMissed:listen(guarded(onGrabMissed, "onGrabMissed")),
	Packets.GrabSlam:listen(guarded(onGrabSlam, "onGrabSlam")),
	Packets.LootOffer:listen(guarded(function(p)
		AS.onLoot(p)
	end, "onLoot")),
	(function()
		-- Родной cast() шлёт СВОЙ claim на открытии окна скриптового удара (по текущей позиции цели, сфера вдоль yaw) и закрывает окно:
		-- в логе nativeDuring 87 из 103 скриптовых ударов, а форжженый claim после него не получал хит (~половина "none"). Пока ждёт
		-- форжженый claim (pendingBT) — родной глотаем: окно остаётся нашему claim'у с откатом
		local ck = Packets.CombatClaim
		local claimSend = ck.send
		ck.send = function(self, v)
			if not AS.forging and clock() < (AS.eatUntil or 0) then
				emit(1, "nativeDrop", { why = "lateFeint" })
				return
			end
			if not AS.forging and cfg.backtrack.dropNative and #pendingBT > 0 and clock() < AS.scriptUntil then
				AS.nativeDropped += 1
				emit(1, "nativeDrop", { pending = #pendingBT })
				return
			end
			return claimSend(self, v)
		end
		return function()
			ck.send = nil
		end
	end)(),
	(function()
		-- любой наш weave (скрипт или клавиша игрока): помечаем замахи, окно которых ещё не кончилось
		local wk = Packets.CombatWeave
		local classSend = wk.send
		wk.send = function(self, v)
			local now = clock()
			for _, sw in swings do
				if now <= sw.tRecv + sw.we[sw.nWin] then
					sw.weaved = true
				end
			end
			return classSend(self, v)
		end
		return function()
			wk.send = nil
		end
	end)(),
	(function()
		-- хук CombatSwing.send на экземпляре пакета (метод в метатаблице не трогаем): pitch подменяется один раз на скриптовый удар
		local pk = Packets.CombatSwing
		local classSend = pk.send
		pk.send = function(self, v)
			AS.swingKind, AS.swingIndex, AS.swingSentAt = v.kind, v.index, clock()
			local deg = AS.swingPitch
			if deg then
				v.pitch = mfloor(clamp(deg, -CC.Pitch, CC.Pitch) * 100 + 0.5)
				AS.swingPitch = nil
			end
			return classSend(self, v)
		end
		return function()
			pk.send = nil
		end
	end)(),
}

-- текущая цель TargetESP в вайтлист / из него
AS.toggleWhitelist = function()
	local m = AS.espEnt and meta[AS.espEnt]
	local pl = m and m.model and Players:GetPlayerFromCharacter(m.model)
	if not pl then
		AS.toast("Whitelist: нет цели TargetESP")
		return
	end
	local key = pl.Name:lower()
	AS.wlNames[key] = (not AS.wlNames[key]) or nil
	table.clear(AS.friendCache)
	AS.wlSave()
	AS.toast("Whitelist " .. (AS.wlNames[key] and "+ " or "- ") .. pl.Name)
	if AS.wlRefresh then
		task.spawn(AS.wlRefresh)
	end
end

AS.wlSave = function()
	local list = {}
	for n in AS.wlNames do
		list[#list + 1] = n
	end
	writefile("autododge_wl.txt", table.concat(list, "\n"))
end

-- кейбинды: F6 — стиль бэктрэка, F7 — стиль TargetESP, F8 — круг радиуса (cfg.keys)
unlisten[#unlisten + 1] = (function()
	local STYLES, ESPS, LIMITS = { "ghost", "box", "both" }, { "stars", "circle", "starorbit" }, { 0, 0.45, 0.6, 0.8, 1.2 }
	local HITFX = { "drops", "shards", "stars", "comets", "sparks", "confetti", "embers", "lightning", "shockwave", "mix" }
	local function nextOf(list, cur)
		for i, v in list do
			if v == cur then
				return list[i % #list + 1]
			end
		end
		return list[1]
	end
	local conn = UserInputService.InputBegan:Connect(guarded(function(input, gameProcessed)
		-- F-клавиши часто помечены gameProcessed (CoreGui/горячие клавиши Roblox) — для них важен лишь фокус в текстовом поле; клики мыши
		-- по UI игнорируем
		local ut = input.UserInputType
		local mouse = ut == Enum.UserInputType.MouseButton1 or ut == Enum.UserInputType.MouseButton2
		if UserInputService:GetFocusedTextBox() or (gameProcessed and mouse) then
			return
		end
		local k, bt, ft = cfg.keys, cfg.backtrack, cfg.feint
		if ft.enabled and mouse then
			local now = clock()
			-- второй клик подряд, пока замах ещё не дошёл до окна claim = отмена (первый клик и так запустил punch)
			if ft.double and now - AS.lastPress < ft.doubleWindow and AS.cancelLeft(now) then
				AS.cancelSwing("double")
			end
			AS.lastPress = now
		end
		if AS.hosted then -- клавиши задаются в UI; прыжок-макрос всегда на Space
			if input.KeyCode == Enum.KeyCode.Space then
				AS.jumpMacro()
			end
			return
		end
		if input.KeyCode == k.bait then
			AS.bait()
		elseif input.KeyCode == k.spin then
			AS.spin()
		elseif input.KeyCode == k.assist then
			local next = { smart = "always", always = "off", off = "smart" }
			cfg.assist.feint = next[cfg.assist.feint]
			AS.toast("Assist feint: " .. cfg.assist.feint)
		elseif input.KeyCode == k.strafe then
			cfg.strafe.enabled = not cfg.strafe.enabled
			AS.toast("Attack strafe: " .. (cfg.strafe.enabled and "on" or "off"))
		elseif input.KeyCode == k.grab then
			cfg.grab.auto = not cfg.grab.auto
			AS.toast("AutoGrab: " .. (cfg.grab.auto and "on" or "off"))
		elseif input.KeyCode == k.kite then
			AS.kiteHeld = true
		elseif input.KeyCode == Enum.KeyCode.Space then
			AS.jumpMacro()
		elseif input.KeyCode == k.style then
			bt.style = nextOf(STYLES, bt.style)
			AS.toast("Backtrack: " .. bt.style)
		elseif input.KeyCode == k.esp then
			bt.espMode = nextOf(ESPS, bt.espMode)
			AS.toast("TargetESP: " .. bt.espMode)
		elseif input.KeyCode == k.whitelist then
			AS.toggleWhitelist()
		elseif input.KeyCode == k.farm then
			AS.farmSet(not AS.farmOn)
			AS.toast("AutoFarm: " .. (AS.farmOn and "on" or "off"))
		elseif input.KeyCode == k.hitfx then
			bt.hitFx = nextOf(HITFX, bt.hitFx)
			AS.toast("HitParticles: " .. bt.hitFx)
		elseif input.KeyCode == k.icons then
			bt.iconStyle = bt.iconStyle == "glass" and "tile" or "glass"
			AS.toast("Icons: " .. bt.iconStyle)
		elseif input.KeyCode == k.limit then
			bt.maxAge = nextOf(LIMITS, bt.maxAge)
			AS.toast(string.format("Backtrack limit: %.2fs%s", AS.maxAge(), bt.maxAge == 0 and " (default)" or " (test)"))
			emit(1, "rewindLimit", { maxAge = r3(AS.maxAge()) })
		elseif input.KeyCode == k.radius then
			cfg.radius.enabled = not cfg.radius.enabled
			AS.toast("Attack radius: " .. (cfg.radius.enabled and "on" or "off"))

		end
	end, "input"))
	local released = UserInputService.InputEnded:Connect(function(input)
		if not AS.hosted and input.KeyCode == cfg.keys.kite then
			AS.kiteHeld, AS.farmFace = false, nil
		end
	end)
	return function()
		conn:Disconnect()
		released:Disconnect()
	end
end)()

ENV.__AutoDodge = function()
	hb:Disconnect()
	Combat.reach = AS.reachOrig
	AS.fx.sound = AS.fxOrig
	RunService:UnbindFromRenderStep("AutoDodgeAgent")
	AS.panelDestroy()
	visDestroy()
	agentStop()
	for _, f in unlisten do
		f()
	end
	table.clear(threats)
	nThreats = 0
	emit(1, "end", { stats = stats, dropped = logDropped })
	flush()
	-- последним: farmSet(false) зовёт игровой Move.face, а после него поток урезан в правах и Instance уже не трогает
	-- (панель не удалялась: "lacking capability Plugin", и выгрузка обрывалась на середине)
	for _, c in AS.uiConns do
		c:Disconnect()
	end
	AS.wlRefresh = nil
	task.spawn(AS.farmSet, false) -- отдельный поток: выгружающий (лоадер) права не теряет
end
if cfg.farm.enabled then
	AS.farmSet(true)
end
emit(1, "boot", {
	cfg = cfg,
	weave = { time = WEAVE.Time, every = WEAVE.Every, dash = WEAVE.Dash, speed = WEAVE.Speed },
	combat = { reach = CC.Reach, radius = CC.Radius, shoulder = CC.Shoulder, lenience = CC.Lenience },
	hitbox = Config.Hitbox,
	rtt = r3(rtt),
})

-- для лоадера (Syllinse): он зовёт возвращённую функцию с (Lib, Core) сразу после запуска чанка
AS.unload = ENV.__AutoDodge
return function()
	AS.hosted = true
	cfg.logLevel, cfg.trackLog = 0, false -- у пользователей лоадера файлы не пишем (включается в Debug)
	table.clear(logBuf)
	return {
		buildUI = AS.buildUI,
		stop = function()
			if ENV.__AutoDodge == AS.unload then
				ENV.__AutoDodge = nil
				AS.unload()
			end
		end,
	}
end

