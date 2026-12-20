--!nonstrict
--[[
	=======================================================================
	ANTI-LAG & LOW GRAPHICS
	Painel de otimização visual para Roblox (Luau)
	=======================================================================

	TIPO ........ LocalScript
	LOCAL ....... StarterPlayer > StarterPlayerScripts
	              (o painel é criado em PlayerGui com ResetOnSpawn = false)

	O QUE FAZ
	Reduz elementos visuais pesados somente no CLIENTE do jogador. Cada
	otimização é uma opção independente e reversível. Nenhum objeto do jogo é
	excluído: apenas propriedades são alteradas, depois de registrar o valor
	original. O script não toca no servidor e não promete ganho fixo de FPS.

	COMO USAR
	  * Toque/clique numa linha para ligar ou desligar o recurso.
	  * Os presets definem exatamente quais recursos ficam ligados.
	  * OPTIMIZE ALL liga tudo; RESTORE DEFAULTS devolve os valores originais
	    (também serve para abortar uma aplicação em andamento).
	  * Arraste o painel pelo cabeçalho ou pelo rodapé; o botão "-"/"+" recolhe.
	  * Se a GUI ou este script for destruído, tudo é restaurado na hora.

	LIMITAÇÕES CONHECIDAS
	  * Só o cliente: não reduz custo de servidor, física ou rede.
	  * Mudanças feitas pelo jogo DEPOIS da otimização são respeitadas na
	    restauração. Única exceção: o jogo devolver a propriedade exatamente ao
	    valor que o script aplicou (indistinguível sem observá-la o tempo todo).
	  * Não há observação contínua das propriedades (evita custo): se o jogo
	    reativar um efeito sozinho, desligue e ligue o recurso de novo.
	  * Propriedades que o cliente não pode gravar são ignoradas, com um aviso
	    no Output: "[Anti-Lag & Low Graphics] Classe.Propriedade indisponível".
	  * Objetos removidos do jogo (Parent = nil) não são restaurados.
	  * A lista inicial de objetos é montada de uma vez (GetDescendants); em
	    mapas enormes isso pode causar uma pausa curta antes do trabalho em lotes.

	SEÇÕES
	   1. Configurações
	   2. Serviços do Roblox
	   3. Utilitários
	   4. Gerenciamento de eventos
	   5. Sistema de otimização (registro de originais, regras, reconciliação)
	   6. Sistema de restauração
	   7. Agendador (lotes por frame, observadores de objetos novos)
	   8. Controle do motor (ligar, desligar, restaurar, encerrar)
	   9. Sistema de presets
	  10. Sistema de arrastar
	  11. Sistema de interface
	  12. Inicialização
]]

--==============================================================================
-- 1. CONFIGURAÇÕES
--==============================================================================

local CONFIG = {
	GuiName = "AntiLagLowGraphicsPanel",
	GuiDisplayOrder = 100,
	Title = "Anti-Lag & Low Graphics",

	Layout = {
		Width = 332,
		MinWidth = 260,
		MaxHeight = 600,
		ScreenMargin = 12,
		HeaderHeight = 46,
		FooterHeight = 78,
		ContentPadding = 10,
		ContentGap = 6,
		LabelHeight = 14,
		ChipHeight = 40,
		ButtonHeight = 36,
		RowHeight = 44,
		SwitchWidth = 36,
		SwitchHeight = 20,
		KnobSize = 14,
		KnobInset = 3,
		PanelRadius = 12,
		InnerRadius = 8,
	},

	Colors = {
		Panel = Color3.fromRGB(24, 26, 31),          -- grafite escuro
		Surface = Color3.fromRGB(34, 37, 45),        -- cinza-escuro
		SurfaceHover = Color3.fromRGB(42, 46, 56),
		SurfacePressed = Color3.fromRGB(29, 32, 39),
		Stroke = Color3.fromRGB(52, 57, 68),
		Accent = Color3.fromRGB(98, 204, 236),       -- ciano suave
		AccentHover = Color3.fromRGB(126, 215, 242),
		AccentPressed = Color3.fromRGB(78, 176, 208),
		AccentSoft = Color3.fromRGB(27, 55, 67),
		AccentText = Color3.fromRGB(12, 25, 32),
		TextPrimary = Color3.fromRGB(245, 247, 250),
		TextSecondary = Color3.fromRGB(146, 154, 168),
		TextDisabled = Color3.fromRGB(104, 111, 126),
		On = Color3.fromRGB(72, 178, 108),           -- verde suave
		Off = Color3.fromRGB(82, 88, 101),           -- cinza discreto
		Knob = Color3.fromRGB(242, 245, 248),
	},

	Animation = {
		Time = 0.16,
		CollapseTime = 0.2,
		Style = Enum.EasingStyle.Quad,
		Direction = Enum.EasingDirection.Out,
	},

	Engine = {
		FrameBudgetSeconds = 0.003, -- tempo máximo gasto por frame em lotes
		SlowFrameSeconds = 0.025,   -- frame mais longo que isso (< 40 FPS) conta como "jogo pesado"
		SlowFrameFactor = 0.5,      -- em frame lento o orçamento cai para esta fração
		ClockCheckInterval = 32,    -- objetos processados entre leituras do relógio
		MaxPendingObjects = 60000,  -- limite da fila de objetos novos
		UiRefreshInterval = 0.2,    -- intervalo mínimo entre atualizações da barra de status
	},
}

-- A ordem desta lista é a ordem na interface e também a PRIORIDADE: se dois
-- recursos pedirem valores diferentes para a mesma propriedade, vence o que
-- aparece mais abaixo.
--   scan  = onde procurar objetos quando o recurso é ligado
--   watch = onde observar objetos novos enquanto o recurso estiver ligado
-- Raízes possíveis: "Workspace", "Lighting", "Camera" (câmera atual), "Terrain".
local FEATURES = {
	{
		id = "LowGraphics", label = "Low Graphics", description = "Reflexos, atmosfera e nuvens",
		scan = { "Workspace", "Lighting" }, watch = { "Workspace", "Lighting" },
	},
	{
		id = "AntiParticles", label = "Anti-Particles", description = "Partículas, trails e beams",
		scan = { "Workspace" }, watch = { "Workspace" },
	},
	{
		id = "AntiShadows", label = "Anti-Shadows", description = "Sombras de peças e luzes",
		scan = { "Workspace", "Lighting" }, watch = { "Workspace" },
	},
	{
		id = "AntiTextures", label = "Anti-Textures", description = "Oculta decals e textures",
		scan = { "Workspace" }, watch = { "Workspace" },
	},
	{
		id = "AntiPostProcessing", label = "Anti-PostProcessing", description = "Bloom, blur, cor, DoF e sunrays",
		scan = { "Lighting", "Camera" }, watch = { "Lighting", "Camera" },
	},
	{
		id = "MaterialOptimization", label = "Material Optimization", description = "Material simples e malhas leves",
		scan = { "Workspace" }, watch = { "Workspace" },
	},
	{
		id = "WaterOptimization", label = "Water Optimization", description = "Ondas e reflexo da água",
		scan = { "Terrain" }, watch = {},
	},
}

local PRESETS = {
	{
		id = "Balanced", label = "Balanced",
		features = { "AntiParticles", "AntiPostProcessing", "WaterOptimization" },
	},
	{
		id = "LowGraphics", label = "Low Graphics",
		features = {
			"LowGraphics", "AntiParticles", "AntiShadows", "AntiPostProcessing",
			"MaterialOptimization", "WaterOptimization",
		},
	},
	{
		id = "MaximumPerformance", label = "Maximum Performance",
		features = {
			"LowGraphics", "AntiParticles", "AntiShadows", "AntiTextures",
			"AntiPostProcessing", "MaterialOptimization", "WaterOptimization",
		},
	},
}

--==============================================================================
-- 2. SERVIÇOS DO ROBLOX
--==============================================================================

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local Lighting = game:GetService("Lighting")
local Workspace = game:GetService("Workspace")

