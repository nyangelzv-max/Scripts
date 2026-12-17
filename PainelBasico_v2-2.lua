--[[
	PAINEL BÁSICO 2.0  |  LocalScript
	Onde colocar: StarterPlayer > StarterPlayerScripts

	Painel arrastável, criado 100% por código, com 4 áreas:
	  1) Personagem -> velocidade e pulo do Humanoid (JumpPower ou JumpHeight)
	  2) Câmera     -> campo de visão (FOV)
	  3) NPCs       -> destaque azul (Highlight) em modelos com Humanoid que não são jogadores
	  4) Detecção   -> raycast do centro da câmera: mostra NPC, jogador ou objeto mirado

	LIMITAÇÃO (cliente x servidor):
	Este é um LocalScript. Velocidade, pulo e FOV mudam só no SEU cliente: o servidor não
	enxerga esses valores e o próprio jogo (ou um anti-cheat) pode revertê-los. Num jogo
	multiplayer seu, valores que precisam valer para todos devem ser validados e aplicados
	por um Script no servidor (por exemplo, recebendo o pedido via RemoteEvent). Isso NÃO
	foi implementado de propósito: o painel é uma ferramenta local de teste e depuração.
]]

--------------------------------------------------------------------
-- 1. SERVIÇOS
--------------------------------------------------------------------
local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")

--------------------------------------------------------------------
-- 2. CONFIGURAÇÕES (tudo que é personalizável fica aqui)
--------------------------------------------------------------------
local CONFIG = {
	VERSION = "2.0",
	GUI_NAME = "PainelBasico",
	HUMANOID_TIMEOUT = 5, -- segundos esperando o Humanoid aparecer após o spawn

	-- Estado inicial do painel
	DEFAULTS = {
		npcEnabled = false,
		detectionEnabled = true,
		collapsed = false,
	},

	-- Atributos ajustados pelos botões [-] e [+]
	--   target: "humanoid" ou "camera" | property: propriedade real do Roblox
	--   min/max: limites | step: quanto muda por clique | decimals: casas exibidas
	STATS = {
		walkSpeed = { label = "Velocidade", target = "humanoid", property = "WalkSpeed", min = 4, max = 100, step = 4, decimals = 0 },
		jumpPower = { label = "Pulo (força)", target = "humanoid", property = "JumpPower", min = 10, max = 200, step = 10, decimals = 0 },
		jumpHeight = { label = "Pulo (altura)", target = "humanoid", property = "JumpHeight", min = 1, max = 50, step = 1, decimals = 1 },
		fieldOfView = { label = "Campo de visão", target = "camera", property = "FieldOfView", min = 30, max = 120, step = 5, decimals = 0 },
	},

	-- Destaque de NPCs
	NPC = {
		FILL_COLOR = Color3.fromRGB(0, 140, 255), -- azul
		FILL_TRANSPARENCY = 0.5,
		OUTLINE_COLOR = Color3.fromRGB(255, 255, 255),
		OUTLINE_TRANSPARENCY = 0,
		DEPTH_MODE = Enum.HighlightDepthMode.AlwaysOnTop, -- Occluded = não aparece através de paredes
		MAX_HIGHLIGHTS = 31, -- limite do Roblox: só ~31 Highlights são desenhados ao mesmo tempo
		RANK_INTERVAL = 1, -- segundos entre reordenações (só roda se houver NPCs demais)
		HIGHLIGHT_NAME = "PainelBasico_NpcHighlight",
		TAG = "PainelBasico_NpcHighlight", -- usada para limpar sobras de execuções anteriores
	},

	-- Detecção de objetos
	DETECTION = {
		INTERVAL = 0.1, -- segundos entre cada raycast
		DISTANCE = 100, -- alcance do raio, em studs
	},

	-- Aparência (tema escuro)
	THEME = {
		PANEL = Color3.fromRGB(18, 20, 26),
		SURFACE = Color3.fromRGB(30, 33, 43),
		STROKE = Color3.fromRGB(50, 55, 69),
		TEXT = Color3.fromRGB(232, 234, 240),
		MUTED = Color3.fromRGB(139, 147, 167),
		DISABLED = Color3.fromRGB(88, 94, 110),
		ACCENT = Color3.fromRGB(59, 156, 255),
		SWITCH_OFF = Color3.fromRGB(62, 67, 82),
		KNOB = Color3.fromRGB(255, 255, 255),
		FONT = Enum.Font.Gotham,
		FONT_MEDIUM = Enum.Font.GothamMedium,
		FONT_BOLD = Enum.Font.GothamBold,
	},

	-- Medidas (celular usa alvos de toque maiores)
	LAYOUT = {
		MARGIN = 10, -- distância mínima das bordas da tela
		PADDING = 10, -- espaço interno do painel
		GAP = 6, -- espaço entre elementos
		MIN_BODY_HEIGHT = 80,
		CARD_HEIGHT = 54,
		VALUE_WIDTH = 52,
		PANEL_WIDTH = { DESKTOP = 264, TOUCH = 284 },
		ROW_HEIGHT = { DESKTOP = 32, TOUCH = 40 },
		HEADER_HEIGHT = { DESKTOP = 34, TOUCH = 42 },
		TEXT_SIZE = { DESKTOP = 13, TOUCH = 15 },
	},

	-- Textos exibidos (centralizados para facilitar tradução)
	TEXT = {
		TITLE = "Painel Básico",
		SECTION_CHARACTER = "PERSONAGEM",
		SECTION_CAMERA = "CÂMERA",
		SECTION_NPC = "NPCS",
		SECTION_DETECTION = "DETECÇÃO",
		NPC_SWITCH = "Destacar NPCs",
		DETECTION_SWITCH = "Detecção de objetos",
		NO_VALUE = "--",
		NPC_OFF = "Desligado",
		NPC_STATUS = "%.0f NPCs · %.0f destacados",
		DETECTION_OFF = "Detecção desligada",
		NO_CAMERA = "Sem câmera disponível",
		NOTHING = "Nada à frente",
		KIND_NPC = "NPC",
		KIND_PLAYER = "Jogador",
		KIND_TERRAIN = "Terreno",
		KIND_OBJECT = "Objeto",
		HEALTH = "Vida %.0f/%.0f",
		DISTANCE = "%.0f studs",
	},
}

