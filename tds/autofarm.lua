--!nocheck
-- KSN | Tower Defense Simulator - autofarm por strat gravada
-- Grava uma partida sua (torres, upgrades, vendas e a wave de cada acao), reproduz em loop,
-- pula waves e volta lobby -> partida sozinho. Escrito do zero; protocolo de remotes tirado do
-- Strategies-X (MIT) como referencia.

---------------------------------------------------------------------------------------------------
-- CONFIG
-- Origem de tudo marcado [REF]: fork Strategies-X-Rebron (MIT), commit de 2026-08-26.
-- NAO medido nesta build do TDS. Se algo falhar, ligue o logger de remotes de um executor/Dex e compare.
---------------------------------------------------------------------------------------------------
local CONFIG = {
	LOBBY_PLACE_ID = 3260590327,  -- [REF] TeleportService:Teleport(3260590327) para voltar ao lobby
	GAME_PLACE_ID = 5591597781,   -- [REF] CheckPlace(): game.PlaceId == 5591597781 dentro da partida

	-- [REF] ReplicatedStorage.RemoteFunction / ReplicatedStorage.RemoteEvent
	REMOTE_FUNCTION = "RemoteFunction",
	REMOTE_EVENT = "RemoteEvent",

	-- [REF] PlayerGui.ReactGameTopGameDisplay.Frame.wave.container.value, texto "wave/total"
	WAVE_LABEL_PATH = { "ReactGameTopGameDisplay", "Frame", "wave", "container", "value" },
	-- [REF] PlayerGui.ReactGameNewRewards.Frame.gameOver, Visible = true no fim da partida
	GAME_OVER_PATH = { "ReactGameNewRewards", "Frame", "gameOver" },
	-- [REF] ReplicatedStorage.State.Map (nome do mapa) e State.Health.Current (vida da base)
	STATE_MAP_PATH = { "State", "Map" },
	STATE_HEALTH_PATH = { "State", "Health", "Current" },
	-- [REF] PlayerGui.ReactGameIntermission (tela de votacao de mapa antes da partida)
	INTERMISSION_GUI = "ReactGameIntermission",

	-- [REF] valores de "difficulty" no v2:start (DiffTable da referencia)
	DIFFICULTIES = { "Easy", "Intermediate", "Molten", "Fallen" },
	MODE = "survival", -- [REF] string.lower do modo ("Survival")

	-- [REF] texto devolvido pelo Place quando a posicao e invalida
	PLACE_INVALID_TEXT = "You cannot place here!",

	-- Ajustes nossos (nao dependem do jogo)
	FOLDER = "ksn_tds",
	SCRIPT_URL = "https://raw.githubusercontent.com/Lukepro2082/ksn-bear-boss/main/tds/autofarm.lua",
	ACTION_RETRY = 0.5,          -- s entre tentativas de uma acao (esperando dinheiro)
	INVALID_PLACE_LIMIT = 10,    -- tentativas com "You cannot place here!" antes de pular a torre
	SELL_FAIL_LIMIT = 10,
	SKIP_INTERVAL = 2,           -- s entre votos de skip
	LOBBY_START_DELAY = 6,       -- s no lobby antes de criar a partida
	LOBBY_RETRY = 30,            -- s para tentar de novo se continuar no lobby
	END_RETURN_DELAY = 6,        -- s na tela de fim antes de voltar ao lobby
	INTERMISSION_WAIT = 25,      -- s esperando a tela de votacao de mapa aparecer
}

---------------------------------------------------------------------------------------------------
-- Funcoes puras (verificaveis fora do jogo)
---------------------------------------------------------------------------------------------------
local Pure = {}

function Pure.parseWave(text)
	if type(text) ~= "string" then return nil end
	local n = string.match(text, "^%s*(%d+)%s*/")
	return n and tonumber(n) or nil
end

local function finite(x)
	return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
end

local function isInt(x, lo, hi)
	return finite(x) and x % 1 == 0 and x >= lo and (hi == nil or x <= hi)
