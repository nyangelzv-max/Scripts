--[[
    BLADE BALL - BB INSTINCT DETECTOR V7
    File: BB.lua
    Type: LocalScript

    Suggested location (in an experience you own):
      StarterPlayer > StarterPlayerScripts

    V7 additions:
      * Earlier, latency-aware manual JÁ alert with update-frame compensation.
      * Clearer ATENÇÃO / JÁ! status text and remaining-contact display.
      * More conservative one-way ping estimate, with a configurable cap.
      * Explicitly visual-only: no automated clicks or parry inputs.

    V6 additions:
      * Three-way tracking: highest threat, nearest ball, and locked target.
      * Selectable scan distances (150 / 300 / 500 studs).
      * ETA progress bar for the current predicted threat.
      * Motion-data quality indicator (initial / medium / high consistency).
      * Short attention-release grace period to reduce visual flicker.
      * Keyboard shortcuts for hitbox, prediction, tracking, and panel visibility.
      * Safer drag clamping and camera-resize handling.
      * Protected update loop with visible diagnostic error state.

    IMPORTANT:
      This is a client-side visual estimator. It cannot read the game's private
      target/decision logic or guarantee the server's exact hitbox/timing.
      It does not click, parry, automate input, or modify gameplay physics.
      Use it only in experiences where you are allowed to run your own scripts.
]]

--==============================================================
-- SERVICES
--==============================================================

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")
local Stats = game:GetService("Stats")

local LocalPlayer = Players.LocalPlayer
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")

--==============================================================
-- CONFIGURATION
--==============================================================

local CONFIG = {
    GUI_NAME = "BB_InstinctDetector",
    HITBOX_NAME = "BB_Instinct_Hitbox",

    BALL_NAME_HINTS = { "ball", "bladeball", "projectile" },
    FILTER_MODE = "AUTO", -- AUTO or NAME
    TRACK_MODE = "THREAT", -- THREAT, NEAREST, or LOCK
    RANGE_PRESETS = { 150, 300, 500 },
    RANGE_PRESET_INDEX = 3,

    MIN_BALL_SIZE = 0.7,
    MAX_BALL_SIZE = 18,
    MAX_TRACK_DISTANCE = 500,
    MAX_CANDIDATES = 1200,

    UPDATE_INTERVAL = 1 / 30,
    ATTENTION_TIME = 2.50,

    READY_TIME_DEFAULT = 0.12,
    READY_TIME = 0.12,
    READY_TIME_MIN = 0.08,
    READY_TIME_MAX = 0.28,
    READY_TIME_STEP = 0.01,
    READY_HYSTERESIS = 0.025,
    ATTENTION_RELEASE_GRACE = 0.10,

    PING_COMPENSATION = true,
    PING_FACTOR = 0.50, -- approximate one-way share of measured round-trip ping
    MAX_PING_COMPENSATION = 0.12,
    FRAME_COMPENSATION = true, -- account for the 30 Hz detector update interval
    PING_REFRESH_INTERVAL = 1.0,

    EXTRA_COLLISION_MARGIN = 0.25,
    MIN_RELATIVE_SPEED = 1.0,

    SHOW_HITBOX = true,
    HITBOX_TRANSPARENCY = 0.58,
    SHOW_PREDICTION = true,
}

local COLORS = {
    LIVRE = Color3.fromRGB(116, 128, 146),
    ATTENCAO = Color3.fromRGB(245, 181, 66),
    JA = Color3.fromRGB(54, 221, 132),
    PANEL = Color3.fromRGB(18, 21, 28),
    PANEL_ALT = Color3.fromRGB(26, 31, 40),
    INACTIVE = Color3.fromRGB(39, 44, 54),
    TEXT = Color3.fromRGB(240, 243, 249),
    MUTED = Color3.fromRGB(151, 160, 175),
    OUTLINE = Color3.fromRGB(74, 84, 101),
    CONTROL = Color3.fromRGB(48, 55, 68),
    BLUE = Color3.fromRGB(100, 170, 255),
    RED = Color3.fromRGB(235, 100, 100),
}

--==============================================================
-- CONNECTION AND CLEANUP MANAGEMENT
--==============================================================

local Connections = {}
local Destroyed = false
local Hitbox = nil
local Gui = nil
local PredictionMarker = nil
local PredictionBeam = nil
local PredictionBallAttachment = nil
local PredictionTargetAttachment = nil
local CurrentPredictionBall = nil
local LockedBall = nil

local function connect(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(Connections, connection)
    return connection
end

local function cleanup()
    if Destroyed then
        return
    end

    Destroyed = true

    for _, connection in ipairs(Connections) do
        if connection and connection.Connected then
            connection:Disconnect()
        end
    end
    table.clear(Connections)

    if Hitbox then
        Hitbox:Destroy()
        Hitbox = nil
    end

    if PredictionBeam then
        PredictionBeam:Destroy()
        PredictionBeam = nil
    end
    if PredictionBallAttachment then
        PredictionBallAttachment:Destroy()
        PredictionBallAttachment = nil
    end
    if PredictionTargetAttachment then
        PredictionTargetAttachment:Destroy()
        PredictionTargetAttachment = nil
    end
    if PredictionMarker then
        PredictionMarker:Destroy()
        PredictionMarker = nil
    end
    CurrentPredictionBall = nil
end

-- Remove a previous copy made by this script.
local previousGui = PlayerGui:FindFirstChild(CONFIG.GUI_NAME)
if previousGui then
    previousGui:Destroy()
end

local previousAdornment = Workspace:FindFirstChild(CONFIG.HITBOX_NAME)
if previousAdornment then
    previousAdornment:Destroy()
end

--==============================================================
-- UI HELPERS
--==============================================================

local function addCorner(instance, radius)
    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, radius)
    corner.Parent = instance
    return corner
end

local function addStroke(instance, color, transparency, thickness)
    local stroke = Instance.new("UIStroke")
    stroke.Color = color
    stroke.Transparency = transparency
    stroke.Thickness = thickness
    stroke.Parent = instance
    return stroke
end

local function makeText(parent, name, size, position, text, textSize, color)
    local label = Instance.new("TextLabel")
    label.Name = name
    label.Size = size
    label.Position = position
    label.BackgroundTransparency = 1
    label.Text = text
    label.TextColor3 = color or COLORS.TEXT
    label.TextSize = textSize or 11
    label.Font = Enum.Font.GothamBold
    label.TextXAlignment = Enum.TextXAlignment.Left
    label.TextYAlignment = Enum.TextYAlignment.Center
    label.Parent = parent
    return label
