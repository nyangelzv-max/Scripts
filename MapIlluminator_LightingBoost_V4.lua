--[[
    MAP ILLUMINATOR | LIGHTING BOOST
    Version: 4.0.0
    Language: Luau (Roblox)

    PURPOSE
      Improve local visibility in dark environments using Lighting settings,
      optional fog reduction, optional existing-light amplification, and an
      optional local player light.

    INSTALLATION
      Place this file as a LocalScript in:
        StarterPlayer > StarterPlayerScripts

    NOTES
      * Changes are client-side and intended for the local player's view.
      * This script does not edit map parts, terrain, or server-side gameplay.
      * Closing the UI restores properties when they still contain values set
        by this script. This avoids overwriting later changes made by the game.
      * No external libraries, loadstring, or remote code are required.
      * V4.0.0 fixes automatic-darkness detection using game-owned baseline values,
      * adds adjustable detection sensitivity and refines mobile window controls.
]]

--// Services ---------------------------------------------------------------
local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")
local Workspace = game:GetService("Workspace")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
    warn("[MapIlluminator] LocalPlayer not available. Use a LocalScript.")
    return
end

--// Configuration ----------------------------------------------------------
local CONFIG = {
    GUI_NAME = "MapIlluminatorUI",
    PLAYER_LIGHT_ATTACHMENT = "MapIlluminator_LocalAttachment",
    PLAYER_LIGHT_NAME = "MapIlluminator_LocalLight",
    DEFAULT_WINDOW = Vector2.new(620, 510),
    MOBILE_WINDOW = Vector2.new(350, 540),
    MIN_WINDOW = Vector2.new(300, 390),
    MAX_WINDOW = Vector2.new(820, 760),
    SCAN_BATCH_SIZE = 180,
    MAX_LIGHT_RANGE = 120,
    PLAYER_LIGHT_BRIGHTNESS = 2.2,
    PLAYER_LIGHT_RANGE = 30,
    MIN_VIEWPORT_WIDTH = 220,
    MIN_VIEWPORT_HEIGHT = 280,
    STATUS_HOLD_SECONDS = 2.5,
    COLOR_CORRECTION_NAME = "MapIlluminator_LocalColorCorrection",
    DEFAULT_CORRECTION_BRIGHTNESS = 0.12,
    DEFAULT_CORRECTION_CONTRAST = 0.0,
    DEFAULT_CORRECTION_SATURATION = 0.0,
    DEFAULT_DARKNESS_THRESHOLD = 0.28,
    MIN_DARKNESS_THRESHOLD = 0.05,
    MAX_DARKNESS_THRESHOLD = 0.60,
}

local COLORS = {
    Background = Color3.fromRGB(15, 19, 27),
    Surface = Color3.fromRGB(23, 29, 40),
    SurfaceAlt = Color3.fromRGB(30, 38, 51),
    SurfaceHover = Color3.fromRGB(39, 49, 65),
    Border = Color3.fromRGB(53, 66, 86),
    Text = Color3.fromRGB(238, 243, 250),
    Muted = Color3.fromRGB(151, 164, 183),
    Accent = Color3.fromRGB(97, 190, 255),
    AccentDark = Color3.fromRGB(38, 112, 166),
    Green = Color3.fromRGB(93, 211, 153),
    Yellow = Color3.fromRGB(255, 198, 92),
    Red = Color3.fromRGB(255, 111, 111),
}

--// State -------------------------------------------------------------------
local state = {
    globalEnabled = false,
    clearFog = false,
    autoNightMode = false,
    autoNightApplied = false,
    forceDaylight = false,
    boostExistingLights = false,
    reduceLightShadows = false,
    playerLamp = false,
    reduceGlobalShadows = false,
    colorCorrection = false,
    reduceBlur = false,

    correctionBrightness = CONFIG.DEFAULT_CORRECTION_BRIGHTNESS,
    correctionContrast = CONFIG.DEFAULT_CORRECTION_CONTRAST,
    correctionSaturation = CONFIG.DEFAULT_CORRECTION_SATURATION,
    brightnessAdd = 2.0,
    ambientStrength = 0.75,
    exposureAdd = 1.2,
    darknessThreshold = CONFIG.DEFAULT_DARKNESS_THRESHOLD,
    lightMultiplier = 2.0,
    rangeMultiplier = 1.25,
    playerLampBrightness = CONFIG.PLAYER_LIGHT_BRIGHTNESS,
    playerLampRange = CONFIG.PLAYER_LIGHT_RANGE,

    selectedPreset = "Personalizado",
    closed = false,
}

local connections = {}
local uiRefreshers = {}
local currentPage = "Início"
local activeDrag = nil
local activeResize = nil
local activeSlider = nil
local scanGeneration = 0
local lightAddedConnection = nil
local atmosphereAddedConnection = nil
local daylightApplying = false
local playerLampAttachment = nil
local playerCharacterConnection = nil
local colorCorrectionEffect = nil
local postEffectConnections = {}
local postEffectContainers = setmetatable({}, { __mode = "k" })
local statusLabel = nil
local statusHoldUntil = 0
local mainFrame = nil
local mainScale = nil
local contentHolder = nil
local minimized = false
local updateResponsiveLayout -- Forward declaration for UI callbacks.

-- Weak-key records allow removed map objects to be garbage-collected.
local lightRecords = setmetatable({}, { __mode = "k" })
local atmosphereRecords = setmetatable({}, { __mode = "k" })
local lightingOriginal = {}
local lightingApplied = {}
local atmosphereApplied = setmetatable({}, { __mode = "k" })
local suppressedPostEffects = setmetatable({}, { __mode = "k" })

local LIGHTING_PROPERTIES = {
    "Brightness",
    "Ambient",
    "OutdoorAmbient",
    "ExposureCompensation",
    "GlobalShadows",
    "ClockTime",
    "FogStart",
    "FogEnd",
}

--// Utility functions -------------------------------------------------------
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

local function clamp(value, minimum, maximum)
    return math.max(minimum, math.min(maximum, value))
end

local function roundToStep(value, step)
    return math.floor((value / step) + 0.5) * step
end

local function isLight(instance)
    return instance:IsA("PointLight")
        or instance:IsA("SpotLight")
        or instance:IsA("SurfaceLight")
end

local function setStatus(message, color, holdSeconds)
    if statusLabel and statusLabel.Parent then
        statusLabel.Text = message
        statusLabel.TextColor3 = color or COLORS.Muted
        statusHoldUntil = os.clock() + (holdSeconds or CONFIG.STATUS_HOLD_SECONDS)
    end
end

local function addConnection(connection)
    table.insert(connections, connection)
    return connection
end

local function safeDisconnect(connection)
    if connection then
        pcall(function()
            connection:Disconnect()
        end)
    end
end

-- Capture the values that existed when the LocalScript started.
for _, property in ipairs(LIGHTING_PROPERTIES) do
    local value = safeGet(Lighting, property)
    if value ~= nil then
        lightingOriginal[property] = value
    end
end

local function snapshotAtmosphere(instance)
    if not instance:IsA("Atmosphere") or atmosphereRecords[instance] then
        return
    end

    atmosphereRecords[instance] = {
        original = {
            Density = safeGet(instance, "Density"),
            Haze = safeGet(instance, "Haze"),
            Glare = safeGet(instance, "Glare"),
        },
        applied = {},
    }
end