--==============================================================================
-- 3. UTILITÁRIOS
--==============================================================================

local function getProp(instance, prop)
	return instance[prop]
end

local function setProp(instance, prop, value)
	instance[prop] = value
end

-- Compara valores lidos de propriedades. Cada leitura de um tipo composto cria
-- um objeto novo, então NumberRange e PhysicalProperties são comparados campo a
-- campo (sem depender de "==" por valor). Números usam tolerância porque o
-- motor guarda float de 32 bits; Enum, Color3 etc. comparam por valor com "==".
local function valuesEqual(a, b)
	if a == b then
		return true
	end
	local kind = typeof(a)
	if kind ~= typeof(b) then
		return false
	end
	if kind == "number" then
		local scale = math.max(1, math.abs(a), math.abs(b))
		return math.abs(a - b) <= 1e-4 * scale
	end
	if kind == "NumberRange" then
		return valuesEqual(a.Min, b.Min) and valuesEqual(a.Max, b.Max)
	end
	if kind == "PhysicalProperties" then
		return valuesEqual(a.Density, b.Density)
			and valuesEqual(a.Friction, b.Friction)
			and valuesEqual(a.Elasticity, b.Elasticity)
			and valuesEqual(a.FrictionWeight, b.FrictionWeight)
			and valuesEqual(a.ElasticityWeight, b.ElasticityWeight)
	end
	return false
end

local function formatCount(number)
	if number < 1000 then
		return string.format("%d", number)
	end
	if number < 10000 then
		return (string.format("%.1f", number / 1000):gsub("%.", ",")) .. " mil"
	end
	return string.format("%d", math.floor(number / 1000)) .. " mil"
end

--==============================================================================
-- 4. GERENCIAMENTO DE EVENTOS
--==============================================================================
-- Toda conexão fica registrada com uma chave. Registrar de novo com a mesma
-- chave desconecta a anterior, e Connections.clear() solta tudo de uma vez.
-- Chave nil cria uma chave automática (usada pelos botões da interface).

local Connections = {}
local connectionStore = {}
local anonymousCounter = 0

function Connections.remove(key)
	local connection = connectionStore[key]
	if connection ~= nil then
		connectionStore[key] = nil
		connection:Disconnect()
	end
end

function Connections.add(key, signal, callback)
	if key == nil then
		anonymousCounter = anonymousCounter + 1
		key = "anonymous." .. anonymousCounter
	else
		Connections.remove(key)
	end
	connectionStore[key] = signal:Connect(callback)
	return key
end

function Connections.has(key)
	return connectionStore[key] ~= nil
end

function Connections.clear()
	for key in pairs(connectionStore) do
		Connections.remove(key)
	end
end

--==============================================================================
-- 5. SISTEMA DE OTIMIZAÇÃO
--==============================================================================
-- Como funciona:
--  * Cada recurso é um conjunto de REGRAS: "em objetos desta classe, a
--    propriedade X deve valer Y enquanto o recurso estiver ligado".
--  * reconcileProperty() compara o que as regras ativas pedem com o valor atual
--    e só então escreve. O valor original é registrado na primeira alteração.
--  * Nada é calculado por "diferença": ligar, desligar, repetir e restaurar são
--    operações idempotentes, e dois recursos que pedem a mesma propriedade se
--    resolvem por prioridade, sem nenhum estado extra.
--  * O que o script não alterou nunca recebe registro e nunca é restaurado.

local NONE = {} -- representa "nil" dentro das tabelas de registro

local function encode(value)
	if value == nil then
		return NONE
	end
	return value
end

local function decode(value)
	if value == NONE then
		return nil
	end
	return value
end

-- Registros por objeto. Chaves fracas: quando o jogo destrói um objeto e nada
-- mais o referencia, o registro desaparece junto (sem vazamento de memória).
--   savedValues[inst][prop]   = valor original (antes da primeira alteração)
--   appliedValues[inst][prop] = valor que o script escreveu (para detectar
--                               alterações feitas depois por outros scripts)
local savedValues = setmetatable({}, { __mode = "k" })
local appliedValues = setmetatable({}, { __mode = "k" })
local recordedCount = 0 -- quantos objetos têm pelo menos uma alteração registrada

local active = {}       -- [featureId] = true enquanto o recurso está ligado
local activeCount = 0

local featureById = {}
local featurePriority = {}
for index, feature in ipairs(FEATURES) do
	featureById[feature.id] = feature
	featurePriority[feature.id] = index
end

-- Valor "de base" de uma propriedade: o original registrado, se existir, ou o
-- valor atual. Permite que uma regra dependa de outra propriedade do mesmo
-- objeto sem ser enganada por alterações que o próprio script já fez.
local function baselineOf(inst, prop)
	local saved = savedValues[inst]
	if saved ~= nil and saved[prop] ~= nil then
		return decode(saved[prop])
	end
	local ok, value = pcall(getProp, inst, prop)
	if ok then
		return value
	end
	return nil
end

-- Regras de valor calculado recebem (instância, valor de base) e devolvem o valor
-- desejado. Devolver o próprio valor de base significa "não alterar".
--
-- Trocar o Material muda a física padrão da peça (atrito, densidade,
-- elasticidade). Para que a otimização seja só visual, a peça passa a usar
-- explicitamente a física do material ORIGINAL. Se o jogo já definiu
-- CustomPhysicalProperties, o valor dele é mantido.
local function keepPhysicsOfOriginalMaterial(inst, base)
	if base ~= nil then
		return base
	end
	local material = baselineOf(inst, "Material")
	if material == nil or material == Enum.Material.SmoothPlastic then
		return nil
	end
	return PhysicalProperties.new(material)
end

local RULES = {}

local function addRule(featureId, classes, prop, value, excludedClassNames)
	if type(classes) == "string" then
		classes = { classes }
	end
	local compute = value
	if type(value) ~= "function" then
		compute = function()
			return value
		end
	end
	RULES[#RULES + 1] = {
		feature = featureId,
		priority = featurePriority[featureId],
		classes = classes,
		excluded = excludedClassNames,
		prop = prop,
		compute = compute,
	}
end

local NOT_TERRAIN = { Terrain = true } -- Terrain herda de BasePart, mas não é uma peça comum
local PARTICLE_CLASSES = { "ParticleEmitter", "Trail", "Beam", "Smoke", "Fire", "Sparkles" }

-- A) Low Graphics: reflexos, atmosfera e nuvens
addRule("LowGraphics", "BasePart", "Reflectance", 0, NOT_TERRAIN)
addRule("LowGraphics", "Lighting", "EnvironmentSpecularScale", 0)
addRule("LowGraphics", "Atmosphere", "Density", 0)
addRule("LowGraphics", "Atmosphere", "Haze", 0)
addRule("LowGraphics", "Atmosphere", "Glare", 0)
addRule("LowGraphics", "Clouds", "Enabled", false)

-- B) Anti-Particles (Lifetime zero também bloqueia efeitos disparados por :Emit())
addRule("AntiParticles", PARTICLE_CLASSES, "Enabled", false)
addRule("AntiParticles", "ParticleEmitter", "Lifetime", NumberRange.new(0))

-- C) Anti-Shadows
addRule("AntiShadows", "BasePart", "CastShadow", false, NOT_TERRAIN)
addRule("AntiShadows", "Light", "Shadows", false)
addRule("AntiShadows", "Lighting", "GlobalShadows", false)

-- D) Anti-Textures (Texture herda de Decal; os objetos continuam existindo)
addRule("AntiTextures", "Decal", "Transparency", 1)

-- E) Anti-PostProcessing (Bloom, Blur, ColorCorrection, DepthOfField, SunRays)
addRule("AntiPostProcessing", "PostEffect", "Enabled", false)