end

local function makeButton(parent, name, position, size, text, textSize)
    local button = Instance.new("TextButton")
    button.Name = name
    button.Position = position
    button.Size = size
    button.BackgroundColor3 = COLORS.CONTROL
    button.BorderSizePixel = 0
    button.AutoButtonColor = true
    button.Text = text
    button.TextColor3 = COLORS.TEXT
    button.TextSize = textSize or 11
    button.Font = Enum.Font.GothamBold
    button.Parent = parent
    addCorner(button, 6)
    return button
end

local function makeMetric(parent, name, title, x)
    local card = Instance.new("Frame")
    card.Name = name .. "Card"
    card.Position = UDim2.fromOffset(x, 0)
    card.Size = UDim2.fromOffset(81, 42)
    card.BackgroundColor3 = COLORS.PANEL_ALT
    card.BorderSizePixel = 0
    card.Parent = parent
    addCorner(card, 7)

    local titleLabel = makeText(
        card,
        "Label",
        UDim2.new(1, -10, 0, 14),
        UDim2.fromOffset(6, 3),
        title,
        8,
        COLORS.MUTED
    )

    local valueLabel = makeText(
        card,
        "Value",
        UDim2.new(1, -10, 0, 20),
        UDim2.fromOffset(6, 17),
        "--",
        12,
        COLORS.TEXT
    )

    return valueLabel
end

--==============================================================
-- GUI CREATION
--==============================================================

Gui = Instance.new("ScreenGui")
Gui.Name = CONFIG.GUI_NAME
Gui.ResetOnSpawn = false
Gui.IgnoreGuiInset = true
Gui.DisplayOrder = 50
Gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
Gui.Parent = PlayerGui

local Panel = Instance.new("Frame")
Panel.Name = "Panel"
Panel.AnchorPoint = Vector2.new(0.5, 0)
Panel.Size = UDim2.fromOffset(360, 263)
Panel.Position = UDim2.new(0.5, 0, 0, 72)
Panel.BackgroundColor3 = COLORS.PANEL
Panel.BorderSizePixel = 0
Panel.Parent = Gui
addCorner(Panel, 13)
addStroke(Panel, COLORS.OUTLINE, 0.32, 1)

local UIScale = Instance.new("UIScale")
UIScale.Name = "ResponsiveScale"
UIScale.Scale = 1
UIScale.Parent = Panel

local function updateScale()
    local camera = Workspace.CurrentCamera
    if camera then
        UIScale.Scale = math.clamp(camera.ViewportSize.X / 420, 0.78, 1)
    end
end
local cameraViewportConnection = nil
local function bindCurrentCamera()
    if cameraViewportConnection then
        cameraViewportConnection:Disconnect()
        cameraViewportConnection = nil
    end

    local camera = Workspace.CurrentCamera
    if camera then
        cameraViewportConnection = connect(
            camera:GetPropertyChangedSignal("ViewportSize"),
            updateScale
        )
    end
    updateScale()
end

bindCurrentCamera()
connect(Workspace:GetPropertyChangedSignal("CurrentCamera"), bindCurrentCamera)

local Header = Instance.new("Frame")
Header.Name = "Header"
Header.Size = UDim2.new(1, -16, 0, 27)
Header.Position = UDim2.fromOffset(8, 4)
Header.BackgroundTransparency = 1
Header.Active = true
Header.Parent = Panel

local Title = makeText(
    Header,
    "Title",
    UDim2.new(1, -70, 1, 0),
    UDim2.fromOffset(2, 0),
    "BB  /  INSTINCT DETECTOR",
    11,
    COLORS.TEXT
)
Title.Active = true

local MinimizeButton = makeButton(
    Header,
    "Minimize",
    UDim2.new(1, -56, 0, 1),
    UDim2.fromOffset(25, 24),
    "—",
    12
)

local CloseButton = makeButton(
    Header,
    "Close",
    UDim2.new(1, -27, 0, 1),
    UDim2.fromOffset(25, 24),
    "×",
    14
)
CloseButton.BackgroundColor3 = Color3.fromRGB(91, 45, 50)

local StatusText = makeText(
    Panel,
    "Status",
    UDim2.new(1, -18, 0, 15),
    UDim2.fromOffset(9, 31),
    "INICIANDO SCANNER",
    9,
    COLORS.MUTED
)
StatusText.TextXAlignment = Enum.TextXAlignment.Center

local Bar = Instance.new("Frame")
Bar.Name = "StateBar"
Bar.Size = UDim2.new(1, -18, 0, 31)
Bar.Position = UDim2.fromOffset(9, 49)
Bar.BackgroundTransparency = 1
Bar.Parent = Panel

local BarLayout = Instance.new("UIListLayout")
BarLayout.FillDirection = Enum.FillDirection.Horizontal
BarLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
BarLayout.VerticalAlignment = Enum.VerticalAlignment.Center
BarLayout.Padding = UDim.new(0, 5)
BarLayout.SortOrder = Enum.SortOrder.LayoutOrder
BarLayout.Parent = Bar

local StateDefinitions = {
    { key = "LIVRE", label = "LIVRE", color = COLORS.LIVRE },
    { key = "ATTENCAO", label = "ATENÇÃO", color = COLORS.ATTENCAO },
    { key = "JA", label = "JÁ!", color = COLORS.JA },
}

local StateLabels = {}
for index, definition in ipairs(StateDefinitions) do
    local label = Instance.new("TextLabel")
    label.Name = definition.key
    label.LayoutOrder = index
    label.Size = UDim2.new(1 / 3, -4, 1, 0)
    label.BackgroundColor3 = COLORS.INACTIVE
    label.BorderSizePixel = 0
    label.Text = definition.label
    label.TextColor3 = COLORS.MUTED
    label.TextSize = 11
    label.Font = Enum.Font.GothamBold
    label.Parent = Bar
    addCorner(label, 7)
    StateLabels[definition.key] = label
end

local MetricRow = Instance.new("Frame")
MetricRow.Name = "Metrics"
MetricRow.Size = UDim2.new(1, -18, 0, 42)
MetricRow.Position = UDim2.fromOffset(9, 85)
MetricRow.BackgroundTransparency = 1
MetricRow.Parent = Panel

local EtaValue = makeMetric(MetricRow, "ETA", "CONTATO", 0)
local DistanceValue = makeMetric(MetricRow, "Distance", "DISTÂNCIA", 86)
local SpeedValue = makeMetric(MetricRow, "Speed", "VELOCIDADE", 172)
local PingValue = makeMetric(MetricRow, "Ping", "PING", 258)