local function setAtmosphereValue(instance, property, value)
    snapshotAtmosphere(instance)
    local record = atmosphereRecords[instance]
    if not record then
        return
    end

    if safeSet(instance, property, value) then
        record.applied[property] = value
        local tracked = atmosphereApplied[instance]
        if not tracked then
            tracked = {}
            atmosphereApplied[instance] = tracked
        end
        tracked[property] = value
    end
end

local function restoreAtmospheres()
    for instance, record in pairs(atmosphereRecords) do
        if instance and instance.Parent then
            for property, original in pairs(record.original) do
                local applied = record.applied[property]
                if applied ~= nil and safeGet(instance, property) == applied then
                    safeSet(instance, property, original)
                end
            end
        end
        atmosphereApplied[instance] = nil
        atmosphereRecords[instance] = nil
    end
end

local function applyFogSettings()
    if state.clearFog or state.autoNightApplied then
        safeSet(Lighting, "FogStart", 0)
        safeSet(Lighting, "FogEnd", 100000)
        lightingApplied.FogStart = 0
        lightingApplied.FogEnd = 100000

        for _, descendant in ipairs(Lighting:GetDescendants()) do
            if descendant:IsA("Atmosphere") then
                setAtmosphereValue(descendant, "Density", 0)
                setAtmosphereValue(descendant, "Haze", 0)
                setAtmosphereValue(descendant, "Glare", 0)
            end
        end
    else
        for property, original in pairs(lightingOriginal) do
            if property == "FogStart" or property == "FogEnd" then
                local applied = lightingApplied[property]
                if applied ~= nil and safeGet(Lighting, property) == applied then
                    safeSet(Lighting, property, original)
                end
                lightingApplied[property] = nil
            end
        end
        restoreAtmospheres()
    end
end

--// Global illumination ----------------------------------------------------
local function setTrackedLighting(property, value)
    if safeSet(Lighting, property, value) then
        lightingApplied[property] = value
    end
end

local function restoreTrackedLighting(property)
    local original = lightingOriginal[property]
    local applied = lightingApplied[property]
    if original ~= nil and applied ~= nil then
        if safeGet(Lighting, property) == applied then
            safeSet(Lighting, property, original)
        end
    end
    lightingApplied[property] = nil
end

local function applyGlobalLighting()
    local globalActive = state.globalEnabled or state.autoNightApplied

    if globalActive then
        local baseBrightness = lightingOriginal.Brightness or 1
        local brightness = clamp(baseBrightness + state.brightnessAdd, 0, 10)
        setTrackedLighting("Brightness", brightness)

        local ambientTarget = Color3.fromRGB(170, 177, 190)
        local ambientStrength = clamp(state.ambientStrength, 0, 1)
        local baseAmbient = lightingOriginal.Ambient or Color3.new(0, 0, 0)
        local baseOutdoor = lightingOriginal.OutdoorAmbient or Color3.new(0, 0, 0)
        setTrackedLighting("Ambient", baseAmbient:Lerp(ambientTarget, ambientStrength))
        setTrackedLighting("OutdoorAmbient", baseOutdoor:Lerp(ambientTarget, ambientStrength))

        local baseExposure = lightingOriginal.ExposureCompensation or 0
        setTrackedLighting("ExposureCompensation", clamp(baseExposure + state.exposureAdd, -5, 5))
    else
        for _, property in ipairs({ "Brightness", "Ambient", "OutdoorAmbient", "ExposureCompensation" }) do
            restoreTrackedLighting(property)
        end
    end

    -- This option is intentionally independent of the global brightness toggle.
    if state.reduceGlobalShadows then
        setTrackedLighting("GlobalShadows", false)
    else
        restoreTrackedLighting("GlobalShadows")
    end
end

local function setDaylight(enabled)
    state.forceDaylight = enabled
    if enabled then
        daylightApplying = true
        safeSet(Lighting, "ClockTime", 14)
        lightingApplied.ClockTime = 14
        daylightApplying = false
    else
        restoreTrackedLighting("ClockTime")
    end
end

local function getColorLuminance(color)
    if typeof(color) ~= "Color3" then
        return 1
    end
    -- Approximate perceived luminance using normalized RGB channels.
    return (color.R * 0.2126) + (color.G * 0.7152) + (color.B * 0.0722)
end

local function isEnvironmentDark()
    -- Read the latest game-owned baseline, not our brightened override. This
    -- prevents the detector from switching itself off immediately after it
    -- brightens a dark scene (feedback/oscillation).
    local hour = lightingOriginal.ClockTime
    if type(hour) ~= "number" then
        hour = safeGet(Lighting, "ClockTime") or 12
    end
    local isNight = (hour >= 18.5) or (hour < 5.5)

    local brightness = lightingOriginal.Brightness
    if type(brightness) ~= "number" then
        brightness = safeGet(Lighting, "Brightness") or 1
    end
    local ambient = lightingOriginal.Ambient or safeGet(Lighting, "Ambient")
    local outdoorAmbient = lightingOriginal.OutdoorAmbient or safeGet(Lighting, "OutdoorAmbient")
    local averageAmbient = (getColorLuminance(ambient) + getColorLuminance(outdoorAmbient)) / 2

    -- This is a global-lighting heuristic, not a camera/room brightness sensor.
    -- Higher threshold means the detector reacts to brighter ambient scenes.
    local lowAmbient = brightness <= 2.0 and averageAmbient <= state.darknessThreshold
    return isNight or lowAmbient
end

local function evaluateAutoNightMode()
    if not state.autoNightMode then
        if state.autoNightApplied then
            state.autoNightApplied = false
            applyGlobalLighting()
            applyFogSettings()
        end
        return
    end

    local shouldApply = isEnvironmentDark() and not state.forceDaylight
    if shouldApply ~= state.autoNightApplied then
        state.autoNightApplied = shouldApply
        applyGlobalLighting()
        applyFogSettings()
        if shouldApply then
            setStatus("Ambiente escuro detectado — iluminação ativada", COLORS.Green)
        else
            setStatus("Ambiente claro — iluminação automática reduzida", COLORS.Muted)
        end
    end
end

-- Track the game's newest baseline when it changes a Lighting property while
-- this script is active. The applied visual override is then recomputed from
-- that new baseline, and restoration returns to the latest game value rather
-- than blindly restoring the value captured at startup.
for _, property in ipairs(LIGHTING_PROPERTIES) do
    addConnection(Lighting:GetPropertyChangedSignal(property):Connect(function()
        if state.closed then
            return
        end

        local current = safeGet(Lighting, property)
        if current == nil then
            return
        end

        local applied = lightingApplied[property]
        if applied ~= nil and current == applied then
            return -- This is the value written by this script.
        end

        lightingOriginal[property] = current

        if property == "ClockTime" then
            if state.forceDaylight and not daylightApplying and current ~= 14 then
                daylightApplying = true
                safeSet(Lighting, "ClockTime", 14)
                lightingApplied.ClockTime = 14
                daylightApplying = false
            end
        elseif property == "FogStart" or property == "FogEnd" then
            if state.clearFog or state.autoNightApplied then
                applyFogSettings()
            end
        elseif property == "Brightness" or property == "Ambient"
            or property == "OutdoorAmbient" or property == "ExposureCompensation"
            or property == "GlobalShadows" then
            applyGlobalLighting()
        end
    end))
end

