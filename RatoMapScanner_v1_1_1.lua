--[[
	RatoMapScanner v1.1.1
	LocalScript para Roblox Studio, em projetos próprios ou mapas de teste autorizados.

	INSTALAÇÃO:
	1. No Roblox Studio, crie um LocalScript em StarterPlayer > StarterPlayerScripts.
	2. Cole este arquivo inteiro no LocalScript.
	3. A execução é bloqueada fora do Roblox Studio; não use para escanear experiências públicas de terceiros.

	REVISÃO 1.1.1:
	- Contagem de cobertura geométrica deduplicada por registro.
	- Agrupamento de andares por amplitude total, sem efeito de cadeia.
	- Projeção convexa X/Z para representar melhor peças rotacionadas.
	- Ocupação de células baseada na projeção real, não apenas no AABB.
	- Limites efetivos para grade e desenho, com laços interrompidos.
	- Painel de diagnóstico e configurações ampliadas.
	- Classificação limitada também por testes de célula, protegendo polígonos muito alongados.
	- Cobertura 2D recortada ao viewport e agregada em níveis de zoom distante.
	- Rótulos manuais de regiões reconciliados por proximidade/overlap.
	- Indexação inicial com backpressure: espera espaço na fila em vez de perder a cauda da coleta.
	- Limite da grade de cobertura respeitado também em viewports estreitas/alongadas.
	- Associação peça/andar por busca binária, evitando custo quadrático em mapas com muitos níveis.
	- Limites globais para testes de células, células ocupadas e sugestões de ambientes.
	- Estado de descarregamento por tile corrigido quando uma instância é reconciliada.

	LIMITAÇÕES IMPORTANTES:
	- O cliente só vê o subconjunto replicado do Workspace.
	- StreamingEnabled pode remover e recolocar instâncias; DescendantRemoving não
	  diferencia com certeza streaming-out de destruição real.
	- O scanner guarda a última geometria conhecida, sem manter referências a objetos
	  descarregados. Tiles marcados como removidos/descarregados são históricos; correspondências
	  por fingerprint podem ser ambíguas para peças iguais.
	- O mapa 2D combina o contorno convexo da caixa orientada com áreas clicáveis AABB em X/Z; não é CAD nem malha real.
	- Andares, salas e corredores são sugestões geométricas de baixa confiança.
	- Raycasts mostram somente os pontos efetivamente amostrados. Terrain pode fornecer
	  uma superfície por raio; camadas independentes na mesma célula não são garantidas.
	- LocalScripts não devem depender de HttpService para exportação. Este arquivo usa
	  um serializador JSON Luau interno, sem HTTP, clipboard ou gravação de arquivos.
	- A trava de contexto é uma proteção de uso, não um sistema de segurança inviolável.

	Não usa APIs privadas, exploits, bypasses, metatables ou acesso a dados do servidor.
]]

--!strict

------------------------------
-- CONFIGURAÇÕES
------------------------------
local CONFIG = {
	PROJECT_NAME = "RatoMapScanner",
	VERSION = "1.1.1",
	SCHEMA_VERSION = "1.1",

	MAX_QUEUE = 30000,
	MAX_GEOMETRY_RECORDS = 50000,
	MAX_STORED_SURFACE_SAMPLES = 20000,
	GEOMETRY_BATCH_SIZE = 180,
	GEOMETRY_BATCH_INTERVAL = 0.05,
	CONSISTENCY_INTERVAL = 45,
	FLOOR_TOLERANCE = 5.0,
	MIN_FLOOR_SURFACE_AREA = 16,

	GRID_SPACING = 12,
	RAYCAST_DISTANCE = 900,
	SURFACE_BATCH_SIZE = 20,
	SURFACE_BATCH_INTERVAL = 0.05,
	MAX_LAYERS_PER_RAY = 3,
	MAX_SURFACE_SAMPLES = 6000,

	COVERAGE_TILE_SIZE = 32,
	ROOM_CELL_SIZE = 12,
	MAX_ROOM_CELLS_PER_FLOOR = 3500,
	MAX_ROOM_CELL_TESTS_PER_FLOOR = 50000,
	MAX_ROOM_CELL_TESTS_TOTAL = 250000,
	MAX_ROOM_CELLS_TOTAL = 20000,
	MAX_ROOM_SUGGESTIONS_TOTAL = 1500,
	MAX_MAP_PRIMITIVES = 500,
	MAX_EXPORT_CHARS = 42000,
	MAX_LOG_ENTRIES = 100,
	MAX_MAP_GRID_LINES = 100,
	MAX_COVERAGE_DRAW_CELLS = 500,

	UI_BACKGROUND = Color3.fromRGB(22, 24, 29),
	UI_PANEL = Color3.fromRGB(31, 34, 41),
	UI_PANEL_ALT = Color3.fromRGB(40, 44, 53),
	UI_TEXT = Color3.fromRGB(235, 238, 244),
	UI_MUTED = Color3.fromRGB(160, 168, 180),
	UI_ACCENT = Color3.fromRGB(109, 151, 190),
	UI_SUCCESS = Color3.fromRGB(104, 166, 131),
	UI_WARNING = Color3.fromRGB(205, 166, 94),
	UI_DANGER = Color3.fromRGB(190, 103, 103),
}

------------------------------
-- SERVIÇOS E ESTADO
------------------------------
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
	warn("[RatoMapScanner] LocalPlayer indisponível. O script precisa ser um LocalScript.")
	return
end

if not RunService:IsStudio() then
	warn("[RatoMapScanner] Execução bloqueada fora do Roblox Studio. Use somente em projetos próprios ou ambientes de teste autorizados.")
	return
end

local State = {
	active = false,
	paused = false,
	autoScan = false,
	initialScanRunning = false,
	indexGeneration = 0,
	initialScanDone = false,
	shutdown = false,
	queueCount = 0,
	lastQueueWarn = 0,
	lastGeometryCapacityWarn = 0,
	lastSurfaceCapacityWarn = 0,
	lastRaycastErrorWarn = 0,
	queueHigh = {},
	queueNormal = {},
	highHead = 1,
	normalHead = 1,
	queuedByInstance = {},
	instanceToRecord = {},
	geometry = {},
	geometryOrder = {},
	fingerprints = {},
	nextGeometryId = 0,
	floors = {},
	rooms = {},
	markers = {},
	nextMarkerId = 0,
	surfaces = {},
	surfaceKeys = {},
	surfaceTargets = {},
	surfaceRunning = false,
	surfaceGeneration = 0,
	surfaceIndex = 1,
	surfaceTotal = 0,
	surfaceSpacingUsed = CONFIG.GRID_SPACING,
	coverageTiles = {},
	coverageBounds = nil,
	selectedFloorIndex = 1,
	selectedGeometryId = nil,
	selectedRoomId = nil,
	lastUpdate = os.clock(),
	lastConsistency = os.clock(),
	geometryRevision = 0,
	surfaceGeometryRevision = 0,
	needsDerivedRebuild = false,
	mapDirty = false,
	processedCount = 0,
	queuedTotal = 0,
	startedAt = nil,
	eventConnections = {},
	mainConnections = {},
	mapConnections = {},
	exportFiles = {},
	log = {},
	stats = {
		objectsDetected = 0,
		objectsProcessed = 0,
		objectsIgnored = 0,
		objectsUnloaded = 0,
		objectsReconciled = 0,
		objectsChanged = 0,
		queueOverflows = 0,
		queueHighWater = 0,
		geometryCapacityDrops = 0,
		surfaceCapacityDrops = 0,
		raycastErrors = 0,
		serializationErrors = 0,
		duplicateSamples = 0,
		samplesTested = 0,
		samplesHit = 0,
		samplesMissed = 0,
		fingerprintAmbiguities = 0,
		classificationWarnings = 0,
	},
}

local function logMessage(level: string, message: string)
	local entry = {
		time = os.date("!%Y-%m-%dT%H:%M:%SZ"),
		level = level,
		message = message,
	}
	table.insert(State.log, 1, entry)
	while #State.log > CONFIG.MAX_LOG_ENTRIES do
		table.remove(State.log)
	end
	if level == "ERROR" then
		warn("[RatoMapScanner] " .. message)
	elseif level == "WARN" then
		warn("[RatoMapScanner] " .. message)
	else
		print("[RatoMapScanner] " .. message)
	end
end

------------------------------
-- SERIALIZAÇÃO JSON LOCAL
------------------------------
local ARRAY_FLAG = "__RMS_JSON_ARRAY__"

local function jsonArray(source)
	local result = {}
	if source then
		for index, value in ipairs(source) do
			result[index] = value
		end
	end
	result[ARRAY_FLAG] = true
	return result
end

local function escapeJsonString(value: string): string
	local escaped = value:gsub("\\", "\\\\")
	escaped = escaped:gsub('"', '\\"')
	escaped = escaped:gsub("\b", "\\b")
	escaped = escaped:gsub("\f", "\\f")
	escaped = escaped:gsub("\n", "\\n")
	escaped = escaped:gsub("\r", "\\r")
	escaped = escaped:gsub("\t", "\\t")
	escaped = escaped:gsub("[%z\1-\31]", function(character)
		return string.format("\\u%04X", string.byte(character))
	end)
	return '"' .. escaped .. '"'
end