local MinusButton = makeButton(
    Panel,
    "TimingMinus",
    UDim2.fromOffset(9, 134),
    UDim2.fromOffset(25, 25),
    "−",
    13
)

local TimingText = makeText(
    Panel,
    "TimingValue",
    UDim2.fromOffset(67, 25),
    UDim2.fromOffset(36, 134),
    "JÁ: 0.12s",
    9,
    COLORS.TEXT
)
TimingText.TextXAlignment = Enum.TextXAlignment.Center

local PlusButton = makeButton(
    Panel,
    "TimingPlus",
    UDim2.fromOffset(106, 134),
    UDim2.fromOffset(25, 25),
    "+",
    13
)

local HitboxButton = makeButton(
    Panel,
    "HitboxToggle",
    UDim2.fromOffset(138, 134),
    UDim2.fromOffset(68, 25),
    "HITBOX ON",
    9
)

local ScanButton = makeButton(
    Panel,
    "ScanToggle",
    UDim2.fromOffset(211, 134),
    UDim2.fromOffset(58, 25),
    "SCAN ON",
    9
)

local TrackButton = makeButton(
    Panel,
    "TrackMode",
    UDim2.fromOffset(274, 134),
    UDim2.fromOffset(77, 25),
    "AMEAÇA",
    9
)

local ResetButton = makeButton(
    Panel,
    "Reset",
    UDim2.fromOffset(9, 165),
    UDim2.fromOffset(68, 25),
    "RESET",
    9
)

local FilterButton = makeButton(
    Panel,
    "Filter",
    UDim2.fromOffset(83, 165),
    UDim2.fromOffset(82, 25),
    "FILTRO: AUTO",
    8
)

local DetailsButton = makeButton(
    Panel,
    "DetailsToggle",
    UDim2.fromOffset(171, 165),
    UDim2.fromOffset(74, 25),
    "DETALHES",
    8
)

local SummaryText = makeText(
    Panel,
    "Summary",
    UDim2.fromOffset(104, 25),
    UDim2.fromOffset(250, 165),
    "BOLAS: 0",
    8,
    COLORS.MUTED
)
SummaryText.TextXAlignment = Enum.TextXAlignment.Right

local PredictionButton = makeButton(
    Panel,
    "PredictionToggle",
    UDim2.fromOffset(9, 195),
    UDim2.fromOffset(82, 25),
    "PRED ON",
    9
)

local ModeButton = makeButton(
    Panel,
    "ReactionMode",
    UDim2.fromOffset(97, 195),
    UDim2.fromOffset(105, 25),
    "MODO: EQUILÍBRIO",
    8
)

local TargetInfo = makeText(
    Panel,
    "TargetInfo",
    UDim2.fromOffset(142, 25),
    UDim2.fromOffset(211, 195),
    "ALVO: --",
    8,
    COLORS.MUTED
)
TargetInfo.TextXAlignment = Enum.TextXAlignment.Right
TargetInfo.TextTruncate = Enum.TextTruncate.AtEnd

local RangeButton = makeButton(
    Panel,
    "RangePreset",
    UDim2.fromOffset(9, 225),
    UDim2.fromOffset(88, 25),
    "ALCANCE: 500",
    8
)

local AlignmentValue = makeText(
    Panel,
    "AlignmentValue",
    UDim2.fromOffset(105, 25),
    UDim2.fromOffset(102, 225),
    "ALINHAMENTO: --",
    8,
    COLORS.MUTED
)

local QualityValue = makeText(
    Panel,
    "QualityValue",
    UDim2.fromOffset(145, 25),
    UDim2.fromOffset(210, 225),
    "LEITURA: --",
    8,
    COLORS.MUTED
)
QualityValue.TextXAlignment = Enum.TextXAlignment.Right

local CountdownTrack = Instance.new("Frame")
CountdownTrack.Name = "CountdownTrack"
CountdownTrack.Size = UDim2.new(1, -18, 0, 6)
CountdownTrack.Position = UDim2.fromOffset(9, 254)
CountdownTrack.BackgroundColor3 = COLORS.INACTIVE
CountdownTrack.BorderSizePixel = 0
CountdownTrack.ClipsDescendants = true
CountdownTrack.Parent = Panel
addCorner(CountdownTrack, 4)

local CountdownFill = Instance.new("Frame")
CountdownFill.Name = "CountdownFill"
CountdownFill.Size = UDim2.new(0, 0, 1, 0)
CountdownFill.BackgroundColor3 = COLORS.LIVRE
CountdownFill.BorderSizePixel = 0
CountdownFill.Parent = CountdownTrack
addCorner(CountdownFill, 4)

local DetailsText = makeText(
    Panel,
    "Diagnostics",
    UDim2.new(1, -18, 0, 48),
    UDim2.fromOffset(9, 267),
    "MODO: AMEAÇA | FILTRO: AUTO\nJANELA: 0.12s | COMPENSAÇÃO: 0.00s",
    8,
    COLORS.MUTED
)
DetailsText.TextYAlignment = Enum.TextYAlignment.Top
DetailsText.TextWrapped = true
DetailsText.Visible = false

local RestoreButton = makeButton(
    Gui,
    "Restore",
    UDim2.new(0.5, -62, 0, 72),
    UDim2.fromOffset(124, 34),
    "BB  /  ABRIR",
    10
)
RestoreButton.AnchorPoint = Vector2.new(0.5, 0)
RestoreButton.Position = UDim2.new(0.5, 0, 0, 72)
RestoreButton.Visible = false
RestoreButton.BackgroundColor3 = COLORS.PANEL
addStroke(RestoreButton, COLORS.OUTLINE, 0.2, 1)

--==============================================================
-- STATE DISPLAY
--==============================================================

