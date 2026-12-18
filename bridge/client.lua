--!nocheck
-- KSN Roblox Live Bridge | cliente do executor.
-- Conecta em ws://127.0.0.1:<porta> (servidor MCP bridge/server.py no mesmo PC) e executa os comandos que chegam.
-- Porta: getgenv().KSN_BRIDGE_PORT (padrao 8765). Reexecutar substitui a instancia anterior.

local env = (typeof(getgenv) == "function" and getgenv()) or _G
if env.__KSN_BRIDGE and type(env.__KSN_BRIDGE.stop) == "function" then
	pcall(env.__KSN_BRIDGE.stop)
end

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")

local PORT = tonumber(env.KSN_BRIDGE_PORT) or 8765
local URL = ("ws://127.0.0.1:%d"):format(PORT)
local RECONNECT_SECONDS = 3
local TAG = "[KSN Bridge] "

local wsConnect = (typeof(WebSocket) == "table" and WebSocket.connect)
	or (typeof(syn) == "table" and typeof(syn.websocket) == "table" and syn.websocket.connect)
if not wsConnect then
	warn(TAG .. "executor sem WebSocket.connect: a ponte nao funciona neste executor.")
	return
end

local state = { running = true, ws = nil, remoteLog = {}, remoteLogBase = 0, remoteLogging = false, hookInstalled = false }

---------------------------------------------------------------------------------------------------
-- Serializacao (valores Roblox -> JSON)
---------------------------------------------------------------------------------------------------
local MAX_TABLE_ENTRIES = 200

local function num(x)
	if x ~= x or x == math.huge or x == -math.huge then return tostring(x) end
	return x
end