--------------------------------------------------------------------
-- 3. UTILIDADES
--------------------------------------------------------------------
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

-- Guarda conexões, instâncias e funções para limpar tudo de uma vez
local function createMaid()
	local items = {}
	local maid = {}

	function maid.give(item)
		items[#items + 1] = item
		return item
	end

	function maid.clean()
		local pending = items
		items = {}
		for _, item in ipairs(pending) do
			local kind = typeof(item)
			if kind == "RBXScriptConnection" then
				item:Disconnect()
			elseif kind == "Instance" then
				item:Destroy()
			elseif kind == "function" then
				item()
			end
		end
	end

	return maid
end

-- Tarefa periódica leve: UMA conexão Heartbeat com limitador de frequência.
-- Se a tarefa der erro, avisa uma vez e para (evita spam no Output).
local function createTicker(interval, callback, runImmediately)
	local ticker = {}
	local connection = nil
	local elapsed = 0

	function ticker.start()
		if connection then
			return
		end
		elapsed = runImmediately and interval or 0
		connection = RunService.Heartbeat:Connect(function(deltaTime)
			elapsed = elapsed + deltaTime
			if elapsed < interval then
				return
			end
			elapsed = 0
			local ok, err = pcall(callback)
			if not ok then
				warn("[PainelBasico] erro em tarefa periódica: " .. tostring(err))
				ticker.stop()
			end
		end)
	end

	function ticker.stop()
		if connection then
			connection:Disconnect()
			connection = nil
		end
	end

	function ticker.isRunning()
		return connection ~= nil
	end

	return ticker
end

-- Cria uma instância com propriedades e pai (o pai vai por último: é mais rápido)
local function create(className, properties, parent)
	local instance = Instance.new(className)
	for property, value in pairs(properties) do
		instance[property] = value
	end
	instance.Parent = parent
	return instance
end

local function merge(base, extra)
	local result = {}
	for key, value in pairs(base) do
		result[key] = value
	end
	for key, value in pairs(extra) do
		result[key] = value
	end
	return result
end

local function round(value, decimals)
	local factor = 10 ^ decimals
	return math.floor(value * factor + 0.5) / factor
end

local function formatNumber(value, decimals)
	return string.format("%." .. decimals .. "f", value)
end

-- Só mexe na GUI se o texto realmente mudou
local function setText(label, text)
	if label.Text ~= text then
		label.Text = text
	end
end

--------------------------------------------------------------------
-- 4. ESTADO (única fonte de verdade da interface)
--   Chaves: walkSpeed, jumpPower, jumpHeight, jumpStat, fieldOfView,
--           npcEnabled, npcCount, npcHighlighted,
--           detectionEnabled, targetTitle, targetDetail, collapsed
--   Os sistemas escrevem aqui; a interface apenas lê e se redesenha.
--------------------------------------------------------------------
local State = {}
do
	local values = {}
	local subscribers = {}

	function State.get(key)
		return values[key]
	end

	-- Só notifica quando o valor muda de fato
	function State.set(key, value)
		if values[key] == value then
			return
		end
		values[key] = value
		for _, callback in ipairs(subscribers) do
			callback(key, value)
		end
	end

	function State.subscribe(callback)
		subscribers[#subscribers + 1] = callback
	end
end

--------------------------------------------------------------------
-- 5. PERSONAGEM E CÂMERA
--------------------------------------------------------------------

-- 5.1 Acompanha o personagem atual e seu Humanoid (spawn, morte, respawn)
local CharacterTracker = { character = nil, humanoid = nil }
do
	local listeners = {}
	local characterMaid = createMaid()
	local moduleMaid = createMaid()
	local token = 0 -- invalida esperas antigas quando o personagem muda de novo

	local function publish(character, humanoid)
		CharacterTracker.character = character
		CharacterTracker.humanoid = humanoid
		for _, callback in ipairs(listeners) do
			callback(character, humanoid)
		end
	end

	local function bind(character)
		token = token + 1
		local myToken = token
		characterMaid.clean()
		publish(character, nil) -- personagem existe, Humanoid ainda não

		local humanoid = character:WaitForChild("Humanoid", CONFIG.HUMANOID_TIMEOUT)
		if myToken ~= token or not humanoid or not humanoid:IsA("Humanoid") then
			return
		end

		characterMaid.give(humanoid.AncestryChanged:Connect(function()
			if humanoid.Parent ~= character or not character:IsDescendantOf(game) then
				publish(character, nil)
			end
		end))
		publish(character, humanoid)
	end

	local function unbind()
		token = token + 1
		characterMaid.clean()
		publish(nil, nil)
	end

	-- Recebe (character, humanoid) agora e a cada mudança. Retorna uma função para cancelar.
	function CharacterTracker.subscribe(callback)
		listeners[#listeners + 1] = callback
		callback(CharacterTracker.character, CharacterTracker.humanoid)
		return function()
			for index, listener in ipairs(listeners) do
				if listener == callback then
					table.remove(listeners, index)
					break
				end
			end
		end
	end

	function CharacterTracker.start()
		moduleMaid.give(player.CharacterAdded:Connect(bind))
		moduleMaid.give(player.CharacterRemoving:Connect(unbind))
		if player.Character then
			task.spawn(bind, player.Character)
		end
	end

	function CharacterTracker.stop()
		token = token + 1
		moduleMaid.clean()
		characterMaid.clean()
	end
end

-- 5.2 Velocidade, pulo e FOV
--   O valor mostrado é SEMPRE o valor real da propriedade (lido do Humanoid/câmera).
--   O que o jogador escolhe fica guardado em `overrides` para reaplicar após o respawn.
local Stats = {}
do
	local overrides = {}
	local humanoidMaid = createMaid()
	local cameraMaid = createMaid()
	local moduleMaid = createMaid()
	local currentHumanoid = nil

	local function getTarget(definition)
		if definition.target == "camera" then
			return Workspace.CurrentCamera
		end
		return currentHumanoid
	end

	-- Valor real da propriedade, ou nil se o alvo não existe
	local function readStat(statId)
		local definition = CONFIG.STATS[statId]
		local target = getTarget(definition)
		if not target then
			return nil
		end
		return target[definition.property]
	end

	local function syncHumanoidStats()
		State.set("walkSpeed", readStat("walkSpeed"))
		State.set("jumpPower", readStat("jumpPower"))
		State.set("jumpHeight", readStat("jumpHeight"))
		-- Qual pulo vale depende da configuração do Humanoid (UseJumpPower)
		if currentHumanoid and not currentHumanoid.UseJumpPower then
			State.set("jumpStat", "jumpHeight")
		else
			State.set("jumpStat", "jumpPower")
		end
	end

	local function syncCamera()
		State.set("fieldOfView", readStat("fieldOfView"))
	end

	local function applyOverride(statId)
		local value = overrides[statId]
		local definition = CONFIG.STATS[statId]
		local target = getTarget(definition)
		if value ~= nil and target then
			target[definition.property] = value
		end
	end

	local function onHumanoidChanged(_, humanoid)
		humanoidMaid.clean()
		currentHumanoid = humanoid
		if humanoid then
			for _, property in ipairs({ "WalkSpeed", "JumpPower", "JumpHeight", "UseJumpPower" }) do
				humanoidMaid.give(humanoid:GetPropertyChangedSignal(property):Connect(syncHumanoidStats))
			end
			applyOverride("walkSpeed")
			applyOverride("jumpPower")
			applyOverride("jumpHeight")
		end
		syncHumanoidStats()
	end

	local function bindCamera()
		cameraMaid.clean()
		local camera = Workspace.CurrentCamera
		if camera then
			cameraMaid.give(camera:GetPropertyChangedSignal("FieldOfView"):Connect(syncCamera))
			applyOverride("fieldOfView")
		end
		syncCamera()
	end

	function Stats.start()
		moduleMaid.give(CharacterTracker.subscribe(onHumanoidChanged))
		moduleMaid.give(Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bindCamera))
		bindCamera()
	end

	-- Qual dos dois pulos está valendo agora
	function Stats.activeJumpStat()
		return State.get("jumpStat") or "jumpPower"
	end

	-- direction: -1 (botão [-]) ou 1 (botão [+])
	function Stats.step(statId, direction)
		local definition = CONFIG.STATS[statId]
		local current = readStat(statId)
		if not definition or current == nil then
			return -- sem personagem/câmera no momento
		end
		if (direction > 0 and current >= definition.max) or (direction < 0 and current <= definition.min) then
			return -- já está no limite
		end

		local value = round(current + direction * definition.step, definition.decimals)
		value = math.clamp(value, definition.min, definition.max)
		overrides[statId] = value
		getTarget(definition)[definition.property] = value
		State.set(statId, readStat(statId)) -- atualiza a interface na hora
	end

	function Stats.stop()
		moduleMaid.clean()
		humanoidMaid.clean()
		cameraMaid.clean()
	end
end

--------------------------------------------------------------------
-- 6. NPCs (identificação e destaque)
--   Por eventos: uma varredura inicial ao ligar + DescendantAdded/Removing.
--   Desligado = nenhuma conexão, nenhum Highlight, nenhum processamento.
--------------------------------------------------------------------
local Npcs = {}
do
	local settings = CONFIG.NPC
	local entries = {} -- [Model] = { id, model, highlight, distance }
	local count = 0
	local nextId = 0
	local enabled = nil -- nil = ainda não inicializado
	local queued = false
	local maid = createMaid()
	local rankTicker

	local function removeHighlight(entry)
		if entry.highlight then
			entry.highlight:Destroy()
			entry.highlight = nil
		end
	end

	-- Nunca cria dois Highlights para o mesmo NPC
	local function ensureHighlight(entry)
		if entry.highlight and entry.highlight.Parent then
			return
		end
		local highlight = create("Highlight", {
			Name = settings.HIGHLIGHT_NAME,
			FillColor = settings.FILL_COLOR,
			FillTransparency = settings.FILL_TRANSPARENCY,
			OutlineColor = settings.OUTLINE_COLOR,
			OutlineTransparency = settings.OUTLINE_TRANSPARENCY,
			DepthMode = settings.DEPTH_MODE,
		}, entry.model) -- pai = modelo: o destaque envolve o NPC inteiro
		CollectionService:AddTag(highlight, settings.TAG)
		entry.highlight = highlight
	end

	-- Decide quem recebe Highlight. Se houver mais NPCs que o limite, os mais próximos da câmera.
	local function rebalance()
		queued = false
		if not enabled then
			return
		end

		local list = {}
		for _, entry in pairs(entries) do
			list[#list + 1] = entry
		end

		local limit = settings.MAX_HIGHLIGHTS
		local overLimit = #list > limit
		if overLimit then
			local camera = Workspace.CurrentCamera
			local origin = camera and camera.CFrame.Position
			for _, entry in ipairs(list) do
				entry.distance = origin and (entry.model:GetPivot().Position - origin).Magnitude or 0
			end
			table.sort(list, function(a, b)
				if a.distance ~= b.distance then
					return a.distance < b.distance
				end
				return a.id < b.id
			end)
		end

		local highlighted = 0
		for index, entry in ipairs(list) do
			if index <= limit then
				ensureHighlight(entry)
				highlighted = highlighted + 1
			else
				removeHighlight(entry)
			end
		end

		State.set("npcCount", count)
		State.set("npcHighlighted", highlighted)

		if overLimit then
			rankTicker.start()
		else
			rankTicker.stop()
		end
	end

	-- Agrupa várias mudanças seguidas em um único rebalance
	local function queueRebalance()
		if queued then
			return
		end
		queued = true
		task.defer(rebalance)
	end

	rankTicker = createTicker(settings.RANK_INTERVAL, rebalance, false)

	local function register(humanoid)
		local model = humanoid.Parent
		if not model or model == Workspace or not model:IsA("Model") then
			return
		end
		if entries[model] or Players:GetPlayerFromCharacter(model) then
			return -- já registrado, ou é personagem de jogador
		end
		nextId = nextId + 1
		entries[model] = { id = nextId, model = model, highlight = nil, distance = 0 }
		count = count + 1
		queueRebalance()
	end

	local function unregister(model)
		local entry = entries[model]
		if not entry then
			return
		end
		removeHighlight(entry)
		entries[model] = nil
		count = count - 1
		queueRebalance()
	end

	-- Se um modelo virar personagem de jogador depois de registrado, ele deixa de ser NPC
	local function watchPlayer(otherPlayer)
		maid.give(otherPlayer.CharacterAdded:Connect(unregister))
		if otherPlayer.Character then
			unregister(otherPlayer.Character)
		end
	end

	-- Remove Highlights que sobraram de uma execução anterior do script
	function Npcs.cleanupStale()
		for _, instance in ipairs(CollectionService:GetTagged(settings.TAG)) do
			instance:Destroy()
		end
	end

	function Npcs.setEnabled(value)
		if value == enabled then
			return
		end
		enabled = value
		State.set("npcEnabled", value)

		if value then
			Npcs.cleanupStale()
			maid.give(Workspace.DescendantAdded:Connect(function(descendant)
				if descendant:IsA("Humanoid") then
					register(descendant)
				end
			end))
			maid.give(Workspace.DescendantRemoving:Connect(function(descendant)
				if descendant:IsA("Humanoid") and descendant.Parent then
					unregister(descendant.Parent)
				end
			end))
			maid.give(Players.PlayerAdded:Connect(watchPlayer))
			for _, otherPlayer in ipairs(Players:GetPlayers()) do
				watchPlayer(otherPlayer)
			end
			for _, descendant in ipairs(Workspace:GetDescendants()) do
				if descendant:IsA("Humanoid") then
					register(descendant)
				end
			end
			queueRebalance()
		else
			maid.clean()
			rankTicker.stop()
			for model, entry in pairs(entries) do
				removeHighlight(entry)
				entries[model] = nil
			end
			count = 0
			State.set("npcCount", 0)
			State.set("npcHighlighted", 0)
		end
	end

	function Npcs.toggle()
		Npcs.setEnabled(not enabled)
	end
end

--------------------------------------------------------------------
-- 7. DETECÇÃO DE OBJETOS (raycast do centro da câmera)
--------------------------------------------------------------------
local Detector = {}
do
	local settings = CONFIG.DETECTION
	local TEXT = CONFIG.TEXT
	local enabled = nil -- nil = ainda não inicializado
	local stopped = false
	local moduleMaid = createMaid()
	local ticker

	-- Um único RaycastParams reaproveitado; só o filtro muda quando o personagem muda
	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude

	local function setTarget(title, detail)
		State.set("targetTitle", title)
		State.set("targetDetail", detail)
	end

	-- Sobe pelos modelos pais até achar um com Humanoid (NPC ou jogador)
	local function findHumanoidModel(instance)
		local model = instance:FindFirstAncestorOfClass("Model")
		while model do
			local humanoid = model:FindFirstChildOfClass("Humanoid")
			if humanoid then
				return model, humanoid
			end
			model = model:FindFirstAncestorOfClass("Model")
		end
		return nil, nil
	end

	local function describe(result)
		local hit = result.Instance

		-- Distância a partir do personagem (se existir); senão, a partir da câmera
		local distance = result.Distance
		local myHumanoid = CharacterTracker.humanoid
		local rootPart = myHumanoid and myHumanoid.RootPart
		if rootPart then
			distance = (result.Position - rootPart.Position).Magnitude
		end
		local distanceText = string.format(TEXT.DISTANCE, distance)

		local model, humanoid = findHumanoidModel(hit)
		if model then
			local owner = Players:GetPlayerFromCharacter(model)
			local title = TEXT.KIND_NPC .. " · " .. model.Name
			if owner then
				title = TEXT.KIND_PLAYER .. " · " .. owner.DisplayName
			end
			local health = string.format(TEXT.HEALTH, humanoid.Health, humanoid.MaxHealth)
			setTarget(title, health .. " · " .. distanceText)
		elseif hit:IsA("Terrain") then
			setTarget(TEXT.KIND_TERRAIN .. " · " .. result.Material.Name, distanceText)
		else
			local name = hit.Name
			local parentModel = hit:FindFirstAncestorOfClass("Model")
			if parentModel then
				name = parentModel.Name .. " / " .. hit.Name
			end
			setTarget(TEXT.KIND_OBJECT .. " · " .. name, hit.ClassName .. " · " .. distanceText)
		end
	end

	local function tick()
		local camera = Workspace.CurrentCamera
		if not camera then
			setTarget(TEXT.NO_CAMERA, "")
			return
		end
		local cframe = camera.CFrame
		local result = Workspace:Raycast(cframe.Position, cframe.LookVector * settings.DISTANCE, rayParams)
		if result then
			describe(result)
		else
			setTarget(TEXT.NOTHING, "")
		end
	end

	ticker = createTicker(settings.INTERVAL, tick, true)

	-- O raycast só roda se a detecção estiver ligada E o painel estiver aberto
	local function refreshTicker()
		if enabled and State.get("collapsed") ~= true and not stopped then
			ticker.start()
		else
			ticker.stop()
		end
	end

	function Detector.start()
		moduleMaid.give(CharacterTracker.subscribe(function(character)
			if character then
				rayParams.FilterDescendantsInstances = { character } -- ignora o próprio personagem
			else
				rayParams.FilterDescendantsInstances = {}
			end
		end))
		State.subscribe(function(key)
			if key == "collapsed" then
				refreshTicker()
			end
		end)
	end

	function Detector.setEnabled(value)
		if value == enabled then
			return
		end
		enabled = value
		State.set("detectionEnabled", value)
		if not value then
			setTarget(TEXT.DETECTION_OFF, "")
		end
		refreshTicker()
	end

	function Detector.toggle()
		Detector.setEnabled(not enabled)
	end

	function Detector.stop()
		stopped = true
		ticker.stop()
		moduleMaid.clean()
	end
end

--------------------------------------------------------------------
-- 8. INTERFACE (painel arrastável e responsivo)
--------------------------------------------------------------------
local Panel = {}
do
	local THEME = CONFIG.THEME
	local TEXT = CONFIG.TEXT
	local LAYOUT = CONFIG.LAYOUT

	local isTouch = UserInputService.TouchEnabled
	local function pick(pair)
		if isTouch then
			return pair.TOUCH
		end
		return pair.DESKTOP
	end

	local ROW = pick(LAYOUT.ROW_HEIGHT)
	local HEADER = pick(LAYOUT.HEADER_HEIGHT)
	local TEXT_SIZE = pick(LAYOUT.TEXT_SIZE)
	local WIDTH = pick(LAYOUT.PANEL_WIDTH)
	local MARGIN = LAYOUT.MARGIN
	local PADDING = LAYOUT.PADDING
	local GAP = LAYOUT.GAP
	local SMALL_GAP = 4

	local gui, container, panel, body, bodyList, collapseButton
	local placed = false
	local destroyed = false
	local views = {} -- [chave do estado] = { funções que redesenham }

	----- Redesenho orientado a estado -----

	-- Registra uma função de desenho e a executa já (para sincronizar com o estado atual)
	local function bindView(keys, render)
		for _, key in ipairs(keys) do
			views[key] = views[key] or {}
			table.insert(views[key], render)
		end
		render()
	end

	----- Criação de elementos -----

	local function addCorner(instance, radius)
		create("UICorner", { CornerRadius = radius or UDim.new(0, 8) }, instance)
	end

	local function addStroke(instance)
		create("UIStroke", {
			Color = THEME.STROKE,
			Thickness = 1,
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
		}, instance)
	end

	local function newLabel(parent, props)
		return create("TextLabel", merge({
			BackgroundTransparency = 1,
			Font = THEME.FONT,
			TextSize = TEXT_SIZE,
			TextColor3 = THEME.TEXT,
			TextXAlignment = Enum.TextXAlignment.Left,
			TextTruncate = Enum.TextTruncate.AtEnd,
			Text = "",
		}, props), parent)
	end

	local function newButton(parent, props)
		local button = create("TextButton", merge({
			BackgroundColor3 = THEME.SURFACE,
			BorderSizePixel = 0,
			AutoButtonColor = true,
			Font = THEME.FONT_BOLD,
			TextSize = TEXT_SIZE + 4,
			TextColor3 = THEME.TEXT,
			Text = "",
		}, props), parent)
		addCorner(button)
		return button
	end

	local function setButtonEnabled(button, isEnabled)
		button.AutoButtonColor = isEnabled
		button.TextColor3 = isEnabled and THEME.TEXT or THEME.DISABLED
		button.BackgroundTransparency = isEnabled and 0 or 0.5
	end

	----- Posição e tamanho -----

	-- Mantém o painel inteiro dentro da tela
	local function clampOffset(x, y)
		local available = container.AbsoluteSize
		local size = panel.AbsoluteSize
		local maxX = math.max(MARGIN, available.X - size.X - MARGIN)
		local maxY = math.max(MARGIN, available.Y - size.Y - MARGIN)
		return math.floor(math.clamp(x, MARGIN, maxX) + 0.5), math.floor(math.clamp(y, MARGIN, maxY) + 0.5)
	end

	local function clampPosition()
		if destroyed or not placed then
			return
		end
		local x, y = clampOffset(panel.Position.X.Offset, panel.Position.Y.Offset)
		panel.Position = UDim2.fromOffset(x, y)
	end

	-- Ajusta largura e altura da área rolável à tela atual; na 1ª vez, posiciona o painel
	local function layout()
		if destroyed then
			return
		end
		local available = container.AbsoluteSize
		if available.X <= 0 or available.Y <= 0 then
			return
		end

		local width = math.max(math.min(WIDTH, available.X - 2 * MARGIN), 160)
		panel.Size = UDim2.fromOffset(width, 0)

		local chrome = 2 * PADDING + HEADER + GAP
		local maxBody = math.max(available.Y - 2 * MARGIN - chrome, LAYOUT.MIN_BODY_HEIGHT)
		body.Size = UDim2.new(1, 0, 0, math.min(bodyList.AbsoluteContentSize.Y, maxBody))

		if not placed then
			placed = true
			panel.AnchorPoint = Vector2.new(0, 0)
			panel.Position = UDim2.fromOffset(math.max(available.X - width - MARGIN, MARGIN), MARGIN)
		end
	end

	----- Arrastar (mouse e toque) -----

	local function enableDragging(handle)
		local dragInput = nil
		local pointerStart = Vector2.new(0, 0)
		local panelStart = Vector2.new(0, 0)
		local moveConnection = nil
		local endConnection = nil
		local touchMoveInput = nil -- objeto de toque visto sobre a alça (reforço de compatibilidade)

		local function stopDragging()
			dragInput = nil
			if moveConnection then
				moveConnection:Disconnect()
				moveConnection = nil
			end
			if endConnection then
				endConnection:Disconnect()
				endConnection = nil
			end
		end

		handle.InputChanged:Connect(function(input)
			if input.UserInputType == Enum.UserInputType.Touch then
				touchMoveInput = input
			end
		end)

		handle.InputBegan:Connect(function(input)
			local inputType = input.UserInputType
			local isMouse = inputType == Enum.UserInputType.MouseButton1
			if dragInput or not placed or not (isMouse or inputType == Enum.UserInputType.Touch) then
				return
			end

			dragInput = input
			pointerStart = Vector2.new(input.Position.X, input.Position.Y)
			panelStart = Vector2.new(panel.Position.X.Offset, panel.Position.Y.Offset)

			-- Conexões só existem durante o arrasto
			moveConnection = UserInputService.InputChanged:Connect(function(changed)
				if not dragInput then
					return
				end
				local isMove
				if isMouse then
					isMove = changed.UserInputType == Enum.UserInputType.MouseMovement
					if isMove and not UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1) then
						stopDragging() -- soltou o botão fora da janela
						return
					end
				else
					isMove = changed == dragInput or changed == touchMoveInput
				end
				if isMove then
					local current = Vector2.new(changed.Position.X, changed.Position.Y)
					local delta = current - pointerStart
					local x, y = clampOffset(panelStart.X + delta.X, panelStart.Y + delta.Y)
					panel.Position = UDim2.fromOffset(x, y)
				end
			end)

			endConnection = UserInputService.InputEnded:Connect(function(ended)
				if ended == dragInput or (isMouse and ended.UserInputType == Enum.UserInputType.MouseButton1) then
					stopDragging()
				end
			end)
		end)
	end

	----- Montagem do painel -----

	local function buildSkeleton()
		gui = create("ScreenGui", {
			Name = CONFIG.GUI_NAME,
			ResetOnSpawn = false, -- não some quando o personagem renasce
			ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
			DisplayOrder = 100,
		}, nil)

		-- Área de referência: ocupa a tela útil (respeita notch/barra superior)
		container = create("Frame", {
			Name = "Container",
			Size = UDim2.fromScale(1, 1),
			BackgroundTransparency = 1,
		}, gui)

		panel = create("Frame", {
			Name = "Painel",
			Active = true, -- evita que toques no painel movam a câmera do jogo
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.new(1, -MARGIN, 0, MARGIN),
			Size = UDim2.fromOffset(WIDTH, 0),
			AutomaticSize = Enum.AutomaticSize.Y,
			BackgroundColor3 = THEME.PANEL,
			BackgroundTransparency = 0.05,
			BorderSizePixel = 0,
		}, container)
		addCorner(panel, UDim.new(0, 12))
		addStroke(panel)
		create("UIPadding", {
			PaddingTop = UDim.new(0, PADDING),
			PaddingBottom = UDim.new(0, PADDING),
			PaddingLeft = UDim.new(0, PADDING),
			PaddingRight = UDim.new(0, PADDING),
		}, panel)
		create("UIListLayout", {
			Padding = UDim.new(0, GAP),
			SortOrder = Enum.SortOrder.LayoutOrder,
		}, panel)

		-- Cabeçalho: título (área de arrastar) + botão de recolher
		local header = create("Frame", {
			Name = "Cabecalho",
			LayoutOrder = 1,
			Size = UDim2.new(1, 0, 0, HEADER),
			BackgroundColor3 = THEME.SURFACE,
			BorderSizePixel = 0,
		}, panel)
		addCorner(header)

		local dragArea = create("Frame", {
			Name = "AreaDeArrastar",
			Active = true,
			Size = UDim2.new(1, -HEADER, 1, 0),
			BackgroundTransparency = 1,
		}, header)
		newLabel(dragArea, {
			Text = TEXT.TITLE,
			Font = THEME.FONT_BOLD,
			TextSize = TEXT_SIZE + 2,
			Position = UDim2.fromOffset(12, 0),
			Size = UDim2.new(1, -60, 1, 0),
		})
		newLabel(dragArea, {
			Text = "v" .. CONFIG.VERSION,
			TextSize = TEXT_SIZE - 2,
			TextColor3 = THEME.MUTED,
			TextXAlignment = Enum.TextXAlignment.Right,
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.new(1, -8, 0, 0),
			Size = UDim2.new(0, 40, 1, 0),
		})
		enableDragging(dragArea)

		collapseButton = newButton(header, {
			Name = "Recolher",
			AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.new(1, -4, 0.5, 0),
			Size = UDim2.fromOffset(HEADER - 8, HEADER - 8),
			BackgroundColor3 = THEME.PANEL,
		})

		-- Corpo rolável (a altura é limitada à tela em layout())
		body = create("ScrollingFrame", {
			Name = "Corpo",
			LayoutOrder = 2,
			Size = UDim2.new(1, 0, 0, 0),
			BackgroundTransparency = 1,
			BorderSizePixel = 0,
			ScrollBarThickness = 3,
			ScrollBarImageColor3 = THEME.STROKE,
			ScrollingDirection = Enum.ScrollingDirection.Y,
			CanvasSize = UDim2.new(0, 0, 0, 0),
			AutomaticCanvasSize = Enum.AutomaticSize.Y,
		}, panel)
		bodyList = create("UIListLayout", {
			Padding = UDim.new(0, GAP),
			SortOrder = Enum.SortOrder.LayoutOrder,
		}, body)
	end

	local function buildBody()
		local order = 0
		local function nextOrder()
			order = order + 1
			return order
		end

		local function addSection(text)
			newLabel(body, {
				LayoutOrder = nextOrder(),
				Size = UDim2.new(1, 0, 0, 16),
				Text = text,
				Font = THEME.FONT_BOLD,
				TextSize = TEXT_SIZE - 2,
				TextColor3 = THEME.MUTED,
			})
		end

		-- Linha: nome | valor | [-] [+]. getStatId permite trocar o atributo (pulo força/altura)
		local function addStepper(getStatId, keys)
			local row = create("Frame", {
				LayoutOrder = nextOrder(),
				Size = UDim2.new(1, 0, 0, ROW),
				BackgroundTransparency = 1,
			}, body)

			local valueWidth = LAYOUT.VALUE_WIDTH
			local name = newLabel(row, {
				Font = THEME.FONT_MEDIUM,
				Size = UDim2.new(1, -(valueWidth + 2 * ROW + 3 * SMALL_GAP), 1, 0),
			})
			local value = newLabel(row, {
				Font = THEME.FONT_BOLD,
				TextXAlignment = Enum.TextXAlignment.Right,
				AnchorPoint = Vector2.new(1, 0),
				Position = UDim2.new(1, -(2 * ROW + 2 * SMALL_GAP), 0, 0),
				Size = UDim2.new(0, valueWidth, 1, 0),
			})
			local minus = newButton(row, {
				Text = "-",
				AnchorPoint = Vector2.new(1, 0),
				Position = UDim2.new(1, -(ROW + SMALL_GAP), 0, 0),
				Size = UDim2.fromOffset(ROW, ROW),
			})
			local plus = newButton(row, {
				Text = "+",
				AnchorPoint = Vector2.new(1, 0),
				Position = UDim2.new(1, 0, 0, 0),
				Size = UDim2.fromOffset(ROW, ROW),
			})

			bindView(keys, function()
				local statId = getStatId()
				local definition = CONFIG.STATS[statId]
				local current = State.get(statId)
				setText(name, definition.label)
				if current == nil then
					setText(value, TEXT.NO_VALUE)
				else
					setText(value, formatNumber(current, definition.decimals))
				end
				setButtonEnabled(minus, current ~= nil and current > definition.min)
				setButtonEnabled(plus, current ~= nil and current < definition.max)
			end)

			minus.Activated:Connect(function()
				Stats.step(getStatId(), -1)
			end)
			plus.Activated:Connect(function()
				Stats.step(getStatId(), 1)
			end)
		end

		-- Botão liga/desliga com indicador (pílula azul = ligado)
		local function addSwitch(text, key, onActivated)
			local button = newButton(body, {
				LayoutOrder = nextOrder(),
				Size = UDim2.new(1, 0, 0, ROW),
			})
			newLabel(button, {
				Text = text,
				Font = THEME.FONT_MEDIUM,
				Position = UDim2.fromOffset(12, 0),
				Size = UDim2.new(1, -70, 1, 0),
			})
			local pill = create("Frame", {
				AnchorPoint = Vector2.new(1, 0.5),
				Position = UDim2.new(1, -10, 0.5, 0),
				Size = UDim2.fromOffset(40, 22),
				BorderSizePixel = 0,
			}, button)
			addCorner(pill, UDim.new(1, 0))
			local knob = create("Frame", {
				AnchorPoint = Vector2.new(0, 0.5),
				Size = UDim2.fromOffset(16, 16),
				BackgroundColor3 = THEME.KNOB,
				BorderSizePixel = 0,
			}, pill)
			addCorner(knob, UDim.new(1, 0))

			bindView({ key }, function()
				local isOn = State.get(key) == true
				pill.BackgroundColor3 = isOn and THEME.ACCENT or THEME.SWITCH_OFF
				knob.Position = isOn and UDim2.new(0, 21, 0.5, 0) or UDim2.new(0, 3, 0.5, 0)
			end)
			button.Activated:Connect(onActivated)
		end

		addSection(TEXT.SECTION_CHARACTER)
		addStepper(function()
			return "walkSpeed"
		end, { "walkSpeed" })
		addStepper(Stats.activeJumpStat, { "jumpStat", "jumpPower", "jumpHeight" })

		addSection(TEXT.SECTION_CAMERA)
		addStepper(function()
			return "fieldOfView"
		end, { "fieldOfView" })

		addSection(TEXT.SECTION_NPC)
		addSwitch(TEXT.NPC_SWITCH, "npcEnabled", Npcs.toggle)
		local npcStatus = newLabel(body, {
			LayoutOrder = nextOrder(),
			Size = UDim2.new(1, 0, 0, 16),
			TextSize = TEXT_SIZE - 1,
			TextColor3 = THEME.MUTED,
		})
		bindView({ "npcEnabled", "npcCount", "npcHighlighted" }, function()
			if State.get("npcEnabled") then
				setText(npcStatus, string.format(TEXT.NPC_STATUS, State.get("npcCount") or 0, State.get("npcHighlighted") or 0))
			else
				setText(npcStatus, TEXT.NPC_OFF)
			end
		end)

		addSection(TEXT.SECTION_DETECTION)
		addSwitch(TEXT.DETECTION_SWITCH, "detectionEnabled", Detector.toggle)
		local card = create("Frame", {
			LayoutOrder = nextOrder(),
			Size = UDim2.new(1, 0, 0, LAYOUT.CARD_HEIGHT),
			BackgroundColor3 = THEME.SURFACE,
			BorderSizePixel = 0,
		}, body)
		addCorner(card)
		addStroke(card)
		local targetTitle = newLabel(card, {
			Font = THEME.FONT_BOLD,
			Position = UDim2.fromOffset(12, 8),
			Size = UDim2.new(1, -24, 0, 18),
		})
		local targetDetail = newLabel(card, {
			TextSize = TEXT_SIZE - 1,
			TextColor3 = THEME.MUTED,
			Position = UDim2.fromOffset(12, 28),
			Size = UDim2.new(1, -24, 0, 16),
		})
		bindView({ "targetTitle", "targetDetail" }, function()
			setText(targetTitle, State.get("targetTitle") or "")
			setText(targetDetail, State.get("targetDetail") or "")
		end)
	end

	function Panel.toggleCollapsed()
		State.set("collapsed", not State.get("collapsed"))
	end

	function Panel.build()
		local old = playerGui:FindFirstChild(CONFIG.GUI_NAME)
		if old then
			old:Destroy() -- garante um único painel, mesmo se o script rodar duas vezes
		end

		buildSkeleton()
		buildBody()

		bindView({ "collapsed" }, function()
			local isCollapsed = State.get("collapsed") == true
			body.Visible = not isCollapsed
			setText(collapseButton, isCollapsed and "+" or "-")
			layout()
		end)
		collapseButton.Activated:Connect(Panel.toggleCollapsed)

		State.subscribe(function(key)
			if destroyed then
				return
			end
			local renderers = views[key]
			if renderers then
				for _, render in ipairs(renderers) do
					render()
				end
			end
		end)

		-- O layout reage a mudanças de tela, de conteúdo e de tamanho do painel
		container:GetPropertyChangedSignal("AbsoluteSize"):Connect(layout)
		bodyList:GetPropertyChangedSignal("AbsoluteContentSize"):Connect(layout)
		panel:GetPropertyChangedSignal("AbsoluteSize"):Connect(clampPosition)

		gui.Parent = playerGui -- o pai por último
		layout()
	end

	function Panel.destroy()
		destroyed = true
		if gui then
			gui:Destroy()
			gui = nil
		end
	end
end

--------------------------------------------------------------------
-- 9. INICIALIZAÇÃO E ENCERRAMENTO
--------------------------------------------------------------------
local isShutdown = false

local function shutdown()
	if isShutdown then
		return
	end
	isShutdown = true
	Detector.stop()
	Npcs.setEnabled(false)
	Stats.stop()
	CharacterTracker.stop()
	Panel.destroy()
end

local function initialize()
	Npcs.cleanupStale()

	State.set("collapsed", CONFIG.DEFAULTS.collapsed)
	Panel.build()

	-- Assinantes primeiro; depois o rastreador dispara os eventos do personagem
	Stats.start()
	Detector.start()
	CharacterTracker.start()

	Detector.setEnabled(CONFIG.DEFAULTS.detectionEnabled)
	Npcs.setEnabled(CONFIG.DEFAULTS.npcEnabled)

	script.Destroying:Connect(shutdown)
	print("[PainelBasico] v" .. CONFIG.VERSION .. " carregado.")
end

initialize()