local CurrentState = nil
local function setState(state, eta, detail)
    if CurrentState ~= state then
        CurrentState = state
        for _, definition in ipairs(StateDefinitions) do
            local label = StateLabels[definition.key]
            local active = definition.key == state
            label.BackgroundColor3 = active and definition.color or COLORS.INACTIVE
            label.TextColor3 = active and Color3.new(1, 1, 1) or COLORS.MUTED
        end
    end

    if state == "LIVRE" then
        StatusText.Text = detail or "SEM AMEAÇA"
    elseif state == "JA" then
        if eta ~= nil then
            StatusText.Text = string.format(
                "JÁ! CLIQUE AGORA  |  %.2fs",
                math.max(0, eta)
            )
        else
            StatusText.Text = "JÁ! CLIQUE AGORA"
        end
    elseif eta ~= nil then
        StatusText.Text = string.format(
            "ATENÇÃO  |  CONTATO: %.2fs",
            math.max(0, eta)
        )
    else
        StatusText.Text = detail or "TRAJETÓRIA PRÓXIMA"
    end

    StatusText.TextColor3 = COLORS[state] or COLORS.MUTED
    if Hitbox then
        Hitbox.Color3 = COLORS[state] or COLORS.LIVRE
    end
end

local function refreshTimingText()
    TimingText.Text = string.format("JÁ: %.2fs", CONFIG.READY_TIME)
end
refreshTimingText()

local ReactionPresets = {
    { key = "PRECISE", label = "PRECISÃO", value = 0.08 },
    { key = "BALANCED", label = "EQUILÍBRIO", value = 0.12 },
    { key = "EARLY", label = "ANTECIPADO", value = 0.18 },
}
local ReactionPresetIndex = 2
local ReactionMode = "BALANCED"

local function refreshReactionModeText()
    if ReactionMode == "MANUAL" then
        ModeButton.Text = "MODO: MANUAL"
    else
        ModeButton.Text = "MODO: " .. ReactionPresets[ReactionPresetIndex].label
    end
end
refreshReactionModeText()

--==============================================================
-- DRAGGING: TOUCH + MOUSE
--==============================================================

local dragging = false
local dragInput = nil
local dragStart = nil
local panelStart = nil

connect(Header.InputBegan, function(input)
    local inputType = input.UserInputType
    if inputType == Enum.UserInputType.MouseButton1 or inputType == Enum.UserInputType.Touch then
        dragging = true
        dragInput = input
        dragStart = input.Position
        panelStart = Panel.Position
    end
end)

connect(UserInputService.InputChanged, function(input)
    if not dragging then
        return
    end

    local inputType = input.UserInputType
    if inputType ~= Enum.UserInputType.MouseMovement and inputType ~= Enum.UserInputType.Touch then
        return
    end

    local delta = input.Position - dragStart
    Panel.Position = UDim2.new(
        panelStart.X.Scale,
        panelStart.X.Offset + delta.X,
        panelStart.Y.Scale,
        panelStart.Y.Offset + delta.Y
    )

    local camera = Workspace.CurrentCamera
    if camera then
        local viewport = camera.ViewportSize
        local halfWidth = Panel.AbsoluteSize.X * 0.5
        local panelHeight = Panel.AbsoluteSize.Y
        local maxX = math.max(0, viewport.X * 0.5 - halfWidth)
        local xOffset = math.clamp(Panel.Position.X.Offset, -maxX, maxX)
        local yOffset = math.clamp(
            Panel.Position.Y.Offset,
            0,
            math.max(0, viewport.Y - panelHeight)
        )
        Panel.Position = UDim2.new(0.5, xOffset, 0, yOffset)
    end
end)

connect(UserInputService.InputEnded, function(input)
    if input == dragInput then
        dragging = false
        dragInput = nil
    end
end)

connect(MinimizeButton.Activated, function()
    Panel.Visible = false
    RestoreButton.Visible = true
end)

connect(RestoreButton.Activated, function()
    RestoreButton.Visible = false
    Panel.Visible = true
end)

connect(CloseButton.Activated, function()
    cleanup()
    if Gui and Gui.Parent then
        Gui:Destroy()
    end
end)

connect(UserInputService.InputBegan, function(input, gameProcessed)
    if gameProcessed then
        return
    end
    if input.KeyCode == Enum.KeyCode.RightShift then
        if Panel.Visible then
            Panel.Visible = false
            RestoreButton.Visible = true
        else
            RestoreButton.Visible = false
            Panel.Visible = true
        end
    elseif input.KeyCode == Enum.KeyCode.H then
        CONFIG.SHOW_HITBOX = not CONFIG.SHOW_HITBOX
        HitboxButton.Text = CONFIG.SHOW_HITBOX and "HITBOX ON" or "HITBOX OFF"
        if not CONFIG.SHOW_HITBOX and Hitbox then
            Hitbox.Visible = false
            Hitbox.Adornee = nil
        end
    elseif input.KeyCode == Enum.KeyCode.P then
        CONFIG.SHOW_PREDICTION = not CONFIG.SHOW_PREDICTION
        PredictionButton.Text = CONFIG.SHOW_PREDICTION and "PRED ON" or "PRED OFF"
        if not CONFIG.SHOW_PREDICTION then
            if PredictionBeam then PredictionBeam.Enabled = false end
            if PredictionMarker then PredictionMarker.Transparency = 1 end
        end
    elseif input.KeyCode == Enum.KeyCode.T then
        CONFIG.TRACK_MODE = CONFIG.TRACK_MODE == "THREAT" and "NEAREST"
            or (CONFIG.TRACK_MODE == "NEAREST" and "LOCK" or "THREAT")
        LockedBall = nil
        TrackButton.Text = CONFIG.TRACK_MODE == "THREAT" and "AMEAÇA"
            or (CONFIG.TRACK_MODE == "NEAREST" and "PRÓXIMA" or "TRAVAR ALVO")
    end
end)

--==============================================================
-- VISUAL HITBOX
--==============================================================

Hitbox = Instance.new("SphereHandleAdornment")
Hitbox.Name = CONFIG.HITBOX_NAME
Hitbox.Color3 = COLORS.LIVRE
Hitbox.Transparency = CONFIG.HITBOX_TRANSPARENCY
Hitbox.AlwaysOnTop = true
Hitbox.ZIndex = 8
Hitbox.Visible = false
Hitbox.Parent = Workspace

-- Prediction marker and beam are local visual aids only. They do not
-- change the ball, character, collision, or server-side gameplay state.
PredictionMarker = Instance.new("Part")
PredictionMarker.Name = "BB_PredictionMarker"
PredictionMarker.Shape = Enum.PartType.Ball
PredictionMarker.Size = Vector3.new(0.9, 0.9, 0.9)
PredictionMarker.Material = Enum.Material.Neon
PredictionMarker.Color = COLORS.ATTENCAO
PredictionMarker.Transparency = 0.18
PredictionMarker.Anchored = true
PredictionMarker.CanCollide = false
PredictionMarker.CanTouch = false
PredictionMarker.CanQuery = false
PredictionMarker.CastShadow = false
PredictionMarker.Locked = true
PredictionMarker.Parent = Workspace