local function encodeJson(value, depth): string
	depth = depth or 0
	if depth > 80 then
		error("JSON excedeu a profundidade máxima")
	end
	local valueType = typeof(value)
	if value == nil then
		return "null"
	elseif valueType == "boolean" then
		return value and "true" or "false"
	elseif valueType == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			return "null"
		end
		return string.format("%.15g", value)
	elseif valueType == "string" then
		return escapeJsonString(value)
	elseif valueType ~= "table" then
		return escapeJsonString(tostring(value))
	end

	local isArray = rawget(value, ARRAY_FLAG) == true
	if isArray then
		local encoded = {}
		for index = 1, #value do
			encoded[index] = encodeJson(value[index], depth + 1)
		end
		return "[" .. table.concat(encoded, ",") .. "]"
	end

	local keys = {}
	for key in pairs(value) do
		if key ~= ARRAY_FLAG then
			if typeof(key) ~= "string" then
				error("Chave JSON de objeto precisa ser string")
			end
			table.insert(keys, key)
		end
	end
	table.sort(keys)
	local encoded = {}
	for _, key in ipairs(keys) do
		encoded[#encoded + 1] = escapeJsonString(key) .. ":" .. encodeJson(value[key], depth + 1)
	end
	return "{" .. table.concat(encoded, ",") .. "}"
end

local function jsonEncodeSafe(value): (boolean, string)
	local ok, result = pcall(function()
		return encodeJson(value, 0)
	end)
	if not ok then
		State.stats.serializationErrors += 1
		logMessage("ERROR", "Falha na serialização JSON: " .. tostring(result))
		return false, tostring(result)
	end
	return true, result
end

------------------------------
-- GEOMETRIA E UTILITÁRIOS
------------------------------
local function roundTo(value: number, step: number): number
	return math.floor(value / step + 0.5) * step
end

local function vecTable(vector: Vector3)
	return { x = vector.X, y = vector.Y, z = vector.Z }
end

local function boundsFromCorners(corners)
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	for _, corner in ipairs(corners) do
		minX = math.min(minX, corner.X)
		minY = math.min(minY, corner.Y)
		minZ = math.min(minZ, corner.Z)
		maxX = math.max(maxX, corner.X)
		maxY = math.max(maxY, corner.Y)
		maxZ = math.max(maxZ, corner.Z)
	end
	return {
		min = { x = minX, y = minY, z = minZ },
		max = { x = maxX, y = maxY, z = maxZ },
	}
end

local function projectedConvexHull(corners)
	local points = {}
	local seen = {}
	for _, corner in ipairs(corners or {}) do
		local x = corner.x or corner.X
		local z = corner.z or corner.Z
		if typeof(x) == "number" and typeof(z) == "number" then
			local key = string.format("%.5f:%.5f", x, z)
			if not seen[key] then
				seen[key] = true
				points[#points + 1] = { x = x, z = z }
			end
		end
	end
	table.sort(points, function(a, b)
		if a.x == b.x then return a.z < b.z end
		return a.x < b.x
	end)
	if #points <= 2 then return points end
	local function cross(origin, a, b)
		return (a.x - origin.x) * (b.z - origin.z) - (a.z - origin.z) * (b.x - origin.x)
	end
	local lower = {}
	for _, point in ipairs(points) do
		while #lower >= 2 and cross(lower[#lower - 1], lower[#lower], point) <= 0 do
			table.remove(lower)
		end
		lower[#lower + 1] = point
	end
	local upper = {}
	for index = #points, 1, -1 do
		local point = points[index]
		while #upper >= 2 and cross(upper[#upper - 1], upper[#upper], point) <= 0 do
			table.remove(upper)
		end
		upper[#upper + 1] = point
	end
	table.remove(lower)
	table.remove(upper)
	for _, point in ipairs(upper) do lower[#lower + 1] = point end
	return lower
end

local function projectedPolygonArea(points)
	if not points or #points < 3 then return 0 end
	local twiceArea = 0
	for index, point in ipairs(points) do
		local nextPoint = points[index % #points + 1]
		twiceArea += point.x * nextPoint.z - nextPoint.x * point.z
	end
	return math.abs(twiceArea) * 0.5
end

local function pointInProjectedPolygon(x: number, z: number, polygon): boolean
	if not polygon or #polygon < 3 then return false end
	local inside = false
	local previous = #polygon
	for current = 1, #polygon do
		local a = polygon[current]
		local b = polygon[previous]
		local crosses = ((a.z > z) ~= (b.z > z))
		if crosses then
			local intersectionX = (b.x - a.x) * (z - a.z) / ((b.z - a.z) + 1e-9) + a.x
			if x < intersectionX then inside = not inside end
		end
		previous = current
	end
	return inside
end

local function createBoxData(cframe: CFrame, size: Vector3)
	local half = size * 0.5
	local localCorners = {
		Vector3.new(-half.X, -half.Y, -half.Z),
		Vector3.new(-half.X, -half.Y, half.Z),
		Vector3.new(-half.X, half.Y, -half.Z),
		Vector3.new(-half.X, half.Y, half.Z),
		Vector3.new(half.X, -half.Y, -half.Z),
		Vector3.new(half.X, -half.Y, half.Z),
		Vector3.new(half.X, half.Y, -half.Z),
		Vector3.new(half.X, half.Y, half.Z),
	}
	local worldCorners = {}
	local cornerVectors = {}
	for index, localCorner in ipairs(localCorners) do
		local worldCorner = cframe:PointToWorldSpace(localCorner)
		worldCorners[index] = vecTable(worldCorner)
		cornerVectors[index] = worldCorner
	end
	local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cframe:GetComponents()
	local pitch, yaw, roll = cframe:ToOrientation()
	return {
		position = vecTable(cframe.Position),
		localSize = vecTable(size),
		rotationDegrees = { x = math.deg(pitch), y = math.deg(yaw), z = math.deg(roll) },
		cframeComponents = jsonArray({ x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 }),
		corners = jsonArray(worldCorners),
		bounds = boundsFromCorners(cornerVectors),
	}
end

local function makeFingerprint(className: string, name: string, position: Vector3, size: Vector3, rotation)
	local function q(v)
		return tostring(roundTo(v, 0.5))
	end
	return table.concat({
		className, name,
		q(position.X), q(position.Y), q(position.Z),
		q(size.X), q(size.Y), q(size.Z),
		q(rotation.x), q(rotation.y), q(rotation.z),
	}, "|")
end

local function getCoverageTile(x: number, z: number)
	local size = CONFIG.COVERAGE_TILE_SIZE
	local tileX = math.floor(x / size)
	local tileZ = math.floor(z / size)
	local key = tostring(tileX) .. ":" .. tostring(tileZ)
	local tile = State.coverageTiles[key]
	if not tile then
		tile = {
			x = tileX,
			z = tileZ,
			geometry = 0,
			tested = 0,
			hits = 0,
			misses = 0,
			unloaded = 0,
			failed = 0,
		}
		State.coverageTiles[key] = tile
	end
	return tile
end

local function getCoverageTileKey(x: number, z: number): string
	local size = CONFIG.COVERAGE_TILE_SIZE
	return tostring(math.floor(x / size)) .. ":" .. tostring(math.floor(z / size))
end

local function updateGeometryCoverage(record, position: Vector3)
	local newKey = getCoverageTileKey(position.X, position.Z)
	local oldKey = record.coverageTileKey
	if oldKey == newKey then return end
	if oldKey then
		local oldTile = State.coverageTiles[oldKey]
		if oldTile then oldTile.geometry = math.max(0, oldTile.geometry - 1) end
	end
	getCoverageTile(position.X, position.Z).geometry += 1
	record.coverageTileKey = newKey
end

local function clearUnloadedCoverage(record)
	local oldKey = record.unloadedCoverageTileKey
	if not oldKey then return end
	local tile = State.coverageTiles[oldKey]
	if tile then tile.unloaded = math.max(0, tile.unloaded - 1) end
	record.unloadedCoverageTileKey = nil
end

local function updateCoverageBounds(bounds)
	if not State.coverageBounds then
		State.coverageBounds = {
			minX = bounds.min.x, maxX = bounds.max.x,
			minZ = bounds.min.z, maxZ = bounds.max.z,
		}
	else
		local b = State.coverageBounds
		b.minX = math.min(b.minX, bounds.min.x)
		b.maxX = math.max(b.maxX, bounds.max.x)
		b.minZ = math.min(b.minZ, bounds.min.z)
		b.maxZ = math.max(b.maxZ, bounds.max.z)
	end
end

local function classifyPartGeometry(part: BasePart, boxData)
	local size = part.Size
	local upY = part.CFrame.UpVector.Y
	local minSide = math.min(size.X, size.Z)
	local isHorizontal = upY >= 0.88
	local isThin = size.Y <= math.max(3, minSide * 0.15)
	local area = size.X * size.Z
	local floorCandidate = isHorizontal and isThin and area >= CONFIG.MIN_FLOOR_SURFACE_AREA and part.CanCollide
	local worldWidthX = boxData.bounds.max.x - boxData.bounds.min.x
	local worldHeight = boxData.bounds.max.y - boxData.bounds.min.y
	local worldWidthZ = boxData.bounds.max.z - boxData.bounds.min.z
	local wallCandidate = worldHeight >= 5 and math.min(worldWidthX, worldWidthZ) <= 4 and not floorCandidate
	local kind = "structure"
	if floorCandidate then
		kind = "horizontal_surface_candidate"
	elseif wallCandidate then
		kind = "wall_candidate"
	elseif math.abs(upY) < 0.88 then
		kind = "sloped_structure_candidate"
	end
	local shape = part.ClassName
	local shapeOk, shapeValue = pcall(function()
		return (part :: any).Shape
	end)
	if shapeOk and shapeValue ~= nil then
		shape = tostring(shapeValue)
	end
	return {
		kind = kind,
		floorCandidate = floorCandidate,
		wallCandidate = wallCandidate,
		shape = shape,
		upVectorY = upY,
	}
end

------------------------------
-- COLETA / DEDUPLICAÇÃO
------------------------------
local function removeFingerprintMapping(recordId: string, signature: string?)
	if not signature then return end
	local bucket = State.fingerprints[signature]
	if not bucket then return end
	for index = #bucket, 1, -1 do
		if bucket[index] == recordId then
			table.remove(bucket, index)
		end
	end
	if #bucket == 0 then
		State.fingerprints[signature] = nil
	end
end

local function findReusableRecord(signature: string)
	local bucket = State.fingerprints[signature]
	if not bucket then return nil end
	local candidate = nil
	local candidates = 0
	for _, recordId in ipairs(bucket) do
		local record = State.geometry[recordId]
		if record and record.status ~= "loaded" then
			candidate = candidate or record
			candidates += 1
		end
	end
	if candidates > 1 then
		State.stats.fingerprintAmbiguities += 1
		logMessage("WARN", "Fingerprint ambíguo: há várias peças idênticas descarregadas; reconciliação aproximada.")
	end
	return candidate
end

local function registerFingerprint(recordId: string, signature: string)
	local bucket = State.fingerprints[signature]
	if not bucket then
		bucket = {}
		State.fingerprints[signature] = bucket
	end
	for _, existingId in ipairs(bucket) do
		if existingId == recordId then return end
	end
	table.insert(bucket, recordId)
end

local function nextGeometryId(): string
	State.nextGeometryId += 1
	return string.format("G%07d", State.nextGeometryId)
end

local function hasGeometryCapacity(): boolean
	if #State.geometryOrder < CONFIG.MAX_GEOMETRY_RECORDS then return true end
	State.stats.geometryCapacityDrops += 1
	if os.clock() - State.lastGeometryCapacityWarn >= 5 then
		State.lastGeometryCapacityWarn = os.clock()
		logMessage("WARN", "Limite de registros geométricos atingido. Objetos novos foram ignorados; exporte ou limpe a sessão.")
	end
	return false
end

local function captureBasePart(part: BasePart)
	if not part:IsDescendantOf(Workspace) then
		State.stats.objectsIgnored += 1
		return
	end
	local boxData = createBoxData(part.CFrame, part.Size)
	local className = part.ClassName
	local structure = classifyPartGeometry(part, boxData)
	local rotation = boxData.rotationDegrees
	local signature = makeFingerprint(className, part.Name, part.Position, part.Size, rotation)
	local existingId = State.instanceToRecord[part]
	local record = existingId and State.geometry[existingId] or nil
	local isReappeared = false

	if not record then
		record = findReusableRecord(signature)
		if record then
			existingId = record.id
			isReappeared = true
		else
			if not hasGeometryCapacity() then return end
			local id = nextGeometryId()
			record = { id = id, type = "BasePart", firstSeen = os.date("!%Y-%m-%dT%H:%M:%SZ") }
			State.geometry[id] = record
			table.insert(State.geometryOrder, id)
			State.stats.objectsDetected += 1
		end
	end

	local oldStatus = record.status
	if oldStatus == "unloaded_or_removed" then clearUnloadedCoverage(record) end
	local isNewRecord = record.fingerprint == nil
	local propertyChanged = record.fingerprint ~= nil and (
		record.fingerprint ~= signature
		or record.shape ~= structure.shape
		or record.material ~= tostring(part.Material)
		or record.anchored ~= part.Anchored
		or record.canCollide ~= part.CanCollide
		or record.transparency ~= part.Transparency
		or record.canQuery ~= part.CanQuery
	)
	if record.fingerprint and record.fingerprint ~= signature then
		removeFingerprintMapping(record.id, record.fingerprint)
	end
	if propertyChanged then State.stats.objectsChanged += 1 end
	local geometryChanged = propertyChanged or isNewRecord or oldStatus ~= "loaded"
	if geometryChanged then State.geometryRevision += 1 end

	record.name = part.Name
	record.className = className
	record.kind = structure.kind
	record.shape = structure.shape
	record.position = boxData.position
	record.localSize = boxData.localSize
	record.rotationDegrees = boxData.rotationDegrees
	record.cframeComponents = boxData.cframeComponents
	record.corners = boxData.corners
	record.bounds = boxData.bounds
	record.material = tostring(part.Material)
	record.anchored = part.Anchored
	record.canCollide = part.CanCollide
	record.canQuery = part.CanQuery
	record.transparency = part.Transparency
	record.floorCandidate = structure.floorCandidate
	record.wallCandidate = structure.wallCandidate
	record.upVectorY = structure.upVectorY
	record.fingerprint = signature
	record.status = "loaded"
	record.lastSeen = os.date("!%Y-%m-%dT%H:%M:%SZ")
	State.instanceToRecord[part] = record.id
	registerFingerprint(record.id, signature)
	updateCoverageBounds(record.bounds)
	updateGeometryCoverage(record, part.Position)

	if isReappeared or oldStatus == "unloaded_or_removed" then
		State.stats.objectsReconciled += 1
	end
	State.stats.objectsProcessed += 1
	State.processedCount += 1
	State.mapDirty = true
	if geometryChanged then State.needsDerivedRebuild = true end
end

local function captureModel(model: Model)
	if not model:IsDescendantOf(Workspace) then
		State.stats.objectsIgnored += 1
		return
	end
	local ok, boxCFrame, boxSize = pcall(function()
		return model:GetBoundingBox()
	end)
	if not ok or not boxCFrame or not boxSize then
		State.stats.objectsIgnored += 1
		return
	end
	local boxData = createBoxData(boxCFrame, boxSize)
	local signature = makeFingerprint("Model", model.Name, boxCFrame.Position, boxSize, boxData.rotationDegrees)
	local recordId = State.instanceToRecord[model]
	local record = recordId and State.geometry[recordId] or nil
	local reappeared = false
	if not record then
		record = findReusableRecord(signature)
		if record then
			reappeared = true
		else
			if not hasGeometryCapacity() then return end
			local id = nextGeometryId()
			record = { id = id, type = "Model", firstSeen = os.date("!%Y-%m-%dT%H:%M:%SZ") }
			State.geometry[id] = record
			table.insert(State.geometryOrder, id)
			State.stats.objectsDetected += 1
		end
	end
	local oldModelStatus = record.status
	if oldModelStatus == "unloaded_or_removed" then clearUnloadedCoverage(record) end
	local modelIsNew = record.fingerprint == nil
	local modelChanged = record.fingerprint ~= nil and record.fingerprint ~= signature
	if modelChanged then
		removeFingerprintMapping(record.id, record.fingerprint)
		State.stats.objectsChanged += 1
	end
	local modelGeometryChanged = modelChanged or modelIsNew or oldModelStatus ~= "loaded"
	if modelGeometryChanged then State.geometryRevision += 1 end
	record.name = model.Name
	record.className = model.ClassName
	record.kind = "model_bounds_summary"
	record.position = boxData.position
	record.localSize = boxData.localSize
	record.rotationDegrees = boxData.rotationDegrees
	record.cframeComponents = boxData.cframeComponents
	record.corners = boxData.corners
	record.bounds = boxData.bounds
	record.descendantCount = #model:GetDescendants()
	record.fingerprint = signature
	record.status = "loaded"
	record.lastSeen = os.date("!%Y-%m-%dT%H:%M:%SZ")
	State.instanceToRecord[model] = record.id
	registerFingerprint(record.id, signature)
	updateCoverageBounds(record.bounds)
	if reappeared then State.stats.objectsReconciled += 1 end
	State.stats.objectsProcessed += 1
	State.processedCount += 1
	State.mapDirty = true
	if modelGeometryChanged then State.needsDerivedRebuild = true end
end

local function markInstanceRemoving(instance: Instance)
	local queued = State.queuedByInstance[instance]
	if queued then
		queued.cancelled = true
		queued.instance = nil
		State.queuedByInstance[instance] = nil
		if queued.counted then
			State.queueCount = math.max(0, State.queueCount - 1)
			queued.counted = false
		end
	end
	local recordId = State.instanceToRecord[instance]
	if recordId then
		local record = State.geometry[recordId]
		if record and record.status == "loaded" then
			record.status = "unloaded_or_removed"
			State.geometryRevision += 1
			record.lastKnownRemoval = os.date("!%Y-%m-%dT%H:%M:%SZ")
			State.stats.objectsUnloaded += 1
			local pos = record.position
			if pos then
				record.unloadedCoverageTileKey = getCoverageTileKey(pos.x, pos.z)
				getCoverageTile(pos.x, pos.z).unloaded += 1
			end
			State.mapDirty = true
		end
		State.instanceToRecord[instance] = nil
	end
end

------------------------------
-- FILA E EVENTOS
------------------------------
local function enqueueInstance(instance: Instance)
	if State.shutdown then return end
	if not instance:IsA("BasePart") and not instance:IsA("Model") then
		return
	end
	if State.queuedByInstance[instance] then return end
	local currentRecordId = State.instanceToRecord[instance]
	if currentRecordId then
		local current = State.geometry[currentRecordId]
		if current and current.status == "loaded" then
			-- O scan periódico reprocessa objetos já vistos para detectar alterações.
		else
			currentRecordId = nil
		end
	end
	if State.queueCount >= CONFIG.MAX_QUEUE then
		State.stats.queueOverflows += 1
		if os.clock() - State.lastQueueWarn >= 5 then
			State.lastQueueWarn = os.clock()
			logMessage("WARN", "Fila atingiu o limite. Objetos excedentes não foram enfileirados; consulte o contador de overflow.")
		end
		return
	end
	local item = { instance = instance, cancelled = false, counted = true }
	if instance:IsA("BasePart") then
		table.insert(State.queueHigh, item)
	else
		table.insert(State.queueNormal, item)
	end
	State.queuedByInstance[instance] = item
	State.queueCount += 1
	State.queuedTotal += 1
	State.stats.queueHighWater = math.max(State.stats.queueHighWater, State.queueCount)
end

local function compactQueue(queue, headName: string)
	local head = if headName == "high" then State.highHead else State.normalHead
	if head > 250 and head > #queue / 2 then
		local newQueue = {}
		for index = head, #queue do
			local item = queue[index]
			if item and item ~= false and not item.cancelled then table.insert(newQueue, item) end
		end
		if headName == "high" then
			State.queueHigh = newQueue
			State.highHead = 1
		else
			State.queueNormal = newQueue
			State.normalHead = 1
		end
	end
end

local function popFromQueue(queueName: string)
	local queue
	local head
	if queueName == "high" then
		queue = State.queueHigh
		head = State.highHead
	else
		queue = State.queueNormal
		head = State.normalHead
	end
	while head <= #queue do
		local item = queue[head]
		queue[head] = false
		head += 1
		if queueName == "high" then State.highHead = head else State.normalHead = head end
		if item and item ~= false and not item.cancelled and item.instance then
			local instance = item.instance
			item.instance = nil
			if State.queuedByInstance[instance] == item then
				State.queuedByInstance[instance] = nil
			end
			if item.counted then
				State.queueCount = math.max(0, State.queueCount - 1)
				item.counted = false
			end
			compactQueue(queue, queueName)
			return instance
		end
	end
	compactQueue(queue, queueName)
	return nil
end

local function popNextInstance()
	return popFromQueue("high") or popFromQueue("normal")
end

local function scanLoadedGeometry()
	if State.initialScanRunning then
		logMessage("WARN", "A indexação do Workspace já está em andamento.")
		return
	end
	State.initialScanRunning = true
	State.indexGeneration += 1
	local generation = State.indexGeneration
	State.active = true
	State.paused = false
	State.startedAt = State.startedAt or os.clock()
	logMessage("INFO", "Indexando as instâncias atualmente disponíveis no Workspace...")
	task.spawn(function()
		local ok, descendants = pcall(function()
			return Workspace:GetDescendants()
		end)
		if not ok then
			logMessage("ERROR", "GetDescendants falhou: " .. tostring(descendants))
			if generation == State.indexGeneration then State.initialScanRunning = false end
			return
		end
		local count = #descendants
		for index, instance in ipairs(descendants) do
			if State.shutdown or generation ~= State.indexGeneration then break end
			-- Na indexação inicial, aguarda espaço em vez de descartar silenciosamente
			-- a cauda do Workspace quando a fila atinge o limite configurado.
			if instance:IsA("BasePart") or instance:IsA("Model") then
				while State.queueCount >= CONFIG.MAX_QUEUE and not State.shutdown and generation == State.indexGeneration do
					task.wait(0.05)
				end
			end
			if State.shutdown or generation ~= State.indexGeneration then break end
			enqueueInstance(instance)
			if index % 300 == 0 then task.wait() end
		end
		if generation == State.indexGeneration then
			State.initialScanDone = true
			State.initialScanRunning = false
			State.lastConsistency = os.clock()
			logMessage("INFO", string.format("Indexação concluída: %d descendentes observados; %d itens na fila.", count, State.queueCount))
		end
	end)
end

local function disconnectAutoEvents()
	for _, connection in ipairs(State.eventConnections) do
		pcall(function() connection:Disconnect() end)
	end
	table.clear(State.eventConnections)
end

local function setAutoScan(enabled: boolean)
	State.autoScan = enabled
	if enabled then
		if #State.eventConnections == 0 then
			table.insert(State.eventConnections, Workspace.DescendantAdded:Connect(function(instance)
				enqueueInstance(instance)
			end))
			table.insert(State.eventConnections, Workspace.DescendantRemoving:Connect(markInstanceRemoving))
		end
		if not State.initialScanRunning then
			scanLoadedGeometry()
		end
		logMessage("INFO", "Auto Scan ligado: eventos de inclusão/remoção e verificações periódicas ativos.")
	else
		disconnectAutoEvents()
		logMessage("INFO", "Auto Scan desligado.")
	end
end

------------------------------
-- ANDARES
------------------------------
local function rebuildFloors()
	local candidates = {}
	for _, id in ipairs(State.geometryOrder) do
		local record = State.geometry[id]
		if record then record.floorId = nil end
		if record and record.type == "BasePart" and record.floorCandidate and record.position and record.localSize and record.bounds then
			local footprint = projectedConvexHull(record.corners)
			local footprintArea = projectedPolygonArea(footprint)
			if footprintArea <= 0 then footprintArea = record.localSize.x * record.localSize.z end
			candidates[#candidates + 1] = {
				id = id,
				topY = record.bounds.max.y,
				bounds = record.bounds,
				area = footprintArea,
			}
		end
	end
	table.sort(candidates, function(a, b) return a.topY < b.topY end)

	local floors = {}
	for _, candidate in ipairs(candidates) do
		local floor = floors[#floors]
		-- Cluster por amplitude total, evitando o agrupamento em cadeia (A perto de B, B perto de C).
		if not floor or candidate.topY - floor.minY > CONFIG.FLOOR_TOLERANCE then
			floor = {
				id = string.format("FLR_%02d", #floors + 1),
				averageY = candidate.topY,
				minY = candidate.topY,
				maxY = candidate.topY,
				minX = candidate.bounds.min.x,
				maxX = candidate.bounds.max.x,
				minZ = candidate.bounds.min.z,
				maxZ = candidate.bounds.max.z,
				surfaceCount = 0,
				areaApprox = 0,
				recordIds = {},
				confidence = "low_geometric_candidate",
			}
			table.insert(floors, floor)
		end
		floor.surfaceCount += 1
		floor.areaApprox += candidate.area
		floor.minY = math.min(floor.minY, candidate.topY)
		floor.maxY = math.max(floor.maxY, candidate.topY)
		floor.averageY += (candidate.topY - floor.averageY) / floor.surfaceCount
		floor.minX = math.min(floor.minX, candidate.bounds.min.x)
		floor.maxX = math.max(floor.maxX, candidate.bounds.max.x)
		floor.minZ = math.min(floor.minZ, candidate.bounds.min.z)
		floor.maxZ = math.max(floor.maxZ, candidate.bounds.max.z)
		floor.recordIds[#floor.recordIds + 1] = candidate.id
		local record = State.geometry[candidate.id]
		if record then record.floorId = floor.id end
	end
	for _, floor in ipairs(floors) do
		floor.dimensions = { x = floor.maxX - floor.minX, z = floor.maxZ - floor.minZ }
	end

	-- Associação aproximada por busca binária: evita comparar cada peça com todos os andares.
	-- Como os andares estão ordenados por Y, o melhor candidato só pode estar perto
	-- dos limites inferior/superior da peça ou da altura do seu centro.
	local function lowerBoundFloorY(y: number): number
		local low, high = 1, #floors + 1
		while low < high do
			local middle = math.floor((low + high) / 2)
			if floors[middle].averageY < y then low = middle + 1 else high = middle end
		end
		return low
	end
	for _, recordId in ipairs(State.geometryOrder) do
		local record = State.geometry[recordId]
		if record and record.type == "BasePart" and not record.floorCandidate and record.position and record.bounds then
			local bestFloorId = nil
			local bestScore = math.huge
			local candidateIndices = {}
			local seenIndices = {}
			for _, y in ipairs({ record.bounds.min.y, record.position.y, record.bounds.max.y }) do
				local baseIndex = lowerBoundFloorY(y)
				for offset = -1, 1 do
					local candidateIndex = baseIndex + offset
					if candidateIndex >= 1 and candidateIndex <= #floors and not seenIndices[candidateIndex] then
						seenIndices[candidateIndex] = true
						candidateIndices[#candidateIndices + 1] = candidateIndex
					end
				end
			end
			table.sort(candidateIndices)
			for _, candidateIndex in ipairs(candidateIndices) do
				local floor = floors[candidateIndex]
				local floorY = floor.averageY
				local verticalGap = if floorY < record.bounds.min.y then record.bounds.min.y - floorY elseif floorY > record.bounds.max.y then floorY - record.bounds.max.y else 0
				local centerDelta = math.abs(record.position.y - floorY)
				local score = verticalGap * 10 + centerDelta
				if (verticalGap <= 5 or centerDelta <= 20) and score < bestScore then
					bestScore = score
					bestFloorId = floor.id
				end
			end
			record.floorId = bestFloorId
		end
	end

	State.floors = floors
	State.mapDirty = true
	State.selectedFloorIndex = math.clamp(State.selectedFloorIndex, 1, math.max(1, #floors))
	if #floors > 0 then
		logMessage("INFO", string.format("Andares candidatos atualizados: %d grupos por altura; tolerância %.1f studs.", #floors, CONFIG.FLOOR_TOLERANCE))
	else
		logMessage("WARN", "Nenhuma superfície horizontal compatível com os critérios de andar foi encontrada.")
	end
end

------------------------------
-- CLASSIFICAÇÃO GEOMÉTRICA DE AMBIENTES
------------------------------
local function classifyRooms()
	local oldManualRooms = {}
	for _, oldRoom in ipairs(State.rooms) do
		if oldRoom.manuallyNamed then oldManualRooms[#oldManualRooms + 1] = oldRoom end
	end
	local usedManualRooms = {}
	local suggestions = {}
	local cellSize = CONFIG.ROOM_CELL_SIZE
	local totalCellTests = 0
	local totalOccupiedCells = 0
	local globalLimitHit = false
	local suggestionLimitHit = false

	for _, floor in ipairs(State.floors) do
		if globalLimitHit or suggestionLimitHit then break end
		local occupied = {}
		local cellCount = 0
		local cellTests = 0
		local capped = false
		for _, recordId in ipairs(floor.recordIds) do
			local record = State.geometry[recordId]
			if record and record.corners then
				local polygon = projectedConvexHull(record.corners)
				if #polygon >= 3 then
					local minX, maxX = math.huge, -math.huge
					local minZ, maxZ = math.huge, -math.huge
					for _, point in ipairs(polygon) do
						minX = math.min(minX, point.x); maxX = math.max(maxX, point.x)
						minZ = math.min(minZ, point.z); maxZ = math.max(maxZ, point.z)
					end
					local minGX, maxGX = math.floor(minX / cellSize), math.floor(maxX / cellSize)
					local minGZ, maxGZ = math.floor(minZ / cellSize), math.floor(maxZ / cellSize)
					for gx = minGX, maxGX do
						for gz = minGZ, maxGZ do
							cellTests += 1
							totalCellTests += 1
							if cellTests > CONFIG.MAX_ROOM_CELL_TESTS_PER_FLOOR or totalCellTests > CONFIG.MAX_ROOM_CELL_TESTS_TOTAL then
								capped = true
								globalLimitHit = totalCellTests > CONFIG.MAX_ROOM_CELL_TESTS_TOTAL
								break
							end
							local key = tostring(gx) .. ":" .. tostring(gz)
							if not occupied[key] and pointInProjectedPolygon((gx + 0.5) * cellSize, (gz + 0.5) * cellSize, polygon) then
								if totalOccupiedCells >= CONFIG.MAX_ROOM_CELLS_TOTAL then
									capped = true
									globalLimitHit = true
									break
								end
								occupied[key] = { x = gx, z = gz }
								cellCount += 1
								totalOccupiedCells += 1
								if cellCount >= CONFIG.MAX_ROOM_CELLS_PER_FLOOR then capped = true; break end
							end
						end
						if capped then break end
					end
				end
			end
			if capped then break end
		end
		if capped then
			State.stats.classificationWarnings += 1
			logMessage("WARN", string.format("Classificação deste andar limitada: %d células ocupadas / %d testes de célula.", cellCount, cellTests))
		end

		local visited = {}
		local occupiedKeys = {}
		for key in pairs(occupied) do occupiedKeys[#occupiedKeys + 1] = key end
		table.sort(occupiedKeys)
		for _, key in ipairs(occupiedKeys) do
			if #suggestions >= CONFIG.MAX_ROOM_SUGGESTIONS_TOTAL then
				suggestionLimitHit = true
				break
			end
			local cell = occupied[key]
			if cell and not visited[key] then
				local queue = { cell }
				local head = 1
				visited[key] = true
				local minGX, maxGX, minGZ, maxGZ = cell.x, cell.x, cell.z, cell.z
				local componentCount = 0
				while head <= #queue do
					local current = queue[head]
					head += 1
					componentCount += 1
					minGX = math.min(minGX, current.x); maxGX = math.max(maxGX, current.x)
					minGZ = math.min(minGZ, current.z); maxGZ = math.max(maxGZ, current.z)
					local neighbors = {
						{ current.x + 1, current.z }, { current.x - 1, current.z },
						{ current.x, current.z + 1 }, { current.x, current.z - 1 },
					}
					for _, neighbor in ipairs(neighbors) do
						local neighborKey = tostring(neighbor[1]) .. ":" .. tostring(neighbor[2])
						local neighborCell = occupied[neighborKey]
						if neighborCell and not visited[neighborKey] then
							visited[neighborKey] = true
							queue[#queue + 1] = neighborCell
						end
					end
				end

				if componentCount >= 2 then
					local width = (maxGX - minGX + 1) * cellSize
					local depth = (maxGZ - minGZ + 1) * cellSize
					local area = componentCount * cellSize * cellSize
					local aspect = math.max(width, depth) / math.max(1, math.min(width, depth))
					local suggestedName = "Área geométrica sugerida"
					local category = "area_candidate"
					if aspect >= 2.8 and math.min(width, depth) >= 4 then
						suggestedName = "Corredor possível"
						category = "corridor_candidate"
					elseif area >= 180 then
						suggestedName = "Área aberta possível"
						category = "open_area_candidate"
					elseif area >= 36 then
						suggestedName = "Sala possível"
						category = "room_candidate"
					end
					local roomId = string.format("RM_%03d", #suggestions + 1)
					local roomBounds = {
						minX = minGX * cellSize, maxX = (maxGX + 1) * cellSize,
						minZ = minGZ * cellSize, maxZ = (maxGZ + 1) * cellSize,
						minY = floor.minY, maxY = floor.maxY,
					}
					local roomName = suggestedName
					local manuallyNamed = false
					local centerX = (roomBounds.minX + roomBounds.maxX) / 2
					local centerZ = (roomBounds.minZ + roomBounds.maxZ) / 2
					local bestManualIndex, bestManualScore = nil, -math.huge
					for oldIndex, oldRoom in ipairs(oldManualRooms) do
						if not usedManualRooms[oldIndex] and oldRoom.floorY and math.abs(oldRoom.floorY - floor.averageY) <= CONFIG.FLOOR_TOLERANCE * 3 then
							local old = oldRoom.bounds
							local overlapX = math.max(0, math.min(roomBounds.maxX, old.maxX) - math.max(roomBounds.minX, old.minX))
							local overlapZ = math.max(0, math.min(roomBounds.maxZ, old.maxZ) - math.max(roomBounds.minZ, old.minZ))
							local oldArea = math.max(1, (old.maxX - old.minX) * (old.maxZ - old.minZ))
							local newArea = math.max(1, width * depth)
							local overlapRatio = overlapX * overlapZ / math.min(oldArea, newArea)
							local oldCenterX = (old.minX + old.maxX) / 2
							local oldCenterZ = (old.minZ + old.maxZ) / 2
							local distance = math.sqrt((centerX - oldCenterX)^2 + (centerZ - oldCenterZ)^2)
							local score = math.max(overlapRatio, if distance <= cellSize * 2 then 0.26 - distance / (cellSize * 100) else 0)
							if score > bestManualScore then bestManualScore = score; bestManualIndex = oldIndex end
						end
					end
					if bestManualIndex and bestManualScore >= 0.25 then
						usedManualRooms[bestManualIndex] = true
						roomName = oldManualRooms[bestManualIndex].name
						manuallyNamed = true
					end
					suggestions[#suggestions + 1] = {
						id = roomId, floorId = floor.id, floorY = floor.averageY,
						name = roomName, manuallyNamed = manuallyNamed,
						suggestedName = suggestedName, category = category,
						bounds = roomBounds,
						dimensions = { x = width, z = depth },
						areaApprox = area, confidence = 0.15,
						connectionStatus = "unknown",
						note = "Região derivada de células de superfícies candidatas contíguas; não representa uma sala confirmada. Validar manualmente.",
					}
				end
			end
		end
	end
	if globalLimitHit then
		State.stats.classificationWarnings += 1
		logMessage("WARN", string.format("Classificação global limitada: %d testes e %d células ocupadas no total.", totalCellTests, totalOccupiedCells))
	elseif suggestionLimitHit then
		State.stats.classificationWarnings += 1
		logMessage("WARN", string.format("Limite de %d sugestões de ambiente atingido.", CONFIG.MAX_ROOM_SUGGESTIONS_TOTAL))
	end
	State.rooms = suggestions
	State.mapDirty = true
	if #suggestions == 0 then
		logMessage("WARN", "Classificador não encontrou regiões contíguas suficientes para sugerir ambientes.")
	else
		logMessage("INFO", string.format("Classificação geométrica: %d regiões sugeridas com confiança baixa (0,15).", #suggestions))
	end
end

------------------------------
-- SCANNER DE SUPERFÍCIES / RAYCAST
------------------------------
local function calculateWorldBounds()
	local minX, minY, minZ = math.huge, math.huge, math.huge
	local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge
	local count = 0
	for _, id in ipairs(State.geometryOrder) do
		local record = State.geometry[id]
		if record and record.type == "BasePart" and record.bounds then
			count += 1
			minX = math.min(minX, record.bounds.min.x)
			minY = math.min(minY, record.bounds.min.y)
			minZ = math.min(minZ, record.bounds.min.z)
			maxX = math.max(maxX, record.bounds.max.x)
			maxY = math.max(maxY, record.bounds.max.y)
			maxZ = math.max(maxZ, record.bounds.max.z)
		end
	end
	if count == 0 then return nil end
	return { minX = minX, minY = minY, minZ = minZ, maxX = maxX, maxY = maxY, maxZ = maxZ, partCount = count }
end

local function addSurfaceSample(position: Vector3, normal: Vector3, material, instance: Instance, gridX: number, gridZ: number, layer: number)
	local key = string.format("%.1f:%.1f:%.1f:%d", position.X, position.Y, position.Z, layer)
	local existingIndex = State.surfaceKeys[key]
	if existingIndex then
		local existing = State.surfaces[existingIndex]
		if existing then
			existing.position = vecTable(position)
			existing.normal = vecTable(normal)
			existing.material = tostring(material)
			existing.instanceName = instance.Name
			existing.instanceClass = instance.ClassName
			existing.floorLike = normal.Y >= 0.85
		end
		State.stats.duplicateSamples += 1
		return
	end
	if #State.surfaces >= CONFIG.MAX_STORED_SURFACE_SAMPLES then
		State.stats.surfaceCapacityDrops += 1
		if os.clock() - State.lastSurfaceCapacityWarn >= 5 then
			State.lastSurfaceCapacityWarn = os.clock()
			logMessage("WARN", "Limite de amostras de superfície atingido. Novos pontos não serão armazenados; aumente o limite ou limpe/exporte a sessão.")
		end
		return
	end
	local sample = {
		id = string.format("S%07d", #State.surfaces + 1),
		gridX = gridX,
		gridZ = gridZ,
		layer = layer,
		position = vecTable(position),
		normal = vecTable(normal),
		material = tostring(material),
		instanceName = instance.Name,
		instanceClass = instance.ClassName,
		floorLike = normal.Y >= 0.85,
	}
	State.surfaces[#State.surfaces + 1] = sample
	State.surfaceKeys[key] = #State.surfaces
	State.stats.samplesHit += 1
	State.mapDirty = true
	local tile = getCoverageTile(position.X, position.Z)
	tile.hits += 1
	if normal.Y >= 0.85 then tile.geometry += 0 end
end

local function performSurfaceRay(target, bounds)
	local origin = Vector3.new(target.x, bounds.maxY + 8, target.z)
	local direction = Vector3.new(0, -CONFIG.RAYCAST_DISTANCE, 0)
	local excluded = {}
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = excluded
	params.IgnoreWater = false

	local tile = getCoverageTile(target.x, target.z)
	tile.tested += 1
	State.stats.samplesTested += 1
	local gotHit = false
	for layer = 1, CONFIG.MAX_LAYERS_PER_RAY do
		params.FilterDescendantsInstances = excluded
		local ok, result = pcall(function()
			return Workspace:Raycast(origin, direction, params)
		end)
		if not ok then
			State.stats.raycastErrors += 1
			tile.failed += 1
			if os.clock() - State.lastRaycastErrorWarn >= 5 then
				State.lastRaycastErrorWarn = os.clock()
				logMessage("ERROR", "Raycast falhou (mensagens repetidas limitadas): " .. tostring(result))
			end
			break
		end
		if not result then break end
		gotHit = true
		addSurfaceSample(result.Position, result.Normal, result.Material, result.Instance, target.gx, target.gz, layer)
		excluded[#excluded + 1] = result.Instance
	end
	if not gotHit then
		State.stats.samplesMissed += 1
		tile.misses += 1
	end
	State.mapDirty = true
end

local function startSurfaceScan()
	if State.surfaceRunning then
		logMessage("WARN", "A amostragem de superfícies já está em andamento.")
		return
	end
	local bounds = calculateWorldBounds()
	if not bounds then
		logMessage("WARN", "Colete geometrias antes de iniciar a amostragem de superfícies.")
		return
	end
	local spacing = math.max(2, CONFIG.GRID_SPACING)
	local xCount = math.floor((bounds.maxX - bounds.minX) / spacing) + 1
	local zCount = math.floor((bounds.maxZ - bounds.minZ) / spacing) + 1
	local total = xCount * zCount
	local adjustmentCount = 0
	while total > CONFIG.MAX_SURFACE_SAMPLES and adjustmentCount < 32 do
		local factor = math.sqrt(total / CONFIG.MAX_SURFACE_SAMPLES) * 1.01
		spacing *= factor
		xCount = math.floor((bounds.maxX - bounds.minX) / spacing) + 1
		zCount = math.floor((bounds.maxZ - bounds.minZ) / spacing) + 1
		total = xCount * zCount
		adjustmentCount += 1
	end
	if total > CONFIG.MAX_SURFACE_SAMPLES then
		logMessage("ERROR", "Não foi possível limitar a grade de Raycast ao máximo configurado; amostragem cancelada.")
		return
	end
	local targets = {}
	for gx = 0, xCount - 1 do
		for gz = 0, zCount - 1 do
			targets[#targets + 1] = {
				x = bounds.minX + gx * spacing,
				z = bounds.minZ + gz * spacing,
				gx = gx,
				gz = gz,
			}
		end
	end
	State.surfaceTargets = targets
	State.surfaceIndex = 1
	State.surfaceTotal += #targets
	local scanGeometryRevision = State.geometryRevision
	State.surfaceSpacingUsed = spacing
	State.surfaceGeneration += 1
	local generation = State.surfaceGeneration
	State.surfaceRunning = true
	logMessage("INFO", string.format("Amostragem iniciada: %d pontos previstos, espaçamento %.1f studs, até %d camada(s) por raio.", #targets, spacing, CONFIG.MAX_LAYERS_PER_RAY))

	task.spawn(function()
		while not State.shutdown and generation == State.surfaceGeneration and State.surfaceIndex <= #targets do
			if not State.paused then
				local processedThisBatch = 0
				while processedThisBatch < CONFIG.SURFACE_BATCH_SIZE and State.surfaceIndex <= #targets and generation == State.surfaceGeneration do
					local target = targets[State.surfaceIndex]
					State.surfaceIndex += 1
					processedThisBatch += 1
					performSurfaceRay(target, bounds)
				end
				task.wait(CONFIG.SURFACE_BATCH_INTERVAL)
			else
				task.wait(0.15)
			end
		end
		if generation == State.surfaceGeneration then
			State.surfaceRunning = false
			if State.geometryRevision == scanGeometryRevision then
				State.surfaceGeometryRevision = scanGeometryRevision
			end
			logMessage("INFO", string.format("Amostragem encerrada: %d/%d células desta execução; %d hits, %d misses acumulados.", math.min(State.surfaceIndex - 1, #targets), #targets, State.stats.samplesHit, State.stats.samplesMissed))
		end
	end)
end

------------------------------
-- MARCADORES
------------------------------
local function nearestFloorId(y: number)
	local bestId = nil
	local bestDelta = math.huge
	for _, floor in ipairs(State.floors) do
		local delta = math.abs(floor.averageY - y)
		if delta < bestDelta then
			bestDelta = delta
			bestId = floor.id
		end
	end
	if bestDelta <= CONFIG.FLOOR_TOLERANCE * 3 then return bestId end
	return nil
end

local function addMarker(name: string, markerType: string, notes: string)
	local character = LocalPlayer.Character
	if not character then
		logMessage("WARN", "Personagem ainda não está disponível; marcador não foi criado.")
		return false
	end
	local ok, position = pcall(function() return character:GetPivot().Position end)
	if not ok then
		logMessage("ERROR", "Não foi possível ler a posição do personagem: " .. tostring(position))
		return false
	end
	State.nextMarkerId += 1
	local marker = {
		id = string.format("M%04d", State.nextMarkerId),
		name = string.sub(name ~= "" and name or "Marcador", 1, 64),
		type = string.sub(markerType ~= "" and markerType or "custom", 1, 32),
		position = vecTable(position),
		floorId = nearestFloorId(position.Y),
		notes = string.sub(notes or "", 1, 256),
		createdAt = os.date("!%Y-%m-%dT%H:%M:%SZ"),
	}
	State.markers[#State.markers + 1] = marker
	State.mapDirty = true
	logMessage("INFO", "Marcador adicionado: " .. marker.name)
	return true
end

------------------------------
-- COBERTURA
------------------------------
local function getCoverageSummary()
	local tested = State.stats.samplesTested
	local planned = State.surfaceTotal
	local percentage = 0
	local tileCounts = {
		observed = 0,
		partial = 0,
		geometryOnly = 0,
		unloaded = 0,
		failed = 0,
		unobserved = 0,
	}
	local knownTiles = 0
	local totalTiles = 0
	for _, tile in pairs(State.coverageTiles) do
		local categoryCounted = false
		if tile.failed > 0 then
			tileCounts.failed += 1
			categoryCounted = true
		elseif tile.unloaded > 0 then
			tileCounts.unloaded += 1
			categoryCounted = true
		elseif tile.tested > 0 and tile.hits > 0 and tile.misses > 0 then
			tileCounts.partial += 1
			categoryCounted = true
		elseif tile.tested > 0 then
			tileCounts.observed += 1
			categoryCounted = true
		elseif tile.geometry > 0 then
			tileCounts.geometryOnly += 1
			categoryCounted = true
		end
		if categoryCounted then knownTiles += 1 end
	end
	if State.coverageBounds then
		local b = State.coverageBounds
		local tileSize = CONFIG.COVERAGE_TILE_SIZE
		local width = math.floor(b.maxX / tileSize) - math.floor(b.minX / tileSize) + 1
		local depth = math.floor(b.maxZ / tileSize) - math.floor(b.minZ / tileSize) + 1
		totalTiles = math.max(0, width * depth)
		tileCounts.unobserved = math.max(0, totalTiles - knownTiles)
	end
	percentage = if totalTiles > 0 then math.clamp(knownTiles / totalTiles * 100, 0, 100) else 0
	local stale = State.geometryRevision > State.surfaceGeometryRevision
	return {
		method = "Percentual = tiles X/Z com centro de BasePart registrado ou raio executado / total de tiles do AABB conhecido. Resolução 32 studs; peças grandes contam pelo centro, Model bounds ampliam apenas o limite espacial e não contam como observação; não mede área de superfície.",
		percentage = percentage,
		upToDate = not stale,
		geometryRevision = State.geometryRevision,
		surfaceGeometryRevision = State.surfaceGeometryRevision,
		knownTiles = knownTiles,
		totalTiles = totalTiles,
		rayColumnsExecuted = tested,
		plannedRayColumns = planned,
		hitSamples = State.stats.samplesHit,
		missedCells = State.stats.samplesMissed,
		tileSize = CONFIG.COVERAGE_TILE_SIZE,
		tileCounts = tileCounts,
		warning = stale and "A geometria mudou desde a última amostragem; a cobertura de Raycast está desatualizada. Refaça a grade." or "100% significa somente que cada tile X/Z foi representado por pelo menos um centro de geometria ou recebeu raio. Não prova cobertura de todos os cômodos, superfícies ocultas ou regiões não replicadas.",
	}
end

------------------------------
-- FILA DE PROCESSAMENTO
------------------------------
local function processInstance(instance: Instance)
	local ok, err = pcall(function()
		if instance:IsA("BasePart") then
			captureBasePart(instance)
		elseif instance:IsA("Model") then
			captureModel(instance)
		end
	end)
	if not ok then
		State.stats.objectsIgnored += 1
		logMessage("ERROR", "Falha ao coletar " .. instance.ClassName .. ": " .. tostring(err))
	end
end

local function geometryWorker()
	while not State.shutdown do
		if State.active and not State.paused then
			local processed = 0
			while processed < CONFIG.GEOMETRY_BATCH_SIZE do
				local instance = popNextInstance()
				if not instance then break end
				processInstance(instance)
				processed += 1
			end
			if State.queueCount == 0 and not State.initialScanRunning and State.needsDerivedRebuild then
				rebuildFloors()
				classifyRooms()
				State.needsDerivedRebuild = false
			end
			if State.queueCount == 0 and not State.initialScanRunning and not State.surfaceRunning then
				State.active = State.autoScan
			end
			if State.autoScan and os.clock() - State.lastConsistency >= CONFIG.CONSISTENCY_INTERVAL and not State.initialScanRunning then
				State.lastConsistency = os.clock()
				scanLoadedGeometry()
			end
			task.wait(CONFIG.GEOMETRY_BATCH_INTERVAL)
		else
			task.wait(0.12)
		end
	end
end

------------------------------
-- INTERFACE: HELPERS
------------------------------
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "RatoMapScannerGui"
ScreenGui.ResetOnSpawn = false
ScreenGui.IgnoreGuiInset = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.Parent = PlayerGui

local function addCorner(instance: GuiObject, radius: number?)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, radius or 8)
	corner.Parent = instance
end

local function addStroke(instance: GuiObject, color: Color3?, transparency: number?)
	local stroke = Instance.new("UIStroke")
	stroke.Color = color or Color3.fromRGB(75, 82, 94)
	stroke.Transparency = transparency or 0.25
	stroke.Thickness = 1
	stroke.Parent = instance
end

local function makeLabel(parent: Instance, text: string, size: UDim2, position: UDim2, textSize: number?, color: Color3?)
	local label = Instance.new("TextLabel")
	label.BackgroundTransparency = 1
	label.Size = size
	label.Position = position
	label.Font = Enum.Font.Gotham
	label.Text = text
	label.TextSize = textSize or 12
	label.TextColor3 = color or CONFIG.UI_TEXT
	label.TextWrapped = true
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.TextYAlignment = Enum.TextYAlignment.Center
	label.Parent = parent
	return label
end

local function makeButton(parent: Instance, text: string, size: UDim2, position: UDim2, callback, color: Color3?)
	local button = Instance.new("TextButton")
	button.Size = size
	button.Position = position
	button.BackgroundColor3 = color or CONFIG.UI_PANEL_ALT
	button.TextColor3 = CONFIG.UI_TEXT
	button.Text = text
	button.TextSize = 11
	button.Font = Enum.Font.GothamSemibold
	button.TextWrapped = true
	button.AutoButtonColor = true
	button.Parent = parent
	addCorner(button, 7)
	button.Activated:Connect(callback)
	return button
end

local function makeTextBox(parent: Instance, placeholder: string, size: UDim2, position: UDim2, defaultText: string?)
	local box = Instance.new("TextBox")
	box.Size = size
	box.Position = position
	box.BackgroundColor3 = CONFIG.UI_BACKGROUND
	box.TextColor3 = CONFIG.UI_TEXT
	box.PlaceholderColor3 = CONFIG.UI_MUTED
	box.PlaceholderText = placeholder
	box.Text = defaultText or ""
	box.TextSize = 12
	box.Font = Enum.Font.Gotham
	box.ClearTextOnFocus = false
	box.TextXAlignment = Enum.TextXAlignment.Left
	box.TextYAlignment = Enum.TextYAlignment.Center
	box.Parent = parent
	addCorner(box, 6)
	addStroke(box, Color3.fromRGB(65, 72, 84), 0.4)
	return box
end

local Panel = Instance.new("Frame")
Panel.Name = "MainPanel"
local initialViewport = Workspace.CurrentCamera and Workspace.CurrentCamera.ViewportSize or Vector2.new(390, 800)
local mainPanelWidth = math.max(280, math.min(330, initialViewport.X - 20))
Panel.Size = UDim2.fromOffset(mainPanelWidth, 510)
Panel.Position = UDim2.new(0, 10, 0.5, -255)
Panel.BackgroundColor3 = CONFIG.UI_BACKGROUND
Panel.BorderSizePixel = 0
Panel.Parent = ScreenGui
addCorner(Panel, 11)
addStroke(Panel, Color3.fromRGB(82, 93, 108), 0.15)

local Header = Instance.new("Frame")
Header.Size = UDim2.new(1, 0, 0, 42)
Header.Active = true
Header.BackgroundColor3 = CONFIG.UI_PANEL
Header.BorderSizePixel = 0
Header.Parent = Panel
addCorner(Header, 10)
local Title = makeLabel(Header, "RatoMapScanner  v" .. CONFIG.VERSION, UDim2.new(1, -60, 1, 0), UDim2.fromOffset(13, 0), 14, CONFIG.UI_TEXT)
Title.Font = Enum.Font.GothamBold
local OpenFloatingButton
local MinimizeButton = makeButton(Header, "—", UDim2.fromOffset(34, 28), UDim2.new(1, -42, 0, 7), function()
	Panel.Visible = false
	OpenFloatingButton.Visible = true
end)
MinimizeButton.TextSize = 15

local StatsLabel = makeLabel(Panel, "Estado: parado", UDim2.new(1, -24, 0, 104), UDim2.fromOffset(12, 48), 11, CONFIG.UI_MUTED)
StatsLabel.TextYAlignment = Enum.TextYAlignment.Top

local ButtonGrid = Instance.new("ScrollingFrame")
ButtonGrid.Size = UDim2.new(1, -24, 0, 178)
ButtonGrid.Position = UDim2.fromOffset(12, 156)
ButtonGrid.BackgroundTransparency = 1
ButtonGrid.BorderSizePixel = 0
ButtonGrid.ScrollBarThickness = 4
ButtonGrid.ScrollingDirection = Enum.ScrollingDirection.Y
ButtonGrid.CanvasSize = UDim2.fromOffset(0, 285)
ButtonGrid.Parent = Panel
local GridLayout = Instance.new("UIGridLayout")
GridLayout.CellSize = UDim2.new(0.5, -5, 0, 31)
GridLayout.CellPadding = UDim2.fromOffset(8, 6)
GridLayout.SortOrder = Enum.SortOrder.LayoutOrder
GridLayout.Parent = ButtonGrid

local FooterLabel = makeLabel(Panel, "Diagnóstico: aguardando início.", UDim2.new(1, -24, 0, 92), UDim2.fromOffset(12, 342), 10, CONFIG.UI_MUTED)
FooterLabel.TextYAlignment = Enum.TextYAlignment.Top

local MessageLabel = makeLabel(Panel, "Uso autorizado no Studio / experiência própria.", UDim2.new(1, -24, 0, 38), UDim2.fromOffset(12, 442), 10, CONFIG.UI_WARNING)
MessageLabel.TextYAlignment = Enum.TextYAlignment.Top

OpenFloatingButton = makeButton(ScreenGui, "RMS", UDim2.fromOffset(48, 42), UDim2.new(0, 12, 0, 120), function()
	Panel.Visible = true
	OpenFloatingButton.Visible = false
end, CONFIG.UI_ACCENT)
OpenFloatingButton.Visible = false

-- Arraste do painel pelo cabeçalho.
do
	local dragging = false
	local dragInput = nil
	local dragStart = nil
	local startPosition = nil
	Header.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPosition = Panel.Position
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then dragging = false end
			end)
		end
	end)
	Header.InputChanged:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
			dragInput = input
		end
	end)
	table.insert(State.mainConnections, UserInputService.InputChanged:Connect(function(input)
		if dragging and dragInput and input == dragInput and dragStart and startPosition then
			local delta = input.Position - dragStart
			Panel.Position = UDim2.new(startPosition.X.Scale, startPosition.X.Offset + delta.X, startPosition.Y.Scale, startPosition.Y.Offset + delta.Y)
		end
	end))
end

------------------------------
-- JANELAS DE APOIO
------------------------------
local function makeWindow(name: string, titleText: string, width: number, height: number)
	local viewport = Workspace.CurrentCamera and Workspace.CurrentCamera.ViewportSize or Vector2.new(390, 800)
	local actualWidth = math.min(width, math.max(280, viewport.X - 20))
	local actualHeight = math.min(height, math.max(220, viewport.Y - 30))
	local frame = Instance.new("Frame")
	frame.Name = name
	frame.Size = UDim2.fromOffset(actualWidth, actualHeight)
	frame.Position = UDim2.new(0.5, -actualWidth / 2, 0.5, -actualHeight / 2)
	frame.BackgroundColor3 = CONFIG.UI_PANEL
	frame.BorderSizePixel = 0
	frame.Visible = false
	frame.Parent = ScreenGui
	addCorner(frame, 10)
	addStroke(frame, Color3.fromRGB(91, 102, 119), 0.2)
	local title = makeLabel(frame, titleText, UDim2.new(1, -50, 0, 36), UDim2.fromOffset(12, 0), 14, CONFIG.UI_TEXT)
	title.Font = Enum.Font.GothamBold
	local close = makeButton(frame, "X", UDim2.fromOffset(30, 27), UDim2.new(1, -39, 0, 5), function()
		frame.Visible = false
	end, CONFIG.UI_DANGER)
	return frame, title, close
end

local SettingsWindow = makeWindow("SettingsWindow", "Configurações", 350, 650)
local MarkerWindow = makeWindow("MarkerWindow", "Novo marcador", 330, 255)
local ExportWindow = makeWindow("ExportWindow", "Exportação JSON", 350, 430)
local ClearWindow = makeWindow("ClearWindow", "Limpar sessão?", 300, 170)
local DiagnosticsWindow = makeWindow("DiagnosticsWindow", "Diagnóstico", 360, 520)
local MapWindow = makeWindow("MapWindow", "Mapa 2D", 700, 520)
MapWindow.Size = UDim2.new(1, -20, 1, -30)
MapWindow.Position = UDim2.fromOffset(10, 15)

------------------------------
-- MAPA 2D
------------------------------
local MapToolbar = Instance.new("ScrollingFrame")
MapToolbar.Size = UDim2.new(1, -20, 0, 38)
MapToolbar.Position = UDim2.fromOffset(10, 38)
MapToolbar.BackgroundTransparency = 1
MapToolbar.BorderSizePixel = 0
MapToolbar.ScrollBarThickness = 3
MapToolbar.ScrollingDirection = Enum.ScrollingDirection.X
MapToolbar.CanvasSize = UDim2.fromOffset(800, 0)
MapToolbar.Parent = MapWindow

local MapViewport = Instance.new("Frame")
MapViewport.Size = UDim2.new(1, -20, 1, -124)
MapViewport.Active = true
MapViewport.Position = UDim2.fromOffset(10, 82)
MapViewport.BackgroundColor3 = Color3.fromRGB(16, 18, 22)
MapViewport.BorderSizePixel = 0
MapViewport.ClipsDescendants = true
MapViewport.Parent = MapWindow
addCorner(MapViewport, 7)
addStroke(MapViewport, Color3.fromRGB(65, 72, 84), 0.4)

local MapInfoLabel = makeLabel(MapWindow, "Selecione uma peça, região ou marcador.", UDim2.new(1, -20, 0, 30), UDim2.new(0, 10, 1, -35), 10, CONFIG.UI_MUTED)
local MapZoom = 1
local MapPan = Vector2.zero
local MapShowCoverage = true
local MapShowRooms = true
local MapShowGeometry = true
local MapShowSurfaces = true
local MapDrag = false
local MapDragStart = nil
local MapPanStart = nil

local function clearMapDrawings()
	for _, child in ipairs(MapViewport:GetChildren()) do
		if child:IsA("GuiObject") then child:Destroy() end
	end
end

local function getSelectedFloor()
	return State.floors[State.selectedFloorIndex]
end

local function getMapExtents()
	local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
	local count = 0
	for _, id in ipairs(State.geometryOrder) do
		local record = State.geometry[id]
		if record and record.type == "BasePart" and record.bounds then
			local selectedFloor = getSelectedFloor()
			if not selectedFloor or record.floorId == selectedFloor.id then
				minX = math.min(minX, record.bounds.min.x)
				maxX = math.max(maxX, record.bounds.max.x)
				minZ = math.min(minZ, record.bounds.min.z)
				maxZ = math.max(maxZ, record.bounds.max.z)
				count += 1
			end
		end
	end
	for _, marker in ipairs(State.markers) do
		local selectedFloor = getSelectedFloor()
		if not selectedFloor or marker.floorId == selectedFloor.id or marker.floorId == nil then
			minX = math.min(minX, marker.position.x)
			maxX = math.max(maxX, marker.position.x)
			minZ = math.min(minZ, marker.position.z)
			maxZ = math.max(maxZ, marker.position.z)
			count += 1
		end
	end
	if count == 0 then return nil end
	if maxX - minX < 1 then maxX = minX + 1 end
	if maxZ - minZ < 1 then maxZ = minZ + 1 end
	return { minX = minX, maxX = maxX, minZ = minZ, maxZ = maxZ, centerX = (minX + maxX) / 2, centerZ = (minZ + maxZ) / 2 }
end

local function mapPosition(x: number, z: number, extents, scale: number, width: number, height: number)
	local sx = width / 2 + (x - extents.centerX) * scale + MapPan.X
	local sy = height / 2 - (z - extents.centerZ) * scale + MapPan.Y
	return sx, sy
end

local function drawMapSegment(x1: number, y1: number, x2: number, y2: number, color: Color3)
	local dx, dy = x2 - x1, y2 - y1
	local length = math.sqrt(dx * dx + dy * dy)
	if length < 0.75 then return end
	local line = Instance.new("Frame")
	line.AnchorPoint = Vector2.new(0.5, 0.5)
	line.Size = UDim2.fromOffset(length, 2)
	line.Position = UDim2.fromOffset((x1 + x2) / 2, (y1 + y2) / 2)
	line.Rotation = math.deg(math.atan2(dy, dx))
	line.BackgroundColor3 = color
	line.BorderSizePixel = 0
	line.ZIndex = 4
	line.Parent = MapViewport
end

local function renderMap()
	State.mapDirty = false
	clearMapDrawings()
	local extents = getMapExtents()
	if not extents then
		MapInfoLabel.Text = "Sem geometria coletada. Inicie o scanner e explore o ambiente."
		return
	end
	local viewportSize = MapViewport.AbsoluteSize
	local viewWidth = math.max(1, viewportSize.X)
	local viewHeight = math.max(1, viewportSize.Y)
	local spanX = math.max(1, extents.maxX - extents.minX)
	local spanZ = math.max(1, extents.maxZ - extents.minZ)
	local scale = math.min(viewWidth / spanX, viewHeight / spanZ) * 0.88 * MapZoom

	-- Grade discreta de coordenadas.
	local gridStep = 32
	local function projectedLineCount(step)
		return math.ceil((extents.maxX - extents.minX) / step) + math.ceil((extents.maxZ - extents.minZ) / step) + 2
	end
	while projectedLineCount(gridStep) > CONFIG.MAX_MAP_GRID_LINES do gridStep *= 2 end
	local startX = math.floor(extents.minX / gridStep) * gridStep
	local finishX = math.ceil(extents.maxX / gridStep) * gridStep
	local startZ = math.floor(extents.minZ / gridStep) * gridStep
	local finishZ = math.ceil(extents.maxZ / gridStep) * gridStep
	local gridLines = 0
	for x = startX, finishX, gridStep do
		if gridLines >= CONFIG.MAX_MAP_GRID_LINES then break end
		if gridLines < CONFIG.MAX_MAP_GRID_LINES then
			local sx = mapPosition(x, extents.centerZ, extents, scale, viewWidth, viewHeight)
			local line = Instance.new("Frame")
			line.BackgroundColor3 = Color3.fromRGB(42, 47, 56)
			line.BorderSizePixel = 0
			line.Size = UDim2.fromOffset(1, viewHeight)
			line.Position = UDim2.fromOffset(sx, 0)
			line.Parent = MapViewport
			gridLines += 1
		end
	end
	for z = startZ, finishZ, gridStep do
		if gridLines >= CONFIG.MAX_MAP_GRID_LINES then break end
		if gridLines < CONFIG.MAX_MAP_GRID_LINES then
			local _, sy = mapPosition(extents.centerX, z, extents, scale, viewWidth, viewHeight)
			local line = Instance.new("Frame")
			line.BackgroundColor3 = Color3.fromRGB(42, 47, 56)
			line.BorderSizePixel = 0
			line.Size = UDim2.fromOffset(viewWidth, 1)
			line.Position = UDim2.fromOffset(0, sy)
			line.Parent = MapViewport
			gridLines += 1
		end
	end

	-- Cobertura: renderiza a área visível e agrega tiles quando o zoom está distante.
	if MapShowCoverage then
		local tileSize = CONFIG.COVERAGE_TILE_SIZE
		local visibleCenterX = extents.centerX - MapPan.X / math.max(scale, 1e-6)
		local visibleCenterZ = extents.centerZ + MapPan.Y / math.max(scale, 1e-6)
		local halfWorldX = viewWidth / (2 * math.max(scale, 1e-6))
		local halfWorldZ = viewHeight / (2 * math.max(scale, 1e-6))
		local minVisibleX = math.max(extents.minX, visibleCenterX - halfWorldX)
		local maxVisibleX = math.min(extents.maxX, visibleCenterX + halfWorldX)
		local minVisibleZ = math.max(extents.minZ, visibleCenterZ - halfWorldZ)
		local maxVisibleZ = math.min(extents.maxZ, visibleCenterZ + halfWorldZ)
		local gx0, gx1 = math.floor(minVisibleX / tileSize), math.floor(maxVisibleX / tileSize)
		local gz0, gz1 = math.floor(minVisibleZ / tileSize), math.floor(maxVisibleZ / tileSize)
		local visibleColumns = math.max(0, gx1 - gx0 + 1)
		local visibleRows = math.max(0, gz1 - gz0 + 1)
		local totalVisibleCells = visibleColumns * visibleRows
		local stride = math.max(1, math.ceil(math.sqrt(totalVisibleCells / CONFIG.MAX_COVERAGE_DRAW_CELLS)))
		-- A proporção de uma viewport pode ser extrema; garante o teto também em retângulos longos.
		while math.ceil(visibleColumns / stride) * math.ceil(visibleRows / stride) > CONFIG.MAX_COVERAGE_DRAW_CELLS do
			stride += 1
		end
		local buckets = {}
		for _, tile in pairs(State.coverageTiles) do
			if tile.x >= gx0 and tile.x <= gx1 and tile.z >= gz0 and tile.z <= gz1 then
				local bucketX = math.floor(tile.x / stride) * stride
				local bucketZ = math.floor(tile.z / stride) * stride
				local key = tostring(bucketX) .. ":" .. tostring(bucketZ)
				local bucket = buckets[key]
				if not bucket then
					bucket = { failed = 0, unloaded = 0, tested = 0, hits = 0, misses = 0, geometry = 0 }
					buckets[key] = bucket
				end
				bucket.failed += tile.failed
				bucket.unloaded += tile.unloaded
				bucket.tested += tile.tested
				bucket.hits += tile.hits
				bucket.misses += tile.misses
				bucket.geometry += tile.geometry
			end
		end
		local drawnCells = 0
		local drawTileSize = tileSize * stride
		local startGX = math.floor(gx0 / stride) * stride
		local startGZ = math.floor(gz0 / stride) * stride
		for gx = startGX, gx1, stride do
			if drawnCells >= CONFIG.MAX_COVERAGE_DRAW_CELLS then break end
			for gz = startGZ, gz1, stride do
				if drawnCells >= CONFIG.MAX_COVERAGE_DRAW_CELLS then break end
				drawnCells += 1
				local x0, z0 = gx * tileSize, gz * tileSize
				local cx, cy = mapPosition(x0 + drawTileSize / 2, z0 + drawTileSize / 2, extents, scale, viewWidth, viewHeight)
				local key = tostring(gx) .. ":" .. tostring(gz)
				local tile = buckets[key]
				local color = Color3.fromRGB(75, 80, 89)
				local alpha = 0.90
				if tile then
					if tile.failed > 0 then color = CONFIG.UI_DANGER; alpha = 0.58
					elseif tile.unloaded > 0 then color = CONFIG.UI_WARNING; alpha = 0.62
					elseif tile.tested > 0 and tile.hits > 0 and tile.misses > 0 then color = Color3.fromRGB(178, 157, 98); alpha = 0.62
					elseif tile.tested > 0 then color = CONFIG.UI_SUCCESS; alpha = 0.70
					elseif tile.geometry > 0 then color = Color3.fromRGB(100, 125, 153); alpha = 0.72
				end
				local cell = Instance.new("Frame")
				cell.BackgroundColor3 = color
				cell.BackgroundTransparency = alpha
				cell.BorderSizePixel = 0
				cell.Size = UDim2.fromOffset(math.max(2, drawTileSize * scale), math.max(2, drawTileSize * scale))
				cell.Position = UDim2.fromOffset(cx - drawTileSize * scale / 2, cy - drawTileSize * scale / 2)
				cell.Parent = MapViewport
			end
		end
	end

	local selectedFloor = getSelectedFloor()
	local drawn = 0
	local surfaceDrawn = 0
	if MapShowGeometry then
		for _, id in ipairs(State.geometryOrder) do
			if drawn >= CONFIG.MAX_MAP_PRIMITIVES then break end
			local record = State.geometry[id]
			if record and record.type == "BasePart" and record.bounds then
				if not selectedFloor or record.floorId == selectedFloor.id then
					local b = record.bounds
					local centerX = (b.min.x + b.max.x) / 2
					local centerZ = (b.min.z + b.max.z) / 2
					local sx, sy = mapPosition(centerX, centerZ, extents, scale, viewWidth, viewHeight)
					local partWidth = math.max(2, (b.max.x - b.min.x) * scale)
					local partHeight = math.max(2, (b.max.z - b.min.z) * scale)
					if sx + partWidth / 2 >= 0 and sx - partWidth / 2 <= viewWidth and sy + partHeight / 2 >= 0 and sy - partHeight / 2 <= viewHeight then
						local outlineColor = if record.status == "loaded" then Color3.fromRGB(154, 185, 211) else CONFIG.UI_WARNING
						if record.floorCandidate then outlineColor = Color3.fromRGB(104, 170, 132)
						elseif record.wallCandidate then outlineColor = Color3.fromRGB(170, 180, 195) end
						local button = Instance.new("TextButton")
						button.Text = ""
						button.BorderSizePixel = 0
						button.BackgroundColor3 = outlineColor
						button.BackgroundTransparency = if record.status == "loaded" then 0.88 else 0.94
						button.Size = UDim2.fromOffset(math.clamp(partWidth, 2, 180), math.clamp(partHeight, 2, 180))
						button.Position = UDim2.fromOffset(sx - button.Size.X.Offset / 2, sy - button.Size.Y.Offset / 2)
						button.ZIndex = 2
						button.Parent = MapViewport
						local footprint = projectedConvexHull(record.corners)
						if #footprint >= 3 then
							for pointIndex, point in ipairs(footprint) do
								local nextPoint = footprint[pointIndex % #footprint + 1]
								local ax, ay = mapPosition(point.x, point.z, extents, scale, viewWidth, viewHeight)
								local bx, by = mapPosition(nextPoint.x, nextPoint.z, extents, scale, viewWidth, viewHeight)
								if (ax >= -8 and ax <= viewWidth + 8 and ay >= -8 and ay <= viewHeight + 8)
									or (bx >= -8 and bx <= viewWidth + 8 and by >= -8 and by <= viewHeight + 8) then
									drawMapSegment(ax, ay, bx, by, outlineColor)
								end
							end
						end
						button.Activated:Connect(function()
							State.selectedGeometryId = id
							MapInfoLabel.Text = string.format("%s | %s | Pos (%0.1f, %0.1f, %0.1f) | Tam. (%0.1f, %0.1f, %0.1f) | %s",
								record.name or "?", record.className or "?",
								record.position.x, record.position.y, record.position.z,
								record.localSize.x, record.localSize.y, record.localSize.z,
								record.status or "?")
						end)
						drawn += 1
					end
				end
			end
		end
	end

	if MapShowSurfaces then
		local surfaceStride = math.max(1, math.ceil(#State.surfaces / 600))
		for index = 1, #State.surfaces, surfaceStride do
			local sample = State.surfaces[index]
			local nearSelectedFloor = not selectedFloor or math.abs(sample.position.y - selectedFloor.averageY) <= CONFIG.FLOOR_TOLERANCE * 3
			if nearSelectedFloor then
				local sx, sy = mapPosition(sample.position.x, sample.position.z, extents, scale, viewWidth, viewHeight)
				if sx >= -8 and sx <= viewWidth + 8 and sy >= -8 and sy <= viewHeight + 8 then
					local dot = Instance.new("TextButton")
					dot.Text = ""
					dot.Size = UDim2.fromOffset(6, 6)
					dot.Position = UDim2.fromOffset(sx - 3, sy - 3)
					dot.BackgroundColor3 = if sample.floorLike then CONFIG.UI_SUCCESS else CONFIG.UI_ACCENT
					dot.BorderSizePixel = 0
					dot.ZIndex = 6
					dot.Parent = MapViewport
					addCorner(dot, 3)
					dot.Activated:Connect(function()
						MapInfoLabel.Text = string.format("Amostra %s | Pos X %.1f / Y %.1f / Z %.1f | Normal (%.2f, %.2f, %.2f) | %s | camada %d",
							sample.id, sample.position.x, sample.position.y, sample.position.z,
							sample.normal.x, sample.normal.y, sample.normal.z, sample.material, sample.layer)
					end)
					surfaceDrawn += 1
				end
			end
		end
	end

	local roomDrawn = 0
	if MapShowRooms then
		for _, room in ipairs(State.rooms) do
			if roomDrawn >= 150 then break end
			if not selectedFloor or room.floorId == selectedFloor.id then
				local cx = (room.bounds.minX + room.bounds.maxX) / 2
				local cz = (room.bounds.minZ + room.bounds.maxZ) / 2
				local sx, sy = mapPosition(cx, cz, extents, scale, viewWidth, viewHeight)
				if sx >= -80 and sx <= viewWidth + 80 and sy >= -30 and sy <= viewHeight + 30 then
					local label = Instance.new("TextButton")
					label.Text = room.name .. " · baixa confiança"
					label.TextSize = 9
					label.Font = Enum.Font.GothamSemibold
					label.TextColor3 = CONFIG.UI_TEXT
					label.BackgroundColor3 = Color3.fromRGB(42, 47, 58)
					label.BackgroundTransparency = 0.18
					label.Size = UDim2.fromOffset(130, 22)
					label.Position = UDim2.fromOffset(sx - 65, sy - 11)
					label.ZIndex = 5
					label.Parent = MapViewport
					label.Activated:Connect(function()
						State.selectedRoomId = room.id
						MapInfoLabel.Text = string.format("%s | %s | %0.1f × %0.1f studs | Confiança %0.2f | conexões desconhecidas", room.name, room.floorId, room.dimensions.x, room.dimensions.z, room.confidence)
					end)
					roomDrawn += 1
				end
			end
		end
	end

	local markerDrawn = 0
	for _, marker in ipairs(State.markers) do
		if markerDrawn >= 200 then break end
		if not selectedFloor or marker.floorId == selectedFloor.id or marker.floorId == nil then
			local sx, sy = mapPosition(marker.position.x, marker.position.z, extents, scale, viewWidth, viewHeight)
			local mark = Instance.new("TextButton")
			mark.Text = "◆"
			mark.TextSize = 15
			mark.TextColor3 = CONFIG.UI_WARNING
			mark.BackgroundTransparency = 1
			mark.Size = UDim2.fromOffset(24, 24)
			mark.Position = UDim2.fromOffset(sx - 12, sy - 12)
			mark.ZIndex = 7
			mark.Parent = MapViewport
			mark.Activated:Connect(function()
				MapInfoLabel.Text = string.format("Marcador: %s | %s | X %.1f / Y %.1f / Z %.1f", marker.name, marker.type, marker.position.x, marker.position.y, marker.position.z)
			end)
			markerDrawn += 1
		end
	end

	local floorText = selectedFloor and string.format("%s · Y médio %.1f · %d superfícies", selectedFloor.id, selectedFloor.averageY, selectedFloor.surfaceCount) or "Todos os andares / sem agrupamento"
	MapInfoLabel.Text = floorText .. string.format(" | Peças: %d/%d | Amostras: %d | Salas: %d | Marcadores: %d", drawn, CONFIG.MAX_MAP_PRIMITIVES, surfaceDrawn, roomDrawn, markerDrawn)
end

local function addMapToolbarButton(text, x, callback, width)
	return makeButton(MapToolbar, text, UDim2.fromOffset(width or 72, 28), UDim2.fromOffset(x, 4), callback)
end

addMapToolbarButton("−", 0, function() MapZoom = math.max(0.25, MapZoom / 1.25); renderMap() end, 34)
addMapToolbarButton("+", 38, function() MapZoom = math.min(8, MapZoom * 1.25); renderMap() end, 34)
addMapToolbarButton("Centralizar", 76, function() MapZoom = 1; MapPan = Vector2.zero; renderMap() end, 82)
addMapToolbarButton("Andar ‹", 164, function()
	State.selectedFloorIndex = math.max(1, State.selectedFloorIndex - 1)
	renderMap()
end, 68)
addMapToolbarButton("Andar ›", 236, function()
	State.selectedFloorIndex = math.min(math.max(1, #State.floors), State.selectedFloorIndex + 1)
	renderMap()
end, 68)
addMapToolbarButton("Geometria", 308, function()
	MapShowGeometry = not MapShowGeometry
	renderMap()
end, 76)
addMapToolbarButton("Cobertura", 388, function()
	MapShowCoverage = not MapShowCoverage
	renderMap()
end, 76)
addMapToolbarButton("Salas", 468, function()
	MapShowRooms = not MapShowRooms
	renderMap()
end, 58)
addMapToolbarButton("Amostras", 720, function()
	MapShowSurfaces = not MapShowSurfaces
	renderMap()
end, 72)
local RoomRenameBox = makeTextBox(MapToolbar, "Nome manual", UDim2.fromOffset(104, 27), UDim2.fromOffset(532, 4))
local RenameRoomButton = makeButton(MapToolbar, "Renomear", UDim2.fromOffset(70, 27), UDim2.fromOffset(642, 4), function()
	if not State.selectedRoomId then
		MapInfoLabel.Text = "Toque em uma região sugerida antes de renomear."
		return
	end
	for _, room in ipairs(State.rooms) do
		if room.id == State.selectedRoomId then
			if RoomRenameBox.Text ~= "" then
				room.name = RoomRenameBox.Text
				room.manuallyNamed = true
				State.mapDirty = true
				MapInfoLabel.Text = "Região renomeada manualmente: " .. room.name
			end
			break
		end
	end
end, CONFIG.UI_SUCCESS)

MapViewport.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		MapDrag = true
		MapDragStart = input.Position
		MapPanStart = MapPan
		input.Changed:Connect(function()
			if input.UserInputState == Enum.UserInputState.End then MapDrag = false end
		end)
	end
end)
table.insert(State.mainConnections, UserInputService.InputChanged:Connect(function(input)
	if MapDrag and MapDragStart and MapPanStart and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
		local delta = input.Position - MapDragStart
		MapPan = MapPanStart + Vector2.new(delta.X, delta.Y)
		State.mapDirty = true
	end
end))

------------------------------
-- JANELA DE CONFIGURAÇÕES
------------------------------
local settingFields = {}
local settings = {
	{ key = "GRID_SPACING", label = "Espaçamento da grade (studs)" },
	{ key = "RAYCAST_DISTANCE", label = "Distância do Raycast" },
	{ key = "GEOMETRY_BATCH_SIZE", label = "Objetos por lote" },
	{ key = "GEOMETRY_BATCH_INTERVAL", label = "Intervalo do lote (s)" },
	{ key = "SURFACE_BATCH_SIZE", label = "Raycasts por lote" },
	{ key = "SURFACE_BATCH_INTERVAL", label = "Intervalo dos Raycasts (s)" },
	{ key = "FLOOR_TOLERANCE", label = "Tolerância entre andares" },
	{ key = "ROOM_CELL_SIZE", label = "Célula das regiões (studs)" },
	{ key = "MIN_FLOOR_SURFACE_AREA", label = "Área mínima de piso" },
	{ key = "MAX_SURFACE_SAMPLES", label = "Máximo de amostras por grade" },
	{ key = "MAX_LAYERS_PER_RAY", label = "Camadas por raio" },
	{ key = "MAX_QUEUE", label = "Capacidade da fila" },
	{ key = "MAX_GEOMETRY_RECORDS", label = "Limite de geometrias" },
	{ key = "MAX_STORED_SURFACE_SAMPLES", label = "Limite de amostras guardadas" },
	{ key = "MAX_MAP_PRIMITIVES", label = "Limite visual do mapa" },
}
local SettingsScroll = Instance.new("ScrollingFrame")
SettingsScroll.Size = UDim2.new(1, -24, 1, -100)
SettingsScroll.Position = UDim2.fromOffset(12, 42)
SettingsScroll.BackgroundTransparency = 1
SettingsScroll.BorderSizePixel = 0
SettingsScroll.ScrollBarThickness = 4
SettingsScroll.CanvasSize = UDim2.fromOffset(0, #settings * 38)
SettingsScroll.Parent = SettingsWindow
for index, setting in ipairs(settings) do
	local y = (index - 1) * 38
	makeLabel(SettingsScroll, setting.label, UDim2.new(0.58, -6, 0, 30), UDim2.fromOffset(0, y), 9, CONFIG.UI_MUTED)
	local box = makeTextBox(SettingsScroll, setting.label, UDim2.new(0.42, -2, 0, 28), UDim2.new(0.58, 6, 0, y + 1))
	box.Text = tostring(CONFIG[setting.key])
	settingFields[setting.key] = box
end
local ApplySettingsButton = makeButton(SettingsWindow, "Aplicar configurações", UDim2.fromOffset(160, 32), UDim2.new(0, 12, 1, -43), function()
	local invalidCount = 0
	for _, setting in ipairs(settings) do
		local value = tonumber(settingFields[setting.key].Text)
		if value and value == value and value > 0 and value < math.huge then
			if setting.key == "GRID_SPACING" then CONFIG.GRID_SPACING = math.clamp(value, 2, 100)
			elseif setting.key == "RAYCAST_DISTANCE" then CONFIG.RAYCAST_DISTANCE = math.clamp(value, 10, 15000)
			elseif setting.key == "GEOMETRY_BATCH_SIZE" then CONFIG.GEOMETRY_BATCH_SIZE = math.floor(math.clamp(value, 10, 1000))
			elseif setting.key == "GEOMETRY_BATCH_INTERVAL" then CONFIG.GEOMETRY_BATCH_INTERVAL = math.clamp(value, 0.01, 2)
			elseif setting.key == "SURFACE_BATCH_SIZE" then CONFIG.SURFACE_BATCH_SIZE = math.floor(math.clamp(value, 1, 200))
			elseif setting.key == "SURFACE_BATCH_INTERVAL" then CONFIG.SURFACE_BATCH_INTERVAL = math.clamp(value, 0.01, 2)
			elseif setting.key == "FLOOR_TOLERANCE" then CONFIG.FLOOR_TOLERANCE = math.clamp(value, 0.5, 30)
			elseif setting.key == "ROOM_CELL_SIZE" then CONFIG.ROOM_CELL_SIZE = math.floor(math.clamp(value, 4, 40))
			elseif setting.key == "MIN_FLOOR_SURFACE_AREA" then CONFIG.MIN_FLOOR_SURFACE_AREA = math.clamp(value, 4, 500)
			elseif setting.key == "MAX_SURFACE_SAMPLES" then CONFIG.MAX_SURFACE_SAMPLES = math.floor(math.clamp(value, 100, 30000))
			elseif setting.key == "MAX_LAYERS_PER_RAY" then CONFIG.MAX_LAYERS_PER_RAY = math.floor(math.clamp(value, 1, 8))
			elseif setting.key == "MAX_QUEUE" then CONFIG.MAX_QUEUE = math.floor(math.clamp(value, 1000, 100000))
			elseif setting.key == "MAX_GEOMETRY_RECORDS" then CONFIG.MAX_GEOMETRY_RECORDS = math.floor(math.clamp(value, 1000, 150000))
			elseif setting.key == "MAX_STORED_SURFACE_SAMPLES" then CONFIG.MAX_STORED_SURFACE_SAMPLES = math.floor(math.clamp(value, 1000, 100000))
			elseif setting.key == "MAX_MAP_PRIMITIVES" then CONFIG.MAX_MAP_PRIMITIVES = math.floor(math.clamp(value, 100, 3000))
			end
		else
			invalidCount += 1
		end
	end
	for _, setting in ipairs(settings) do settingFields[setting.key].Text = tostring(CONFIG[setting.key]) end
	if State.queueCount == 0 then
		rebuildFloors()
		classifyRooms()
	else
		State.needsDerivedRebuild = true
	end
	State.mapDirty = true
	logMessage(invalidCount > 0 and "WARN" or "INFO", string.format("Configurações aplicadas. %d campo(s) inválido(s) mantiveram o valor anterior.", invalidCount))
	SettingsWindow.Visible = false
end, CONFIG.UI_SUCCESS)

-- Painel de diagnóstico: eventos recentes e contadores reais da sessão.
local DiagnosticsSummary = makeLabel(DiagnosticsWindow, "Resumo da sessão", UDim2.new(1, -24, 0, 62), UDim2.fromOffset(12, 42), 10, CONFIG.UI_MUTED)
DiagnosticsSummary.TextYAlignment = Enum.TextYAlignment.Top
local DiagnosticsLogBox = makeTextBox(DiagnosticsWindow, "Eventos do scanner", UDim2.new(1, -24, 1, -150), UDim2.fromOffset(12, 108))
DiagnosticsLogBox.MultiLine = true
DiagnosticsLogBox.TextWrapped = true
DiagnosticsLogBox.TextXAlignment = Enum.TextXAlignment.Left
DiagnosticsLogBox.TextYAlignment = Enum.TextYAlignment.Top
DiagnosticsLogBox.TextSize = 10
DiagnosticsLogBox.TextEditable = false
local function refreshDiagnosticsWindow()
	DiagnosticsSummary.Text = string.format(
		"Geometrias: %d | Processadas: %d | Fila máxima: %d/%d\nOverflow: %d | Descarregadas: %d | Reconciliadas: %d\nRaycast errors: %d | Amostras duplicadas: %d | JSON errors: %d\nClassificação limitada: %d | Fingerprints ambíguos: %d\nAutotestes locais: executados na inicialização; Studio/partida real: não verificados",
		#State.geometryOrder, State.stats.objectsProcessed, State.stats.queueHighWater, CONFIG.MAX_QUEUE,
		State.stats.queueOverflows, State.stats.objectsUnloaded, State.stats.objectsReconciled,
		State.stats.raycastErrors, State.stats.duplicateSamples, State.stats.serializationErrors,
		State.stats.classificationWarnings, State.stats.fingerprintAmbiguities
	)
	local lines = {}
	local firstIndex = math.min(#State.log, 45)
	for index = firstIndex, 1, -1 do
		local entry = State.log[index]
		lines[#lines + 1] = string.format("[%s] %s\n%s", entry.time, entry.level, entry.message)
	end
	DiagnosticsLogBox.Text = #lines > 0 and table.concat(lines, "\n\n") or "Nenhum evento registrado."
end
makeButton(DiagnosticsWindow, "Atualizar", UDim2.fromOffset(110, 30), UDim2.fromOffset(12, 76), refreshDiagnosticsWindow)

------------------------------
-- JANELA DE MARCADORES
------------------------------
local MarkerNameBox = makeTextBox(MarkerWindow, "Nome (ex.: Convés superior)", UDim2.new(1, -24, 0, 32), UDim2.fromOffset(12, 48))
local MarkerTypeBox = makeTextBox(MarkerWindow, "Tipo (ex.: entrada, escada, saída)", UDim2.new(1, -24, 0, 32), UDim2.fromOffset(12, 88))
local MarkerNotesBox = makeTextBox(MarkerWindow, "Observações", UDim2.new(1, -24, 0, 54), UDim2.fromOffset(12, 128))
MarkerNotesBox.TextYAlignment = Enum.TextYAlignment.Top
makeButton(MarkerWindow, "Salvar posição atual", UDim2.new(1, -24, 0, 34), UDim2.fromOffset(12, 194), function()
	if addMarker(MarkerNameBox.Text, MarkerTypeBox.Text, MarkerNotesBox.Text) then
		MarkerWindow.Visible = false
		MarkerNameBox.Text = ""
		MarkerTypeBox.Text = ""
		MarkerNotesBox.Text = ""
		renderMap()
	end
end, CONFIG.UI_SUCCESS)

------------------------------
-- EXPORTAÇÃO EM PARTES
------------------------------
local ExportFileList = Instance.new("ScrollingFrame")
ExportFileList.Size = UDim2.new(1, -24, 0, 135)
ExportFileList.Position = UDim2.fromOffset(12, 44)
ExportFileList.BackgroundColor3 = CONFIG.UI_BACKGROUND
ExportFileList.BorderSizePixel = 0
ExportFileList.ScrollBarThickness = 5
ExportFileList.CanvasSize = UDim2.fromOffset(0, 0)
ExportFileList.Parent = ExportWindow
addCorner(ExportFileList, 6)
local ExportTextBox = makeTextBox(ExportWindow, "Selecione uma parte da lista para visualizar o JSON", UDim2.new(1, -24, 0, 195), UDim2.fromOffset(12, 190))
ExportTextBox.TextWrapped = false
ExportTextBox.TextXAlignment = Enum.TextXAlignment.Left
ExportTextBox.TextYAlignment = Enum.TextYAlignment.Top
ExportTextBox.MultiLine = true
ExportTextBox.TextSize = 10
local ExportHelp = makeLabel(ExportWindow, "Toque em um arquivo para exibir o conteúdo. O texto pode ser selecionado e copiado pelo próprio dispositivo.", UDim2.new(1, -24, 0, 35), UDim2.fromOffset(12, 390), 9, CONFIG.UI_MUTED)
ExportHelp.TextYAlignment = Enum.TextYAlignment.Top

local function splitRecordArray(records, recordKey: string, prefix: string)
	local chunks = {}
	local current = {}
	local function testChunk(candidate, index)
		local wrapper = { partIndex = index, partCount = 9999 }
		wrapper[recordKey] = jsonArray(candidate)
		local ok, text = jsonEncodeSafe(wrapper)
		return ok and #text <= CONFIG.MAX_EXPORT_CHARS, #text
	end
	for _, record in ipairs(records) do
		current[#current + 1] = record
		local fits = testChunk(current, #chunks + 1)
		if not fits and #current > 1 then
			local last = table.remove(current)
			chunks[#chunks + 1] = current
			current = { last }
		elseif not fits and #current == 1 then
			logMessage("WARN", "Um registro individual excede o limite visual sugerido; será mantido inteiro em sua própria parte.")
			chunks[#chunks + 1] = current
			current = {}
		end
	end
	if #current > 0 or #chunks == 0 then chunks[#chunks + 1] = current end
	local partCount = #chunks
	local result = {}
	for index, chunk in ipairs(chunks) do
		local wrapper = {
			project = CONFIG.PROJECT_NAME,
				version = CONFIG.VERSION,
				partIndex = index,
				partCount = partCount,
			}
		wrapper[recordKey] = jsonArray(chunk)
		local ok, text = jsonEncodeSafe(wrapper)
		if ok then
			result[#result + 1] = {
				name = string.format("%s_%03d.json", prefix, index),
				content = text,
			}
		end
	end
	return result
end

local function getGeometryExportRecords()
	local records = {}
	for _, id in ipairs(State.geometryOrder) do
		local record = State.geometry[id]
		if record then
			local copy = {}
			for key, value in pairs(record) do
				if key ~= "fingerprint" then copy[key] = value end
			end
			records[#records + 1] = copy
		end
	end
	return records
end

local function generateExport()
	local files = {}
	local geometryFiles = splitRecordArray(getGeometryExportRecords(), "geometry", "geometry")
	local surfaceFiles = splitRecordArray(State.surfaces, "surfaces", "surfaces")
	for _, file in ipairs(geometryFiles) do files[#files + 1] = file end
	for _, file in ipairs(surfaceFiles) do files[#files + 1] = file end

	local floorsExport = {}
	for _, floor in ipairs(State.floors) do
		floorsExport[#floorsExport + 1] = {
			id = floor.id,
			averageY = floor.averageY,
			minY = floor.minY,
			maxY = floor.maxY,
			dimensions = floor.dimensions,
			areaApprox = floor.areaApprox,
			surfaceCount = floor.surfaceCount,
			recordIds = jsonArray(floor.recordIds),
			confidence = floor.confidence,
		}
	end
	local okFloors, floorsText = jsonEncodeSafe({ floors = jsonArray(floorsExport), tolerance = CONFIG.FLOOR_TOLERANCE })
	if okFloors then files[#files + 1] = { name = "floors.json", content = floorsText } end

	local okMarkers, markersText = jsonEncodeSafe({ markers = jsonArray(State.markers) })
	if okMarkers then files[#files + 1] = { name = "markers.json", content = markersText } end

	local coverage = getCoverageSummary()
	local okCoverage, coverageText = jsonEncodeSafe(coverage)
	if okCoverage then files[#files + 1] = { name = "coverage.json", content = coverageText } end

	local diagnosticsExport = {
		stats = State.stats,
		log = jsonArray(State.log),
		queuePending = State.queueCount,
		queueCapacity = CONFIG.MAX_QUEUE,
		processed = State.processedCount,
		objects = #State.geometryOrder,
		rooms = jsonArray(State.rooms),
		connectionsStatus = "unknown_not_inferred",
		configuration = {
			gridSpacing = CONFIG.GRID_SPACING,
			rayDistance = CONFIG.RAYCAST_DISTANCE,
			geometryBatchSize = CONFIG.GEOMETRY_BATCH_SIZE,
			geometryBatchInterval = CONFIG.GEOMETRY_BATCH_INTERVAL,
			surfaceBatchSize = CONFIG.SURFACE_BATCH_SIZE,
			surfaceBatchInterval = CONFIG.SURFACE_BATCH_INTERVAL,
			floorTolerance = CONFIG.FLOOR_TOLERANCE,
			roomCellSize = CONFIG.ROOM_CELL_SIZE,
			maxRoomCellTestsPerFloor = CONFIG.MAX_ROOM_CELL_TESTS_PER_FLOOR,
			maxRoomCellTestsTotal = CONFIG.MAX_ROOM_CELL_TESTS_TOTAL,
			maxRoomCellsTotal = CONFIG.MAX_ROOM_CELLS_TOTAL,
			maxRoomSuggestionsTotal = CONFIG.MAX_ROOM_SUGGESTIONS_TOTAL,
			maxQueue = CONFIG.MAX_QUEUE,
			maxGeometryRecords = CONFIG.MAX_GEOMETRY_RECORDS,
			maxStoredSurfaceSamples = CONFIG.MAX_STORED_SURFACE_SAMPLES,
			maxMapPrimitives = CONFIG.MAX_MAP_PRIMITIVES,
			maxExportChars = CONFIG.MAX_EXPORT_CHARS,
		},
	}
	local okDiag, diagText = jsonEncodeSafe(diagnosticsExport)
	if okDiag then files[#files + 1] = { name = "diagnostics.json", content = diagText } end

	local bounds = calculateWorldBounds()
	local manifest = {
		project = CONFIG.PROJECT_NAME,
		scannerVersion = CONFIG.VERSION,
		schemaVersion = CONFIG.SCHEMA_VERSION,
		collectionMode = "client_visible_workspace_only",
		coordinateSystem = "Roblox world studs: X/Z plan coordinates, Y elevation",
		collectedAt = os.date("!%Y-%m-%dT%H:%M:%SZ"),
		placeId = game.PlaceId,
		creatorId = game.CreatorId,
		bounds = bounds and {
			min = { x = bounds.minX, y = bounds.minY, z = bounds.minZ },
			max = { x = bounds.maxX, y = bounds.maxY, z = bounds.maxZ },
		} or nil,
		objectCount = #State.geometryOrder,
		surfaceCount = #State.surfaces,
		floorCount = #State.floors,
		markerCount = #State.markers,
		roomSuggestionCount = #State.rooms,
		coverage = coverage,
		geometryParts = #geometryFiles,
		surfaceParts = #surfaceFiles,
		files = jsonArray({}),
	}
	for _, file in ipairs(files) do manifest.files[#manifest.files + 1] = file.name end
	local okManifest, manifestText = jsonEncodeSafe(manifest)
	if okManifest then table.insert(files, 1, { name = "manifest.json", content = manifestText }) end
	State.exportFiles = files
	logMessage("INFO", string.format("Exportação preparada: %d partes JSON. Nenhum arquivo foi gravado automaticamente.", #files))
end

local function showExportFile(file)
	ExportTextBox.Text = file.content
	ExportTextBox.CursorPosition = 1
	ExportTextBox.SelectionStart = 1
end

local function refreshExportWindow()
	for _, child in ipairs(ExportFileList:GetChildren()) do
		if child:IsA("GuiObject") or child:IsA("UIListLayout") then child:Destroy() end
	end
	local layout = Instance.new("UIListLayout")
	layout.Padding = UDim.new(0, 4)
	layout.Parent = ExportFileList
	for index, file in ipairs(State.exportFiles) do
		local button = makeButton(ExportFileList, file.name .. "  ·  " .. tostring(#file.content) .. " chars", UDim2.new(1, -8, 0, 26), UDim2.fromOffset(4, 0), function()
			showExportFile(file)
		end)
		button.LayoutOrder = index
	end
	ExportFileList.CanvasSize = UDim2.fromOffset(0, #State.exportFiles * 30)
	if State.exportFiles[1] then showExportFile(State.exportFiles[1]) end
end

------------------------------
-- CONFIRMAÇÃO DE LIMPEZA
------------------------------
makeLabel(ClearWindow, "Isso remove os dados desta sessão, incluindo geometrias, amostras e marcadores. Não altera o mapa do jogo.", UDim2.new(1, -24, 0, 68), UDim2.fromOffset(12, 42), 11, CONFIG.UI_MUTED)

local function clearSession()
	setAutoScan(false)
	State.active = false
	State.paused = false
	State.initialScanDone = false
	State.indexGeneration += 1
	State.initialScanRunning = false
	State.surfaceGeneration += 1
	State.surfaceRunning = false
	State.surfaceTargets = {}
	State.surfaceIndex = 1
	State.surfaceTotal = 0
	State.queueHigh = {}
	State.queueNormal = {}
	State.highHead = 1
	State.normalHead = 1
	State.queueCount = 0
	table.clear(State.queuedByInstance)
	table.clear(State.instanceToRecord)
	table.clear(State.geometry)
	table.clear(State.geometryOrder)
	table.clear(State.fingerprints)
	table.clear(State.floors)
	table.clear(State.rooms)
	table.clear(State.markers)
	table.clear(State.surfaces)
	table.clear(State.surfaceKeys)
	table.clear(State.coverageTiles)
	State.coverageBounds = nil
	State.nextGeometryId = 0
	State.nextMarkerId = 0
	State.selectedFloorIndex = 1
	State.selectedGeometryId = nil
	State.selectedRoomId = nil
	State.processedCount = 0
	State.queuedTotal = 0
	State.needsDerivedRebuild = false
	State.geometryRevision = 0
	State.surfaceGeometryRevision = 0
	State.lastRaycastErrorWarn = 0
	State.lastConsistency = os.clock()
	State.startedAt = nil
	State.exportFiles = {}
	for key in pairs(State.stats) do State.stats[key] = 0 end
	table.clear(State.log)
	logMessage("INFO", "Sessão limpa pelo usuário.")
	ClearWindow.Visible = false
	renderMap()
end

makeButton(ClearWindow, "Cancelar", UDim2.fromOffset(120, 32), UDim2.fromOffset(12, 126), function()
	ClearWindow.Visible = false
end)
makeButton(ClearWindow, "Limpar tudo", UDim2.fromOffset(120, 32), UDim2.new(1, -132, 0, 126), clearSession, CONFIG.UI_DANGER)

------------------------------
-- BOTÕES PRINCIPAIS
------------------------------
local function addMainButton(text: string, callback, color: Color3?)
	local button = makeButton(ButtonGrid, text, UDim2.new(0.5, -5, 0, 31), UDim2.fromOffset(0, 0), callback, color)
	return button
end

addMainButton("INICIAR SCANNER", function()
	State.active = true
	State.paused = false
	State.startedAt = State.startedAt or os.clock()
	if not State.initialScanRunning then scanLoadedGeometry() end
	logMessage("INFO", "Scanner iniciado.")
end, CONFIG.UI_SUCCESS)

addMainButton("PAUSAR / RETOMAR", function()
	State.paused = not State.paused
	logMessage("INFO", State.paused and "Scanner pausado." or "Scanner retomado.")
end, CONFIG.UI_WARNING)

addMainButton("ESCANEAR GEOMETRIA", function()
	State.active = true
	State.paused = false
	scanLoadedGeometry()
end)

addMainButton("AUTO SCAN: LIGAR/DESLIGAR", function()
	setAutoScan(not State.autoScan)
	if State.autoScan then State.active = true end
end, CONFIG.UI_ACCENT)

addMainButton("AMOSTRAR SUPERFÍCIES", startSurfaceScan)

addMainButton("ABRIR MAPA 2D", function()
	rebuildFloors()
	classifyRooms()
	MapWindow.Visible = true
	Panel.Visible = false
	OpenFloatingButton.Visible = true
	State.mapDirty = true
	renderMap()
end, CONFIG.UI_ACCENT)

addMainButton("ADICIONAR MARCADOR", function()
	MarkerWindow.Visible = true
end)

addMainButton("EXPORTAR JSON", function()
	generateExport()
	refreshExportWindow()
	ExportWindow.Visible = true
end, CONFIG.UI_SUCCESS)

addMainButton("CONFIGURAÇÕES", function()
	SettingsWindow.Visible = true
end)

addMainButton("DIAGNÓSTICO", function()
	refreshDiagnosticsWindow()
	DiagnosticsWindow.Visible = true
end, CONFIG.UI_WARNING)

addMainButton("LIMPAR SESSÃO", function()
	ClearWindow.Visible = true
end, CONFIG.UI_DANGER)

addMainButton("RECALCULAR ANDARES", function()
	rebuildFloors()
	classifyRooms()
	logMessage("INFO", "Andares e sugestões de ambientes recalculados.")
end)

------------------------------
-- ATUALIZAÇÃO DA INTERFACE
------------------------------
local function getElapsedText()
	if not State.startedAt then return "0s" end
	local elapsed = math.max(0, os.clock() - State.startedAt)
	if elapsed < 60 then return string.format("%.0fs", elapsed) end
	return string.format("%dm %02ds", math.floor(elapsed / 60), math.floor(elapsed % 60))
end

local function updateInterface()
	local status = "parado"
	if State.paused then status = "pausado"
	elseif State.surfaceRunning then status = "amostrando superfícies"
	elseif State.active or State.autoScan then status = if State.queueCount > 0 then "coletando geometria" else "monitorando / aguardando" end
	end
	local coverage = getCoverageSummary()
	local pending = State.queueCount
	local statsText = string.format(
		"Estado: %s\nAuto Scan: %s | Tempo: %s\nObjetos: %d processados / %d detectados\nFila: %d pendentes | pico %d | Ignorados: %d\nAndares: %d | Regiões sugeridas: %d\nAmostras: %d hits / %d misses\nCobertura espacial: %.1f%% (%d/%d tiles)\nMarcadores: %d | Geometrias conhecidas: %d",
		status, State.autoScan and "ON" or "OFF", getElapsedText(),
		State.stats.objectsProcessed, State.stats.objectsDetected,
		pending, State.stats.queueHighWater, State.stats.objectsIgnored,
		#State.floors, #State.rooms,
		State.stats.samplesHit, State.stats.samplesMissed,
		coverage.percentage, coverage.knownTiles, coverage.totalTiles,
		#State.markers, #State.geometryOrder
	)
	StatsLabel.Text = statsText
	FooterLabel.Text = string.format(
		"Diagnóstico: fila %d/%d | overflow %d | cortes geom./amostras %d/%d | Raycast erros %d | JSON erros %d | reidentificados %d\nÚltimo evento: %s",
		pending, CONFIG.MAX_QUEUE, State.stats.queueOverflows, State.stats.geometryCapacityDrops, State.stats.surfaceCapacityDrops, State.stats.raycastErrors,
		State.stats.serializationErrors, State.stats.objectsReconciled,
		State.log[1] and State.log[1].message or "nenhum"
	)
	if State.autoScan then
		MessageLabel.Text = "Auto Scan ativo. Regiões fora do streaming não são visíveis ao cliente."
	elseif State.paused then
		MessageLabel.Text = "Pausado. Os dados já coletados continuam preservados."
	else
		MessageLabel.Text = "Uso autorizado no Studio / experiência própria."
	end
end

------------------------------
-- DIAGNÓSTICO E ENCERRAMENTO
------------------------------
local function runSelfChecks()
	local testCFrame = CFrame.new(12, 7, -4) * CFrame.Angles(math.rad(15), math.rad(32), math.rad(8))
	local testSize = Vector3.new(10, 2, 6)
	local test = createBoxData(testCFrame, testSize)
	local okCorners = #test.corners == 8
	local okBounds = test.bounds.min.x <= test.bounds.max.x and test.bounds.min.y <= test.bounds.max.y and test.bounds.min.z <= test.bounds.max.z
	local allCornersInside = true
	for _, corner in ipairs(test.corners) do
		if corner.x < test.bounds.min.x - 1e-4 or corner.x > test.bounds.max.x + 1e-4
			or corner.y < test.bounds.min.y - 1e-4 or corner.y > test.bounds.max.y + 1e-4
			or corner.z < test.bounds.min.z - 1e-4 or corner.z > test.bounds.max.z + 1e-4 then
			allCornersInside = false
		end
	end
	local hull = projectedConvexHull(test.corners)
	local hullOk = #hull >= 4 and projectedPolygonArea(hull) > 1
	local okJson, encoded = jsonEncodeSafe({ test = true, values = jsonArray({ 1, 2, 3 }), text = "RMS\nJSON \"check\"" })
	local jsonShapeOk = okJson and string.sub(encoded, 1, 1) == "{" and string.find(encoded, '"values":%[1,2,3%]') ~= nil and string.find(encoded, '\\n') ~= nil
	if okCorners and okBounds and allCornersInside and hullOk and jsonShapeOk then
		logMessage("INFO", "Autoverificações locais: 8 cantos, AABB, projeção 2D convexa e serialização/escape JSON passaram.")
	else
		logMessage("ERROR", string.format("Autoverificações falharam: cantos=%s AABB=%s inclusão=%s hull=%s JSON=%s.", tostring(okCorners), tostring(okBounds), tostring(allCornersInside), tostring(hullOk), tostring(jsonShapeOk)))
	end
end

local function shutdown()
	if State.shutdown then return end
	State.shutdown = true
	disconnectAutoEvents()
	for _, connection in ipairs(State.mainConnections) do
		pcall(function() connection:Disconnect() end)
	end
	table.clear(State.mainConnections)
	for _, connection in ipairs(State.mapConnections) do
		pcall(function() connection:Disconnect() end)
	end
	table.clear(State.mapConnections)
	State.surfaceGeneration += 1
	if ScreenGui then ScreenGui:Destroy() end
end

------------------------------
-- INICIALIZAÇÃO
------------------------------
runSelfChecks()
State.active = false

task.spawn(geometryWorker)
task.spawn(function()
	local lastStatsRefresh = 0
	while not State.shutdown do
		if os.clock() - lastStatsRefresh >= 1.0 then
			updateInterface()
			lastStatsRefresh = os.clock()
		end
		if MapWindow.Visible and State.mapDirty then
			renderMap()
		end
		task.wait(0.75)
	end
end)

ScreenGui.Destroying:Connect(shutdown)
script.Destroying:Connect(shutdown)
logMessage("INFO", "RatoMapScanner v" .. CONFIG.VERSION .. " carregado. Pressione INICIAR SCANNER.")
