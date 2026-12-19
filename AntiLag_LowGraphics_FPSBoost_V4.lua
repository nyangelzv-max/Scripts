--[[
    ANTI-LAG / LOW GRAPHICS / FPS BOOST UI
    Version: 4.0.0
    Platform: Roblox client (LocalScript or compatible client-side Luau environment)

    What it does:
      * Creates a draggable, resizable, mobile-friendly optimization panel.
      * Disables selected visual effects locally (particles, post effects, lights, etc.).
      * Offers Balanced, Low and Extreme presets.
      * Measures approximate client FPS and Roblox memory usage.
      * Restores original values when an option is turned off or the panel is closed.
      * Uses incremental depth-first scans to avoid allocating one huge descendant array.
      * Coalesces scans and processes new instances in bounded batches.
      * Restores only properties that still match values applied by this script.
      * Stops queue work when all optimizations are disabled.
      * Measures rendered frames with PreRender and samples memory once per second.
      * Keeps the window on-screen and adapts navigation to narrow screens.

    Important:
      * This is a client-side visual optimizer. It does not change server/game logic,
        network latency, the device's hardware limits or the Roblox engine's FPS cap.
      * Roblox protects the internal graphics-quality setting from ordinary scripts.
        Change the Roblox Graphics Mode/Quality in the official in-game settings if needed.
      * Some games use visual effects to communicate gameplay information. Extreme mode
        may hide useful visual cues. Use the toggles individually when necessary.
]]

--// Services ---------------------------------------------------------------
local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local Stats = game:GetService("Stats")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
if not RunService:IsClient() then
    warn("[AntiLag] Este script precisa ser executado no cliente.")
    return
end

if not LocalPlayer then
    warn("[AntiLag] LocalPlayer was not found. Run this on the client.")
    return
end

--// Configuration ----------------------------------------------------------
local CONFIG = {
    GuiName = "AntiLagLowGraphicsUI",
    Version = "4.0.0",
    MinWidth = 280,
    MinHeight = 320,
    MaxWidth = 620,
    MaxHeight = 560,
    ScanBatchSize = 150,
    MonitorInterval = 1,
}

local COLORS = {
    Background = Color3.fromRGB(13, 16, 22),
    Surface = Color3.fromRGB(20, 25, 34),
    Surface2 = Color3.fromRGB(27, 33, 44),
    Surface3 = Color3.fromRGB(35, 43, 56),
    Stroke = Color3.fromRGB(54, 65, 82),
    Text = Color3.fromRGB(238, 243, 250),
    Muted = Color3.fromRGB(145, 158, 177),
    Accent = Color3.fromRGB(94, 166, 255),
    AccentDark = Color3.fromRGB(47, 112, 190),
    Green = Color3.fromRGB(77, 190, 133),
    Red = Color3.fromRGB(224, 91, 91),
}

--// Helpers -----------------------------------------------------------------
local function safeGet(object, property)
    local ok, value = pcall(function()
        return object[property]
    end)
    if ok then
        return value
    end
    return nil
end

local function safeSet(object, property, value)
    return pcall(function()
        object[property] = value
    end)
end

local function make(className, properties, parent)
    local object = Instance.new(className)
    for property, value in pairs(properties or {}) do
        pcall(function()
            object[property] = value
        end)
    end
    if parent then
        object.Parent = parent
    end
    return object
end

local function addCorner(object, radius)
    make("UICorner", { CornerRadius = UDim.new(0, radius or 10) }, object)
end

local function addStroke(object, color, transparency, thickness)
    make("UIStroke", {
        Color = color or COLORS.Stroke,
        Transparency = transparency or 0,
        Thickness = thickness or 1,
    }, object)
end

local function addPadding(object, left, right, top, bottom)
    make("UIPadding", {
        PaddingLeft = UDim.new(0, left or 0),
        PaddingRight = UDim.new(0, right or 0),
        PaddingTop = UDim.new(0, top or 0),
        PaddingBottom = UDim.new(0, bottom or 0),
    }, object)
end

local function makeLabel(parent, text, size, color, font, name)
    return make("TextLabel", {
        Name = name or "Label",
        BackgroundTransparency = 1,
        Text = text or "",
        TextColor3 = color or COLORS.Text,
        TextSize = size or 13,
        Font = font or Enum.Font.Gotham,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextYAlignment = Enum.TextYAlignment.Center,
        BorderSizePixel = 0,
    }, parent)
end

local function makeButton(parent, text, size, background)
    local button = make("TextButton", {
        AutoButtonColor = false,
        BackgroundColor3 = background or COLORS.Surface3,
        BorderSizePixel = 0,
        Size = size or UDim2.fromOffset(100, 34),
        Text = text or "Button",
        TextColor3 = COLORS.Text,
        TextSize = 12,
        Font = Enum.Font.GothamMedium,
    }, parent)
    addCorner(button, 8)
    addStroke(button, COLORS.Stroke, 0.45, 1)
    return button
end

--// Remove an older copy ----------------------------------------------------
local function getGuiParent()
    -- gethui is available in some client-side Luau environments. It is not a
    -- Roblox API, so the script safely falls back to PlayerGui.
    local getHuiFunction = gethui
    if typeof(getHuiFunction) == "function" then
        local ok, hiddenGui = pcall(getHuiFunction)
        if ok and hiddenGui then
            return hiddenGui
        end
    end

    local playerGui = LocalPlayer:FindFirstChildOfClass("PlayerGui")
        or LocalPlayer:WaitForChild("PlayerGui", 10)
    return playerGui
end

local GuiParent = getGuiParent()
if not GuiParent then
    warn("[AntiLag] Could not find a GUI container.")
    return
end

local oldGui = GuiParent:FindFirstChild(CONFIG.GuiName)
if oldGui then
    local cleanupBridge = oldGui:FindFirstChild("CleanupBridge")
    if cleanupBridge and cleanupBridge:IsA("BindableFunction") then
        pcall(function()
            cleanupBridge:Invoke()
        end)
    else
        -- Backward compatibility with version 1.0.0, which used a legacy cleanup hook.
        local legacyCleanup = _G and _G.__AntiLagCleanup
        if typeof(legacyCleanup) == "function" then
            pcall(legacyCleanup)
        end
    end
    oldGui:Destroy()
end

--// Optimization state and reversible snapshots ---------------------------
local activePresetName = nil
local refreshPresetButtons -- assigned after the preset controls are created

