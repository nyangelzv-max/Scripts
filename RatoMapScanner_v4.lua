--[[
RATOMAP SCANNER v4.0
Mapeador local de geometria visivel/replicada no cliente Roblox.

RECURSOS
- Cache incremental de BaseParts (evita Workspace:GetDescendants em todo scan).
- Deteccao orientada por CFrame: pisos, tetos, paredes e estruturas grandes.
- Previa 2D respeita a rotacao Y de pecas horizontais; objetos inclinados usam limites projetados.
- Amostragem de piso vinculada a altura do andar, reduzindo mistura entre conveses.
- Camadas/andares com referencia estavel, faixa de altura e navegacao ordenada.
- Previa 2D com grade, centros de varredura, marcadores e posicao do jogador.
- Metricas por varredura e manifesto de exportacao versionado.
- Marcadores manuais para entrada, escada, motores, bote etc.
- Exportacao JSON em partes independentes e menores.
- Interface arrastavel e adaptada para toque/celular.

LIMITES IMPORTANTES
- So le objetos que ja existem/foram replicados no cliente.
- Nao revela salas ou objetos que ainda nao foram carregados pelo StreamingEnabled.
- Nao procura chaves, itens secretos, jogadores ou dados privados.
- Nao altera o mapa nem envia comandos ao servidor.

EXECUCAO
Use como LocalScript em um projeto seu ou em um ambiente local de teste compativel.
Explore cada area, escaneie e exporte todas as partes JSON.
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
local MAX_TOTAL_PARTS = 2600
local MAX_TOTAL_FLOOR_SAMPLES = 6000
local GEOMETRY_ITEMS_PER_CHUNK = 32
local FLOOR_ITEMS_PER_CHUNK = 48
local MARK_ITEMS_PER_CHUNK = 64

-- =========================
-- DADOS
-- =========================
local partCache = {}
local allParts = {}
local partKeys = {}
local partEntriesByInstance = {}
local floorSamples = {}
local floorKeys = {}
local marks = {}
local scans = {}
local layers = {}
local scanCount = 0
local isScanning = false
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
-- INTERFACE
-- =========================
local playerGui = player:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild("RatoMapScannerGui")
if oldGui then
    oldGui:Destroy()
end

local gui = Instance.new("ScreenGui")
gui.Name = "RatoMapScannerGui"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.DisplayOrder = 80
gui.Parent = playerGui

local main = Instance.new("Frame")
main.Name = "Main"
main.Size = UDim2.fromOffset(390, 610)
main.Position = UDim2.new(0.5, -195, 0.5, -305)
main.BackgroundColor3 = Color3.fromRGB(17, 21, 28)
main.BorderSizePixel = 0
main.Active = true
main.Parent = gui

local mainCorner = Instance.new("UICorner")
mainCorner.CornerRadius = UDim.new(0, 13)
mainCorner.Parent = main

local mainStroke = Instance.new("UIStroke")
mainStroke.Color = Color3.fromRGB(62, 76, 91)
mainStroke.Thickness = 1
mainStroke.Parent = main

local uiScale = Instance.new("UIScale")
uiScale.Parent = main

local header = Instance.new("Frame")
header.Name = "DragHeader"
header.Size = UDim2.new(1, 0, 0, 45)
header.BackgroundColor3 = Color3.fromRGB(24, 31, 41)
header.BorderSizePixel = 0
header.Active = true
header.Parent = main

local headerCorner = Instance.new("UICorner")
headerCorner.CornerRadius = UDim.new(0, 13)
headerCorner.Parent = header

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
    button.TextSize = 11
    button.TextColor3 = Color3.fromRGB(245, 247, 251)
    button.Parent = parent

    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, 8)
    corner.Parent = button
    return button
end

makeLabel(header, "RATO  /  MAP SCANNER", UDim2.fromOffset(15, 5), UDim2.fromOffset(285, 34), 15, Color3.fromRGB(245, 248, 252), Enum.Font.GothamBold)
makeLabel(header, "V4.0", UDim2.fromOffset(292, 8), UDim2.fromOffset(42, 27), 10, Color3.fromRGB(139, 164, 187), Enum.Font.GothamSemibold)
local closeButton = makeButton(header, "X", UDim2.new(1, -38, 0, 9), UDim2.fromOffset(27, 27), Color3.fromRGB(112, 54, 60))

local scroll = Instance.new("ScrollingFrame")
scroll.Name = "Content"
scroll.Position = UDim2.fromOffset(10, 52)
scroll.Size = UDim2.new(1, -20, 1, -62)
scroll.BackgroundTransparency = 1
scroll.BorderSizePixel = 0
scroll.ScrollBarThickness = 5
scroll.ScrollBarImageColor3 = Color3.fromRGB(93, 111, 133)
scroll.CanvasSize = UDim2.fromOffset(0, 790)
scroll.ScrollingDirection = Enum.ScrollingDirection.Y
scroll.Parent = main

local content = Instance.new("Frame")
content.Name = "ContentInner"
content.Size = UDim2.new(1, -5, 0, 790)
content.BackgroundTransparency = 1
content.Parent = scroll

local statusLabel = makeLabel(content, "Preparando scanner e indexando objetos...", UDim2.fromOffset(6, 0), UDim2.new(1, -12, 0, 24), 10, Color3.fromRGB(139, 202, 170), Enum.Font.GothamSemibold)
makeLabel(content, "VISTA SUPERIOR  /  X →  Z ↓  /  GRADE 20 STUDS", UDim2.fromOffset(6, 28), UDim2.new(1, -12, 0, 18), 9, Color3.fromRGB(164, 180, 199), Enum.Font.GothamBold)

local mapCanvas = Instance.new("Frame")
mapCanvas.Name = "MapCanvas"
mapCanvas.Position = UDim2.fromOffset(6, 50)
mapCanvas.Size = UDim2.new(1, -12, 0, 230)
mapCanvas.BackgroundColor3 = Color3.fromRGB(9, 13, 18)
mapCanvas.BorderSizePixel = 0
mapCanvas.ClipsDescendants = true
mapCanvas.Parent = content

local mapCorner = Instance.new("UICorner")
mapCorner.CornerRadius = UDim.new(0, 9)
mapCorner.Parent = mapCanvas

local mapStroke = Instance.new("UIStroke")
mapStroke.Color = Color3.fromRGB(46, 60, 77)
mapStroke.Parent = mapCanvas

local emptyMapLabel = makeLabel(mapCanvas, "Explore o navio e toque em ESCANEAR AREA", UDim2.new(0, 10, 0.5, -12), UDim2.new(1, -20, 0, 24), 11, Color3.fromRGB(101, 119, 140), Enum.Font.Gotham)
emptyMapLabel.TextXAlignment = Enum.TextXAlignment.Center

local prevLayerButton = makeButton(content, "◀ NIVEL", UDim2.fromOffset(6, 288), UDim2.fromOffset(88, 31))
local layerLabel = makeLabel(content, "NENHUM NIVEL", UDim2.fromOffset(101, 288), UDim2.new(1, -196, 0, 31), 10, Color3.fromRGB(219, 228, 239), Enum.Font.GothamSemibold)
layerLabel.TextXAlignment = Enum.TextXAlignment.Center
local nextLayerButton = makeButton(content, "NIVEL ▶", UDim2.new(1, -94, 0, 288), UDim2.fromOffset(88, 31))

local statsLabel = makeLabel(content, "Geometria: 0  |  Piso: 0  |  Marcadores: 0", UDim2.fromOffset(6, 322), UDim2.new(1, -12, 0, 26), 9, Color3.fromRGB(148, 166, 187))

makeLabel(content, "NOME DO MARCADOR  (Entrada, Escada, Motores, Bote...)", UDim2.fromOffset(6, 352), UDim2.new(1, -12, 0, 17), 9, Color3.fromRGB(164, 180, 199), Enum.Font.GothamSemibold)
local markNameBox = Instance.new("TextBox")
markNameBox.Position = UDim2.fromOffset(6, 372)
markNameBox.Size = UDim2.new(1, -12, 0, 32)
markNameBox.BackgroundColor3 = Color3.fromRGB(29, 37, 48)
markNameBox.BorderSizePixel = 0
markNameBox.Font = Enum.Font.Gotham
markNameBox.Text = "Entrada"
markNameBox.PlaceholderText = "Digite o nome deste local"
markNameBox.TextSize = 11
markNameBox.TextColor3 = Color3.fromRGB(240, 244, 249)
markNameBox.PlaceholderColor3 = Color3.fromRGB(126, 140, 158)
markNameBox.ClearTextOnFocus = false
markNameBox.Parent = content
local markBoxCorner = Instance.new("UICorner")
markBoxCorner.CornerRadius = UDim.new(0, 7)
markBoxCorner.Parent = markNameBox

local scanButton = makeButton(content, "ESCANEAR AREA", UDim2.fromOffset(6, 414), UDim2.new(0.5, -9, 0, 38), Color3.fromRGB(42, 105, 81))
local markButton = makeButton(content, "MARCAR POSICAO", UDim2.new(0.5, 3, 0, 414), UDim2.new(0.5, -9, 0, 38), Color3.fromRGB(52, 70, 94))
local exportButton = makeButton(content, "GERAR EXPORTACAO", UDim2.fromOffset(6, 458), UDim2.new(0.5, -9, 0, 38), Color3.fromRGB(52, 83, 129))
local clearButton = makeButton(content, "LIMPAR DADOS", UDim2.new(0.5, 3, 0, 458), UDim2.new(0.5, -9, 0, 38), Color3.fromRGB(103, 58, 64))

makeLabel(content, "EXPORTACAO JSON  /  COPIE TODAS AS PARTES", UDim2.fromOffset(6, 504), UDim2.new(1, -12, 0, 17), 9, Color3.fromRGB(164, 180, 199), Enum.Font.GothamSemibold)
local chunkLabel = makeLabel(content, "Nenhuma exportacao gerada", UDim2.fromOffset(6, 523), UDim2.new(1, -12, 0, 18), 9, Color3.fromRGB(135, 160, 187))

local reportBox = Instance.new("TextBox")
reportBox.Name = "JSONOutput"
reportBox.Position = UDim2.fromOffset(6, 545)
reportBox.Size = UDim2.new(1, -12, 0, 150)
reportBox.BackgroundColor3 = Color3.fromRGB(8, 11, 16)
reportBox.BorderSizePixel = 0
reportBox.Font = Enum.Font.Code
reportBox.Text = "O JSON aparecera aqui. Gere a exportacao depois de escanear algumas areas."
reportBox.TextSize = 9
reportBox.TextColor3 = Color3.fromRGB(207, 218, 232)
reportBox.TextXAlignment = Enum.TextXAlignment.Left
reportBox.TextYAlignment = Enum.TextYAlignment.Top
reportBox.TextWrapped = true
reportBox.MultiLine = true
reportBox.ClearTextOnFocus = false
reportBox.TextEditable = true
reportBox.Parent = content
local reportCorner = Instance.new("UICorner")
reportCorner.CornerRadius = UDim.new(0, 7)
reportCorner.Parent = reportBox

local previousChunkButton = makeButton(content, "◀ PARTE", UDim2.fromOffset(6, 705), UDim2.fromOffset(88, 34))
local copyChunkButton = makeButton(content, "COPIAR PARTE", UDim2.new(0.5, -48, 0, 705), UDim2.fromOffset(96, 34), Color3.fromRGB(43, 94, 112))
local nextChunkButton = makeButton(content, "PROXIMA ▶", UDim2.new(1, -94, 0, 705), UDim2.fromOffset(88, 34))

makeLabel(content, "Dica: caminhe por cada convés e escaneie em varios pontos. Azul = centro de scan; verde = piso amostrado; laranja = marcador. Areas nao carregadas nao aparecem.", UDim2.fromOffset(6, 745), UDim2.new(1, -12, 0, 35), 9, Color3.fromRGB(121, 141, 163))

-- Escala responsiva para telas estreitas.
local function updateScale()
    local camera = Workspace.CurrentCamera
    if not camera then
        return
    end
    local viewport = camera.ViewportSize
    local sx = math.max(0.62, math.min(1, (viewport.X - 16) / 390))
    local sy = math.max(0.62, math.min(1, (viewport.Y - 24) / 610))
    uiScale.Scale = math.min(sx, sy)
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
bindCameraViewport()
connect(Workspace:GetPropertyChangedSignal("CurrentCamera"), bindCameraViewport)

-- Arraste por toque ou mouse usando a barra superior.
local dragging = false
local dragInput = nil
local dragStart = nil
local startPosition = nil
connect(header.InputBegan, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragStart = input.Position
        startPosition = main.Position
        dragInput = input
    end
end)
connect(UserInputService.InputChanged, function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input == dragInput) then
        local delta = input.Position - dragStart
        main.Position = UDim2.new(
            startPosition.X.Scale,
            startPosition.X.Offset + delta.X,
            startPosition.Y.Scale,
            startPosition.Y.Offset + delta.Y
        )
    end
end)
connect(UserInputService.InputEnded, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = false
        dragInput = nil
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
    cacheObject(object)
    if object:IsA("BasePart") then
        cachedPartCount += 1
    end
end)
connect(Workspace.DescendantRemoving, function(object)
    if object:IsA("BasePart") and partCache[object] then
        partCache[object] = nil
        cachedPartCount = math.max(0, cachedPartCount - 1)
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
    local previousEntry = partEntriesByInstance[part]
    if previousEntry and previousEntry.key == key then
        return false
    end
    if partKeys[key] then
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
        -- Uma porta/estrutura movida nao fica duplicada em duas posicoes.
        partKeys[previousEntry.key] = nil
        for field, value in pairs(entry) do
            previousEntry[field] = value
        end
        partKeys[key] = true
        return false
    end

    if totalParts >= MAX_TOTAL_PARTS then
        return false
    end
    partKeys[key] = true
    partEntriesByInstance[part] = entry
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
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = excluded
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
                    local gx = math.floor(result.Position.X / step + 0.5)
                    local gz = math.floor(result.Position.Z / step + 0.5)
                    local key = string.format("%d|%d|%d", layer.id, gx, gz)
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

local function scanArea()
    if isScanning then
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
    scanButton.Text = "ESCANEANDO..."
    local center = root.Position
    local groundY, groundHit = detectGroundY(root)
    if not groundY then
        statusLabel.Text = "Piso nao detectado. Pise em uma superficie caminhavel."
        isScanning = false
        scanButton.Text = "ESCANEAR AREA"
        return
    end

    local layer = getOrCreateLayer(groundY)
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
                        and verticalGap <= SCAN_VERTICAL_RANGE then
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
        scanButton.Text = "ESCANEAR AREA"
        if isClosed then
            return
        end
        if not ok then
            statusLabel.Text = "Erro durante o scan. Verifique o console."
            warn("RatoMapScanner v4 scan error:", errorMessage)
            return
        end

        local addedParts = totalParts - beforeParts
        local addedSamples = totalFloorSamples - beforeSamples
        table.insert(scans, {
            scan = scanCount,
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
        statusLabel.Text = string.format(
            "Scan %d: +%d pecas / +%d pisos | %s",
            scanCount, addedParts, addedSamples, quality
        )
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
        version = "4.0",
        schemaVersion = 2,
        type = "manifest",
        exportId = tostring(os.time()) .. "-" .. tostring(scanCount) .. "-" .. tostring(totalParts),
        createdUtc = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        coordinateSystem = "Roblox world coordinates: X/Z horizontal, Y vertical. Geometry stores world AABB extents and original local size/rotation. Horizontal parts are drawn with Y rotation in preview.",
        floorLayering = "Layer IDs match a fixed anchor height within tolerance; centerY is an average. Floor samples are accepted only within FLOOR_LEVEL_TOLERANCE of the detected level.",
        gameName = game.Name,
        placeId = game.PlaceId,
        placeVersion = game.PlaceVersion,
        streamingEnabled = Workspace.StreamingEnabled,
        gravity = Workspace.Gravity,
        scanRadius = SCAN_RADIUS,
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
        cacheCountAtExport = cachedPartCount,
        schema = {
            geometry = "Each object: id=index, l=layerId, k=kind, x/y/z=center, hx/hz=world AABB half-extents, sx/sy/sz=local size, rx/ry/rz=Euler rotation degrees, yaw=mapRotation degrees, topAligned=whether horizontal preview uses oriented rectangle, n=name, c=class, sh=Part shape, an=Anchored, p=short path, m=material, cc=CanCollide, t=transparency.",
            floorSamples = "Each object: l=layerId, x/y/z=hit position, nx/ny/nz=surface normal, p=hit part name, m=material.",
            scans = "Each scan includes center, groundY, objectsChecked, objectsInRange, floorRays, floorHits, and newly stored item counts.",
        },
        note = "Client-visible/replicated geometry only. StreamingEnabled can leave unvisited areas absent. Raycast samples include collidable surfaces near the selected floor height. Geometry categories are heuristics, not a guaranteed architectural classification.",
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
            tool = "RatoMapScanner", version = "4.0", type = "geometry",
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
            tool = "RatoMapScanner", version = "4.0", type = "floor_samples",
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
            tool = "RatoMapScanner", version = "4.0", type = "markers",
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
    if #allParts == 0 and #floorSamples == 0 and #marks == 0 then
        statusLabel.Text = "Nada para exportar. Escaneie uma area primeiro."
        return
    end
    statusLabel.Text = "Preparando JSON em partes..."
    exportChunks = buildExportChunks()
    exportIndex = 1
    showExportChunk()
    statusLabel.Text = string.format("Exportacao pronta: %d partes JSON. Copie todas.", #exportChunks)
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

local function clearData()
    if isScanning then
        statusLabel.Text = "Aguarde o scan terminar antes de limpar."
        return
    end
    allParts = {}
    partKeys = {}
    partEntriesByInstance = {}
    floorSamples = {}
    floorKeys = {}
    marks = {}
    scans = {}
    layers = {}
    scanCount = 0
    totalParts = 0
    totalFloorSamples = 0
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
connect(closeButton.MouseButton1Click, function()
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
    statusLabel.Text = string.format("Scanner pronto. %d pecas locais indexadas.", cachedCount)
    print("RatoMapScanner v4.0 pronto. Explore, escaneie cada area e exporte todas as partes JSON.")
end)
