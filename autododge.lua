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
	chance = 1, -- доля замахов по нам, на которые реагируем (weave и уход)
	fov = { enabled = false, angle = 180 }, -- реагируем только на тех, кто в этом секторе взгляда камеры (град)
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
	profile = { reflex = 0.30, feint = 0.35, danger = 0.5, minN = 4 }, -- пороги иконок профиля врага (Reflex: реакция с; Feint: доля отмен; Danger: сдвиг atkBias.b)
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
		approach = true, -- цель вне досягаемости: идём к ней ВО ВРЕМЯ замаха (ходьба 8 ст/с), claim уйдёт с уже сокращённой дистанции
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
		downFor = 1.42, -- после слэма сервер начинает принимать урон по лежачему с ~1.35с (замер по 4275 слэмам, Grab.Down = 1.4)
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
		double = true, -- отмена вторым кликом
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
	-- свои звуки попадания и удачного уворота; replaceGame: глушить игровые звуки удара/уворота ближе muteGame стадов
	sound = { hitVolume = 3, dodgeVolume = 3, replaceGame = false, muteGame = 9 },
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
	backtrack = {
		enabled = true,
		dropNative = true, -- глотать родной claim, пока ждёт форжженый (скриптовый удар)
		maxAge = 0, -- 0 = MaxRewind - margin; > 0 = тест лимита отката (с), см. AS.maxAge
		extrapolate = true, -- бить в прогноз (серверное «сейчас» на момент прихода claim'а)
		lead = "auto", -- у бегущего: false = сначала прошлая позиция, true = сначала прогнозная, "auto" = по ситуации и попаданиям (AS.leadFor)
		leadSpeed = 8,
		slack = 0.35, -- предпочитаем точку с запасом до края досягаемости (стад): на самом краю удар срывается от джиттера
		margin = 0.05, -- запас под MaxRewind (задержка кадра/флаша не должна вытолкнуть нас за кламп)
		visualize = true,
		visTime = 0.85,
		ghostRange = 12, -- дальше (стад до цели) призраки скрыты и не стоят ничего
		ghostCount = 5, -- призраков всего (1..10): прошлое и серверное будущее делятся по длине окон; цена линейна (4 шт ~ -30 fps при 100)
		ghostHz = 20, -- частота обновления поз призраков, Гц (замер 4 призраков: 30 Гц -> 10 Гц = -0.8 мс)
		ghostAccessories = true, -- клонировать и аксессуары (+draw call'ы)
		esp = true, -- TargetESP вокруг цели
		hitParticles = true,
		icons = { NoDodge = true, Rewind = true, Reflex = true, Feint = true, Danger = true }, -- какие состояния врага показывать
		ghosts = true, -- постоянные призраки истории цели (0..MaxRewind) + прицел "куда бить"
		espMode = "stars", -- TargetESP: "stars" (звёзды кружат) | "circle" (Jello: кольцо от головы до ног и обратно) | "starorbit" (звёзды на орбите, соединённые тонкой линией)
		outline = true, -- Highlight-контур цели (-2..3 fps)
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
local MODEL = {
	delta = 0.25,
	w = { -0.3827, 0.0754, -0.1947, -0.3604, 0.0572, 0.2419, -0.2459, 0.0659, -0.2387, 0.1706, 0.2820, -0.3622, 0.0542, -0.2269, 0.9788, -1.3461, 0.6585 },
	b = 1.0001,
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
local AS = { wAt = {}, swAt = {}, lastSwing = -9, lastPress = -9, hitByMe = {}, foughtAt = {}, farmFace = nil, faceCur = nil, faceAt = 0, follow = nil, farmOn = false, lockKind = {}, wObs = {}, fastWeave = {}, cloneCount = 0, nativeDropped = 0, forging = false, grabAt = {}, swingKind = nil, swingIndex = 1, swingSentAt = -9, cancelledAt = -9, react = {}, scriptUntil = 0, sweptAt = -9, first = 0, claimed = false, forged = false, target = nil, targetAt = -9, punchAt = -9, wasReady = true, pinEnt = nil, pinUntil = 0, facing = false, prof = { on = false, t = {}, n = {}, mx = {} } }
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
-- опция replaceGame: игра играет свой звук ровно в тот же момент, и наш под ним хуже слышно — рядом с нами заменяем
AS.fxOrig = AS.fx.sound
AS.fx.sound = function(name, pos, ...)
	local kind = name == "Slip" and "dodge" or (name == "Hit" or name == "HeavyHit" or name == "HeadHit" or name == "BloodHit") and "hit"
	if kind and cfg.sound.replaceGame and AS.sound[kind] ~= "Off" and typeof(pos) == "Vector3" then
		local l = Repl.getLocal()
		if l and l.root.Parent and (l.root.Position - pos).Magnitude < cfg.sound.muteGame then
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
	local z = MODEL.b
	local w = MODEL.w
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
		local kindName = p.kind == 2 and "Heavy" or "M1"
		style = am.style
		local set = style.windows[kindName]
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
		kind = p.kind,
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
	-- решается один раз на замах: вне сектора взгляда или не выпал шанс — по нам не реагируем ни weave, ни уходом
	if inRange then
		sw.ignored = math.random() >= cfg.chance
		if cfg.fov.enabled and not sw.ignored then
			local look = Workspace.CurrentCamera.CFrame.LookVector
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
	if p.attacker == myId then
		AS.oki = { ent = p.victim, at = clock() } -- наш граб попал: дальше добивание по лежачему (AS.okiStep)
	end
	emit(1, "grab", { k = "slam", att = p.attacker, victim = p.victim, mine = p.victim == myId, dmg = p.damage, fl = p.flags })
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
	["Ring#1"] = { [128] = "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" },
	["Ring#2"] = { [128] = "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" },
	["Ring#3"] = { [128] = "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" },
	["Ring#4"] = { [128] = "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" },
	["Ring#5"] = { [128] = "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" },
	["S0#1"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAGoElEQVR42u2b/VIjRxLEf9loQegbzNkPcK91D3svc46wF4PQxwhYqfP+6B40Gs8ANgLhXU3ERLe0oqXMyqquqp7Vf/xffuQr8INfRwKOBBwJOBJwJOBIwIEumUuZyx+WgID6AfUP+Rs6B1UA9A7tAh9NQG+XAOXXrhNRfE8E9HaNvvPivOn92t8U/1QCejVwOyCDGQXUzfNxFLMaUa6tU/xTCGgDvjMKDUsFCA3Bi/zvfmHd4jMT0KsBbSOBgPoqFYD6G6ya9etj9TuKz7gN9iqgq3eoj8FcCPqC83z3g7lo+mzLmr3PpoAm8LS9F9BISQGlC/QDGkU8r1jbNcu/ixI672j5phuZodAwQK+MAQF6EQ1ljyzmNQLcQMbeSOh8APgdGQc0EQySApKU09yDgCYbXNRAx1f8huIQBPReCfppHswkoFHI4Lcu4F5AfcPI9iqKac3qL5Hxt0no7C+rbQ96CSPdgC4CDCsK6FcUsArwaPQY7QfEfY2AmNeqkuBDxYDeCwGvCj4AOkFXOfgNQ8oBBmUqnOX/YPgW4NsJrDf41wrAKnhVwOutKujs0fJNbhDStqefk+9rnMBrkG4GWQEDwUOAb4ZNgGizifLvle+KLbnFm5TQeaP1aQNdAf+vE3QR0DjASOkehqSAQdoFPDA8KoMHRSBiHOWvDb+hTQl/WQX7UECrEoL1cwLPJMBYWxcY5VS4VMAwwNqwEcSAc9ATGEX5t5bvaMoUP8QF9Cx4080+P8mWHytF/1GaMxKMAxolc/q+Yn1HcNiuHWRONvgasXqGhL/lCp035PpNZWy51V1kK2fZb8EHNM6xYCwY51rgIfu+wQYRQQELFARB0In2bRS3DcZwZf6X3KCzL/nLDLPFR2mre4r2WfY74CeCidAk7wKPAcWt5a20JEEQIpwIvgidyj6PeOpUPr/ZDd6cBwQnKZc+nZOcwTbak32eUQk+wEVAlz06PwEs+bbetTwqgTuDj/BFcCroBtSzPYx41qCI9ycguLRqSmZSMUNP2wyvn/f5QY72Qz0pgElAlx3C1ZW7XwAetLlaEwFLqAq8E+HUcCZ0ZnyeMkb3IxoGPLa5jHhpPI/ibu8EyFxWUtee4Dygbipjn8ayrO3leT9/9mm/zyoYC016dH66cvfLvxmVoat7rftfCtYd49OAziLuGvUDXhgtjAujpfHKqDCs0pyV8b1hFZ3G9FmKiJcWN8eDkbcowOJmg28q3VsFM253AZdjdgEPhIYR3wf0IPy45Nv6QZsrTBfgf1rer4nXEd8YphHfGe6M5xEWxguncWkojJcxj4ZlzQX87rtAamB6scEK5iI1MzTMOX0ubPQgeDA8BlgLNmmrUwR7TeRa978AZPB/RLiNeOpEwCzimWFuvIh4blgksCwSOU9B8DVl8/vsAlHcRTyXPQpoYhilqi4VNlvgxACOZYaHVbDu5EToJoO/Nb6L+C5mBWQi5lkNCfR2G4yH7AhV919bzDe4sL0yeqwWNsoZHti5pJNQMD7NC01Ly0c8jXCXrO9ZhFl+fxZ5SoQ2Df2CDyGgqGWD9ZLUUUyj/XAC67KwCXjH8iFVOycBnWUF3FUtn1/PynnE00oq7AZDVOcfUgy5lobu3uJ+g3+12WSZPlkeJEEwnETczYtln69a3tMI0w2+zcVQfKZP6ENlgm4lARzl33Fp+ZTbe5vadpxPhsuAlny+tDzTDb7J5bBfAP+hMaConf7U21a1IOmvuOwVpMImWZ/TkE+D0lZHDnjMIr7Llv+a16zfbQooDqGA+vxPDcwo/yZzUi1sDGdGi6yAxXary4Ewyd4toF9ql787AUXDqe9zDUxt8LWgsy1sdObUAifv7/PSFTb4ugK6PjZZ3ofuCrvWrqo3MIVYRftW6FRwanxutMwKWCYSmEd8W4n2deBxX5bfBwHFM2d0TQ1MRXEr+zyXtH3jVWaviHhZy+zaQDfdxaFOhopXHFTukBHxNKCecd+o2FWApznJ4RWg3wx+Xy7QRoKbzgYtZqmZoaFhlRkqjOc5vXULAewb/D5jQJ0EN/Ttn9wh4lnA460LJPlX5E4LaPYJft8PSLykhKcxiluby1IBhmWttdVGAvsE/x5PiLQpoT6Sa/j7ct4CumksPvszQkXTI3F16+ZSt3SBeUMW+a7AP+IpsToRO3EhirvorIA/NzP9PTwm1wSgV0O5ailoiu/1SdFilwAXHw34Uz0r7AMC/xQE5Oj/4xLw0qEFx/8xciTgSMCRgCMBRwKOBLzn9X9zfhoJCz5OdgAAAABJRU5ErkJggg==" },
	["S0#2"] = { [64] = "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" },
	["S0#3"] = { [64] = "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" },
	["S0#4"] = { [64] = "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" },
	["S0#5"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAGEklEQVR42u2bbVfaWhCFn4lIeQetbf/+/Wv3S9fqy1UUDIiQfT+cSTjEBGwFsRXWOishSMLes2fOnpNo//4j3vMr4Z2/TgScCDgRcCLgRMCJgOO9Ln28UwKMLkb3mD+hcWQCOgDo/RDQqSSgfBzSv4mAzgbkTQLalcc3v5P+qQR0SuDK4AcGLQAZQ8RdiSiVzpP+KQTUAd/cGv1CAUYfMfXPteO86VsmoFMCarUqCDNAq9jf/BtVbONrpG9xGuxEoOORPNkaF0AXaPvo+rGk5jvl0XlrCqgCT+0xY2BBAW0AM7oyBohJFG2VIn8QJTQOGHmrJCDkft+nwHYxHYZjOQkxAaogY28kNF4B/KaMjRFGz2tAJ6oHPYwRIi2Bzp7xG9JjENB5JuikBD7IHzqRD+gUaWDMEONS1HeR8dskNPZmarcVvbBtYVxg9CEowEIhREYXMcNYYCwQD8C8REDm54pJ0LFqQGdHwYvBh/2EK49+XgN6UQr0MB4MHmU8krAk42sEMAZvEXh7qQoae4x8VRokPu19xhiZMYzAhxERADyasRJkGCvE9+haWY23eJESGi+MPrWg1+A/kXBBAD8ABhh9gx5hYNBTkP4KIwMyEjIyhPhR8RvqlPDLKtiHAuqVYHx28Hn0B8V0lyshnxphibECMgMJ5KI3xLeaa1Q5xVdJAdsBvuU5P8IYRuAHGEMLKsgVAcbcxEoh+gp1ERRqR4I4I+MnMNtCwm+lQuMFXr+qjc2nugsveDHwQUTGsNgPaB8wVkXk/VzmaSVISGggbhA3FcFQtP9LadDYm/yDpEe5vItqTyH3GPwIYwSM/AwLz/115Nd9Q2LiTOIc0US0EWNvn1+cBo09OIA4t3tucnpRte977z+IwF+YcWlNPgKwYCnbjLzMpS/OgHODc4ymRAvRQfQRdxWKeAUC1oC7QNdyW7t2eLm17dmajCL6ZlyScHXW4xxgOebKAAlDAbgF4A0ZTcQHH20LpqmL6EsMgUvEPWKCuD0EAZesAXYw2hZcXdv7+bZb2nb0ef73PVdDr6gJMLImH896nDc+FddoraZ8YUHDo/yBEOmuwRQxRaSCe8TM+4WZiRkwQ8wRMxG2iNTHPXB9ujHyQgVcI649QzuE/BxuSwFVp8Dcq/2CBcvlmCt8TXA5Zk7GT4XrjBG3PiZaK2DqEU1d8qnC+/tSCujws0AoPlOv/hcqF8HQ2DxgPMhYAEsLLm+FkclCtV9N+eK+7qcy/vNpboy4Fdz5dSYOfgJMFcBO/XheBJ/TNh9oFvBIeWEcORkLg0fg0e3tShYcXj5dSRiLcH2P/I2PW0UKIBAxUQCcg86nweyYK0Lx/Cv/cSkW2lpZaGwKb+8mx/J5RCQYTT/TuIj8OgVyBdxp/T43QquK9YJXISAtuUE96coCgAcSlgrANyOfO7xgbj5EKoojfxsBv0WMIyusikDE+6/SDKlkQ8tjTsZXjBUJ2Ubk3eRYMDmtnADP+dso6mMHfuPNULZlnVDHcoLaQoIQ38lCV6fI27u7ayC/M7zO7UkU+TEZ194Oawf4V60BaenuT3nZqkzRDzLv6tzbI85kNI1wN8inurzgBSWEyP/wc5ZHnQLSYyigvP90AVN8Q5wJlz6cu7Wd+uf5PD8poh9krxrQu5bLD05AWnHXd9sCppHxk4SG5I1NICCNCMinujsveFl0Lu2IvI69KqzSclV5AdPcs98gmoQGpy2492/fQ2FubqJqXwae7Svy+yAg3XKPLqtcNQoEtCVahWP0c7nDi51dHeiqkR7rzlD6jBuVm2SE/O54S5sWCghpMHaTwzNAvxj8vlKgjgRV3hsMUe4j+i51vHWduL1VDQHsG/w+a0CZBFWs26/TIcz1Q+/nKeS/ljs1oNkn+H0/ILFLCettyPPLQgGhpb2pmVKpICB9q0+I1ClBT5awQ9Tn0SygLeDjbfrWnxFKax5924xuyPlZsf/URR4U+Gs8JVYmYrMuhAZoXnSD9b4i/dOfE0xrH5Rc+wD9zQ9K1gNT8T6F9/issI4H/K0QcP++Cdhx04LTf4ycCDgRcCLgRMCJgBMBh3z9D4TTXWx6Pg07AAAAAElFTkSuQmCC" },
	["S45#1"] = { [64] = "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" },
	["S45#2"] = { [64] = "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" },
	["S45#3"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAHQUlEQVR42u2a248UxxXGf6f6shcGG7CQEQ5aIYSsQEISxEMkR7wl/pfyrzmR8mA5kh8Qji9gWRayVga0GC2ws7Ozs9Nd9eWha2aH3undubGbyNNSqVez3dV1vjrX75T9/V/i13w5fuXXEoAlAEsAlgAsAVgCsARgCcCJl8Gl/xehpllrOumDgleJseHF5hxrW5/wue6sH5h2jVOZgBebqePWDEIPhk04Rt+Z+Eodt6bdoKl9QBl4nDnuTSH4QChXE9LVhjU8OxEQmeNeGXh8Kk6wCDzIE+5PKLg1CD7p7ycCkSfcLwIPTjUK9D2fryR8CrRqwo/bSTdmZ5s04Lh3rAZCayXh077n81nlSOfxtgeef6+m/LXveRjEy5FFUls0x9xH/OzwbrX7ES1zxuU84W6v5J/zyDAXAECn73m4kvCXIvCND7wQ7DeAMA0Ag7vejm7IYD1xfJg57hx4vgA6ZwkAQbwsAt/kCX8u4HEQ2168AvrHAGDN0fYIAIORJ8YlZ3yQJdzqe76MWsdZArAOmA+8KOBxnnCvCPxg4oLEbhAdwd4EWtC0+zI454yWGeedcSFzfNz3PPCBFyM+oXsWAAwdnmA/iO0i8EOe8Kcy8GMQbRNdiZ6gJ9EXHADFCRqQGayYkRusmrHqjHVnvJc6bvY9XwWxXTO1mUGY2wQGO+nFKxMXysCPmeOPZeCJQUfGvkRfRl+iBHxlOYSRHTc7jAaJGalBHkFYc0YrddwoAv8J4k00sSYHeSoArI9R635U+3YZeJIl/KEM/CSxF6AHFDJKqQKgZu/DEGhGYtW6MmesmnEudVwvPF8H0ZbYjf6l7khn0oJ0/rrjcATRMdE16JSBnzLH78vAphndaAIlhpfGA2AWNQDSuPvrqWOjCHwbRCeIbhCdMY5Up6kB603xXrAn0Ytqv1cGNvOE35WBnwPsq7J/L04EIHPGWuq41vd8J7En2I/+ZK/2fc3jCxahAXUQehL9AD0zumXg58xxuxTPogDlcQDE3V9NjY+KwCNBN2joRHs1rdO8viCdU/WPmMHA4QFFBGK/FM8yx+0y8FzQV+UIxwGQGOSp42oReBRUOVCgUOVjxuUWGhNO3xkA6zXbq4czExxIlDLKuNuFRK8MPM8SbvvAloxCehsAM8wgSxxXCs+jqC1FnKOUKGMYtTGbMQrkVGaQLlL9B8Ui4CU8ho82Xwr6PrB1foXbnT4vBWUNgLSVc3n3gEdRSwYh08fI4ePcLNIMFpUH1BcVgCBV8T4OL6Po9Hn5m/f47fNdXlNFAzDc1fNcfNrm+6gxXorvV88Mhp2QSp+qD6BpQTUnNxwSEpTPd3l99woXN3eq5zfeh4dbvJYoR0zj7XeJYI0HfGYtWKQG1HP75iHC5g787Ub18D+eABoPWm2wyN1f0uLvQAPUwAO8PQy38X7c+WgC2/s4dCJZyiLy/0UAMGpzdeICa+D2zCpvf/U8Fx9uHTrB7f2hE9wysHFA2FFt1Rj+4Ew1YHRBLhY2oyMxyFo5l5+2+T5Whopv2tM2WzEM/hKfdYOBhpXiWMDPygSatCCLJW0C1TCq8jZxXIlx/mgiBLZ7wC+J40rwbMeKMBnOJZI4t1/U7s8CQLeWDapelUUyI41CpwaZGaup42rhY5KjMamwqlQ4eLZjKvzaRDacx0hNrEQihIZKUKdVDKmWhh5SWFUZm1MJnjtjbVjYDIqhpnK4Uvm0CLxOjY9kvBHkVEDkZuRj8gTmMYt0AXZvNQ5vNQq+Guv5a8PC5jBNbgQASExkMt6kjmvBs+OMVUFuYnWR6j8rAN2R5sRo9iWDc1YJvhaZnI2+5zsxQohMAgCkgjx4diIh0jaxZsaqiXOCdoMGdM9CA4Z/O6MVCcxW6rheBL6V2AuKlBgnUGIaocRUUWJFoJ06rku0BesyWl7sLCoizApAt9aiMiobPR/Z2xuRw+tEJqcfnd/JpKgOSdGo9msS7dRxQ4HdYLQRORU5onl2f5F5gGLT4kLquBnZ23aYlRZXpMVV0eKCdQV2U8fNIDqJccmLZ2edBwy1wKpe3QexafFVEG/maIz4qDWVUxXnZLSC0Q6ikzk+jnO/inPrrBojQxASx4exXfVg0a0xQduLHVS1xiR2s4RboqLf5xF+ISbgjMuZ407f8+U7ao4ORs+LZ3Hn25njTjSzzbMEoJUn3D3wfFFrj2sMbz8LAEeKHsFeGXgSRDu2x7eZo0M8FwArCZ/E/nznmENQTf1+OyGlbWqVi4oq3+yVbK8kfHLg+ezUCZE84X78cKfmE0Z3LDTcNcLzhTG/N71Td3idA89nxxzXeTcAZI57xxxL6Y4BQmMEn/T3UcG7Tcd1Jjy4NT8AqePWhAeS6kCEBoFDw/9OFJzawa0ZjvBN5wMSY2OGo2jd0zooWQYeT3tQMp3m+Omcp0SZN2Yz4WFOg0uCVws1gUkn/F+4plnr8rT4EoAlAEsAlgAsAVgCsATgV3v9F34PcF7LSbzwAAAAAElFTkSuQmCC" },
	["S45#4"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAHVUlEQVR42u2aXW8bxxWGn7M7S1GUUsg2nNgJUiMIDCNy67aBL1qk8F2Rf9gf0X8Q9C5I0VwYaZrUMoLACJTAiT8gS6YoiuLuzNuLnZVXa1Lml6UW5gKDpajdwznvvOdzxv72V/EmXwlv+LUEYAnAEoAlAEsAlgAsAVgC8MrLjIv/L0pNM1c36YMSzyzhmgLbc8ytM+Fz/ZmVn3KOU5mAAttJyuYMSlfDJhz1dyanc8rmtAs0tQ8Inq3UcXsKxSulkoaSSWPYmGcnAiJ13A6erTNxgr7grsu4M6HiNkbxSb9/JRAu444vuHumUaDI+dy1+BRYbyg/aiWTESs7jgGnvWMNENZdi0+LnM9n1cPN422LIf/IVvhLkfOVAk9rk6QxaU65H7uY2t0a95dYZgmXXcbH+RF/n0eHuQAAekXOV67Fn33ON8HzGDgcA8I0AFT3uvIVGJ0k5Z0041Yx5Augd54AoMBTn/ONy/ijN7ZCYEeBZ8DwFABsnLgRAFSjZQkXk4RLqWOzyPkyso7zBKADWPA89saWy7jtC74LxobEvkQPcTABC8atvjDWzFg3460kYSN13Chy7ka2VT6hfx4A1B3eYQjs+ILv0ow/UPC9RFeBPjCQGCCGEkdA/goGZGasYLTMaANtS+iY8avUcd3n/CsEdhqmNjMIc5tAtZIKPAvGBgXfu4zf+4IHMnoSh1YqPzQoEF4QKIdqTEgMEowUcGa0IgirZqynjg+LnK9DYC+a2DgHeSYAdEbQehhp3/UFD9KM34WCHyQOJAYmckUA7IXyaviFBCM1cBiZGW0z1hLHBz7n3xJdif3oX5qOdCYWzMuAE05OoqdAX0YvFPyQZvw2FGxL9CsGSHhOAcBqDDCjkziu+Zxvj2WL3ghHqrNkQGdsvC8d3kDiUOIgFGynjt94z09WfpebRRNQAwDDrEx6UjMyjNU05X1f8J/IokNg0HCq9bxhJhYsggE0WDCINj+Q6HvPT6njZvA8RAyAwkSQnQTAShCSuPrtJOU9X3AvsqdyooMG6zSvL3BzUv/lZKdyeCKP98PgeRhB+FliiOENFFlQql6+n5rRSlLe9QX3KFkzJMpCI3MLjQinrw2ATsP27KVoII4MCkERbT5HDILn59RxMwQexe+ENUzAyJKEK3HlBxI5URalrKNRv9nwJVOZgVsk/ePfOcIjvIQ3w8fJD0PgUbvDzaNDnkoUJ0zAcCurXB70uadypQsoZVTyYg7BIs1gUXnAST8AIYa6IAgmAoaXyI8OeXrhHT7ae8JujAYAycbbXNh9zP246h6V71KTMwJszisPGLf6x32T4zAnJEOVzUsUe0/Y/fVHXNj5pXz40lX48T67EkUVHfTCR1QjnBKCZ2bBIhnQzO1Pjhc2LyDs/AKbfyof3vrny6CNlDHa7yzb4udaDo+p6V9uadnJTtGlq8crz6WrcLBX6/wYhka2xVhE/r8IAOo2pxGTOqGM1T8bbuNtLvx4/4UTPNg7doKPFJU3MJ0EIhnTO9A8wLgFr74AWa3XFyu84xR3ZZXL0dufCIO7j3kUw+ATQYqRmEhUk6PxgJ+LCYxjQYaRYqSxsDkubpKEKzHO581aQIYN+jxJEq4osCPhImipojwgA/yiVn8WAPqNbFDNqsyMFcBZKdtZLGur9DYmOZ5mKixMkCqwk6S8K7GLkUmlLJWyVmJRxJhKUGdVDKmRhtZbWK3YzMjifbVW2AwoewJB9RXUi2JIwknsJinvebFnRktRlozWiBDJPGbhFmD3J0Awo121s8zoxJK2KmxyGF0OyzBT6SswMi/20pT3vXhuRltRphZI/1kB6Nc2J+zERIw1oB3bWGuJ41qs5/tVfj+2IVKaQGJGKpU+w4vnieOacrpmrAraGGuI7hgG9M+DAXX7X48NzPXYxvq2aolRa4md1hFSbIlF2reV000cHyinawkdE+sSz1lQRJgVgH5ji8qAlhlvxe7th7GH15M4rHoETNgUjQ6vFWm/qpxu6vhQOftmdAUtYNAA4Vy7woqbFhup43qR8/UsbXHV2uI1m29bQkc5+6njOiWoFxV4eN55QJ0FnbhjcyP27ffm2BjxkTVlRWismVg3o4vopY4bEvu+bI0fzLP6i2BA/3ivrtyuurvwrbGyFf5c0JK4KLGfOjYlusHzYB7lF2IClnA5zbhV5Hz5mjZHqzFQ4KEPPJPophm3opltnycA6y7j42LIF43tcY3o288CwKii5yB4Hkh04/b4DnPsEM8FgGvxSdyf751yCGrcfr+9IqUdt1UuoK/Adn7EjmvxSTHkszNviLiMO/GHew2f0GxjjbpXn+tjkneaDq9XDPnslOM6rweA1HH7lGMp/RFAaITik35fV7w/7rjOhAe35gcgSdmc8EBSE4gwRuEw5n+vVJzGwa0ZjvBN5wMs4doMR9H6Z3VQMni2pj0o6aY5fjpvyJk3Zk96mNOMixLPFmoCkwr8X7immevytPgSgCUASwCWACwBWAKwBOCNvf4L8CqCin+44k4AAAAASUVORK5CYII=" },
	["S45#5"] = { [64] = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAG80lEQVR42u2a228b1RbGf2suruME1KaKWlFVFQKETnooF/UBCdQ3xL/Jv4F4QyDxEHFvEIIKRaioJXLSOo5tPJePh9njjCczie1xk3NUj7Q1vs32Xt/61mWvvWzvM/EyXx4v+bUCYAXACoAVACsAVgCsAFgBcP5lbP7fSDXHWoOZJxUHeNwhZa/B0joz/m7QQKVzrXE+E0jZw2d7AaHzYTOO4jOzXz7b8ypofh+QsEvA/TkEz4XySkJ6pWE1v50NiID7JOxejBOM2bGQBzMKbjWCz/r5uUBYyANidi40CijiSwv5FNgoCV+lSa9Cs3UMOOsZK4GwYSGfKuLLReUImjhbRXxtLT5RxLeI/cIiKS2aM+4nbvbkbqX7aZYZWxbygcZ80USGRgAAfUV8ay0+VsyPJDwFhjUgzANAftdUcMved/C5YQH3NOYroH+ZAIDYV8yPFvKhjF1SuqQcAOMzALDa2U4DkI8WHpt4XLeAbUV841jHZQKQ2XzCUxm7lnniX2VcRRwh+ojjGVhQp31hrGNsYLxiHlfxeVsxO45tuU8YXAYARYc3JKVLwq8W8D4Jv5HSkxggRogRMEb8A0TnMCDEuAK0MNoYbTM6eLxqPm8p5jtSuiVTWxiE5iaQazLlQMZVEn6zgPcU88gyBgyVCT9GxEACpECKnMZtKir4GAFGyzIQ1jA2LOANxXyvlGfOxOoc5IUA0Kmg9RhxREpPMY8s4F0l/IE4NjHCiBCxcgCEsIkAloNgOQAZE9oY6+bzumJ+IKWHOHL+pexIF2JB0FjzxSH6EgMTfSX8YQHvKGGPzBTGGLHJAWBTDu8kBzB8yBiA0TGfO4r5KZ8b0a9wpLpIBnRq4704djY/RBwrYc8C/kvCnxJDIEITE1DJBIoAhGas4XNbMT+7eYdu7uPS/6uJL1gGA8ogjARjyxY7IOFPAu5awmPESEaMHABWYoDhWab9Nj63iHno2DNyfmRUYp2a+oKgIfWrkp2xo3uEGEsMLeGxBdxVwl+WfZc47Zd9gI/RMp/XFPNQmdbHjjnjmtxCFeH0hQHQKdmenQJG/IOIETFG7BY/UsJfDoQniKjSBxih+dxUpvmRC5nxZL4sjFqFMorzzGUGwVLpn10RkAgSEwkiUeb8xkp44nW4qyH7ygSb+ACDwNbYSgc8RIzd99nzWeRI3Nws0wyWlQeUF5VODZE62kcash9s8Z+4y6HzBWB4wXWuxfv8gjIA3XflYeek0hfqAzhjQcU4r4nHNySI4y6H7Te5Fj3NfhzegNHvHAriQnSYfhYHVjXgC7NgmQw4AaYofBUQIo2ewrqrKx3vAJpkhmXBNRUyl6j9VVn8BTCgnNjY1Ov8veGFN5zmnQkkR3gYhkq/1dRrlpH/LwOAos2pYlFepeBk3j64zrXR7ydOMDmaOMEnKgt+8t6rqR2oSTocLFn7+Ziu99lklxfaGlvxPr+Uw2C8zxNbY0sD/kb4GJ4TujjqAL8UE6hjQQj4blfnY/guvW2Zz00X56OpZ4QJTAP+Np+bEl0TgfLnhS+yPYLLB5ai/UUAGJSyQZ3alRlX3H4+cPOHGO08vXUpbXUqLHyJrvm8JnGICN3OMB9XyDZV1OwEdVGbIZXS0OnandFygrfcru5Wnt466qclDWY2b3gmAolDfG6ZeCajhbK5gFbF/9HELIIl2L2VanhtOylndfC5Tb6xOW87LDwZPiI08Qyf24jnGG0TLRntUq7QOCosAsCgcDhhUwvJCphtV8Zad8WMnycFkTy/p8QAnS6IOM0/N587Ej03ZxtjHdGrYcDgMhhQtP8NMzoYG66M9dOkSEJFSYyKkphcSSyjfVuiZz6vS/TM6MjYQDxfVkRYFIBB6YjKnO2/gserroD5A/MURV3IU7EoqqwoKtFzcx457beAUQmES60KC49N87jqStffz1UWV3VZXIWyuGKOzOctVxvcJOXxZecBRRZ08LjuDi2+U8qzBgcjiQt1+UZq3dG+h+jj87arPh8Ax020vwwGDApndduK2Vn60Vgm+HOgJbGJOLKAbYkeCY8adZMsxQSMLQu4p4hvXtDhaD5GpDwm5cD5hHvKzgn2LhOADXdE/VXpeFwVdftFAKja9ByT8EgpPfffXRqcEDcCwEI+cufz/TOaoOrO++2clLbuqDyzebGnMV0L+UgRn194QcRCHrg/7pd8QlFjac1dFfW+WZ4pO7y+Ij4/o13nBQEQcP+MtpRBBRCqEHzWz4uCD+radWZs3FoCAD7bMzYklYFIawROa747V3BKjVsLtPDN6QM87izQija4sEbJhN15GyWDudpPm3WJ0jRmM2szp7GJOFiuCcw44f/ENcdaV93iKwBWAKwAWAGwAmAFwAqAl/b6F74PAKGkyzuSAAAAAElFTkSuQmCC" },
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
local ICON_DROP = {
	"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",
}
for i, b in ICON_DROP do
	ICONS["Drop#" .. i] = { [64] = b }
end

-- liquid glass: стеклянные капли-иконки без плиты (tools_icons3d.py -> icon_glass_*.png): Drawing Image, без ViewportFrame
local ICON_GLASS = {
	NoDodge = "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",
	Rewind = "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",
	Reflex = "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",
	Feint = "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",
	Danger = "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",
}
-- ICONS END

local PAL = {
	ink = Color3.fromRGB(8, 12, 18),
	steel = Color3.fromRGB(118, 154, 178),
	mint = Color3.fromRGB(92, 255, 192),
	hot = Color3.fromRGB(238, 255, 249),
}

-- Переливающийся ряд (пинг-понг по 5 опорным): mint -> aqua -> sky -> lavender -> orchid. У каждого визуала свой способ
-- перелива: тропа — волна вдоль ленты, рамка — по рёбрам, кольцо на полу — вокруг, звёзды — каждая между своей парой,
-- призраки — каждый со своим сдвигом, сканер — по высоте тела, радиус — медленный общий дрейф.
local IRI = {
	Color3.fromRGB(92, 255, 192),
	Color3.fromRGB(80, 230, 235),
	Color3.fromRGB(120, 190, 255),
	Color3.fromRGB(170, 150, 255),
	Color3.fromRGB(225, 160, 255),
}

local function iriPos(t)
	local u = t % 2
	return (u < 1 and u or 2 - u) * 4
end

local function iri(t)
	local p = iriPos(t)
	local i = mfloor(p)
	if i >= 4 then
		return IRI[5]
	end
	return IRI[i + 1]:Lerp(IRI[i + 2], p - i)
end

-- то же, но шагами 1/20 цикла: цвет частей призраков пишем только при смене шага (запись Color в ViewportFrame не бесплатна)
local function iriQ(t)
	return iri(mfloor(t * 20) / 20)
end

local vis = {
	lines = {}, nLine = 0,
	imgs = {}, -- [имя] = { n = занято в кадре, list = Drawing Image }: у каждого объекта СВОЯ картинка навсегда (Data не перезаписываем)
	bytes = {}, -- [name][tier] = декодированный PNG
	fx = {}, -- живые вспышки бэктрэка
	trash = {}, -- вытесненные вспышки: их призраков убирает render-поток
	conn = nil,
	cf = nil, vpx = 0, vpy = 0, f = 1, -- камера кадра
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

local function pIcon(name, tier, x, y, alpha, size, z, sizeY)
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
	showW(w)
end

-- кроссфейд двух соседних оттенков спрайта: цвет плавно течёт по t
local function pIconIri(base, tier, x, y, alpha, w, z, h, t)
	local p = iriPos(t)
	local i = mfloor(p)
	local f = p - i
	if i >= 4 then
		i, f = 3, 1
	end
	if f < 0.98 then
		pIcon(base .. "#" .. (i + 1), tier, x, y, alpha * (1 - f), w, z, h)
	end
	if f > 0.02 then
		pIcon(base .. "#" .. (i + 2), tier, x, y, alpha * f, w, z, h)
	end
end

-- звезда: Star0 в оттенке v и Star45 в соседнем v+1 перетекают друг в друга вместе с вращательным мерцанием (f2)
local function pStar(v, x, y, alpha, size, f2, z)
	v = v % 4 + 1
	pIcon("S0#" .. v, 64, x, y, alpha * f2, size, z or 0)
	pIcon("S45#" .. (v + 1), 64, x, y, alpha * (1 - f2), size, z or 0)
end

local function hideUnused()
	for i = vis.nLine + 1, #vis.lines do
		local w = vis.lines[i]
		if w.vis then
			w.o.Visible = false
			w.vis = false
		end
	end
	for _, pool in vis.imgs do
		for i = pool.n + 1, #pool.list do
			local w = pool.list[i]
			if w.vis then
				w.o.Visible = false
				w.vis = false
			end
		end
	end
end

-- проекция в камерном пространстве: сегмент, пересёкший near-плоскость, обрезается, а не выбрасывается целиком
local NEAR = 0.15
local function seg3(a, b, col, th, alpha, z)
	local cf = vis.cf
	local ca, cb = cf:PointToObjectSpace(a), cf:PointToObjectSpace(b)
	local za, zb = -ca.Z, -cb.Z
	if za < NEAR and zb < NEAR then
		return
	end
	if za < NEAR then
		ca = ca:Lerp(cb, (NEAR - za) / (zb - za))
		za = NEAR
	elseif zb < NEAR then
		cb = cb:Lerp(ca, (NEAR - zb) / (za - zb))
		zb = NEAR
	end
	local f, hx, hy = vis.f, vis.vpx * 0.5, vis.vpy * 0.5
	local depth = (za + zb) * 0.5
	local k = clamp(16 / depth, 0.6, 1.5) -- ближе = толще
	pLine(hx + ca.X / za * f, hy - ca.Y / za * f, hx + cb.X / zb * f, hy - cb.Y / zb * f, col, th * k, alpha, z)
end

local function pt3(v)
	local c = vis.cf:PointToObjectSpace(v)
	local z = -c.Z
	if z < NEAR then
		return nil
	end
	return vis.vpx * 0.5 + c.X / z * vis.f, vis.vpy * 0.5 - c.Y / z * vis.f, z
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
local function scanRing(x, yy, z, R, alpha, t, zi)
	local cx, cy, zc = pt3(V3(x, yy, z))
	if not cx or alpha <= 0.01 then
		return
	end
	local cp = vis.cf.Position
	local dx, dy, dz = x - cp.X, yy - cp.Y, z - cp.Z
	local sinE = mabs(dy) / msqrt(dx * dx + dy * dy + dz * dz)
	local w = R * vis.f / zc * 2.564 -- кольцо в PNG лежит на 0.78 полуразмера
	pIconIri("Ring", 128, cx, cy, alpha, w, zi or 0, w * clamp(sinE, 0.1, 1), t)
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
	hpRings[#hpRings + 1] = { p = pos, t0 = clock(), delay = delay, R = R, life = 0.45 }
end

local function burst(pos, from, ground, power, style)
	local st = style or cfg.backtrack.hitFx
	if st == "mix" then
		st = HP_MIX[math.random(1, #HP_MIX)]
	end
	local now = clock()
	if st == "lightning" then
		for _ = 1, mmax(2, mfloor(3 * power)) do
			local a = math.random() * 6.2831853
			local dir = V3(mcos(a) * 0.8, 0.5 + math.random() * 0.9, msin(a) * 0.8).Unit
			local pts, cur = { pos }, pos
			for k = 1, 6 do
				cur = cur + dir * (0.3 + math.random() * 0.15) + V3(math.random() - 0.5, math.random() - 0.5, math.random() - 0.5) * 0.5
				pts[#pts + 1] = cur
			end
			hpBolts[#hpBolts + 1] = { pts = pts, t0 = now, life = 0.22, ci = math.random(1, 5) }
		end
		hpRing(pos, 0, 1.0)
		return
	elseif st == "shockwave" then
		for k = 0, 2 do
			hpRing(pos, k * 0.07, 1.6 + k * 0.5)
		end
		return
	end
	local prm = HP_PARAMS[st]
	local away = V3(pos.X - from.X, 0, pos.Z - from.Z)
	local base = away.Magnitude > 0.1 and away.Unit or V3(0, 0, 1)
	local fast = st == "sparks" and 1.8 or 1
	for _ = 1, mfloor(prm.n * power) do
		local a = math.random() * 6.2831853
		local out = base * ((2.5 + math.random() * 5) * fast) + V3(mcos(a), 0, msin(a)) * (1 + math.random() * 2.5)
		local up = 2.5 + math.random() * 5.5
		if st == "embers" then
			out, up = out * 0.3, 1 + math.random() * 2.2
		end
		sparks[#sparks + 1] = {
			st = st,
			p = pos,
			v = V3(out.X, up, out.Z),
			t0 = now,
			ground = ground,
			life = prm.life + math.random() * prm.life * 0.45,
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
	while #sparks > 220 do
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
		pIcon("Drop#" .. s.ci, 64, x, y, a, size, 6)
		for j = 1, #s.trail do
			local tx, ty, tz = pt3(s.trail[j])
			if tx then
				pIcon("Drop#" .. s.ci, 64, tx, ty, a * 0.4 / j, clamp(s.r * 2 * vis.f / tz, 3, 26) * (1 - 0.45 * u) * (1 - j * 0.22), 5)
			end
		end
	elseif st == "shards" then
		local sp = s.v.Magnitude
		if sp > 0.3 then
			local tail = s.p - s.v / sp * s.len
			seg3(tail, s.p, PAL.ink, 4.6, a * 0.8, 5)
			seg3(tail, s.p, iri(s.t0 * 0.6 + s.ci * 0.2), 2.6, a, 6)
			seg3(tail:Lerp(s.p, 0.4), s.p, PAL.hot, 1, a * 0.85, 7)
		end
	elseif st == "stars" then
		if x then
			pStar(s.ci, x, y, a, clamp(0.55 * vis.f / z, 7, 24) * (1 - 0.4 * u), 0.5 + 0.5 * msin(now * 10 + s.ci * 1.7), 6)
		end
	elseif st == "sparks" then
		local sp = s.v.Magnitude
		if sp > 0.3 then
			local tail = s.p - s.v * 0.05
			seg3(tail, s.p, PAL.ink, 4.4, a * 0.8, 5)
			seg3(tail, s.p, iri(s.t0 * 0.9 + s.ci * 0.3), 2.4, a, 6)
			seg3(tail:Lerp(s.p, 0.5), s.p, PAL.hot, 1.2, a, 7)
		end
	elseif st == "confetti" then
		if x then
			-- кувырок: длина пластинки = |cos(ang)| (вид ребром/плашмя), поворот по экрану = ang
			local L = clamp(0.22 * vis.f / z, 4, 14)
			local flip = 0.25 + 0.75 * mabs(mcos(s.ang * 0.7))
			local dx, dy = mcos(s.ang) * L * flip, msin(s.ang) * L * flip
			pLine(x - dx, y - dy, x + dx, y + dy, PAL.ink, 4.6, a * 0.7, 5)
			pLine(x - dx, y - dy, x + dx, y + dy, iri(s.t0 * 0.3 + s.ci * 0.2), 3, a, 6)
		end
	elseif st == "embers" then
		if x then
			local fl = 0.55 + 0.45 * msin(now * 18 + s.ph)
			pIcon("Drop#" .. s.ci, 64, x, y, a * fl, clamp(s.r * 2.2 * vis.f / z, 3, 12), 6)
		end
	else -- comets
		local prev = s.p
		local n = #s.trail
		for j = 1, n do
			local f = 1 - j / (n + 1)
			seg3(prev, s.trail[j], iri(s.t0 * 0.5 + s.ci * 0.15 + j * 0.06), 3.2 * f + 0.6, a * f, 6)
			prev = s.trail[j]
		end
		if x then
			pIcon("Drop#" .. s.ci, 64, x, y, a, clamp(s.r * 2 * vis.f / z, 4, 22), 7)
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
				seg3(prev, pt, iri(b.t0 + b.ci * 0.2), 2.6, a, 6)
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

local function teScan(x, feet, z, hgt, a, flash)
	local ph = TE.t * 3.1415927 -- период 2с, как в оригинале
	local sn, cs = msin(ph), mcos(ph)
	local yb = feet + hgt * 0.5 + sn * (hgt * 0.5 + 0.1)
	local dir, vm = cs > 0 and 1 or -1, mabs(cs)
	local R = (0.95 + 0.05 * msin(TE.t * 3)) * cfg.backtrack.espSize
	local boost = 0.8 + 0.2 * flash
	-- оттенок зависит от высоты полосы: пока она ползёт по телу, цвет перетекает; шлейф чуть позади по цвету
	local hue = TE.t * 0.12 + (yb - feet) / hgt * 0.5
	scanRing(x, yb, z, R, a * boost, hue, ESP_Z)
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
		for e = 1, 3 do
			local th = TE.t * sp + i * 1.2566 - (e - 1) * 0.28 * (sp > 0 and 1 or -1)
			local px, py, pz = pt3(V3(x + mcos(th) * R, sy, z + msin(th) * R))
			if px then
				local k = ECHO[e]
				local tw = 0.6 + 0.4 * msin(TE.t * 4.5 + i * 1.9)
				local sz = clamp(0.8 * vis.f / pz, 9, 40) * k * (0.75 + 0.35 * tw) * (1 + 0.25 * flash)
				local f2 = 0.5 + 0.5 * msin(TE.t * 3 + i) -- перелив между лучами 0° и 45° (и между двумя оттенками)
				pStar(i, px, py, a * k * tw, sz, f2, ESP_Z)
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
			seg3(prev, cur, iri(TE.t * 0.2 + i / ORB_SEG), 1.2, a * (dz > 0 and 0.15 or 0.32), ESP_Z - 1)
		end
		prev = cur
	end
	for i = 0, ORB_N - 1 do
		for e = 1, 3 do
			local th = TE.t * 1.25 + i * (6.2831853 / ORB_N) - (e - 1) * 0.22
			local px, py, pz = pt3(orbit(th))
			if px then
				local k = ECHO[e]
				local tw = 0.7 + 0.3 * msin(TE.t * 4.5 + i * 1.9)
				local back = zc and pz > zc and 0.6 or 1
				local sz = clamp(0.8 * vis.f / pz, 9, 40) * k * (0.8 + 0.3 * tw) * (1 + 0.25 * flash)
				pStar(i, px, py, a * k * tw * back, sz, 0.5 + 0.5 * msin(TE.t * 3 + i), ESP_Z)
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
		local m = cfg.backtrack.outline and TE.ent and meta[TE.ent].model or nil
		if targetHL.Adornee ~= m then
			targetHL.Adornee = m
		end
		targetHL.OutlineTransparency = 1 - 0.65 * easeOut(TE.a)
	end
end

local function reachOk(ox, oy, oz, px, py, pz, headY, maxPitch)
	local dx, dy, dz = px - ox, py + headY - oy, pz - oz
	local hd = msqrt(dx * dx + dz * dz)
	if hd <= 0.05 or dx * dx + dy * dy + dz * dz > CC.Reach * CC.Reach then
		return false
	end
	return mabs(matan2(dy, hd)) <= maxPitch
end

local FUTURE_GHOST = Color3.fromRGB(60, 255, 120)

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
		local c = state == 0 and PAL.steel or iri(t * 0.25 + slot * 0.2 + i * 0.12)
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
				pStar(i, hx, hy, alpha, clamp(0.5 * vis.f / z, 8, 22), 0.5 + 0.5 * msin(t * 4 + i))
			end
		end
	end
end

-- ------------------------------------------------------------ тропа движения (breadcrumbs): лента голов от живой позиции в прошлое
-- Catmull-Rom по головам на возрастах 0..maxAge, толщина и яркость тают к старому; мятный/горячий там, куда достанем,
-- сталь — нет; на возрастах призраков — бусины-звёзды.
local TRAIL_PTS, TRAIL_SUB = 7, 3
local trailP, trailOk = table.create(TRAIL_PTS + 2), table.create(TRAIL_PTS + 2)

local function drawTrail(ent, now, maxAge, ox, oy, oz, headY, maxPitch, a)
	-- лента начинается от ВЕРХА головы живой модели (TE.x/y/z — её реальный корень) и уходит по истории треков
	local topY = cfg.bodyHigh + 0.2
	local n = 0
	for j = 0, TRAIL_PTS - 1 do
		local qx, qy, qz
		if j == 0 then
			qx, qy, qz = TE.x, TE.y, TE.z
		else
			qx, qy, qz = sampleAt(ent, now - maxAge * j / (TRAIL_PTS - 1))
		end
		n += 1
		trailP[n] = V3(qx, qy + topY, qz)
		trailOk[n] = reachOk(ox, oy, oz, qx, qy, qz, headY, maxPitch)
	end
	if (trailP[1] - trailP[n]).Magnitude < 0.3 then
		return -- цель стоит: тропы нет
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
			if ok then
				-- волна цвета бежит вдоль ленты (голова ярче и белее)
				seg3(prev, cur, PAL.ink, 4.2 * fade + 1, a * 0.7 * fade, 1)
				seg3(prev, cur, iri(TE.t * 0.4 - u * 1.3):Lerp(PAL.hot, (1 - u) ^ 3 * 0.5), 2.6 * fade + 0.4, a * fade, 2)
			else
				seg3(prev, cur, PAL.steel, 1.2 * fade + 0.3, a * 0.45 * fade, 2)
			end
			prev = cur
		end
	end
	for i = 2, n do
		local hx, hy, z = pt3(trailP[i])
		if hx then
			pStar(i, hx, hy, a * (trailOk[i] and 0.9 or 0.35) * (1 - 0.6 * (i - 1) / n), clamp(0.28 * vis.f / z, 6, 16), 0.5 + 0.5 * msin(TE.t * 3 + i * 1.3))
		end
	end
end

local function ghostsFrame(now, dt)
	local ent = TE.ent
	local style = cfg.backtrack.style -- "ghost" | "box" | "both"
	local useGhost, useBox = style ~= "box", style ~= "ghost"
	GH.shown = false
	local m = ent and TE.a > 0.4 and cfg.backtrack.ghosts and meta[ent].model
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
		if not (ent and TE.a > 0.4 and cfg.backtrack.ghosts) then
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
						e[1].Transparency = fin
					end
				end
				if pos.show then
					-- каждый призрак со своим сдвигом перелива; лучший — горячий с намёком на оттенок
					local col
					if pos.future then
						col = FUTURE_GHOST -- серверное будущее одним цветом: не путать с историей
					else
						col = pos.best and PAL.hot:Lerp(iriQ(now * 0.12 + i * 0.22), 0.25) or (pos.ok and iriQ(now * 0.12 + i * 0.22) or PAL.steel)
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

	drawTrail(ent, now, maxAge, ox, oy, oz, headY, maxPitch, a)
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
						pLine(px, py, x, y, iri(now * 0.4 + i / segs * 0.6), 2.2, 1, 2)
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
local RAD_N, RAD_PER_FRAME = 36, 9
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
		local ang = (k - 1) / RAD_N * 6.2831853
		local vh = Workspace:Raycast(V3(cx0 + mcos(ang) * R, RAD.y + 2.5, cz0 + msin(ang) * R), V3(0, -8, 0), RAD.params)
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
	local f = clamp(1 - (now - AS.lastSwing) / 0.35, 0, 1)
	local a = rc.alpha * (1 + 0.9 * RAD.k) + 0.3 * f
	-- тонкая линия + узкая тёмная подложка для контраста (без свечения); цвет перетекает вокруг кольца и медленно дрейфует
	local hue = now * 0.07
	local Rf = R * (1 + 0.04 * f)
	local la = mmin(1, a * 1.8)
	local lift = 0.05
	local prev
	for k = 0, RAD_N do
		local i = k % RAD_N + 1
		local ang = (i - 1) / RAD_N * 6.2831853
		local v = V3(cx0 + mcos(ang) * Rf, (hs[i] or RAD.y) + lift, cz0 + msin(ang) * Rf)
		if prev then
			seg3(prev, v, PAL.ink, 3.2, la * 0.35, 0)
			seg3(prev, v, iri(hue + mabs(1 - 2 * k / RAD_N)), 1.5, la, 1) -- симметрично вокруг кольца: на стыке нет скачка цвета
		end
		prev = v
	end
	local look = root.CFrame.LookVector
	local lm = msqrt(look.X * look.X + look.Z * look.Z)
	if rc.marker and lm > 0.05 then
		local sx, sy, sz = pt3(V3(p.X + look.X / lm * R, RAD.y + 0.05, p.Z + look.Z / lm * R))
		if sx then
			local sz2 = clamp(0.8 * vis.f / sz, 10, 28)
			pStar(0, sx, sy, mmin(1, a * 2), sz2, 0.5 + 0.5 * msin(now * 3))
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

AS.toast = function(msg)
	TOAST.text, TOAST.t0 = msg, clock()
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
		sparksDraw(now, dt)
		if GH.iconStyle ~= cfg.backtrack.iconStyle then
			icnClear() -- смена стиля иконок: старые плитки/спрайты другого типа пересоздадутся сами
			GH.iconStyle = cfg.backtrack.iconStyle
		end
		if myId then
			teUpdate(now, dt)
			ghostsFrame(now, dt)
			teDraw(clamp(1 - (now - AS.targetAt) / 0.35, 0, 1))
			icnFrame(now, dt)
			radiusFrame(now, dt)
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
	elseif #GH.slots > 0 then
		ghostsDrop()
	end
	hideUnused()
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
	local t, step = start, -0.03
	while true do
		if step < 0 and t < oldest then
			if not cfg.backtrack.extrapolate then
				break
			end
			t, step = start + 0.03, 0.03
		end
		if step > 0 and t > arrive then
			break
		end
		local px, py, pz = sampleAt(ent, t)
		local dx, dy, dz = px - ox, py + headY - oy, pz - oz
		local hd2 = dx * dx + dz * dz
		local dist = msqrt(hd2 + dy * dy)
		if hd2 > 0.0025 and dist <= CC.Reach and dist < bestD and mabs(matan2(dy, msqrt(hd2))) <= maxPitch then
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
	local set = style.windows[kind == 2 and "Heavy" or "M1"]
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
	local dv = point - V3(ox, oy, oz)
	local dist = dv.Magnitude
	local rewind = now + rtt - tView -- на столько сервер откатит цель, когда claim дойдёт
	if dist > CC.Reach or rewind < -0.02 or rewind > AS.maxAge() + 0.01 then
		emit(0, "btSkip", { ent = ent, dist = r3(dist), rewind = r3(rewind), why = why })
		return false
	end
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
	emit(1, "backtrack", { ent = ent, kind = kind, rewind = r3(rewind), lag = r3(lag), ext = r3(mmax(0, tView - tr.t[tr.h])), spd = r2(msqrt(vx * vx + vz * vz)), dist = r3(dist), why = why, lead = AS.leadPick[ent] and AS.leadPick[ent].lead })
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
	if not (cfg.grab.auto and hum and hum.Health > 0 and tracks[o.ent]) or now - o.at > 2.8 then
		AS.oki = nil
		return
	end
	if o.fired or AS.isFriend(o.ent) then
		return
	end
	local kind = hum.Health <= 11 and 1 or 2
	local ws = AS.myWin(kind)
	if ws and now >= o.at + cfg.grab.downFor - rtt - ws and Combat.ready() and Combat.canAct() and not Combat.isStunned() then
		if backtrackAttack(o.ent, kind, "oki") then
			o.fired = true
			emit(1, "oki", { ent = o.ent, kind = kind, hp = r3(hum.Health), after = r3(now - o.at) })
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
				tbl[key] = v / scale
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

	s = card("Main", "Right", "Counter Attack", "Hits enemies who cannot dodge right now.")
	master(s, cfg.counter, "enabled")
	group(s, "Attack")
	toggle(s, "Use Heavy", cfg.counter, "heavy", "When it lands before the dodge is back.")
	toggle(s, "Combo", cfg.counter, "combo", "M1, then heavy, if both fit in the window.")
	group(s, "Movement")
	toggle(s, "Approach", cfg.counter, "approach", "Steps in while the swing winds up.")
	slider(s, "Pursue Range", cfg.counter, "pursue", 8, 40, " st")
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
	toggle(s, "Forged Grab Hit", cfg.grab, "forge", "Uses Backtrack when the native hitbox finds nobody.")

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
	toggle(s, "Double Click Cancel", cfg.feint, "double")
	toggle(s, "Follow Up", cfg.feint, "follow", "Attacks again right after the cancel.")
	choice(s, "Weave Direction", { "Auto", "Left", "Right", "Back" }, cfg.feint, "way", nil, nil, { "auto", 1, 2, 3 })
	group(s, "Automatic")
	choice(s, "Auto Feint", { "smart", "always", "off" }, cfg.assist, "feint", "smart: only against players who dodge.")

	s = card("Main", "Left", "Feint Punch", "A swing that cancels itself just before the hit.")
	keybind(s, function()
		task.spawn(AS.bait)
	end)

	s = card("Main", "Right", "Spin Punch", "Looks away mid-swing and snaps back for the hit.")
	keybind(s, function()
		task.spawn(AS.spin)
	end)

	s = card("Main", "Left", "Whitelist", "Friends are never attacked and their punches are ignored.")
	master(s, cfg.whitelist, "enabled")
	group(s, "Who")
	toggle(s, "Gang Members", cfg.whitelist, "gang", nil, forgetFriends)
	toggle(s, "Gang Allies", cfg.whitelist, "allies", nil, forgetFriends)
	toggle(s, "Still Dodge Their Grabs", cfg.whitelist, "dodgeGrabs")

	s = card("Main", "Right", "Whitelist Target", "Adds or removes the current Target ESP player.")
	keybind(s, function()
		AS.toggleWhitelist()
	end)

	-- ================================================== AutoDodge
	s = card("AutoDodge", "Left", "AutoDodge", "Weaves incoming punches, heavies and grabs.")
	master(s, cfg, "enabled")
	group(s, "Filter")
	slider(s, "Dodge Chance", cfg, "chance", 0, 100, "%", "Share of attacks it reacts to.", 100)
	toggle(s, "FOV Check", cfg.fov, "enabled", "Ignore attackers outside your camera view.")
	slider(s, "FOV", cfg.fov, "angle", 30, 360, " deg")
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

	-- ================================================== Visuals
	local bt = cfg.backtrack
	s = card("Visuals", "Left", "Drawings", "Master switch for everything on this tab.")
	master(s, bt, "visualize")

	s = card("Visuals", "Right", "Target ESP", "Marks the current target.")
	master(s, bt, "esp")
	group(s, "Style")
	choice(s, "Mode", { "stars", "circle", "starorbit" }, bt, "espMode")
	slider(s, "Size", bt, "espSize", 50, 200, "%", nil, 100)
	slider(s, "Speed", bt, "espSpeed", 25, 300, "%", nil, 100)
	toggle(s, "Outline", bt, "outline")

	s = card("Visuals", "Left", "Backtrack Ghosts", "Where the backtracked hit will land.")
	master(s, bt, "ghosts")
	group(s, "Style")
	choice(s, "Shape", { "ghost", "box", "both" }, bt, "style")
	slider(s, "Count", bt, "ghostCount", 1, 10, "", "Fewer ghosts = more FPS.")
	slider(s, "Show Range", bt, "ghostRange", 6, 40, " st")
	slider(s, "Minimum Gap", bt, "ghostMinMove", 0, 6, " st", "Overlapping ghosts are not drawn.", 1, 1)
	slider(s, "Update Rate", bt, "ghostHz", 5, 60, " Hz")
	toggle(s, "Accessories", bt, "ghostAccessories")

	s = card("Visuals", "Right", "Enemy States", "Icons above the target.")
	toggle(s, "Cannot Dodge", bt.icons, "NoDodge", "Weave on cooldown or stunned.")
	toggle(s, "Backtrack Hit", bt.icons, "Rewind", "You just hit through the past.")
	toggle(s, "Fast Reflex", bt.icons, "Reflex", "Weaves your swings quickly.")
	toggle(s, "Feinter", bt.icons, "Feint", "Often cancels swings.")
	toggle(s, "Dangerous", bt.icons, "Danger", "Lands more than the model expects.")
	choice(s, "Icon Style", { "glass", "tile" }, bt, "iconStyle")
	group(s, "Profile Thresholds")
	slider(s, "Reflex Time", cfg.profile, "reflex", 100, 600, " ms", nil, 1000)
	slider(s, "Feint Share", cfg.profile, "feint", 10, 80, "%", nil, 100)
	slider(s, "Danger Bias", cfg.profile, "danger", 0.1, 2, "", nil, 1, 1)
	slider(s, "Min Samples", cfg.profile, "minN", 2, 20, "")

	s = card("Visuals", "Left", "Hit Particles", "Burst where your hit lands.")
	master(s, bt, "hitParticles")
	group(s, "Style")
	choice(s, "Particles", { "drops", "shards", "stars", "comets", "sparks", "confetti", "embers", "lightning", "shockwave", "mix" }, bt, "hitFx")

	s = card("Visuals", "Right", "Attack Radius", "Ring showing your punch reach.")
	master(s, cfg.radius, "enabled")
	group(s, "Style")
	slider(s, "Radius", cfg.radius, "size", 3, 14, " st", nil, 1, 1)
	slider(s, "Opacity", cfg.radius, "alpha", 5, 100, "%", nil, 100)
	toggle(s, "Facing Marker", cfg.radius, "marker")

	-- ================================================== Misc
	local function sound(side, title, kind, text)
		local c = card("Misc", side, title, text)
		choice(c, "Sound", AS.SOUND_ORDER, AS.sound, kind, "Off disables it.")
		slider(c, "Volume", cfg.sound, kind .. "Volume", 0, 10, "", nil, 1, 1)
		c:Button({
			Name = "Preview",
			Callback = function()
				AS.sfx(kind)
			end,
		})
	end
	sound("Left", "Hit Sound", "hit", "Plays when your punch lands.")
	sound("Right", "Dodge Sound", "dodge", "Plays when you weave an attack that would have hit.")
	s = card("Misc", "Left", "Game Sounds", "The game plays its own sounds at the same moment.")
	toggle(s, "Mute Game Hit Sounds", cfg.sound, "replaceGame", "Silences the game's hit and slip sounds near you.")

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
	local list = {}
	for n in AS.wlNames do
		list[#list + 1] = n
	end
	writefile("autododge_wl.txt", table.concat(list, "\n"))
	AS.toast("Whitelist " .. (AS.wlNames[key] and "+ " or "- ") .. pl.Name)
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