local state = {
    shadows = false,
    particles = false,
    trails = false,
    postEffects = false,
    lights = false,
    atmosphere = false,
    simpleMaterials = false,
}

-- saved[feature][instance] = { original = {}, applied = {} }
-- Weak keys avoid keeping removed map instances alive just because they were optimized.
local saved = {}
local scanVersion = 0
local connections = {}
local destroyed = false
local lastScanCount = 0
local lastScanDuration = 0
local scanInProgress = false
local cancelPendingQueue -- forward declaration; defined with the dynamic-instance queue
local syncDescendantListeners -- connected only while an optimization is active
local cleanup -- forward declaration; Settings uses it before it is assigned

local function getSnapshot(feature, object)
    saved[feature] = saved[feature] or setmetatable({}, { __mode = "k" })
    local snapshot = saved[feature][object]
    if not snapshot then
        snapshot = { original = {}, applied = {} }
        saved[feature][object] = snapshot
    end
    return snapshot
end

local function rememberAndSet(feature, object, property, newValue)
    if not object then
        return
    end

    local okParent, parent = pcall(function()
        return object.Parent
    end)
    if not okParent or parent == nil then
        return
    end

    local snapshot = getSnapshot(feature, object)
    if snapshot.original[property] == nil then
        local originalValue = safeGet(object, property)
        if originalValue == nil then
            return
        end
        snapshot.original[property] = originalValue
    end
    snapshot.applied[property] = newValue

    -- Avoid unnecessary property writes when the requested value is already set.
    if safeGet(object, property) ~= newValue then
        safeSet(object, property, newValue)
    end
end

local function restoreFeature(feature)
    local featureSnapshot = saved[feature]
    if not featureSnapshot then
        return
    end

    for object, snapshot in pairs(featureSnapshot) do
        for property, originalValue in pairs(snapshot.original) do
            local currentValue = safeGet(object, property)
            local appliedValue = snapshot.applied[property]
            -- Restore only if the value still matches ours. This preserves newer
            -- values assigned by the game or another local system while optimized.
            if currentValue == appliedValue then
                safeSet(object, property, originalValue)
            end
        end
    end

    saved[feature] = setmetatable({}, { __mode = "k" })
end

local function hasActiveOptions()
    for _, enabled in pairs(state) do
        if enabled then
            return true
        end
    end
    return false
end

local function restoreAll()
    scanVersion += 1
    scanInProgress = false
    if cancelPendingQueue then
        cancelPendingQueue()
    end

    for feature in pairs(saved) do
        restoreFeature(feature)
    end
    for feature in pairs(state) do
        state[feature] = false
    end
    if syncDescendantListeners then
        syncDescendantListeners()
    end
end

local function applyToInstance(object)
    if not object or safeGet(object, "Parent") == nil then
        return
    end

    -- Cache the common BasePart test so Extreme mode does not repeat it.
    local isBasePart = false
    if state.shadows or state.simpleMaterials then
        isBasePart = object:IsA("BasePart")
    end

    if state.shadows and isBasePart then
        rememberAndSet("shadows", object, "CastShadow", false)
    end

    if state.particles and (object:IsA("ParticleEmitter") or object:IsA("Smoke")
        or object:IsA("Fire") or object:IsA("Sparkles")) then
        rememberAndSet("particles", object, "Enabled", false)
    end

    if state.trails and (object:IsA("Trail") or object:IsA("Beam")) then
        rememberAndSet("trails", object, "Enabled", false)
    end

    if state.postEffects and object:IsA("PostEffect") then
        rememberAndSet("postEffects", object, "Enabled", false)
    end

    if state.lights and (object:IsA("PointLight") or object:IsA("SpotLight")
        or object:IsA("SurfaceLight")) then
        rememberAndSet("lights", object, "Enabled", false)
    end

    if state.atmosphere then
        if object:IsA("Atmosphere") then
            rememberAndSet("atmosphere", object, "Density", 0)
            rememberAndSet("atmosphere", object, "Haze", 0)
            rememberAndSet("atmosphere", object, "Glare", 0)
        elseif object:IsA("Clouds") then
            rememberAndSet("atmosphere", object, "Enabled", false)
        end
    end

    if state.simpleMaterials and isBasePart then
        rememberAndSet("simpleMaterials", object, "Material", Enum.Material.Plastic)
        rememberAndSet("simpleMaterials", object, "Reflectance", 0)
    end
end

local scanWorkerRunning = false