-- Handle Atmosphere objects inserted after the script starts.
atmosphereAddedConnection = Lighting.DescendantAdded:Connect(function(instance)
    if instance:IsA("Atmosphere") and (state.clearFog or state.autoNightApplied) then
        setAtmosphereValue(instance, "Density", 0)
        setAtmosphereValue(instance, "Haze", 0)
        setAtmosphereValue(instance, "Glare", 0)
    end
end)
addConnection(atmosphereAddedConnection)

--// Existing map lights ----------------------------------------------------
local function snapshotLight(instance)
    if not isLight(instance) or lightRecords[instance] then
        return
    end
    if instance.Name == CONFIG.PLAYER_LIGHT_NAME then
        return
    end

    lightRecords[instance] = {
        original = {
            Brightness = safeGet(instance, "Brightness"),
            Range = safeGet(instance, "Range"),
            Shadows = safeGet(instance, "Shadows"),
        },
        applied = {},
    }
end

local function setTrackedLight(instance, property, value)
    snapshotLight(instance)
    local record = lightRecords[instance]
    if not record then
        return
    end

    if safeSet(instance, property, value) then
        record.applied[property] = value
    end
end

local function applyOneLight(instance)
    if not isLight(instance) or instance.Name == CONFIG.PLAYER_LIGHT_NAME then
        return
    end

    snapshotLight(instance)
    local record = lightRecords[instance]
    if not record then
        return
    end

    local originalBrightness = record.original.Brightness
    local originalRange = record.original.Range
    if type(originalBrightness) == "number" then
        setTrackedLight(instance, "Brightness", clamp(originalBrightness * state.lightMultiplier, 0, 10))
    end
    if type(originalRange) == "number" then
        setTrackedLight(instance, "Range", clamp(originalRange * state.rangeMultiplier, 0, CONFIG.MAX_LIGHT_RANGE))
    end
    if state.reduceLightShadows and record.original.Shadows ~= nil then
        setTrackedLight(instance, "Shadows", false)
    elseif record.original.Shadows ~= nil then
        local applied = record.applied.Shadows
        if applied ~= nil and safeGet(instance, "Shadows") == applied then
            safeSet(instance, "Shadows", record.original.Shadows)
            record.applied.Shadows = nil
        end
    end
end

local function refreshTrackedLights()
    -- Recalculate already discovered lights from their original snapshots.
    -- This avoids a full map scan every time the user moves a light slider.
    for instance in pairs(lightRecords) do
        if instance and instance.Parent then
            applyOneLight(instance)
        end
    end
end

local function restoreMapLights()
    for instance, record in pairs(lightRecords) do
        if instance and instance.Parent then
            for property, original in pairs(record.original) do
                local applied = record.applied[property]
                if applied ~= nil and safeGet(instance, property) == applied then
                    safeSet(instance, property, original)
                end
            end
        end
        lightRecords[instance] = nil
    end
end

local function stopLightBoost()
    scanGeneration += 1
    safeDisconnect(lightAddedConnection)
    lightAddedConnection = nil
    restoreMapLights()
end

local function startLightBoost()
    stopLightBoost()
    state.boostExistingLights = true
    local generation = scanGeneration + 1
    scanGeneration = generation

    lightAddedConnection = Workspace.DescendantAdded:Connect(function(instance)
        if state.boostExistingLights and isLight(instance) then
            applyOneLight(instance)
        end
    end)

    task.spawn(function()
        local stack = { Workspace }
        local processed = 0

        while #stack > 0 and state.boostExistingLights and generation == scanGeneration and not state.closed do
            local current = table.remove(stack)
            local ok, children = pcall(function()
                return current:GetChildren()
            end)

            if ok then
                for _, child in ipairs(children) do
                    if isLight(child) then
                        applyOneLight(child)
                    end
                    table.insert(stack, child)
                    processed += 1

                    if processed % CONFIG.SCAN_BATCH_SIZE == 0 then
                        setStatus("Analisando luzes do mapa… " .. tostring(processed), COLORS.Accent)
                        task.wait()
                    end
                end
            end
        end

        if state.boostExistingLights and generation == scanGeneration and not state.closed then
            setStatus("Luzes do mapa aprimoradas", COLORS.Green)
        end
    end)
end

local function setLightBoost(enabled)
    state.boostExistingLights = enabled
    if enabled then
        startLightBoost()
    else
        stopLightBoost()
        setStatus("Reforço das luzes desativado", COLORS.Muted)
    end
end

--// Optional local player light --------------------------------------------
local function removePlayerLamp()
    if playerLampAttachment then
        pcall(function()
            playerLampAttachment:Destroy()
        end)
        playerLampAttachment = nil
    end
end

local function createPlayerLamp()
    removePlayerLamp()
    if not state.playerLamp or state.closed then
        return
    end

    local character = LocalPlayer.Character
    if not character then
        return
    end

    local root = character:FindFirstChild("HumanoidRootPart")
    if not root then
        root = character:WaitForChild("HumanoidRootPart", 5)
    end
    if not root or not state.playerLamp or state.closed then
        return
    end

    local attachment = Instance.new("Attachment")
    attachment.Name = CONFIG.PLAYER_LIGHT_ATTACHMENT

    local pointLight = Instance.new("PointLight")
    pointLight.Name = CONFIG.PLAYER_LIGHT_NAME
    pointLight.Brightness = clamp(state.playerLampBrightness, 0, 10)
    pointLight.Range = clamp(state.playerLampRange, 1, CONFIG.MAX_LIGHT_RANGE)
    pointLight.Shadows = false
    pointLight.Enabled = true

    pointLight.Parent = attachment
    attachment.Parent = root
    playerLampAttachment = attachment
end

local function updatePlayerLamp()
    if not playerLampAttachment or not playerLampAttachment.Parent then
        return
    end
    local pointLight = playerLampAttachment:FindFirstChild(CONFIG.PLAYER_LIGHT_NAME)
    if pointLight and pointLight:IsA("PointLight") then
        safeSet(pointLight, "Brightness", clamp(state.playerLampBrightness, 0, 10))
        safeSet(pointLight, "Range", clamp(state.playerLampRange, 1, CONFIG.MAX_LIGHT_RANGE))
    end
end

local function setPlayerLamp(enabled)
    state.playerLamp = enabled
    if enabled then
        task.spawn(createPlayerLamp)
    else
        removePlayerLamp()
    end
end

playerCharacterConnection = LocalPlayer.CharacterAdded:Connect(function()
    if state.playerLamp then
        task.delay(0.35, createPlayerLamp)
    end
end)
addConnection(playerCharacterConnection)

--// Local post-processing controls -----------------------------------------
local function ensureColorCorrection()
    if colorCorrectionEffect and colorCorrectionEffect.Parent then
        return colorCorrectionEffect
    end

    local effect = Instance.new("ColorCorrectionEffect")
    effect.Name = CONFIG.COLOR_CORRECTION_NAME
    effect.Enabled = true
    effect.Parent = Lighting
    colorCorrectionEffect = effect
    return effect
end

local function updateColorCorrection()
    if not state.colorCorrection then
        return
    end

    local effect = ensureColorCorrection()
    safeSet(effect, "Brightness", clamp(state.correctionBrightness, -1, 1))
    safeSet(effect, "Contrast", clamp(state.correctionContrast, -1, 1))
    safeSet(effect, "Saturation", clamp(state.correctionSaturation, -1, 1))
end

