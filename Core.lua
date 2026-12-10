-- Core.lua - addon bootstrap: saved variables, event dispatch, feature registry.
--
-- Load order (see MyQol.toc): Util.lua -> Core.lua -> Commands.lua -> features.
-- Every feature registers itself with ns:NewFeature{} at load time and gets
-- enabled/disabled by Core, so no feature needs its own login handling.

local addonName, ns = ...

local Util = ns.Util

ns.name = addonName
ns.version = (C_AddOns and C_AddOns.GetAddOnMetadata and C_AddOns.GetAddOnMetadata(addonName, "Version")) or "dev"

local DB_VERSION = 2

-- Restored by the client into the MyQolDB global from ## SavedVariables.
local defaults = {
    version = DB_VERSION,
    enabled = true,
    debug = false,
    -- feature name -> boolean override; a missing key means "use the default"
    features = {},
}

--------------------------------------------------------------------------
-- Chat output
--------------------------------------------------------------------------

function ns:Print(message)
    DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffMyQol|r " .. tostring(message))
end

function ns:Debug(message)
    if ns.db and ns.db.debug then
        ns:Print("|cff888888" .. tostring(message) .. "|r")
    end
end

--------------------------------------------------------------------------
-- Saved variables
--------------------------------------------------------------------------

-- Add a function here when the schema changes; it receives the db table and
-- runs once, in ascending version order. Never mutate old data in place
-- without bumping DB_VERSION.
local migrations = {
    -- v1 stored profession snapshots enumerated from the game-wide skill line
    -- list, so offline alts carry rows for every expansion variant. Drop the
    -- snapshots; each alt repopulates on its next login.
    [2] = function(db)
        db.professions = nil
    end,
}

local function Migrate(db)
    local from = tonumber(db.version) or 0
    if from == DB_VERSION then
        return
    end

    for version = from + 1, DB_VERSION do
        local migrate = migrations[version]
        if migrate then
            local ok, err = pcall(migrate, db)
            if not ok then
                ns:Print("migration to v" .. version .. " failed: " .. tostring(err))
            end
        end
    end

    db.version = DB_VERSION
end

local function InitDB()
    if type(MyQolDB) ~= "table" then
        MyQolDB = {}
    end

    Util.FillDefaults(MyQolDB, defaults)
    Migrate(MyQolDB)
    ns.db = MyQolDB
end

--------------------------------------------------------------------------
-- Event dispatch
--
-- A single frame keeps one registration per event no matter how many modules
-- listen, so a feature unloading cannot leave the client registered for an
-- event nobody handles. Callbacks are keyed by an arbitrary token (usually the
-- module table) so they can be removed without keeping closures around.
--------------------------------------------------------------------------

local eventFrame = CreateFrame("Frame")
local subscribers = {}

local function Dispatch(event, ...)
    local handlers = subscribers[event]
    if not handlers then
        return
    end

    for _, handler in pairs(handlers) do
        -- Isolate modules: one broken feature must not abort the whole event.
        local ok, err = pcall(handler, event, ...)
        if not ok then
            ns:Print("error handling " .. tostring(event) .. ": " .. tostring(err))
        end
    end
end

eventFrame:SetScript("OnEvent", function(_, event, ...)
    Dispatch(event, ...)
end)

function ns:RegisterEvent(event, token, handler)
    assert(event ~= nil, "RegisterEvent needs an event")
    assert(token ~= nil, "RegisterEvent needs a token")
    assert(type(handler) == "function", "RegisterEvent needs a handler")

    local handlers = subscribers[event]
    if not handlers then
        handlers = {}
        subscribers[event] = handlers
        eventFrame:RegisterEvent(event)
    end
    handlers[token] = handler
end

function ns:UnregisterEvent(event, token)
    local handlers = subscribers[event]
    if not handlers then
        return
    end

    handlers[token] = nil
    if next(handlers) == nil then
        subscribers[event] = nil
        eventFrame:UnregisterEvent(event)
    end
end

function ns:UnregisterAllEvents(token)
    for event, handlers in pairs(subscribers) do
        if handlers[token] then
            ns:UnregisterEvent(event, token)
        end
    end
end

--------------------------------------------------------------------------
-- Feature registry
--------------------------------------------------------------------------

local features = {}
local featureOrder = {}

