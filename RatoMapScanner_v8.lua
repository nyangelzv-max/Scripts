--[[
RATOMAP SCANNER v8.0
Interface reorganizada, responsiva e arrastavel; mapeador local de geometria visivel/replicada no cliente Roblox.

RECURSOS
- Varredura global de toda a geometria atualmente replicada/carregada no Workspace.
- Amostragem automatica de piso em grade global, com multiplas superficies por coluna.
- Varredura local mantida para complementar areas pequenas e estreitas.
- Auto Scan continuo: processa BaseParts novas adicionadas ao Workspace e faz scans locais periodicos durante a exploracao.
- Fila incremental com deduplicacao, reconciliacao automatica de overflow e retentativa de pecas sem andar conhecido.
- Associacao geometrica a um andar preferencial; paredes altas podem pertencer a varios andares, pisos/forros nao sao duplicados em todos eles.
- Deteccao orientada por CFrame: pisos, tetos, paredes e estruturas grandes.
- Previa 2D respeita a rotacao Y de pecas horizontais; objetos inclinados usam limites projetados.
- Amostragem de piso vinculada a altura do andar, reduzindo mistura entre conveses.
- Camadas/andares com referencia estavel, faixa de altura e navegacao ordenada.
- Previa 2D com grade, centros de varredura, marcadores e posicao do jogador.
- Metricas por varredura e manifesto de exportacao versionado.
- Marcadores manuais para entrada, escada, motores, bote etc.
- Exportacao JSON em partes independentes e menores.
- Interface arrastavel e adaptada para toque/celular.
- Exportacao bloqueada durante scans ativos e informacoes de cobertura/pendencias mais claras.

LIMITES IMPORTANTES
- So le objetos que ja existem/foram replicados no cliente.
- Com StreamingEnabled, o jogo pode descarregar areas: o Auto Scan registra novas instancias quando elas entram no cliente e conserva os dados ja coletados.
- Nao revela salas ou objetos que ainda nao foram carregados pelo StreamingEnabled.
- Nao procura chaves, itens secretos, jogadores ou dados privados.
- Nao altera o mapa nem envia comandos ao servidor.

EXECUCAO
Use como LocalScript em um projeto seu ou em um ambiente local de teste compativel.
Ative AUTO SCAN, explore os andares e exporte todas as partes JSON.
]]

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
if not player then
    warn("RatoMapScanner: LocalPlayer nao encontrado. Use um LocalScript.")
    return
end

-- =========================
-- CONFIGURACAO
-- =========================
local SCAN_RADIUS = 112
local FULL_MAP_GRID_STEP = 6
local FULL_MAP_MAX_GRID_CELLS = 10000
local FULL_MAP_MAX_LAYER_HITS = 8
local MAX_LAYER_COUNT = 64
local FULL_MAP_MAX_LAYERS = 64
local FULL_MAP_LAYER_VERTICAL_RANGE = 28
local FULL_MAP_VERTICAL_MARGIN = 12
local FULL_MAP_RAY_MAX_DISTANCE = 15000
local SCAN_VERTICAL_RANGE = 28
local FLOOR_SAMPLE_RADIUS = 76
local FLOOR_SAMPLE_STEP = 8
local FLOOR_RAY_UP = 7
local FLOOR_RAY_DOWN = 18
local FLOOR_LEVEL_TOLERANCE = 5.0
local GROUND_RAY_UP = 4
local GROUND_RAY_DOWN = 24
local LEVEL_MERGE_TOLERANCE = 3.75
local MAP_GRID_SPACING = 20
local MAX_TOTAL_PARTS = 22000
local MAX_TOTAL_FLOOR_SAMPLES = 24000
local GEOMETRY_ITEMS_PER_CHUNK = 80
local FLOOR_ITEMS_PER_CHUNK = 100
local MARK_ITEMS_PER_CHUNK = 100

-- Auto Scan: coleta incremental sem forcar carregamento de areas pelo servidor.
local AUTO_SCAN_TICK = 0.25
local AUTO_SCAN_LOCAL_INTERVAL = 7
local AUTO_SCAN_MOVE_THRESHOLD = 18
local AUTO_SCAN_PARTS_PER_BATCH = 110
local AUTO_SCAN_PENDING_LIMIT = 32000
local AUTO_SCAN_STATUS_INTERVAL = 1.0
local AUTO_SCAN_RECONCILE_BATCH = 2400

-- =========================
-- DADOS
-- =========================
local partCache = {}
local allParts = {}
local partKeys = {}
local partEntriesByInstance = setmetatable({}, { __mode = "k" })
local floorSamples = {}
local floorKeys = {}
local marks = {}
local scans = {}
local layers = {}
local scanCount = 0
local isScanning = false
local fullMapScanning = false
local cancelRequested = false
local cacheReady = false
local cachedPartCount = 0
local isClosed = false
local totalParts = 0
local totalFloorSamples = 0
local selectedLayerId = nil
local currentLayerId = nil
local exportChunks = {}
local exportIndex = 1
local connections = {}

-- Estado do Auto Scan continuo.
local autoScanEnabled = false
local autoScanCycles = 0
local autoScanQueued = 0
local autoScanProcessed = 0
local autoScanGeometryAdded = 0
local autoScanDropped = 0
local autoScanLastError = nil
local autoScanGeneration = 0
local autoScanNeedsReconcile = false
local autoScanReconcileList = nil
local autoScanReconcileIndex = 1
local autoScanReconciled = 0
local processedPartSet = setmetatable({}, { __mode = "k" })
local pendingPartQueue = {}
local pendingPartHead = 1
local pendingPartTail = 0
local pendingPartSet = {}
local unassignedParts = {}

local enqueuePendingPart
local requeueUnassignedParts
local getLayersForPart
local partBelongsToLayer

local function connect(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(connections, connection)
    return connection
end

local function round1(value)
    return math.floor(value * 10 + 0.5) / 10
end

local function round2(value)
    return math.floor(value * 100 + 0.5) / 100
end

local function getRoot()
    local character = player.Character
    return character and character:FindFirstChild("HumanoidRootPart")
end

local function isCharacterPart(part)
    local node = part.Parent
    while node and node ~= Workspace do
        if node:IsA("Model") and node:FindFirstChildOfClass("Humanoid") then
            return true
        end
        node = node.Parent
    end
    return false
end

local function shortPath(object)
    local names = {}
    local node = object
    for _ = 1, 5 do
        if not node or node == Workspace then
            break
        end
        table.insert(names, 1, node.Name)
        node = node.Parent
    end
    return table.concat(names, "/")
end

local function fullPath(object)
    local names = {}
    local node = object
    while node and node ~= Workspace do
        table.insert(names, 1, node.Name)
        node = node.Parent
    end
    return table.concat(names, "/")
end

local function worldHalfExtents(part)
    local cf = part.CFrame
    local size = part.Size
    local right = cf.RightVector
    local up = cf.UpVector
    local look = cf.LookVector

    local halfX = (
        math.abs(right.X) * size.X
        + math.abs(up.X) * size.Y
        + math.abs(look.X) * size.Z
    ) * 0.5

    local halfY = (
        math.abs(right.Y) * size.X
        + math.abs(up.Y) * size.Y
        + math.abs(look.Y) * size.Z
    ) * 0.5

    local halfZ = (
        math.abs(right.Z) * size.X
        + math.abs(up.Z) * size.Y
        + math.abs(look.Z) * size.Z
    ) * 0.5

    return halfX, halfY, halfZ
end

-- Classifica usando os eixos locais do objeto, nao apenas Size.X/Size.Y/Size.Z.
local function classifyPart(part, referenceY)
    local cf = part.CFrame
    local size = part.Size
    local axes = {
        { direction = cf.RightVector, dimension = size.X },
        { direction = cf.UpVector, dimension = size.Y },
        { direction = cf.LookVector, dimension = size.Z },
    }

    local verticalIndex = 1
    local verticalAlignment = math.abs(axes[1].direction.Y)
    for i = 2, 3 do
        local alignment = math.abs(axes[i].direction.Y)
        if alignment > verticalAlignment then
            verticalAlignment = alignment
            verticalIndex = i
        end
    end

    local verticalDimension = axes[verticalIndex].dimension
    local horizontalDimensions = {}
    for i = 1, 3 do
        if i ~= verticalIndex then
            table.insert(horizontalDimensions, axes[i].dimension)
        end
    end

    local horizontalMin = math.min(horizontalDimensions[1], horizontalDimensions[2])
    local horizontalMax = math.max(horizontalDimensions[1], horizontalDimensions[2])

    if verticalAlignment >= 0.72 then
        if verticalDimension <= 4.5 and horizontalMin >= 5 and horizontalMax >= 5 then
            if part.Position.Y <= referenceY + 2 then
                return "PISO"
            end
            return "TETO"
        end

        if verticalDimension >= 5 and horizontalMin <= 5.5 and horizontalMax >= 3.5 then
            return "PAREDE"
        end
    end

    if math.max(size.X, size.Y, size.Z) >= 12 then
        return "ESTRUTURA"
    end

    return nil
end

local function getOrCreateLayer(y)
    -- anchorY is immutable: repeated scans cannot slowly merge adjacent decks
    -- merely because a running average drifts toward them.
    for _, layer in ipairs(layers) do
        if math.abs(layer.anchorY - y) <= LEVEL_MERGE_TOLERANCE then
            layer.samples = (layer.samples or 1) + 1
            layer.centerY = round1(layer.centerY + (y - layer.centerY) / layer.samples)
            layer.minY = math.min(layer.minY or y, y)
            layer.maxY = math.max(layer.maxY or y, y)
            return layer
        end
    end

    if #layers >= MAX_LAYER_COUNT then
        local nearest = nil
        local nearestDistance = math.huge
        for _, candidate in ipairs(layers) do
            local distance = math.abs(candidate.anchorY - y)
            if distance < nearestDistance then
                nearest = candidate
                nearestDistance = distance
            end
        end
        return nearest
    end

    local layer = {
        id = #layers + 1,
        name = "Nivel " .. tostring(#layers + 1),
        anchorY = round1(y),
        centerY = round1(y),
        minY = round1(y),
        maxY = round1(y),
        scans = 0,
        samples = 1,
    }
    table.insert(layers, layer)
    return layer
end

local function getSortedLayers()
    local result = {}
    for _, layer in ipairs(layers) do
        table.insert(result, layer)
    end
    table.sort(result, function(a, b)
        if a.centerY == b.centerY then
            return a.id < b.id
        end
        return a.centerY < b.centerY
    end)
    return result
end

local function getLayerById(layerId)
    for _, layer in ipairs(layers) do
        if layer.id == layerId then
            return layer
        end
    end
    return nil
end

local function makeFloorSampleKey(layerId, position)
    local gx = math.floor(position.X / FLOOR_SAMPLE_STEP + 0.5)
    local gz = math.floor(position.Z / FLOOR_SAMPLE_STEP + 0.5)
    local gy = math.floor(position.Y / 2 + 0.5)
    return string.format("%d|%d|%d|%d", layerId, gx, gz, gy)
end

local function makePartKey(part, layerId)
    local p = part.Position
    local s = part.Size
    local rx, ry, rz = part.CFrame:ToOrientation()
    local shapeName = part:IsA("Part") and part.Shape.Name or ""
    return string.format(
        "%d|%s|%s|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f|%.2f|%.2f|%.2f|%s|%s|%.2f",
        layerId,
        fullPath(part),
        part.ClassName,
        p.X, p.Y, p.Z,
        s.X, s.Y, s.Z,
        rx, ry, rz,
        shapeName,
        part.Material.Name,
        part.Transparency
    ) .. "|" .. tostring(part.CanCollide)
end

-- =========================
-- INTERFACE V8.0
-- =========================
local playerGui = player:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild("RatoMapScannerGui")
if oldGui then
    oldGui:Destroy()
end

local BASE_WIDTH = 420
local BASE_HEIGHT = 650
local HEADER_HEIGHT = 54

local gui = Instance.new("ScreenGui")
gui.Name = "RatoMapScannerGui"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.DisplayOrder = 80
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = playerGui

local main = Instance.new("Frame")
main.Name = "Main"
main.AnchorPoint = Vector2.new(0, 0)
main.Size = UDim2.fromOffset(BASE_WIDTH, BASE_HEIGHT)
main.Position = UDim2.fromOffset(12, 12)
main.BackgroundColor3 = Color3.fromRGB(15, 19, 26)
main.BorderSizePixel = 0
main.Active = true
main.ClipsDescendants = false
main.Parent = gui

local mainCorner = Instance.new("UICorner")
mainCorner.CornerRadius = UDim.new(0, 14)
mainCorner.Parent = main

local mainStroke = Instance.new("UIStroke")
mainStroke.Color = Color3.fromRGB(57, 75, 93)
mainStroke.Thickness = 1
mainStroke.Transparency = 0.12
mainStroke.Parent = main

local uiScale = Instance.new("UIScale")
uiScale.Scale = 1
uiScale.Parent = main

local header = Instance.new("Frame")
header.Name = "DragHeader"
header.Size = UDim2.new(1, 0, 0, HEADER_HEIGHT)
header.BackgroundColor3 = Color3.fromRGB(23, 31, 42)
header.BorderSizePixel = 0
header.Active = true
header.Parent = main

local headerCorner = Instance.new("UICorner")
headerCorner.CornerRadius = UDim.new(0, 14)
headerCorner.Parent = header

local accent = Instance.new("Frame")
accent.Name = "HeaderAccent"
accent.Position = UDim2.fromOffset(0, HEADER_HEIGHT - 3)
accent.Size = UDim2.new(1, 0, 0, 3)
accent.BackgroundColor3 = Color3.fromRGB(67, 177, 128)
accent.BorderSizePixel = 0
accent.Parent = header

local function makeLabel(parent, text, position, size, textSize, color, font)
    local label = Instance.new("TextLabel")
    label.BackgroundTransparency = 1
    label.Position = position
    label.Size = size
    label.Font = font or Enum.Font.Gotham
    label.Text = text
    label.TextSize = textSize or 12
    label.TextColor3 = color or Color3.fromRGB(225, 231, 240)
    label.TextXAlignment = Enum.TextXAlignment.Left
    label.TextYAlignment = Enum.TextYAlignment.Center
    label.TextWrapped = false
    label.Parent = parent
    return label
end

local function makeButton(parent, text, position, size, color)
    local button = Instance.new("TextButton")
    button.Position = position
    button.Size = size
    button.BackgroundColor3 = color or Color3.fromRGB(43, 55, 71)
    button.BorderSizePixel = 0
    button.AutoButtonColor = true
    button.Font = Enum.Font.GothamSemibold
    button.Text = text
    button.TextSize = 10
    button.TextColor3 = Color3.fromRGB(245, 247, 251)
    button.TextTruncate = Enum.TextTruncate.AtEnd
    button.Parent = parent

    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, 8)
    corner.Parent = button
    return button
end

local function makePanel(parent, name, y, height)
    local panel = Instance.new("Frame")
    panel.Name = name
    panel.Position = UDim2.fromOffset(6, y)
    panel.Size = UDim2.new(1, -12, 0, height)
    panel.BackgroundColor3 = Color3.fromRGB(22, 29, 39)
    panel.BorderSizePixel = 0
    panel.ZIndex = 0
    panel.Parent = parent

    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, 10)
    corner.Parent = panel

    local stroke = Instance.new("UIStroke")
    stroke.Color = Color3.fromRGB(43, 57, 73)
    stroke.Thickness = 1
    stroke.Transparency = 0.22
    stroke.Parent = panel
    return panel
