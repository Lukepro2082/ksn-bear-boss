--!nocheck
-- KS NEXUS | Bear Alpha - ferramenta de boss (recon, fling por colisao, ataque por ownership, logger de remotes)
-- Executor client-side. Nada aqui depende de offsets: tudo e resolvido por API do Roblox em runtime.

---------------------------------------------------------------------------------------------------
-- CONFIG: todo valor dependente do jogo fica aqui, com a origem anotada.
---------------------------------------------------------------------------------------------------
local CONFIG = {
	-- MEDIDO: rota "BRNL - Bear Alpha" no roteador da LuaProtect (layer3). So usado para avisar se o jogo for outro.
	PLACE_ID = 3203685552,

	-- MEDIDO (Dex, prints do usuario): Workspace.Map.SamBoss, classe Model. So existe quando o mapa Arctic Valley
	-- vence a votacao. Filhos (15 diretos) e se tem Humanoid: NAO medidos ainda; o recon imprime.
	BOSS_PATH = { "Map", "SamBoss" },
	-- Fallback se o caminho mudar: busca case-insensitive, substring simples, no nome de Models com Humanoid.
	BOSS_NAME_PATTERN = "samboss",
	AUTO_POLL_SECONDS = 0.5,           -- intervalo do modo Auto procurando o boss

	-- NAO CALIBRADOS: valores tipicos de fling; ajuste se o boss nao for arremessado.
	FLING_SPIN = 9000,                 -- rad/s em Y aplicado no seu HumanoidRootPart
	FLING_LINEAR_BOOST = 10000,        -- multiplicador da velocidade replicada no Heartbeat
	FLING_UP_BOOST = 10000,            -- componente vertical extra replicada (studs/s)
	FLING_LEAD_SECONDS = 0.1,          -- predicao da posicao do boss pela velocidade dele
	FLING_ORBIT_RADIUS = 1.5,          -- studs; pequena orbita em volta do root do boss para garantir contato
	FLING_ORBIT_SPEED = 25,            -- rad/s da orbita

	-- NAO CALIBRADO: onde voce fica enquanto tenta ganhar ownership (ser o player mais perto do boss).
	OWNERSHIP_STANDOFF = Vector3.new(0, 18, 0),
	-- Tenta aumentar SimulationRadius via sethiddenproperty se o executor tiver. Pode nao ter efeito no Roblox atual.
	OWNERSHIP_TRY_SIMRADIUS = true,
	OWNERSHIP_VOID_MARGIN = 100,       -- studs abaixo de workspace.FallenPartsDestroyHeight

	REMOTE_LOG_MAX = 300,              -- entradas guardadas no ring buffer
	REMOTE_LOG_FILE = "ksn_bear_remotes.txt",

	KEYS = {
		RECON = Enum.KeyCode.F6,
		FLING = Enum.KeyCode.F7,
		OWNERSHIP = Enum.KeyCode.F8,
		REMOTE_LOG = Enum.KeyCode.F9,  -- F9 tambem abre o dev console do Roblox, o que ajuda a ler o log
		UNLOAD = Enum.KeyCode.End,
	},
}

---------------------------------------------------------------------------------------------------
-- Funcoes puras (verificaveis fora do jogo)
---------------------------------------------------------------------------------------------------
local Pure = {}

function Pure.isFiniteNumber(x)
	return type(x) == "number" and x == x and x ~= math.huge and x ~= -math.huge
end

function Pure.isSaneVec(x, y, z, limit)
	limit = limit or 1e6
	return Pure.isFiniteNumber(x) and Pure.isFiniteNumber(y) and Pure.isFiniteNumber(z)
		and math.abs(x) < limit and math.abs(y) < limit and math.abs(z) < limit
end

-- Posicao prevista = posicao + velocidade * lead. Velocidade absurda (teleporte do boss, glitch) e ignorada.
function Pure.predict(px, py, pz, vx, vy, vz, lead, maxSpeed)
	maxSpeed = maxSpeed or 500
	local speed = math.sqrt(vx * vx + vy * vy + vz * vz)
	if not Pure.isFiniteNumber(speed) or speed > maxSpeed then
		return px, py, pz
	end
	return px + vx * lead, py + vy * lead, pz + vz * lead
end