PredictionTargetAttachment = Instance.new("Attachment")
PredictionTargetAttachment.Name = "BB_PredictionTarget"
PredictionTargetAttachment.Parent = PredictionMarker

PredictionBeam = Instance.new("Beam")
PredictionBeam.Name = "BB_PredictionPath"
PredictionBeam.Attachment1 = PredictionTargetAttachment
PredictionBeam.Width0 = 0.10
PredictionBeam.Width1 = 0.045
PredictionBeam.FaceCamera = true
PredictionBeam.LightEmission = 0.7
PredictionBeam.Transparency = NumberSequence.new(0.22)
PredictionBeam.Color = ColorSequence.new(COLORS.ATTENCAO)
PredictionBeam.Enabled = false
PredictionBeam.Parent = Workspace

local function hidePrediction()
    if PredictionBeam then
        PredictionBeam.Enabled = false
        PredictionBeam.Attachment0 = nil
    end
    if PredictionMarker then
        PredictionMarker.Transparency = 1
    end
    if PredictionBallAttachment then
        PredictionBallAttachment:Destroy()
        PredictionBallAttachment = nil
    end
    CurrentPredictionBall = nil
end

local function updatePrediction(ball, velocity, eta, state)
    if not CONFIG.SHOW_PREDICTION or not ball or not ball.Parent
        or not velocity or eta == nil or not PredictionMarker or not PredictionBeam then
        hidePrediction()
        return
    end

    if CurrentPredictionBall ~= ball then
        if PredictionBallAttachment then
            PredictionBallAttachment:Destroy()
            PredictionBallAttachment = nil
        end

        CurrentPredictionBall = ball
        PredictionBallAttachment = Instance.new("Attachment")
        PredictionBallAttachment.Name = "BB_PredictionOrigin"
        PredictionBallAttachment.Parent = ball
        PredictionBeam.Attachment0 = PredictionBallAttachment
    end

    PredictionMarker.Position = ball.Position + velocity * math.max(0, eta)
    PredictionMarker.Transparency = 0.18
    PredictionMarker.Color = COLORS[state] or COLORS.ATTENCAO
    PredictionBeam.Color = ColorSequence.new(COLORS[state] or COLORS.ATTENCAO)
    PredictionBeam.Enabled = PredictionBallAttachment ~= nil
end

local function hideHitbox()
    if Hitbox then
        Hitbox.Visible = false
        Hitbox.Adornee = nil
    end
end

connect(HitboxButton.Activated, function()
    CONFIG.SHOW_HITBOX = not CONFIG.SHOW_HITBOX
    HitboxButton.Text = CONFIG.SHOW_HITBOX and "HITBOX ON" or "HITBOX OFF"
    if not CONFIG.SHOW_HITBOX then
        hideHitbox()
    end
end)

connect(PredictionButton.Activated, function()
    CONFIG.SHOW_PREDICTION = not CONFIG.SHOW_PREDICTION
    PredictionButton.Text = CONFIG.SHOW_PREDICTION and "PRED ON" or "PRED OFF"
    if not CONFIG.SHOW_PREDICTION then
        hidePrediction()
    end
end)

--==============================================================
-- PLAYER CHARACTER FILTER
--==============================================================

local function isCharacterPart(part)
    local ancestor = part
    while ancestor and ancestor ~= Workspace do
        if ancestor:IsA("Model") and Players:GetPlayerFromCharacter(ancestor) then
            return true
        end
        ancestor = ancestor.Parent
    end
    return false
end

--==============================================================
-- BALL DISCOVERY
--==============================================================

local Candidates = setmetatable({}, { __mode = "k" })
local BallMotion = setmetatable({}, { __mode = "k" })
local CandidateCount = 0

local function hasBallHint(instance)
    local node = instance
    for _ = 1, 4 do
        if not node then
            break
        end

        local name = string.lower(node.Name)
        for _, hint in ipairs(CONFIG.BALL_NAME_HINTS) do
            if string.find(name, hint, 1, true) then
                return true
            end
        end
        node = node.Parent
    end
    return false
end

local function isNearlySpherical(part)
    local largest = math.max(part.Size.X, part.Size.Y, part.Size.Z)
    local smallest = math.min(part.Size.X, part.Size.Y, part.Size.Z)
    if smallest <= 0 then
        return false
    end
    return largest / smallest <= 1.45
end

local function isPlausibleBall(instance)
    if not instance:IsA("BasePart") or isCharacterPart(instance) then
        return false
    end

    local largest = math.max(instance.Size.X, instance.Size.Y, instance.Size.Z)
    local smallest = math.min(instance.Size.X, instance.Size.Y, instance.Size.Z)

    if largest < CONFIG.MIN_BALL_SIZE or largest > CONFIG.MAX_BALL_SIZE or smallest < 0.2 then
        return false
    end

    if CONFIG.FILTER_MODE == "NAME" then
        return hasBallHint(instance)
    end

    local isBallShape = instance:IsA("Part") and instance.Shape == Enum.PartType.Ball
    return hasBallHint(instance) or isBallShape or isNearlySpherical(instance)
end

local function registerCandidate(instance)
    if Candidates[instance] then
        return
    end
    if CandidateCount >= CONFIG.MAX_CANDIDATES then
        return
    end
    if isPlausibleBall(instance) then
        Candidates[instance] = true
        CandidateCount += 1
    end
end

local function unregisterCandidate(instance)
    if LockedBall == instance then
        LockedBall = nil
    end
    if Candidates[instance] then
        Candidates[instance] = nil
        CandidateCount = math.max(0, CandidateCount - 1)
    end
    BallMotion[instance] = nil
end

local function rebuildCandidates()
    table.clear(Candidates)
    table.clear(BallMotion)
    CandidateCount = 0
    LockedBall = nil

    for _, object in ipairs(Workspace:GetDescendants()) do
        registerCandidate(object)
    end
end

-- Initial scan once; thereafter track additions/removals incrementally.
rebuildCandidates()
connect(Workspace.DescendantAdded, registerCandidate)
connect(Workspace.DescendantRemoving, unregisterCandidate)

connect(FilterButton.Activated, function()
    CONFIG.FILTER_MODE = CONFIG.FILTER_MODE == "AUTO" and "NAME" or "AUTO"
    FilterButton.Text = "FILTRO: " .. CONFIG.FILTER_MODE
    rebuildCandidates()
end)