-- spec = {
--   name          = "unique-slug",
--   title         = "Shown in listings",
--   description   = "One line, shown by /myqol list",
--   defaultEnabled = true|false,     -- default: true
--   OnEnable      = function(feature) end,
--   OnDisable     = function(feature) end,
-- }
function ns:NewFeature(spec)
    assert(type(spec) == "table", "NewFeature needs a table")
    assert(type(spec.name) == "string" and spec.name ~= "", "NewFeature needs a name")
    assert(not features[spec.name], "duplicate feature: " .. tostring(spec.name))

    local feature = {
        name = spec.name,
        title = spec.title or spec.name,
        description = spec.description or "",
        defaultEnabled = spec.defaultEnabled ~= false,
        OnEnable = spec.OnEnable,
        OnDisable = spec.OnDisable,
    }

    features[spec.name] = feature
    featureOrder[#featureOrder + 1] = feature
    return feature
end

function ns:GetFeature(name)
    return features[name]
end

-- Returns the features in registration order (stable for listings).
function ns:GetFeatures()
    local snapshot = {}
    for index, feature in ipairs(featureOrder) do
        snapshot[index] = feature
    end
    return snapshot
end

function ns:IsEnabled()
    return ns.db ~= nil and ns.db.enabled ~= false
end

function ns:IsFeatureEnabled(name)
    local feature = features[name]
    if not feature then
        return false
    end
    if not ns:IsEnabled() then
        return false
    end

    local stored = ns.db.features[name]
    if stored == nil then
        return feature.defaultEnabled
    end
    return stored and true or false
end

-- Turns a feature on or off. Returns true when the state actually changed, so
-- command handlers can report "already disabled" instead of lying.
function ns:SetFeatureEnabled(name, enabled)
    local feature = features[name]
    if not feature then
        return false, "unknown feature: " .. tostring(name)
    end

    enabled = enabled and true or false
    local wasEnabled = ns:IsFeatureEnabled(name)
    ns.db.features[name] = enabled

    local changed = wasEnabled ~= enabled
    if changed then
        ns:CallFeatureHook(feature, enabled and feature.OnEnable or feature.OnDisable)
    end
    return changed
end

function ns:CallFeatureHook(feature, hook)
    if not hook then
        return
    end

    local ok, err = pcall(hook, feature)
    if not ok then
        ns:Print("feature '" .. feature.name .. "' failed: " .. tostring(err))
    end
end

-- Reconciles every feature with saved state. Safe to call again after a
-- /reload-less settings change; hooks only run on an actual transition.
function ns:ApplyAllFeatures()
    for _, feature in ipairs(featureOrder) do
        local wanted = ns:IsFeatureEnabled(feature.name)
        if wanted then
            if not feature.enabled then
                feature.enabled = true
                ns:CallFeatureHook(feature, feature.OnEnable)
            end
        elseif feature.enabled then
            feature.enabled = false
            ns:CallFeatureHook(feature, feature.OnDisable)
        end
    end
end

function ns:SetEnabled(enabled)
    enabled = enabled and true or false
    ns.db.enabled = enabled
    ns:ApplyAllFeatures()
end

function ns:ResetDB()
    MyQolDB = Util.Copy(defaults)
    ns.db = MyQolDB
    ns:ApplyAllFeatures()
end

--------------------------------------------------------------------------
-- Slash command registry
--
-- Core owns dispatch, Commands.lua owns the built-in verbs, and features add
-- their own while enabled so `/myqol help` never advertises a dead command.
--------------------------------------------------------------------------

local commands = {}

function ns:RegisterCommand(verb, help, handler)
    assert(type(verb) == "string" and verb ~= "", "RegisterCommand needs a verb")
    assert(type(handler) == "function", "RegisterCommand needs a handler")
    assert(not commands[verb], "duplicate command: " .. tostring(verb))

    commands[verb] = { help = help or "", handler = handler }
end

function ns:UnregisterCommand(verb)
    commands[verb] = nil
end

function ns:GetCommands()
    return commands
end

--------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------

ns:RegisterEvent("ADDON_LOADED", ns, function(_, loadedAddon)
    if loadedAddon ~= addonName then
        return
    end

    InitDB()
    ns:Debug("saved variables ready (schema v" .. tostring(ns.db.version) .. ")")
end)

ns:RegisterEvent("PLAYER_LOGIN", ns, function()
    ns:ApplyAllFeatures()
    ns:Debug(("%d feature(s) registered"):format(#featureOrder))
end)