-- F) Material Optimization. A física vem ANTES do Material: a regra de física
-- precisa enxergar o material original.
addRule("MaterialOptimization", "BasePart", "CustomPhysicalProperties", keepPhysicsOfOriginalMaterial, NOT_TERRAIN)
addRule("MaterialOptimization", "BasePart", "Material", Enum.Material.SmoothPlastic, NOT_TERRAIN)
addRule("MaterialOptimization", "BasePart", "Reflectance", 0, NOT_TERRAIN)
addRule("MaterialOptimization", "TriangleMeshPart", "RenderFidelity", Enum.RenderFidelity.Performance)

-- G) Water Optimization
addRule("WaterOptimization", "Terrain", "WaterWaveSize", 0)
addRule("WaterOptimization", "Terrain", "WaterWaveSpeed", 0)
addRule("WaterOptimization", "Terrain", "WaterReflectance", 0)

-- Informações por ClassName, calculadas uma única vez com IsA: quais
-- propriedades têm regras para a classe e a quais recursos elas pertencem.
local EMPTY_INFO = { entries = {}, features = {} }
local classInfoCache = {}

local function ruleMatches(rule, inst, className)
	if rule.excluded ~= nil and rule.excluded[className] then
		return false
	end
	for _, ruleClass in ipairs(rule.classes) do
		local ok, result = pcall(function()
			return inst:IsA(ruleClass)
		end)
		if ok and result then
			return true
		end
	end
	return false
end