-- Offset horizontal da orbita no instante t.
function Pure.orbitOffset(t, radius, speed)
	local a = t * speed
	return math.cos(a) * radius, 0, math.sin(a) * radius
end

function Pure.nameMatches(name, pattern)
	if type(name) ~= "string" or type(pattern) ~= "string" or pattern == "" then
		return false
	end
	return string.find(string.lower(name), string.lower(pattern), 1, true) ~= nil
end

if not game then
	return Pure -- carregado fora do Roblox (checagem isolada)
end

---------------------------------------------------------------------------------------------------
-- Servicos e estado
---------------------------------------------------------------------------------------------------
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer
local env = (typeof(getgenv) == "function" and getgenv()) or _G

if env.__KSN_BEAR and type(env.__KSN_BEAR.unload) == "function" then
	pcall(env.__KSN_BEAR.unload)
end

local TAG = "[KSN Bear] "
local setStatus = function() end -- substituida quando o painel e criado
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

local state = {
	conns = {},          -- conexoes globais (input, foco, respawn)
	modeConns = {},      -- conexoes do modo ativo
	mode = nil,          -- "fling" | "ownership" | nil
	saved = nil,         -- estado do personagem salvo antes do modo
	remoteLogging = false,
	remoteLog = {},
	hookInstalled = false,
	unloaded = false,
	auto = false,        -- modo Auto: espera o boss aparecer e ataca com autoMethod
	autoMethod = "fling",
	gui = nil,
}

---------------------------------------------------------------------------------------------------
-- Personagem / boss
---------------------------------------------------------------------------------------------------
local function getMyCharacter()
	local char = LocalPlayer.Character
	if not char or not char.Parent then return nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	local root = char:FindFirstChild("HumanoidRootPart") or (hum and hum.RootPart)
	if not hum or not root or hum.Health <= 0 then return nil end
	return char, hum, root
end

local function modelRoot(model, hum)
	return (hum and hum.RootPart) or model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
end

local function isPlayerCharacter(model)
	return Players:GetPlayerFromCharacter(model) ~= nil
end

local function isOwned(part)
	if part.Anchored then return false end
	if typeof(isnetworkowner) == "function" then
		local ok, r = pcall(isnetworkowner, part)
		if ok and type(r) == "boolean" then return r end
	end
	-- ReceiveAge == 0: o cliente local esta simulando a peca (nao recebe fisica de ninguem).
	return part.ReceiveAge == 0
end