local function setColorCorrection(enabled)
    state.colorCorrection = enabled
    if enabled then
        updateColorCorrection()
    elseif colorCorrectionEffect then
        pcall(function()
            colorCorrectionEffect:Destroy()
        end)
        colorCorrectionEffect = nil
    end
end

local function isObscuringPostEffect(instance)
    return instance:IsA("BlurEffect") or instance:IsA("DepthOfFieldEffect")
end

local function suppressOnePostEffect(instance)
    if not isObscuringPostEffect(instance) then
        return
    end

    if not suppressedPostEffects[instance] then
        suppressedPostEffects[instance] = {
            originalEnabled = safeGet(instance, "Enabled"),
            appliedEnabled = false,
        }
    end

    safeSet(instance, "Enabled", false)
end

local function restorePostEffects()
    for instance, record in pairs(suppressedPostEffects) do
        if instance and instance.Parent and record.originalEnabled ~= nil then
            -- Do not override a game's later decision to re-enable the effect.
            if safeGet(instance, "Enabled") == record.appliedEnabled then
                safeSet(instance, "Enabled", record.originalEnabled)
            end
        end
        suppressedPostEffects[instance] = nil
    end
end

local function disconnectPostEffectWatchers()
    for _, connection in ipairs(postEffectConnections) do
        safeDisconnect(connection)
    end
    table.clear(postEffectConnections)
    table.clear(postEffectContainers)
end

local function watchPostEffectContainer(container)
    if not container or postEffectContainers[container] then
        return
    end

    postEffectContainers[container] = true
    table.insert(postEffectConnections, container.DescendantAdded:Connect(function(instance)
        if state.reduceBlur and not state.closed then
            suppressOnePostEffect(instance)
        end
    end))

    for _, descendant in ipairs(container:GetDescendants()) do
        suppressOnePostEffect(descendant)
    end
end

local function refreshPostEffectWatchers()
    if not state.reduceBlur or state.closed then
        return
    end

    disconnectPostEffectWatchers()
    watchPostEffectContainer(Lighting)
    local currentCamera = Workspace.CurrentCamera
    if currentCamera then
        watchPostEffectContainer(currentCamera)
    end
end

local function setReduceBlur(enabled)
    state.reduceBlur = enabled
    if enabled then
        refreshPostEffectWatchers()
    else
        disconnectPostEffectWatchers()
        restorePostEffects()
    end
end

--// Presets -----------------------------------------------------------------
local function applyPreset(name)
    if name == "Desligado" then
        state.globalEnabled = false
        state.clearFog = false
        state.autoNightMode = false
        state.autoNightApplied = false
        state.forceDaylight = false
        state.reduceGlobalShadows = false
        state.reduceLightShadows = false
        state.colorCorrection = false
        state.reduceBlur = false
        state.brightnessAdd = 0
        state.ambientStrength = 0
        state.exposureAdd = 0
        state.lightMultiplier = 1
        state.rangeMultiplier = 1
        state.selectedPreset = name

        applyGlobalLighting()
        applyFogSettings()
        setDaylight(false)
        setLightBoost(false)
        setPlayerLamp(false)
        setColorCorrection(false)
        setReduceBlur(false)
        return
    end

    state.selectedPreset = name
    state.autoNightMode = false
    state.autoNightApplied = false
    -- Reset preset-specific switches first so selecting a new preset never
    -- inherits hidden options from the previous one.
    state.boostExistingLights = false
    state.playerLamp = false
    state.colorCorrection = false
    state.reduceBlur = false

    if name == "Noite clara" then
        state.globalEnabled = true
        state.clearFog = true
        state.forceDaylight = false
        state.reduceGlobalShadows = true
        state.reduceLightShadows = true
        state.brightnessAdd = 2.4
        state.ambientStrength = 0.95
        state.exposureAdd = 2.0
        state.lightMultiplier = 2.25
        state.rangeMultiplier = 1.35
        state.boostExistingLights = true
    elseif name == "Dia claro" then
        state.globalEnabled = true
        state.clearFog = true
        state.forceDaylight = true
        state.reduceGlobalShadows = false
        state.reduceLightShadows = false
        state.brightnessAdd = 1.1
        state.ambientStrength = 0.72
        state.exposureAdd = 0.8
        state.lightMultiplier = 1.35
        state.rangeMultiplier = 1.1
        state.boostExistingLights = false
    elseif name == "Natural" then
        state.globalEnabled = true
        state.clearFog = false
        state.forceDaylight = false
        state.reduceGlobalShadows = false
        state.reduceLightShadows = false
        state.brightnessAdd = 0.6
        state.ambientStrength = 0.38
        state.exposureAdd = 0.35
        state.lightMultiplier = 1.25
        state.rangeMultiplier = 1.05
        state.boostExistingLights = false
    end

    applyGlobalLighting()
    applyFogSettings()
    setDaylight(state.forceDaylight)
    setLightBoost(state.boostExistingLights)
    setPlayerLamp(state.playerLamp)
    setColorCorrection(state.colorCorrection)
    setReduceBlur(state.reduceBlur)
end

--// GUI helpers -------------------------------------------------------------
local function create(className, parent, properties)
    local object = Instance.new(className)
    for property, value in pairs(properties or {}) do
        object[property] = value
    end
    object.Parent = parent
    return object
end

local function addCorner(object, radius)
    create("UICorner", object, { CornerRadius = UDim.new(0, radius or 10) })
end

local function addStroke(object, color, thickness, transparency)
    create("UIStroke", object, {
        Color = color or COLORS.Border,
        Thickness = thickness or 1,
        Transparency = transparency or 0,
    })
end

local function createText(parent, text, size, color, font, properties)
    local defaults = {
        BackgroundTransparency = 1,
        Text = text,
        TextColor3 = color or COLORS.Text,
        TextSize = size or 14,
        Font = font or Enum.Font.Gotham,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextYAlignment = Enum.TextYAlignment.Center,
    }
    for key, value in pairs(properties or {}) do
        defaults[key] = value
    end
    return create("TextLabel", parent, defaults)
end

local function createButton(parent, text, size, callback, accent)
    local button = create("TextButton", parent, {
        Size = size,
        BackgroundColor3 = accent and COLORS.AccentDark or COLORS.SurfaceAlt,
        AutoButtonColor = true,
        Text = text,
        TextColor3 = COLORS.Text,
        TextSize = 13,
        Font = Enum.Font.GothamSemibold,
    })
    addCorner(button, 9)
    addStroke(button, accent and COLORS.Accent or COLORS.Border, 1, 0.25)
    button.Activated:Connect(callback)
    return button
end

--// GUI creation ------------------------------------------------------------
local playerGui = LocalPlayer:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild(CONFIG.GUI_NAME)
if oldGui then
    oldGui:Destroy()
end

local screenGui = create("ScreenGui", playerGui, {
    Name = CONFIG.GUI_NAME,
    ResetOnSpawn = false,
    IgnoreGuiInset = true,
    DisplayOrder = 40,
    ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
})

local camera = Workspace.CurrentCamera
local cameraViewportConnection = nil
local viewport = camera and camera.ViewportSize or Vector2.new(900, 650)
local isMobile = viewport.X < 600
local initialSize = isMobile and CONFIG.MOBILE_WINDOW or CONFIG.DEFAULT_WINDOW
local maxViewportWidth = math.max(CONFIG.MIN_VIEWPORT_WIDTH, viewport.X - 16)
local maxViewportHeight = math.max(CONFIG.MIN_VIEWPORT_HEIGHT, viewport.Y - 24)
local windowWidth = math.min(initialSize.X, CONFIG.MAX_WINDOW.X, maxViewportWidth)
local windowHeight = math.min(initialSize.Y, CONFIG.MAX_WINDOW.Y, maxViewportHeight)
windowWidth = math.max(math.min(CONFIG.MIN_WINDOW.X, maxViewportWidth), windowWidth)
windowHeight = math.max(math.min(CONFIG.MIN_WINDOW.Y, maxViewportHeight), windowHeight)