local function ser(v, depth)
	depth = depth or 0
	local t = typeof(v)
	if v == nil then return nil end
	if t == "boolean" or t == "string" then return v end
	if t == "number" then return num(v) end
	if t == "Instance" then
		local ok, full = pcall(v.GetFullName, v)
		return { __instance = ok and full or tostring(v), class = v.ClassName }
	end
	if t == "Vector3" then return { __type = "Vector3", x = num(v.X), y = num(v.Y), z = num(v.Z) } end
	if t == "Vector2" then return { __type = "Vector2", x = num(v.X), y = num(v.Y) } end
	if t == "CFrame" then
		local p = v.Position
		local rx, ry, rz = v:ToEulerAnglesXYZ()
		return { __type = "CFrame", x = num(p.X), y = num(p.Y), z = num(p.Z),
			rx_deg = num(math.deg(rx)), ry_deg = num(math.deg(ry)), rz_deg = num(math.deg(rz)) }
	end
	if t == "table" then
		if depth >= 4 then return "<table depth limit>" end
		local n, count, isArray = #v, 0, true
		for k in pairs(v) do
			count += 1
			if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then isArray = false end
		end
		local out = {}
		if isArray and count == n then
			for i = 1, math.min(n, MAX_TABLE_ENTRIES) do out[i] = ser(v[i], depth + 1) end
			if n > MAX_TABLE_ENTRIES then out[#out + 1] = ("<%d more>"):format(n - MAX_TABLE_ENTRIES) end
		else
			local i = 0
			for k, val in pairs(v) do
				i += 1
				if i > MAX_TABLE_ENTRIES then out["<truncated>"] = count - MAX_TABLE_ENTRIES break end
				out[tostring(k)] = ser(val, depth + 1)
			end
		end
		return out
	end
	if t == "function" then return "<function>" end
	return { __type = t, value = tostring(v) }
end

---------------------------------------------------------------------------------------------------
-- Caminhos ("Workspace.Map.SamBoss", "game" = raiz)
---------------------------------------------------------------------------------------------------
local function resolve(path)
	if typeof(path) == "Instance" then return path end
	if type(path) ~= "string" or path == "" or path == "game" then return game end
	local node = game
	local first = true
	for seg in string.gmatch(path, "[^%.]+") do
		if first and seg == "game" then
			-- prefixo opcional
		else
			local child = node:FindFirstChild(seg)
			if not child and node == game then
				local ok, svc = pcall(game.GetService, game, seg)
				if ok then child = svc end
			end
			if not child then error(("'%s' nao encontrado dentro de %s"):format(seg, node:GetFullName()), 0) end
			node = child
		end
		first = false
	end
	return node
end

local function fullName(inst)
	local ok, n = pcall(inst.GetFullName, inst)
	return ok and n or tostring(inst)
end

---------------------------------------------------------------------------------------------------
-- Operacoes
---------------------------------------------------------------------------------------------------
local COMMON_PROPS = {
	"Name", "ClassName", "Archivable",
	-- BasePart
	"Position", "Size", "CFrame", "Anchored", "CanCollide", "CanTouch", "CanQuery", "Massless", "Transparency",
	"Material", "Color", "AssemblyLinearVelocity", "AssemblyAngularVelocity", "ReceiveAge",
	-- Model
	"PrimaryPart", "WorldPivot",
	-- Humanoid
	"Health", "MaxHealth", "WalkSpeed", "JumpPower", "JumpHeight", "RootPart", "Sit", "PlatformStand", "RigType",
	"DisplayName",
	-- Values / scripts / remotes
	"Value", "Enabled", "Disabled", "RunContext",
	-- GUI
	"Visible", "Text", "Image", "AbsolutePosition", "AbsoluteSize",
	-- Prompts / clicks / sons / luz
	"ActionText", "ObjectText", "HoldDuration", "MaxActivationDistance", "SoundId", "Playing", "Brightness",
	-- Player
	"UserId", "Team", "Character",
}

local ops = {}

function ops.ping()
	local lp = Players.LocalPlayer
	local char = lp and lp.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	return { placeId = game.PlaceId, jobId = game.JobId, player = lp and lp.Name, character = char ~= nil,
		position = root and ser(root.Position) or nil, time = os.clock() }
end

local function treeNode(inst, depth, maxChildren)
	local children = inst:GetChildren()
	local node = { name = inst.Name, class = inst.ClassName, childCount = #children }
	if depth > 0 and #children > 0 then
		node.children = {}
		for i = 1, math.min(#children, maxChildren) do
			node.children[i] = treeNode(children[i], depth - 1, maxChildren)
		end
		if #children > maxChildren then node.truncated = #children - maxChildren end
	end
	return node
end

function ops.tree(args)
	local inst = resolve(args.path)
	local r = treeNode(inst, tonumber(args.depth) or 2, tonumber(args.maxChildren) or 200)
	r.path = fullName(inst)
	return r
end

function ops.props(args)
	local inst = resolve(args.path)
	local props = {}
	local seen = {}
	local names = table.clone(COMMON_PROPS)
	for _, extra in ipairs(args.extra or {}) do names[#names + 1] = extra end
	for _, name in ipairs(names) do
		if not seen[name] then
			seen[name] = true
			local ok, value = pcall(function() return inst[name] end)
			if ok and typeof(value) ~= "RBXScriptSignal" and typeof(value) ~= "function" then
				props[name] = ser(value)
			end
		end
	end
	local attrs = {}
	for k, v in pairs(inst:GetAttributes()) do attrs[k] = ser(v) end
	local tags = {}
	local okTags, t = pcall(function() return inst:GetTags() end)
	if okTags then tags = t end
	local owned = nil
	if inst:IsA("BasePart") and typeof(isnetworkowner) == "function" then
		local ok, r = pcall(isnetworkowner, inst)
		if ok then owned = r end
	end
	return { path = fullName(inst), class = inst.ClassName, properties = props, attributes = attrs, tags = tags,
		isNetworkOwner = owned, childCount = #inst:GetChildren() }
end

function ops.find(args)
	local root = resolve(args.root)
	local needle = string.lower(args.name or "")
	local className = args.className or ""
	local limit = tonumber(args.limit) or 200
	local out, total = {}, 0
	for _, d in ipairs(root:GetDescendants()) do
		local okName = needle == "" or string.find(string.lower(d.Name), needle, 1, true) ~= nil
		local okClass = className == "" or d:IsA(className)
		if okName and okClass then
			total += 1
			if #out < limit then out[#out + 1] = { path = fullName(d), class = d.ClassName } end
		end
	end
	return { matches = out, total = total, truncated = total > #out }
end

function ops.remotes(args)
	local root = resolve(args.root)
	local limit = tonumber(args.limit) or 1000
	local out, total = {}, 0
	for _, d in ipairs(root:GetDescendants()) do
		if d:IsA("RemoteEvent") or d:IsA("UnreliableRemoteEvent") or d:IsA("RemoteFunction") then
			total += 1
			if #out < limit then out[#out + 1] = { path = fullName(d), class = d.ClassName } end
		end
	end
	return { remotes = out, total = total }
end

function ops.decompile(args)
	if typeof(decompile) ~= "function" then error("executor sem decompile()", 0) end
	local inst = resolve(args.path)
	if not (inst:IsA("LocalScript") or inst:IsA("ModuleScript") or inst:IsA("Script")) then
		error(fullName(inst) .. " nao e um script (" .. inst.ClassName .. ")", 0)
	end
	local ok, src = pcall(decompile, inst)
	if not ok then error("decompile falhou: " .. tostring(src), 0) end
	return src
end

-- Logger de remotes: hook unico de __namecall; ligado/desligado por flag (nunca desfeito, para nao
-- sobrescrever hooks de outros scripts).
local REMOTE_LOG_MAX = 2000
local function installHook()
	if state.hookInstalled then return end
	if typeof(hookmetamethod) ~= "function" or typeof(getnamecallmethod) ~= "function" then
		error("executor sem hookmetamethod/getnamecallmethod", 0)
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
					local serArgs = {}
					for i = 1, args.n do serArgs[i] = ser(args[i]) end
					local logT = state.remoteLog
					logT[#logT + 1] = { t = os.clock(), remote = fullName(self), method = method, args = serArgs }
					if #logT > REMOTE_LOG_MAX then
						table.remove(logT, 1)
						state.remoteLogBase += 1
					end
				end)
			end
		end
		return old(self, ...)
	end))
	state.hookInstalled = true
end

function ops.remotelog(args)
	local action = args.action or "read"
	if action == "start" then
		installHook()
		state.remoteLogging = true
	elseif action == "stop" then
		state.remoteLogging = false
	elseif action == "clear" then
		state.remoteLogBase += #state.remoteLog
		table.clear(state.remoteLog)
	end
	local since = tonumber(args.since) or 0
	local entries = {}
	for i, e in ipairs(state.remoteLog) do
		local index = state.remoteLogBase + i
		if index > since then
			e.index = index
			entries[#entries + 1] = e
		end
	end
	return { logging = state.remoteLogging, last = state.remoteLogBase + #state.remoteLog, entries = entries }
end

function ops.exec(args)
	local fn, compileErr = loadstring(args.code, "=bridge")
	if not fn then error("compilacao: " .. tostring(compileErr), 0) end
	local logs = {}
	local function capture(kind)
		return function(...)
			local parts = table.pack(...)
			for i = 1, parts.n do parts[i] = tostring(parts[i]) end
			logs[#logs + 1] = kind .. table.concat(parts, " ", 1, parts.n)
		end
	end
	if typeof(setfenv) == "function" and typeof(getfenv) == "function" then
		local base = getfenv(0)
		local sandboxEnv = setmetatable({
			print = capture(""), warn = capture("[warn] "), resolve = resolve, ser = ser,
		}, { __index = base, __newindex = base })
		pcall(setfenv, fn, sandboxEnv)
	else
		logs[#logs + 1] = "[bridge] executor sem setfenv: print/warn nao capturados"
	end
	local results = table.pack(xpcall(fn, debug.traceback))
	if not results[1] then error(tostring(results[2]), 0) end
	local out = {}
	for i = 2, results.n do out[i - 1] = ser(results[i]) end
	return out, logs
end

---------------------------------------------------------------------------------------------------
-- Conexao
---------------------------------------------------------------------------------------------------
local function send(tbl)
	local ws = state.ws
	if not ws then return end
	local ok, encoded = pcall(HttpService.JSONEncode, HttpService, tbl)
	if not ok then
		encoded = HttpService:JSONEncode({ id = tbl.id, ok = false, error = "falha ao serializar resposta: " .. tostring(encoded) })
	end
	pcall(function() ws:Send(encoded) end)
end

local function handle(raw)
	local okDecode, msg = pcall(HttpService.JSONDecode, HttpService, raw)
	if not okDecode or type(msg) ~= "table" or msg.id == nil then return end
	local op = ops[msg.op]
	if not op then
		return send({ id = msg.id, ok = false, error = "op desconhecida: " .. tostring(msg.op) })
	end
	task.spawn(function()
		local ok, result, logs = pcall(op, msg.args or {})
		if ok then
			send({ id = msg.id, ok = true, result = result, logs = logs })
		else
			send({ id = msg.id, ok = false, error = tostring(result) })
		end
	end)
end

local function connectOnce()
	local ok, ws = pcall(wsConnect, URL)
	if not ok or not ws then return false end
	state.ws = ws
	local closed = false
	ws.OnMessage:Connect(function(raw) handle(raw) end)
	ws.OnClose:Connect(function() closed = true end)
	local lp = Players.LocalPlayer
	local executor = "unknown"
	pcall(function() executor = tostring(identifyexecutor and identifyexecutor() or "unknown") end)
	send({ type = "hello", placeId = game.PlaceId, gameId = game.GameId, jobId = game.JobId,
		player = lp and lp.Name, executor = executor,
		capabilities = {
			decompile = typeof(decompile) == "function",
			hookmetamethod = typeof(hookmetamethod) == "function",
			isnetworkowner = typeof(isnetworkowner) == "function",
			setfenv = typeof(setfenv) == "function",
		} })
	print(TAG .. "conectado em " .. URL)
	while state.running and not closed do task.wait(0.5) end
	state.ws = nil
	return true
end

local function stop()
	state.running = false
	state.remoteLogging = false
	local ws = state.ws
	state.ws = nil
	if ws then pcall(function() ws:Close() end) end
	if env.__KSN_BRIDGE and env.__KSN_BRIDGE.stop == stop then env.__KSN_BRIDGE = nil end
	print(TAG .. "parado")
end

env.__KSN_BRIDGE = { stop = stop, resolve = resolve, ser = ser }

task.spawn(function()
	local warned = false
	while state.running do
		local connected = connectOnce()
		if not state.running then break end
		if connected then
			warn(TAG .. "desconectado; tentando de novo")
			warned = false
		elseif not warned then
			warn(TAG .. "servidor nao encontrado em " .. URL .. "; tentando a cada " .. RECONNECT_SECONDS .. "s")
			warned = true
		end
		task.wait(RECONNECT_SECONDS)
	end
end)

print(TAG .. "iniciado; procurando o servidor em " .. URL .. " (para parar: getgenv().__KSN_BRIDGE.stop())")