end

-- Área superior: o botão transparente recebe o gesto de arraste sem bloquear os controles laterais.
local dragHandle = Instance.new("TextButton")
dragHandle.Name = "DragHandle"
dragHandle.Position = UDim2.fromOffset(0, 0)
dragHandle.Size = UDim2.new(1, -86, 1, 0)
dragHandle.BackgroundTransparency = 1
dragHandle.BorderSizePixel = 0
dragHandle.Text = ""
dragHandle.AutoButtonColor = false
dragHandle.ZIndex = 5
dragHandle.Parent = header

local brandMark = Instance.new("Frame")
brandMark.Position = UDim2.fromOffset(13, 12)
brandMark.Size = UDim2.fromOffset(29, 29)
brandMark.BackgroundColor3 = Color3.fromRGB(36, 91, 69)
brandMark.BorderSizePixel = 0
brandMark.ZIndex = 2
brandMark.Parent = header
local brandCorner = Instance.new("UICorner")
brandCorner.CornerRadius = UDim.new(0, 8)
brandCorner.Parent = brandMark
local brandIcon = makeLabel(brandMark, "R", UDim2.fromScale(0, 0), UDim2.fromScale(1, 1), 16, Color3.fromRGB(220, 255, 237), Enum.Font.GothamBold)
brandIcon.TextXAlignment = Enum.TextXAlignment.Center
brandIcon.ZIndex = 3

local titleLabel = makeLabel(header, "RATO MAP SCANNER", UDim2.fromOffset(50, 5), UDim2.fromOffset(205, 23), 14, Color3.fromRGB(246, 249, 253), Enum.Font.GothamBold)
titleLabel.ZIndex = 2
local subtitleLabel = makeLabel(header, "GEOMETRIA  /  AUTO SCAN  /  MAPA 2D", UDim2.fromOffset(51, 28), UDim2.fromOffset(225, 16), 8, Color3.fromRGB(143, 164, 185), Enum.Font.GothamSemibold)
subtitleLabel.ZIndex = 2
local versionLabel = makeLabel(header, "V8.0", UDim2.new(1, -126, 0, 15), UDim2.fromOffset(39, 22), 9, Color3.fromRGB(150, 181, 202), Enum.Font.GothamBold)
versionLabel.TextXAlignment = Enum.TextXAlignment.Center
versionLabel.ZIndex = 6

local minimizeButton = makeButton(header, "—", UDim2.new(1, -79, 0, 13), UDim2.fromOffset(29, 28), Color3.fromRGB(53, 70, 87))
minimizeButton.TextSize = 14
minimizeButton.ZIndex = 7
local closeButton = makeButton(header, "×", UDim2.new(1, -42, 0, 13), UDim2.fromOffset(29, 28), Color3.fromRGB(112, 54, 60))
closeButton.TextSize = 16
closeButton.ZIndex = 7

local scroll = Instance.new("ScrollingFrame")
scroll.Name = "Content"
scroll.Position = UDim2.fromOffset(9, 61)
scroll.Size = UDim2.new(1, -18, 1, -70)
scroll.BackgroundTransparency = 1
scroll.BorderSizePixel = 0
scroll.ScrollBarThickness = 4
scroll.ScrollBarImageColor3 = Color3.fromRGB(93, 119, 143)
scroll.CanvasSize = UDim2.fromOffset(0, 858)
scroll.ScrollingDirection = Enum.ScrollingDirection.Y
scroll.ElasticBehavior = Enum.ElasticBehavior.WhenScrollable
scroll.Parent = main

local content = Instance.new("Frame")
content.Name = "ContentInner"
content.Size = UDim2.new(1, -5, 0, 858)
content.BackgroundTransparency = 1
content.Parent = scroll

-- Cartões de organização (ficam atrás dos controles).
makePanel(content, "MapPanel", 29, 310)
makePanel(content, "MarkerPanel", 344, 68)
makePanel(content, "ActionsPanel", 416, 150)
makePanel(content, "ExportPanel", 573, 280)

local statusDot = Instance.new("Frame")
statusDot.Name = "StatusDot"
statusDot.Position = UDim2.fromOffset(9, 9)
statusDot.Size = UDim2.fromOffset(8, 8)
statusDot.BackgroundColor3 = Color3.fromRGB(224, 178, 83)
statusDot.BorderSizePixel = 0
statusDot.ZIndex = 2
statusDot.Parent = content
local statusDotCorner = Instance.new("UICorner")
statusDotCorner.CornerRadius = UDim.new(1, 0)
statusDotCorner.Parent = statusDot

local statusLabel = makeLabel(content, "Preparando scanner e indexando objetos...", UDim2.fromOffset(23, 0), UDim2.new(1, -31, 0, 26), 9, Color3.fromRGB(158, 211, 183), Enum.Font.GothamSemibold)
statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
statusLabel.ZIndex = 2

local function setStatusDot(state)
    local colors = {
        ready = Color3.fromRGB(82, 190, 136),
        active = Color3.fromRGB(91, 218, 151),
        busy = Color3.fromRGB(235, 186, 86),
        paused = Color3.fromRGB(133, 151, 170),
        error = Color3.fromRGB(224, 98, 98),
    }
    statusDot.BackgroundColor3 = colors[state] or colors.paused
end

makeLabel(content, "VISTA SUPERIOR  /  X →  Z ↓  /  GRADE 20 STUDS", UDim2.fromOffset(15, 35), UDim2.new(1, -30, 0, 18), 9, Color3.fromRGB(171, 190, 208), Enum.Font.GothamBold)

local mapCanvas = Instance.new("Frame")
mapCanvas.Name = "MapCanvas"
mapCanvas.Position = UDim2.fromOffset(14, 59)
mapCanvas.Size = UDim2.new(1, -28, 0, 210)
mapCanvas.BackgroundColor3 = Color3.fromRGB(8, 13, 19)
mapCanvas.BorderSizePixel = 0
mapCanvas.ClipsDescendants = true
mapCanvas.Parent = content
local mapCorner = Instance.new("UICorner")
mapCorner.CornerRadius = UDim.new(0, 8)
mapCorner.Parent = mapCanvas
local mapStroke = Instance.new("UIStroke")
mapStroke.Color = Color3.fromRGB(48, 67, 84)
mapStroke.Transparency = 0.1
mapStroke.Parent = mapCanvas

local emptyMapLabel = makeLabel(mapCanvas, "Explore o navio e inicie uma varredura", UDim2.new(0, 10, 0.5, -12), UDim2.new(1, -20, 0, 24), 10, Color3.fromRGB(111, 133, 154), Enum.Font.Gotham)
emptyMapLabel.TextXAlignment = Enum.TextXAlignment.Center

local prevLayerButton = makeButton(content, "◀ ANDAR", UDim2.fromOffset(14, 277), UDim2.fromOffset(88, 29), Color3.fromRGB(42, 57, 73))
local layerLabel = makeLabel(content, "NENHUM ANDAR", UDim2.fromOffset(108, 277), UDim2.new(1, -216, 0, 29), 9, Color3.fromRGB(225, 234, 243), Enum.Font.GothamSemibold)
layerLabel.TextXAlignment = Enum.TextXAlignment.Center
local nextLayerButton = makeButton(content, "ANDAR ▶", UDim2.new(1, -102, 0, 277), UDim2.fromOffset(88, 29), Color3.fromRGB(42, 57, 73))
local statsLabel = makeLabel(content, "Peças: 0  |  Piso: 0  |  Marcadores: 0", UDim2.fromOffset(15, 309), UDim2.new(1, -30, 0, 27), 8, Color3.fromRGB(155, 176, 197), Enum.Font.GothamSemibold)