mainFrame = create("Frame", screenGui, {
    Name = "MainWindow",
    AnchorPoint = Vector2.new(0.5, 0.5),
    Position = UDim2.fromScale(0.5, 0.5),
    Size = UDim2.fromOffset(windowWidth, windowHeight),
    BackgroundColor3 = COLORS.Background,
    BorderSizePixel = 0,
    ClipsDescendants = true,
})
addCorner(mainFrame, 15)
addStroke(mainFrame, COLORS.Border, 1.2, 0)

mainScale = create("UIScale", mainFrame, { Scale = 1 })

local header = create("Frame", mainFrame, {
    Name = "Header",
    Size = UDim2.new(1, 0, 0, 58),
    BackgroundColor3 = COLORS.Surface,
    BorderSizePixel = 0,
})

local title = createText(header, "MAP ILLUMINATOR", 16, COLORS.Text, Enum.Font.GothamBold, {
    Position = UDim2.fromOffset(17, 7),
    Size = UDim2.new(1, -130, 0, 23),
    Active = true,
})
local subtitle = createText(header, "LIGHTING BOOST  •  V4.0.0  •  CLIENT SIDE", 9, COLORS.Muted, Enum.Font.GothamMedium, {
    Position = UDim2.fromOffset(18, 31),
    Size = UDim2.new(1, -130, 0, 15),
    Active = true,
})

local minimizeButton
local resizeHandle
minimizeButton = createButton(header, "—", UDim2.fromOffset(32, 30), function()
    minimized = not minimized
    if contentHolder then
        contentHolder.Visible = not minimized
    end
    mainFrame.Size = minimized and UDim2.fromOffset(windowWidth, 58)
        or UDim2.fromOffset(windowWidth, windowHeight)
    resizeHandle.Visible = not minimized
    minimizeButton.Text = minimized and "+" or "—"
    if updateResponsiveLayout then
        updateResponsiveLayout()
    end
end, false)
minimizeButton.Position = UDim2.new(1, -76, 0, 14)

local closeButton = createButton(header, "×", UDim2.fromOffset(32, 30), function()
    screenGui:SetAttribute("RequestClose", true)
end, false)
closeButton.Position = UDim2.new(1, -38, 0, 14)
closeButton.TextSize = 20
closeButton.TextColor3 = COLORS.Red

local tabBar = create("Frame", mainFrame, {
    Name = "TabBar",
    Position = UDim2.fromOffset(10, 66),
    Size = UDim2.new(1, -20, 0, 38),
    BackgroundTransparency = 1,
})
create("UIListLayout", tabBar, {
    FillDirection = Enum.FillDirection.Horizontal,
    HorizontalAlignment = Enum.HorizontalAlignment.Left,
    VerticalAlignment = Enum.VerticalAlignment.Center,
    Padding = UDim.new(0, 6),
    SortOrder = Enum.SortOrder.LayoutOrder,
})

contentHolder = create("Frame", mainFrame, {
    Name = "ContentHolder",
    Position = UDim2.fromOffset(10, 111),
    Size = UDim2.new(1, -20, 1, -143),
    BackgroundTransparency = 1,
})

local footer = createText(mainFrame, "LOCAL VISUAL SETTINGS  •  V4.0.0  •  RESTORE AVAILABLE", 9, COLORS.Muted, Enum.Font.GothamMedium, {
    Position = UDim2.new(0, 14, 1, -24),
    Size = UDim2.new(1, -42, 0, 15),
})

resizeHandle = create("TextButton", mainFrame, {
    Name = "ResizeHandle",
    AnchorPoint = Vector2.new(1, 1),
    Position = UDim2.new(1, -3, 1, -3),
    Size = UDim2.fromOffset(24, 24),
    BackgroundTransparency = 1,
    Text = "◢",
    TextColor3 = COLORS.Muted,
    TextSize = 16,
    Font = Enum.Font.GothamBold,
    AutoButtonColor = false,
})

local pages = {}
local tabButtons = {}

local function makePage(name)
    local page = create("ScrollingFrame", contentHolder, {
        Name = name .. "Page",
        Size = UDim2.fromScale(1, 1),
        BackgroundTransparency = 1,
        BorderSizePixel = 0,
        ScrollBarThickness = 4,
        ScrollBarImageColor3 = COLORS.Accent,
        CanvasSize = UDim2.new(0, 0, 0, 0),
        AutomaticCanvasSize = Enum.AutomaticSize.Y,
        Visible = false,
    })
    create("UIListLayout", page, {
        Padding = UDim.new(0, 9),
        SortOrder = Enum.SortOrder.LayoutOrder,
    })
    pages[name] = page
    return page
end

local function showPage(name)
    currentPage = name
    for pageName, page in pairs(pages) do
        page.Visible = pageName == name
    end
    for tabName, button in pairs(tabButtons) do
        local active = tabName == name
        button.BackgroundColor3 = active and COLORS.AccentDark or COLORS.SurfaceAlt
        button.TextColor3 = active and Color3.new(1, 1, 1) or COLORS.Muted
        local stroke = button:FindFirstChildOfClass("UIStroke")
        if stroke then
            stroke.Color = active and COLORS.Accent or COLORS.Border
        end
    end
end

local tabNames = { "Início", "Global", "Luzes", "Ajustes" }
for index, name in ipairs(tabNames) do
    local button = createButton(tabBar, name, UDim2.new(0.25, -5, 1, 0), function()
        showPage(name)
    end, false)
    button.LayoutOrder = index
    button.TextSize = 11
    tabButtons[name] = button
end

local homePage = makePage("Início")
local globalPage = makePage("Global")
local lightsPage = makePage("Luzes")
local settingsPage = makePage("Ajustes")

local function createSection(parent, heading, description)
    local section = create("Frame", parent, {
        Size = UDim2.new(1, -2, 0, description and 57 or 36),
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
    })
    addCorner(section, 10)
    addStroke(section, COLORS.Border, 1, 0.5)
    createText(section, heading, 13, COLORS.Text, Enum.Font.GothamBold, {
        Position = UDim2.fromOffset(12, description and 7 or 0),
        Size = UDim2.new(1, -24, 0, 23),
    })
    if description then
        createText(section, description, 10, COLORS.Muted, Enum.Font.Gotham, {
            Position = UDim2.fromOffset(12, 29),
            Size = UDim2.new(1, -24, 0, 19),
            TextWrapped = true,
        })
    end
    return section
end