--==============================================================
-- PING ESTIMATE (CACHED)
--==============================================================

local CachedPingMs = nil
local CachedPingCompensation = 0
local LastPingRead = 0

local function refreshPing(now)
    if not CONFIG.PING_COMPENSATION then
        CachedPingCompensation = 0
        return
    end

    if now - LastPingRead < CONFIG.PING_REFRESH_INTERVAL then
        return
    end
    LastPingRead = now

    local success, pingMs = pcall(function()
        return Stats.Network.ServerStatsItem["Data Ping"]:GetValue()
    end)

    if success and type(pingMs) == "number" then
        CachedPingMs = pingMs
        local estimatedOneWay = (pingMs / 1000) * CONFIG.PING_FACTOR
        CachedPingCompensation = math.clamp(
            estimatedOneWay,
            0,
            CONFIG.MAX_PING_COMPENSATION
        )
    end
end

--==============================================================
-- BALL VELOCITY ESTIMATION
--==============================================================

local function getBallVelocity(ball, now)
    local physicalVelocity = ball.AssemblyLinearVelocity
    local previous = BallMotion[ball]
    local sampledVelocity = nil

    if previous then
        local elapsed = now - previous.time
        if elapsed >= 0.01 and elapsed <= 0.45 then
            sampledVelocity = (ball.Position - previous.position) / elapsed
        end
    end

    local velocity
    local quality = "INICIAL"

    if physicalVelocity.Magnitude >= CONFIG.MIN_RELATIVE_SPEED then
        velocity = physicalVelocity
        if sampledVelocity and sampledVelocity.Magnitude >= CONFIG.MIN_RELATIVE_SPEED then
            local agreement = physicalVelocity.Unit:Dot(sampledVelocity.Unit)
            quality = agreement >= 0.75 and "ALTA" or "MÉDIA"
        else
            quality = "MÉDIA"
        end
    elseif sampledVelocity and sampledVelocity.Magnitude >= CONFIG.MIN_RELATIVE_SPEED then
        if previous and previous.velocity
            and previous.velocity.Magnitude >= CONFIG.MIN_RELATIVE_SPEED then
            velocity = previous.velocity:Lerp(sampledVelocity, 0.55)
        else
            velocity = sampledVelocity
        end
        quality = "MÉDIA"
    else
        velocity = Vector3.zero
    end

    BallMotion[ball] = {
        position = ball.Position,
        time = now,
        velocity = velocity,
        quality = quality,
    }

    return velocity, quality
end

--==============================================================
-- PREDICTED CONTACT: MOVING BALL VS EXPANDED PLAYER BOX
--==============================================================

local function calculateImpactTime(ball, root, ballVelocity)
    local ballRadius = math.max(ball.Size.X, ball.Size.Y, ball.Size.Z) * 0.5
    local margin = ballRadius + CONFIG.EXTRA_COLLISION_MARGIN

    -- Approximate the player's current oriented root box.
    local relativePosition = root.CFrame:PointToObjectSpace(ball.Position)
    local relativeVelocityWorld = ballVelocity - root.AssemblyLinearVelocity
    local relativeVelocity = root.CFrame:VectorToObjectSpace(relativeVelocityWorld)
    local halfSize = root.Size * 0.5 + Vector3.new(margin, margin, margin)

    local positions = { relativePosition.X, relativePosition.Y, relativePosition.Z }
    local velocities = { relativeVelocity.X, relativeVelocity.Y, relativeVelocity.Z }
    local extents = { halfSize.X, halfSize.Y, halfSize.Z }

    local entryTime = 0
    local exitTime = CONFIG.ATTENTION_TIME

    for axis = 1, 3 do
        local position = positions[axis]
        local velocity = velocities[axis]
        local extent = extents[axis]

        if math.abs(velocity) < 0.0001 then
            if position < -extent or position > extent then
                return nil
            end
        else
            local first = (-extent - position) / velocity
            local second = (extent - position) / velocity

            if first > second then
                first, second = second, first
            end

            entryTime = math.max(entryTime, first)
            exitTime = math.min(exitTime, second)

            if entryTime > exitTime then
                return nil
            end
        end
    end

    if exitTime < 0 or entryTime > CONFIG.ATTENTION_TIME then
        return nil
    end

    return math.max(0, entryTime)
end

--==============================================================
-- PLAYER ROOT + SMALL UTILITY FUNCTIONS
--==============================================================

local function getRootPart()
    local character = LocalPlayer.Character
    if not character then
        return nil
    end

    local humanoid = character:FindFirstChildOfClass("Humanoid")
    if humanoid and humanoid.Health <= 0 then
        return nil
    end

    return character:FindFirstChild("HumanoidRootPart")
end

local function formatDistance(distance)
    if distance == nil then
        return "--"
    end
    return string.format("%.0f", distance)
end

local function formatSpeed(speed)
    if speed == nil then
        return "--"
    end
    return string.format("%.0f", speed)
end

local function calculateApproachAlignment(ball, root, velocity)
    if not ball or not root or not velocity then
        return nil
    end

    local toPlayer = root.Position - ball.Position
    if toPlayer.Magnitude < 0.001 then
        return 100
    end

    local relativeVelocity = velocity - root.AssemblyLinearVelocity
    if relativeVelocity.Magnitude < 0.001 then
        return 0
    end

    local alignment = relativeVelocity.Unit:Dot(toPlayer.Unit)
    return math.clamp(alignment, 0, 1) * 100
end

--==============================================================
-- CONTROL BUTTONS
--==============================================================

local CurrentStateForHysteresis = "LIVRE"
local LastThreatSeenAt = nil

connect(MinusButton.Activated, function()
    CONFIG.READY_TIME = math.clamp(
        CONFIG.READY_TIME - CONFIG.READY_TIME_STEP,
        CONFIG.READY_TIME_MIN,
        CONFIG.READY_TIME_MAX
    )
    ReactionMode = "MANUAL"
    refreshTimingText()
    refreshReactionModeText()
end)

connect(PlusButton.Activated, function()
    CONFIG.READY_TIME = math.clamp(
        CONFIG.READY_TIME + CONFIG.READY_TIME_STEP,
        CONFIG.READY_TIME_MIN,
        CONFIG.READY_TIME_MAX
    )
    ReactionMode = "MANUAL"
    refreshTimingText()
    refreshReactionModeText()
end)