end

-- Valida uma strat decodificada do JSON. Retorna true ou false, motivo.
function Pure.validateStrat(s)
	if type(s) ~= "table" then return false, "strat nao e tabela" end
	if s.version ~= 1 then return false, "versao desconhecida" end
	if type(s.map) ~= "string" or s.map == "" then return false, "mapa ausente" end
	if type(s.actions) ~= "table" then return false, "actions ausente" end
	local placed = {}
	for i, a in ipairs(s.actions) do
		local where = "acao " .. i
		if type(a) ~= "table" then return false, where .. ": nao e tabela" end
		if not isInt(a.wave, 0, 1000) then return false, where .. ": wave invalida" end
		if not isInt(a.id, 1, 10000) then return false, where .. ": id invalido" end
		if a.type == "place" then
			if type(a.tower) ~= "string" or a.tower == "" then return false, where .. ": torre ausente" end
			if type(a.pos) ~= "table" or #a.pos ~= 3 then return false, where .. ": pos invalida" end
			for _, v in ipairs(a.pos) do
				if not finite(v) or math.abs(v) > 1e5 then return false, where .. ": pos fora do limite" end
			end
			if type(a.rot) ~= "table" or #a.rot ~= 12 then return false, where .. ": rot invalida" end
			for _, v in ipairs(a.rot) do
				if not finite(v) then return false, where .. ": rot nao finita" end
			end
			if placed[a.id] then return false, where .. ": id repetido" end
			placed[a.id] = true
		elseif a.type == "upgrade" or a.type == "sell" then
			if not placed[a.id] then return false, where .. ": referencia torre que nao foi colocada antes" end
			if a.type == "upgrade" and a.path ~= nil and not isInt(a.path, 1, 10) then
				return false, where .. ": path invalido"
			end
		else
			return false, where .. ": tipo desconhecido"
		end
	end
	return true
end

function Pure.safeFileName(name)
	return (string.gsub(name, "[^%w%-_ ]", "_"))
end

function Pure.nextIndex(list, current)
	local n = #list
	if n == 0 then return nil end
	for i, v in ipairs(list) do
		if v == current then return list[(i % n) + 1] end
	end
	return list[1]
end

if not game then
	return Pure -- carregado fora do Roblox (checagem isolada)
end

---------------------------------------------------------------------------------------------------
-- Servicos e estado
---------------------------------------------------------------------------------------------------
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local TeleportService = game:GetService("TeleportService")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
local env = (typeof(getgenv) == "function" and getgenv()) or _G

if env.__KSN_TDS and type(env.__KSN_TDS.unload) == "function" then
	pcall(env.__KSN_TDS.unload)
end

local TAG = "[KSN TDS] "
local setStatus = function() end
local refreshGui = function() end
local function log(...)
	local msg = table.concat({ ... }, " ")
	print(TAG .. msg)
	setStatus(msg)
end
local function wrn(...)
	local msg = table.concat({ ... }, " ")
	warn(TAG .. msg)
	setStatus("! " .. msg)
end

local IN_LOBBY = game.PlaceId == CONFIG.LOBBY_PLACE_ID
local IN_GAME = game.PlaceId == CONFIG.GAME_PLACE_ID

local state = {
	running = true,
	conns = {},
	recording = false,
	recordStrat = nil,
	recordIds = {},      -- Instance -> id da torre na gravacao
	hookInstalled = false,
	playing = false,
	matchOver = false,
	gui = nil,
}

---------------------------------------------------------------------------------------------------
-- Arquivos (strats e configuracoes sobrevivem ao teleporte)
---------------------------------------------------------------------------------------------------
local HAS_FS = typeof(writefile) == "function" and typeof(readfile) == "function" and typeof(isfile) == "function"
local STRAT_DIR = CONFIG.FOLDER .. "/strats"
local SETTINGS_FILE = CONFIG.FOLDER .. "/settings.json"