local function createToggle(parent, heading, description, getter, setter)
    local row = create("Frame", parent, {
        Size = UDim2.new(1, -2, 0, 58),
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
    })
    addCorner(row, 10)
    addStroke(row, COLORS.Border, 1, 0.55)

    createText(row, heading, 12, COLORS.Text, Enum.Font.GothamSemibold, {
        Position = UDim2.fromOffset(12, 7),
        Size = UDim2.new(1, -90, 0, 20),
    })
    createText(row, description, 9, COLORS.Muted, Enum.Font.Gotham, {
        Position = UDim2.fromOffset(12, 29),
        Size = UDim2.new(1, -90, 0, 18),
        TextTruncate = Enum.TextTruncate.AtEnd,
    })

    local track = create("TextButton", row, {
        Position = UDim2.new(1, -60, 0.5, -12),
        Size = UDim2.fromOffset(46, 24),
        BackgroundColor3 = COLORS.SurfaceAlt,
        Text = "",
        AutoButtonColor = false,
    })
    addCorner(track, 12)
    local knob = create("Frame", track, {
        Position = UDim2.fromOffset(3, 3),
        Size = UDim2.fromOffset(18, 18),
        BackgroundColor3 = COLORS.Muted,
        BorderSizePixel = 0,
    })
    addCorner(knob, 9)

    local function refresh()
        local enabled = getter()
        track.BackgroundColor3 = enabled and COLORS.AccentDark or COLORS.SurfaceAlt
        knob.BackgroundColor3 = enabled and Color3.new(1, 1, 1) or COLORS.Muted
        knob.Position = enabled and UDim2.new(1, -21, 0, 3) or UDim2.fromOffset(3, 3)
    end

    track.Activated:Connect(function()
        setter(not getter())
        refresh()
    end)
    table.insert(uiRefreshers, refresh)
    refresh()
    return row
end

local function createSlider(parent, heading, minimum, maximum, step, getter, setter, suffix)
    local holder = create("Frame", parent, {
        Size = UDim2.new(1, -2, 0, 72),
        BackgroundColor3 = COLORS.Surface,
        BorderSizePixel = 0,
    })
    addCorner(holder, 10)
    addStroke(holder, COLORS.Border, 1, 0.55)

    createText(holder, heading, 11, COLORS.Text, Enum.Font.GothamSemibold, {
        Position = UDim2.fromOffset(12, 7),
        Size = UDim2.new(1, -100, 0, 20),
    })
    local valueLabel = createText(holder, "", 11, COLORS.Accent, Enum.Font.GothamBold, {
        Position = UDim2.new(1, -88, 0, 7),
        Size = UDim2.fromOffset(76, 20),
        TextXAlignment = Enum.TextXAlignment.Right,
    })

    local track = create("TextButton", holder, {
        Position = UDim2.new(0, 12, 0, 43),
        Size = UDim2.new(1, -24, 0, 12),
        BackgroundColor3 = COLORS.SurfaceAlt,
        Text = "",
        AutoButtonColor = false,
    })
    addCorner(track, 7)
    local fill = create("Frame", track, {
        Size = UDim2.new(0, 0, 1, 0),
        BackgroundColor3 = COLORS.Accent,
        BorderSizePixel = 0,
    })
    addCorner(fill, 7)
    local knob = create("Frame", track, {
        AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.new(0, 0, 0.5, 0),
        Size = UDim2.fromOffset(18, 18),
        BackgroundColor3 = COLORS.Text,
        BorderSizePixel = 0,
    })
    addCorner(knob, 9)
    addStroke(knob, COLORS.Accent, 1, 0)

    local function refresh()
        local value = clamp(getter(), minimum, maximum)
        local alpha = (value - minimum) / (maximum - minimum)
        fill.Size = UDim2.new(alpha, 0, 1, 0)
        knob.Position = UDim2.new(alpha, 0, 0.5, 0)
        local decimals = step >= 1 and 0 or (step >= 0.1 and 1 or 2)
        valueLabel.Text = string.format("%." .. decimals .. "f%s", value, suffix or "")
    end

    local function updateFromX(x)
        local width = math.max(track.AbsoluteSize.X, 1)
        local alpha = clamp((x - track.AbsolutePosition.X) / width, 0, 1)
        local raw = minimum + (maximum - minimum) * alpha
        local value = clamp(roundToStep(raw, step), minimum, maximum)
        setter(value)
        refresh()
    end

    track.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            activeSlider = { track = track, update = updateFromX }
            updateFromX(input.Position.X)
        end
    end)

    table.insert(uiRefreshers, refresh)
    refresh()
    return holder
end

--// Home page ---------------------------------------------------------------
createSection(homePage, "VISIBILIDADE DO MAPA", "Escolha um perfil rápido para ambientes escuros ou com pouca iluminação.")

local presetContainer = create("Frame", homePage, {
    Size = UDim2.new(1, -2, 0, 98),
    BackgroundColor3 = COLORS.Surface,
    BorderSizePixel = 0,
})
addCorner(presetContainer, 10)
addStroke(presetContainer, COLORS.Border, 1, 0.55)
create("UIGridLayout", presetContainer, {
    CellSize = UDim2.new(0.5, -18, 0, 34),
    CellPadding = UDim2.fromOffset(8, 7),
    HorizontalAlignment = Enum.HorizontalAlignment.Center,
    VerticalAlignment = Enum.VerticalAlignment.Center,
    SortOrder = Enum.SortOrder.LayoutOrder,
})

local function refreshUI()
    for _, refresh in ipairs(uiRefreshers) do
        pcall(refresh)
    end
end

local function applyAllSettings()
    applyGlobalLighting()
    applyFogSettings()
    setDaylight(state.forceDaylight)
    if state.boostExistingLights then
        setLightBoost(true)
    else
        stopLightBoost()
    end
    setPlayerLamp(state.playerLamp)
    setColorCorrection(state.colorCorrection)
    setReduceBlur(state.reduceBlur)
    refreshUI()
end

local presetNames = { "Noite clara", "Dia claro", "Natural", "Desligado" }
for index, presetName in ipairs(presetNames) do
    local button = createButton(presetContainer, presetName, UDim2.fromOffset(140, 34), function()
        applyPreset(presetName)
        refreshUI()
        setStatus("Perfil aplicado: " .. presetName, COLORS.Green)
    end, index == 1)
    button.LayoutOrder = index
    button.TextSize = 11
end

createSection(homePage, "CONTROLES RÁPIDOS", "Ative somente os recursos de que precisa.")
createToggle(homePage, "Iluminação global", "Clareia o ambiente sem mudar o mapa.", function()
    return state.globalEnabled
end, function(value)
    state.globalEnabled = value
    applyGlobalLighting()
    state.selectedPreset = "Personalizado"
end)
createToggle(homePage, "Remover névoa", "Reduz Fog e efeitos de Atmosphere.", function()
    return state.clearFog
end, function(value)
    state.clearFog = value
    applyFogSettings()
    state.selectedPreset = "Personalizado"
end)

local statusCard = create("Frame", homePage, {
    Size = UDim2.new(1, -2, 0, 58),
    BackgroundColor3 = COLORS.SurfaceAlt,
    BorderSizePixel = 0,
})
addCorner(statusCard, 10)
createText(statusCard, "STATUS", 9, COLORS.Muted, Enum.Font.GothamBold, {
    Position = UDim2.fromOffset(12, 5),
    Size = UDim2.new(1, -24, 0, 15),
})
statusLabel = createText(statusCard, "Pronto — selecione um perfil", 11, COLORS.Green, Enum.Font.GothamSemibold, {
    Position = UDim2.fromOffset(12, 23),
    Size = UDim2.new(1, -24, 0, 25),
    TextTruncate = Enum.TextTruncate.AtEnd,
})