connect(ModeButton.Activated, function()
    ReactionPresetIndex += 1
    if ReactionPresetIndex > #ReactionPresets then
        ReactionPresetIndex = 1
    end

    local preset = ReactionPresets[ReactionPresetIndex]
    ReactionMode = preset.key
    CONFIG.READY_TIME = preset.value
    refreshTimingText()
    refreshReactionModeText()
end)

local ScanEnabled = true
connect(ScanButton.Activated, function()
    ScanEnabled = not ScanEnabled
    ScanButton.Text = ScanEnabled and "SCAN ON" or "SCAN OFF"
    ScanButton.BackgroundColor3 = ScanEnabled and COLORS.CONTROL or Color3.fromRGB(91, 55, 55)
    if not ScanEnabled then
        hideHitbox()
        hidePrediction()
        CurrentStateForHysteresis = "LIVRE"
        LastThreatSeenAt = nil
        setState("LIVRE", nil, "SCANNER PAUSADO")
        EtaValue.Text = "--"
    end
end)

local TrackModes = {
    { key = "THREAT", label = "AMEAÇA" },
    { key = "NEAREST", label = "PRÓXIMA" },
    { key = "LOCK", label = "TRAVAR ALVO" },
}

local function refreshTrackButton()
    for _, mode in ipairs(TrackModes) do
        if mode.key == CONFIG.TRACK_MODE then
            TrackButton.Text = mode.label
            return
        end
    end
end
refreshTrackButton()

connect(TrackButton.Activated, function()
    local currentIndex = 1
    for index, mode in ipairs(TrackModes) do
        if mode.key == CONFIG.TRACK_MODE then
            currentIndex = index
            break
        end
    end
    currentIndex = currentIndex % #TrackModes + 1
    CONFIG.TRACK_MODE = TrackModes[currentIndex].key
    LockedBall = nil
    refreshTrackButton()
end)

local function refreshRangeButton()
    RangeButton.Text = string.format("ALCANCE: %d", CONFIG.MAX_TRACK_DISTANCE)
end
refreshRangeButton()

connect(RangeButton.Activated, function()
    CONFIG.RANGE_PRESET_INDEX = CONFIG.RANGE_PRESET_INDEX % #CONFIG.RANGE_PRESETS + 1
    CONFIG.MAX_TRACK_DISTANCE = CONFIG.RANGE_PRESETS[CONFIG.RANGE_PRESET_INDEX]
    LockedBall = nil
    refreshRangeButton()
end)

connect(ResetButton.Activated, function()
    CONFIG.READY_TIME = CONFIG.READY_TIME_DEFAULT
    CONFIG.TRACK_MODE = "THREAT"
    CONFIG.FILTER_MODE = "AUTO"
    CONFIG.RANGE_PRESET_INDEX = 3
    CONFIG.MAX_TRACK_DISTANCE = CONFIG.RANGE_PRESETS[CONFIG.RANGE_PRESET_INDEX]
    LockedBall = nil
    CONFIG.SHOW_HITBOX = true
    CONFIG.SHOW_PREDICTION = true
    CONFIG.PING_COMPENSATION = true
    ScanEnabled = true
    ReactionPresetIndex = 2
    ReactionMode = "BALANCED"
    CurrentStateForHysteresis = "LIVRE"
    LastThreatSeenAt = nil

    refreshTimingText()
    refreshReactionModeText()
    refreshTrackButton()
    refreshRangeButton()
    FilterButton.Text = "FILTRO: AUTO"
    HitboxButton.Text = "HITBOX ON"
    PredictionButton.Text = "PRED ON"
    ScanButton.Text = "SCAN ON"
    ScanButton.BackgroundColor3 = COLORS.CONTROL
    rebuildCandidates()
end)

local DetailsVisible = false
connect(DetailsButton.Activated, function()
    DetailsVisible = not DetailsVisible
    DetailsText.Visible = DetailsVisible
    DetailsButton.Text = DetailsVisible and "OCULTAR" or "DETALHES"
    Panel.Size = UDim2.fromOffset(360, DetailsVisible and 320 or 263)
end)

--==============================================================
-- MAIN DETECTION UPDATE
--==============================================================