local function scanContainer(container, thisScan, scanned)
    -- Depth-first traversal keeps only the current branch/sibling frontier in
    -- memory instead of allocating a table containing every descendant at once.
    local ok, firstChildren = pcall(function()
        return container:GetChildren()
    end)
    if not ok then
        return false, scanned
    end

    local stack = firstChildren
    while #stack > 0 do
        if thisScan ~= scanVersion or destroyed or not hasActiveOptions() then
            return false, scanned
        end

        local object = stack[#stack]
        stack[#stack] = nil

        if object and safeGet(object, "Parent") ~= nil then
            applyToInstance(object)
            scanned += 1

            local childrenOk, children = pcall(function()
                return object:GetChildren()
            end)
            if childrenOk then
                -- Reverse insertion preserves the natural child order in the DFS.
                for index = #children, 1, -1 do
                    stack[#stack + 1] = children[index]
                end
            end
        end

        if scanned > 0 and scanned % CONFIG.ScanBatchSize == 0 then
            task.wait()
        end
    end

    return thisScan == scanVersion and not destroyed and hasActiveOptions(), scanned
end

local function scanWorld()
    scanVersion += 1
    if scanWorkerRunning or destroyed or not hasActiveOptions() then
        return
    end

    scanWorkerRunning = true
    scanInProgress = true
    task.spawn(function()
        -- One worker coalesces requests. A superseded pass stops at its next
        -- batch boundary and restarts using the newest set of enabled options.
        while not destroyed do
            if not hasActiveOptions() then
                break
            end

            local thisScan = scanVersion
            local startedAt = os.clock()
            local scanned = 0
            local workspaceOk
            local lightingOk = false

            workspaceOk, scanned = scanContainer(Workspace, thisScan, scanned)
            if workspaceOk and thisScan == scanVersion and not destroyed and hasActiveOptions() then
                lightingOk, scanned = scanContainer(Lighting, thisScan, scanned)
            end

            if workspaceOk and lightingOk and thisScan == scanVersion and not destroyed then
                lastScanCount = scanned
                lastScanDuration = os.clock() - startedAt
                print(string.format(
                    "[AntiLag] Varredura concluída: %d instâncias em %.2f s.",
                    scanned,
                    lastScanDuration
                ))
                break
            end

            if thisScan == scanVersion or destroyed or not hasActiveOptions() then
                break
            end
            -- A newer request arrived while yielding: restart with latest state.
        end

        scanInProgress = false
        scanWorkerRunning = false
    end)
end

-- Newly added instances are processed in bounded batches. When all options are
-- disabled, the listener exits immediately without creating unnecessary work.
local pendingInstances = {}
local pendingSet = setmetatable({}, { __mode = "k" })
local pendingHead = 1
local pendingTail = 0
local pendingWorkerRunning = false

cancelPendingQueue = function()
    table.clear(pendingInstances)
    table.clear(pendingSet)
    pendingHead = 1
    pendingTail = 0
end

local function queueNewInstance(object)
    if destroyed or not hasActiveOptions() or not object or pendingSet[object] then
        return
    end

    pendingSet[object] = true
    pendingTail += 1
    pendingInstances[pendingTail] = object

    if pendingWorkerRunning then
        return
    end

    pendingWorkerRunning = true
    task.spawn(function()
        local processed = 0
        while pendingHead <= pendingTail and not destroyed and hasActiveOptions() do
            local queuedObject = pendingInstances[pendingHead]
            pendingInstances[pendingHead] = nil
            pendingHead += 1
            pendingSet[queuedObject] = nil

            if queuedObject and safeGet(queuedObject, "Parent") ~= nil then
                applyToInstance(queuedObject)
            end

            processed += 1
            if processed % CONFIG.ScanBatchSize == 0 then
                task.wait()
            end
        end

        if not hasActiveOptions() or destroyed then
            cancelPendingQueue()
        elseif pendingHead > pendingTail then
            cancelPendingQueue()
        end
        pendingWorkerRunning = false
    end)
end

local function setOption(option, enabled, skipScan)
    if state[option] == nil then
        return
    end

    local newState = enabled == true
    if state[option] == newState then
        return
    end

    state[option] = newState
    if not skipScan and syncDescendantListeners then
        -- Attach listeners before the initial scan so objects created during
        -- that scan cannot slip through the gap.
        syncDescendantListeners()
    end

    if newState then
        -- Lighting is a Service, not a descendant of itself.
        if option == "shadows" then
            rememberAndSet("shadows", Lighting, "GlobalShadows", false)
        end
        if not skipScan then
            scanWorld()
        end
    else
        restoreFeature(option)
        if not hasActiveOptions() then
            scanVersion += 1
            if cancelPendingQueue then
                cancelPendingQueue()
            end
        end
    end

end

local PRESETS = {
    Balanced = {
        shadows = true,
        particles = false,
        trails = false,
        postEffects = false,
        lights = false,
        atmosphere = false,
        simpleMaterials = false,
    },
    Low = {
        shadows = true,
        particles = true,
        trails = true,
        postEffects = true,
        lights = false,
        atmosphere = true,
        simpleMaterials = false,
    },
    Extreme = {
        shadows = true,
        particles = true,
        trails = true,
        postEffects = true,
        lights = true,
        atmosphere = true,
        simpleMaterials = true,
    },
}

local function applyPreset(presetName)
    local preset = PRESETS[presetName]
    if not preset then
        return false
    end

    local needsScan = false
    for option, enabled in pairs(preset) do
        local previous = state[option]
        setOption(option, enabled, true)
        if enabled and previous ~= true then
            needsScan = true
        end
    end

    if syncDescendantListeners then
        syncDescendantListeners()
    end

    -- One consolidated scan is cheaper than starting a scan for every option.
    if needsScan then
        scanWorld()
    elseif not hasActiveOptions() then
        scanVersion += 1
    end
    print("[AntiLag] Perfil aplicado: " .. presetName)
    return true
end

--// GUI ---------------------------------------------------------------------
local ScreenGui = make("ScreenGui", {
    Name = CONFIG.GuiName,
    ResetOnSpawn = false,
    IgnoreGuiInset = true,
    ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
    DisplayOrder = 999,
}, GuiParent)

local cleanupBridge = make("BindableFunction", { Name = "CleanupBridge" }, ScreenGui)
cleanupBridge.OnInvoke = function()
    if cleanup then
        cleanup()
    end
    return true
end

local camera = Workspace.CurrentCamera
local viewport = camera and camera.ViewportSize or Vector2.new(800, 600)

local function getWindowLimits(viewportSize)
    local availableWidth = math.max(120, viewportSize.X - 12)
    local availableHeight = math.max(120, viewportSize.Y - 12)
    local minWidth = math.min(CONFIG.MinWidth, availableWidth)
    local maxWidth = math.max(minWidth, math.min(CONFIG.MaxWidth, availableWidth))
    local minHeight = math.min(CONFIG.MinHeight, availableHeight)
    local maxHeight = math.max(minHeight, math.min(CONFIG.MaxHeight, availableHeight))
    return minWidth, maxWidth, minHeight, maxHeight
end

local initialMinWidth, initialMaxWidth, initialMinHeight, initialMaxHeight = getWindowLimits(viewport)
local initialWidth = math.clamp(viewport.X - 24, initialMinWidth, initialMaxWidth)
local initialHeight = math.clamp(viewport.Y - 44, initialMinHeight, initialMaxHeight)
local sidebarWidth = math.clamp(math.floor(initialWidth * 0.25), 64, 104)

local Main = make("Frame", {
    Name = "Main",
    AnchorPoint = Vector2.new(0.5, 0.5),
    Position = UDim2.fromScale(0.5, 0.5),
    Size = UDim2.fromOffset(initialWidth, initialHeight),
    BackgroundColor3 = COLORS.Background,
    BorderSizePixel = 0,
    ClipsDescendants = true,
}, ScreenGui)
local rootScale = make("UIScale", { Scale = 1 }, Main)
addCorner(Main, 14)
addStroke(Main, COLORS.Stroke, 0.12, 1)

local Topbar = make("Frame", {
    Name = "Topbar",
    Size = UDim2.new(1, 0, 0, 48),
    BackgroundColor3 = COLORS.Surface,
    BorderSizePixel = 0,
    Active = true,
}, Main)
addPadding(Topbar, 14, 10, 0, 0)

local Title = makeLabel(Topbar, "ANTILAG  /  PERFORMANCE", 13, COLORS.Text, Enum.Font.GothamBold, "Title")
Title.Position = UDim2.fromOffset(0, 5)
Title.Size = UDim2.new(1, -82, 0, 20)

local Subtitle = makeLabel(Topbar, "LOW GRAPHICS  •  CLIENT OPTIMIZER", 9, COLORS.Muted, Enum.Font.Gotham, "Subtitle")
Subtitle.Position = UDim2.fromOffset(0, 25)
Subtitle.Size = UDim2.new(1, -82, 0, 13)

local MinimizeButton = makeButton(Topbar, "–", UDim2.fromOffset(28, 28), COLORS.Surface2)
MinimizeButton.Position = UDim2.new(1, -66, 0, 10)
MinimizeButton.TextSize = 18

local CloseButton = makeButton(Topbar, "×", UDim2.fromOffset(28, 28), COLORS.Surface2)
CloseButton.Position = UDim2.new(1, -32, 0, 10)
CloseButton.TextSize = 18

-- Dedicated drag region leaves minimize/close buttons fully clickable.
local DragArea = make("TextButton", {
    Name = "DragArea",
    Position = UDim2.fromOffset(0, 0),
    Size = UDim2.new(1, -72, 1, 0),
    BackgroundTransparency = 1,
    BorderSizePixel = 0,
    Text = "",
    AutoButtonColor = false,
    Active = true,
    ZIndex = 5,
}, Topbar)

local Body = make("Frame", {
    Name = "Body",
    Position = UDim2.fromOffset(0, 48),
    Size = UDim2.new(1, 0, 1, -48),
    BackgroundTransparency = 1,
}, Main)

local Sidebar = make("Frame", {
    Name = "Sidebar",
    Size = UDim2.new(0, sidebarWidth, 1, 0),
    BackgroundColor3 = COLORS.Surface,
    BorderSizePixel = 0,
}, Body)
addPadding(Sidebar, 8, 8, 12, 8)

local NavLayout = make("UIListLayout", {
    Padding = UDim.new(0, 7),
    SortOrder = Enum.SortOrder.LayoutOrder,
}, Sidebar)

local Content = make("Frame", {
    Name = "Content",
    Position = UDim2.new(0, sidebarWidth, 0, 0),
    Size = UDim2.new(1, -sidebarWidth, 1, 0),
    BackgroundTransparency = 1,
}, Body)

local Pages = {}
local NavButtons = {}
local NavSymbols = {}
local activePage = "Home"

local function createPage(name)
    local page = make("ScrollingFrame", {
        Name = name,
        Size = UDim2.fromScale(1, 1),
        BackgroundTransparency = 1,
        BorderSizePixel = 0,
        ScrollBarThickness = 3,
        ScrollBarImageColor3 = COLORS.Accent,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y,
        Visible = false,
    }, Content)
    addPadding(page, 12, 12, 12, 14)
    local layout = make("UIListLayout", {
        Padding = UDim.new(0, 9),
        SortOrder = Enum.SortOrder.LayoutOrder,
    }, page)
    Pages[name] = page
    return page
end

local function createNavButton(name, symbol, order)
    local button = makeButton(Sidebar, symbol .. "  " .. name, UDim2.new(1, 0, 0, 34), COLORS.Surface2)
    button.LayoutOrder = order
    button.TextXAlignment = Enum.TextXAlignment.Left
    button.TextSize = 11
    addPadding(button, 8, 4, 0, 0)
    NavButtons[name] = button
    NavSymbols[name] = symbol
    return button
end

local HomePage = createPage("Home")
local GraphicsPage = createPage("Graphics")
local SettingsPage = createPage("Settings")
local AboutPage = createPage("About")

createNavButton("Home", "⌂", 1)
createNavButton("Graphics", "▦", 2)
createNavButton("Settings", "⚙", 3)
createNavButton("About", "i", 4)

local function showPage(name)
    if not Pages[name] then
        return
    end
    activePage = name
    for pageName, page in pairs(Pages) do
        page.Visible = pageName == name
    end
    for buttonName, button in pairs(NavButtons) do
        local selected = buttonName == name
        local compact = Main.AbsoluteSize.X / math.max(rootScale.Scale, 0.1) < 350
        button.Text = compact and NavSymbols[buttonName] or (NavSymbols[buttonName] .. "  " .. buttonName)
        button.BackgroundColor3 = selected and COLORS.AccentDark or COLORS.Surface2
        button.TextColor3 = selected and Color3.new(1, 1, 1) or COLORS.Muted
        button.TextXAlignment = compact and Enum.TextXAlignment.Center or Enum.TextXAlignment.Left
    end
end

--// Reusable UI components --------------------------------------------------
local function section(parent, title, description)
    local wrap = make("Frame", {
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
        Size = UDim2.new(1, 0, 0, description and 56 or 34),
        AutomaticSize = Enum.AutomaticSize.Y,
    }, parent)
    addCorner(wrap, 9)
    addStroke(wrap, COLORS.Stroke, 0.55, 1)
    addPadding(wrap, 10, 10, 8, 8)

    local heading = makeLabel(wrap, title, 12, COLORS.Text, Enum.Font.GothamBold)
    heading.Size = UDim2.new(1, 0, 0, 17)

    if description then
        local desc = makeLabel(wrap, description, 10, COLORS.Muted, Enum.Font.Gotham)
        desc.Position = UDim2.fromOffset(0, 19)
        desc.Size = UDim2.new(1, 0, 0, 28)
        desc.TextWrapped = true
        desc.TextYAlignment = Enum.TextYAlignment.Top
    end
    return wrap
end

local function makeStatCard(parent, title, initialValue)
    local card = make("Frame", {
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
        Size = UDim2.new(0.5, -5, 0, 70),
    }, parent)
    addCorner(card, 9)
    addStroke(card, COLORS.Stroke, 0.55, 1)
    addPadding(card, 10, 8, 8, 8)

    local name = makeLabel(card, title, 10, COLORS.Muted, Enum.Font.GothamMedium)
    name.Size = UDim2.new(1, 0, 0, 16)
    local value = makeLabel(card, initialValue, 21, COLORS.Text, Enum.Font.GothamBold)
    value.Position = UDim2.fromOffset(0, 23)
    value.Size = UDim2.new(1, 0, 0, 28)
    return value
end

local StatusText -- assigned on the Home page before the toggle callbacks can be used

local function makeToggle(parent, title, description, option)
    local row = make("Frame", {
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
        Size = UDim2.new(1, 0, 0, description and 58 or 46),
    }, parent)
    addCorner(row, 9)
    addStroke(row, COLORS.Stroke, 0.6, 1)
    addPadding(row, 10, 9, 0, 0)

    local heading = makeLabel(row, title, 11, COLORS.Text, Enum.Font.GothamMedium)
    heading.Position = UDim2.fromOffset(0, description and 9 or 0)
    heading.Size = UDim2.new(1, -62, 0, 18)

    if description then
        local desc = makeLabel(row, description, 9, COLORS.Muted, Enum.Font.Gotham)
        desc.Position = UDim2.fromOffset(0, 29)
        desc.Size = UDim2.new(1, -62, 0, 17)
        desc.TextTruncate = Enum.TextTruncate.AtEnd
    end

    local switch = makeButton(row, "OFF", UDim2.fromOffset(48, 24), COLORS.Surface3)
    switch.AnchorPoint = Vector2.new(1, 0.5)
    switch.Position = UDim2.new(1, 0, 0.5, 0)
    switch.TextSize = 9

    local function refresh()
        local enabled = state[option] == true
        switch.Text = enabled and "ON" or "OFF"
        switch.BackgroundColor3 = enabled and COLORS.Green or COLORS.Surface3
        switch.TextColor3 = enabled and Color3.fromRGB(8, 22, 16) or COLORS.Muted
    end

    switch.Activated:Connect(function()
        setOption(option, not state[option])
        activePresetName = nil
        refreshPresetButtons()
        if StatusText then
            StatusText.Text = title .. (state[option] and " ativado" or " restaurado")
            StatusText.TextColor3 = state[option] and COLORS.Green or COLORS.Muted
        end
    end)

    refresh()
    return refresh
end

local function makeInfoRow(parent, title, valueText)
    local rowIndex = (parent:GetAttribute("InfoRowCount") or 0) + 1
    parent:SetAttribute("InfoRowCount", rowIndex)

    local row = make("Frame", {
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
        Position = UDim2.fromOffset(0, 51 + ((rowIndex - 1) * 42)),
        Size = UDim2.new(1, 0, 0, 38),
    }, parent)
    addCorner(row, 8)
    addPadding(row, 10, 10, 0, 0)
    local left = makeLabel(row, title, 10, COLORS.Muted)
    left.Size = UDim2.new(0.55, 0, 1, 0)
    local right = makeLabel(row, valueText, 10, COLORS.Text, Enum.Font.GothamMedium)
    right.Position = UDim2.new(0.55, 0, 0, 0)
    right.Size = UDim2.new(0.45, 0, 1, 0)
    right.TextXAlignment = Enum.TextXAlignment.Right
    return right
end

--// Home page ---------------------------------------------------------------
local HomeIntro = makeLabel(HomePage, "Performance dashboard", 15, COLORS.Text, Enum.Font.GothamBold)
HomeIntro.Size = UDim2.new(1, 0, 0, 22)
local HomeDesc = makeLabel(HomePage, "Monitore o cliente e reduza efeitos visuais locais.", 10, COLORS.Muted)
HomeDesc.Size = UDim2.new(1, 0, 0, 18)

local StatRow = make("Frame", {
    BackgroundTransparency = 1,
    Size = UDim2.new(1, 0, 0, 70),
}, HomePage)
local StatLayout = make("UIListLayout", {
    FillDirection = Enum.FillDirection.Horizontal,
    Padding = UDim.new(0, 10),
    SortOrder = Enum.SortOrder.LayoutOrder,
}, StatRow)
local FpsValue = makeStatCard(StatRow, "FPS ESTIMADO", "--")
local MemoryValue = makeStatCard(StatRow, "MEMÓRIA ROBLOX", "-- MB")

local statusSection = section(HomePage, "Status", "O painel altera somente efeitos visuais locais. Não modifica o servidor.")
StatusText = makeLabel(statusSection, "Pronto para otimizar", 10, COLORS.Green, Enum.Font.GothamMedium)
StatusText.Position = UDim2.fromOffset(0, 51)
StatusText.Size = UDim2.new(1, 0, 0, 16)

local presetSection = section(HomePage, "Perfis rápidos", "Escolha o nível de redução visual.")
local PresetButtons = make("Frame", {
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(0, 51),
    Size = UDim2.new(1, 0, 0, 34),
}, presetSection)
local PresetLayout = make("UIListLayout", {
    FillDirection = Enum.FillDirection.Horizontal,
    Padding = UDim.new(0, 6),
    SortOrder = Enum.SortOrder.LayoutOrder,
}, PresetButtons)

local BalancedButton = makeButton(PresetButtons, "EQUILIBRADO", UDim2.new(0.34, -4, 1, 0), COLORS.Surface3)
local LowButton = makeButton(PresetButtons, "BAIXO", UDim2.new(0.30, -4, 1, 0), COLORS.Surface3)
local ExtremeButton = makeButton(PresetButtons, "EXTREMO", UDim2.new(0.36, -4, 1, 0), COLORS.Surface3)
BalancedButton.TextSize = 9
LowButton.TextSize = 9
ExtremeButton.TextSize = 9

refreshPresetButtons = function()
    local buttonMap = {
        Balanced = BalancedButton,
        Low = LowButton,
        Extreme = ExtremeButton,
    }
    for presetName, button in pairs(buttonMap) do
        local selected = activePresetName == presetName
        button.BackgroundColor3 = selected and COLORS.AccentDark or COLORS.Surface3
        button.TextColor3 = selected and Color3.new(1, 1, 1) or COLORS.Text
    end
end

local RestoreButton = makeButton(HomePage, "RESTAURAR GRÁFICOS ORIGINAIS", UDim2.new(1, 0, 0, 36), COLORS.Surface2)
RestoreButton.TextSize = 10

local RescanButton = makeButton(HomePage, "REAPLICAR À CENA ATUAL", UDim2.new(1, 0, 0, 32), COLORS.Surface2)
RescanButton.TextSize = 10
RescanButton.Activated:Connect(function()
    local hasActiveOption = false
    for _, enabled in pairs(state) do
        if enabled then
            hasActiveOption = true
            break
        end
    end
    if hasActiveOption then
        scanWorld()
        StatusText.Text = "Atualizando efeitos da cena..."
        StatusText.TextColor3 = COLORS.Accent
    else
        StatusText.Text = "Ative uma opção antes de reaplicar"
        StatusText.TextColor3 = COLORS.Muted
    end
end)

local Note = makeLabel(HomePage, "FPS é uma medição dos quadros renderizados. O resultado depende do aparelho, do jogo e da cena.", 9, COLORS.Muted)
Note.Size = UDim2.new(1, 0, 0, 30)
Note.TextWrapped = true
Note.TextYAlignment = Enum.TextYAlignment.Top

local ScanInfo = makeLabel(HomePage, "Última varredura: aguardando", 9, COLORS.Muted)
ScanInfo.Size = UDim2.new(1, 0, 0, 18)

--// Graphics page -----------------------------------------------------------
local GraphicsTitle = makeLabel(GraphicsPage, "Otimização visual", 15, COLORS.Text, Enum.Font.GothamBold)
GraphicsTitle.Size = UDim2.new(1, 0, 0, 22)
local GraphicsDesc = makeLabel(GraphicsPage, "Ative apenas o que deseja reduzir. Cada opção pode ser revertida.", 10, COLORS.Muted)
GraphicsDesc.Size = UDim2.new(1, 0, 0, 28)
GraphicsDesc.TextWrapped = true

local refreshToggles = {}
refreshToggles.shadows = makeToggle(GraphicsPage, "Sombras", "Desativa sombras globais e sombras das peças.", "shadows")
refreshToggles.particles = makeToggle(GraphicsPage, "Partículas", "Impede novas partículas, fumaça, fogo e faíscas; as existentes podem desaparecer gradualmente.", "particles")
refreshToggles.trails = makeToggle(GraphicsPage, "Trails e Beams", "Desativa rastros e feixes visuais.", "trails")
refreshToggles.postEffects = makeToggle(GraphicsPage, "Pós-processamento", "Desativa Bloom, Blur, ColorCorrection e efeitos similares.", "postEffects")
refreshToggles.lights = makeToggle(GraphicsPage, "Luzes dinâmicas", "Desativa PointLight, SpotLight e SurfaceLight.", "lights")
refreshToggles.atmosphere = makeToggle(GraphicsPage, "Atmosfera e nuvens", "Reduz neblina, brilho atmosférico e nuvens.", "atmosphere")
refreshToggles.simpleMaterials = makeToggle(GraphicsPage, "Materiais simples", "Usa Plastic e remove reflexos das peças.", "simpleMaterials")

local graphicsWarning = makeLabel(GraphicsPage, "Atenção: reduzir luzes, partículas ou materiais pode esconder informações visuais importantes em alguns jogos.", 9, COLORS.Muted)
graphicsWarning.Size = UDim2.new(1, 0, 0, 42)
graphicsWarning.TextWrapped = true
graphicsWarning.TextYAlignment = Enum.TextYAlignment.Top

--// Settings page -----------------------------------------------------------
local SettingsTitle = makeLabel(SettingsPage, "Configurações da interface", 15, COLORS.Text, Enum.Font.GothamBold)
SettingsTitle.Size = UDim2.new(1, 0, 0, 22)
local SettingsDesc = makeLabel(SettingsPage, "Personalize o painel sem alterar as configurações do jogo.", 10, COLORS.Muted)
SettingsDesc.Size = UDim2.new(1, 0, 0, 28)
SettingsDesc.TextWrapped = true

local constrainToViewport
local scaleSection = section(SettingsPage, "Escala da interface", "Ajuste o tamanho do painel para sua tela.")
local scaleButton = makeButton(scaleSection, "ESCALA: 100%", UDim2.new(1, 0, 0, 32), COLORS.Surface3)
scaleButton.Position = UDim2.fromOffset(0, 53)
local scaleValues = { 0.85, 1, 1.1 }
local scaleIndex = 2
scaleButton.Activated:Connect(function()
    scaleIndex = (scaleIndex % #scaleValues) + 1
    rootScale.Scale = scaleValues[scaleIndex]
    scaleButton.Text = "ESCALA: " .. tostring(math.floor(scaleValues[scaleIndex] * 100 + 0.5)) .. "%"
    if constrainToViewport then
        constrainToViewport()
    end
end)

local resetUiButton = makeButton(SettingsPage, "REINICIAR POSIÇÃO E TAMANHO", UDim2.new(1, 0, 0, 34), COLORS.Surface2)
resetUiButton.Activated:Connect(function()
    local currentCamera = Workspace.CurrentCamera
    local currentViewport = currentCamera and currentCamera.ViewportSize or Vector2.new(800, 600)
    rootScale.Scale = 1
    local minWidth, maxWidth, minHeight, maxHeight = getWindowLimits(currentViewport)
    Main.Size = UDim2.fromOffset(
        math.clamp(currentViewport.X - 24, minWidth, maxWidth),
        math.clamp(currentViewport.Y - 44, minHeight, maxHeight)
    )
    Main.Position = UDim2.fromScale(0.5, 0.5)
    scaleIndex = 2
    scaleButton.Text = "ESCALA: 100%"
    local responsiveSidebar = math.clamp(math.floor(Main.AbsoluteSize.X * 0.25), 64, 104)
    Sidebar.Size = UDim2.new(0, responsiveSidebar, 1, 0)
    Content.Position = UDim2.new(0, responsiveSidebar, 0, 0)
    Content.Size = UDim2.new(1, -responsiveSidebar, 1, 0)
    showPage(activePage)
end)

local cleanupButton = makeButton(SettingsPage, "ENCERRAR E RESTAURAR TUDO", UDim2.new(1, 0, 0, 36), Color3.fromRGB(105, 45, 49))
cleanupButton.Activated:Connect(function()
    if cleanup then
        cleanup()
    end
end)

--// About page --------------------------------------------------------------
local AboutTitle = makeLabel(AboutPage, "Sobre o AntiLag", 15, COLORS.Text, Enum.Font.GothamBold)
AboutTitle.Size = UDim2.new(1, 0, 0, 22)
local AboutInfo = section(AboutPage, "Informações", "Otimizador visual local para Roblox. Varreduras em lotes de 150 instâncias.")
makeInfoRow(AboutInfo, "Versão", CONFIG.Version)
makeInfoRow(AboutInfo, "Execução", "Cliente / LocalScript")
makeInfoRow(AboutInfo, "FPS unlock", "Não incluído")
makeInfoRow(AboutInfo, "Rede / ping", "Não alterado")
local AboutDisclaimer = makeLabel(AboutPage,
    "O script não consegue reduzir ping, alterar o servidor, aumentar a capacidade física do aparelho ou ultrapassar limites do motor Roblox. Para qualidade gráfica global, use as opções oficiais do Roblox.",
    10, COLORS.Muted)
AboutDisclaimer.Size = UDim2.new(1, 0, 0, 94)
AboutDisclaimer.TextWrapped = true
AboutDisclaimer.TextYAlignment = Enum.TextYAlignment.Top

--// Navigation -------------------------------------------------------------
for name, button in pairs(NavButtons) do
    button.Activated:Connect(function()
        showPage(name)
    end)
end
showPage("Home")

--// Preset and restore actions ---------------------------------------------
local function refreshAllToggles()
    for _, refresh in pairs(refreshToggles) do
        refresh()
    end
end

BalancedButton.Activated:Connect(function()
    applyPreset("Balanced")
    activePresetName = "Balanced"
    refreshPresetButtons()
    refreshAllToggles()
    StatusText.Text = "Perfil equilibrado aplicado"
    StatusText.TextColor3 = COLORS.Green
end)
LowButton.Activated:Connect(function()
    applyPreset("Low")
    activePresetName = "Low"
    refreshPresetButtons()
    refreshAllToggles()
    StatusText.Text = "Perfil baixo aplicado"
    StatusText.TextColor3 = COLORS.Green
end)
ExtremeButton.Activated:Connect(function()
    applyPreset("Extreme")
    activePresetName = "Extreme"
    refreshPresetButtons()
    refreshAllToggles()
    StatusText.Text = "Perfil extremo aplicado"
    StatusText.TextColor3 = COLORS.Green
end)

RestoreButton.Activated:Connect(function()
    restoreAll()
    activePresetName = nil
    refreshPresetButtons()
    refreshAllToggles()
    StatusText.Text = "Configurações visuais restauradas"
    StatusText.TextColor3 = COLORS.Green
end)

--// Dynamic objects: listen only while at least one optimization is active -
local descendantConnections = {}

local function onDescendantAdded(object)
    queueNewInstance(object)
end

syncDescendantListeners = function()
    local shouldListen = hasActiveOptions() and not destroyed

    if shouldListen and #descendantConnections == 0 then
        descendantConnections[1] = Workspace.DescendantAdded:Connect(onDescendantAdded)
        descendantConnections[2] = Lighting.DescendantAdded:Connect(onDescendantAdded)
    elseif not shouldListen and #descendantConnections > 0 then
        for _, connection in ipairs(descendantConnections) do
            pcall(function()
                connection:Disconnect()
            end)
        end
        table.clear(descendantConnections)
    end
end

--// FPS and memory monitor --------------------------------------------------
local frameCount = 0
local monitorElapsed = 0
local scanUiElapsed = 0
local renderSignal = RunService.PreRender or RunService.RenderStepped
local monitorConnection = renderSignal:Connect(function(deltaTime)
    frameCount += 1
    monitorElapsed += deltaTime
    scanUiElapsed += deltaTime

    if monitorElapsed >= CONFIG.MonitorInterval then
        local fps = math.floor((frameCount / monitorElapsed) + 0.5)
        FpsValue.Text = tostring(fps)
        FpsValue.TextColor3 = fps >= 50 and COLORS.Green or (fps >= 30 and COLORS.Text or COLORS.Red)

        frameCount = 0
        monitorElapsed = 0

        local ok, memoryMb = pcall(function()
            return Stats:GetTotalMemoryUsageMb()
        end)
        if ok and type(memoryMb) == "number" then
            MemoryValue.Text = string.format("%.0f MB", memoryMb)
        else
            MemoryValue.Text = "N/D"
        end
    end

    if scanUiElapsed >= 1 then
        if not destroyed then
            if scanInProgress then
                ScanInfo.Text = "Varredura em andamento..."
            elseif lastScanCount > 0 then
                ScanInfo.Text = string.format("Última varredura: %d objetos • %.2f s", lastScanCount, lastScanDuration)
            else
                ScanInfo.Text = "Última varredura: ainda não realizada"
            end
        end
        scanUiElapsed %= 1
    end
end)
table.insert(connections, monitorConnection)

--// Drag support: mouse and touch ------------------------------------------
local viewportConnection = nil
local dragging = false
local dragInput = nil
local dragStart = nil
local startCenter = nil

local function clampWindowToViewport()
    local currentCamera = Workspace.CurrentCamera
    local currentViewport = currentCamera and currentCamera.ViewportSize or Vector2.new(800, 600)
    local size = Main.AbsoluteSize
    local halfWidth = size.X * 0.5
    local halfHeight = size.Y * 0.5
    local centerX = math.clamp(Main.AbsolutePosition.X + halfWidth, halfWidth, math.max(halfWidth, currentViewport.X - halfWidth))
    local centerY = math.clamp(Main.AbsolutePosition.Y + halfHeight, halfHeight, math.max(halfHeight, currentViewport.Y - halfHeight))
    Main.Position = UDim2.fromOffset(centerX, centerY)
end

table.insert(connections, DragArea.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragInput = input
        dragStart = input.Position
        startCenter = Vector2.new(
            Main.AbsolutePosition.X + Main.AbsoluteSize.X * 0.5,
            Main.AbsolutePosition.Y + Main.AbsoluteSize.Y * 0.5
        )
    end
end))

table.insert(connections, UserInputService.InputEnded:Connect(function(input)
    if input == dragInput or input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = false
        dragInput = nil
    end
end))

local dragConnection = UserInputService.InputChanged:Connect(function(input)
    if not dragging or not dragStart or not startCenter then
        return
    end
    if input.UserInputType == Enum.UserInputType.MouseMovement
        or input.UserInputType == Enum.UserInputType.Touch then
        local delta = (input.Position - dragStart) / math.max(rootScale.Scale, 0.1)
        local currentCamera = Workspace.CurrentCamera
        local currentViewport = currentCamera and currentCamera.ViewportSize or Vector2.new(800, 600)
        local halfWidth = Main.AbsoluteSize.X * 0.5
        local halfHeight = Main.AbsoluteSize.Y * 0.5
        local centerX = math.clamp(startCenter.X + delta.X, halfWidth, math.max(halfWidth, currentViewport.X - halfWidth))
        local centerY = math.clamp(startCenter.Y + delta.Y, halfHeight, math.max(halfHeight, currentViewport.Y - halfHeight))
        Main.Position = UDim2.fromOffset(centerX, centerY)
    end
end)
table.insert(connections, dragConnection)

--// Resize support ---------------------------------------------------------
local ResizeGrip = make("TextButton", {
    Name = "ResizeGrip",
    AnchorPoint = Vector2.new(1, 1),
    Position = UDim2.new(1, -4, 1, -4),
    Size = UDim2.fromOffset(36, 36),
    BackgroundColor3 = COLORS.Surface3,
    BackgroundTransparency = 0.1,
    BorderSizePixel = 0,
    AutoButtonColor = false,
    Text = "◢",
    TextColor3 = COLORS.Muted,
    TextSize = 12,
    Font = Enum.Font.GothamBold,
    ZIndex = 20,
}, Main)
addCorner(ResizeGrip, 6)

local resizing = false
local resizeInput = nil
local resizeStart = nil
local startingSize = nil

table.insert(connections, ResizeGrip.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then
        resizing = true
        resizeInput = input
        resizeStart = input.Position
        startingSize = Main.AbsoluteSize
    end
end))

table.insert(connections, UserInputService.InputEnded:Connect(function(input)
    if input == resizeInput or input.UserInputType == Enum.UserInputType.MouseButton1 then
        resizing = false
        resizeInput = nil
    end
end))

local resizeConnection = UserInputService.InputChanged:Connect(function(input)
    if not resizing or not resizeStart or not startingSize then
        return
    end
    if input.UserInputType == Enum.UserInputType.MouseMovement
        or input.UserInputType == Enum.UserInputType.Touch then
        local delta = input.Position - resizeStart
        local currentCamera = Workspace.CurrentCamera
        local currentViewport = currentCamera and currentCamera.ViewportSize or Vector2.new(800, 600)
        local scale = math.max(rootScale.Scale, 0.1)
        local scaledViewport = Vector2.new(currentViewport.X / scale, currentViewport.Y / scale)
        local minWidth, maxWidth, minHeight, maxHeight = getWindowLimits(scaledViewport)
        local newWidth = math.clamp(startingSize.X / scale + delta.X / scale, minWidth, maxWidth)
        local newHeight = math.clamp(startingSize.Y / scale + delta.Y / scale, minHeight, maxHeight)
        Main.Size = UDim2.fromOffset(newWidth, newHeight)
        clampWindowToViewport()
        local responsiveSidebar = math.clamp(math.floor(newWidth * 0.25), 64, 104)
        Sidebar.Size = UDim2.new(0, responsiveSidebar, 1, 0)
        Content.Position = UDim2.new(0, responsiveSidebar, 0, 0)
        Content.Size = UDim2.new(1, -responsiveSidebar, 1, 0)
        showPage(activePage)
    end
end)
table.insert(connections, resizeConnection)

--// Minimize and close ------------------------------------------------------
local minimized = false
local expandedSize = Main.Size
MinimizeButton.Activated:Connect(function()
    minimized = not minimized
    if minimized then
        expandedSize = Main.Size
        Body.Visible = false
        ResizeGrip.Visible = false
        Main.Size = UDim2.new(expandedSize.X.Scale, expandedSize.X.Offset, 0, 48)
        MinimizeButton.Text = "+"
    else
        Body.Visible = true
        ResizeGrip.Visible = true
        Main.Size = expandedSize
        MinimizeButton.Text = "–"
    end
end)

cleanup = function()
    if destroyed then
        return
    end
    destroyed = true
    scanInProgress = false
    restoreAll()
    if cancelPendingQueue then
        cancelPendingQueue()
    end

    for _, connection in ipairs(connections) do
        pcall(function()
            connection:Disconnect()
        end)
    end
    table.clear(connections)
    if syncDescendantListeners then
        syncDescendantListeners()
    end
    if viewportConnection then
        pcall(function()
            viewportConnection:Disconnect()
        end)
        viewportConnection = nil
    end

    if ScreenGui and ScreenGui.Parent then
        ScreenGui:Destroy()
    end
    print("[AntiLag] Encerrado. Configurações originais restauradas quando possível.")
end

CloseButton.Activated:Connect(cleanup)

-- Keep the panel inside the usable viewport after rotation/resolution changes.
constrainToViewport = function()
    local currentCamera = Workspace.CurrentCamera
    if not currentCamera or not Main.Parent then
        return
    end

    local currentViewport = currentCamera.ViewportSize
    local scale = math.max(rootScale.Scale, 0.1)
    local scaledViewport = Vector2.new(currentViewport.X / scale, currentViewport.Y / scale)
    local minWidth, maxWidth, minHeight, maxHeight = getWindowLimits(scaledViewport)

    if minimized then
        expandedSize = UDim2.fromOffset(
            math.clamp(expandedSize.X.Offset, minWidth, maxWidth),
            math.clamp(expandedSize.Y.Offset, minHeight, maxHeight)
        )
    else
        Main.Size = UDim2.fromOffset(
            math.clamp(Main.AbsoluteSize.X / scale, minWidth, maxWidth),
            math.clamp(Main.AbsoluteSize.Y / scale, minHeight, maxHeight)
        )
    end

    local responsiveWidth = Main.AbsoluteSize.X / scale
    local responsiveSidebar = math.clamp(math.floor(responsiveWidth * 0.25), 64, 104)
    Sidebar.Size = UDim2.new(0, responsiveSidebar, 1, 0)
    Content.Position = UDim2.new(0, responsiveSidebar, 0, 0)
    Content.Size = UDim2.new(1, -responsiveSidebar, 1, 0)
    showPage(activePage)
    clampWindowToViewport()
end

local function bindCurrentCamera()
    if viewportConnection then
        viewportConnection:Disconnect()
        viewportConnection = nil
    end

    local currentCamera = Workspace.CurrentCamera
    if currentCamera then
        viewportConnection = currentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(constrainToViewport)
        task.defer(constrainToViewport)
    end
end

bindCurrentCamera()
table.insert(connections, Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bindCurrentCamera))

print("[AntiLag] Carregado " .. CONFIG.Version .. " | Interface pronta.")