local function ensureFolders()
	if not HAS_FS or typeof(makefolder) ~= "function" or typeof(isfolder) ~= "function" then return end
	if not isfolder(CONFIG.FOLDER) then makefolder(CONFIG.FOLDER) end
	if not isfolder(STRAT_DIR) then makefolder(STRAT_DIR) end
end

local function readJson(path)
	if not HAS_FS or not isfile(path) then return nil end
	local okRead, raw = pcall(readfile, path)
	if not okRead then return nil end
	local okDecode, data = pcall(HttpService.JSONDecode, HttpService, raw)
	return okDecode and data or nil
end

local function writeJson(path, data)
	if not HAS_FS then return false end
	ensureFolders()
	return pcall(writefile, path, HttpService:JSONEncode(data))
end

local settings = {
	autofarm = false,
	autoSkip = true,
	difficulty = CONFIG.DIFFICULTIES[1],
	farmMap = nil,
}
do
	local saved = readJson(SETTINGS_FILE)
	if type(saved) == "table" then
		if type(saved.autofarm) == "boolean" then settings.autofarm = saved.autofarm end
		if type(saved.autoSkip) == "boolean" then settings.autoSkip = saved.autoSkip end
		if table.find(CONFIG.DIFFICULTIES, saved.difficulty) then settings.difficulty = saved.difficulty end
		if type(saved.farmMap) == "string" then settings.farmMap = saved.farmMap end
	end
end

local function saveSettings()
	writeJson(SETTINGS_FILE, settings)
end

local function stratPath(map)
	return STRAT_DIR .. "/" .. Pure.safeFileName(map) .. ".json"
end

local function loadStrat(map)
	local s = readJson(stratPath(map))
	if not s then return nil, "sem strat gravada para " .. map end
	local ok, why = Pure.validateStrat(s)
	if not ok then return nil, "strat de " .. map .. " invalida: " .. why end
	return s
end