local function buildClassInfo(inst, className)
	local entries = {}
	local entryByProp = {}
	local features = {}
	local featureSeen = {}

	for _, rule in ipairs(RULES) do
		if ruleMatches(rule, inst, className) then
			local entry = entryByProp[rule.prop]
			if entry == nil then
				entry = { prop = rule.prop, className = className, rules = {}, disabled = false }
				entryByProp[rule.prop] = entry
				entries[#entries + 1] = entry
			end
			entry.rules[#entry.rules + 1] = rule
			if not featureSeen[rule.feature] then
				featureSeen[rule.feature] = true
				features[#features + 1] = rule.feature
			end
		end
	end

	if #entries == 0 then
		return EMPTY_INFO
	end
	for _, entry in ipairs(entries) do
		table.sort(entry.rules, function(a, b)
			return a.priority > b.priority
		end)
	end
	return { entries = entries, features = features }
end

local function getClassInfo(inst)
	local className = inst.ClassName
	local info = classInfoCache[className]
	if info == nil then
		info = buildClassInfo(inst, className)
		classInfoCache[className] = info
	end
	return info
end

-- Regra vencedora entre os recursos LIGADOS (as regras já estão em ordem de
-- prioridade decrescente). nil quando nenhum recurso ligado quer a propriedade.
local function pickRule(entry)
	local rules = entry.rules
	for index = 1, #rules do
		local rule = rules[index]
		if active[rule.feature] then
			return rule
		end
	end
	return nil
end

local function entryTouches(entry, featureSet)
	local rules = entry.rules
	for index = 1, #rules do
		if featureSet[rules[index].feature] then
			return true
		end
	end
	return false
end

local function anyFeatureActive(info)
	local features = info.features
	for index = 1, #features do
		if active[features[index]] then
			return true
		end
	end
	return false
end

local function reportUnsupported(entry, action, detail)
	if not entry.disabled then
		entry.disabled = true
		warn(string.format(
			"[%s] %s.%s indisponível neste cliente (%s); propriedade ignorada. %s",
			CONFIG.Title, entry.className, entry.prop, action, tostring(detail)
		))
	end
end

-- Remove o registro de UMA propriedade (e o do objeto, quando fica vazio).
local function dropProperty(inst, prop)
	local saved = savedValues[inst]
	if saved == nil or saved[prop] == nil then
		return
	end
	saved[prop] = nil
	local applied = appliedValues[inst]
	if applied ~= nil then
		applied[prop] = nil
	end
	if next(saved) == nil then
		savedValues[inst] = nil
		appliedValues[inst] = nil
		recordedCount = recordedCount - 1
	end
end

-- Cria ou atualiza o registro de uma propriedade (um registro por par
-- objeto/propriedade; nunca duplica).
local function storeRecord(inst, prop, original, applied)
	local saved = savedValues[inst]
	if saved == nil then
		saved = {}
		savedValues[inst] = saved
		appliedValues[inst] = {}
		recordedCount = recordedCount + 1
	end
	saved[prop] = encode(original)
	appliedValues[inst][prop] = encode(applied)
end

-- Núcleo do sistema. Decide, para UMA propriedade de UM objeto, o que fazer:
--   sem regra ativa e sem registro -> nada (propriedade que não é nossa)
--   sem regra ativa, com registro  -> restaura o original (se o valor ainda é o
--                                     que escrevemos) e apaga o registro
--   com regra ativa                -> grava o valor desejado, registrando antes
--                                     o original; se outro script mudou o valor
--                                     depois de nós, o valor dele vira a base
local function reconcileProperty(inst, entry)
	local prop = entry.prop
	local rule = pickRule(entry)
	local saved = savedValues[inst]
	local hasRecord = saved ~= nil and saved[prop] ~= nil

	if rule == nil and not hasRecord then
		return
	end
	if entry.disabled and not hasRecord then
		return
	end

	local readOk, current = pcall(getProp, inst, prop)
	if not readOk then
		reportUnsupported(entry, "leitura", current)
		return
	end

	-- baseline: o valor que a propriedade teria se não tivéssemos interferido
	-- isOurs:   o valor atual é exatamente o que escrevemos
	local baseline = current
	local isOurs = false
	if hasRecord then
		local applied = decode(appliedValues[inst][prop])
		if valuesEqual(current, applied) then
			isOurs = true
			baseline = decode(saved[prop])
		end
	end

	if rule == nil then
		if isOurs then
			pcall(setProp, inst, prop, baseline)
		end
		dropProperty(inst, prop)
		return
	end

	local computeOk, desired = pcall(rule.compute, inst, baseline)
	if not computeOk then
		return
	end

	if valuesEqual(baseline, desired) then
		-- o valor de base já atende à regra: não há nada para manter alterado
		if hasRecord then
			if isOurs then
				pcall(setProp, inst, prop, baseline)
			end
			dropProperty(inst, prop)
		end
		return
	end

	if valuesEqual(current, desired) then
		storeRecord(inst, prop, baseline, current)
		return
	end

	local writeOk, writeError = pcall(setProp, inst, prop, desired)
	if not writeOk then
		reportUnsupported(entry, "escrita", writeError)
		return
	end
	local readBackOk, applied = pcall(getProp, inst, prop)
	if not readBackOk then
		applied = desired
	end
	storeRecord(inst, prop, baseline, applied)
end

-- Aplica ou desfaz todas as propriedades de um objeto de acordo com os recursos
-- ligados. featureSet (opcional) limita o trabalho às propriedades desses recursos.
local function reconcileInstance(inst, featureSet)
	local entries = getClassInfo(inst).entries
	for index = 1, #entries do
		local entry = entries[index]
		if featureSet == nil or entryTouches(entry, featureSet) then
			reconcileProperty(inst, entry)
		end
	end
end

local internalErrorReported = false

-- Usada em lotes: objeto removido durante a execução é ignorado e qualquer erro
-- inesperado fica contido no próprio objeto.
local function reconcileGuarded(inst, featureSet)
	if inst.Parent == nil then
		return
	end
	local ok, err = pcall(reconcileInstance, inst, featureSet)
	if not ok and not internalErrorReported then
		internalErrorReported = true
		warn(string.format("[%s] erro inesperado ao otimizar %s: %s", CONFIG.Title, tostring(inst), tostring(err)))
	end
end

--==============================================================================
-- 6. SISTEMA DE RESTAURAÇÃO
--==============================================================================
-- A restauração é a mesma reconciliação, feita com os recursos desligados:
-- cada propriedade registrada volta ao original, e só ela. Rodar duas vezes não
-- causa nada, porque o registro é apagado ao restaurar.

local function forgetInstance(inst)
	if savedValues[inst] ~= nil then
		savedValues[inst] = nil
		appliedValues[inst] = nil
		recordedCount = recordedCount - 1
	end
end

local function releaseInstance(inst)
	if inst.Parent == nil then
		-- objeto destruído ou removido do jogo: nada a restaurar, só esquecer
		forgetInstance(inst)
		return
	end
	local ok, err = pcall(reconcileInstance, inst, nil)
	if not ok then
		forgetInstance(inst)
		if not internalErrorReported then
			internalErrorReported = true
			warn(string.format("[%s] erro inesperado ao restaurar %s: %s", CONFIG.Title, tostring(inst), tostring(err)))
		end
	end
end

local function recountRecorded()
	local count = 0
	for _ in pairs(savedValues) do
		count = count + 1
	end
	recordedCount = count
end

-- Restauração imediata, sem orçamento de tempo (usada ao encerrar o painel).
local function restoreEverythingNow()
	local items = {}
	for inst in pairs(savedValues) do
		items[#items + 1] = inst
	end
	for index = 1, #items do
		releaseInstance(items[index])
	end
	recountRecorded()
end

--==============================================================================
-- 7. AGENDADOR
--==============================================================================
-- O trabalho é dividido em LOTES processados no Heartbeat com um orçamento de
-- tempo por frame, para nunca travar o jogo. A conexão com o Heartbeat existe
-- apenas enquanto há trabalho pendente; os observadores de objetos novos só
-- existem enquanto algum recurso ligado precisa deles.
--   scan    = varredura inicial de um recurso recém-ligado
--   release = restauração dos objetos registrados
--   live    = objetos adicionados ao jogo depois (fila alimentada por eventos)

local jobs = {}
local liveJob = nil
local overflowed = false
local lastNotify = 0
local work = { total = 0, done = 0, applying = false, restoring = false, recount = false }

local listeners = {}

local function notify()
	for index = 1, #listeners do
		local ok, err = pcall(listeners[index])
		if not ok then
			warn(string.format("[%s] erro ao atualizar a interface: %s", CONFIG.Title, tostring(err)))
		end
	end
end

local function snapshotActive()
	local copy = {}
	for id in pairs(active) do
		copy[id] = true
	end
	return copy
end

local function pushJob(kind, items, featureSet)
	local count = #items
	if count == 0 then
		return nil
	end
	local job = { kind = kind, items = items, index = 1, count = count, featureSet = featureSet }
	jobs[#jobs + 1] = job
	work.total = work.total + count
	work.recount = true
	return job
end

local ROOT_RESOLVERS = {
	Workspace = function()
		return Workspace
	end,
	Lighting = function()
		return Lighting
	end,
	Camera = function()
		return Workspace.CurrentCamera
	end,
	Terrain = function()
		return Workspace.Terrain
	end,
}

local function appendTree(items, root)
	if root == nil then
		return
	end
	items[#items + 1] = root
	local ok, descendants = pcall(root.GetDescendants, root)
	if ok then
		table.move(descendants, 1, #descendants, #items + 1, items)
	end
end

local function rootsForScan(featureSet)
	local roots = {}
	for id in pairs(featureSet) do
		for _, rootName in ipairs(featureById[id].scan) do
			roots[rootName] = true
		end
	end
	if roots.Workspace then
		roots.Camera = nil -- câmera e terreno já estão dentro do Workspace
		roots.Terrain = nil
	end
	return roots
end

local function queueScan(featureSet)
	local items = {}
	for rootName in pairs(rootsForScan(featureSet)) do
		appendTree(items, ROOT_RESOLVERS[rootName]())
	end
	local copy = {}
	for id in pairs(featureSet) do
		copy[id] = true
	end
	if pushJob("scan", items, copy) then
		work.applying = true
	end
end

local function queueRelease()
	for _, job in ipairs(jobs) do
		if job.kind == "release" and job.index == 1 then
			return -- já existe uma restauração que ainda não começou
		end
	end
	local items = {}
	for inst in pairs(savedValues) do
		items[#items + 1] = inst
	end
	if pushJob("release", items, nil) then
		work.restoring = true
	end
end

-- Recurso desligado: abandona o que faltava nas varreduras ainda pendentes dele.
local function forgetFeatureInQueuedScans(featureId)
	for _, job in ipairs(jobs) do
		if job.featureSet ~= nil then
			job.featureSet[featureId] = nil
		end
	end
end

local function hasHeavyWork()
	for _, job in ipairs(jobs) do
		if job.kind ~= "live" then
			return true
		end
	end
	return false
end

local step -- declarada antes: ensureStepping e step se referenciam

local function ensureStepping()
	if not Connections.has("engine.step") then
		Connections.add("engine.step", RunService.Heartbeat, step)
	end
end

-- Chamado a cada objeto adicionado em uma raiz observada. Precisa ser baratíssimo:
-- só descarta classes irrelevantes e enfileira. Quem trabalha é o Heartbeat.
local function onWatchedAdded(inst)
	if not anyFeatureActive(getClassInfo(inst)) then
		return
	end
	local job = liveJob
	if job == nil then
		job = { kind = "live", items = {}, index = 1, count = 0 }
		liveJob = job
		jobs[#jobs + 1] = job
	end
	if job.count - job.index >= CONFIG.Engine.MaxPendingObjects then
		overflowed = true -- fila cheia: uma nova varredura completa cobre o que faltou
		return
	end
	job.count = job.count + 1
	job.items[job.count] = inst
	work.total = work.total + 1
	ensureStepping()
end

local function finishWork()
	Connections.remove("engine.step")
	local heavy = work.recount
	work.total = 0
	work.done = 0
	work.applying = false
	work.restoring = false
	work.recount = false
	if heavy then
		recountRecorded()
		lastNotify = os.clock()
		notify()
	end
end

step = function(deltaTime)
	-- Se o jogo já está lento, o motor trabalha menos por frame em vez de piorar
	-- a situação (o lote mínimo abaixo garante que o progresso nunca para).
	local budget = CONFIG.Engine.FrameBudgetSeconds
	if deltaTime ~= nil and deltaTime > CONFIG.Engine.SlowFrameSeconds then
		budget = budget * CONFIG.Engine.SlowFrameFactor
	end
	local deadline = os.clock() + budget
	local checkEvery = CONFIG.Engine.ClockCheckInterval
	local sinceCheck = 0
	local outOfTime = false

	while not outOfTime do
		local job = jobs[1]
		if job == nil then
			break
		end

		if job.featureSet ~= nil and next(job.featureSet) == nil then
			-- todos os recursos desta varredura foram desligados: descartar o resto
			work.total = work.total - (job.count - job.index + 1)
			table.remove(jobs, 1)
		else
			local items = job.items
			local featureSet = job.featureSet
			local isRelease = job.kind == "release"
			while job.index <= job.count do
				local inst = items[job.index]
				job.index = job.index + 1
				work.done = work.done + 1
				if isRelease then
					releaseInstance(inst)
				else
					reconcileGuarded(inst, featureSet)
				end
				sinceCheck = sinceCheck + 1
				if sinceCheck >= checkEvery then
					sinceCheck = 0
					if featureSet ~= nil and next(featureSet) == nil then
						break -- recurso desligado no meio do lote: o laço externo descarta o resto
					end
					if os.clock() >= deadline then
						outOfTime = true
						break
					end
				end
			end
			if job.index > job.count then
				table.remove(jobs, 1)
				if job == liveJob then
					liveJob = nil
				end
			end
		end
	end

	if #jobs == 0 and overflowed then
		overflowed = false
		if activeCount > 0 then
			queueScan(snapshotActive())
		end
	end

	if #jobs == 0 then
		finishWork()
	else
		local now = os.clock()
		if now - lastNotify >= CONFIG.Engine.UiRefreshInterval then
			lastNotify = now
			notify()
		end
	end
end

-- Observadores de objetos novos --------------------------------------------

local function connectCameraWatcher()
	Connections.remove("watch.Camera")
	local camera = Workspace.CurrentCamera
	if camera ~= nil then
		Connections.add("watch.Camera", camera.DescendantAdded, onWatchedAdded)
	end
end

local function onCameraChanged()
	connectCameraWatcher()
	local camera = Workspace.CurrentCamera
	if camera ~= nil and activeCount > 0 then
		local items = {}
		appendTree(items, camera)
		pushJob("scan", items, snapshotActive())
		ensureStepping()
	end
end

local function neededWatchRoots()
	local needed = {}
	for id in pairs(active) do
		for _, rootName in ipairs(featureById[id].watch) do
			needed[rootName] = true
		end
	end
	if needed.Workspace then
		needed.Camera = nil -- o Workspace já cobre a câmera
	end
	return needed
end

local function syncWatchers()
	local needed = neededWatchRoots()

	if needed.Workspace then
		if not Connections.has("watch.Workspace") then
			Connections.add("watch.Workspace", Workspace.DescendantAdded, onWatchedAdded)
		end
	else
		Connections.remove("watch.Workspace")
	end

	if needed.Lighting then
		if not Connections.has("watch.Lighting") then
			Connections.add("watch.Lighting", Lighting.DescendantAdded, onWatchedAdded)
		end
	else
		Connections.remove("watch.Lighting")
	end

	if needed.Camera then
		if not Connections.has("watch.CameraChanged") then
			Connections.add("watch.CameraChanged", Workspace:GetPropertyChangedSignal("CurrentCamera"), onCameraChanged)
			connectCameraWatcher()
		end
	else
		Connections.remove("watch.CameraChanged")
		Connections.remove("watch.Camera")
	end
end

--==============================================================================
-- 8. CONTROLE DO MOTOR
--==============================================================================

local Engine = {}

function Engine.subscribe(callback)
	listeners[#listeners + 1] = callback
end

function Engine.isActive(featureId)
	return active[featureId] == true
end

function Engine.getStatus()
	local working = hasHeavyWork()
	local progress = 0
	if working and work.total > 0 then
		progress = math.clamp(work.done / work.total, 0, 1)
	end
	return {
		working = working,
		progress = progress,
		applying = work.applying,
		restoring = work.restoring,
		activeCount = activeCount,
		recorded = recordedCount,
	}
end

-- Define o estado de vários recursos de uma vez (states[id] = true/false).
-- Recursos que já estão no estado pedido são ignorados: nada é reaplicado.
-- Retorna true se algo mudou.
local function applyFeatureStates(states)
	local newlyEnabled = {}
	local anyEnabled = false
	local anyDisabled = false

	for _, feature in ipairs(FEATURES) do
		local wanted = states[feature.id]
		if wanted ~= nil then
			local want = wanted and true or false
			local have = active[feature.id] == true
			if want and not have then
				active[feature.id] = true
				activeCount = activeCount + 1
				newlyEnabled[feature.id] = true
				anyEnabled = true
			elseif have and not want then
				active[feature.id] = nil
				activeCount = activeCount - 1
				forgetFeatureInQueuedScans(feature.id)
				anyDisabled = true
			end
		end
	end

	if not anyEnabled and not anyDisabled then
		return false
	end

	syncWatchers()
	if anyEnabled then
		queueScan(newlyEnabled)
	end
	if anyDisabled then
		queueRelease()
	end
	if #jobs > 0 then
		ensureStepping()
	end
	notify()
	return true
end

function Engine.setFeature(featureId, enabled)
	return applyFeatureStates({ [featureId] = enabled })
end

function Engine.setFeatures(states)
	return applyFeatureStates(states)
end

function Engine.enableAll()
	local states = {}
	for _, feature in ipairs(FEATURES) do
		states[feature.id] = true
	end
	return applyFeatureStates(states)
end

-- RESTORE DEFAULTS: desliga tudo e devolve os valores originais registrados.
function Engine.restoreDefaults()
	local states = {}
	for _, feature in ipairs(FEATURES) do
		states[feature.id] = false
	end
	local changed = applyFeatureStates(states)
	if not changed and next(savedValues) ~= nil then
		-- nenhum recurso estava ligado, mas ainda há registros (restos): limpar
		queueRelease()
		ensureStepping()
		notify()
	end
end

-- Encerramento: restaura tudo de imediato, solta todos os eventos.
function Engine.shutdown()
	for id in pairs(active) do
		active[id] = nil
	end
	activeCount = 0
	jobs = {}
	liveJob = nil
	overflowed = false
	Connections.remove("engine.step")
	syncWatchers()
	restoreEverythingNow()
	work.total = 0
	work.done = 0
	work.applying = false
	work.restoring = false
	work.recount = false
	listeners = {}
end

--==============================================================================
-- 9. SISTEMA DE PRESETS
--==============================================================================
-- Um preset define EXATAMENTE quais recursos ficam ligados (os demais desligam).
-- Aplicar o preset que já está ativo não faz nada.

local Presets = {}

local function statesForFeatures(featureIds)
	local states = {}
	for _, feature in ipairs(FEATURES) do
		states[feature.id] = false
	end
	for _, id in ipairs(featureIds) do
		states[id] = true
	end
	return states
end

local function findPreset(presetId)
	for _, preset in ipairs(PRESETS) do
		if preset.id == presetId then
			return preset
		end
	end
	return nil
end

function Presets.apply(presetId)
	local preset = findPreset(presetId)
	if preset == nil then
		return false
	end
	return Engine.setFeatures(statesForFeatures(preset.features))
end

function Presets.isActive(presetId)
	local preset = findPreset(presetId)
	if preset == nil then
		return false
	end
	local expected = statesForFeatures(preset.features)
	for _, feature in ipairs(FEATURES) do
		if expected[feature.id] ~= Engine.isActive(feature.id) then
			return false
		end
	end
	return true
end

--==============================================================================
-- 10. SISTEMA DE ARRASTAR
--==============================================================================
-- Arrasto 1:1 (sem atraso) com mouse e toque. Os eventos de movimento só estão
-- conectados enquanto um arrasto está em andamento. Botões "sugam" o clique
-- (Active), então apertar um botão nunca inicia um arrasto.

local Dragger = {}
local dragState = nil

local function pointerOf(state)
	if state.kind == "mouse" then
		return UserInputService:GetMouseLocation()
	end
	local position = state.input.Position
	return Vector2.new(position.X, position.Y)
end

function Dragger.stop()
	dragState = nil
	Connections.remove("drag.changed")
	Connections.remove("drag.ended")
end

local function isPress(input)
	return input.UserInputType == Enum.UserInputType.MouseButton1
		or input.UserInputType == Enum.UserInputType.Touch
end

function Dragger.start(input, getPosition, moveTo)
	if dragState ~= nil then
		return
	end
	local kind = "touch"
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		kind = "mouse"
	end
	local state = { input = input, kind = kind, origin = getPosition() }
	state.startPointer = pointerOf(state)
	dragState = state

	Connections.add("drag.changed", UserInputService.InputChanged, function(changed)
		if dragState ~= state then
			return
		end
		if state.input.UserInputState == Enum.UserInputState.End then
			Dragger.stop()
			return
		end
		-- botão solto fora da janela do jogo: o InputEnded pode nunca chegar
		if kind == "mouse" and not UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton1) then
			Dragger.stop()
			return
		end
		local isMove = (kind == "mouse" and changed.UserInputType == Enum.UserInputType.MouseMovement)
			or (kind == "touch" and changed == state.input)
		if isMove then
			moveTo(state.origin + (pointerOf(state) - state.startPointer))
		end
	end)

	Connections.add("drag.ended", UserInputService.InputEnded, function(ended)
		if dragState ~= state then
			return
		end
		if ended == state.input or (kind == "mouse" and ended.UserInputType == Enum.UserInputType.MouseButton1) then
			Dragger.stop()
		end
	end)
end

-- Torna "handle" uma alça de arrasto: ao pressionar nela, o painel passa a seguir o ponteiro.
function Dragger.bind(handle, getPosition, moveTo)
	Connections.add(nil, handle.InputBegan, function(input)
		if isPress(input) then
			Dragger.start(input, getPosition, moveTo)
		end
	end)
end

--==============================================================================
-- 11. SISTEMA DE INTERFACE
--==============================================================================

local ui = {
	gui = nil,
	panel = nil,
	divider = nil,
	body = nil,
	footer = nil,
	presetRow = nil,
	actions = nil,
	barVertical = nil,
	dot = nil,
	dotOn = nil,
	statusText = nil,
	statusCount = nil,
	rows = {},
	chips = {},
	optimizeAll = nil,
	restore = nil,
	collapsed = false,
	position = nil, -- Vector2 em pixels, relativo à ScreenGui
	width = CONFIG.Layout.Width,
	height = 0,
}

local function create(className, properties, parent)
	local instance = Instance.new(className)
	for name, value in pairs(properties) do
		instance[name] = value
	end
	if parent ~= nil then
		instance.Parent = parent
	end
	return instance
end

local function addCorner(parent, radius)
	return create("UICorner", { CornerRadius = UDim.new(0, radius) }, parent)
end

local function addStroke(parent, color)
	return create("UIStroke", {
		Color = color,
		Thickness = 1,
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
	}, parent)
end

local function createLabel(properties, parent)
	local base = {
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Font = Enum.Font.GothamMedium,
		TextSize = 12,
		TextColor3 = CONFIG.Colors.TextSecondary,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Center,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}
	for name, value in pairs(properties) do
		base[name] = value
	end
	return create("TextLabel", base, parent)
end

-- Aplica propriedades com animação suave (ou direto, na montagem inicial).
local function tweenTo(instance, goal, animate, duration)
	if not animate then
		for property, value in pairs(goal) do
			instance[property] = value
		end
		return
	end
	local info = TweenInfo.new(duration or CONFIG.Animation.Time, CONFIG.Animation.Style, CONFIG.Animation.Direction)
	TweenService:Create(instance, info, goal):Play()
end

local function surfaceColor(state)
	if state.pressed then
		return CONFIG.Colors.SurfacePressed
	end
	if state.hover then
		return CONFIG.Colors.SurfaceHover
	end
	return CONFIG.Colors.Surface
end

-- Estados visuais de um botão: passar o mouse, pressionar e ativar. O desenho em
-- si fica em render(); aqui só se liga o estado aos eventos.
local function bindInteraction(button, state, render, onActivated)
	Connections.add(nil, button.MouseEnter, function()
		state.hover = true
		render(true)
	end)
	Connections.add(nil, button.MouseLeave, function()
		state.hover = false
		state.pressed = false
		render(true)
	end)
	Connections.add(nil, button.InputBegan, function(input)
		if isPress(input) then
			state.pressed = true
			render(true)
		end
	end)
	Connections.add(nil, button.InputEnded, function(input)
		if isPress(input) then
			state.pressed = false
			render(true)
		end
	end)
	Connections.add(nil, button.Activated, function()
		if not state.disabled then
			onActivated()
		end
	end)
end

-- Linha de um recurso: nome, descrição e chave liga/desliga.
local function createFeatureRow(feature, layoutOrder)
	local layout, colors = CONFIG.Layout, CONFIG.Colors
	local state = { hover = false, pressed = false, on = false, disabled = false }

	local row = create("TextButton", {
		Name = "Feature_" .. feature.id,
		AutoButtonColor = false,
		Text = "",
		BorderSizePixel = 0,
		BackgroundColor3 = colors.Surface,
		Size = UDim2.new(1, 0, 0, layout.RowHeight),
		LayoutOrder = layoutOrder,
	}, ui.body)
	addCorner(row, layout.InnerRadius)

	local textWidth = -(layout.SwitchWidth + 32) -- 12 de margem + 8 até a chave + 12 de margem
	createLabel({
		Name = "Label", Text = feature.label, Font = Enum.Font.GothamBold, TextSize = 14,
		TextColor3 = colors.TextPrimary,
		Position = UDim2.fromOffset(12, 6), Size = UDim2.new(1, textWidth, 0, 18),
	}, row)
	createLabel({
		Name = "Description", Text = feature.description, TextSize = 12,
		Position = UDim2.fromOffset(12, 24), Size = UDim2.new(1, textWidth, 0, 14),
	}, row)

	local track = create("Frame", {
		Name = "Switch",
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -12, 0.5, 0),
		Size = UDim2.fromOffset(layout.SwitchWidth, layout.SwitchHeight),
		BackgroundColor3 = colors.Off,
		BorderSizePixel = 0,
	}, row)
	addCorner(track, layout.SwitchHeight / 2)

	local knobOff = UDim2.new(0, layout.KnobInset, 0.5, 0)
	local knobOn = UDim2.new(0, layout.SwitchWidth - layout.KnobSize - layout.KnobInset, 0.5, 0)
	local knob = create("Frame", {
		Name = "Knob",
		AnchorPoint = Vector2.new(0, 0.5),
		Position = knobOff,
		Size = UDim2.fromOffset(layout.KnobSize, layout.KnobSize),
		BackgroundColor3 = colors.Knob,
		BorderSizePixel = 0,
	}, track)
	addCorner(knob, layout.KnobSize / 2)

	local function render(animate)
		local trackColor = colors.Off
		local knobPosition = knobOff
		if state.on then
			trackColor = colors.On
			knobPosition = knobOn
		end
		tweenTo(row, { BackgroundColor3 = surfaceColor(state) }, animate, 0.1)
		tweenTo(track, { BackgroundColor3 = trackColor }, animate)
		tweenTo(knob, { Position = knobPosition }, animate)
	end

	local handle = {}
	function handle.setOn(on, animate)
		if state.on == on then
			return
		end
		state.on = on
		render(animate)
	end
	ui.rows[feature.id] = handle

	bindInteraction(row, state, render, function()
		Engine.setFeature(feature.id, not Engine.isActive(feature.id))
	end)
	render(false)
end

-- Botão de preset (Balanced, Low Graphics, Maximum Performance).
local function createPresetChip(preset, layoutOrder)
	local layout, colors = CONFIG.Layout, CONFIG.Colors
	local state = { hover = false, pressed = false, selected = false, disabled = false }

	local chip = create("TextButton", {
		Name = "Preset_" .. preset.id,
		AutoButtonColor = false,
		BorderSizePixel = 0,
		Text = preset.label,
		TextWrapped = true,
		Font = Enum.Font.GothamMedium,
		TextSize = 12,
		TextColor3 = colors.TextSecondary,
		BackgroundColor3 = colors.Surface,
		Size = UDim2.new(1 / 3, -4, 1, 0),
		LayoutOrder = layoutOrder,
	}, ui.presetRow)
	addCorner(chip, layout.InnerRadius)
	create("UIPadding", { PaddingLeft = UDim.new(0, 4), PaddingRight = UDim.new(0, 4) }, chip)
	local stroke = addStroke(chip, colors.Stroke)

	local function render(animate)
		local background, textColor, strokeColor
		if state.selected then
			background, textColor, strokeColor = colors.AccentSoft, colors.Accent, colors.Accent
		else
			background = surfaceColor(state)
			strokeColor = colors.Stroke
			textColor = colors.TextSecondary
			if state.hover then
				textColor = colors.TextPrimary
			end
		end
		tweenTo(chip, { BackgroundColor3 = background, TextColor3 = textColor }, animate, 0.1)
		tweenTo(stroke, { Color = strokeColor }, animate, 0.1)
	end

	local handle = {}
	function handle.setSelected(selected, animate)
		if state.selected == selected then
			return
		end
		state.selected = selected
		render(animate)
	end
	ui.chips[preset.id] = handle

	bindInteraction(chip, state, render, function()
		Presets.apply(preset.id)
	end)
	render(false)
end

-- Botões OPTIMIZE ALL (destaque) e RESTORE DEFAULTS (secundário).
local function createActionButton(name, text, primary, layoutOrder, onActivated)
	local layout, colors = CONFIG.Layout, CONFIG.Colors
	local state = { hover = false, pressed = false, disabled = false }

	local button = create("TextButton", {
		Name = name,
		AutoButtonColor = false,
		BorderSizePixel = 0,
		Text = text,
		TextWrapped = true,
		Font = Enum.Font.GothamBold,
		TextSize = 12,
		BackgroundColor3 = colors.Surface,
		TextColor3 = colors.TextPrimary,
		Size = UDim2.new(0.5, -4, 1, 0),
		LayoutOrder = layoutOrder,
	}, ui.actions)
	addCorner(button, layout.InnerRadius)
	if not primary then
		addStroke(button, colors.Stroke)
	end

	local function render(animate)
		local background, textColor
		if state.disabled then
			background, textColor = colors.Surface, colors.TextDisabled
		elseif primary then
			background, textColor = colors.Accent, colors.AccentText
			if state.pressed then
				background = colors.AccentPressed
			elseif state.hover then
				background = colors.AccentHover
			end
		else
			background, textColor = surfaceColor(state), colors.TextPrimary
		end
		tweenTo(button, { BackgroundColor3 = background, TextColor3 = textColor }, animate, 0.1)
	end

	local handle = {}
	function handle.setEnabled(enabled, animate)
		if state.disabled == not enabled then
			return
		end
		state.disabled = not enabled
		render(animate)
	end
	bindInteraction(button, state, render, onActivated)
	render(false)
	return handle
end

-- Medidas e posicionamento -----------------------------------------------------

local function getScreenSize()
	local size = ui.gui.AbsoluteSize
	if size.X < 1 or size.Y < 1 then
		local camera = Workspace.CurrentCamera
		if camera ~= nil then
			size = camera.ViewportSize
		end
	end
	if size.X < 1 or size.Y < 1 then
		size = Vector2.new(1280, 720)
	end
	return size
end

local function contentHeight()
	local layout = CONFIG.Layout
	local itemCount = 3 + #FEATURES -- rótulo, presets, rótulo e uma linha por recurso
	return layout.ContentPadding * 2
		+ layout.LabelHeight * 2
		+ layout.ChipHeight
		+ layout.RowHeight * #FEATURES
		+ layout.ContentGap * (itemCount - 1)
end

local function clampPosition(position, width, height)
	local margin = CONFIG.Layout.ScreenMargin
	local screen = getScreenSize()
	local maxX = math.max(margin, screen.X - width - margin)
	local maxY = math.max(margin, screen.Y - height - margin)
	return Vector2.new(math.clamp(position.X, margin, maxX), math.clamp(position.Y, margin, maxY))
end

local function moveTo(position)
	position = clampPosition(position, ui.width, ui.height)
	ui.position = position
	ui.panel.Position = UDim2.fromOffset(position.X, position.Y)
end

-- Recalcula tamanho e posição. Corpo e rodapé usam medidas absolutas do painel
-- EXPANDIDO; ao recolher, só a altura do painel muda e eles ficam ocultos.
local function applyLayout(animate)
	local layout = CONFIG.Layout
	local screen = getScreenSize()
	local width = math.clamp(screen.X - layout.ScreenMargin * 2, layout.MinWidth, layout.Width)
	local available = math.max(layout.HeaderHeight + layout.FooterHeight + 90, screen.Y - layout.ScreenMargin * 2)
	local expandedHeight = math.min(layout.HeaderHeight + contentHeight() + layout.FooterHeight, layout.MaxHeight, available)
	local height = expandedHeight
	if ui.collapsed then
		height = layout.HeaderHeight
	end

	ui.width = width
	ui.height = height
	if ui.position == nil then
		ui.position = Vector2.new(layout.ScreenMargin, (screen.Y - height) / 2)
	end
	ui.position = clampPosition(ui.position, width, height)

	ui.body.Size = UDim2.new(1, 0, 0, expandedHeight - layout.HeaderHeight - layout.FooterHeight)
	ui.footer.Position = UDim2.fromOffset(0, expandedHeight - layout.FooterHeight)
	tweenTo(ui.panel, {
		Size = UDim2.fromOffset(width, height),
		Position = UDim2.fromOffset(ui.position.X, ui.position.Y),
	}, animate, CONFIG.Animation.CollapseTime)
end

local function setCollapsed(collapsed, animate)
	if ui.collapsed == collapsed then
		return
	end
	ui.collapsed = collapsed
	ui.barVertical.Visible = collapsed
	local showContent = not collapsed
	ui.body.Visible = showContent
	ui.footer.Visible = showContent
	ui.divider.Visible = showContent
	applyLayout(animate)
end

-- Atualização do estado visual ---------------------------------------------------

local function statusMessage(status)
	if status.working then
		local percent = math.floor(status.progress * 100)
		local verb = "Atualizando"
		if status.applying and not status.restoring then
			verb = "Aplicando"
		elseif status.restoring and not status.applying then
			verb = "Restaurando"
		end
		return string.format("%s… %d%%", verb, percent)
	end
	if status.activeCount == 0 then
		return "Tudo no padrão"
	end
	return string.format("%d de %d ativas", status.activeCount, #FEATURES)
end

local function countMessage(status)
	if status.recorded <= 0 then
		return ""
	end
	local noun = " objetos"
	if status.recorded == 1 then
		noun = " objeto"
	end
	return formatCount(status.recorded) .. noun
end

local function refreshUI(animate)
	if ui.gui == nil then
		return
	end
	local status = Engine.getStatus()
	local colors = CONFIG.Colors

	for featureId, row in pairs(ui.rows) do
		row.setOn(Engine.isActive(featureId), animate)
	end
	for presetId, chip in pairs(ui.chips) do
		chip.setSelected(Presets.isActive(presetId), animate)
	end

	ui.optimizeAll.setEnabled(status.activeCount < #FEATURES, animate)
	-- RESTORE DEFAULTS também serve para abortar uma aplicação em andamento; só fica
	-- desabilitado quando não há o que restaurar ou a restauração já está rodando.
	local canRestore = status.activeCount > 0 or (status.recorded > 0 and not status.restoring)
	ui.restore.setEnabled(canRestore, animate)

	local dotOn = status.activeCount > 0
	if ui.dotOn ~= dotOn then
		ui.dotOn = dotOn
		local dotColor = colors.Off
		if dotOn then
			dotColor = colors.On
		end
		tweenTo(ui.dot, { BackgroundColor3 = dotColor }, animate)
	end

	local message = statusMessage(status)
	if ui.statusText.Text ~= message then
		ui.statusText.Text = message
	end
	local count = countMessage(status)
	if ui.statusCount.Text ~= count then
		ui.statusCount.Text = count
	end
end

-- Montagem da interface ---------------------------------------------------------------

local function buildHeader()
	local layout, colors = CONFIG.Layout, CONFIG.Colors

	local header = create("Frame", {
		Name = "Header",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Size = UDim2.new(1, 0, 0, layout.HeaderHeight),
	}, ui.panel)

	ui.dot = create("Frame", {
		Name = "StatusDot",
		AnchorPoint = Vector2.new(0, 0.5),
		Position = UDim2.new(0, 16, 0.5, 0),
		Size = UDim2.fromOffset(8, 8),
		BackgroundColor3 = colors.Off,
		BorderSizePixel = 0,
	}, header)
	addCorner(ui.dot, 4)

	createLabel({
		Name = "Title", Text = CONFIG.Title, Font = Enum.Font.GothamBold, TextSize = 15,
		TextColor3 = colors.TextPrimary,
		Position = UDim2.fromOffset(34, 0), Size = UDim2.new(1, -34 - 56, 1, 0),
	}, header)

	local collapse = create("TextButton", {
		Name = "CollapseButton",
		AutoButtonColor = false,
		Text = "",
		BorderSizePixel = 0,
		BackgroundColor3 = colors.Surface,
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -12, 0.5, 0),
		Size = UDim2.fromOffset(32, 32),
	}, header)
	addCorner(collapse, layout.InnerRadius)

	local barHorizontal = create("Frame", {
		Name = "BarHorizontal",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(10, 2),
		BackgroundColor3 = colors.TextSecondary,
		BorderSizePixel = 0,
	}, collapse)
	ui.barVertical = create("Frame", {
		Name = "BarVertical",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(2, 10),
		BackgroundColor3 = colors.TextSecondary,
		BorderSizePixel = 0,
		Visible = false,
	}, collapse)

	local state = { hover = false, pressed = false, disabled = false }
	local function render(animate)
		local barColor = colors.TextSecondary
		if state.hover or state.pressed then
			barColor = colors.TextPrimary
		end
		tweenTo(collapse, { BackgroundColor3 = surfaceColor(state) }, animate, 0.1)
		tweenTo(barHorizontal, { BackgroundColor3 = barColor }, animate, 0.1)
		tweenTo(ui.barVertical, { BackgroundColor3 = barColor }, animate, 0.1)
	end
	bindInteraction(collapse, state, render, function()
		setCollapsed(not ui.collapsed, true)
	end)

	Dragger.bind(header, function()
		return ui.position
	end, moveTo)
	return header
end

local function buildBody()
	local layout, colors = CONFIG.Layout, CONFIG.Colors

	ui.body = create("ScrollingFrame", {
		Name = "Body",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Active = true,
		Position = UDim2.fromOffset(0, layout.HeaderHeight),
		Size = UDim2.new(1, 0, 1, -(layout.HeaderHeight + layout.FooterHeight)),
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		ScrollBarThickness = 3,
		ScrollBarImageColor3 = colors.Stroke,
	}, ui.panel)
	create("UIPadding", {
		PaddingTop = UDim.new(0, layout.ContentPadding),
		PaddingBottom = UDim.new(0, layout.ContentPadding),
		PaddingLeft = UDim.new(0, layout.ContentPadding),
		PaddingRight = UDim.new(0, layout.ContentPadding),
	}, ui.body)
	create("UIListLayout", {
		FillDirection = Enum.FillDirection.Vertical,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, layout.ContentGap),
	}, ui.body)

	createLabel({
		Name = "PresetsLabel", Text = "Presets", LayoutOrder = 1,
		Size = UDim2.new(1, 0, 0, layout.LabelHeight),
	}, ui.body)

	ui.presetRow = create("Frame", {
		Name = "Presets",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		LayoutOrder = 2,
		Size = UDim2.new(1, 0, 0, layout.ChipHeight),
	}, ui.body)
	create("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 6),
	}, ui.presetRow)
	for index, preset in ipairs(PRESETS) do
		createPresetChip(preset, index)
	end

	createLabel({
		Name = "FeaturesLabel", Text = "Recursos", LayoutOrder = 3,
		Size = UDim2.new(1, 0, 0, layout.LabelHeight),
	}, ui.body)
	for index, feature in ipairs(FEATURES) do
		createFeatureRow(feature, 3 + index)
	end
end

local function buildFooter()
	local layout, colors = CONFIG.Layout, CONFIG.Colors

	ui.footer = create("Frame", {
		Name = "Footer",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Size = UDim2.new(1, 0, 0, layout.FooterHeight),
	}, ui.panel)
	create("Frame", {
		Name = "Divider",
		BackgroundColor3 = colors.Stroke,
		BorderSizePixel = 0,
		Size = UDim2.new(1, 0, 0, 1),
	}, ui.footer)

	ui.actions = create("Frame", {
		Name = "Actions",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Position = UDim2.fromOffset(layout.ContentPadding, layout.ContentPadding),
		Size = UDim2.new(1, -layout.ContentPadding * 2, 0, layout.ButtonHeight),
	}, ui.footer)
	create("UIListLayout", {
		FillDirection = Enum.FillDirection.Horizontal,
		SortOrder = Enum.SortOrder.LayoutOrder,
		Padding = UDim.new(0, 8),
	}, ui.actions)
	ui.optimizeAll = createActionButton("OptimizeAll", "OPTIMIZE ALL", true, 1, function()
		Engine.enableAll()
	end)
	ui.restore = createActionButton("RestoreDefaults", "RESTORE DEFAULTS", false, 2, function()
		Engine.restoreDefaults()
	end)

	local statusRow = create("Frame", {
		Name = "Status",
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Position = UDim2.fromOffset(layout.ContentPadding, layout.ContentPadding + layout.ButtonHeight + 8),
		Size = UDim2.new(1, -layout.ContentPadding * 2, 0, 14),
	}, ui.footer)
	ui.statusText = createLabel({
		Name = "StatusText", Text = "", TextColor3 = colors.TextSecondary,
		Size = UDim2.new(0.55, 0, 1, 0),
	}, statusRow)
	ui.statusCount = createLabel({
		Name = "StatusCount", Text = "", TextColor3 = colors.TextSecondary,
		TextXAlignment = Enum.TextXAlignment.Right,
		AnchorPoint = Vector2.new(1, 0), Position = UDim2.new(1, 0, 0, 0),
		Size = UDim2.new(0.45, 0, 1, 0),
	}, statusRow)

	Dragger.bind(ui.footer, function()
		return ui.position
	end, moveTo)
end

local function buildInterface(playerGui)
	local layout, colors = CONFIG.Layout, CONFIG.Colors

	ui.gui = create("ScreenGui", {
		Name = CONFIG.GuiName,
		ResetOnSpawn = false,
		DisplayOrder = CONFIG.GuiDisplayOrder,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	})

	ui.panel = create("Frame", {
		Name = "Panel",
		BackgroundColor3 = colors.Panel,
		BorderSizePixel = 0,
		ClipsDescendants = true,
		Size = UDim2.fromOffset(layout.Width, layout.HeaderHeight),
	}, ui.gui)
	addCorner(ui.panel, layout.PanelRadius)
	addStroke(ui.panel, colors.Stroke)

	buildHeader()
	ui.divider = create("Frame", {
		Name = "HeaderDivider",
		BackgroundColor3 = colors.Stroke,
		BorderSizePixel = 0,
		Position = UDim2.fromOffset(0, layout.HeaderHeight),
		Size = UDim2.new(1, 0, 0, 1),
	}, ui.panel)
	buildBody()
	buildFooter()

	applyLayout(false)
	ui.gui.Parent = playerGui
	applyLayout(false) -- agora com o tamanho real da tela (AbsoluteSize já válido)

	-- tela girou / mudou de tamanho: reajusta e mantém o painel visível
	Connections.add("ui.screenSize", ui.gui:GetPropertyChangedSignal("AbsoluteSize"), function()
		applyLayout(false)
	end)
end

--==============================================================================
-- 12. INICIALIZAÇÃO
--==============================================================================

local shuttingDown = false

local function shutdown()
	if shuttingDown then
		return
	end
	shuttingDown = true
	Dragger.stop()
	Engine.shutdown() -- restaura tudo na hora e solta os observadores
	Connections.clear()
	if ui.gui ~= nil and ui.gui.Parent ~= nil then
		ui.gui:Destroy()
	end
end

local function main()
	local player = Players.LocalPlayer
	if player == nil then
		return
	end
	local playerGui = player:WaitForChild("PlayerGui")

	local previous = playerGui:FindFirstChild(CONFIG.GuiName)
	if previous ~= nil then
		previous:Destroy() -- instância antiga deste painel: restaura e sai de cena
	end

	buildInterface(playerGui)
	Engine.subscribe(function()
		refreshUI(true)
	end)
	refreshUI(false)

	-- A GUI é a "dona" das alterações: se ela (ou este script) for destruída,
	-- tudo volta ao normal.
	Connections.add("gui.destroying", ui.gui.Destroying, shutdown)
	if typeof(script) == "Instance" then
		Connections.add("script.destroying", script.Destroying, shutdown)
	end
end

main()