-- Lista todos os NPCs com Humanoid fora de personagens de players.
local function scanNpcs()
	local list = {}
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Humanoid") then
			local model = d.Parent
			if model and model:IsA("Model") and not isPlayerCharacter(model) then
				local root = modelRoot(model, d)
				list[#list + 1] = { model = model, hum = d, root = root }
			end
		end
	end
	return list
end

-- Humanoid e opcional: se o SamBoss nao tiver um, a vida nao e checada (so presenca e posicao).
local function bossValid(b)
	if not b then return false end
	local m, h, r = b.model, b.hum, b.root
	if not (m and m.Parent and r and r.Parent) then return false end
	if not m:IsDescendantOf(workspace) then return false end
	if h and (not h.Parent or h.Health <= 0) then return false end
	local p = r.Position
	return Pure.isSaneVec(p.X, p.Y, p.Z)
end

local function resolveBossPath()
	local node = workspace
	for _, name in ipairs(CONFIG.BOSS_PATH) do
		node = node:FindFirstChild(name)
		if not node then return nil end
	end
	return node:IsA("Model") and node or nil
end

local function bossFromModel(model)
	local hum = model:FindFirstChildWhichIsA("Humanoid", true)
	local root = (hum and hum.RootPart) or model:FindFirstChild("HumanoidRootPart", true) or model.PrimaryPart
	if not root or not root:IsA("BasePart") then return nil end
	return { model = model, hum = hum, root = root }
end

local function findBoss()
	local pathModel = resolveBossPath()
	if pathModel then
		local b = bossFromModel(pathModel)
		if bossValid(b) then return b end
	end
	local _, _, myRoot = getMyCharacter()
	local best, bestDist
	for _, npc in ipairs(scanNpcs()) do
		if Pure.nameMatches(npc.model.Name, CONFIG.BOSS_NAME_PATTERN) and bossValid(npc) then
			local dist = myRoot and (npc.root.Position - myRoot.Position).Magnitude or 0
			if not best or dist < bestDist then
				best, bestDist = npc, dist
			end
		end
	end
	return best
end

---------------------------------------------------------------------------------------------------
-- Recon
---------------------------------------------------------------------------------------------------
local function recon()
	if game.PlaceId ~= CONFIG.PLACE_ID then
		wrn("PlaceId atual", tostring(game.PlaceId), "diferente do esperado", tostring(CONFIG.PLACE_ID))
	end
	local _, _, myRoot = getMyCharacter()

	local samModel = resolveBossPath()
	if not samModel then
		log("Workspace." .. table.concat(CONFIG.BOSS_PATH, ".") .. " nao existe agora (mapa Arctic Valley nao ativo?)")
	else
		local b = bossFromModel(samModel)
		log(("SamBoss: humanoid=%s root=%s anchored=%s owned=%s"):format(
			b and b.hum and ("%s HP %.0f/%.0f"):format(b.hum:GetFullName(), b.hum.Health, b.hum.MaxHealth) or "nenhum",
			b and b.root:GetFullName() or "nenhum",
			b and tostring(b.root.Anchored) or "?",
			b and tostring(isOwned(b.root)) or "?"))
		for k, v in pairs(samModel:GetAttributes()) do log("  atributo", tostring(k), "=", tostring(v)) end
		for _, ch in ipairs(samModel:GetChildren()) do
			local extra = ""
			if ch:IsA("BasePart") then extra = (" anchored=%s"):format(tostring(ch.Anchored))
			elseif ch:IsA("ValueBase") then extra = " valor=" .. tostring(ch.Value) end
			log("  filho", ch.ClassName, ch.Name .. extra)
		end
	end

	local npcs = scanNpcs()
	table.sort(npcs, function(a, b) return a.hum.MaxHealth > b.hum.MaxHealth end)
	log(("NPCs com Humanoid: %d (top 15 por MaxHealth)"):format(#npcs))
	for i = 1, math.min(15, #npcs) do
		local n = npcs[i]
		local r = n.root
		local dist = (r and myRoot) and ("%.0f"):format((r.Position - myRoot.Position).Magnitude) or "?"
		log(("%s%s | HP %.0f/%.0f | root=%s anchored=%s owned=%s dist=%s"):format(
			Pure.nameMatches(n.model.Name, CONFIG.BOSS_NAME_PATTERN) and "[MATCH] " or "",
			n.model:GetFullName(), n.hum.Health, n.hum.MaxHealth,
			r and r.Name or "nil", r and tostring(r.Anchored) or "?", r and tostring(isOwned(r)) or "?", dist))
	end
	local remotes, count = {}, 0
	for _, d in ipairs(ReplicatedStorage:GetDescendants()) do
		if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") or d:IsA("UnreliableRemoteEvent") then
			count += 1
			if count <= 200 then remotes[#remotes + 1] = d.ClassName .. " " .. d:GetFullName() end
		end
	end
	log(("Remotes em ReplicatedStorage: %d (mostrando ate 200)"):format(count))
	for _, line in ipairs(remotes) do log("  " .. line) end
	log("Executor:", typeof(isnetworkowner) == "function" and "isnetworkowner OK" or "sem isnetworkowner (usando ReceiveAge)",
		"|", typeof(hookmetamethod) == "function" and "hookmetamethod OK" or "sem hookmetamethod",
		"|", typeof(sethiddenproperty) == "function" and "sethiddenproperty OK" or "sem sethiddenproperty")
end

---------------------------------------------------------------------------------------------------
-- Modos (fling / ownership) com caminho unico de limpeza
---------------------------------------------------------------------------------------------------
local function disconnectAll(t)
	for i = #t, 1, -1 do
		pcall(function() t[i]:Disconnect() end)
		t[i] = nil
	end
end

local function saveCharacter(char, root)
	local collide = {}
	for _, p in ipairs(char:GetDescendants()) do
		if p:IsA("BasePart") then collide[p] = p.CanCollide end
	end
	return { char = char, cframe = root.CFrame, collide = collide }
end

local function restoreCharacter(saved)
	if not saved then return end
	for part, value in pairs(saved.collide) do
		if part.Parent then pcall(function() part.CanCollide = value end) end
	end
	local char, _, root = getMyCharacter()
	if char == saved.char and root then
		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
		root.CFrame = saved.cframe
	end
end

local function stopMode(reason)
	if not state.mode then return end
	disconnectAll(state.modeConns)
	restoreCharacter(state.saved)
	log("Modo", state.mode, "parado" .. (reason and (" (" .. reason .. ")") or ""))
	state.mode, state.saved = nil, nil
end

local function startFling()
	local char, _, myRoot = getMyCharacter()
	if not char then return wrn("Sem personagem vivo.") end
	local boss = findBoss()
	if not boss then return wrn("SamBoss nao encontrado (mapa Arctic Valley nao ativo?). Use Recon.") end
	if boss.root.Anchored then wrn("Root do boss esta anchored: fling por colisao nao vai mover ele.") end

	state.mode = "fling"
	state.saved = saveCharacter(char, myRoot)
	local t0 = os.clock()
	local savedVel = Vector3.zero

	-- Antes da fisica: noclip nas outras partes e restaura a velocidade real (voce nao sai voando localmente).
	state.modeConns[#state.modeConns + 1] = RunService.Stepped:Connect(function()
		local c, _, r = getMyCharacter()
		if c ~= state.saved.char or not r then return stopMode("personagem mudou") end
		for part in pairs(state.saved.collide) do
			if part.Parent and part ~= r then part.CanCollide = false end
		end
		r.CanCollide = true
		r.AssemblyLinearVelocity = savedVel
	end)

	-- Depois da fisica: cola no boss e replica velocidade absurda + spin.
	state.modeConns[#state.modeConns + 1] = RunService.Heartbeat:Connect(function()
		local c, _, r = getMyCharacter()
		if c ~= state.saved.char or not r then return stopMode("personagem mudou") end
		if not bossValid(boss) then return stopMode("boss morto ou removido") end

		local bp, bv = boss.root.Position, boss.root.AssemblyLinearVelocity
		local px, py, pz = Pure.predict(bp.X, bp.Y, bp.Z, bv.X, bv.Y, bv.Z, CONFIG.FLING_LEAD_SECONDS)
		local ox, oy, oz = Pure.orbitOffset(os.clock() - t0, CONFIG.FLING_ORBIT_RADIUS, CONFIG.FLING_ORBIT_SPEED)
		r.CFrame = CFrame.new(px + ox, py + oy, pz + oz)

		savedVel = Vector3.zero
		r.AssemblyAngularVelocity = Vector3.new(0, CONFIG.FLING_SPIN, 0)
		r.AssemblyLinearVelocity = Vector3.new(
			bv.X * CONFIG.FLING_LINEAR_BOOST, CONFIG.FLING_UP_BOOST, bv.Z * CONFIG.FLING_LINEAR_BOOST)
	end)

	log("Fling iniciado em", boss.model:GetFullName(), "| F7 para parar")
end

local function startOwnership()
	local char, _, myRoot = getMyCharacter()
	if not char then return wrn("Sem personagem vivo.") end
	local boss = findBoss()
	if not boss then return wrn("SamBoss nao encontrado (mapa Arctic Valley nao ativo?). Use Recon.") end
	if boss.root.Anchored then return wrn("Root do boss esta anchored: ownership nao se aplica.") end

	state.mode = "ownership"
	state.saved = saveCharacter(char, myRoot)
	local announced = false
	local simRadiusWorks = CONFIG.OWNERSHIP_TRY_SIMRADIUS and typeof(sethiddenproperty) == "function"

	state.modeConns[#state.modeConns + 1] = RunService.Heartbeat:Connect(function()
		local c, _, r = getMyCharacter()
		if c ~= state.saved.char or not r then return stopMode("personagem mudou") end
		if not bossValid(boss) then return stopMode("boss morto ou removido") end

		if simRadiusWorks then
			simRadiusWorks = pcall(sethiddenproperty, LocalPlayer, "SimulationRadius", 1000)
		end

		-- Fica acima do boss para ser o player mais proximo (ownership automatica vai para o mais perto).
		r.AssemblyLinearVelocity = Vector3.zero
		r.CFrame = CFrame.new(boss.root.Position + CONFIG.OWNERSHIP_STANDOFF)

		if isOwned(boss.root) then
			if not announced then log("Ownership do boss obtida: mandando para o void.") announced = true end
			local p = boss.root.Position
			local voidY = workspace.FallenPartsDestroyHeight - CONFIG.OWNERSHIP_VOID_MARGIN
			boss.root.CFrame = CFrame.new(p.X, voidY, p.Z)
			boss.root.AssemblyLinearVelocity = Vector3.new(0, -5000, 0)
		end
	end)

	log("Ownership iniciado em", boss.model:GetFullName(), "| F8 para parar. Se nunca disser 'obtida', o servidor e dono do boss.")
end

---------------------------------------------------------------------------------------------------
-- Logger de remotes (para achar o remote de dano e montar o metodo por remote)
---------------------------------------------------------------------------------------------------
local function serialize(v, depth)
	depth = depth or 0
	local t = typeof(v)
	if t == "Instance" then return v:GetFullName() end
	if t == "string" then return ("%q"):format(#v > 120 and v:sub(1, 120) .. "..." or v) end
	if t == "table" then
		if depth >= 2 then return "{...}" end
		local parts, n = {}, 0
		for k, val in pairs(v) do
			n += 1
			if n > 20 then parts[#parts + 1] = "..." break end
			parts[#parts + 1] = "[" .. serialize(k, depth + 1) .. "]=" .. serialize(val, depth + 1)
		end
		return "{" .. table.concat(parts, ", ") .. "}"
	end
	return t .. "(" .. tostring(v) .. ")"
end

local function installHook()
	if state.hookInstalled then return true end
	if typeof(hookmetamethod) ~= "function" or typeof(getnamecallmethod) ~= "function" then
		wrn("Executor sem hookmetamethod/getnamecallmethod: logger indisponivel.")
		return false
	end
	local wrap = (typeof(newcclosure) == "function" and newcclosure) or function(f) return f end
	local isOurs = (typeof(checkcaller) == "function" and checkcaller) or function() return false end
	local old
	old = hookmetamethod(game, "__namecall", wrap(function(self, ...)
		if state.remoteLogging and not isOurs() then
			local method = getnamecallmethod()
			if method == "FireServer" or method == "InvokeServer" then
				local args = table.pack(...)
				pcall(function()
					local out = {}
					for i = 1, args.n do out[i] = serialize(args[i]) end
					local line = ("%.2f %s %s(%s)"):format(os.clock(), self:GetFullName(), method, table.concat(out, ", "))
					local logT = state.remoteLog
					logT[#logT + 1] = line
					if #logT > CONFIG.REMOTE_LOG_MAX then table.remove(logT, 1) end
				end)
			end
		end
		return old(self, ...)
	end))
	state.hookInstalled = true
	return true
end

local function toggleRemoteLog()
	if not state.remoteLogging then
		if not installHook() then return end
		table.clear(state.remoteLog)
		state.remoteLogging = true
		log("Logger ligado: bata no boss normalmente por alguns segundos e aperte F9 de novo.")
		return
	end
	state.remoteLogging = false
	log(("Logger desligado: %d chamadas"):format(#state.remoteLog))
	for _, line in ipairs(state.remoteLog) do print(line) end
	if typeof(writefile) == "function" then
		local ok = pcall(writefile, CONFIG.REMOTE_LOG_FILE, table.concat(state.remoteLog, "\n"))
		if ok then log("Salvo em workspace/" .. CONFIG.REMOTE_LOG_FILE .. " do executor") end
	end
end

---------------------------------------------------------------------------------------------------
-- Controle: modos, auto, unload
---------------------------------------------------------------------------------------------------
local refreshGui = function() end -- substituida quando o painel e criado
local focused = true

local starters = { fling = function() startFling() end, ownership = function() startOwnership() end }

local function toggleMode(name)
	if state.mode == name then
		if state.auto then
			state.auto = false
			log("Auto desligado (modo parado manualmente)")
		end
		stopMode()
	else
		if state.mode then stopMode("trocando de modo") end
		starters[name]()
	end
	refreshGui()
end

local function toggleAuto()
	state.auto = not state.auto
	if state.auto then
		log("Auto ligado (" .. state.autoMethod .. "): esperando o SamBoss aparecer")
	else
		if state.mode then stopMode("auto desligado") end
		log("Auto desligado")
	end
	refreshGui()
end

local function cycleAutoMethod()
	state.autoMethod = (state.autoMethod == "fling") and "ownership" or "fling"
	if state.auto and state.mode and state.mode ~= state.autoMethod then stopMode("metodo trocado") end
	log("Metodo do Auto: " .. state.autoMethod)
	refreshGui()
end

local unload -- definido depois do painel

---------------------------------------------------------------------------------------------------
-- Painel na tela (funciona com toque e mouse)
---------------------------------------------------------------------------------------------------
local function guiParent()
	if typeof(gethui) == "function" then
		local ok, h = pcall(gethui)
		if ok and typeof(h) == "Instance" then return h end
	end
	local ok, core = pcall(function() return game:GetService("CoreGui") end)
	if ok and core then
		local okTest = pcall(function() local f = Instance.new("Folder"); f.Parent = core; f:Destroy() end)
		if okTest then return core end
	end
	return LocalPlayer:WaitForChild("PlayerGui")
end

local function buildGui()
	local COLOR_BG = Color3.fromRGB(20, 20, 32)
	local COLOR_OFF = Color3.fromRGB(55, 55, 75)
	local COLOR_ON = Color3.fromRGB(70, 160, 90)
	local COLOR_TEXT = Color3.fromRGB(235, 235, 245)

	local sg = Instance.new("ScreenGui")
	sg.Name = "KSN_BearBoss"
	sg.ResetOnSpawn = false
	sg.IgnoreGuiInset = true
	sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	sg.DisplayOrder = 999

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(190, 0)
	frame.AutomaticSize = Enum.AutomaticSize.Y
	frame.Position = UDim2.new(0, 12, 0.35, 0)
	frame.BackgroundColor3 = COLOR_BG
	frame.BorderSizePixel = 0
	frame.Parent = sg
	Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 8)

	local list = Instance.new("UIListLayout", frame)
	list.Padding = UDim.new(0, 4)
	list.SortOrder = Enum.SortOrder.LayoutOrder
	local pad = Instance.new("UIPadding", frame)
	pad.PaddingTop, pad.PaddingBottom = UDim.new(0, 6), UDim.new(0, 6)
	pad.PaddingLeft, pad.PaddingRight = UDim.new(0, 6), UDim.new(0, 6)

	local order = 0
	local function makeButton(text, onClick)
		order += 1
		local b = Instance.new("TextButton")
		b.LayoutOrder = order
		b.Size = UDim2.new(1, 0, 0, 30)
		b.BackgroundColor3 = COLOR_OFF
		b.BorderSizePixel = 0
		b.TextColor3 = COLOR_TEXT
		b.Font = Enum.Font.GothamBold
		b.TextSize = 13
		b.AutoButtonColor = true
		b.Text = text
		b.Parent = frame
		Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
		b.Activated:Connect(function()
			local ok, err = pcall(onClick)
			if not ok then wrn("erro: " .. tostring(err)) end
		end)
		return b
	end

	-- Barra de titulo: arrastar + minimizar
	order += 1
	local bar = Instance.new("TextLabel")
	bar.LayoutOrder = order
	bar.Size = UDim2.new(1, 0, 0, 24)
	bar.BackgroundTransparency = 1
	bar.TextColor3 = COLOR_TEXT
	bar.Font = Enum.Font.GothamBlack
	bar.TextSize = 14
	bar.TextXAlignment = Enum.TextXAlignment.Left
	bar.Text = "KSN | Sam Boss"
	bar.Active = true
	bar.Parent = frame

	local minimize = Instance.new("TextButton")
	minimize.Size = UDim2.fromOffset(24, 24)
	minimize.Position = UDim2.new(1, -24, 0, 0)
	minimize.BackgroundColor3 = COLOR_OFF
	minimize.TextColor3 = COLOR_TEXT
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
				if input.UserInputState == Enum.UserInputState.End then
					dragging = false
					c:Disconnect()
				end
			end)
		end
	end)
	state.conns[#state.conns + 1] = UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local d = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)

	local bAuto = makeButton("", toggleAuto)
	local bMethod = makeButton("", cycleAutoMethod)
	local bFling = makeButton("", function() toggleMode("fling") end)
	local bOwn = makeButton("", function() toggleMode("ownership") end)
	local bRecon = makeButton("Recon", recon)
	local bLog = makeButton("", function() toggleRemoteLog() refreshGui() end)
	local bClose = makeButton("Fechar script", function() unload() end)
	bClose.BackgroundColor3 = Color3.fromRGB(140, 50, 50)

	order += 1
	local status = Instance.new("TextLabel")
	status.LayoutOrder = order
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

	local body = { bAuto, bMethod, bFling, bOwn, bRecon, bLog, bClose, status }
	local minimized = false
	minimize.Activated:Connect(function()
		minimized = not minimized
		for _, el in ipairs(body) do el.Visible = not minimized end
		minimize.Text = minimized and "+" or "-"
	end)

	local function paint(b, on, text)
		b.Text = text
		b.BackgroundColor3 = on and COLOR_ON or COLOR_OFF
	end

	refreshGui = function()
		if not sg.Parent then return end
		paint(bAuto, state.auto, "Auto: " .. (state.auto and "ON" or "OFF"))
		paint(bMethod, false, "Metodo do Auto: " .. (state.autoMethod == "fling" and "Fling" or "Ownership"))
		paint(bFling, state.mode == "fling", "Fling: " .. (state.mode == "fling" and "ON" or "OFF"))
		paint(bOwn, state.mode == "ownership", "Ownership: " .. (state.mode == "ownership" and "ON" or "OFF"))
		paint(bLog, state.remoteLogging, "Logger de remotes: " .. (state.remoteLogging and "ON" or "OFF"))
	end
	setStatus = function(msg)
		if sg.Parent then status.Text = msg end
	end

	sg.Parent = guiParent()
	state.gui = sg
	refreshGui()
end

---------------------------------------------------------------------------------------------------
-- Unload, input, foco, respawn, loop do Auto
---------------------------------------------------------------------------------------------------
unload = function()
	if state.unloaded then return end
	state.unloaded = true
	state.auto = false
	stopMode("unload")
	state.remoteLogging = false -- o hook de __namecall fica instalado mas inerte; restaurar poderia sobrescrever hooks de outros scripts
	disconnectAll(state.conns)
	if state.gui then state.gui:Destroy() state.gui = nil end
	setStatus, refreshGui = function() end, function() end
	if env.__KSN_BEAR and env.__KSN_BEAR.unload == unload then env.__KSN_BEAR = nil end
	print(TAG .. "Descarregado.")
end

state.conns[#state.conns + 1] = UserInputService.InputBegan:Connect(function(input, processed)
	if processed or input.UserInputType ~= Enum.UserInputType.Keyboard then return end
	local k = input.KeyCode
	if k == CONFIG.KEYS.RECON then recon()
	elseif k == CONFIG.KEYS.FLING then toggleMode("fling")
	elseif k == CONFIG.KEYS.OWNERSHIP then toggleMode("ownership")
	elseif k == CONFIG.KEYS.REMOTE_LOG then toggleRemoteLog() refreshGui()
	elseif k == CONFIG.KEYS.UNLOAD then unload()
	end
end)

state.conns[#state.conns + 1] = UserInputService.WindowFocusReleased:Connect(function()
	focused = false
	stopMode("janela perdeu foco")
	refreshGui()
end)

state.conns[#state.conns + 1] = UserInputService.WindowFocused:Connect(function()
	focused = true
end)

state.conns[#state.conns + 1] = LocalPlayer.CharacterAdded:Connect(function()
	stopMode("respawn")
	refreshGui()
end)

-- Auto: com o toggle ligado, inicia o metodo escolhido sempre que o SamBoss existir e voce estiver vivo.
-- Os proprios modos param sozinhos quando o boss morre/some, quando voce morre ou quando a janela perde o foco.
task.spawn(function()
	while not state.unloaded do
		task.wait(CONFIG.AUTO_POLL_SECONDS)
		if state.unloaded then break end
		if state.auto and focused and not state.mode and getMyCharacter() and findBoss() then
			local ok, err = pcall(starters[state.autoMethod])
			if not ok then wrn("auto: " .. tostring(err)) end
		end
		refreshGui()
	end
end)

buildGui()
env.__KSN_BEAR = { unload = unload, recon = recon, findBoss = findBoss, config = CONFIG }
log("Carregado. Use o painel (ou F6 recon, F7 fling, F8 ownership, F9 logger, End fechar).")