--// Global page -------------------------------------------------------------
createSection(globalPage, "ILUMINAÇÃO GLOBAL", "Ajusta o brilho geral, a luz ambiente e a exposição da câmera.")
createToggle(globalPage, "Ativar iluminação global", "Usa os controles abaixo para clarear o cenário.", function()
    return state.globalEnabled
end, function(value)
    state.globalEnabled = value
    applyGlobalLighting()
end)
createSlider(globalPage, "Aumento de brilho", 0, 5, 0.1, function()
    return state.brightnessAdd
end, function(value)
    state.brightnessAdd = value
    if state.globalEnabled or state.autoNightApplied then applyGlobalLighting() end
end, "")
createSlider(globalPage, "Luz ambiente", 0, 1, 0.05, function()
    return state.ambientStrength
end, function(value)
    state.ambientStrength = value
    if state.globalEnabled or state.autoNightApplied then applyGlobalLighting() end
end, "")
createSlider(globalPage, "Exposição adicional", 0, 3, 0.1, function()
    return state.exposureAdd
end, function(value)
    state.exposureAdd = value
    if state.globalEnabled or state.autoNightApplied then applyGlobalLighting() end
end, "")
createToggle(globalPage, "Modo noturno automático", "Detecta noite ou baixa iluminação global; não mede cada cômodo.", function()
    return state.autoNightMode
end, function(value)
    state.autoNightMode = value
    evaluateAutoNightMode()
end)
createSlider(globalPage, "Sensibilidade da detecção", CONFIG.MIN_DARKNESS_THRESHOLD, CONFIG.MAX_DARKNESS_THRESHOLD, 0.01, function()
    return state.darknessThreshold
end, function(value)
    state.darknessThreshold = value
    if state.autoNightMode then
        evaluateAutoNightMode()
    end
end, "")
createToggle(globalPage, "Remover névoa", "Desativa névoa legada e reduz Atmosphere.", function()
    return state.clearFog
end, function(value)
    state.clearFog = value
    applyFogSettings()
end)
createToggle(globalPage, "Forçar horário diurno", "Mantém ClockTime em 14:00 enquanto ativado.", function()
    return state.forceDaylight
end, function(value)
    setDaylight(value)
end)
createToggle(globalPage, "Reduzir sombras globais", "Pode deixar áreas escuras mais claras.", function()
    return state.reduceGlobalShadows
end, function(value)
    state.reduceGlobalShadows = value
    applyGlobalLighting()
end)
createSection(globalPage, "CORREÇÃO VISUAL", "Ajusta a imagem localmente; não cria iluminação física no mapa.")
createToggle(globalPage, "Correção de cor", "Adiciona um ajuste local de brilho, contraste e saturação.", function()
    return state.colorCorrection
end, function(value)
    setColorCorrection(value)
end)
createSlider(globalPage, "Brilho da imagem", 0, 0.4, 0.01, function()
    return state.correctionBrightness
end, function(value)
    state.correctionBrightness = value
    updateColorCorrection()
end, "")
createSlider(globalPage, "Contraste da imagem", -0.25, 0.25, 0.01, function()
    return state.correctionContrast
end, function(value)
    state.correctionContrast = value
    updateColorCorrection()
end, "")
createSlider(globalPage, "Saturação da imagem", -0.25, 0.25, 0.01, function()
    return state.correctionSaturation
end, function(value)
    state.correctionSaturation = value
    updateColorCorrection()
end, "")
createToggle(globalPage, "Reduzir desfoque", "Desativa BlurEffect e DepthOfFieldEffect locais enquanto ativo.", function()
    return state.reduceBlur
end, function(value)
    setReduceBlur(value)
end)

--// Lights page -------------------------------------------------------------
createSection(lightsPage, "LUZES DO MAPA", "Aprimora fontes PointLight, SpotLight e SurfaceLight já existentes.")
createToggle(lightsPage, "Reforçar luzes existentes", "Aumenta brilho e alcance das luzes encontradas.", function()
    return state.boostExistingLights
end, function(value)
    setLightBoost(value)
end)
createSlider(lightsPage, "Multiplicador de brilho das luzes", 1, 4, 0.1, function()
    return state.lightMultiplier
end, function(value)
    state.lightMultiplier = value
    if state.boostExistingLights then
        refreshTrackedLights()
    end
end, "x")
createSlider(lightsPage, "Multiplicador de alcance", 1, 1.5, 0.05, function()
    return state.rangeMultiplier
end, function(value)
    state.rangeMultiplier = value
    if state.boostExistingLights then
        refreshTrackedLights()
    end
end, "x")
createToggle(lightsPage, "Reduzir sombras das luzes", "Desativa sombras em luzes locais reforçadas.", function()
    return state.reduceLightShadows
end, function(value)
    state.reduceLightShadows = value
    if state.boostExistingLights then
        refreshTrackedLights()
    end
end)
createSection(lightsPage, "LUZ DO JOGADOR", "Cria uma pequena luz local que acompanha seu personagem.")
createToggle(lightsPage, "Ativar luz pessoal", "Útil em corredores e áreas muito escuras.", function()
    return state.playerLamp
end, function(value)
    setPlayerLamp(value)
end)
createSlider(lightsPage, "Brilho da luz pessoal", 0.5, 10, 0.1, function()
    return state.playerLampBrightness
end, function(value)
    state.playerLampBrightness = value
    updatePlayerLamp()
end, "")
createSlider(lightsPage, "Alcance da luz pessoal", 5, 120, 1, function()
    return state.playerLampRange
end, function(value)
    state.playerLampRange = value
    updatePlayerLamp()
end, " studs")

--// Settings page -----------------------------------------------------------
createSection(settingsPage, "GERENCIAMENTO", "Restaure os valores originais ou feche o painel com segurança.")
createButton(settingsPage, "Restaurar iluminação original", UDim2.new(1, -2, 0, 40), function()
    applyPreset("Desligado")
    refreshUI()
    setStatus("Configurações originais restauradas", COLORS.Green)
end, false)
createButton(settingsPage, "Reaplicar configurações atuais", UDim2.new(1, -2, 0, 40), function()
    applyAllSettings()
    setStatus("Configurações reaplicadas", COLORS.Green)
end, true)
createButton(settingsPage, "Fechar e restaurar tudo", UDim2.new(1, -2, 0, 40), function()
    screenGui:SetAttribute("RequestClose", true)
end, false)

local infoCard = create("Frame", settingsPage, {
    Size = UDim2.new(1, -2, 0, 102),
    BackgroundColor3 = COLORS.Surface,
    BorderSizePixel = 0,
})
addCorner(infoCard, 10)
addStroke(infoCard, COLORS.Border, 1, 0.55)
createText(infoCard, "INFORMAÇÕES", 11, COLORS.Text, Enum.Font.GothamBold, {
    Position = UDim2.fromOffset(12, 7),
    Size = UDim2.new(1, -24, 0, 19),
})
createText(infoCard,
    "• Alterações locais para sua tela.\n• O mapa e o servidor não são editados.\n• Detecção automática usa Lighting global, não cada sala.\n• Alguns jogos podem sobrescrever ajustes locais.",
    10, COLORS.Muted, Enum.Font.Gotham, {
        Position = UDim2.fromOffset(12, 29),
        Size = UDim2.new(1, -24, 0, 64),
        TextYAlignment = Enum.TextYAlignment.Top,
        TextWrapped = true,
    })