makeLabel(content, "MARCADOR MANUAL", UDim2.fromOffset(15, 349), UDim2.new(1, -30, 0, 17), 9, Color3.fromRGB(173, 192, 211), Enum.Font.GothamBold)
local markNameBox = Instance.new("TextBox")
markNameBox.Position = UDim2.fromOffset(14, 372)
markNameBox.Size = UDim2.new(1, -28, 0, 31)
markNameBox.BackgroundColor3 = Color3.fromRGB(13, 19, 27)
markNameBox.BorderSizePixel = 0
markNameBox.Font = Enum.Font.Gotham
markNameBox.Text = "Entrada"
markNameBox.PlaceholderText = "Nome do local: entrada, escada, motores..."
markNameBox.TextSize = 10
markNameBox.TextColor3 = Color3.fromRGB(240, 244, 249)
markNameBox.PlaceholderColor3 = Color3.fromRGB(126, 140, 158)
markNameBox.ClearTextOnFocus = false
markNameBox.TextXAlignment = Enum.TextXAlignment.Left
markNameBox.Parent = content
local markBoxPadding = Instance.new("UIPadding")
markBoxPadding.PaddingLeft = UDim.new(0, 9)
markBoxPadding.PaddingRight = UDim.new(0, 9)
markBoxPadding.Parent = markNameBox
local markBoxCorner = Instance.new("UICorner")
markBoxCorner.CornerRadius = UDim.new(0, 7)
markBoxCorner.Parent = markNameBox
local markBoxStroke = Instance.new("UIStroke")
markBoxStroke.Color = Color3.fromRGB(48, 64, 82)
markBoxStroke.Transparency = 0.2
markBoxStroke.Parent = markNameBox

makeLabel(content, "CONTROLES DE COLETA", UDim2.fromOffset(15, 421), UDim2.new(1, -30, 0, 17), 9, Color3.fromRGB(173, 192, 211), Enum.Font.GothamBold)
local fullMapButton = makeButton(content, "SCAN MAPA", UDim2.fromOffset(14, 443), UDim2.new(0.5, -20, 0, 35), Color3.fromRGB(37, 116, 87))
local autoScanButton = makeButton(content, "AUTO SCAN: OFF", UDim2.new(0.5, 6, 0, 443), UDim2.new(0.5, -20, 0, 35), Color3.fromRGB(58, 70, 85))
local scanButton = makeButton(content, "SCAN LOCAL", UDim2.fromOffset(14, 484), UDim2.new(0.5, -20, 0, 35), Color3.fromRGB(42, 105, 81))
local markButton = makeButton(content, "SALVAR MARCADOR", UDim2.new(0.5, 6, 0, 484), UDim2.new(0.5, -20, 0, 35), Color3.fromRGB(52, 70, 94))
local exportButton = makeButton(content, "GERAR JSON", UDim2.fromOffset(14, 525), UDim2.new(0.5, -20, 0, 35), Color3.fromRGB(52, 83, 129))
local clearButton = makeButton(content, "LIMPAR DADOS", UDim2.new(0.5, 6, 0, 525), UDim2.new(0.5, -20, 0, 35), Color3.fromRGB(103, 58, 64))

makeLabel(content, "EXPORTAÇÃO JSON  /  COPIE TODAS AS PARTES", UDim2.fromOffset(15, 580), UDim2.new(1, -30, 0, 17), 9, Color3.fromRGB(173, 192, 211), Enum.Font.GothamBold)
local chunkLabel = makeLabel(content, "Nenhuma exportação gerada", UDim2.fromOffset(15, 600), UDim2.new(1, -30, 0, 17), 8, Color3.fromRGB(139, 164, 188))
local reportBox = Instance.new("TextBox")
reportBox.Name = "JSONOutput"
reportBox.Position = UDim2.fromOffset(14, 622)
reportBox.Size = UDim2.new(1, -28, 0, 112)
reportBox.BackgroundColor3 = Color3.fromRGB(8, 12, 18)
reportBox.BorderSizePixel = 0
reportBox.Font = Enum.Font.Code
reportBox.Text = "O JSON aparecerá aqui. Gere a exportação depois de escanear algumas áreas."
reportBox.TextSize = 9
reportBox.TextColor3 = Color3.fromRGB(207, 218, 232)
reportBox.TextXAlignment = Enum.TextXAlignment.Left
reportBox.TextYAlignment = Enum.TextYAlignment.Top
reportBox.TextWrapped = true
reportBox.MultiLine = true
reportBox.ClearTextOnFocus = false
reportBox.TextEditable = true
reportBox.Parent = content
local reportPadding = Instance.new("UIPadding")
reportPadding.PaddingTop = UDim.new(0, 7)
reportPadding.PaddingLeft = UDim.new(0, 7)
reportPadding.PaddingRight = UDim.new(0, 7)
reportPadding.Parent = reportBox
local reportCorner = Instance.new("UICorner")
reportCorner.CornerRadius = UDim.new(0, 7)
reportCorner.Parent = reportBox
local reportStroke = Instance.new("UIStroke")
reportStroke.Color = Color3.fromRGB(42, 58, 75)
reportStroke.Transparency = 0.18
reportStroke.Parent = reportBox

local previousChunkButton = makeButton(content, "◀ PARTE", UDim2.fromOffset(14, 742), UDim2.fromOffset(88, 32), Color3.fromRGB(42, 57, 73))
local copyChunkButton = makeButton(content, "COPIAR JSON", UDim2.new(0.5, -50, 0, 742), UDim2.fromOffset(100, 32), Color3.fromRGB(43, 94, 112))
local nextChunkButton = makeButton(content, "PRÓXIMA ▶", UDim2.new(1, -102, 0, 742), UDim2.fromOffset(88, 32), Color3.fromRGB(42, 57, 73))
makeLabel(content, "AUTO SCAN registra estruturas replicadas enquanto você explora. Com StreamingEnabled, percorra todos os conveses; áreas não replicadas não podem ser lidas pelo cliente.", UDim2.fromOffset(15, 783), UDim2.new(1, -30, 0, 60), 8, Color3.fromRGB(130, 151, 173))

-- Escala responsiva: dimensiona a janela inteira e mantém o painel dentro da tela.
local function getViewportSize()
    local camera = Workspace.CurrentCamera
    if camera then
        return camera.ViewportSize
    end
    return Vector2.new(800, 600)
end

local function clampMainToViewport()
    local viewport = getViewportSize()
    local absoluteSize = main.AbsoluteSize
    local absolutePosition = main.AbsolutePosition
    local maxX = math.max(8, viewport.X - absoluteSize.X - 8)
    local maxY = math.max(8, viewport.Y - absoluteSize.Y - 8)
    local x = math.clamp(absolutePosition.X, 8, maxX)
    local y = math.clamp(absolutePosition.Y, 8, maxY)
    main.Position = UDim2.fromOffset(x, y)
end

local function updateScale()
    local viewport = getViewportSize()
    local sx = (viewport.X - 16) / BASE_WIDTH
    local sy = (viewport.Y - 24) / BASE_HEIGHT
    uiScale.Scale = math.clamp(math.min(1, sx, sy), 0.5, 1)
    task.defer(clampMainToViewport)
end

local cameraViewportConnection = nil
local function bindCameraViewport()
    if cameraViewportConnection then
        cameraViewportConnection:Disconnect()
        cameraViewportConnection = nil
    end
    local camera = Workspace.CurrentCamera
    if camera then
        updateScale()
        cameraViewportConnection = camera:GetPropertyChangedSignal("ViewportSize"):Connect(updateScale)
    end
end

updateScale()
task.defer(function()
    local viewport = getViewportSize()
    local size = main.AbsoluteSize
    main.Position = UDim2.fromOffset(
        math.max(8, (viewport.X - size.X) * 0.5),
        math.max(8, (viewport.Y - size.Y) * 0.5)
    )
    clampMainToViewport()
end)
connect(Workspace:GetPropertyChangedSignal("CurrentCamera"), bindCameraViewport)

-- Minimizar mantém o Auto Scan funcionando e deixa apenas a barra superior visível.
local expandedMainSize = UDim2.fromOffset(BASE_WIDTH, BASE_HEIGHT)
local minimized = false
local function setMinimized(shouldMinimize)
    minimized = shouldMinimize
    if minimized then
        scroll.Visible = false
        main.Size = UDim2.fromOffset(BASE_WIDTH, HEADER_HEIGHT)
        minimizeButton.Text = "□"
    else
        main.Size = expandedMainSize
        scroll.Visible = true
        minimizeButton.Text = "—"
    end
    task.defer(clampMainToViewport)
end

-- Arraste por mouse ou toque; o movimento é limitado aos limites da tela.
local dragging = false
local dragInputType = nil
local activeTouchInput = nil
local dragStart = nil
local dragStartPosition = nil
connect(dragHandle.InputBegan, function(input)
    local inputType = input.UserInputType
    if inputType == Enum.UserInputType.MouseButton1 or inputType == Enum.UserInputType.Touch then
        dragging = true
        dragInputType = inputType
        activeTouchInput = inputType == Enum.UserInputType.Touch and input or nil
        dragStart = input.Position
        dragStartPosition = main.AbsolutePosition
    end
end)
connect(UserInputService.InputChanged, function(input)
    if not dragging then
        return
    end
    local isMouseMove = dragInputType == Enum.UserInputType.MouseButton1
        and input.UserInputType == Enum.UserInputType.MouseMovement
    local isTouchMove = dragInputType == Enum.UserInputType.Touch
        and input.UserInputType == Enum.UserInputType.Touch
        and input == activeTouchInput
    if isMouseMove or isTouchMove then
        local delta = input.Position - dragStart
        local viewport = getViewportSize()
        local size = main.AbsoluteSize
        local maxX = math.max(8, viewport.X - size.X - 8)
        local maxY = math.max(8, viewport.Y - size.Y - 8)
        main.Position = UDim2.fromOffset(
            math.clamp(dragStartPosition.X + delta.X, 8, maxX),
            math.clamp(dragStartPosition.Y + delta.Y, 8, maxY)
        )
    end
end)
connect(UserInputService.InputEnded, function(input)
    if not dragging then
        return
    end
    if (dragInputType == Enum.UserInputType.MouseButton1 and input.UserInputType == Enum.UserInputType.MouseButton1)
        or (dragInputType == Enum.UserInputType.Touch and input == activeTouchInput) then
        dragging = false
        dragInputType = nil
        activeTouchInput = nil
        dragStart = nil
        dragStartPosition = nil
    end
end)
-- =========================
-- CACHE DE GEOMETRIA
-- =========================
local function cacheObject(object)
    if object:IsA("BasePart") then
        partCache[object] = true
    end
end

connect(Workspace.DescendantAdded, function(object)
    local wasCached = object:IsA("BasePart") and partCache[object] == true
    cacheObject(object)
    if object:IsA("BasePart") then
        if not wasCached then
            cachedPartCount += 1
        end
        if autoScanEnabled and enqueuePendingPart then
            enqueuePendingPart(object)
        end
    end
end)
connect(Workspace.DescendantRemoving, function(object)
    if object:IsA("BasePart") then
        pendingPartSet[object] = nil
        processedPartSet[object] = nil
        unassignedParts[object] = nil
        -- Keep partKeys for cross-streaming deduplication, but release the Instance key.
        partEntriesByInstance[object] = nil
        if partCache[object] then
            partCache[object] = nil
            cachedPartCount = math.max(0, cachedPartCount - 1)
        end
    end
end)

-- =========================
-- MAPA / DESENHO
-- =========================
local function clearMapDrawings()
    for _, child in ipairs(mapCanvas:GetChildren()) do
        if child:GetAttribute("RatoMapDrawing") then
            child:Destroy()
        end
    end
end

local function addMapRect(name, x, y, width, height, color, transparency, zIndex, rotation)
    local frame = Instance.new("Frame")
    frame.Name = name
    frame:SetAttribute("RatoMapDrawing", true)
    frame.Position = UDim2.fromOffset(x, y)
    frame.Size = UDim2.fromOffset(math.max(2, width), math.max(2, height))
    frame.BackgroundColor3 = color
    frame.BackgroundTransparency = transparency or 0
    frame.BorderSizePixel = 0
    frame.ZIndex = zIndex or 2
    frame.Rotation = rotation or 0
    frame.Parent = mapCanvas
    return frame