local function update()
    if Destroyed or not Gui.Parent then
        return
    end

    if not ScanEnabled then
        hideHitbox()
        hidePrediction()
        EtaValue.Text = "--"
        DistanceValue.Text = "--"
        SpeedValue.Text = "--"
        TargetInfo.Text = "ALVO: --"
        AlignmentValue.Text = "ALINHAMENTO: --"
        QualityValue.Text = "LEITURA: --"
        CountdownFill.Size = UDim2.new(0, 0, 1, 0)
        SummaryText.Text = "PAUSADO"
        return
    end

    local now = os.clock()
    refreshPing(now)

    local root = getRootPart()
    if not root then
        hideHitbox()
        hidePrediction()
        EtaValue.Text = "--"
        DistanceValue.Text = "--"
        SpeedValue.Text = "--"
        PingValue.Text = CachedPingMs and string.format("%.0fms", CachedPingMs) or "--"
        SummaryText.Text = "AGUARDANDO"
        TargetInfo.Text = "ALVO: --"
        AlignmentValue.Text = "ALINHAMENTO: --"
        QualityValue.Text = "LEITURA: --"
        CountdownFill.Size = UDim2.new(0, 0, 1, 0)
        setState("LIVRE", nil, "AGUARDANDO JOGADOR")
        return
    end

    local bestThreatBall = nil
    local bestThreatEta = nil
    local nearestBall = nil
    local nearestDistance = math.huge
    local threatCount = 0
    local frameVelocities = {}
    local validCount = 0

    for ball in pairs(Candidates) do
        if not ball.Parent or not ball:IsA("BasePart") or isCharacterPart(ball) then
            unregisterCandidate(ball)
        else
            local offset = ball.Position - root.Position
            local distance = offset.Magnitude

            if distance <= CONFIG.MAX_TRACK_DISTANCE then
                validCount += 1

                local velocity = getBallVelocity(ball, now)
                frameVelocities[ball] = velocity

                if distance < nearestDistance then
                    nearestDistance = distance
                    nearestBall = ball
                end

                local eta = calculateImpactTime(ball, root, velocity)
                if eta ~= nil and eta <= CONFIG.ATTENTION_TIME then
                    threatCount += 1
                    if bestThreatEta == nil or eta < bestThreatEta then
                        bestThreatEta = eta
                        bestThreatBall = ball
                    end
                end
            end
        end
    end

    local selectedBall
    if CONFIG.TRACK_MODE == "NEAREST" then
        selectedBall = nearestBall
    elseif CONFIG.TRACK_MODE == "LOCK" then
        if LockedBall and LockedBall.Parent then
            local lockedDistance = (LockedBall.Position - root.Position).Magnitude
            if lockedDistance <= CONFIG.MAX_TRACK_DISTANCE and Candidates[LockedBall] then
                selectedBall = LockedBall
            end
        end
        if not selectedBall then
            selectedBall = bestThreatBall or nearestBall
            LockedBall = selectedBall
        end
    else
        selectedBall = bestThreatBall or nearestBall
    end

    local selectedDistance = nil
    local selectedSpeed = nil

    if selectedBall and selectedBall.Parent then
        selectedDistance = (selectedBall.Position - root.Position).Magnitude
        local selectedVelocity = frameVelocities[selectedBall]
        selectedSpeed = selectedVelocity and selectedVelocity.Magnitude or 0

        if CONFIG.SHOW_HITBOX then
            local radius = math.max(
                selectedBall.Size.X,
                selectedBall.Size.Y,
                selectedBall.Size.Z
            ) * 0.5

            Hitbox.Adornee = selectedBall
            Hitbox.Radius = radius + CONFIG.EXTRA_COLLISION_MARGIN
            Hitbox.Visible = true
        else
            hideHitbox()
        end
    else
        hideHitbox()
    end

    EtaValue.Text = bestThreatEta and string.format("%.2fs", math.max(0, bestThreatEta)) or "--"
    DistanceValue.Text = formatDistance(selectedDistance)
    SpeedValue.Text = formatSpeed(selectedSpeed) 
    PingValue.Text = CachedPingMs and string.format("%.0fms", CachedPingMs) or "--"
    SummaryText.Text = string.format("BOLAS: %d  |  RISCO: %d", validCount, threatCount)

    -- READY_TIME is the user-selected reaction lead. Add an estimate of
    -- one-way network delay and one detector update interval so the visual
    -- alert is not delayed by the sampling loop itself.
    local frameCompensation = CONFIG.FRAME_COMPENSATION
        and CONFIG.UPDATE_INTERVAL or 0
    local readyThreshold = CONFIG.READY_TIME
        + CachedPingCompensation
        + frameCompensation
    local nextState = "LIVRE"

    if bestThreatEta ~= nil then
        if CurrentStateForHysteresis == "JA"
            and bestThreatEta <= readyThreshold + CONFIG.READY_HYSTERESIS then
            nextState = "JA"
        elseif bestThreatEta <= readyThreshold then
            nextState = "JA"
        else
            nextState = "ATTENCAO"
        end
        LastThreatSeenAt = now
    elseif CurrentStateForHysteresis == "ATTENCAO"
        and LastThreatSeenAt
        and now - LastThreatSeenAt <= CONFIG.ATTENTION_RELEASE_GRACE then
        nextState = "ATTENCAO"
    end

    CurrentStateForHysteresis = nextState
    setState(nextState, bestThreatEta)

    if bestThreatEta ~= nil then
        local progress = math.clamp(1 - (bestThreatEta / CONFIG.ATTENTION_TIME), 0, 1)
        CountdownFill.Size = UDim2.new(progress, 0, 1, 0)
        CountdownFill.BackgroundColor3 = COLORS[nextState] or COLORS.ATTENCAO
    else
        CountdownFill.Size = UDim2.new(0, 0, 1, 0)
        CountdownFill.BackgroundColor3 = COLORS.LIVRE
    end

    local predictionVelocity = bestThreatBall and frameVelocities[bestThreatBall] or nil
    updatePrediction(bestThreatBall, predictionVelocity, bestThreatEta, nextState)

    local targetBall = selectedBall
    local targetName = targetBall and string.sub(targetBall.Name, 1, 15) or "--"
    local alignment = targetBall and frameVelocities[targetBall]
        and calculateApproachAlignment(targetBall, root, frameVelocities[targetBall]) or nil

    if alignment ~= nil then
        TargetInfo.Text = string.format("ALVO: %s  %d%%", targetName, math.floor(alignment + 0.5))
        AlignmentValue.Text = string.format("ALINHAMENTO: %d%%", math.floor(alignment + 0.5))
    else
        TargetInfo.Text = "ALVO: " .. targetName
        AlignmentValue.Text = "ALINHAMENTO: --"
    end

    local motionInfo = targetBall and BallMotion[targetBall] or nil
    local quality = motionInfo and motionInfo.quality or "--"
    QualityValue.Text = "LEITURA: " .. quality
    QualityValue.TextColor3 = quality == "ALTA" and COLORS.JA
        or (quality == "MÉDIA" and COLORS.ATTENCAO or COLORS.MUTED)

    local trackingText = CONFIG.TRACK_MODE == "THREAT" and "AMEAÇA MAIS PRÓXIMA"
        or (CONFIG.TRACK_MODE == "NEAREST" and "BOLA MAIS PRÓXIMA" or "ALVO FIXADO")
    local selectedName = selectedBall and string.sub(selectedBall.Name, 1, 24) or "--"
    DetailsText.Text = string.format(
        "RASTREAMENTO: %s | FILTRO: %s | ALCANCE: %dst\nALVO: %s | ALINHAMENTO: %s | JÁ: %.2fs | PING COMP.: %.3fs | FRAME: %.3fs | RISCO: %d",
        trackingText,
        CONFIG.FILTER_MODE,
        CONFIG.MAX_TRACK_DISTANCE,
        selectedName,
        alignment and string.format("%.0f%%", alignment) or "--",
        CONFIG.READY_TIME,
        CachedPingCompensation,
        frameCompensation,
        threatCount
    )
end

--==============================================================
-- MAIN LOOP + FINAL CLEANUP
--==============================================================

local accumulator = 0
connect(RunService.Heartbeat, function(deltaTime)
    accumulator += deltaTime
    if accumulator >= CONFIG.UPDATE_INTERVAL then
        accumulator %= CONFIG.UPDATE_INTERVAL
        local ok, err = pcall(update)
        if not ok and not Destroyed then
            StatusText.Text = "ERRO DE LEITURA"
            StatusText.TextColor3 = COLORS.RED
            warn("[BB Instinct Detector] Update error: " .. tostring(err))
        end
    end
end)

connect(Gui.Destroying, cleanup)
connect(script.Destroying, function()
    cleanup()
    if Gui and Gui.Parent then
        Gui:Destroy()
    end
end)

setState("LIVRE", nil, "INICIANDO SCANNER")
task.defer(update)