--// Slider input routing ----------------------------------------------------
addConnection(UserInputService.InputChanged:Connect(function(input)
    if activeSlider and (input.UserInputType == Enum.UserInputType.MouseMovement
        or input.UserInputType == Enum.UserInputType.Touch) then
        activeSlider.update(input.Position.X)
    end

    if activeDrag and (input.UserInputType == Enum.UserInputType.MouseMovement
        or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - activeDrag.startInput
        local nextPosition = UDim2.new(
            activeDrag.startPosition.X.Scale,
            activeDrag.startPosition.X.Offset + delta.X,
            activeDrag.startPosition.Y.Scale,
            activeDrag.startPosition.Y.Offset + delta.Y
        )
        mainFrame.Position = nextPosition
        updateResponsiveLayout()
    end

    if activeResize and (input.UserInputType == Enum.UserInputType.MouseMovement
        or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - activeResize.startInput
        local scale = activeResize.scale or ((mainScale and mainScale.Scale) or 1)
        scale = math.max(scale, 0.1)
        local newWidth = clamp(activeResize.startSize.X + delta.X / scale, CONFIG.MIN_WINDOW.X, CONFIG.MAX_WINDOW.X)
        local newHeight = clamp(activeResize.startSize.Y + delta.Y / scale, CONFIG.MIN_WINDOW.Y, CONFIG.MAX_WINDOW.Y)
        local cam = Workspace.CurrentCamera
        if cam then
            local availableWidth = math.max(CONFIG.MIN_VIEWPORT_WIDTH, cam.ViewportSize.X - 16)
            local availableHeight = math.max(CONFIG.MIN_VIEWPORT_HEIGHT, cam.ViewportSize.Y - 24)
            newWidth = math.min(newWidth, availableWidth)
            newHeight = math.min(newHeight, availableHeight)
        end
        windowWidth, windowHeight = newWidth, newHeight
        mainFrame.Size = UDim2.fromOffset(windowWidth, minimized and 58 or windowHeight)
        updateResponsiveLayout()
    end
end))

addConnection(UserInputService.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then
        activeSlider = nil
        activeDrag = nil
        activeResize = nil
    end
end))

local function beginWindowDrag(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then
        activeDrag = {
            startInput = input.Position,
            startPosition = mainFrame.Position,
        }
    end
end

title.InputBegan:Connect(beginWindowDrag)
subtitle.InputBegan:Connect(beginWindowDrag)

resizeHandle.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then
        activeResize = {
            startInput = input.Position,
            startSize = Vector2.new(windowWidth, windowHeight),
            scale = (mainScale and mainScale.Scale) or 1,
        }
    end
end)

--// Responsive layout -------------------------------------------------------
updateResponsiveLayout = function()
    local cam = Workspace.CurrentCamera
    if not cam or not mainFrame then
        return
    end

    local size = cam.ViewportSize
    local availableWidth = math.max(1, size.X - 16)
    local availableHeight = math.max(1, size.Y - 24)
    local widthScale = availableWidth / math.max(windowWidth, 1)
    local heightScale = availableHeight / math.max(windowHeight, 1)
    local scale = clamp(math.min(widthScale, heightScale, 1), 0.35, 1)

    if mainScale then
        mainScale.Scale = scale
    end

    local actualWidth = windowWidth * scale
    local actualHeight = (minimized and 58 or windowHeight) * scale
    local x = mainFrame.Position.X.Scale * size.X + mainFrame.Position.X.Offset
    local y = mainFrame.Position.Y.Scale * size.Y + mainFrame.Position.Y.Offset
    local halfW = actualWidth / 2
    local halfH = actualHeight / 2

    -- Keep the full window reachable after rotation, scaling, dragging, or resizing.
    local centerX = clamp(x, halfW + 8, math.max(halfW + 8, size.X - halfW - 8))
    local centerY = clamp(y, halfH + 8, math.max(halfH + 8, size.Y - halfH - 8))
    if math.abs(centerX - x) > 0.5 or math.abs(centerY - y) > 0.5 then
        mainFrame.Position = UDim2.fromOffset(centerX, centerY)
    end
end

local function bindCameraViewport()
    safeDisconnect(cameraViewportConnection)
    camera = Workspace.CurrentCamera
    if camera then
        cameraViewportConnection = camera:GetPropertyChangedSignal("ViewportSize"):Connect(updateResponsiveLayout)
        updateResponsiveLayout()
    end
    if state.reduceBlur then
        refreshPostEffectWatchers()
    end
end

bindCameraViewport()
addConnection(Workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(bindCameraViewport))

--// Close / restore ---------------------------------------------------------
local function restoreAll()
    if state.closed then
        return
    end
    state.closed = true

    state.globalEnabled = false
    state.clearFog = false
    state.autoNightMode = false
    state.autoNightApplied = false
    state.forceDaylight = false
    state.boostExistingLights = false
    state.playerLamp = false
    state.colorCorrection = false
    state.reduceBlur = false

    stopLightBoost()
    removePlayerLamp()
    disconnectPostEffectWatchers()
    restorePostEffects()
    if colorCorrectionEffect then
        pcall(function() colorCorrectionEffect:Destroy() end)
        colorCorrectionEffect = nil
    end
    restoreAtmospheres()

    for _, property in ipairs({
        "Brightness", "Ambient", "OutdoorAmbient", "ExposureCompensation",
        "GlobalShadows", "FogStart", "FogEnd", "ClockTime",
    }) do
        restoreTrackedLighting(property)
    end

    safeDisconnect(cameraViewportConnection)
    cameraViewportConnection = nil
    for _, connection in ipairs(connections) do
        safeDisconnect(connection)
    end
    table.clear(connections)

    if screenGui and screenGui.Parent then
        screenGui:Destroy()
    end
end

addConnection(screenGui.Destroying:Connect(restoreAll))
addConnection(script.Destroying:Connect(restoreAll))
addConnection(screenGui:GetAttributeChangedSignal("RequestClose"):Connect(function()
    if screenGui:GetAttribute("RequestClose") then
        restoreAll()
    end
end))

--// Initialization ----------------------------------------------------------
showPage("Início")
refreshUI()
updateResponsiveLayout()
setStatus("Pronto — selecione um perfil", COLORS.Green)

-- Small live status indicator; it does not modify game lighting.
local lastStatusUpdate = 0
addConnection(RunService.Heartbeat:Connect(function(deltaTime)
    lastStatusUpdate += deltaTime
    if lastStatusUpdate >= 1 then
        lastStatusUpdate = 0
        if state.closed then
            return
        end
        evaluateAutoNightMode()
        if os.clock() >= statusHoldUntil and (state.globalEnabled or state.clearFog or state.autoNightMode or state.boostExistingLights or state.playerLamp or state.forceDaylight or state.colorCorrection or state.reduceBlur or state.reduceGlobalShadows) then
            local activeCount = 0
            if state.globalEnabled then activeCount += 1 end
            if state.clearFog then activeCount += 1 end
            if state.autoNightMode then activeCount += 1 end
            if state.boostExistingLights then activeCount += 1 end
            if state.playerLamp then activeCount += 1 end
            if state.forceDaylight then activeCount += 1 end
            if state.colorCorrection then activeCount += 1 end
            if state.reduceBlur then activeCount += 1 end
            if state.reduceGlobalShadows then activeCount += 1 end
            setStatus(tostring(activeCount) .. " recurso(s) ativo(s)", COLORS.Green, 1.0)
        end
    end
end))

print("[MapIlluminator] V4.0.0 loaded. Open the UI and choose a lighting preset.")