end

local function selectedLayerData()
    local selectedParts = {}
    local selectedSamples = {}
    local selectedMarks = {}

    for _, entry in ipairs(allParts) do
        if entry.layerId == selectedLayerId then
            table.insert(selectedParts, entry)
        end
    end
    for _, sample in ipairs(floorSamples) do
        if sample.layerId == selectedLayerId then
            table.insert(selectedSamples, sample)
        end
    end
    for _, mark in ipairs(marks) do
        if mark.layerId == selectedLayerId then
            table.insert(selectedMarks, mark)
        end
    end
    return selectedParts, selectedSamples, selectedMarks
end

local function renderMap()
    clearMapDrawings()
    local layer = getLayerById(selectedLayerId)
    if not layer then
        emptyMapLabel.Visible = true
        layerLabel.Text = "NENHUM NIVEL"
        return
    end

    local entries, samples, layerMarks = selectedLayerData()
    local minX, maxX = math.huge, -math.huge
    local minZ, maxZ = math.huge, -math.huge
    local hasBounds = false

    local function includeBounds(x1, x2, z1, z2)
        hasBounds = true
        minX = math.min(minX, x1)
        maxX = math.max(maxX, x2)
        minZ = math.min(minZ, z1)
        maxZ = math.max(maxZ, z2)
    end

    for _, entry in ipairs(entries) do
        includeBounds(entry.x - entry.hx, entry.x + entry.hx, entry.z - entry.hz, entry.z + entry.hz)
    end
    for _, sample in ipairs(samples) do
        includeBounds(sample.x, sample.x, sample.z, sample.z)
    end
    for _, mark in ipairs(layerMarks) do
        includeBounds(mark.x, mark.x, mark.z, mark.z)
    end
    for _, scan in ipairs(scans) do
        if scan.layerId == selectedLayerId and scan.center then
            includeBounds(scan.center.x, scan.center.x, scan.center.z, scan.center.z)
        end
    end
    local rootForBounds = getRoot()
    if rootForBounds and selectedLayerId == currentLayerId then
        includeBounds(rootForBounds.Position.X, rootForBounds.Position.X, rootForBounds.Position.Z, rootForBounds.Position.Z)
    end

    if not hasBounds then
        emptyMapLabel.Visible = true
        layerLabel.Text = string.format("%s  /  Y %.1f  /  sem dados", layer.name, layer.centerY)
        return
    end

    emptyMapLabel.Visible = false
    local sorted = getSortedLayers()
    local layerOrder = 1
    for i, candidate in ipairs(sorted) do
        if candidate.id == layer.id then
            layerOrder = i
            break
        end
    end
    layerLabel.Text = string.format("NIVEL %d/%d  /  Y %.1f (%.1f–%.1f)", layerOrder, #sorted, layer.centerY, layer.minY or layer.centerY, layer.maxY or layer.centerY)

    local canvasW = mapCanvas.AbsoluteSize.X
    local canvasH = mapCanvas.AbsoluteSize.Y
    local margin = 14
    local spanX = math.max(4, maxX - minX)
    local spanZ = math.max(4, maxZ - minZ)
    local scale = math.min((canvasW - margin * 2) / spanX, (canvasH - margin * 2) / spanZ)
    local drawnW = spanX * scale
    local drawnH = spanZ * scale
    local padX = (canvasW - drawnW) * 0.5
    local padY = (canvasH - drawnH) * 0.5

    local function mapX(x)
        return padX + (x - minX) * scale
    end
    local function mapZ(z)
        return padY + (z - minZ) * scale
    end

    -- Grade em coordenadas do mundo: facilita estimar distancias e alinhar scans.
    local firstGridX = math.ceil(minX / MAP_GRID_SPACING) * MAP_GRID_SPACING
    local gridCount = 0
    for gx = firstGridX, maxX, MAP_GRID_SPACING do
        gridCount += 1
        if gridCount > 24 then break end
        addMapRect("GridX", mapX(gx), margin, 1, canvasH - margin * 2,
            Color3.fromRGB(55, 70, 88), 0.72, 1)
    end
    local firstGridZ = math.ceil(minZ / MAP_GRID_SPACING) * MAP_GRID_SPACING
    gridCount = 0
    for gz = firstGridZ, maxZ, MAP_GRID_SPACING do
        gridCount += 1
        if gridCount > 24 then break end
        addMapRect("GridZ", margin, mapZ(gz), canvasW - margin * 2, 1,
            Color3.fromRGB(55, 70, 88), 0.72, 1)
    end

    -- Piso e teto primeiro; paredes ficam por cima.
    local priority = { PISO = 1, TETO = 2, ESTRUTURA = 3, PAREDE = 4 }
    table.sort(entries, function(a, b)
        return (priority[a.kind] or 3) < (priority[b.kind] or 3)
    end)

    local maxDraw = 420
    local stride = math.max(1, math.ceil(#entries / maxDraw))
    for i = 1, #entries, stride do
        local entry = entries[i]
        local widthWorld = entry.hx * 2
        local heightWorld = entry.hz * 2
        local rotation = 0
        if entry.topAligned then
            widthWorld = entry.sx
            heightWorld = entry.sz
            rotation = entry.mapRotation or 0
        end
        local width = math.max(2, widthWorld * scale)
        local height = math.max(2, heightWorld * scale)
        local x = mapX(entry.x) - width * 0.5
        local y = mapZ(entry.z) - height * 0.5

        local color = Color3.fromRGB(111, 145, 185)
        local transparency = 0.28
        if entry.kind == "PISO" then
            color = Color3.fromRGB(76, 153, 112)
            transparency = 0.68
        elseif entry.kind == "TETO" then
            color = Color3.fromRGB(119, 124, 143)
            transparency = 0.78
        elseif entry.kind == "PAREDE" then
            color = Color3.fromRGB(203, 116, 93)
            transparency = 0.10
        end
        addMapRect("Geometry_" .. tostring(i), x, y, width, height, color, transparency, priority[entry.kind] or 3, rotation)
    end

    -- Pontos de piso: amostras do raycast.
    local sampleStride = math.max(1, math.ceil(#samples / 750))
    for i = 1, #samples, sampleStride do
        local sample = samples[i]
        local dot = addMapRect(
            "FloorSample",
            mapX(sample.x) - 2,
            mapZ(sample.z) - 2,
            4,
            4,
            Color3.fromRGB(88, 211, 151),
            0.12,
            10
        )
        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(1, 0)
        corner.Parent = dot
    end

    -- Centros das varreduras: mostra quais pontos ja foram visitados.
    local scanDotIndex = 0
    for _, scan in ipairs(scans) do
        if scan.layerId == selectedLayerId and scan.center then
            scanDotIndex += 1
            local dot = addMapRect("ScanCenter_" .. tostring(scanDotIndex),
                mapX(scan.center.x) - 3, mapZ(scan.center.z) - 3, 6, 6,
                Color3.fromRGB(75, 190, 221), 0.05, 12)
            local corner = Instance.new("UICorner")
            corner.CornerRadius = UDim.new(1, 0)
            corner.Parent = dot
        end
    end

    -- Marcadores manuais com pequena etiqueta.
    for i, mark in ipairs(layerMarks) do
        local dot = addMapRect(
            "Marker_" .. tostring(i),
            mapX(mark.x) - 5,
            mapZ(mark.z) - 5,
            10,
            10,
            Color3.fromRGB(255, 197, 78),
            0,
            20
        )
        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(1, 0)
        corner.Parent = dot

        local tag = Instance.new("TextLabel")
        tag.Name = "MarkerLabel"
        tag:SetAttribute("RatoMapDrawing", true)
        tag.BackgroundColor3 = Color3.fromRGB(18, 23, 31)
        tag.BackgroundTransparency = 0.12
        tag.BorderSizePixel = 0
        tag.Position = UDim2.fromOffset(mapX(mark.x) + 7, mapZ(mark.z) - 8)
        tag.Size = UDim2.fromOffset(math.clamp(#mark.label * 6 + 10, 42, 112), 17)
        tag.Font = Enum.Font.GothamSemibold
        tag.TextSize = 8
        tag.TextColor3 = Color3.fromRGB(255, 224, 156)
        tag.Text = mark.label
        tag.TextTruncate = Enum.TextTruncate.AtEnd
        tag.ZIndex = 21
        tag.Parent = mapCanvas
    end

    -- Jogador aparece apenas se a camada selecionada for a camada atual.
    local root = getRoot()
    if root and selectedLayerId == currentLayerId then
        local px = mapX(root.Position.X)
        local pz = mapZ(root.Position.Z)
        local playerDot = addMapRect("PlayerDot", px - 5, pz - 5, 10, 10, Color3.fromRGB(255, 239, 112), 0, 25)
        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(1, 0)
        corner.Parent = playerDot
    end

    statsLabel.Text = string.format(
        "Pecas: %d  |  Piso: %d  |  Marcadores: %d  |  Andares: %d  |  Cache: %d",
        #entries, #samples, #layerMarks, #layers, cachedPartCount
    )
end

local function selectLayerByOffset(offset)
    if #layers == 0 then
        return
    end
    local sorted = getSortedLayers()
    local currentIndex = 1
    for i, layer in ipairs(sorted) do
        if layer.id == selectedLayerId then
            currentIndex = i
            break
        end
    end
    local nextIndex = math.clamp(currentIndex + offset, 1, #sorted)
    selectedLayerId = sorted[nextIndex].id
    renderMap()
end

-- =========================
-- SCAN DE GEOMETRIA
-- =========================
local function addGeometry(part, layer)
    if not part.Parent or not part:IsDescendantOf(Workspace) then
        return false
    end
    if isCharacterPart(part) then
        return false
    end
    if part.Transparency >= 0.98 and not part.CanCollide then
        return false
    end

    local position = part.Position
    local kind = classifyPart(part, layer.centerY)
    if not kind then
        return false
    end

    local halfX, halfY, halfZ = worldHalfExtents(part)
    local key = makePartKey(part, layer.id)
    local entriesForPart = partEntriesByInstance[part]
    if not entriesForPart then
        entriesForPart = {}
        partEntriesByInstance[part] = entriesForPart
    end
    local previousEntry = entriesForPart[layer.id]
    if previousEntry and previousEntry.key == key then
        return false
    end
    -- Evita duplicar pecas que tenham sido descarregadas e replicadas novamente.
    if not previousEntry and partKeys[key] then
        return false
    end

    local rx, ry, rz = part.CFrame:ToOrientation()
    local entry = {
        layerId = layer.id,
        name = part.Name,
        class = part.ClassName,
        shape = part:IsA("Part") and part.Shape.Name or "",
        anchored = part.Anchored,
        path = shortPath(part),
        kind = kind,
        x = round1(position.X),
        y = round1(position.Y),
        z = round1(position.Z),
        sx = round1(part.Size.X),
        sy = round1(part.Size.Y),
        sz = round1(part.Size.Z),
        hx = round1(halfX),
        hy = round1(halfY),
        hz = round1(halfZ),
        rx = round2(math.deg(rx)),
        ry = round2(math.deg(ry)),
        rz = round2(math.deg(rz)),
        topAligned = part.CFrame.UpVector.Y >= 0.985,
        mapRotation = round2(-math.deg(ry)),
        material = part.Material.Name,
        collidable = part.CanCollide,
        transparency = round2(part.Transparency),
        key = key,
    }

    if previousEntry then
        -- Atualiza a mesma peca dentro deste andar, sem duplicar o registro.
        partKeys[previousEntry.key] = nil
        for field, value in pairs(entry) do
            previousEntry[field] = value
        end
        entriesForPart[layer.id] = previousEntry
        partKeys[key] = true
        return false
    end

    if totalParts >= MAX_TOTAL_PARTS then
        return false
    end
    partKeys[key] = true
    entriesForPart[layer.id] = entry
    table.insert(allParts, entry)
    totalParts += 1
    return true
end

-- =========================
-- AMOSTRAGEM DO PISO
-- =========================
local function buildRaycastParams()
    local excluded = {}
    for _, otherPlayer in ipairs(Players:GetPlayers()) do
        if otherPlayer.Character then
            table.insert(excluded, otherPlayer.Character)
        end
    end

    local params = RaycastParams.new()
    params.ExcludeInstances = excluded
    params.IgnoreWater = true
    params.RespectCanCollide = true
    return params
end

local function sampleFloor(center, layer, groundY)
    local params = buildRaycastParams()
    local added = 0
    local radius = FLOOR_SAMPLE_RADIUS
    local step = FLOOR_SAMPLE_STEP
    local startX = math.floor((center.X - radius) / step) * step
    local endX = math.floor((center.X + radius) / step) * step
    local startZ = math.floor((center.Z - radius) / step) * step
    local endZ = math.floor((center.Z + radius) / step) * step
    local checked = 0
    local hits = 0

    for x = startX, endX, step do
        for z = startZ, endZ, step do
            if isClosed then
                return added, checked, hits
            end

            local dx = x - center.X
            local dz = z - center.Z
            if dx * dx + dz * dz <= radius * radius then
                -- O raio parte da altura do andar atual. Isso evita iniciar
                -- abaixo de superficies elevadas e depois capturar outro conves.
                local origin = Vector3.new(x, groundY + FLOOR_RAY_UP, z)
                local direction = Vector3.new(0, -FLOOR_RAY_DOWN, 0)
                local result = Workspace:Raycast(origin, direction, params)
                if result then
                    hits += 1
                end

                if result and result.Normal.Y >= 0.58
                    and math.abs(result.Position.Y - groundY) <= FLOOR_LEVEL_TOLERANCE then
                    local key = makeFloorSampleKey(layer.id, result.Position)
                    if not floorKeys[key] and totalFloorSamples < MAX_TOTAL_FLOOR_SAMPLES then
                        floorKeys[key] = true
                        table.insert(floorSamples, {
                            layerId = layer.id,
                            x = round1(result.Position.X),
                            y = round1(result.Position.Y),
                            z = round1(result.Position.Z),
                            nx = round2(result.Normal.X),
                            ny = round2(result.Normal.Y),
                            nz = round2(result.Normal.Z),
                            partName = result.Instance and result.Instance.Name or "Terrain",
                            material = result.Material.Name,
                        })
                        totalFloorSamples += 1
                        added += 1
                    end
                end
            end

            checked += 1
            if checked % 35 == 0 then
                statusLabel.Text = string.format("Raycast do piso: %d pontos / %d impactos...", checked, hits)
                task.wait()
            end
        end
    end
    return added, checked, hits
end

-- Detecta a altura real do piso sob o jogador. Usar a altura do HumanoidRootPart
-- como identificador de andar mistura personagens com alturas diferentes.
local function detectGroundY(root)
    local params = buildRaycastParams()
    local origin = root.Position + Vector3.new(0, GROUND_RAY_UP, 0)
    local result = Workspace:Raycast(origin, Vector3.new(0, -GROUND_RAY_DOWN, 0), params)
    if result and result.Normal.Y >= 0.55 then
        return result.Position.Y, result
    end
    return nil, nil
end

local function scanArea(isAutomatic)
    if isScanning or fullMapScanning then
        return
    end
    if not cacheReady then
        statusLabel.Text = "Aguarde: indexacao inicial ainda em andamento."
        return
    end

    local root = getRoot()
    if not root then
        statusLabel.Text = "Personagem ainda nao carregou."
        return
    end

    isScanning = true
    setStatusDot("busy")
    scanButton.Text = "ESCANEANDO..."
    local center = root.Position
    local groundY, groundHit = detectGroundY(root)
    if not groundY then
        statusLabel.Text = "Piso nao detectado. Pise em uma superficie caminhavel."
        isScanning = false
        scanButton.Text = "SCAN LOCAL"
        return
    end

    local previousLayerCount = #layers
    local layer = getOrCreateLayer(groundY)
    if #layers > previousLayerCount and requeueUnassignedParts then
        requeueUnassignedParts()
    end
    selectedLayerId = layer.id
    currentLayerId = layer.id
    layer.scans += 1
    scanCount += 1

    task.spawn(function()
        local beforeParts = totalParts
        local beforeSamples = totalFloorSamples
        local checkedCount = 0
        local inRangeCount = 0
        local candidateCount = 0
        local sampleChecks = 0
        local sampleHits = 0
        local ok, errorMessage = pcall(function()
            local candidates = {}
            for part in pairs(partCache) do
                table.insert(candidates, part)
            end
            candidateCount = #candidates

            for _, part in ipairs(candidates) do
                if isClosed then
                    break
                end
                if part and part.Parent and part:IsDescendantOf(Workspace) then
                    local position = part.Position
                    local halfX, halfY, halfZ = worldHalfExtents(part)
                    local dx = math.max(0, math.abs(position.X - center.X) - halfX)
                    local dz = math.max(0, math.abs(position.Z - center.Z) - halfZ)
                    local verticalGap = math.max(0, math.abs(position.Y - groundY) - halfY)
                    if dx * dx + dz * dz <= SCAN_RADIUS * SCAN_RADIUS
                        and verticalGap <= SCAN_VERTICAL_RANGE
                        and partBelongsToLayer and partBelongsToLayer(part, layer) then
                        inRangeCount += 1
                        addGeometry(part, layer)
                    end
                end

                checkedCount += 1
                if checkedCount % 260 == 0 then
                    statusLabel.Text = string.format("Geometria: %d/%d objetos indexados...", checkedCount, candidateCount)
                    task.wait()
                end
            end

            local _, checks, hits = sampleFloor(center, layer, groundY)
            sampleChecks = checks or 0
            sampleHits = hits or 0
        end)

        isScanning = false
        scanButton.Text = "SCAN LOCAL"
        if isClosed then
            return
        end
        if not ok then
            setStatusDot("error")
            statusLabel.Text = "Erro durante o scan. Verifique o console."
            warn("RatoMapScanner v8 scan error:", errorMessage)
            return
        end

        local addedParts = totalParts - beforeParts
        local addedSamples = totalFloorSamples - beforeSamples
        table.insert(scans, {
            scan = scanCount,
            type = isAutomatic and "auto_local" or "manual_local",
            layerId = layer.id,
            center = { x = round1(center.X), y = round1(center.Y), z = round1(center.Z) },
            groundY = round1(groundY),
            groundMaterial = groundHit and groundHit.Material.Name or "Unknown",
            radius = SCAN_RADIUS,
            floorSampleRadius = FLOOR_SAMPLE_RADIUS,
            geometryAdded = addedParts,
            floorSamplesAdded = addedSamples,
            cachedObjects = candidateCount,
            objectsInRange = inRangeCount,
            objectsChecked = checkedCount,
            floorRays = sampleChecks,
            floorHits = sampleHits,
            time = os.time(),
        })

        renderMap()
        local quality = "COLETA BAIXA: tente explorar outra parte da sala"
        if addedParts >= 4 and addedSamples >= 12 then
            quality = "COLETA BOA"
        elseif addedParts > 0 or addedSamples > 0 then
            quality = "COLETA PARCIAL: faça scans adicionais"
        end
        if totalParts >= MAX_TOTAL_PARTS or totalFloorSamples >= MAX_TOTAL_FLOOR_SAMPLES then
            quality = "LIMITE DE DADOS ATINGIDO: exporte antes de continuar"
        end
        setStatusDot(autoScanEnabled and "active" or "ready")
        statusLabel.Text = string.format(
            "Scan %d: +%d pecas / +%d pisos | %s",
            scanCount, addedParts, addedSamples, quality
        )
    end)
end

-- =========================
-- VARREDURA GLOBAL DO MAPA
-- =========================
local function nearestLayerForY(y)
    local best = nil
    local bestDistance = math.huge
    for _, layer in ipairs(layers) do
        local distance = math.abs(layer.anchorY - y)
        if distance < bestDistance then
            best = layer
            bestDistance = distance
        end
    end
    return best, bestDistance
end

-- Associa cada peça ao(s) andar(es) geometricamente plausíveis.
-- Lajes horizontais entram em apenas um andar; paredes altas podem atravessar varios.
getLayersForPart = function(part)
    local result = {}
    if not part or not part.Parent or #layers == 0 then
        return result
    end

    local cf = part.CFrame
    local size = part.Size
    local axes = {
        { direction = cf.RightVector, dimension = size.X },
        { direction = cf.UpVector, dimension = size.Y },
        { direction = cf.LookVector, dimension = size.Z },
    }
    local verticalIndex = 1
    local verticalAlignment = math.abs(axes[1].direction.Y)
    for i = 2, 3 do
        local alignment = math.abs(axes[i].direction.Y)
        if alignment > verticalAlignment then
            verticalAlignment = alignment
            verticalIndex = i
        end
    end

    local verticalDimension = axes[verticalIndex].dimension
    local horizontalDimensions = {}
    for i = 1, 3 do
        if i ~= verticalIndex then
            table.insert(horizontalDimensions, axes[i].dimension)
        end
    end
    local horizontalMin = math.min(horizontalDimensions[1], horizontalDimensions[2])
    local horizontalMax = math.max(horizontalDimensions[1], horizontalDimensions[2])
    local isSlab = verticalAlignment >= 0.72 and verticalDimension <= 4.5
        and horizontalMin >= 5 and horizontalMax >= 5
    local isWall = verticalAlignment >= 0.72 and verticalDimension >= 5
        and horizontalMin <= 5.5 and horizontalMax >= 3.5

    local _, halfY = worldHalfExtents(part)
    local lowY = part.Position.Y - halfY
    local highY = part.Position.Y + halfY

    if isSlab then
        local bestLayer = nil
        local bestDistance = math.huge
        local nearestLowerLayer = nil
        local nearestLowerGap = math.huge
        for _, layer in ipairs(layers) do
            local gap = 0
            if layer.anchorY < lowY - 2 then
                gap = (lowY - 2) - layer.anchorY
            elseif layer.anchorY > highY + 2 then
                gap = layer.anchorY - (highY + 2)
            end
            local centerDistance = math.abs(part.Position.Y - layer.anchorY)
            if gap <= 2.5 and centerDistance < bestDistance then
                bestLayer = layer
                bestDistance = centerDistance
            end
            -- A mesma laje pode representar o teto do conves imediatamente abaixo.
            if layer.anchorY < lowY - 2 then
                local lowerGap = lowY - layer.anchorY
                if lowerGap <= FULL_MAP_LAYER_VERTICAL_RANGE and lowerGap < nearestLowerGap then
                    nearestLowerLayer = layer
                    nearestLowerGap = lowerGap
                end
            end
        end
        if bestLayer then
            table.insert(result, bestLayer)
        end
        if nearestLowerLayer and (not bestLayer or nearestLowerLayer.id ~= bestLayer.id) then
            table.insert(result, nearestLowerLayer)
        end
        return result
    end

    if isWall then
        for _, layer in ipairs(layers) do
            if layer.anchorY >= lowY - 2.5 and layer.anchorY <= highY + 2.5 then
                table.insert(result, layer)
            end
        end
        if #result > 0 then
            return result
        end
    end

    local bestLayer = nil
    local bestGap = math.huge
    local bestCenterDistance = math.huge
    for _, layer in ipairs(layers) do
        local gap = 0
        if layer.anchorY < lowY then
            gap = lowY - layer.anchorY
        elseif layer.anchorY > highY then
            gap = layer.anchorY - highY
        end
        local centerDistance = math.abs(part.Position.Y - layer.anchorY)
        if gap < bestGap or (gap == bestGap and centerDistance < bestCenterDistance) then
            bestLayer = layer
            bestGap = gap
            bestCenterDistance = centerDistance
        end
    end
    if bestLayer and bestGap <= FULL_MAP_LAYER_VERTICAL_RANGE then
        table.insert(result, bestLayer)
    end
    return result
end

partBelongsToLayer = function(part, targetLayer)
    for _, layer in ipairs(getLayersForPart(part)) do
        if layer.id == targetLayer.id then
            return true
        end
    end
    return false
end

-- Fila de novas BaseParts. A fila evita reexaminar todo o Workspace a cada ciclo.
enqueuePendingPart = function(part, force)
    if not part or not part:IsA("BasePart") or pendingPartSet[part] then
        return false
    end
    if processedPartSet[part] and not force then
        return false
    end
    if pendingPartTail - pendingPartHead + 1 >= AUTO_SCAN_PENDING_LIMIT then
        autoScanDropped += 1
        autoScanNeedsReconcile = true
        return false
    end

    pendingPartTail += 1
    pendingPartQueue[pendingPartTail] = part
    pendingPartSet[part] = true
    unassignedParts[part] = nil
    autoScanQueued += 1
    return true
end

local function pendingPartCount()
    return math.max(0, pendingPartTail - pendingPartHead + 1)
end

requeueUnassignedParts = function()
    local retryCount = 0
    for part in pairs(unassignedParts) do
        unassignedParts[part] = nil
        if part and part.Parent and part:IsDescendantOf(Workspace) then
            processedPartSet[part] = nil
            if enqueuePendingPart(part, true) then
                retryCount += 1
            end
        end
    end
    return retryCount
end

local function processPendingGeometry(maxItems)
    if #layers == 0 then
        return 0, 0, pendingPartCount()
    end

    local processed = 0
    local added = 0
    local limit = maxItems or AUTO_SCAN_PARTS_PER_BATCH

    while pendingPartHead <= pendingPartTail and processed < limit do
        if isClosed or not autoScanEnabled then
            break
        end

        local part = pendingPartQueue[pendingPartHead]
        pendingPartQueue[pendingPartHead] = nil
        pendingPartHead += 1
        if part then
            pendingPartSet[part] = nil
            if part.Parent and part:IsDescendantOf(Workspace) and not processedPartSet[part]
                and not isCharacterPart(part)
                and (part.Transparency < 0.98 or part.CanCollide) then
                local matchedLayers = getLayersForPart(part)
                if #matchedLayers > 0 then
                    for _, layer in ipairs(matchedLayers) do
                        if addGeometry(part, layer) then
                            added += 1
                        end
                    end
                elseif classifyPart(part, part.Position.Y) then
                    -- Piso/parede potencial sem andar conhecido: reavaliar quando outro piso aparecer.
                    unassignedParts[part] = true
                end
                processedPartSet[part] = true
            end
        end
        processed += 1
    end

    if pendingPartHead > pendingPartTail then
        pendingPartQueue = {}
        pendingPartHead = 1
        pendingPartTail = 0
    end

    autoScanProcessed += processed
    autoScanGeometryAdded += added
    return processed, added, pendingPartCount()
end

local function enqueueCurrentCache()
    local count = 0
    for part in pairs(partCache) do
        if part and part.Parent and part:IsDescendantOf(Workspace) then
            if enqueuePendingPart(part) then
                count += 1
            end
        end
    end
    return count
end

local function reconcilePendingCache()
    if autoScanReconcileList == nil then
        if not autoScanNeedsReconcile then
            return 0
        end
        autoScanNeedsReconcile = false
        autoScanReconcileList = {}
        autoScanReconcileIndex = 1
        local addedSnapshot = 0
        for part in pairs(partCache) do
            if part and part.Parent and part:IsDescendantOf(Workspace) then
                table.insert(autoScanReconcileList, part)
            end
            addedSnapshot += 1
            if addedSnapshot % 1800 == 0 then
                task.wait()
            end
        end
    end

    local enqueued = 0
    local list = autoScanReconcileList
    while list and autoScanReconcileIndex <= #list
        and enqueued < AUTO_SCAN_RECONCILE_BATCH
        and pendingPartCount() < AUTO_SCAN_PENDING_LIMIT - 100 do
        local part = list[autoScanReconcileIndex]
        autoScanReconcileIndex += 1
        if part and part.Parent and part:IsDescendantOf(Workspace)
            and not processedPartSet[part] and not pendingPartSet[part] then
            if enqueuePendingPart(part) then
                enqueued += 1
                autoScanReconciled += 1
            end
        end
        if enqueued > 0 and enqueued % 500 == 0 then
            task.wait()
        end
    end

    if list and autoScanReconcileIndex > #list then
        autoScanReconcileList = nil
        autoScanReconcileIndex = 1
    end
    return enqueued
end

local function scanEntireLoadedMap()
    if fullMapScanning then
        cancelRequested = true
        fullMapButton.Text = "CANCELANDO..."
        statusLabel.Text = "Cancelamento solicitado. Finalizando o lote atual..."
        return
    end
    if isScanning then
        statusLabel.Text = "Aguarde a varredura atual terminar."
        return
    end
    if not cacheReady then
        statusLabel.Text = "Aguarde a indexacao inicial terminar."
        return
    end

    local candidates = {}
    local minX, minY, minZ = math.huge, math.huge, math.huge
    local maxX, maxY, maxZ = -math.huge, -math.huge, -math.huge

    for part in pairs(partCache) do
        if part and part.Parent and part:IsDescendantOf(Workspace)
            and not isCharacterPart(part)
            and (part.Transparency < 0.98 or part.CanCollide) then
            table.insert(candidates, part)
            local hx, hy, hz = worldHalfExtents(part)
            local pos = part.Position
            minX = math.min(minX, pos.X - hx)
            maxX = math.max(maxX, pos.X + hx)
            minY = math.min(minY, pos.Y - hy)
            maxY = math.max(maxY, pos.Y + hy)
            minZ = math.min(minZ, pos.Z - hz)
            maxZ = math.max(maxZ, pos.Z + hz)
        end
    end

    if #candidates == 0 or minX == math.huge then
        statusLabel.Text = "Nenhuma geometria carregada foi encontrada no Workspace."
        return
    end

    isScanning = true
    fullMapScanning = true
    setStatusDot("busy")
    cancelRequested = false
    fullMapButton.Text = "CANCELAR SCAN"
    local beforeParts = totalParts
    local beforeSamples = totalFloorSamples

    task.spawn(function()
        local ok, errorMessage = pcall(function()
            local margin = FULL_MAP_VERTICAL_MARGIN
            local bottomY = minY - margin
            local topY = maxY + margin
            local rayHeight = math.min(FULL_MAP_RAY_MAX_DISTANCE, topY - bottomY)
            if rayHeight <= 0 then
                error("Limites verticais invalidos")
            end
            if topY - bottomY > FULL_MAP_RAY_MAX_DISTANCE then
                bottomY = topY - FULL_MAP_RAY_MAX_DISTANCE
            end

            local width = math.max(1, maxX - minX)
            local depth = math.max(1, maxZ - minZ)
            local step = FULL_MAP_GRID_STEP
            local function gridCount(testStep)
                local nx = math.floor(width / testStep) + 1
                local nz = math.floor(depth / testStep) + 1
                return nx * nz, nx, nz
            end
            local cellCount, nx, nz = gridCount(step)
            if cellCount > FULL_MAP_MAX_GRID_CELLS then
                step = math.max(step, math.sqrt((width * depth) / FULL_MAP_MAX_GRID_CELLS))
                cellCount, nx, nz = gridCount(step)
                while cellCount > FULL_MAP_MAX_GRID_CELLS do
                    step *= 1.08
                    cellCount, nx, nz = gridCount(step)
                end
            end

            local startX, endX, startZ, endZ, totalColumns
            local function updateGridBounds()
                startX = math.floor(minX / step) * step
                endX = math.ceil(maxX / step) * step
                startZ = math.floor(minZ / step) * step
                endZ = math.ceil(maxZ / step) * step
                totalColumns = math.max(1, (math.floor((endX - startX) / step) + 1)
                    * (math.floor((endZ - startZ) / step) + 1))
            end
            updateGridBounds()
            while totalColumns > FULL_MAP_MAX_GRID_CELLS do
                step *= 1.05
                updateGridBounds()
            end
            local processedColumns = 0
            local rayCount = 0
            local acceptedHits = 0
            local floorHitsByLayer = {}
            local baseExcludes = {}
            for _, otherPlayer in ipairs(Players:GetPlayers()) do
                if otherPlayer.Character then
                    table.insert(baseExcludes, otherPlayer.Character)
                end
            end

            statusLabel.Text = string.format(
                "Mapa global: limites X %.0f..%.0f / Z %.0f..%.0f | grade %.1f studs",
                minX, maxX, minZ, maxZ, step
            )

            -- Varredura vertical de cada coluna. A cada impacto, a instancia e excluida
            -- para permitir detectar outros conveses abaixo, sem solicitar dados ao servidor.
            for x = startX, endX, step do
                if cancelRequested or isClosed then break end
                for z = startZ, endZ, step do
                    if cancelRequested or isClosed then break end
                    local excludes = {}
                    for i, instance in ipairs(baseExcludes) do
                        excludes[i] = instance
                    end
                    local params = RaycastParams.new()
                    params.ExcludeInstances = excludes
                    params.IgnoreWater = true
                    params.RespectCanCollide = true

                    local originY = topY
                    for hitIndex = 1, FULL_MAP_MAX_LAYER_HITS do
                        local distance = originY - bottomY
                        if distance <= 0 then break end
                        local result = Workspace:Raycast(
                            Vector3.new(x, originY, z),
                            Vector3.new(0, -distance, 0),
                            params
                        )
                        rayCount += 1
                        if not result then break end

                        local hitInstance = result.Instance
                        if hitInstance then
                            table.insert(excludes, hitInstance)
                            params.ExcludeInstances = excludes
                        end

                        -- Terrain e uma unica instancia: exclui-lo ocultaria todas as demais
                        -- alturas de terreno na coluna, portanto nao tenta camadas adicionais.
                        local isTerrainHit = hitInstance == Workspace.Terrain

                        -- Superficies quase horizontais: pisos, plataformas e terreno.
                        if result.Normal.Y >= 0.58 then
                            local layer, layerDistance = nearestLayerForY(result.Position.Y)
                            if layer and layerDistance <= LEVEL_MERGE_TOLERANCE then
                                layer = getOrCreateLayer(result.Position.Y)
                            elseif #layers < FULL_MAP_MAX_LAYERS then
                                layer = getOrCreateLayer(result.Position.Y)
                            else
                                layer = nil
                            end

                            if layer then
                                acceptedHits += 1
                                floorHitsByLayer[layer.id] = (floorHitsByLayer[layer.id] or 0) + 1
                                layer.floorHits = (layer.floorHits or 0) + 1
                                local key = makeFloorSampleKey(layer.id, result.Position)
                                if not floorKeys[key] and totalFloorSamples < MAX_TOTAL_FLOOR_SAMPLES then
                                    floorKeys[key] = true
                                    table.insert(floorSamples, {
                                        layerId = layer.id,
                                        x = round1(result.Position.X),
                                        y = round1(result.Position.Y),
                                        z = round1(result.Position.Z),
                                        nx = round2(result.Normal.X),
                                        ny = round2(result.Normal.Y),
                                        nz = round2(result.Normal.Z),
                                        partName = hitInstance and hitInstance.Name or "Terrain",
                                        material = result.Material.Name,
                                    })
                                    totalFloorSamples += 1
                                end
                            end
                        end

                        if not hitInstance or isTerrainHit then break end
                        originY = result.Position.Y - 0.05
                    end

                    processedColumns += 1
                    if processedColumns % 45 == 0 then
                        statusLabel.Text = string.format(
                            "Pisos globais: %d/%d colunas | %d raios | %d superficies",
                            processedColumns, totalColumns, rayCount, acceptedHits
                        )
                        task.wait()
                    end
                end
            end

            if cancelRequested or isClosed then
                return
            end

            local noFloorHitsInThisPass = acceptedHits == 0
            if autoScanEnabled and requeueUnassignedParts then
                requeueUnassignedParts()
            end

            -- Se o raycast nao encontrou pisos, tenta usar o piso do jogador como
            -- referencia, mas ainda registra toda a geometria global carregada.
            if #layers == 0 then
                local root = getRoot()
                local groundY = nil
                if root then groundY = detectGroundY(root) end
                getOrCreateLayer(groundY or minY)
            end

            -- Cada peca pode pertencer a mais de um andar (ex.: paredes altas).
            -- A associacao usa a distancia vertical entre a caixa da peca e o piso.
            local processedParts = 0
            for _, part in ipairs(candidates) do
                if cancelRequested or isClosed then break end
                if part and part.Parent and part:IsDescendantOf(Workspace) then
                    local matchedLayers = getLayersForPart(part)
                    if #matchedLayers == 0 and noFloorHitsInThisPass and layers[1] then
                        matchedLayers = { layers[1] }
                    end
                    for _, layer in ipairs(matchedLayers) do
                        addGeometry(part, layer)
                    end
                    processedPartSet[part] = true
                end
                processedParts += 1
                if processedParts % 220 == 0 then
                    statusLabel.Text = string.format(
                        "Geometria global: %d/%d pecas | %d andares | %d registros",
                        processedParts, #candidates, #layers, totalParts
                    )
                    task.wait()
                end
            end

            -- Reassocia marcadores antigos ao andar mais proximo descoberto nesta sessao.
            for _, mark in ipairs(marks) do
                local layer = nearestLayerForY(mark.y)
                if layer then mark.layerId = layer.id end
            end

            scanCount += 1
            for _, layer in ipairs(layers) do
                if layer.scans == nil then layer.scans = 0 end
                if (floorHitsByLayer[layer.id] or 0) > 0 then
                    layer.scans += 1
                end
            end
            table.insert(scans, {
                scan = scanCount,
                type = "full_loaded_workspace",
                bounds = {
                    minX = round1(minX), maxX = round1(maxX),
                    minY = round1(minY), maxY = round1(maxY),
                    minZ = round1(minZ), maxZ = round1(maxZ),
                },
                gridStep = round1(step),
                gridColumns = processedColumns,
                rays = rayCount,
                floorHits = acceptedHits,
                candidates = #candidates,
                geometryAdded = totalParts - beforeParts,
                floorSamplesAdded = totalFloorSamples - beforeSamples,
                streamingEnabled = Workspace.StreamingEnabled,
                time = os.time(),
            })
        end)

        isScanning = false
        fullMapScanning = false
        fullMapButton.Text = "SCAN MAPA"
        if isClosed then return end

        if not ok then
            setStatusDot("error")
            statusLabel.Text = "Falha na varredura global. Consulte o console."
            warn("RatoMapScanner v8 full-map scan error:", errorMessage)
            return
        end

        setStatusDot(autoScanEnabled and "active" or "ready")
        if cancelRequested then
            statusLabel.Text = string.format(
                "Varredura interrompida. Mantidos %d pecas e %d amostras.",
                totalParts, totalFloorSamples
            )
        else
            statusLabel.Text = string.format(
                "MAPA GLOBAL: +%d pecas / +%d pisos | %d andares | %d pecas carregadas",
                totalParts - beforeParts,
                totalFloorSamples - beforeSamples,
                #layers,
                #candidates
            )
        end
        cancelRequested = false
        renderMap()
    end)
end

-- =========================
-- MARCADORES
-- =========================
local function markPosition()
    local root = getRoot()
    if not root then
        statusLabel.Text = "Personagem ainda nao carregou."
        return
    end

    local label = string.gsub(markNameBox.Text or "", "^%s*(.-)%s*$", "%1")
    if label == "" then
        label = "Ponto " .. tostring(#marks + 1)
    end

    local position = root.Position
    local groundY = detectGroundY(root)
    if not groundY then
        statusLabel.Text = "Nao foi possivel detectar o piso para este marcador."
        return
    end
    local layer = getOrCreateLayer(groundY)
    currentLayerId = layer.id
    local mark = {
        id = #marks + 1,
        label = string.sub(label, 1, 32),
        layerId = layer.id,
        x = round1(position.X),
        y = round1(groundY),
        z = round1(position.Z),
    }
    table.insert(marks, mark)
    selectedLayerId = layer.id
    markNameBox.Text = ""
    statsLabel.Text = string.format(
        "Pecas: %d  |  Piso: %d  |  Marcadores: %d  |  Andares: %d  |  Cache: %d",
        totalParts, totalFloorSamples, #marks, #layers, cachedPartCount
    )
    statusLabel.Text = string.format("Marcador salvo: %s", mark.label)
    renderMap()
end

-- =========================
-- EXPORTACAO JSON POR PARTES
-- =========================
local function encodeChunk(chunk)
    local ok, result = pcall(function()
        return HttpService:JSONEncode(chunk)
    end)
    if ok then
        return result
    end
    warn("RatoMapScanner JSON error:", result)
    return nil
end

local function buildExportChunks()
    local chunks = {}
    local manifest = {
        tool = "RatoMapScanner",
        version = "8.0",
        schemaVersion = 4,
        type = "manifest",
        exportId = tostring(os.time()) .. "-" .. tostring(scanCount) .. "-" .. tostring(totalParts),
        createdUtc = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        coordinateSystem = "Roblox world coordinates: X/Z horizontal, Y vertical. Full-map mode computes Workspace bounds from currently replicated BaseParts, samples X/Z columns vertically, stores world AABB extents and original local size/rotation.",
        floorLayering = "Layer IDs are clustered from near-horizontal raycast hits using a fixed anchor height and tolerance. Full-map raycasts can collect multiple BasePart surfaces per X/Z column by excluding each hit instance before continuing downward; Terrain is sampled once per column. Raycasts use ExcludeInstances and RespectCanCollide for walkable-surface preference.",
        gameName = game.Name,
        placeId = game.PlaceId,
        placeVersion = game.PlaceVersion,
        streamingEnabled = Workspace.StreamingEnabled,
        gravity = Workspace.Gravity,
        scanRadius = SCAN_RADIUS,
        fullMapGridStep = FULL_MAP_GRID_STEP,
        fullMapMaxGridCells = FULL_MAP_MAX_GRID_CELLS,
        fullMapMaxLayerHits = FULL_MAP_MAX_LAYER_HITS,
        fullMapMaxLayers = FULL_MAP_MAX_LAYERS,
        fullMapLayerVerticalRange = FULL_MAP_LAYER_VERTICAL_RANGE,
        floorSampleRadius = FLOOR_SAMPLE_RADIUS,
        floorSampleStep = FLOOR_SAMPLE_STEP,
        layerMergeTolerance = LEVEL_MERGE_TOLERANCE,
        floorLevelTolerance = FLOOR_LEVEL_TOLERANCE,
        scanCount = scanCount,
        geometryCount = #allParts,
        floorSampleCount = #floorSamples,
        markerCount = #marks,
        layerCount = #layers,
        layers = layers,
        scans = scans,
        marks = marks,
        autoScan = {
            enabledAtExport = autoScanEnabled,
            cycles = autoScanCycles,
            instancesQueued = autoScanQueued,
            instancesProcessed = autoScanProcessed,
            geometryRecordsAdded = autoScanGeometryAdded,
            queueLimitDrops = autoScanDropped,
            overflowReconciledInstances = autoScanReconciled,
            pendingInstances = pendingPartCount(),
            reconciliationPending = autoScanNeedsReconcile or autoScanReconcileList ~= nil,
            unassignedInstances = (function()
                local count = 0
                for _ in pairs(unassignedParts) do count += 1 end
                return count
            end)(),
            lastError = autoScanLastError,
            localScanIntervalSeconds = AUTO_SCAN_LOCAL_INTERVAL,
            movementThresholdStuds = AUTO_SCAN_MOVE_THRESHOLD,
            pendingQueueLimit = AUTO_SCAN_PENDING_LIMIT,
            generation = autoScanGeneration,
        },
        cacheCountAtExport = cachedPartCount,
        schema = {
            geometry = "Each object: id=index, l=layerId, k=kind, x/y/z=center, hx/hz=world AABB half-extents, sx/sy/sz=local size, rx/ry/rz=Euler rotation degrees, yaw=mapRotation degrees, topAligned=whether horizontal preview uses oriented rectangle, n=name, c=class, sh=Part shape, an=Anchored, p=short path, m=material, cc=CanCollide, t=transparency.",
            floorSamples = "Each object: l=layerId, x/y/z=hit position, nx/ny/nz=surface normal, p=hit part name, m=material.",
            scans = "Local scans include center, groundY, objectsChecked, objectsInRange and floorRays. Global scans include bounds, gridStep, gridColumns, rays, floorHits, candidates and newly stored item counts. Auto Scan processes streamed DescendantAdded BaseParts in bounded batches and periodically runs local scans while the player moves or the interval elapses.",
        },
        note = "Auto Scan queues newly replicated Workspace BaseParts while enabled, processes them incrementally, and reconciles queue overflow by taking a cache snapshot. Reconciliation is best-effort and only includes instances still present in the local Workspace. Slabs are assigned to one nearest plausible floor; tall walls can be associated with multiple intersecting floors; other structures use the nearest plausible floor. Full-map mode scans only currently replicated BaseParts. StreamingEnabled can leave unvisited regions absent; Auto Scan does not force-load hidden areas. This cannot read server-only data or send commands to the server. Terrain contributes the first visible surface per X/Z column. Geometry categories and layer assignment remain heuristics, not guaranteed architectural classification.",
    }
    local manifestJson = encodeChunk(manifest)
    if manifestJson then
        table.insert(chunks, manifestJson)
    end

    local totalGeometryChunks = math.ceil(#allParts / GEOMETRY_ITEMS_PER_CHUNK)
    for chunkIndex = 1, totalGeometryChunks do
        local data = {}
        local first = (chunkIndex - 1) * GEOMETRY_ITEMS_PER_CHUNK + 1
        local last = math.min(#allParts, first + GEOMETRY_ITEMS_PER_CHUNK - 1)
        for i = first, last do
            local e = allParts[i]
            table.insert(data, {
                id = i,
                l = e.layerId,
                k = e.kind,
                x = e.x, y = e.y, z = e.z,
                hx = e.hx, hz = e.hz,
                sx = e.sx, sy = e.sy, sz = e.sz,
                rx = e.rx, ry = e.ry, rz = e.rz,
                yaw = e.mapRotation, topAligned = e.topAligned,
                n = e.name, c = e.class, sh = e.shape, an = e.anchored, p = e.path,
                m = e.material, cc = e.collidable, t = e.transparency,
            })
        end
        table.insert(chunks, encodeChunk({
            tool = "RatoMapScanner", version = "8.0", type = "geometry",
            chunk = chunkIndex, chunks = totalGeometryChunks, data = data,
        }))
    end

    local totalFloorChunks = math.ceil(#floorSamples / FLOOR_ITEMS_PER_CHUNK)
    for chunkIndex = 1, totalFloorChunks do
        local data = {}
        local first = (chunkIndex - 1) * FLOOR_ITEMS_PER_CHUNK + 1
        local last = math.min(#floorSamples, first + FLOOR_ITEMS_PER_CHUNK - 1)
        for i = first, last do
            local s = floorSamples[i]
            table.insert(data, {
                l = s.layerId,
                x = s.x, y = s.y, z = s.z,
                nx = s.nx, ny = s.ny, nz = s.nz,
                p = s.partName, m = s.material,
            })
        end
        table.insert(chunks, encodeChunk({
            tool = "RatoMapScanner", version = "8.0", type = "floor_samples",
            chunk = chunkIndex, chunks = totalFloorChunks, data = data,
        }))
    end

    local totalMarkChunks = math.ceil(#marks / MARK_ITEMS_PER_CHUNK)
    for chunkIndex = 1, totalMarkChunks do
        local data = {}
        local first = (chunkIndex - 1) * MARK_ITEMS_PER_CHUNK + 1
        local last = math.min(#marks, first + MARK_ITEMS_PER_CHUNK - 1)
        for i = first, last do
            table.insert(data, marks[i])
        end
        table.insert(chunks, encodeChunk({
            tool = "RatoMapScanner", version = "8.0", type = "markers",
            chunk = chunkIndex, chunks = totalMarkChunks, data = data,
        }))
    end

    local filtered = {}
    for _, chunk in ipairs(chunks) do
        if chunk then
            table.insert(filtered, chunk)
        end
    end
    return filtered
end

local function showExportChunk()
    if #exportChunks == 0 then
        chunkLabel.Text = "Nenhuma exportacao gerada"
        reportBox.Text = "Gere a exportacao para visualizar o JSON."
        return
    end
    exportIndex = math.clamp(exportIndex, 1, #exportChunks)
    chunkLabel.Text = string.format("PARTE %d / %d  •  JSON independente", exportIndex, #exportChunks)
    reportBox.Text = exportChunks[exportIndex]
end

local function exportData()
    if isScanning or fullMapScanning then
        statusLabel.Text = "Aguarde o scan atual terminar antes de exportar."
        return
    end
    if #allParts == 0 and #floorSamples == 0 and #marks == 0 then
        statusLabel.Text = "Nada para exportar. Escaneie uma area primeiro."
        return
    end
    statusLabel.Text = "Preparando JSON em partes..."
    exportChunks = buildExportChunks()
    exportIndex = 1
    showExportChunk()
    local remaining = pendingPartCount()
    if autoScanEnabled and (remaining > 0 or autoScanNeedsReconcile or autoScanReconcileList ~= nil) then
        statusLabel.Text = string.format(
            "Exportacao pronta: %d partes. Fila: %d; reconciliacao pendente: %s. Exporte novamente apos concluir.",
            #exportChunks, remaining,
            tostring(autoScanNeedsReconcile or autoScanReconcileList ~= nil)
        )
    else
        statusLabel.Text = string.format("Exportacao pronta: %d partes JSON. Copie todas.", #exportChunks)
    end
end

local function copyCurrentChunk()
    if #exportChunks == 0 then
        statusLabel.Text = "Gere a exportacao antes de copiar."
        return
    end

    local copied = false
    local ok, clipboardFunction = pcall(function()
        return setclipboard
    end)
    if ok and type(clipboardFunction) == "function" then
        copied = pcall(function()
            clipboardFunction(exportChunks[exportIndex])
        end)
    end

    if copied then
        statusLabel.Text = string.format("Parte %d/%d copiada.", exportIndex, #exportChunks)
    else
        reportBox:CaptureFocus()
        reportBox.SelectionStart = 1
        reportBox.CursorPosition = #reportBox.Text + 1
        statusLabel.Text = "Selecione e copie o texto do campo JSON."
    end
end

local function stopAutoScan(reason)
    if not autoScanEnabled then
        return
    end
    autoScanEnabled = false
    autoScanGeneration += 1
    autoScanButton.Text = "AUTO SCAN: OFF"
    autoScanButton.BackgroundColor3 = Color3.fromRGB(68, 76, 91)
    setStatusDot("paused")
    if not isClosed then
        statusLabel.Text = reason or string.format(
            "AUTO SCAN pausado. Mantidos %d pecas e %d pisos.",
            totalParts, totalFloorSamples
        )
    end
end

local function startAutoScan()
    if autoScanEnabled then
        stopAutoScan()
        return
    end
    if not cacheReady then
        statusLabel.Text = "Aguarde a indexacao inicial antes de ativar o Auto Scan."
        return
    end

    autoScanEnabled = true
    autoScanGeneration += 1
    local thisGeneration = autoScanGeneration
    autoScanLastError = nil
    autoScanButton.Text = "AUTO SCAN: ON"
    autoScanButton.BackgroundColor3 = Color3.fromRGB(37, 116, 87)
    setStatusDot("active")
    statusLabel.Text = "AUTO SCAN ativo. Preparando a fila de geometria..."

    task.spawn(function()
        local ok, errorMessage = pcall(function()
            local initialQueued = enqueueCurrentCache()
            local root = getRoot()
            local lastPosition = root and root.Position or nil
            local lastLocalScanClock = os.clock() - AUTO_SCAN_LOCAL_INTERVAL
            local lastStatusClock = 0

            statusLabel.Text = string.format(
                "AUTO SCAN ativo: %d pecas iniciais na fila.", initialQueued
            )

            while autoScanEnabled and not isClosed and autoScanGeneration == thisGeneration do
                if not isScanning and not fullMapScanning then
                    local currentRoot = getRoot()
                    local currentPosition = currentRoot and currentRoot.Position or nil
                    local movedEnough = false
                    if currentPosition and lastPosition then
                        local delta = currentPosition - lastPosition
                        movedEnough = delta.X * delta.X + delta.Y * delta.Y + delta.Z * delta.Z
                            >= AUTO_SCAN_MOVE_THRESHOLD * AUTO_SCAN_MOVE_THRESHOLD
                    elseif currentPosition and not lastPosition then
                        movedEnough = true
                    end

                    local dueByTime = os.clock() - lastLocalScanClock >= AUTO_SCAN_LOCAL_INTERVAL
                    if currentRoot and (movedEnough or dueByTime) then
                        lastPosition = currentPosition
                        lastLocalScanClock = os.clock()
                        autoScanCycles += 1
                        scanArea(true)
                        -- scanArea inicia seu processamento em uma coroutine propria.
                        while autoScanEnabled and isScanning and not isClosed
                            and autoScanGeneration == thisGeneration do
                            task.wait(0.12)
                        end
                    end

                    if autoScanEnabled and not isScanning and not fullMapScanning
                        and autoScanGeneration == thisGeneration then
                        processPendingGeometry(AUTO_SCAN_PARTS_PER_BATCH)
                        if autoScanNeedsReconcile or autoScanReconcileList ~= nil then
                            reconcilePendingCache()
                        end
                    end
                end

                if os.clock() - lastStatusClock >= AUTO_SCAN_STATUS_INTERVAL then
                    lastStatusClock = os.clock()
                    if autoScanEnabled and not isScanning and not fullMapScanning then
                        statusLabel.Text = string.format(
                            "AUTO SCAN ativo | ciclos: %d | fila: %d | processadas: %d | +geometria: %d | overflow: %d | recuperadas: %d",
                            autoScanCycles, pendingPartCount(), autoScanProcessed,
                            autoScanGeometryAdded, autoScanDropped, autoScanReconciled
                        )
                    end
                end
                task.wait(AUTO_SCAN_TICK)
            end
        end)

        if not ok then
            autoScanLastError = tostring(errorMessage)
            warn("RatoMapScanner v8 Auto Scan error:", errorMessage)
            if autoScanEnabled and autoScanGeneration == thisGeneration then
                stopAutoScan("Auto Scan interrompido por erro. Consulte o console.")
            end
        end
    end)
end

local function clearData()
    if isScanning or fullMapScanning then
        statusLabel.Text = "Aguarde o scan terminar antes de limpar."
        return
    end
    -- Limpar pausa o Auto Scan para nao deixar uma rotina antiga reconstruir dados apagados.
    autoScanEnabled = false
    autoScanGeneration += 1
    autoScanButton.Text = "AUTO SCAN: OFF"
    autoScanButton.BackgroundColor3 = Color3.fromRGB(68, 76, 91)
    setStatusDot("paused")
    allParts = {}
    partKeys = {}
    partEntriesByInstance = setmetatable({}, { __mode = "k" })
    processedPartSet = setmetatable({}, { __mode = "k" })
    floorSamples = {}
    floorKeys = {}
    marks = {}
    scans = {}
    layers = {}
    scanCount = 0
    totalParts = 0
    totalFloorSamples = 0
    pendingPartQueue = {}
    pendingPartHead = 1
    pendingPartTail = 0
    pendingPartSet = {}
    unassignedParts = {}
    autoScanNeedsReconcile = false
    autoScanReconcileList = nil
    autoScanReconcileIndex = 1
    autoScanReconciled = 0
    autoScanQueued = 0
    autoScanProcessed = 0
    autoScanGeometryAdded = 0
    autoScanDropped = 0
    autoScanCycles = 0
    selectedLayerId = nil
    currentLayerId = nil
    exportChunks = {}
    exportIndex = 1
    clearMapDrawings()
    emptyMapLabel.Visible = true
    emptyMapLabel.Text = "Dados apagados. Explore e escaneie novamente."
    layerLabel.Text = "NENHUM NIVEL"
    statsLabel.Text = string.format("Pecas: 0  |  Piso: 0  |  Marcadores: 0  |  Andares: 0  |  Cache: %d", cachedPartCount)
    chunkLabel.Text = "Nenhuma exportacao gerada"
    reportBox.Text = "Dados apagados."
    statusLabel.Text = "Todos os dados locais foram apagados."
end

-- =========================
-- EVENTOS DOS BOTOES
-- =========================
connect(scanButton.MouseButton1Click, scanArea)
connect(fullMapButton.MouseButton1Click, scanEntireLoadedMap)
connect(autoScanButton.MouseButton1Click, startAutoScan)
connect(markButton.MouseButton1Click, markPosition)
connect(exportButton.MouseButton1Click, exportData)
connect(clearButton.MouseButton1Click, clearData)
connect(prevLayerButton.MouseButton1Click, function()
    selectLayerByOffset(-1)
end)
connect(nextLayerButton.MouseButton1Click, function()
    selectLayerByOffset(1)
end)
connect(previousChunkButton.MouseButton1Click, function()
    if #exportChunks > 0 then
        exportIndex = math.max(1, exportIndex - 1)
        showExportChunk()
    end
end)
connect(nextChunkButton.MouseButton1Click, function()
    if #exportChunks > 0 then
        exportIndex = math.min(#exportChunks, exportIndex + 1)
        showExportChunk()
    end
end)
connect(copyChunkButton.MouseButton1Click, copyCurrentChunk)
connect(minimizeButton.MouseButton1Click, function()
    setMinimized(not minimized)
end)
connect(closeButton.MouseButton1Click, function()
    autoScanEnabled = false
    isClosed = true
    for _, connection in ipairs(connections) do
        pcall(function()
            connection:Disconnect()
        end)
    end
    if cameraViewportConnection then
        cameraViewportConnection:Disconnect()
        cameraViewportConnection = nil
    end
    gui:Destroy()
end)

-- =========================
-- INDEXACAO INICIAL
-- =========================
task.spawn(function()
    local ok, result = pcall(function()
        local descendants = Workspace:GetDescendants()
        for i, object in ipairs(descendants) do
            if isClosed then
                return
            end
            cacheObject(object)
            if i % 500 == 0 then
                statusLabel.Text = string.format("Indexando mapa: %d/%d objetos...", i, #descendants)
                task.wait()
            end
        end
    end)

    if isClosed then
        return
    end
    if not ok then
        statusLabel.Text = "Falha ao indexar. Tente reiniciar o scanner."
        warn("RatoMapScanner cache error:", result)
        return
    end

    cacheReady = true
    local cachedCount = 0
    for _ in pairs(partCache) do
        cachedCount += 1
    end
    cachedPartCount = cachedCount
    setStatusDot("ready")
    statusLabel.Text = string.format("Scanner pronto. %d pecas locais indexadas.", cachedCount)
    print("RatoMapScanner v8.0 pronto. Ative AUTO SCAN e explore o mapa; os dados sao acumulados automaticamente.")
end)