local function listStratMaps()
	local maps = {}
	if typeof(listfiles) ~= "function" then return maps end
	ensureFolders()
	local ok, files = pcall(listfiles, STRAT_DIR)
	if not ok then return maps end
	for _, f in ipairs(files) do
		local s = readJson(f)
		if s and Pure.validateStrat(s) then maps[#maps + 1] = s.map end
	end
	table.sort(maps)
	return maps
end

---------------------------------------------------------------------------------------------------
-- Leitura do jogo
---------------------------------------------------------------------------------------------------
local function findPath(root, path)
	local node = root
	for _, name in ipairs(path) do
		node = node and node:FindFirstChild(name)
	end
	return node
end

local function remoteFunction() return ReplicatedStorage:FindFirstChild(CONFIG.REMOTE_FUNCTION) end
local function remoteEvent() return ReplicatedStorage:FindFirstChild(CONFIG.REMOTE_EVENT) end

local function currentWave()
	local label = findPath(LocalPlayer:FindFirstChild("PlayerGui"), CONFIG.WAVE_LABEL_PATH)
	return label and Pure.parseWave(label.Text) or nil
end

local function currentMap()
	local v = findPath(ReplicatedStorage, CONFIG.STATE_MAP_PATH)
	if v and type(v.Value) == "string" and v.Value ~= "" then return v.Value end
	return nil
end

local function isGameOver()
	local g = findPath(LocalPlayer:FindFirstChild("PlayerGui"), CONFIG.GAME_OVER_PATH)
	return g ~= nil and g.Visible == true
end

local function invoke(...)
	local rf = remoteFunction()
	if not rf then return false, "ReplicatedStorage." .. CONFIG.REMOTE_FUNCTION .. " nao existe" end
	return pcall(rf.InvokeServer, rf, ...)
end

local function fire(...)
	local re = remoteEvent()
	if not re then return false end
	return pcall(re.FireServer, re, ...)
end

---------------------------------------------------------------------------------------------------
-- Gravador: intercepta os Place/Upgrade/Sell que VOCE faz pela interface do jogo
---------------------------------------------------------------------------------------------------
local function cframeToArray(cf)
	return { cf:GetComponents() }
end

local function recordCall(args, result)
	local strat = state.recordStrat
	if not strat then return end
	local wave = currentWave() or 0
	local sub = args[2]
	if sub == "Place" then
		local inst = result[2]
		local params, tower = args[3], args[4]
		if typeof(inst) ~= "Instance" or type(params) ~= "table" or type(tower) ~= "string" then return end
		local pos, rot = params.Position, params.Rotation
		if typeof(pos) ~= "Vector3" or typeof(rot) ~= "CFrame" then return end
		strat.nextId += 1
		local id = strat.nextId
		state.recordIds[inst] = id
		table.insert(strat.actions, { type = "place", id = id, tower = tower, wave = wave,
			pos = { pos.X, pos.Y, pos.Z }, rot = cframeToArray(rot) })
		log(("Gravado: %s #%d na wave %d"):format(tower, id, wave))
	elseif sub == "Upgrade" then
		local params = args[4]
		if result[2] ~= true or type(params) ~= "table" then return end
		local id = state.recordIds[params.Troop]
		if not id then return end
		table.insert(strat.actions, { type = "upgrade", id = id, path = params.Path, wave = wave })
		log(("Gravado: upgrade #%d na wave %d"):format(id, wave))
	elseif sub == "Sell" then
		local params = args[3]
		if not result[2] or type(params) ~= "table" then return end
		local id = state.recordIds[params.Troop]
		if not id then return end
		table.insert(strat.actions, { type = "sell", id = id, wave = wave })
		log(("Gravado: venda #%d na wave %d"):format(id, wave))
	end
end

-- O hook espera a resposta do servidor (para saber qual torre nasceu), entao ele cede a thread
-- como no recorder da referencia; por isso nao usa newcclosure.
local function installHook()
	if state.hookInstalled then return true end
	if typeof(hookmetamethod) ~= "function" or typeof(getnamecallmethod) ~= "function" then
		wrn("Executor sem hookmetamethod: gravador indisponivel.")
		return false
	end
	local rf = remoteFunction()
	if not rf then
		wrn("ReplicatedStorage." .. CONFIG.REMOTE_FUNCTION .. " nao existe: gravador indisponivel.")
		return false
	end
	local isOurs = (typeof(checkcaller) == "function" and checkcaller) or function() return false end
	local old
	old = hookmetamethod(game, "__namecall", function(self, ...)
		if state.recording and self == rf and not isOurs() and getnamecallmethod() == "InvokeServer" then
			local args = table.pack(...)
			local sub = args[2]
			if args[1] == "Troops" and (sub == "Place" or sub == "Upgrade" or sub == "Sell") then
				local thread = coroutine.running()
				local done, waiting, result = false, false, nil
				task.spawn(function()
					result = table.pack(pcall(self.InvokeServer, self, table.unpack(args, 1, args.n)))
					pcall(recordCall, args, result)
					done = true
					if waiting then coroutine.resume(thread) end
				end)
				if not done then
					waiting = true
					coroutine.yield()
				end
				if result[1] then return table.unpack(result, 2, result.n) end
				return nil
			end
		end
		return old(self, ...)
	end)
	state.hookInstalled = true
	return true
end

local function startRecording()
	if not IN_GAME then return wrn("Grave dentro de uma partida, nao no lobby.") end
	if state.playing then return wrn("Desligue o Autofarm antes de gravar.") end
	local map = currentMap()
	if not map then return wrn("Mapa da partida ainda nao definido; espere a partida comecar.") end
	if not installHook() then return end
	state.recordStrat = { version = 1, map = map, mode = CONFIG.MODE, difficulty = settings.difficulty,
		actions = {}, nextId = 0 }
	table.clear(state.recordIds)
	state.recording = true
	log("Gravando strat de " .. map .. ". Coloque as torres normalmente; desligue para salvar.")
	refreshGui()
end

local function stopRecording()
	if not state.recording then return end
	state.recording = false
	local strat = state.recordStrat
	state.recordStrat = nil
	refreshGui()
	if not strat or #strat.actions == 0 then return log("Gravacao vazia; nada salvo.") end
	strat.nextId = nil
	local ok, why = Pure.validateStrat(strat)
	if not ok then return wrn("Gravacao invalida, nao salva: " .. why) end
	if not writeJson(stratPath(strat.map), strat) then return wrn("Executor sem writefile: strat nao salva.") end
	settings.farmMap = strat.map
	saveSettings()
	log(("Strat de %s salva com %d acoes."):format(strat.map, #strat.actions))
	refreshGui()
end

---------------------------------------------------------------------------------------------------
-- Reproducao da strat
---------------------------------------------------------------------------------------------------
local function arrayToCFrame(a)
	return CFrame.new(table.unpack(a, 1, 12))
end

local function playStrat(strat)
	state.playing = true
	local refs = {}       -- id -> Instance da torre nesta partida
	local i = 1
	local invalidPlace, sellFails = 0, 0
	log(("Reproduzindo strat de %s (%d acoes)"):format(strat.map, #strat.actions))
	while state.running and state.playing and settings.autofarm and i <= #strat.actions do
		if isGameOver() then break end
		local a = strat.actions[i]
		local wave = currentWave() or 0
		if wave >= a.wave then
			local advance = false
			if a.type == "place" then
				local ok, res = invoke("Troops", "Place",
					{ Rotation = arrayToCFrame(a.rot), Position = Vector3.new(a.pos[1], a.pos[2], a.pos[3]) }, a.tower)
				if ok and typeof(res) == "Instance" then
					refs[a.id] = res
					invalidPlace, advance = 0, true
				elseif ok and res == CONFIG.PLACE_INVALID_TEXT then
					invalidPlace += 1
					if invalidPlace >= CONFIG.INVALID_PLACE_LIMIT then
						wrn(("%s #%d: posicao recusada %d vezes, pulando"):format(a.tower, a.id, invalidPlace))
						invalidPlace, advance = 0, true
					end
				end
				-- qualquer outra resposta: provavelmente sem dinheiro; tenta de novo
			else
				local troop = refs[a.id]
				if not troop or not troop.Parent then
					wrn(("Torre #%d nao existe nesta partida; pulando %s"):format(a.id, a.type))
					advance = true
				elseif a.type == "upgrade" then
					local ok, res = invoke("Troops", "Upgrade", "Set", { Troop = troop, Path = a.path })
					advance = ok and res == true
				elseif a.type == "sell" then
					local ok, res = invoke("Troops", "Sell", { Troop = troop })
					if ok and res then
						refs[a.id], sellFails, advance = nil, 0, true
					else
						sellFails += 1
						if sellFails >= CONFIG.SELL_FAIL_LIMIT then sellFails, advance = 0, true end
					end
				end
			end
			if advance then
				i += 1
				setStatus(("Strat: acao %d/%d (wave %d)"):format(i - 1, #strat.actions, wave))
			end
		end
		task.wait(CONFIG.ACTION_RETRY)
	end
	if i > #strat.actions then log("Strat concluida; esperando o fim da partida.") end
	state.playing = false
end

---------------------------------------------------------------------------------------------------
-- Fluxo: lobby -> partida -> lobby
---------------------------------------------------------------------------------------------------
local function queueSelf()
	local q = (typeof(queue_on_teleport) == "function" and queue_on_teleport)
		or (typeof(syn) == "table" and syn.queue_on_teleport)
	if not q then return false end
	return pcall(q, ('loadstring(game:HttpGet("%s"))()'):format(CONFIG.SCRIPT_URL))
end

local function goToLobby()
	if not queueSelf() then wrn("Executor sem queue_on_teleport: reexecute o script depois do teleporte.") end
	log("Voltando ao lobby")
	pcall(TeleportService.Teleport, TeleportService, CONFIG.LOBBY_PLACE_ID, LocalPlayer)
end

local function lobbyLoop()
	task.wait(CONFIG.LOBBY_START_DELAY)
	while state.running and IN_LOBBY do
		if settings.autofarm then
			if not settings.farmMap then
				wrn("Nenhuma strat escolhida. Grave uma numa partida primeiro.")
			else
				if not queueSelf() then wrn("Executor sem queue_on_teleport: reexecute o script na partida.") end
				log(("Criando partida: %s / %s"):format(CONFIG.MODE, settings.difficulty))
				local ok, err = invoke("Multiplayer", "v2:start", { count = 1, mode = CONFIG.MODE, difficulty = settings.difficulty })
				if not ok then wrn("v2:start falhou: " .. tostring(err)) end
			end
			task.wait(CONFIG.LOBBY_RETRY)
		else
			task.wait(1)
		end
	end
end

local function voteMap(map)
	local gui = LocalPlayer:WaitForChild("PlayerGui")
	local deadline = os.clock() + CONFIG.INTERMISSION_WAIT
	while os.clock() < deadline and not gui:FindFirstChild(CONFIG.INTERMISSION_GUI) and not currentMap() do
		task.wait(0.5)
	end
	if currentMap() or not gui:FindFirstChild(CONFIG.INTERMISSION_GUI) then return end
	local root = LocalPlayer.Character and LocalPlayer.Character:FindFirstChild("HumanoidRootPart")
	invoke("LobbyVoting", "Override", map)
	fire("LobbyVoting", "Vote", map, root and root.Position or Vector3.zero)
	fire("LobbyVoting", "Ready")
	log("Votei no mapa " .. map)
end

local function gameFlow()
	if settings.autofarm and settings.farmMap then voteMap(settings.farmMap) end

	local deadline = os.clock() + 60
	while state.running and not currentMap() and os.clock() < deadline do task.wait(0.5) end
	local map = currentMap()
	if not map then return wrn("Mapa da partida nao apareceu em ReplicatedStorage.State.Map") end
	log("Partida no mapa " .. map)

	if settings.autofarm then
		local strat, why = loadStrat(map)
		if not strat then
			wrn(why .. "; voltando ao lobby")
			task.wait(3)
			return goToLobby()
		end
		invoke("Difficulty", "Vote", settings.difficulty)
		invoke("Difficulty", "Ready")
		task.spawn(playStrat, strat)
	end

	while state.running and not isGameOver() do task.wait(0.5) end
	if not state.running then return end
	state.playing = false
	local hp = findPath(ReplicatedStorage, CONFIG.STATE_HEALTH_PATH)
	log("Fim da partida" .. (hp and (" (vida da base: " .. tostring(hp.Value) .. ")") or ""))
	if state.recording then stopRecording() end
	if settings.autofarm then
		task.wait(CONFIG.END_RETURN_DELAY)
		if state.running and settings.autofarm then goToLobby() end
	end
end

local function skipLoop()
	while state.running do
		if IN_GAME and settings.autoSkip and currentWave() and not isGameOver() then
			invoke("Voting", "Skip")
		end
		task.wait(CONFIG.SKIP_INTERVAL)
	end
end

---------------------------------------------------------------------------------------------------
-- Painel
---------------------------------------------------------------------------------------------------
local function guiParent()
	if typeof(gethui) == "function" then
		local ok, h = pcall(gethui)
		if ok and typeof(h) == "Instance" then return h end
	end
	local ok, core = pcall(function() return game:GetService("CoreGui") end)
	if ok and core and pcall(function() local f = Instance.new("Folder"); f.Parent = core; f:Destroy() end) then
		return core
	end
	return LocalPlayer:WaitForChild("PlayerGui")
end

local unload

local function buildGui()
	local BG, OFF, ON, TXT = Color3.fromRGB(20, 20, 32), Color3.fromRGB(55, 55, 75), Color3.fromRGB(70, 160, 90), Color3.fromRGB(235, 235, 245)
	local sg = Instance.new("ScreenGui")
	sg.Name = "KSN_TDS"
	sg.ResetOnSpawn = false
	sg.IgnoreGuiInset = true
	sg.DisplayOrder = 999

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(200, 0)
	frame.AutomaticSize = Enum.AutomaticSize.Y
	frame.Position = UDim2.new(0, 12, 0.3, 0)
	frame.BackgroundColor3 = BG
	frame.BorderSizePixel = 0
	frame.Parent = sg
	Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 8)
	local layout = Instance.new("UIListLayout", frame)
	layout.Padding = UDim.new(0, 4)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	local pad = Instance.new("UIPadding", frame)
	pad.PaddingTop, pad.PaddingBottom, pad.PaddingLeft, pad.PaddingRight = UDim.new(0, 6), UDim.new(0, 6), UDim.new(0, 6), UDim.new(0, 6)

	local order = 0
	local function nextOrder() order += 1 return order end

	local bar = Instance.new("TextLabel")
	bar.LayoutOrder = nextOrder()
	bar.Size = UDim2.new(1, 0, 0, 24)
	bar.BackgroundTransparency = 1
	bar.TextColor3 = TXT
	bar.Font = Enum.Font.GothamBlack
	bar.TextSize = 14
	bar.TextXAlignment = Enum.TextXAlignment.Left
	bar.Text = "KSN | TDS Farm"
	bar.Active = true
	bar.Parent = frame

	local minimize = Instance.new("TextButton")
	minimize.Size = UDim2.fromOffset(24, 24)
	minimize.Position = UDim2.new(1, -24, 0, 0)
	minimize.BackgroundColor3 = OFF
	minimize.TextColor3 = TXT
	minimize.Font = Enum.Font.GothamBold
	minimize.TextSize = 14
	minimize.Text = "-"
	minimize.Parent = bar
	Instance.new("UICorner", minimize).CornerRadius = UDim.new(0, 6)

	local dragging, dragStart, startPos
	bar.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging, dragStart, startPos = true, input.Position, frame.Position
			local c
			c = input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then dragging = false c:Disconnect() end
			end)
		end
	end)
	state.conns[#state.conns + 1] = UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local d = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)

	local function button(onClick)
		local b = Instance.new("TextButton")
		b.LayoutOrder = nextOrder()
		b.Size = UDim2.new(1, 0, 0, 30)
		b.BackgroundColor3 = OFF
		b.BorderSizePixel = 0
		b.TextColor3 = TXT
		b.Font = Enum.Font.GothamBold
		b.TextSize = 13
		b.Parent = frame
		Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
		b.Activated:Connect(function()
			local ok, err = pcall(onClick)
			if not ok then wrn("erro: " .. tostring(err)) end
			refreshGui()
		end)
		return b
	end

	local bFarm = button(function()
		settings.autofarm = not settings.autofarm
		saveSettings()
		if settings.autofarm then
			queueSelf()
			log("Autofarm ligado" .. (IN_GAME and "; reiniciando o fluxo na proxima partida" or ""))
			if IN_GAME and not state.playing and not isGameOver() then
				local map = currentMap()
				if not map then
					wrn("Mapa ainda indefinido; a strat comeca quando a partida definir o mapa.")
				else
					local strat, why = loadStrat(map)
					if strat then task.spawn(playStrat, strat) else wrn(why) end
				end
			end
		else
			state.playing = false
			log("Autofarm desligado")
		end
	end)
	local bSkip = button(function()
		settings.autoSkip = not settings.autoSkip
		saveSettings()
	end)
	local bRec = button(function()
		if state.recording then stopRecording() else startRecording() end
	end)
	local bMap = button(function()
		local maps = listStratMaps()
		if #maps == 0 then return wrn("Nenhuma strat salva ainda.") end
		settings.farmMap = Pure.nextIndex(maps, settings.farmMap)
		saveSettings()
	end)
	local bDiff = button(function()
		settings.difficulty = Pure.nextIndex(CONFIG.DIFFICULTIES, settings.difficulty)
		saveSettings()
	end)
	local bLobby = button(function() goToLobby() end)
	local bClose = button(function() unload() end)
	bClose.BackgroundColor3 = Color3.fromRGB(140, 50, 50)

	local status = Instance.new("TextLabel")
	status.LayoutOrder = nextOrder()
	status.Size = UDim2.new(1, 0, 0, 0)
	status.AutomaticSize = Enum.AutomaticSize.Y
	status.BackgroundTransparency = 1
	status.TextColor3 = Color3.fromRGB(190, 190, 210)
	status.Font = Enum.Font.Gotham
	status.TextSize = 11
	status.TextWrapped = true
	status.TextXAlignment = Enum.TextXAlignment.Left
	status.Text = ""
	status.Parent = frame

	local body = { bFarm, bSkip, bRec, bMap, bDiff, bLobby, bClose, status }
	local minimized = false
	minimize.Activated:Connect(function()
		minimized = not minimized
		for _, el in ipairs(body) do el.Visible = not minimized end
		minimize.Text = minimized and "+" or "-"
	end)

	local function paint(b, on, text)
		b.Text = text
		b.BackgroundColor3 = on and ON or OFF
	end
	refreshGui = function()
		if not sg.Parent then return end
		paint(bFarm, settings.autofarm, "Autofarm: " .. (settings.autofarm and "ON" or "OFF"))
		paint(bSkip, settings.autoSkip, "Auto skip: " .. (settings.autoSkip and "ON" or "OFF"))
		paint(bRec, state.recording, state.recording and "Gravando... (toque p/ salvar)" or "Gravar strat")
		paint(bMap, false, "Strat: " .. (settings.farmMap or "nenhuma"))
		paint(bDiff, false, "Dificuldade: " .. settings.difficulty)
		paint(bLobby, false, "Voltar ao lobby")
		bClose.Text = "Fechar script"
	end
	setStatus = function(msg)
		if sg.Parent then status.Text = msg end
	end

	sg.Parent = guiParent()
	state.gui = sg
	refreshGui()
end

---------------------------------------------------------------------------------------------------
-- Anti-AFK, unload e inicio
---------------------------------------------------------------------------------------------------
do
	local okVU, VirtualUser = pcall(game.GetService, game, "VirtualUser")
	if okVU and VirtualUser then
		state.conns[#state.conns + 1] = LocalPlayer.Idled:Connect(function()
			pcall(function()
				VirtualUser:CaptureController()
				VirtualUser:ClickButton2(Vector2.new())
			end)
		end)
	end
end

unload = function()
	if not state.running then return end
	state.running = false
	state.playing = false
	state.recording = false -- o hook fica instalado mas inerte
	for _, c in ipairs(state.conns) do pcall(function() c:Disconnect() end) end
	table.clear(state.conns)
	if state.gui then state.gui:Destroy() state.gui = nil end
	setStatus, refreshGui = function() end, function() end
	if env.__KSN_TDS and env.__KSN_TDS.unload == unload then env.__KSN_TDS = nil end
	print(TAG .. "Descarregado. (Autofarm salvo como " .. tostring(settings.autofarm) .. ")")
end

env.__KSN_TDS = { unload = unload, settings = settings, config = CONFIG }

buildGui()
if not HAS_FS then wrn("Executor sem writefile/readfile: strats nao podem ser salvas.") end
if IN_LOBBY then
	log("Lobby detectado." .. (settings.autofarm and " Autofarm vai criar a partida." or ""))
	task.spawn(lobbyLoop)
elseif IN_GAME then
	log("Partida detectada.")
	task.spawn(gameFlow)
	task.spawn(skipLoop)
else
	wrn(("PlaceId %d nao e o lobby nem a partida do TDS conhecidos (ver CONFIG)."):format(game.PlaceId))
end
