-- dev/run.lua - offline test suite for the addon core.
--
-- Run it with `dev/check.sh` (syntax check + these tests) or directly:
--   dev/.toolchain/lua-5.1.5/src/lua dev/run.lua
-- from the addon root. It loads the real Lua files in TOC order against the
-- mock in dev/mock/wow.lua, so nothing here needs a game client.

package.path = "dev/mock/?.lua;" .. package.path
local Wow = require("wow")

-- The mock replaces the global print to capture addon output, so keep the real
-- one for the harness report.
local emit = print

Wow.install()

local checks = 0
local failures = {}

local function check(condition, label, detail)
    checks = checks + 1
    if condition then
        return true
    end
    failures[#failures + 1] = label .. (detail and (" (" .. tostring(detail) .. ")") or "")
    return false
end

-- Templates are stored per set: templates[classFile][specIndex][setKey], where
-- the key is the talent loadout the bars were captured on, or "active" when no
-- saved loadout was running (the usual state, and the default here).
local function setOf(db, classFile, specIndex, setKey)
    local sync = db and db.sync
    local perClass = sync and sync.templates[classFile]
    local sets = perClass and perClass[specIndex]
    return sets and sets[setKey or "active"]
end

local function readTOC()
    local files = {}
    for line in io.lines("MyQol.toc") do
        line = line:gsub("%s+$", "")
        if line ~= "" and line:sub(1, 2) ~= "##" and line:sub(-4) == ".lua" then
            files[#files + 1] = line
        end
    end
    return files
end

local files = readTOC()
check(#files > 0, "MyQol.toc lists at least one Lua file")

-- Each call is a clean addon load: fresh namespace, fresh frames. The caller
-- controls what the client restored into MyQolDB, which matters for the
-- migration case.
local function loadAddon()
    Wow.reset()
    local ns = {}
    for _, path in ipairs(files) do
        local chunk, err = loadfile(path)
        if not chunk then
            error("cannot load " .. path .. ": " .. tostring(err))
        end
        chunk("MyQol", ns)
    end
    return ns
end

-- Same as loadAddon, but as if this character had never run the addon.
local function freshLoad()
    MyQolDB = nil
    return loadAddon()
end

--------------------------------------------------------------------------
-- Bootstrap and saved variables
--------------------------------------------------------------------------

local ns = loadAddon()
check(ns.name == "MyQol", "namespace name comes from ...", ns.name)
check(ns.version == "0.1.0", "version read from TOC", ns.version)
check(type(ns.Util) == "table", "Util is exposed on the namespace")
check(_G.SLASH_MYQOL1 == "/myqol", "slash command registered", _G.SLASH_MYQOL1)

check(MyQolDB == nil, "saved variables not touched before ADDON_LOADED")

Wow.fire("ADDON_LOADED", "SomeOtherAddon")
check(MyQolDB == nil, "ignores ADDON_LOADED for another addon")

Wow.fire("ADDON_LOADED", "MyQol")
check(type(MyQolDB) == "table", "MyQolDB created on ADDON_LOADED")
check(type(ns.db) == "table", "ns.db points at saved variables")
check(ns.db.version == 2, "schema version written", ns.db.version)
check(ns.db.enabled == true, "master switch defaults on")
check(ns:IsEnabled(), "IsEnabled reflects the master switch")
check(type(ns.db.features) == "table", "feature overrides table exists")

-- Migration: an old db missing every default is repaired in one pass.
MyQolDB = { version = 0, enabled = false }
ns = loadAddon()
Wow.fire("ADDON_LOADED", "MyQol")
check(ns.db.version == 2, "db version migrated", ns.db.version)
check(ns.db.enabled == false, "migration keeps existing values")
check(ns.db.debug == false, "migration fills missing defaults")
check(type(ns.db.features) == "table", "migration creates features table")

-- v1 profession snapshots were built from the game-wide skill line list, so
-- they contain bogus rows; the v2 migration drops them.
MyQolDB = { version = 1, professions = { chars = { ["Alt-Realm"] = { name = "Alt" } } } }
ns = loadAddon()
Wow.fire("ADDON_LOADED", "MyQol")
check(ns.db.professions == nil, "v1 profession snapshots are discarded", ns.db.professions)
MyQolDB = nil

--------------------------------------------------------------------------
-- Feature lifecycle
--------------------------------------------------------------------------

local ns = freshLoad()
local events = {}

local demo = ns:NewFeature({
    name = "demo",
    title = "Demo feature",
    description = "used by the test suite",
    defaultEnabled = true,
    OnEnable = function()
        events[#events + 1] = "enable"
    end,
    OnDisable = function()
        events[#events + 1] = "disable"
    end,
})

check(demo.name == "demo", "NewFeature returns the feature")
local listed = false
for _, entry in ipairs(ns:GetFeatures()) do
    if entry == demo then listed = true end
end
check(listed, "feature registry lists the feature")
check(ns:GetFeature("demo") == demo, "GetFeature finds it by name")

local duplicateOK = pcall(function()
    ns:NewFeature({ name = "demo" })
end)
check(not duplicateOK, "duplicate feature names are rejected")

Wow.fire("ADDON_LOADED", "MyQol")
check(#events == 0, "features are not enabled before PLAYER_LOGIN")

Wow.fire("PLAYER_LOGIN")
check(#events == 1 and events[1] == "enable", "PLAYER_LOGIN enables default-on features", table.concat(events, ","))
check(ns:IsFeatureEnabled("demo"), "IsFeatureEnabled follows the default")
check(ns.db.features["demo"] == nil, "defaults are not persisted until changed")

local changed = ns:SetFeatureEnabled("demo", false)
check(changed == true, "disabling reports a change")
check(events[#events] == "disable", "OnDisable ran")
check(ns.db.features["demo"] == false, "explicit false is persisted")

changed = ns:SetFeatureEnabled("demo", false)
check(changed == false, "repeating the same state is not a change")
check(#events == 2, "hooks do not run twice for the same state", #events)

local unknownChanged, unknownErr = ns:SetFeatureEnabled("nope", true)
check(unknownChanged == false and unknownErr ~= nil, "unknown feature reports an error")

-- Master switch gates every feature without forgetting their own state.
ns:SetFeatureEnabled("demo", true)
events = {}
ns:SetEnabled(false)
check(not ns:IsFeatureEnabled("demo"), "master switch off hides features")
check(events[#events] == "disable", "master switch off disables features")
check(ns.db.features["demo"] == true, "master switch keeps per-feature state")

ns:SetEnabled(true)
check(ns:IsFeatureEnabled("demo"), "master switch on restores features")
check(events[#events] == "enable", "master switch on re-enables features")

-- Feature hooks that throw must not break the lifecycle.
local bad = ns:NewFeature({
    name = "bad",
    defaultEnabled = false,
    OnEnable = function()
        error("boom")
    end,
})
Wow.clearMessages()
ns:SetFeatureEnabled("bad", true)
check(#Wow.messages > 0 and Wow.output():find("failed"), "failing feature hooks are reported, not fatal")

--------------------------------------------------------------------------
-- Event dispatch
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.fire("ADDON_LOADED", "MyQol")

local order = {}
ns:RegisterEvent("DUMMY_EVENT", "a", function(event, value)
    order[#order + 1] = "a:" .. tostring(value)
end)
ns:RegisterEvent("DUMMY_EVENT", "b", function()
    error("handler failure")
end)
ns:RegisterEvent("DUMMY_EVENT", "c", function(event, value)
    order[#order + 1] = "c:" .. tostring(value)
end)

Wow.clearMessages()
Wow.fire("DUMMY_EVENT", 7)
check(#order == 2, "other handlers still run when one errors", table.concat(order, ","))
check(Wow.output():find("error handling DUMMY_EVENT"), "handler errors are reported")

ns:UnregisterEvent("DUMMY_EVENT", "a")
ns:UnregisterEvent("DUMMY_EVENT", "b")
ns:UnregisterEvent("DUMMY_EVENT", "c")
order = {}
Wow.fire("DUMMY_EVENT", 1)
check(#order == 0, "unregistered handlers are not called")

local frame = Wow.frames[1]
check(frame ~= nil, "the addon owns a dispatch frame")
if frame then
    check(not frame:IsEventRegistered("DUMMY_EVENT"), "frame unregisters an event nobody listens to")
    check(frame:IsEventRegistered("PLAYER_LOGIN"), "frame keeps events that still have listeners")
end

--------------------------------------------------------------------------
-- Slash commands
--------------------------------------------------------------------------

local ns = freshLoad()
local touched = 0
ns:NewFeature({
    name = "cmd",
    title = "Command feature",
    description = "toggle me",
    OnEnable = function()
        touched = touched + 1
    end,
    OnDisable = function()
        touched = touched + 1
    end,
})
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")

ns.HandleCommand("disable cmd")
check(not ns:IsFeatureEnabled("cmd"), "/myqol disable works")
check(Wow.output():find("cmd is now off"), "disable is reported", Wow.lastMessage())

ns.HandleCommand("enable cmd")
check(ns:IsFeatureEnabled("cmd"), "/myqol enable works")

ns.HandleCommand("toggle cmd")
check(not ns:IsFeatureEnabled("cmd"), "/myqol toggle flips state")

ns.HandleCommand("list")
local listing = Wow.output()
check(listing:find("Command feature"), "list shows feature titles")

Wow.clearMessages()
ns.HandleCommand("nonsense")
check(Wow.output():find("unknown command"), "unknown commands are reported")
check(Wow.output():find("commands:"), "unknown commands print help")

ns.HandleCommand("enable missing")
check(Wow.output():find("unknown feature"), "enabling an unknown feature is reported")

ns.HandleCommand("off")
check(not ns:IsEnabled(), "/myqol off flips the master switch")
ns.HandleCommand("on")
check(ns:IsEnabled(), "/myqol on flips it back")

ns:SetFeatureEnabled("cmd", false)
ns.HandleCommand("reset")
check(ns:IsEnabled(), "reset restores the master switch default")
check(ns:IsFeatureEnabled("cmd"), "reset restores feature defaults")

--------------------------------------------------------------------------
-- Great Vault tracker
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.now = 1700000000
Wow.secondsUntilReset = 3600
Wow.weeklyRewards = {
    activities = {
        { type = 1, index = 1, threshold = 2, progress = 2 }, -- raid, slot 1 full
        { type = 1, index = 2, threshold = 4, progress = 3 }, -- raid, slot 2 started
        { type = 1, index = 3, threshold = 6, progress = 3 },
        { type = 2, index = 1, threshold = 1, progress = 1 }, -- dungeons, slot 1 full
        { type = 2, index = 2, threshold = 4, progress = 1 }, -- dungeons, slot 2 started
    },
    hasRewards = false,
    currentPeriod = true,
}

Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")

local char = ns.db.vault and ns.db.vault.chars["Tester-TestRealm"]
check(char ~= nil, "vault snapshot stored for the current character")
check(char and #char.slots == 5, "every mapped activity is stored", char and #char.slots)
check(char and char.week == 1700003600, "snapshot records the reset boundary", char and char.week)
check(char and char.claimable == false, "nothing claimable when no reward is pending")
check(char and char.ilvl == 615, "item level is rounded", char and char.ilvl)

local report = ns.VaultTracker:GetReport()
check(#report == 1, "one alt needs attention", #report)
local row = report[1]
check(row and row.name == "Tester", "report row names the alt", row and row.name)
check(row and row.claimable == false and #row.pending == 2, "started categories are pending", row and #row.pending)
check(row and row.categories[1].key == "raid" and row.categories[2].key == "dungeon",
    "categories follow the display order")
check(row and row.categories[1].unlocked == 1 and row.categories[1].total == 3, "unlocked slots are counted")
check(row and row.categories[1].nextThreshold == 4 and row.categories[1].nextProgress == 3,
    "next slot is the cheapest unfinished one")

-- A claimable reward must surface even when nothing new happened in-game.
Wow.weeklyRewards.hasRewards = true
Wow.fire("WEEKLY_REWARDS_UPDATE")
check(ns.db.vault.chars["Tester-TestRealm"].claimable == true, "claimable reward recorded on update")
check(ns.VaultTracker:GetReport()[1].claimable == true, "claimable reward reaches the report")

-- Rewards left over from an older reward period cannot be claimed.
Wow.weeklyRewards.currentPeriod = false
Wow.fire("WEEKLY_REWARDS_UPDATE")
check(ns.db.vault.chars["Tester-TestRealm"].claimable == false, "older-period reward is not claimable")
Wow.weeklyRewards.hasRewards = false
Wow.weeklyRewards.currentPeriod = true

-- Secret progress is dropped instead of being formatted into the UI.
local ns = freshLoad()
local originalIsSecret = _G.issecretvalue
_G.issecretvalue = function(value)
    return value == "secret"
end
Wow.weeklyRewards.activities = { { type = 1, index = 1, threshold = 2, progress = "secret" } }
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
check(#ns.db.vault.chars["Tester-TestRealm"].slots == 0, "secret progress is dropped, not formatted")
_G.issecretvalue = originalIsSecret
Wow.weeklyRewards.activities = {}

-- Report filtering and ordering, against fixtures only.
local ns = freshLoad()
Wow.fire("ADDON_LOADED", "MyQol")
ns.db.vault = { weekResetAt = 1000, chars = {
    ["A-Realm"] = { name = "A", realm = "Realm", ilvl = 600, week = 1000, claimable = true,
        slots = { { category = "raid", progress = 2, threshold = 2 } } },
    ["B-Realm"] = { name = "B", realm = "Realm", ilvl = 610, week = 1000,
        slots = { { category = "delves", progress = 1, threshold = 3 } } },
    ["C-Realm"] = { name = "C", realm = "Realm", week = 1000,
        slots = { { category = "raid", progress = 6, threshold = 6 } } },
    ["D-Realm"] = { name = "D", realm = "Realm", week = 999, claimable = true, slots = {} },
    ["E-Realm"] = { name = "E", realm = "Realm", week = 1000,
        slots = { { category = "pvp", progress = 0, threshold = 3 } } },
} }

report = ns.VaultTracker:GetReport()
check(#report == 2, "only alts that need action are listed", #report)
check(report[1] and report[1].name == "A" and report[1].claimable, "claimable alts sort first")
check(report[2] and report[2].name == "B", "started-but-unfinished alt follows")
check(report.stale == 1, "alts from a previous reset are counted separately", report.stale)

-- Slash command lifecycle follows the feature.
Wow.fire("PLAYER_LOGIN")
check(ns:GetCommands().vault ~= nil, "vault command registered while the feature is on")
Wow.clearMessages()
ns.HandleCommand("help")
check(Wow.output():find("vault"), "help lists the feature command")
ns:SetFeatureEnabled("vault-tracker", false)
check(ns:GetCommands().vault == nil, "vault command removed when the feature is off")
check(not ns:IsFeatureEnabled("vault-tracker"), "vault feature disabled")

-- Window rendering: builds, renders a claim badge, and survives an empty list.
local ns = freshLoad()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.vault.weekResetAt = 1000
ns.db.vault.chars = {
    ["A-Realm"] = { name = "A", realm = "Realm", class = "HUNTER", ilvl = 600, week = 1000,
        claimable = true, slots = { { category = "raid", progress = 2, threshold = 2 } } },
}

local built, buildError = pcall(function()
    ns.VaultWindow:Show()
end)
check(built, "window builds and refreshes", buildError)
check(ns.VaultWindow:IsShown(), "window reports itself shown")

local rendered = {}
for _, fontString in ipairs(Wow.fontStrings) do
    rendered[#rendered + 1] = fontString.text or ""
end
check(table.concat(rendered, " "):find("reward ready"), "claim badge is rendered")
check(table.concat(rendered, " "):find("Raid 1/1"), "category progress is rendered")

local refreshed, refreshError = pcall(function()
    ns.db.vault.chars = {}
    ns.VaultWindow:Refresh()
end)
check(refreshed, "window refreshes with no rows", refreshError)

-- Rows beyond the window cap are counted, not drawn off-screen.
for index = 1, 16 do
    ns.db.vault.chars[("Alt%d-Realm"):format(index)] = {
        name = ("Alt%d"):format(index), realm = "Realm", class = "HUNTER", ilvl = 600,
        week = ns.db.vault.weekResetAt, claimable = true, slots = {},
    }
end
ns.VaultWindow:Refresh()
check(#ns.VaultWindow.rows == 14, "vault window caps the rows it draws", #ns.VaultWindow.rows)

local capped = {}
for _, fontString in ipairs(Wow.fontStrings) do
    capped[#capped + 1] = fontString.text or ""
end
check(table.concat(capped, " "):find("2 more"), "vault window reports the hidden rows")

local toggled, toggleError = pcall(function()
    ns.VaultWindow:Toggle()
end)
check(toggled and not ns.VaultWindow:IsShown(), "toggle hides the window", toggleError)

-- Only the first login of a session reaches OnEnable, so opening the panel has
-- to read the character the player is on.
Wow.playerName = "VaultAlt"
ns.HandleCommand("vault")
check(ns.db.vault.chars["VaultAlt-TestRealm"] ~= nil,
    "opening the vault panel scans the current character")
Wow.playerName = "Tester"
ns.VaultWindow:Hide()

--------------------------------------------------------------------------
-- Profession concentration
--------------------------------------------------------------------------

-- Fixtures for the concentration cases, shaped like the live client: the
-- profession slots are numbered from 7, GetProfessionInfo answers with the
-- *base* skill line (Alchemy 171), and only the current-expansion variant
-- carries a concentration currency. A gathering profession and a variant the
-- character never trained sit in the same game-wide list.
local function professionFixtures()
    Wow.now = 1700000000
    Wow.playerName = "Tester"
    Wow.expansionLevel = 11
    Wow.expansionNames = { [11] = "Midnight" }
    Wow.professions = {
        { skillIndex = 7, skillLineID = 171, professionID = 171, name = "Alchemy",
            expansion = "Unknown", skill = 45, maxSkill = 100, currencyID = 0 },
        { skillIndex = 8, skillLineID = 773, professionID = 773, name = "Inscription",
            expansion = "Unknown", skill = 30, maxSkill = 100, currencyID = 0 },
        { skillIndex = 9, skillLineID = 182, professionID = 182, name = "Herbalism",
            expansion = "Unknown", skill = 60, maxSkill = 100, currencyID = 0 },
    }
    Wow.allProfessionVariants = {
        { skillLineID = 171, professionID = 171, name = "Alchemy",
            expansion = "Unknown", skill = 45, maxSkill = 100, currencyID = 0 },
        { skillLineID = 773, professionID = 773, name = "Inscription",
            expansion = "Unknown", skill = 30, maxSkill = 100, currencyID = 0 },
        { skillLineID = 182, professionID = 182, name = "Herbalism",
            expansion = "Unknown", skill = 60, maxSkill = 100, currencyID = 0 },
        { skillLineID = 2485, professionID = 2485, name = "Classic Alchemy",
            expansion = "Classic", skill = 100, maxSkill = 100, currencyID = 0 },
        { skillLineID = 2501, professionID = 2501, name = "Khaz Algar Alchemy",
            expansion = "Khaz Algar", skill = 0, maxSkill = 100, currencyID = 0 },
        { skillLineID = 2906, professionID = 2906, name = "Midnight Alchemy",
            expansion = "Midnight", skill = 45, maxSkill = 100, currencyID = 1 },
        { skillLineID = 2909, professionID = 2909, name = "Midnight Inscription",
            expansion = "Midnight", skill = 30, maxSkill = 100, currencyID = 2 },
        { skillLineID = 2912, professionID = 2912, name = "Midnight Herbalism",
            expansion = "Midnight", skill = 60, maxSkill = 100, currencyID = 0 },
        { skillLineID = 2915, professionID = 2915, name = "Midnight Blacksmithing",
            expansion = "Midnight", skill = 0, maxSkill = 100, currencyID = 3 },
    }
    Wow.currencies = {
        [1] = { quantity = 785, maxQuantity = 1000, rechargingAmountPerCycle = 10,
            rechargingCycleDurationMS = 3600000 },
        [2] = { quantity = 743, maxQuantity = 1000, rechargingAmountPerCycle = 10,
            rechargingCycleDurationMS = 3600000 },
        [3] = { quantity = 0, maxQuantity = 1000 },
    }
end

local ns = freshLoad()
professionFixtures()

Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")

local char = ns.db.professions.chars["Tester-TestRealm"]
check(char ~= nil, "profession snapshot stored for the current character")
check(char and #char.professions == 2, "only the character's professions are kept",
    char and #char.professions)
check(char and char.professions[1].name == "Alchemy", "expansion prefix is stripped",
    char and char.professions[1].name)
check(char and char.professions[2].name == "Inscription", "second profession recorded",
    char and char.professions[2].name)
check(char and char.professions[1].rechargeCycleSeconds == 3600, "recharge cycle converted to seconds")

local rows = ns.ProfessionTracker:GetReport()
check(#rows == 1, "one row per character, expansion variants add none", #rows)
check(rows[1].professions[1].name == "Alchemy" and rows[1].professions[1].percent == 79,
    "alchemy percentage", rows[1] and rows[1].professions[1].percent)
check(rows[1].professions[2].name == "Inscription" and rows[1].professions[2].percent == 74,
    "inscription percentage", rows[1] and rows[1].professions[2].percent)

-- Concentration keeps regenerating while the alt is offline.
Wow.now = Wow.now + 3 * 3600
rows = ns.ProfessionTracker:GetReport()
check(rows[1].professions[1].current == 815, "concentration projected forward",
    rows[1] and rows[1].professions[1].current)

-- Hitting the cap must be visible, and stops the countdown.
Wow.currencies[1].quantity = 995
Wow.fire("CURRENCY_DISPLAY_UPDATE")
rows = ns.ProfessionTracker:GetReport()
check(rows[1].professions[1].current == 995, "rescan captures the new quantity",
    rows[1] and rows[1].professions[1].current)
Wow.now = Wow.now + 3600
rows = ns.ProfessionTracker:GetReport()
check(rows[1].professions[1].capped == true, "reaching the cap is flagged",
    rows[1] and rows[1].professions[1].current)
check(rows[1].professions[2].capped == false, "the other profession is untouched")

-- Secret concentration is dropped instead of being formatted.
local ns = freshLoad()
Wow.professions = {
    { skillIndex = 1, skillLineID = 171, professionID = 171, name = "Midnight Alchemy",
        expansion = "Midnight", skill = 100, maxSkill = 100, currencyID = 1 },
}
Wow.currencies = { [1] = { quantity = "secret", maxQuantity = 1000 } }
local originalIsSecret = _G.issecretvalue
_G.issecretvalue = function(value)
    return value == "secret"
end
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
check(#ns.db.professions.chars["Tester-TestRealm"].professions == 0, "secret concentration is dropped")
_G.issecretvalue = originalIsSecret
Wow.currencies = {}

-- A character with only gathering professions records an empty snapshot: the
-- client answered, there is simply nothing with concentration to store.
local ns = freshLoad()
professionFixtures()
Wow.professions = {
    { skillIndex = 1, skillLineID = 3032, professionID = 3032, name = "Midnight Herbalism",
        expansion = "Midnight", skill = 60, maxSkill = 100, currencyID = 0 },
}
Wow.allProfessionVariants = {
    { skillLineID = 3032, professionID = 3032, name = "Midnight Herbalism",
        expansion = "Midnight", skill = 60, maxSkill = 100, currencyID = 0 },
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
local gatherer = ns.db.professions.chars["Tester-TestRealm"]
check(gatherer ~= nil and #gatherer.professions == 0,
    "a gathering-only character records no concentration")

-- 12.x hands secret values to addon code for some client data. When the slot
-- lookup returns a secret skill line it cannot be passed on, so the
-- expansion-filtered list has to carry the snapshot.
local ns = freshLoad()
professionFixtures()
local realGetProfessionInfo = _G.GetProfessionInfo
_G.GetProfessionInfo = function(skillIndex)
    local name, _, rank, maxRank, numSpells, spellOffset = realGetProfessionInfo(skillIndex)
    return name, nil, rank, maxRank, numSpells, spellOffset, "secret"
end
local originalIsSecret = _G.issecretvalue
_G.issecretvalue = function(value)
    return value == "secret"
end
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
local fallback = ns.db.professions.chars["Tester-TestRealm"] or { professions = {} }
check(#fallback.professions == 2, "a secret skill line falls back to the expansion list",
    #fallback.professions)
check(ns.ProfessionTracker.lastStrategy == "current expansion",
    "the snapshot reports which source it used", ns.ProfessionTracker.lastStrategy)
_G.issecretvalue = originalIsSecret
_G.GetProfessionInfo = realGetProfessionInfo

-- Without slot data and without an expansion name, the newest variant of each
-- profession is the best guess left.
local ns = freshLoad()
professionFixtures()
Wow.expansionNames = {}
_G.GetProfessionInfo = nil
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
local newest = ns.db.professions.chars["Tester-TestRealm"] or { professions = {} }
check(#newest.professions == 2, "newest-variant fallback keeps one line per profession",
    #newest.professions)
check(newest.professions[1] and newest.professions[1].current == 785,
    "newest-variant fallback picks the current expansion", newest.professions[1]
        and newest.professions[1].current)
check(ns.ProfessionTracker.lastStrategy == "newest variant", "newest-variant source reported",
    ns.ProfessionTracker.lastStrategy)
_G.GetProfessionInfo = realGetProfessionInfo

-- A failed read must not wipe a snapshot an alt already recorded, and the
-- diagnostic command must survive a client that answers nothing.
local ns = freshLoad()
Wow.professions = {}
Wow.allProfessionVariants = {}
Wow.currencies = {}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.professions.chars["Tester-TestRealm"].professions = {
    { name = "Alchemy", current = 900, max = 1000, capturedAt = Wow.now,
        rechargeAmount = 0, rechargeCycleSeconds = 0 },
}
Wow.fire("CURRENCY_DISPLAY_UPDATE")
local kept = ns.db.professions.chars["Tester-TestRealm"]
check(#kept.professions == 1, "a failed read keeps the previous snapshot", #kept.professions)
ns.HandleCommand("profs debug")
local diagnostics = false
for _, message in ipairs(Wow.messages) do
    if message:find("concentration diagnostics", 1, true) then
        diagnostics = true
    end
end
check(diagnostics, "profs debug prints diagnostics")

-- A source that answers before the currency data is ready must not wipe a
-- snapshot either: an empty read is not evidence that the alt has no
-- professions.
local ns = freshLoad()
professionFixtures()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
check(#ns.db.professions.chars["Tester-TestRealm"].professions == 2,
    "a good snapshot is recorded before the empty read")
Wow.currencies = {}
Wow.fire("CURRENCY_DISPLAY_UPDATE")
local afterEmpty = ns.db.professions.chars["Tester-TestRealm"].professions
check(#afterEmpty == 2, "an empty read keeps the professions already stored", #afterEmpty)

-- Only the first login of a session goes through the feature's OnEnable, so a
-- character switch has to be picked up by PLAYER_ENTERING_WORLD - and that
-- event can arrive before the client answers for professions.
local ns = freshLoad()
professionFixtures()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
check(ns.db.professions.chars["Tester-TestRealm"] ~= nil, "the first login is recorded")

Wow.playerName = "Alt"
Wow.professions = {}
Wow.allProfessionVariants = {}
Wow.fire("PLAYER_ENTERING_WORLD", false, false)
check(#Wow.timers == 1, "a login that reads nothing schedules a retry", #Wow.timers)

professionFixtures()
Wow.playerName = "Alt"
Wow.runTimers()

local alt = ns.db.professions.chars["Alt-TestRealm"] or { professions = {} }
check(#alt.professions == 2, "the retried scan records the alt", #alt.professions)
rows = ns.ProfessionTracker:GetReport()
check(#rows == 2, "both characters are reported", #rows)

-- Opening the panel reads the character the player is on, even when no scan
-- event ran for it.
professionFixtures()
Wow.playerName = "Third"
ns.HandleCommand("profs")
local third = ns.db.professions.chars["Third-TestRealm"] or { professions = {} }
check(#third.professions == 2, "opening the panel scans the current character",
    #third.professions)

-- The slot indices are literals, so a client that makes GetProfessions itself
-- unreadable still yields the character's professions.
local ns = freshLoad()
professionFixtures()
_G.GetProfessions = nil
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
local literal = ns.db.professions.chars["Tester-TestRealm"] or { professions = {} }
check(#literal.professions == 2, "literal slot indices work without GetProfessions",
    #literal.professions)
check(ns.ProfessionTracker.lastStrategy == "current expansion",
    "slot lines without a concentration currency defer to the expansion list",
    ns.ProfessionTracker.lastStrategy)
-- The literal sweep has to reach the client's slot numbering (7, 8, 9), not the
-- classic 1..5, or a second profession is silently lost.
Wow.clearMessages()
ns.HandleCommand("profs debug")
local slotDump = table.concat(Wow.messages, "\n")
check(slotDump:find("source 'character slots': 3 skill lines", 1, true),
    "the literal sweep covers the slot indices above 7", slotDump)
_G.GetProfessions = function()
    local slots = {}
    for index, profession in ipairs(Wow.professions) do
        slots[index] = profession.skillIndex
    end
    return unpack(slots)
end

-- The diagnostic dump names the stored characters, so "nothing stored" and
-- "stored but not drawn" can be told apart.
Wow.clearMessages()
ns.HandleCommand("profs debug")
local dump = table.concat(Wow.messages, "\n")
check(dump:find("stored characters: 1", 1, true), "debug reports the stored character count")
check(dump:find("Tester-TestRealm: 2 profession(s)", 1, true),
    "debug lists each stored character", dump)

-- Ordering is by concentration, highest first.
local ns = freshLoad()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.professions = { chars = {
    ["A-Realm"] = { name = "A", class = "HUNTER", lastSeen = Wow.now,
        professions = { { name = "Alchemy", current = 900, max = 1000, capturedAt = Wow.now,
            rechargeAmount = 0, rechargeCycleSeconds = 0 } } },
    ["B-Realm"] = { name = "B", class = "WARRIOR", lastSeen = Wow.now,
        professions = { { name = "Blacksmithing", current = 500, max = 1000, capturedAt = Wow.now,
            rechargeAmount = 0, rechargeCycleSeconds = 0 } } },
} }

rows = ns.ProfessionTracker:GetReport()
check(#rows == 2, "every alt with concentration is listed", #rows)
check(rows[1].name == "A" and rows[2].name == "B", "highest concentration sorts first")

-- Window rendering for the professions view: one line per character, both
-- professions separated by a pipe. A character with nothing readable is
-- counted in the footer instead of disappearing without a trace.
ns.db.professions = { chars = {
    ["A-Realm"] = { name = "A", class = "HUNTER", lastSeen = Wow.now,
        professions = {
            { name = "Alchemy", current = 1000, max = 1000, capturedAt = Wow.now,
                rechargeAmount = 0, rechargeCycleSeconds = 0 },
            { name = "Inscription", current = 743, max = 1000, capturedAt = Wow.now,
                rechargeAmount = 0, rechargeCycleSeconds = 0 },
        } },
    ["Silent-Realm"] = { name = "Silent", class = "MAGE", lastSeen = Wow.now,
        professions = {} },
} }

local built, buildError = pcall(function()
    ns.ProfessionWindow:Show()
end)
check(built, "profession window builds and refreshes", buildError)
check(ns.ProfessionWindow:IsShown(), "profession window reports itself shown")

local rendered = {}
for _, fontString in ipairs(Wow.fontStrings) do
    rendered[#rendered + 1] = fontString.text or ""
end
local renderedText = table.concat(rendered, " ")
-- Drop escape codes so the layout can be asserted as the player sees it.
local plainText = renderedText:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
check(plainText:find("Alchemy 1000/1000 | Inscription 743/1000", 1, true),
    "both professions render on one line, pipe separated", plainText)
check(renderedText:find("|cff33ff33"), "capped value is highlighted")
check(plainText:find("1 alt(s) recorded no concentration", 1, true),
    "characters without concentration are reported in the footer", plainText)

-- Profession rows beyond the cap are counted in the footer.
ns.db.professions = { chars = {} }
for index = 1, 16 do
    ns.db.professions.chars[("Alt%d-Realm"):format(index)] = {
        name = ("Alt%d"):format(index), class = "HUNTER", lastSeen = Wow.now,
        professions = { { name = "Alchemy", current = 1000 - index, max = 1000,
            capturedAt = Wow.now, rechargeAmount = 0, rechargeCycleSeconds = 0 } },
    }
end
ns.ProfessionWindow:Refresh()
check(#ns.ProfessionWindow.rows == 14, "profession window caps the rows it draws",
    #ns.ProfessionWindow.rows)

local cappedProfessions = {}
for _, fontString in ipairs(Wow.fontStrings) do
    cappedProfessions[#cappedProfessions + 1] = fontString.text or ""
end
check(table.concat(cappedProfessions, " "):find("2 more"),
    "profession window reports the hidden rows")

check(ns:GetCommands().profs ~= nil, "profs command registered while the feature is on")
ns:SetFeatureEnabled("profession-tracker", false)
check(ns:GetCommands().profs == nil, "profs command removed when the feature is off")
check(not ns.ProfessionWindow:IsShown(), "disabling the feature hides the window")

-- Saved variables survive a logout: a character recorded in an earlier session
-- must still be reported when a different character logs in later.
MyQolDB = nil
professionFixtures()
Wow.playerName = "Earlier"
local ns = loadAddon()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
check(ns.db.professions.chars["Earlier-TestRealm"] ~= nil,
    "the earlier session recorded its character")

local savedDb = MyQolDB
professionFixtures()
Wow.playerName = "Later"
MyQolDB = savedDb
ns = loadAddon()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
check(ns.db.professions.chars["Earlier-TestRealm"] ~= nil,
    "the earlier character survives the next login")
check(ns.db.professions.chars["Later-TestRealm"] ~= nil,
    "the later character is added to the same table")
check(#ns.ProfessionTracker:GetReport() == 2, "both characters are reported after a relog",
    #ns.ProfessionTracker:GetReport())
Wow.playerName = "Tester"

--------------------------------------------------------------------------
-- Util
--------------------------------------------------------------------------

local ns = freshLoad()
check(ns.Util.IsSecret(1) == false, "IsSecret is false when the API is absent")

_G.issecretvalue = function(value)
    return value == "secret"
end
check(ns.Util.IsSecret("secret") == true, "IsSecret detects secret values")
check(ns.Util.IsSecret("public") == false, "IsSecret passes public values")
local safe, wasSecret = ns.Util.SafeValue("secret")
check(safe == nil and wasSecret == true, "SafeValue reports secret values")
safe, wasSecret = ns.Util.SafeValue(42)
check(safe == 42 and wasSecret == false, "SafeValue returns public values")
_G.issecretvalue = nil

local source = { a = 1, nested = { b = 2 } }
local copy = ns.Util.Copy(source)
copy.nested.b = 3
check(source.nested.b == 2, "Copy is deep")
check(ns.Util.Copy("x") == "x", "Copy passes scalars through")

local target = { keep = "yes", nested = { old = true } }
ns.Util.FillDefaults(target, { keep = "no", added = 1, nested = { old = false, fresh = true } })
check(target.keep == "yes", "FillDefaults keeps existing values")
check(target.added == 1, "FillDefaults adds missing values")
check(target.nested.old == true and target.nested.fresh == true, "FillDefaults merges nested tables")

--------------------------------------------------------------------------
-- Alt sync: probe
--
-- The probe answers what the client will reveal before anything is built on
-- it, and it must never print a value it cannot print.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.actionBar = {
    [1] = { type = "spell", id = 133 },
    [13] = { type = "macro", id = 2 },
    [30] = { type = "spell", id = 999 },
    -- Bar 4 onwards holds character state (consumables, flasks), so a template
    -- never reads it and the probe must not count it.
    [40] = { type = "item", id = 5512 },
}
Wow.knownSpells = { [999] = false }
Wow.baseSpells = { [999] = 111 }
Wow.macroCounts = { 2, 1 }
Wow.macros = {
    [1] = { name = "Food", body = "/use Hearthstone" },
    [2] = { name = "Fireball", body = "/cast Fireball" },
    [121] = { name = "AltOnly", body = "/cast Hearthstone" },
}
Wow.talents = {
    canEdit = true, canChange = true, canAdd = true,
    activeConfigID = 7, configIDs = {},
    importString = string.rep("A", 120), serializationVersion = 2,
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
check(ns:GetCommands().sync ~= nil, "the sync command is registered while enabled")

Wow.clearMessages()
ns.HandleCommand("sync probe")
local probe = table.concat(Wow.messages, "\n")
check(probe:find("3 of 36 filled", 1, true), "the probe counts filled slots in the synced bars", probe)
check(Wow.actionBarReads == 36, "the sweep stops after the third bar", Wow.actionBarReads)
check(probe:find("syncing 36 slot(s)", 1, true), "the probe names the sync scope", probe)
check(probe:find("1 known (0 granted outside the spellbook), 1 rejected", 1, true),
    "spell knowledge is checked", probe)
check(probe:find("spell 999 rejected (base 111, inBook false, known false)", 1, true),
    "a rejected slot is named with both answers and its base spell", probe)
check(probe:find("cap 120 / 30", 1, true), "macro caps come from Constants.MacroConsts", probe)
check(probe:find("121 (character): AltOnly", 1, true),
    "character macros are read past the account cap", probe)
check(probe:find("ID 253", 1, true), "the spec ID is reported, not just the index", probe)
check(probe:find("import string 120 chars", 1, true), "the talent string is measured", probe)
check(probe:find("verdict: bars readable", 1, true), "readable bars are called readable", probe)

-- The two knowledge questions disagree for abilities the client grants without
-- listing them in the spellbook. Such a slot is placeable on this character and
-- must not be reported as rejected, or an import would silently drop it.
local ns = freshLoad()
Wow.actionBar = { [1] = { type = "spell", id = 9484 } }
Wow.knownSpells = { [9484] = false }
Wow.grantedSpells = { [9484] = true }
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
Wow.clearMessages()
ns.HandleCommand("sync probe")
local granted = table.concat(Wow.messages, "\n")
check(granted:find("1 known (1 granted outside the spellbook), 0 rejected", 1, true),
    "a granted ability counts as known, not as rejected", granted)
Wow.grantedSpells = {}

-- Cross-class alignment wants Blizzard's own classification of what an ability
-- is for, so the probe has to show whether that data is readable and what it
-- contains for this spec.
local ns = freshLoad()
Wow.cooldownCategories = { [0] = { 11, 12 }, [1] = { 13 } }
Wow.cooldowns = {
    [11] = { spellID = 8092, category = 0 },
    [12] = { spellID = 15407, category = 0 },
    [13] = { spellID = 9484, category = 1 },
}
Wow.spells = {
    [8092] = { name = "Mind Blast" },
    [15407] = { name = "Mind Flay" },
    [9484] = { name = "Shackle Undead" },
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
Wow.clearMessages()
ns.HandleCommand("sync probe")
local roleOut = table.concat(Wow.messages, "\n")
check(roleOut:find("roles: Essential has 2 entries: Mind Blast (8092), Mind Flay (15407)", 1, true),
    "the probe lists what Blizzard calls essential", roleOut)
check(roleOut:find("roles: Utility has 1 entry: Shackle Undead (9484)", 1, true),
    "the probe lists utility separately", roleOut)
Wow.cooldownCategories, Wow.cooldowns = {}, {}

-- The classification is optional; a client without it must not break the probe.
Wow.clearMessages()
local savedViewer = _G.C_CooldownViewer
_G.C_CooldownViewer = nil
ns.HandleCommand("sync probe")
check(Wow.output():find("roles: C_CooldownViewer or its category enum is missing", 1, true),
    "a client without the cooldown viewer says so", Wow.output())
_G.C_CooldownViewer = savedViewer

-- A client that marks bar contents secret is the outcome the design hinges
-- on, and the probe must report it instead of raising.
local ns = freshLoad()
Wow.actionBar = { [1] = { type = "spell", id = 133 } }
Wow.secretActionFields = true
Wow.talents = {
    canEdit = false, changeError = "You can't do that right now.",
    activeConfigID = 7, configIDs = { 7 }, importString = Wow.secret,
    serializationVersion = 2,
}
_G.issecretvalue = function(value)
    return value == Wow.secret
end
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
Wow.clearMessages()
ns.HandleCommand("sync probe")
local blocked = table.concat(Wow.messages, "\n")
check(blocked:find("verdict: bars unreadable", 1, true),
    "secret bar values are reported as unreadable", blocked)
check(blocked:find("unreadable (secret)", 1, true), "unreadable slots are counted", blocked)
check(blocked:find("no readable import string", 1, true),
    "a secret talent string is named, not printed", blocked)
check(blocked:find("You can't do that right now.", 1, true),
    "the client's own refusal text is shown", blocked)
_G.issecretvalue = nil
Wow.secretActionFields = false

-- Nothing the probe reads is guaranteed to exist, so a bare client still has
-- to produce a verdict.
local ns = freshLoad()
_G.GetActionInfo = nil
_G.C_ActionBar = nil
_G.C_SpellBook = nil
_G.GetNumMacros = nil
_G.GetSpecialization = nil
_G.C_ClassTalents = nil
_G.C_Traits = nil
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
Wow.clearMessages()
ns.HandleCommand("sync probe")
local bare = table.concat(Wow.messages, "\n")
check(bare:find("GetActionInfo", 1, true) and bare:find("missing", 1, true),
    "missing APIs are named", bare)
check(bare:find("verdict: bars readable but empty", 1, true),
    "a bare client still yields a verdict", bare)
Wow.install()

--------------------------------------------------------------------------
-- Alt sync: capture
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerName = "Tester"
Wow.actionBar = {
    [1] = { type = "spell", id = 133 },
    [13] = { type = "macro", id = 2 },
    -- Consumables live on the later bars and are per character, never synced.
    [40] = { type = "item", id = 5512 },
}
Wow.macros = {
    [1] = { name = "Unused", body = "/yell" },
    [2] = { name = "Fireball", body = "/cast Fireball" },
}
Wow.macroCounts = { 2, 0 }
Wow.talents = {
    activeConfigID = 7, configIDs = {},
    importString = string.rep("B", 105), serializationVersion = 2,
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }

ns.HandleCommand("sync save")
local record = setOf(ns.db, "HUNTER", 1)
check(record ~= nil, "save stores a template for the class and spec")
check(record and record.filled == 2, "the record counts filled slots", record and record.filled)
check(ns.db.sync.owners["HUNTER"] == "Tester-TestRealm", "save claims an unowned class")
check(record and #record.macros == 1 and record.macros[1].name == "Fireball",
    "only the macros the bars reference are captured",
    record and record.macros and #record.macros)
check(record and record.talents and #record.talents.importString == 105,
    "the talent import string is stored")
check(record and record.talents.specID == 253, "the talent record names its spec",
    record and record.talents and record.talents.specID)
check(record and record.previous == nil, "a first capture has no previous revision")
check(record and record.bars[40] == nil,
    "a slot on the fourth bar is not part of the template", record and record.bars[40])
check(record and record.filled == 2, "only the synced bars are counted", record and record.filled)

-- Rearranging a consumable on bar 4 is not a template change, so it must not
-- change the signature either: `show` would otherwise report churn that no
-- apply will ever act on.
local signatureBefore = record.signature
Wow.actionBar[40] = nil
Wow.actionBar[41] = { type = "item", id = 5512 }
Wow.actionBar[42] = { type = "item", id = 22829 }
Wow.now = Wow.now + 1
ns.HandleCommand("sync save")
check(setOf(ns.db, "HUNTER", 1).signature == signatureBefore,
    "moving consumables on the later bars leaves the signature alone",
    setOf(ns.db, "HUNTER", 1).signature)
Wow.actionBar[40] = { type = "item", id = 5512 }
Wow.actionBar[41], Wow.actionBar[42] = nil, nil
Wow.now = Wow.now + 1

-- Capturing the same layout again must not stack revisions: the timestamp
-- moves, the record does not.
Wow.now = Wow.now + 60
ns.HandleCommand("sync save")
local same = setOf(ns.db, "HUNTER", 1)
check(same == record, "an unchanged capture keeps the same record")
check(same.capturedAt == Wow.now, "an unchanged capture refreshes the timestamp", same.capturedAt)
check(same.previous == nil, "an unchanged capture does not stack revisions")

-- A changed layout keeps one revision back, which is the only undo a template
-- that captures itself on logout can offer.
Wow.actionBar = { [1] = { type = "spell", id = 8092 }, [2] = { type = "spell", id = 15407 } }
ns.HandleCommand("sync save")
local changed = setOf(ns.db, "HUNTER", 1)
check(changed ~= record, "a changed layout stores a new record")
check(changed.previous and changed.previous.filled == 2, "the previous revision is kept",
    changed.previous and changed.previous.filled)
-- Slot count cannot show that a move was noticed: both layouts hold two slots.
-- The signature can, and that is what `show` prints.
check(record.signature and changed.signature and record.signature ~= changed.signature,
    "a moved ability changes the signature",
    tostring(record.signature) .. " -> " .. tostring(changed.signature))
check(changed.previous.signature == record.signature,
    "the previous revision keeps its own signature")

-- A secret read is not evidence that the bars are empty.
_G.issecretvalue = function(value)
    return value == Wow.secret
end
Wow.secretActionFields = true
ns.HandleCommand("sync save")
check(setOf(ns.db, "HUNTER", 1) == changed, "a secret read keeps the stored template")
check(Wow.output():find("came back secret", 1, true), "a secret read says why it refused")
_G.issecretvalue = nil
Wow.secretActionFields = false

-- An alt of the same class must not take over the template by accident.
Wow.playerName = "Alt"
Wow.actionBar = { [1] = { type = "spell", id = 589 } }
ns.HandleCommand("sync save")
check(ns.db.sync.owners["HUNTER"] == "Tester-TestRealm", "an alt cannot claim the template by saving")
check(Wow.output():find("owns the HUNTER template", 1, true), "the refusal names the owner")

ns.HandleCommand("sync show")
local shown = Wow.output()
check(shown:find("owned by Tester-TestRealm", 1, true), "show names the owner", shown)
check(shown:find("this character is not the template", 1, true),
    "show says when this character is not the template", shown)

-- Claiming is explicit, and it captures immediately so a failed read is
-- visible now instead of at the next logout.
Wow.clearMessages()
ns.HandleCommand("sync template")
check(ns.db.sync.owners["HUNTER"] == "Alt-TestRealm", "template takes the class over")
check(Wow.output():find("took the HUNTER template over from Tester-TestRealm", 1, true),
    "taking over is reported", Wow.output())
local altRecord = setOf(ns.db, "HUNTER", 1)
check(altRecord and altRecord.capturedBy == "Alt-TestRealm", "claiming captures straight away",
    altRecord and altRecord.capturedBy)

-- Logout captures, but only for the character that owns the class template.
Wow.clearMessages()
Wow.fire("PLAYER_LOGOUT")
local afterLogout = setOf(ns.db, "HUNTER", 1)
check(afterLogout.capturedAt == Wow.now, "logout refreshes the owner's template")

Wow.playerName = "Stranger"
Wow.now = Wow.now + 30
Wow.fire("PLAYER_LOGOUT")
check(setOf(ns.db, "HUNTER", 1).capturedAt ~= Wow.now,
    "a non-owner's logout does not touch the template")

-- Logout teardown answers 0 for the spec while the bars still read. The record
-- must keep the ID remembered earlier in the session, not store a zero.
Wow.playerName = "Alt"
Wow.specInfoUnavailable = true
Wow.fire("PLAYER_LOGOUT")
local afterTeardown = setOf(ns.db, "HUNTER", 1)
check(afterTeardown.specID == 253, "a logout capture keeps the remembered spec ID",
    afterTeardown.specID)
Wow.specInfoUnavailable = false

-- A record written before the signature existed is repaired by the next
-- capture even when the layout itself is unchanged.
afterTeardown.signature = nil
afterTeardown.specID = 0
Wow.clearMessages()
ns.HandleCommand("sync show")
check(Wow.output():find("sig -", 1, true),
    "a record without a signature shows a dash, not nil", Wow.output())
ns.HandleCommand("sync save")
local repaired = setOf(ns.db, "HUNTER", 1)
check(repaired == afterTeardown, "repair does not stack a revision",
    "a new record means the layout compared unequal")
check(type(repaired.signature) == "string" and #repaired.signature == 8,
    "an unchanged capture backfills the signature", repaired.signature)
check(repaired.specID == 253, "an unchanged capture repairs a zero spec ID", repaired.specID)

-- Saved data from before the guard can hold a 0 in the cache or in a record. 0
-- means "the client could not answer", so it is dropped at load: a stale 0 is
-- truthy, and serving it copies it into every later capture and prints it as if
-- it were a spec.
ns.db.sync.specIDs["HUNTER"] = { [1] = 0 }
repaired.specID = 0
Wow.specInfoUnavailable = true
loadAddon()
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
check(next(ns.db.sync.specIDs["HUNTER"] or {}) == nil,
    "a zero spec ID is dropped from the cache", ns.db.sync.specIDs["HUNTER"] and 1)
check(repaired.specID == nil, "a zero spec ID is cleared from the stored record",
    repaired.specID)

local shown = setOf(ns.db, "HUNTER", 1)
Wow.clearMessages()
ns.HandleCommand("sync show")
check(Wow.output():find("ID -", 1, true),
    "an unknown spec ID reads as a dash, not 0 or nil", Wow.output())

-- A live read puts it back, in the record and in the cache.
Wow.specInfoUnavailable = false
ns.HandleCommand("sync save")
check(shown.specID == 253, "a live read repairs the record once the cache is clean",
    shown.specID)
check(ns.db.sync.specIDs["HUNTER"] and ns.db.sync.specIDs["HUNTER"][1] == 253,
    "the live read is remembered again")

-- A spec change only fires the capture after the client has swapped the bars.
Wow.playerName = "Alt"
Wow.actionBar = { [1] = { type = "spell", id = 34914 } }
Wow.clearMessages()
Wow.fire("PLAYER_SPECIALIZATION_CHANGED", "player")
check(#Wow.timers == 1, "a spec change defers the capture", #Wow.timers)
-- The capture waits for the client to settle: one poll to read the state, the
-- next to see it unchanged.
Wow.runTimers()
Wow.runTimers()
local afterSpec = setOf(ns.db, "HUNTER", 1)
check(afterSpec.bars[1] and afterSpec.bars[1].id == 34914,
    "the deferred capture reads the new spec's bars",
    afterSpec.bars[1] and afterSpec.bars[1].id)

ns.HandleCommand("sync show")
check(Wow.output():find("spec 1", 1, true), "show lists the stored specs", Wow.output())

--------------------------------------------------------------------------
-- Alt sync: planning and diff
--
-- Bars 1-3 carry combat muscle memory, so positions must never move. These
-- checks pin that down before any write path exists.
--------------------------------------------------------------------------

local ns = freshLoad()
local Sync = ns.AltSync

-- PlanBars walks whatever bars are configured, and these fixtures use slots
-- 13-36, so the main bar's pages 1-3 are configured here instead of the default
-- combat rows (1, 6, 5).
Wow.fire("ADDON_LOADED", "MyQol")
ns.db.sync = ns.db.sync or {}
ns.db.sync.bars = { 1, 2, 3 }

local template = {
    [1] = { type = "spell", id = 8092 },
    [3] = { type = "spell", id = 15407 },
}
local shifted = {
    [1] = { type = "spell", id = 8940 },
    [2] = { type = "spell", id = 8092 },
    [3] = { type = "spell", id = 15407 },
}
local ops = Sync:PlanBars(template, shifted)
check(#ops == 2, "a shifted ability is placed back, not left where it is", #ops)
check(ops[1].op == "place" and ops[1].slot == 1, "the plan targets the template's slot",
    ops[1] and (ops[1].op .. " " .. tostring(ops[1].slot)))
check(ops[2].op == "clear" and ops[2].slot == 2,
    "a slot the template leaves empty is cleared, so the gap is real",
    ops[2] and (ops[2].op .. " " .. tostring(ops[2].slot)))

local same = Sync:PlanBars(template, template)
check(#same == 0, "an identical layout needs no operations", #same)

-- Nothing is ever renumbered: the operation list is keyed by the template's own
-- slot numbers, whatever the target happens to hold.
local far = { [30] = { type = "spell", id = 15407 } }
local farOps = Sync:PlanBars(template, far)
local slots = {}
for _, entry in ipairs(farOps) do
    slots[#slots + 1] = entry.slot
end
table.sort(slots)
check(#slots == 3 and slots[1] == 1 and slots[2] == 3 and slots[3] == 30,
    "operations stay on their own slots", table.concat(slots, ","))

-- Macro identity is content, not index: the same macro on two characters sits
-- at different indices (account pool vs character pool).
Wow.macros = {
    [2] = { name = "Fireball", body = "/cast Fireball" },
    [121] = { name = "Fireball", body = "/cast Fireball" },
    [122] = { name = "Fireball", body = "/cast Greater Fireball" },
}
local macroTemplate = { [4] = { type = "macro", id = 121 } }
check(#Sync:PlanBars(macroTemplate, { [4] = { type = "macro", id = 2 } }) == 0,
    "the same macro at another index needs no operation")
local bodyOps = Sync:PlanBars(macroTemplate, { [4] = { type = "macro", id = 122 } })
check(#bodyOps == 1 and bodyOps[1].op == "place",
    "a macro with the same index but another body is replaced", #bodyOps)

-- 12.x reports some spells as macro actions carrying a *spell* ID and subType
-- "spell". That is a spell, so a slot holding it must match a plain spell slot
-- instead of being rewritten on every run.
local spellAsMacro = { [11] = { type = "macro", id = 121536, subType = "spell" } }
check(#Sync:PlanBars(spellAsMacro, { [11] = { type = "spell", id = 121536 } }) == 0,
    "a spell reported as a macro action matches a plain spell slot")
check(#Sync:PlanBars({ [11] = { type = "spell", id = 121536 } }, spellAsMacro) == 0,
    "and the other way round")

-- diff is read-only and speaks in slots.
local ns = freshLoad()
Wow.actionBar = {
    [1] = { type = "spell", id = 8092 },
    [3] = { type = "spell", id = 15407 },
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
ns.HandleCommand("sync template")
Wow.clearMessages()
ns.HandleCommand("sync diff")
check(Wow.output():find("already match", 1, true),
    "diff says so when the bars already match", Wow.output())

Wow.actionBar = {
    [1] = { type = "spell", id = 8092 },
    [2] = { type = "item", id = 5512 },
    [3] = { type = "spell", id = 8940 },
}
local storedBefore = setOf(ns.db, "HUNTER", 1)
Wow.clearMessages()
ns.HandleCommand("sync diff")
local diffOut = Wow.output()
check(diffOut:find("slot  3: place spell 15407", 1, true),
    "diff names the slot and what would be placed", diffOut)
check(diffOut:find("slot  2: clear", 1, true),
    "diff names the slot it would empty", diffOut)
check(setOf(ns.db, "HUNTER", 1) == storedBefore,
    "diff changes nothing")

-- Slot numbers are the client's; the rows a player sees are Edit Mode's. The dump
-- exists so a visual row can be matched to slots by a read, not by icon-watching.
local ns = freshLoad()
Wow.actionBar = {
    [1] = { type = "spell", id = 8092 },
    [13] = { type = "macro", id = 121536, subType = "spell" },
    [37] = { type = "item", id = 5512 },
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
Wow.clearMessages()
ns.HandleCommand("sync slots")
local slotsOut = Wow.output()
check(slotsOut:find("Action Bar 1 (page 1), slots 1-12, synced: 1=spell8092", 1, true),
    "slots names the bar, its page, its range and its first slot", slotsOut)
check(slotsOut:find("13=spell121536", 1, true),
    "a macro-shaped spell is dumped as the spell it is", slotsOut)
check(slotsOut:find("Action Bar 4 (page 4), slots 37-48, not synced: 37=item5512", 1, true),
    "a bar outside the configured set is labelled not synced", slotsOut)
check(slotsOut:find("Action Bar 8 (page 15), slots 169-180", 1, true),
    "every bar the client has is dumped", slotsOut)
check(slotsOut:find("Action Bar 2 (page 6), slots 61-72", 1, true),
    "the bar behind Edit Mode's \"Action Bar 2\" is page 6", slotsOut)

-- A signature over the live synced bars turns "did the bars change" into a
-- comparison: same signature after switching loadout means the same set.
local signatureLine = slotsOut:match("synced bars signature: (%x+)")
check(signatureLine ~= nil, "slots prints a signature over the synced bars", slotsOut)
Wow.actionBar[1] = nil
Wow.actionBar[2] = { type = "spell", id = 8092 }
Wow.clearMessages()
ns.HandleCommand("sync slots")
local movedSignature = Wow.output():match("synced bars signature: (%x+)")
check(movedSignature ~= nil and movedSignature ~= signatureLine,
    "moving a synced ability changes the signature",
    tostring(signatureLine) .. " -> " .. tostring(movedSignature))

--------------------------------------------------------------------------
-- Alt sync: bar scope
--
-- The rows a player fights on are not slots 1-36: the client gives every bar
-- frame its own action page (MultiBarBottomLeft is page 6, MultiBarBottomRight
-- page 5), so "Action Bar 2" is slots 61-72 and "Action Bar 3" is 49-60. Getting
-- this wrong synced two bars nobody can see, so the default, the command and the
-- refusal that protects a template from another set are all pinned here.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerClass = "HUNTER"
Wow.actionBar = {
    [1] = { type = "spell", id = 133 },
    [62] = { type = "spell", id = 8092 },
    [30] = { type = "spell", id = 589 },
    -- A consumables row, which is what bars past the combat ones look like.
    [49] = { type = "item", id = 5512 },
    [50] = { type = "summonmount", id = 268435455 },
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")

Wow.clearMessages()
ns.HandleCommand("sync bars")
local barsOut = Wow.output()
check(barsOut:find("bars synced: Action Bar 1, Action Bar 2, Action Bar 3 (36 slot(s))", 1, true),
    "the default covers the three combat rows", barsOut)
check(barsOut:find("2 Action Bar 2", 1, true) and barsOut:find("61-72", 1, true),
    "the listing names the slots each row answers to", barsOut)

-- The point of the listing: what a row holds decides whether it belongs in a
-- template, and Edit Mode's checkboxes cannot answer that.
check(barsOut:find("3 Action Bar 3", 1, true)
    and barsOut:find("consumables, leave per character", 1, true),
    "a row of items and mounts is called consumables", barsOut)
check(barsOut:find("what the bars hold suggests: /mq sync bars 1 2 5", 1, true),
    "the suggestion leaves the consumables row out", barsOut)

ns.HandleCommand("sync template")
local scoped = setOf(ns.db, "HUNTER", 1)
check(scoped.pages and scoped.pages[1] == 1 and scoped.pages[2] == 6 and scoped.pages[3] == 5,
    "the record is stamped with the bar set it was captured over")
check(scoped.bars[62] and scoped.bars[62].id == 8092,
    "a slot on Action Bar 2 is captured", scoped.bars[62] and scoped.bars[62].id)
check(scoped.bars[30] == nil,
    "a slot outside the configured bars is not captured")

-- The set is configurable, and stored as pages so a record keeps its meaning.
ns.HandleCommand("sync bars 1 2")
check(ns.db.sync.bars[1] == 1 and ns.db.sync.bars[2] == 6,
    "bars are stored as action pages, in the order asked for")

Wow.clearMessages()
ns.HandleCommand("sync diff")
local mismatch = Wow.output()
check(mismatch:find(
    "captured over Action Bar 1, Action Bar 2, Action Bar 3 but this character syncs Action Bar 1, Action Bar 2",
    1, true),
    "a record from another bar set is refused, not planned against slots it never read",
    mismatch)

Wow.clearMessages()
ns.HandleCommand("sync bars 9")
check(Wow.output():find("is not a bar", 1, true),
    "a bar number that does not exist is refused", Wow.output())

--------------------------------------------------------------------------
-- Alt sync: apply
--
-- Apply is the only code in the addon that writes to a character, so these
-- checks follow one run end to end: capture on the template character, apply on
-- an alt, read every slot back, undo it, apply again, then every refusal.
--------------------------------------------------------------------------

local ns = freshLoad()
local Sync = ns.AltSync

local function countMacros()
    local total = 0
    for _ in pairs(Wow.macros) do
        total = total + 1
    end
    return total
end

Wow.playerName = "Tester"
Wow.playerClass = "HUNTER"
Wow.inCombat = false
Wow.cursor = nil
Wow.secretActionFields = false
Wow.itemCounts = { [5512] = 5 }
Wow.macros = { [121] = { name = "Burst", icon = 133, body = "/cast Fireball" } }
Wow.macroCounts = { 0, 1 }
Wow.actionBar = {
    [1] = { type = "spell", id = 8092 },
    [3] = { type = "spell", id = 15407 },
    [13] = { type = "macro", id = 121 },
    -- A spell the client reports as a macro action; it must be captured and
    -- placed as the spell it is.
    [11] = { type = "macro", id = 121536, subType = "spell" },
    -- An item and a companion on the combat bars: the template stores both, and
    -- apply has to be honest about what it can and cannot reproduce.
    [20] = { type = "item", id = 22829 },
    [31] = { type = "summon", id = 35507, subType = "CRITTER" },
    -- Bar 4 is out of scope and must survive any apply untouched.
    [40] = { type = "item", id = 5512 },
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
ns.HandleCommand("sync template")
local record = setOf(ns.db, "HUNTER", 1)
check(record and record.bars[13] and record.bars[13].type == "macro",
    "the template stores its macro slot")
check(record and record.bars[11] and record.bars[11].type == "spell"
    and record.bars[11].id == 121536,
    "a spell reported as a macro action is stored as a spell",
    record and record.bars[11] and record.bars[11].type)
check(record and record.macros and #record.macros == 1
    and record.macros[1].body == "/cast Fireball",
    "the template carries the macro its bars use")

-- The alt: one ability in the wrong place, a defenceless slot 2, no macro of its
-- own, its own consumable where the template wants one it does not carry.
Wow.playerName = "Alt"
Wow.actionBar = {
    [1] = { type = "spell", id = 8940 },
    [2] = { type = "item", id = 5512 },
    [20] = { type = "item", id = 5512 },
    [40] = { type = "item", id = 5512 },
}
Wow.macros = { [1] = { name = "Food", icon = 1, body = "/use Hearthstone" } }
Wow.macroCounts = { 1, 0 }
Wow.clearMessages()
ns.HandleCommand("sync apply")
local applied = Wow.output()

check(Wow.actionBar[1] and Wow.actionBar[1].id == 8092,
    "apply places the template's ability on its own slot", Wow.actionBar[1] and Wow.actionBar[1].id)
check(Wow.actionBar[2] == nil, "apply clears a slot the template leaves empty")
check(Wow.actionBar[3] and Wow.actionBar[3].id == 15407,
    "apply keeps the rest of the layout in place", Wow.actionBar[3] and Wow.actionBar[3].id)
check(Wow.actionBar[20] and Wow.actionBar[20].id == 5512,
    "an item the alt does not carry leaves the alt's own item untouched",
    Wow.actionBar[20] and Wow.actionBar[20].id)
check(applied:find("left the alt's own action here", 1, true),
    "the report says the item slot was kept, not failed", applied)
check(Wow.actionBar[31] == nil, "an action type that cannot be reproduced is skipped")
check(Wow.actionBar[40] and Wow.actionBar[40].id == 5512,
    "bars past the third are never touched")
check(Wow.actionBar[11] and Wow.actionBar[11].type == "spell"
    and Wow.actionBar[11].id == 121536,
    "a macro-shaped spell is placed through the spellbook, not as a macro",
    Wow.actionBar[11] and (Wow.actionBar[11].type .. " " .. tostring(Wow.actionBar[11].id)))
check(applied:find("4 placed, 1 cleared, 2 skipped, 0 landed wrong", 1, true),
    "the report counts what happened", applied)
check(applied:find("not in the bags", 1, true), "the skipped item gives its reason", applied)
check(applied:find("summon actions are not synced yet", 1, true),
    "the skipped companion gives its reason", applied)

local macroSlot = Wow.actionBar[13]
check(macroSlot and macroSlot.type == "macro" and macroSlot.id ~= nil,
    "the macro slot is filled", macroSlot and macroSlot.type)
local created = macroSlot and Wow.macros[macroSlot.id]
check(created and created.name == "Burst" and created.body == "/cast Fireball",
    "the missing macro is created with the template's name and body",
    created and (tostring(created.name) .. " / " .. tostring(created.body)))
check(created and created.isCharacter == true, "a new macro goes to the character pool")
check(countMacros() == 2, "exactly one macro was added", countMacros())

-- Undo restores what apply replaced, and only that.
Wow.clearMessages()
ns.HandleCommand("sync undo")
local undone = Wow.output()
check(Wow.actionBar[1] and Wow.actionBar[1].id == 8940,
    "undo puts the alt's own ability back", Wow.actionBar[1] and Wow.actionBar[1].id)
check(Wow.actionBar[2] and Wow.actionBar[2].type == "item" and Wow.actionBar[2].id == 5512,
    "undo puts a cleared item back", Wow.actionBar[2] and Wow.actionBar[2].id)
check(Wow.actionBar[13] == nil, "undo clears the slot apply filled")
check(undone:find("bars as they were", 1, true), "undo says what it restored", undone)

Wow.clearMessages()
ns.HandleCommand("sync undo")
check(Wow.output():find("nothing to undo", 1, true),
    "undo is consumed, not repeatable", Wow.output())

-- A second apply must reuse the macro it created rather than stack a duplicate
-- next to it: the same macro is the same name and body, whatever its index.
Wow.clearMessages()
ns.HandleCommand("sync apply")
local reapplied = Wow.output()
check(countMacros() == 2, "a second apply creates no second macro", countMacros())
check(reapplied:find("1 macro(s): 0 created, 1 reused", 1, true),
    "the report says the macro was reused", reapplied)
check(Wow.macros[Wow.actionBar[13].id].body == "/cast Fireball",
    "the reused macro still holds the template's body")

-- A template macro that lived in the *general* pool (index below the account
-- cap) and is no longer there was renamed or deleted account-wide. The alt gets
-- its own copy, and the report says so instead of silently diverging: later
-- edits to the general macro will not reach that copy.
Wow.actionBar[13] = nil
Wow.macros[Wow.macros and 121 or 121] = nil
local accountTemplate = {
    bars = { [13] = { type = "macro", id = 5 } },
    pages = record.pages,
    macros = { { index = 5, name = "Gone", icon = 133, body = "/cast Smite" } },
}
Wow.clearMessages()
local generalReport = ns.AltSync:Apply(accountTemplate)
check(generalReport and generalReport.macrosCreated == 1,
    "a general macro that is gone is recreated on this character",
    generalReport and generalReport.macrosCreated)
local noted = false
for _, line in ipairs(generalReport and generalReport.lines or {}) do
    if line:find("was a general macro and is gone", 1, true) then
        noted = true
    end
end
check(noted, "the report explains the local copy of a missing general macro",
    table.concat(generalReport and generalReport.lines or {}, " | "))

-- A full character pool is a refusal with a reason, not a fallback into the
-- account pool: an account macro would show up on every character on the
-- account. The slot stays empty and the rest of the run still lands.
local macrosBefore = countMacros()
Wow.actionBar[13] = nil
-- The alt's macro is gone (deleted since the last run) and its character pool is
-- full: there is nowhere to put the template's macro back.
Wow.macros = { [1] = { name = "Food", icon = 1, body = "/use Hearthstone" } }
Wow.macroCounts = { 1, 30 }
local macrosWhenFull = countMacros()
Wow.clearMessages()
ns.HandleCommand("sync apply")
local fullPool = Wow.output()
check(fullPool:find("no character macro slots left (30/30)", 1, true),
    "a full character macro pool is reported as such", fullPool)
check(fullPool:find("its macro is missing here", 1, true),
    "the slot reports the missing macro, not a generic failure", fullPool)
check(Wow.actionBar[13] == nil, "the macro slot is left empty")
check(countMacros() == macrosWhenFull,
    "nothing is written into the shared account pool", countMacros())
check(Wow.actionBar[1] and Wow.actionBar[1].id == 8092,
    "the rest of the run still lands", Wow.actionBar[1] and Wow.actionBar[1].id)

Wow.macros[121] = { name = "Burst", icon = 133, body = "/cast Fireball" }
Wow.macroCounts = { 1, 1 }

-- A pickup the client refuses is explained by the spellbook rather than left as
-- "the client would not pick it up": a racial or another class's ability is not
-- in this character's book, and that is the sentence the player can act on.
Wow.refusedPickups = { [8092] = true }
Wow.knownSpells = { [8092] = false }
Wow.actionBar[1] = { type = "spell", id = 8940 }
Wow.clearMessages()
ns.HandleCommand("sync apply")
local refused = Wow.output()
check(refused:find("spell 8092 (not in this character's spellbook)", 1, true),
    "a refused spell names the spellbook as the reason", refused)
check(Wow.actionBar[1] == nil, "a refused pickup leaves the slot empty, not shifted")
Wow.refusedPickups = {}
Wow.knownSpells = {}

-- Refusals happen before the first write, so a rejected run changes nothing.
Wow.inCombat = true
Wow.actionBar[1] = { type = "spell", id = 8940 }
Wow.clearMessages()
ns.HandleCommand("sync apply")
check(Wow.output():find("apply refused: in combat", 1, true),
    "apply refuses in combat", Wow.output())
check(Wow.actionBar[1].id == 8940, "a refused apply leaves the bars alone")
Wow.inCombat = false

Wow.cursor = { kind = "spell", id = 133 }
Wow.clearMessages()
ns.HandleCommand("sync apply")
check(Wow.output():find("something is on the cursor", 1, true),
    "apply refuses while something is on the cursor", Wow.output())
check(Wow.actionBar[1].id == 8940, "a cursor refusal leaves the bars alone")
Wow.cursor = nil

-- A secret slot is a read the addon must not arithmetic on, and a bar it cannot
-- read is a bar it must not rewrite.
local originalIsSecret = _G.issecretvalue
_G.issecretvalue = function(value)
    return value == Wow.secret
end
Wow.secretActionFields = true
Wow.clearMessages()
ns.HandleCommand("sync apply")
check(Wow.output():find("slot(s) came back secret", 1, true),
    "apply refuses a bar it cannot read", Wow.output())
check(Wow.actionBar[1].id == 8940, "a secret-bar refusal leaves the bars alone")
Wow.secretActionFields = false
_G.issecretvalue = originalIsSecret

-- Following is opt-in per character, and the owner never follows itself.
Wow.clearMessages()
ns.HandleCommand("sync follow")
check(Wow.output():find("applies the HUNTER template on login", 1, true),
    "an alt can opt in to the template", Wow.output())
check(ns.db.sync.follow["Alt-TestRealm"] == true, "the opt-in is stored per character")

Wow.actionBar = { [1] = { type = "spell", id = 8940 } }
Wow.clearMessages()

-- PLAYER_ENTERING_WORLD also fires on zoning and on a UI reload, and neither may
-- overwrite bars the player is looking at.
Wow.fire("PLAYER_ENTERING_WORLD", false, false)
check(#Wow.timers == 0, "zoning does not schedule a follow apply", #Wow.timers)
Wow.fire("PLAYER_ENTERING_WORLD", false, true)
check(#Wow.timers == 0, "a UI reload does not schedule a follow apply", #Wow.timers)

Wow.fire("PLAYER_ENTERING_WORLD", true, false)
check(#Wow.timers > 0, "a following character schedules the login apply", #Wow.timers)
Wow.runTimers()
check(Wow.actionBar[1] and Wow.actionBar[1].id == 8092,
    "the login apply lands the template", Wow.actionBar[1] and Wow.actionBar[1].id)

Wow.playerName = "Tester"
Wow.clearMessages()
ns.HandleCommand("sync follow")
check(Wow.output():find("owns the HUNTER template", 1, true),
    "the owner does not follow its own template", Wow.output())
check(ns.db.sync.follow["Tester-TestRealm"] == nil, "the owner is never marked as following")

--------------------------------------------------------------------------
-- Alt sync: interrupt roles
--
-- Cross-class alignment starts with one role and no layout: the job now is to
-- record where each class puts its interrupt, so a layout can be chosen later
-- from data instead of taste.
--------------------------------------------------------------------------
local ns = freshLoad()
Wow.playerName = "Tester"
Wow.playerClass = "HUNTER"
Wow.spells = { [147362] = { name = "Counter Shot" } }
Wow.actionBar = {
    [1] = { type = "spell", id = 133 },
    [12] = { type = "spell", id = 147362 },
}
Wow.interruptSlots = { [12] = true }
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }

ns.HandleCommand("sync save")
local hunter = setOf(ns.db, "HUNTER", 1)
check(hunter.bars[12].role == "interrupt", "capture marks the interrupt slot",
    hunter.bars[12].role)
check(hunter.bars[1].role == nil, "a non-interrupt slot carries no role", hunter.bars[1].role)

-- The client answers per slot, so a slot that is not an interrupt must not be
-- marked just because it holds a spell.
Wow.clearMessages()
ns.HandleCommand("sync roles")
local roles = Wow.output()
check(roles:find('HUNTER spec 1 (ID 253), the active set: interrupt on slot 12, Counter Shot (147362)', 1, true),
    "roles names the slot and the spell", roles)
check(roles:find("1 on slot 12", 1, true), "roles summarises the slots in use", roles)

-- A second class, to show the review view is cross-class and does not need the
-- other class to be logged in: the role was stored with its template.
Wow.playerName = "Second"
Wow.playerClass = "PRIEST"
Wow.actionBar = { [11] = { type = "spell", id = 8092 } }
Wow.spells[8092] = { name = "Mind Blast" }
Wow.interruptSlots = {}
ns.HandleCommand("sync save")
Wow.clearMessages()
ns.HandleCommand("sync roles")
local crossClass = Wow.output()
check(crossClass:find('PRIEST spec 1 (ID 253), the active set: |cffffaa00no interrupt recorded', 1, true),
    "a template without an interrupt says so", crossClass)
check(crossClass:find('HUNTER spec 1 (ID 253), the active set: interrupt on slot 12', 1, true),
    "the other class is still reported", crossClass)
check(crossClass:find("2 template(s): 1 on slot 12", 1, true),
    "the summary counts every template and every slot in use", crossClass)

-- A template recorded before roles existed gains them on the next capture even
-- though the layout did not change. Run as the owner: an alt is refused.
Wow.playerName = "Tester"
Wow.playerClass = "HUNTER"
Wow.actionBar = { [1] = { type = "spell", id = 133 }, [12] = { type = "spell", id = 147362 } }
Wow.interruptSlots = { [12] = true }
hunter.bars[12].role = nil
ns.HandleCommand("sync save")
check(setOf(ns.db, "HUNTER", 1).bars[12].role == "interrupt",
    "an unchanged capture backfills roles", setOf(ns.db, "HUNTER", 1).bars[12].role)
check(setOf(ns.db, "HUNTER", 1).previous == nil,
    "backfilling a role does not stack a revision")

--------------------------------------------------------------------------
-- Alt sync: the main bar is page-driven
--
-- Slots 1-12 are not fixed slots: while a vehicle, override, druid form (temp
-- shapeshift) or bonus bar is up, MainActionBar is pointed at another page. A
-- capture there would file that page as row 1, and an apply would write a
-- template's row 1 over it, so both sides refuse while it lasts.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerName = "Druid"
Wow.actionBar = { [1] = { type = "spell", id = 5176 }, [13] = { type = "spell", id = 8921 } }
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }

Wow.actionBarState.shapeshift = true
Wow.clearMessages()
ns.HandleCommand("sync save")
check(ns.db.sync.templates["HUNTER"] == nil, "a form's bar is not captured")
check(Wow.output():find("shapeshift form", 1, true),
    "the refusal names the form", Wow.output())
Wow.actionBarState.shapeshift = false

Wow.actionBarState.page = 7
Wow.clearMessages()
ns.HandleCommand("sync save")
check(ns.db.sync.templates["HUNTER"] == nil, "a bonus page number is not captured")
check(Wow.output():find("bar page 7", 1, true),
    "the refusal names the page", Wow.output())
Wow.actionBarState.page = 1

Wow.clearMessages()
ns.HandleCommand("sync save")
local druidRecord = setOf(ns.db, "HUNTER", 1)
check(druidRecord ~= nil, "the normal page captures", Wow.output())

-- The write side refuses for the same reason: placing while a form is up would
-- land the template's row 1 on the form's bar.
Wow.actionBarState.bonus = true
local appliedPage, pageReason = ns.AltSync:Apply(druidRecord)
check(appliedPage == nil, "apply refuses while a bonus bar is up")
check(pageReason and pageReason:find("bonus action bar", 1, true),
    "the apply refusal names the state", pageReason)
Wow.actionBarState.bonus = false

-- A client without the API reads as "no page information", never as blocked.
_G.C_ActionBar = nil
local bareReport, bareReason = ns.AltSync:Apply(druidRecord)
check(bareReport ~= nil or not tostring(bareReason):find("bar", 1, true),
    "a client without C_ActionBar is not blocked by the page guard", bareReason)
Wow.install()
Wow.actionBar = {}
Wow.clearMessages()

--------------------------------------------------------------------------
-- Alt sync: another addon holding the bars
--
-- A loadout manager with per-loadout bars makes "one bar set per spec" false,
-- and this feature replaces that behaviour, so its presence is a hard refusal.
-- The match is loose so forks and lowercase names are caught too.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerName = "Druid"
Wow.playerClass = "HUNTER"
Wow.actionBar = { [1] = { type = "spell", id = 5176 } }
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }

Wow.installedAddons = { "MyQol", "TalentLoadoutManager_Continued" }
Wow.loadedAddons["TalentLoadoutManager_Continued"] = true
Wow.clearMessages()
ns.HandleCommand("sync save")
check(ns.db.sync.templates["HUNTER"] == nil, "a per-loadout bar addon blocks capture")
check(Wow.output():find("TalentLoadoutManager_Continued is loaded", 1, true),
    "the capture refusal names the addon", Wow.output())

-- Installed but disabled is not a blocker: the bars it would swap are ours.
Wow.loadedAddons["TalentLoadoutManager_Continued"] = nil
Wow.clearMessages()
ns.HandleCommand("sync save")
local loadoutRecord = setOf(ns.db, "HUNTER", 1)
check(loadoutRecord ~= nil, "a disabled loadout manager does not block capture", Wow.output())

Wow.loadedAddons["TalentLoadoutManager_Continued"] = true
local blockedReport, blockedReason = ns.AltSync:Apply(loadoutRecord)
check(blockedReport == nil, "apply is refused while a per-loadout bar addon is loaded")
check(tostring(blockedReason):find("own copy of the bars", 1, true),
    "the apply refusal says why", blockedReason)

-- A bar backup tool is the same kind of blocker under a different name: its job
-- is to hold a copy of the bars and write it back.
Wow.installedAddons = { "MyQol", "MySlot" }
Wow.loadedAddons["TalentLoadoutManager_Continued"] = nil
Wow.loadedAddons["MySlot"] = true
local slotReport, slotReason = ns.AltSync:Apply(loadoutRecord)
check(slotReport == nil and tostring(slotReason):find("MySlot", 1, true),
    "a bar backup tool blocks apply by name", slotReason)
Wow.clearMessages()
ns.HandleCommand("sync save")
check(ns.db.sync.templates["HUNTER"] and Wow.output():find("MySlot is loaded", 1, true),
    "a bar backup tool blocks capture by name", Wow.output())

Wow.installedAddons = { "MyQol" }
Wow.loadedAddons["MySlot"] = nil
Wow.actionBar = {}
Wow.clearMessages()

--------------------------------------------------------------------------
-- Alt sync: talent loadouts and the bar set they use
--
-- A loadout can keep its own bars ("Use shared action bars" unticked), so the
-- live slots may describe a loadout rather than the spec. The record stamps the
-- active loadout; apply refuses a shared/own mismatch instead of writing the
-- right abilities into the wrong set.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerName = "Tester"
Wow.playerClass = "HUNTER"
Wow.actionBar = { [1] = { type = "spell", id = 133 } }
Wow.talents = {
    activeConfigID = 7,
    configIDs = { 7, 9 },
    configInfo = {
        [7] = { name = "Dungeon", usesSharedActionBars = true },
        [9] = { name = "Raid", usesSharedActionBars = false },
    },
    importString = string.rep("B", 105),
    importStrings = {},
    serializationVersion = 2,
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }

Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local listed = Wow.output()
check(listed:find("1. Dungeon [7] |cff66ccff(active)|r - shared bars", 1, true),
    "loadouts lists the active loadout with its config ID and shared bars", listed)
check(listed:find("2. Raid [9] - |cffffaa00own bars|r", 1, true),
    "loadouts marks a loadout with its own bars", listed)
check(listed:find("1 of 2 saved loadout(s) keep their own bars", 1, true),
    "loadouts says how many sets there are to capture", listed)
check(listed:find("talent UI selection: |cffffaa00none|r", 1, true),
    "loadouts says when the talent UI has no saved loadout selected", listed)
check(listed:find("a capture now would file this under: set \"dungeon\"", 1, true),
    "loadouts says which set a capture would file under", listed)

-- The loadout the talent UI has selected and the config the character is running
-- are two different answers, and the selection is the one the client acts on: it
-- loads that loadout on login. So it is what the set answer follows, and the
-- running config is printed beside it rather than instead of it.
Wow.talents.activeConfigID = 7
Wow.talents.lastSelectedConfigID = 9
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local both = Wow.output()
check(both:find("2. Raid [9] |cff66ccff(active)|r", 1, true),
    "the selected loadout is the one the set answer follows", both)
check(both:find("talent UI selection: config 9 \"Raid\"", 1, true),
    "loadouts names the selected config", both)
check(both:find('a capture now would file this under: set "raid"', 1, true),
    "the selection names the set even when the running config is another loadout", both)
Wow.talents.lastSelectedConfigID = nil

-- The active config is not always one of the saved loadouts. A list with no
-- marker anywhere would be unreadable, and a capture stamps the active config,
-- so the active one is always named.
Wow.talents.activeConfigID = 99
Wow.talents.configInfo[99] = { name = "Edited", usesSharedActionBars = false }
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local unlisted = Wow.output()
check(unlisted:find('running config: 99 "Edited" - the spec\'s own working config, not a loadout', 1, true),
    "the running config is named as the spec's working config, not a loadout", unlisted)
check(unlisted:find('a capture now would file this under: set "edited"', 1, true),
    "a config that is no loadout files under its own name", unlisted)
check(unlisted:find("no set stored yet for: Dungeon, Raid", 1, true),
    "the tail lists the loadouts that have no set yet, as a to-do rather than a warning",
    unlisted)
Wow.talents.activeConfigID = 7
Wow.talents.configInfo[99] = nil

-- The spec ID is asked for the way the client's own code asks for it. PlayerUtil
-- is a Blizzard helper rather than an API namespace, so a client that does not
-- expose it must not leave the loadout list empty: the fallback answers too.
local savedPlayerUtil = _G.PlayerUtil
_G.PlayerUtil = nil
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local fallback = Wow.output()
check(fallback:find("2. Raid [9]", 1, true)
    and fallback:find("1 of 2 saved loadout(s) keep their own bars", 1, true),
    "loadouts answers without PlayerUtil, from GetSpecializationInfo", fallback)
_G.PlayerUtil = savedPlayerUtil

-- Two sources, two numbers. The list is asked with the PlayerUtil one and the
-- disagreement is printed: a wrong spec ID answers "0 saved" with no other sign
-- of failure, which is exactly how an icon fileID once got in here.
Wow.specIDOverride = 136207
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local disagreed = Wow.output()
check(disagreed:find("gives two spec IDs: 136207", 1, true)
    and disagreed:find("and 253 (GetSpecializationInfo)", 1, true),
    "loadouts prints both spec IDs when the client disagrees", disagreed)
Wow.specIDOverride = nil

-- C_Traits.GetConfigInfo is documented MayReturnNothing, so a config can be in
-- the spec's list with no metadata behind it. Unknown must stay unknown: printing
-- it as shared would claim a set the client never described, and printing it as
-- own would refuse every apply against it.
Wow.talents.configIDs = { 7, 9, 12 }
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local unknownMeta = Wow.output()
check(unknownMeta:find("3. unnamed [12] - bar set unknown", 1, true),
    "a config with no metadata is listed without claiming a bar set", unknownMeta)
check(unknownMeta:find("1 of 3 saved loadout(s) keep their own bars", 1, true),
    "an unknown bar set counts as neither shared nor own", unknownMeta)
check(unknownMeta:find("no set stored yet for: Dungeon, Raid", 1, true),
    "a config with no name is not invented in the to-do list", unknownMeta)
Wow.talents.configIDs = { 7, 9 }

-- Whether a loadout holds the live talents is what decides which set a capture
-- is filed under, so each line says it: "no active marker" was a silence that
-- looked the same as "you are running something else entirely".
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local talents = Wow.output()
check(talents:find("1. Dungeon [7] |cff66ccff(active)|r - shared bars, talents as now", 1, true),
    "the loadout holding the live talents says so", talents)
check(talents:find("2. Raid [9] - |cffffaa00own bars|r, talents differ", 1, true),
    "a loadout with other talents says they differ", talents)

-- The comparison needs the live string. When the client will not produce one the
-- list must say the attribution is unavailable, not call every loadout different
-- (which reads as "you are on none of these").
Wow.talents.importString = ""
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local unreadable = Wow.output()
check(unreadable:find("the live talents are not readable", 1, true),
    "an unreadable live string is named instead of guessed", unreadable)
check(not unreadable:find("talents differ", 1, true),
    "no loadout is called different when the live string is unknown", unreadable)
Wow.talents.importString = string.rep("B", 105)

-- Applied a loadout, then edited a talent: the live talents are nobody's, but the
-- bars are still Raid's own set, because a bar set follows the loadout the client
-- applied. The talent UI's selection is that loadout (Blizzard re-applies it on
-- login), so it names the set - and the label says which answer it stands on.
-- (Scoped: the main chunk is at Lua 5.1's 200-local limit.)
do
Wow.talents.configInfo[99] = { name = "Edited", usesSharedActionBars = false }
Wow.talents.activeConfigID = 99
Wow.talents.importString = string.rep("E", 105)
Wow.talents.importStrings[9] = string.rep("R", 105)
Wow.talents.lastSelectedConfigID = 9
Wow.clearMessages()
ns.HandleCommand("sync loadouts")
local edited = Wow.output()
check(edited:find("2. Raid [9] |cff66ccff(active)|r - |cffffaa00own bars|r, talents differ", 1, true),
    "an edited talent set is attributed to the loadout the talent UI applied", edited)
check(edited:find('a capture now would file this under: set "raid" (named by the talent UI selection)', 1, true),
    "the set answer says which signal named it", edited)

-- The stamp says how the set was named, as provenance: which loadout the talent
-- UI has selected *now* is a live answer, and a stored record cannot claim it.
ns.HandleCommand("sync save")
Wow.clearMessages()
ns.HandleCommand("sync show")
check(Wow.output():find('loadout "Raid" (own bars), via the talent UI selection', 1, true),
    "a stored record says how its set was named when it was captured", Wow.output())
check(not Wow.output():find("(stale)", 1, true),
    "an older set is not called stale: only the live set can be behind", Wow.output())

-- And a capture files under that loadout instead of inventing a third set for an
-- edit the player made on top of it.
ns.HandleCommand("sync save")
check(Wow.output():find('loadout "Raid"', 1, true),
    "a capture after an edit is filed under the applied loadout", Wow.output())
local editedRecord = setOf(ns.db, "HUNTER", 1, "raid")
check(editedRecord and editedRecord.loadout and editedRecord.loadout.bySelection == true,
    "the record marks that the selection named the set, not the talents",
    editedRecord and editedRecord.loadout and tostring(editedRecord.loadout.bySelection))
end

Wow.talents.activeConfigID = 7
Wow.talents.configInfo[99] = nil
Wow.talents.importStrings = {}
Wow.talents.importString = string.rep("B", 105)
Wow.talents.lastSelectedConfigID = nil

ns.HandleCommand("sync save")
check(Wow.output():find('loadout "Dungeon" (shared bars)', 1, true),
    "save names the loadout it captured", Wow.output())
local loadoutRecord = setOf(ns.db, "HUNTER", 1, "dungeon")
check(loadoutRecord and loadoutRecord.loadout and loadoutRecord.loadout.name == "Dungeon",
    "the record stamps the active loadout", loadoutRecord and loadoutRecord.loadout and loadoutRecord.loadout.name)
check(loadoutRecord and loadoutRecord.loadout.sharedBars == true,
    "the record stamps whether that loadout shares the bars")

Wow.clearMessages()
ns.HandleCommand("sync show")
check(Wow.output():find('loadout "Dungeon" (shared bars)', 1, true),
    "show names the loadout the template came from", Wow.output())

-- Renaming a loadout is not a layout change: no new revision, but the label
-- follows.
Wow.talents.configInfo[7].name = "Dungeon (new)"
ns.HandleCommand("sync save")
local renamed = setOf(ns.db, "HUNTER", 1, "dungeon (new)")
check(renamed == loadoutRecord, "renaming a loadout does not stack a revision")
check(renamed.loadout.name == "Dungeon (new)", "the label follows the loadout name",
    renamed.loadout.name)

-- Apply on an alt whose active loadout keeps its own bars: the template's slots
-- would land in a set that loadout does not show.
Wow.playerName = "Alt"
Wow.talents.activeConfigID = 9
local mismatched, mismatchReason = ns.AltSync:Apply(renamed)
check(mismatched == nil, "apply refuses a shared/own bar-set mismatch")
check(tostring(mismatchReason):find('(shared bars)', 1, true)
    and tostring(mismatchReason):find('(own bars)', 1, true),
    "the mismatch names both bar sets", mismatchReason)

-- Same loadout bar set, different name: not a mismatch.
Wow.talents.configInfo[9].usesSharedActionBars = true
local sameSet, sameSetReason = ns.AltSync:Apply(renamed)
check(sameSet ~= nil or not tostring(sameSetReason):find("bar set", 1, true),
    "a matching bar set is not refused", sameSetReason)

-- A client that cannot report the flag never blocks.
Wow.talents.configInfo[9] = nil
local unknownReport, unknownReason = ns.AltSync:Apply(renamed)
check(unknownReport ~= nil, "an unknown bar-set flag does not block apply", unknownReason)

-- Measured live: the client's active config can be one that is not a saved
-- loadout at all, and its usesSharedActionBars reads false. Only a saved loadout
-- has a checkbox, so only a saved loadout can own a bar set: the flag is stamped
-- only then, or the normal state would be recorded as "own bars" and every apply
-- would refuse.
--
-- Bars that no stored set holds: a capture of the same layout as a set already
-- stored is filed under that set (see "one set, one record"), which would hide
-- the stamp this test is about.
Wow.talents.activeConfigID = 99
Wow.talents.configInfo[99] = { name = "Shadow", usesSharedActionBars = false }
local keptBars = Wow.actionBar
Wow.actionBar = { [1] = { type = "spell", id = 34026 } }
local unsaved = ns.AltSync:Capture("manual")
Wow.actionBar = keptBars
check(unsaved and unsaved.loadout and unsaved.loadout.savedLoadout == false,
    "an active config that is not a saved loadout is stamped as such",
    unsaved and unsaved.loadout and tostring(unsaved.loadout.savedLoadout))
check(unsaved and unsaved.loadout and unsaved.loadout.sharedBars == nil,
    "an active config that is not a saved loadout claims no bar set",
    unsaved and unsaved.loadout and tostring(unsaved.loadout.sharedBars))

-- Different sets on the two sides: the template came from the active config, the
-- alt is on a saved loadout with its own bars. Writing there would put the wrong
-- set's abilities on screen, so it refuses even though one side has no checkbox.
Wow.talents.activeConfigID = 9
Wow.talents.configInfo[9] = { name = "Raid", usesSharedActionBars = false }
local unsavedReport, unsavedReason = ns.AltSync:Apply(unsaved)
check(unsavedReport == nil, "apply refuses the active config's set against a loadout's own set")
check(tostring(unsavedReason):find('loadout "Raid" own', 1, true),
    "the refusal names both bar sets", unsavedReason)

-- Records written before the distinction existed have no savedLoadout field and
-- must keep working rather than start refusing after an upgrade.
local legacy = {
    bars = unsaved.bars, pages = unsaved.pages, macros = unsaved.macros,
    specIndex = unsaved.specIndex,
    loadout = { configID = 7, name = "Dungeon", sharedBars = true },
}
local legacyReport, legacyReason = ns.AltSync:Apply(legacy)
check(legacyReport ~= nil or not tostring(legacyReason):find("which uses the", 1, true),
    "a stamp without savedLoadout never refuses", legacyReason)

Wow.talents = {
    canEdit = true, canChange = true, canAdd = true, changeError = nil,
    activeConfigID = nil, configIDs = {}, configInfo = {},
    importString = "", serializationVersion = 2,
}
Wow.playerName = "Tester"
Wow.actionBar = {}
Wow.clearMessages()

--------------------------------------------------------------------------
-- Alt sync: named sets
--
-- One record per spec was not enough: the same spec runs a dungeon layout and
-- a raid layout, and switching talent loadout is what switches the bars. A
-- capture is filed under the loadout that was live, so the template character
-- ends up holding one set per loadout and an alt can pick which to apply.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerName = "Tester"
Wow.playerClass = "HUNTER"
Wow.actionBar = { [1] = { type = "spell", id = 133 } }
Wow.talents = {
    activeConfigID = 7,
    configIDs = { 7, 9 },
    configInfo = {
        [7] = { name = "Dungeon", usesSharedActionBars = true },
        [9] = { name = "Raid", usesSharedActionBars = true },
    },
    importString = string.rep("B", 105),
    serializationVersion = 2,
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }

ns.HandleCommand("sync save")
check(setOf(ns.db, "HUNTER", 1, "dungeon") ~= nil,
    "a capture is filed under the loadout that was live", setOf(ns.db, "HUNTER", 1, "dungeon"))

-- Switching loadout on the template character is what fills the next set.
Wow.talents.activeConfigID = 9
Wow.actionBar = { [2] = { type = "spell", id = 147362 } }
Wow.fire("PLAYER_TALENT_UPDATE")
check(#Wow.timers == 1, "a loadout load defers a capture", #Wow.timers)
Wow.runTimers()
Wow.runTimers()
check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil,
    "the deferred capture files the second loadout as its own set",
    setOf(ns.db, "HUNTER", 1, "raid"))
check(setOf(ns.db, "HUNTER", 1, "dungeon").bars[1].id == 133,
    "the first set is left alone by the second capture")

Wow.clearMessages()
ns.HandleCommand("sync show")
local setsShown = Wow.output()
check(setsShown:find('spec 1 (ID 253), set "Dungeon"', 1, true)
    and setsShown:find('spec 1 (ID 253), set "Raid"', 1, true),
    "show lists every set of the spec by name", setsShown)

-- An alt whose live config is none of the stored sets cannot be guessed for:
-- applying the wrong set would overwrite the layout they are using.
Wow.playerName = "Alt"
Wow.actionBar = { [3] = { type = "spell", id = 19434 } }
Wow.talents.activeConfigID = 99
Wow.talents.configInfo[99] = { name = "Shadow", usesSharedActionBars = true }
Wow.clearMessages()
ns.HandleCommand("sync diff")
local ambiguous = Wow.output()
check(ambiguous:find("2 sets for HUNTER spec 1", 1, true),
    "a bare diff refuses to guess between two sets", ambiguous)
check(ambiguous:find("Dungeon", 1, true) and ambiguous:find("Raid", 1, true),
    "the refusal names the sets to choose from", ambiguous)

-- Naming the set is how the alt picks one.
Wow.clearMessages()
ns.HandleCommand("sync diff raid")
check(Wow.output():find('against set "Raid"', 1, true),
    "a named set is the one diffed", Wow.output())

-- A set can also be named by the label the player sees, and an unknown name is
-- a refusal that lists what exists rather than a silent no-op.
Wow.clearMessages()
ns.HandleCommand("sync diff nope")
local unknownSet = Wow.output()
check(unknownSet:find('no set "nope" for HUNTER spec 1', 1, true)
    and unknownSet:find("Dungeon", 1, true),
    "an unknown set name is refused by name", unknownSet)

-- Bare apply on an alt that has loaded the same loadout: the live name picks
-- the set, which is the flow the owner asked for.
Wow.talents.activeConfigID = 9
Wow.clearMessages()
ns.HandleCommand("sync apply")
local appliedLive = Wow.output()
check(appliedLive:find('set "Raid"', 1, true),
    "a bare apply follows the loadout this character is running", appliedLive)
check(appliedLive:find("spell 147362", 1, true),
    "the set that was applied is the one the loadout names", appliedLive)

-- Applying is remembered per character, so undo puts back this alt's bars.
ns.HandleCommand("sync undo")
check(Wow.actionBar[3] and Wow.actionBar[3].id == 19434,
    "undo puts back what the apply replaced", Wow.actionBar[3] and Wow.actionBar[3].id)

-- Older saved data holds one record per spec, directly under the spec index.
-- It is filed under the set its own stamp names, so an upgrade keeps it.
Wow.talents = {
    canEdit = true, canChange = true, canAdd = true, changeError = nil,
    activeConfigID = nil, configIDs = {}, configInfo = {},
    importString = "", serializationVersion = 2,
}
Wow.playerName = "Tester"
-- Bars that match no set already stored for this class: a capture of the same
-- bars as an existing set is filed under that set's name now, which is a
-- different test (see "one set, one record" below).
Wow.actionBar = { [1] = { type = "spell", id = 34026 } }
Wow.clearMessages()
ns.HandleCommand("sync save")
local beforeMigrate = setOf(MyQolDB, "HUNTER", 1, "active")
check(beforeMigrate ~= nil, "the fixture captured the active set", beforeMigrate)

-- Rewrite the same record into the pre-sets shape, stamped with a loadout, and
-- check that a fresh load files it under that loadout's name.
local flat = beforeMigrate
flat.setKey, flat.setName = nil, nil
flat.loadout = { configID = 7, name = "Dungeon", savedLoadout = true, sharedBars = true }
MyQolDB.sync.templates["HUNTER"][1] = flat
ns = loadAddon()
Wow.fire("ADDON_LOADED", "MyQol")
-- Features are enabled at login, so the migration runs here.
Wow.fire("PLAYER_LOGIN")
check(setOf(ns.db, "HUNTER", 1, "dungeon") == flat,
    "a record from before sets existed is filed under its own loadout",
    setOf(ns.db, "HUNTER", 1, "dungeon"))
check(setOf(ns.db, "HUNTER", 1, "active") == nil,
    "the migrated record is not left behind under the old key")
check(flat.setKey == "dungeon" and flat.setName == "Dungeon",
    "the migration stamps the key and the label")

Wow.playerName = "Tester"
Wow.actionBar = {}


--------------------------------------------------------------------------
-- Alt sync: which loadout owns the live talents
--
-- The client reports the character's *base* config as the running one even after
-- a loadout has been applied — measured live, GetActiveConfigID kept answering
-- 25754 "Shadow" while the talent UI had M+, then Raid, applied. A loadout's
-- talents are applied into that base config, so the config ID cannot say which
-- loadout is in use. The talents can: an applied loadout serializes to the same
-- import string as the live config.
--------------------------------------------------------------------------

local ns = freshLoad()
Wow.playerName = "Tester"
Wow.playerClass = "HUNTER"
Wow.actionBar = { [1] = { type = "spell", id = 133 } }
Wow.talents = {
    -- The base config, always what GetActiveConfigID answers.
    activeConfigID = 25754,
    configIDs = { 9, 11 },
    configInfo = {
        [25754] = { name = "Shadow", usesSharedActionBars = false },
        [9] = { name = "Raid", usesSharedActionBars = false },
        [11] = { name = "M+", usesSharedActionBars = false },
    },
    -- The working talents, which none of the saved loadouts holds yet.
    importString = string.rep("W", 105),
    importStrings = {
        [9] = string.rep("R", 105),
        [11] = string.rep("M", 105),
    },
    serializationVersion = 2,
}
Wow.fire("ADDON_LOADED", "MyQol")
Wow.fire("PLAYER_LOGIN")
ns.db.sync.bars = { 1, 2, 3 }
ns.HandleCommand("sync template")

check(setOf(ns.db, "HUNTER", 1, "shadow") ~= nil,
    "talents that match no loadout are filed under the working config",
    setOf(ns.db, "HUNTER", 1, "shadow"))

-- The Raid loadout applied: its talents are the live ones now, while the client
-- still answers with the base config ID.
Wow.talents.importString = string.rep("R", 105)
ns.HandleCommand("sync save")
check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil,
    "a capture is filed under the loadout whose talents are live",
    setOf(ns.db, "HUNTER", 1, "raid"))
check(Wow.output():find('filed under set "Raid"', 1, true),
    "the capture says which set it filed", Wow.output())
check(setOf(ns.db, "HUNTER", 1, "shadow").bars ~= nil,
    "the working set is untouched by the loadout's capture")

-- The selection settles it: the talent UI is the player's own answer, so M+ gets
-- its own record even though its layout is Raid's.
Wow.talents.importStrings[11] = string.rep("R", 105)
Wow.talents.lastSelectedConfigID = 11
Wow.clearMessages()
ns.HandleCommand("sync save")
check(Wow.output():find('filed under set "M+"', 1, true),
    "the selected loadout wins when several hold the live talents", Wow.output())
check(setOf(ns.db, "HUNTER", 1, "m+") ~= nil,
    "the selected loadout gets a set of its own", setOf(ns.db, "HUNTER", 1, "m+"))

-- Now two stored sets hold this layout, and the capture cannot name itself: it is
-- not filed into either of them (that would be a guess between two loadouts), so
-- it keeps the working config's name.
Wow.talents.activeConfigID = 25754
Wow.talents.lastSelectedConfigID = nil
Wow.clearMessages()
ns.HandleCommand("sync save")
check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil and setOf(ns.db, "HUNTER", 1, "m+") ~= nil,
    "an ambiguous layout leaves both named sets where they are")
check(Wow.output():find('loadout "Shadow"', 1, true),
    "the report names the working config when no loadout can be blamed", Wow.output())

-- One layout, one record. Measured live: the same 30 slots and the same talents
-- were stored as both "Raid" and "Shadow", because one capture could not name the
-- loadout. A capture that cannot name itself joins the set that already holds it,
-- and a capture that can name it drops the unnamed copy.
Wow.talents.importString = string.rep("Z", 105)
Wow.talents.configIDs = {}
ns.AltSync:Capture("manual")
check(setOf(ns.db, "HUNTER", 1, "shadow") ~= nil
    and setOf(ns.db, "HUNTER", 1, "shadow").talents.importString == string.rep("Z", 105),
    "a capture that cannot name its loadout is filed under the working config",
    setOf(ns.db, "HUNTER", 1, "shadow"))
Wow.talents.configIDs = { 9 }
Wow.talents.importStrings[9] = string.rep("Z", 105)
ns.AltSync:Capture("manual")
check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil
    and setOf(ns.db, "HUNTER", 1, "raid").talents.importString == string.rep("Z", 105),
    "the named capture lands on its loadout", setOf(ns.db, "HUNTER", 1, "raid"))
check(setOf(ns.db, "HUNTER", 1, "shadow") == nil,
    "the unnamed copy of the same layout is dropped rather than kept beside it",
    setOf(ns.db, "HUNTER", 1, "shadow"))

-- The other direction: with the loadouts unreadable, the same layout joins the set
-- that already holds it instead of inventing a second name for one layout.
Wow.talents.configIDs = {}
ns.AltSync:Capture("manual")
check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil and setOf(ns.db, "HUNTER", 1, "shadow") == nil,
    "a capture that cannot name its loadout joins the set holding that layout",
    setOf(ns.db, "HUNTER", 1, "shadow"))

-- A loadout of another spec's talents never matches the live string, so the two
-- sets stay apart.
Wow.talents.importString = string.rep("W", 105)
Wow.clearMessages()
ns.HandleCommand("sync save")
check(Wow.output():find('filed under set "Shadow"', 1, true),
    "back on the working talents the capture is filed under them again", Wow.output())

Wow.playerName = "Tester"
Wow.actionBar = {}

--------------------------------------------------------------------------
-- Alt sync: waiting for the client to settle
--
-- A loadout load is announced before the server swaps the bars and commits the
-- talents. Measured live, that commit landed about four seconds after the call,
-- while the capture used to fire at two and read the layout it was leaving. The
-- capture now polls what it would file and fires when two reads agree.
--------------------------------------------------------------------------

do
    -- Reuses the outer namespace instead of declaring one: this chunk is at Lua
    -- 5.1's 200-local limit.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.talents = {
        activeConfigID = 7,
        configIDs = { 7, 9 },
        configInfo = {
            [7] = { name = "Dungeon", usesSharedActionBars = false },
            [9] = { name = "Raid", usesSharedActionBars = false },
        },
        importString = string.rep("A", 105),
        importStrings = { [7] = string.rep("A", 105), [9] = string.rep("B", 105) },
        serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")
    ns.db.sync.bars = { 1, 2, 3 }
    ns.HandleCommand("sync template")

    Wow.fire("PLAYER_TALENT_UPDATE")
    Wow.runTimers()
    check(setOf(ns.db, "HUNTER", 1, "raid") == nil,
        "the first poll reads the state instead of capturing it")

    -- The client lands the swap after the announcement: the second poll sees a
    -- different state and waits again.
    Wow.talents.lastSelectedConfigID = 9
    Wow.talents.importString = string.rep("B", 105)
    Wow.actionBar = { [2] = { type = "spell", id = 147362 } }
    Wow.runTimers()
    check(setOf(ns.db, "HUNTER", 1, "raid") == nil,
        "a state that is still changing is not captured")

    Wow.runTimers()
    check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil
        and setOf(ns.db, "HUNTER", 1, "raid").bars[2].id == 147362,
        "the settled state is what gets filed",
        setOf(ns.db, "HUNTER", 1, "raid"))

    -- A client that never settles on its own still gets filed: the cap ends the
    -- wait instead of dropping the capture.
    Wow.fire("PLAYER_TALENT_UPDATE")
    for step = 1, 22 do
        Wow.actionBar = { [1] = { type = "spell", id = 1000 + step } }
        Wow.runTimers()
    end
    check(setOf(ns.db, "HUNTER", 1, "raid").bars[1]
        and setOf(ns.db, "HUNTER", 1, "raid").bars[1].id == 1020,
        "the last poll before the cap is what gets filed",
        setOf(ns.db, "HUNTER", 1, "raid").bars[1] and setOf(ns.db, "HUNTER", 1, "raid").bars[1].id)

    -- Both PLAYER_TALENT_UPDATE and TRAIT_CONFIG_UPDATED announce a loadout load,
    -- so a single switch asks twice; one wait is enough, because it polls.
    Wow.fire("PLAYER_TALENT_UPDATE")
    Wow.fire("TRAIT_CONFIG_UPDATED")
    check(#Wow.timers == 1, "a switch announced twice leaves one wait pending", #Wow.timers)
    Wow.runTimers()
    Wow.runTimers()
end

--------------------------------------------------------------------------
-- Alt sync: what a mirror of the template's sets would do
--
-- Decided with the owner: a mirror is not a guess between layouts. It is one
-- plan per class and spec, read from the template's sets and this character's
-- own loadouts, and it is printed before anything is written. These checks pin
-- that plan down, because the write path will act on exactly this list.
--------------------------------------------------------------------------

do
    -- Reuses the outer namespace instead of declaring one: this chunk is at Lua
    -- 5.1's 200-local limit.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.talents = {
        activeConfigID = 25754,
        configIDs = { 9, 11 },
        configInfo = {
            [25754] = { name = "Shadow", usesSharedActionBars = false },
            [9] = { name = "Raid", usesSharedActionBars = false },
            [11] = { name = "Other", usesSharedActionBars = true },
        },
        importString = string.rep("R", 105),
        importStrings = { [9] = string.rep("R", 105), [11] = string.rep("O", 105) },
        serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    -- The template's two sets, as a capture would file them: named after the
    -- loadout each was captured on, with its own bar set.
    ns.db.sync.templates.HUNTER = { [1] = {
        ["m+"] = {
            setName = "M+",
            bars = { [1] = { type = "spell", id = 133 } },
            loadout = { name = "M+", savedLoadout = true, sharedBars = false },
        },
        raid = {
            setName = "Raid",
            bars = { [1] = { type = "spell", id = 133 } },
            loadout = { name = "Raid", savedLoadout = true, sharedBars = false },
        },
    } }

    -- Scenario A2: the alt has Raid (selected) and a leftover nobody stored.
    local actions, extras, activate = ns.AltSync:PlanMirror(
        ns.db.sync.templates.HUNTER[1], { "m+", "raid" },
        {
            { configID = 9, name = "Raid", key = "raid", sharedBars = false },
            { configID = 11, name = "Other", key = "other", sharedBars = true },
        }, 9)
    check(#actions == 2, "one action per stored set", #actions)
    check(actions[1].kind == "create" and actions[1].name == "M+",
        "a set with no loadout here is created", actions[1] and actions[1].name)
    check(actions[2].kind == "update" and actions[2].configID == 9,
        "a set with a matching loadout is updated in place",
        actions[2] and actions[2].configID)
    check(#extras == 1 and extras[1].name == "Other",
        "a loadout the template does not have is reported, not overwritten",
        extras[1] and extras[1].name)
    check(activate and activate.name == "Raid" and activate.keptSelection,
        "the plan ends on the loadout the talent UI has selected",
        activate and activate.name)

    -- Nobody is selected: the plan still names the loadout it would end on.
    actions, extras, activate = ns.AltSync:PlanMirror(
        ns.db.sync.templates.HUNTER[1], { "m+", "raid" },
        { { configID = 11, name = "Other", key = "other", sharedBars = true } }, nil)
    check(#actions == 2 and #extras == 1, "both sets are created when none exists here",
        #actions .. "/" .. #extras)
    check(activate and activate.name == "M+",
        "with nothing selected the plan names the first set in template order",
        activate and activate.name)

    -- A set with no name of its own cannot become a loadout: skipped, never
    -- invented, and never chosen as the one to end on.
    actions, extras, activate = ns.AltSync:PlanMirror({
        active = { bars = {}, setName = nil },
        raid = { setName = "Raid", bars = {}, loadout = { sharedBars = false } },
    }, { "active", "raid" }, {}, nil)
    check(actions[1].kind == "skip", "a nameless set is skipped", actions[1].kind)
    check(activate and activate.name == "Raid",
        "a skipped set is not what the plan ends on", activate and activate.name)

    -- Two loadouts with the same name: the first is the target, the second is an
    -- extra, because a set has exactly one home.
    actions, extras = ns.AltSync:PlanMirror({
        raid = { setName = "Raid", bars = {}, loadout = { sharedBars = false } },
    }, { "raid" }, {
        { configID = 5, name = "Raid", key = "raid", sharedBars = false },
        { configID = 6, name = "Raid", key = "raid", sharedBars = false },
    }, nil)
    check(actions[1].kind == "update" and actions[1].configID == 5,
        "the first loadout with the set's name is the one updated", actions[1].configID)
    check(#extras == 1 and extras[1].configID == 6,
        "a second loadout with the same name is left alone", extras[1] and extras[1].configID)

    -- The command itself: read-only, and it says what it would do.
    Wow.talents.lastSelectedConfigID = 9
    Wow.clearMessages()
    ns.HandleCommand("sync mirror")
    local out = Wow.output()
    check(out:find("alt sync mirror: HUNTER spec 1", 1, true),
        "the plan names the class and spec it would mirror", out)
    check(out:find('  M+ - create: a new loadout', 1, true),
        "a set missing here is reported as a create", out)
    check(out:find("  Raid [9] - update:", 1, true),
        "a loadout matching a set is reported as an update", out)
    check(out:find('  not in the template: "Other" [11] - left alone', 1, true),
        "a loadout outside the template is reported and left alone", out)
    check(out:find("  would end on: Raid (the talent UI selection, kept)", 1, true),
        "the plan says which loadout it would leave active", out)
    check(out:find("read-only plan", 1, true),
        "the plan says it wrote nothing", out)
    check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil,
        "a read-only plan leaves the stored sets untouched")

    -- The bar-set difference is worth a word: a loadout that shares the spec's
    -- bars cannot keep a set of its own.
    Wow.talents.configInfo[9].usesSharedActionBars = true
    Wow.clearMessages()
    ns.HandleCommand("sync mirror")
    check(Wow.output():find("bars: this loadout shares them, the template's set keeps its own", 1, true),
        "a bar-set mismatch is reported", Wow.output())

    -- Nothing stored for this spec: the answer is how to fill it, not a plan.
    Wow.talents.configInfo[9].usesSharedActionBars = false
    ns.db.sync.templates.HUNTER[1] = nil
    Wow.clearMessages()
    ns.HandleCommand("sync mirror")
    check(Wow.output():find("nothing stored for HUNTER spec 1", 1, true),
        "an empty template says there is nothing to mirror", Wow.output())
    check(Wow.output():find("play each of its loadouts once", 1, true),
        "and says how the template gets filled", Wow.output())
end

--------------------------------------------------------------------------
-- Alt sync: talent rows, and writing them onto another character
--
-- The import string is not something a loadout can be written from: the import
-- API takes decoded entries, and Blizzard's decoder lives in an addon's own Lua.
-- What the decoder reads is known (the client's export writes the same numbers
-- into the string), so the template character stores the rows and the importing
-- character only has to lay them out the way the client expects.
--------------------------------------------------------------------------

do
    -- Reuses the outer namespace instead of declaring one: this chunk is at Lua
    -- 5.1's 200-local limit.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.talents = {
        activeConfigID = 25754,
        configIDs = {},
        configInfo = {
            [25754] = { name = "Shadow", usesSharedActionBars = false, treeIDs = { 7001 } },
        },
        importString = string.rep("R", 105),
        importStrings = {},
        serializationVersion = 2,
        treeNodes = { [7001] = { 100, 200, 300, 400 } },
        nodeInfo = {
            -- Paid in full: one rank nobody gave away.
            [100] = {
                type = Enum.TraitNodeType.Single, ranksPurchased = 1, activeRank = 1,
                maxRanks = 1, entryIDs = { 1001 }, activeEntry = { entryID = 1001 },
            },
            -- Granted: the client put a rank in and nobody paid for it.
            [200] = {
                type = Enum.TraitNodeType.Single, ranksPurchased = 0, activeRank = 1,
                maxRanks = 1, entryIDs = { 2001 }, activeEntry = { entryID = 2001 },
            },
            -- Tiered: three ranks spread over two entries.
            [300] = {
                type = Enum.TraitNodeType.Tiered, ranksPurchased = 3, activeRank = 3,
                maxRanks = 4, entryIDs = { 3001, 3002 }, activeEntry = { entryID = 3001 },
            },
            -- Selection: the second of two options is the chosen one.
            [400] = {
                type = Enum.TraitNodeType.Selection, ranksPurchased = 1, activeRank = 1,
                maxRanks = 1, entryIDs = { 4001, 4002 }, activeEntry = { entryID = 4002 },
            },
        },
        entryInfo = { [3001] = { maxRanks = 2 }, [3002] = { maxRanks = 2 } },
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")
    ns.db.sync.bars = { 1, 2, 3 }
    ns.HandleCommand("sync template")

    local captured = setOf(ns.db, "HUNTER", 1, "shadow")
    local rows = captured and captured.talents and captured.talents.nodes
    check(type(rows) == "table" and #rows == 4,
        "a capture stores one row per selected node", rows and #rows)
    check(rows and rows[1].nodeID == 100 and rows[1].ranksPurchased == 1
        and rows[1].ranksGranted == 0 and rows[1].selectionEntryID == 1001,
        "a paid node keeps its rank count and its entry", rows and rows[1].ranksPurchased)
    check(rows and rows[2].ranksGranted == 1 and rows[2].ranksPurchased == 0,
        "a granted rank is stored as granted, not as a rank paid for",
        rows and rows[2].ranksGranted)
    check(rows and rows[3].tiered == true and rows[3].ranksPurchased == 3,
        "a tiered node keeps its total, and is marked as tiered",
        rows and rows[3].ranksPurchased)
    check(rows and rows[4].selectionEntryID == 4002,
        "a choice node stores the entry that was chosen", rows and rows[4].selectionEntryID)

    -- The rows as the client's import wants them, read against this character.
    local entries = ns.AltSync:ImportEntries(rows, 25754)
    check(type(entries) == "table" and #entries == 5,
        "a tiered node becomes one row per entry, the rest one each", entries and #entries)
    check(entries and entries[1].nodeID == 100 and entries[1].ranksPurchased == 1
        and entries[1].ranksGranted == 0,
        "the paid node is sent as it was stored", entries and entries[1].ranksPurchased)
    check(entries and entries[3].nodeID == 300 and entries[3].ranksPurchased == 2
        and entries[3].selectionEntryID == 3001,
        "the tiered node's ranks fill its first entry first",
        entries and entries[3].ranksPurchased)
    check(entries and entries[4].nodeID == 300 and entries[4].ranksPurchased == 1
        and entries[4].selectionEntryID == 3002,
        "and the rest go to the next entry", entries and entries[4].ranksPurchased)
end

do
    -- The write path, with this character as an alt of the class. Every scenario
    -- starts from the same fixture, because a run leaves the client in a
    -- different state (a new loadout, a different active config) and the next
    -- check has to be about one thing.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    -- `loadouts` is { [configID] = name } for the loadouts this alt already has.
    local function reset(behaviour, loadouts)
        local configIDs, configInfo, importStrings = {}, {}, {}
        for configID, name in pairs(loadouts or {}) do
            configIDs[#configIDs + 1] = configID
            configInfo[configID] = { name = name, usesSharedActionBars = true }
            importStrings[configID] = string.rep("O", 105)
        end
        table.sort(configIDs)

        Wow.talents = {
            activeConfigID = 25754,
            configIDs = configIDs,
            configInfo = configInfo,
            importString = string.rep("O", 105),
            importStrings = importStrings,
            serializationVersion = 2,
            imports = {},
            loadCalls = {},
            createdConfigIDs = {},
            importBehaviour = behaviour or "create",
        }
        Wow.talents.configInfo[25754] = { name = "Shadow", usesSharedActionBars = false }

        ns.db.sync.templates.HUNTER = { [1] = { raid = {
            setName = "Raid",
            bars = { [1] = { type = "spell", id = 133 } },
            loadout = { name = "Raid", savedLoadout = true, sharedBars = false },
            talents = {
                importString = string.rep("T", 105),
                specID = 253,
                nodes = {
                    { nodeID = 100, ranksGranted = 0, ranksPurchased = 1, selectionEntryID = 1001 },
                },
            },
        } } }
        Wow.clearMessages()
    end

    -- The client allocates a loadout for an import (CanCreateNewConfig gates the
    -- import in Blizzard's own UI), so this is what a first run looks like.
    reset("create")
    ns.HandleCommand("sync import raid")
    Wow.runTimers()

    local out = Wow.output()
    check(#Wow.talents.imports == 1, "the import is one call", #Wow.talents.imports)
    check(#Wow.talents.imports == 1 and Wow.talents.imports[1].name == "Raid",
        "the loadout is named after the set", Wow.talents.imports[1] and Wow.talents.imports[1].name)
    check(#Wow.talents.imports == 1 and #Wow.talents.imports[1].entries == 1,
        "the stored rows are sent as entries",
        Wow.talents.imports[1] and #Wow.talents.imports[1].entries)
    check(out:find('the client created loadout "Raid" [9001]', 1, true),
        "the report says what the client did with it", out)
    check(out:find("loaded it", 1, true), "and that it was switched to", out)
    check(out:find("its bars follow with /mq sync apply Raid", 1, true),
        "and what the bars still need", out)
    check(#Wow.talents.loadCalls == 1 and Wow.talents.loadCalls[1].configID == 9001,
        "the loadout the client made is the one loaded",
        Wow.talents.loadCalls[1] and Wow.talents.loadCalls[1].configID)

    -- The name is already taken by this character's own loadout: the import makes
    -- a second one, and the report has to say which one is now stale.
    reset("create", { [9] = "Raid" })
    ns.HandleCommand("sync import raid")
    Wow.runTimers()
    out = Wow.output()
    check(out:find('the client created loadout "Raid" [9001]', 1, true)
        and out:find('this character already had "Raid" [9]', 1, true),
        "a duplicate loadout is reported instead of silently doubling up", out)

    -- A client that rewrites the loadout it was told about: nothing new appears in
    -- the list, and the report has to say so rather than call it a create.
    reset("rewrite", { [9] = "Raid" })
    Wow.talents.rewriteConfigID = 9
    ns.HandleCommand("sync import raid")
    Wow.runTimers()
    out = Wow.output()
    check(out:find('the client rewrote "Raid" [9] in place', 1, true),
        "a rewritten loadout is reported as rewritten", out)
    check(#Wow.talents.loadCalls == 1 and Wow.talents.loadCalls[1].configID == 9,
        "and the rewritten loadout is the one loaded",
        Wow.talents.loadCalls[1] and Wow.talents.loadCalls[1].configID)

    -- The case that needs the player: the talents land in the config the client
    -- edits, which is this character's working config, not a loadout.
    reset("rewrite", { [9] = "Raid" })
    ns.HandleCommand("sync import raid")
    Wow.runTimers()
    out = Wow.output()
    check(out:find("put the talents into config 25754", 1, true),
        "writing into the working config is called out", out)
    check(out:find('save it as "Raid" in the talent UI', 1, true),
        "and says what to do about it", out)

    -- Refusals: nothing written, and each says why.
    reset("create")
    Wow.talents.importRefusal = "you have no free loadout slots"
    ns.HandleCommand("sync import raid")
    check(Wow.output():find("the client refused the import: you have no free loadout slots", 1, true),
        "a refusal from the client is passed on", Wow.output())
    check(#Wow.talents.loadCalls == 0, "and nothing is switched to after a refusal",
        #Wow.talents.loadCalls)

    reset("create")
    ns.db.sync.templates.HUNTER[1].raid.talents.nodes = nil
    ns.HandleCommand("sync import raid")
    check(Wow.output():find("has an import string but no talent rows", 1, true),
        "a set captured before the rows existed says to capture it again", Wow.output())

    reset("create")
    ns.db.sync.templates.HUNTER[1].raid.talents.specID = 258
    ns.HandleCommand("sync import raid")
    check(Wow.output():find("was captured on spec ID 258, this character runs 253", 1, true),
        "a set from another spec is refused before anything is written", Wow.output())

    reset("create")
    Wow.talents.canChange = false
    Wow.talents.changeError = "You cannot change talents right now."
    ns.HandleCommand("sync import raid")
    check(Wow.output():find("the client will not change talents now", 1, true),
        "a locked talent system refuses the import", Wow.output())
    check(#Wow.talents.imports == 0, "and no import is attempted while locked",
        #Wow.talents.imports)

    -- The plan and the write are two commands on purpose: `mirror` never writes,
    -- and it says which sets could not be written yet.
    reset("create")
    ns.db.sync.templates.HUNTER[1].raid.talents.nodes = nil
    ns.HandleCommand("sync mirror")
    check(Wow.output():find("no talent rows stored for: Raid", 1, true),
        "the plan names the sets that cannot be imported", Wow.output())
    check(#Wow.talents.imports == 0, "and the plan wrote nothing", #Wow.talents.imports)
end

--------------------------------------------------------------------------
-- Alt sync: regressions from reading the code
--
-- Each of these was found by review rather than by a failing test. The suite
-- pinned `db.sync.bars = {1,2,3}` before almost every sync test, which is the one
-- bar set the legacy fallback also answers, so a broken undo looked fine. These
-- checks use the default bar set, the real event payloads, and a reload.
--------------------------------------------------------------------------

do
    -- Reuses the outer namespace instead of declaring one: this chunk is at Lua
    -- 5.1's 200-local limit.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.specIndex = 1
    Wow.inCombat = false
    -- No loadouts and no active config: the capture is filed under the active set,
    -- which is what setOf() reads by default.
    Wow.talents = {
        activeConfigID = nil, configIDs = {}, configInfo = {},
        importString = "", importStrings = {}, serializationVersion = 2,
    }
    -- Slots on the default bar set: page 1 is 1-12, page 6 is 61-72, page 5 is 49-60.
    Wow.actionBar = {
        [1] = { type = "spell", id = 133 },
        [61] = { type = "spell", id = 8092 },
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    -- Nothing here sets db.sync.bars: {1, 6, 5} is what a player actually has.
    ns.HandleCommand("sync save")
    local record = setOf(ns.db, "HUNTER", 1)
    check(record ~= nil and type(record.pages) == "table"
        and table.concat(record.pages, ",") == "1,6,5",
        "the fixture captured over the default bar set",
        record and record.pages and table.concat(record.pages, ","))

    -- An alt applies it, and the snapshot carries what the restore needs.
    Wow.playerName = "Alt"
    Wow.actionBar = { [1] = { type = "spell", id = 8940 } }
    Wow.clearMessages()
    ns.HandleCommand("sync apply")
    local snapshot = ns.db.sync.undo["Alt-TestRealm"]
    check(snapshot ~= nil, "an apply stores what it replaced", Wow.output())
    check(snapshot and type(snapshot.pages) == "table"
        and table.concat(snapshot.pages, ",") == "1,6,5",
        "the snapshot carries the pages it was read over",
        snapshot and snapshot.pages and table.concat(snapshot.pages, ","))
    check(snapshot and snapshot.specIndex == 1,
        "and the spec those bars belong to", snapshot and snapshot.specIndex)

    -- The player moved something after the apply. Undo restores what the apply
    -- replaced, not what happens to be on the bars now.
    Wow.actionBar = { [1] = { type = "spell", id = 9999 } }
    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(Wow.actionBar[1] and Wow.actionBar[1].id == 8940,
        "undo works on the default bar set", Wow.actionBar[1] and Wow.actionBar[1].id)
    check(not Wow.actionBar[61] or Wow.actionBar[61].id ~= 8092,
        "and clears what the apply added", Wow.actionBar[61] and Wow.actionBar[61].id)
    check(ns.db.sync.undo["Alt-TestRealm"] == nil, "a successful undo drops the snapshot")

    -- A snapshot belongs to one spec: bars are per spec and the snapshot is one
    -- deep per character.
    Wow.actionBar = { [1] = { type = "spell", id = 8940 } }
    ns.HandleCommand("sync apply")
    check(ns.db.sync.undo["Alt-TestRealm"] ~= nil, "the second apply is remembered")
    local beforeRefusal = Wow.actionBar[1] and Wow.actionBar[1].id
    Wow.specIndex = 2
    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(Wow.output():find("nothing to undo on spec 2", 1, true),
        "undo on another spec refuses instead of writing across specs", Wow.output())
    check(ns.db.sync.undo["Alt-TestRealm"] ~= nil, "and keeps the snapshot")
    check(Wow.actionBar[1] and Wow.actionBar[1].id == beforeRefusal,
        "and leaves the bars alone", Wow.actionBar[1] and Wow.actionBar[1].id)
    Wow.specIndex = 1

    -- A refusal must not destroy the way back.
    Wow.inCombat = true
    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(Wow.output():find("apply refused", 1, true), "a refused undo says so", Wow.output())
    check(ns.db.sync.undo["Alt-TestRealm"] ~= nil, "a refused undo keeps the snapshot")
    Wow.inCombat = false
    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(ns.db.sync.undo["Alt-TestRealm"] == nil, "the retry once out of combat succeeds")

    -- One PLAYER_ENTERING_WORLD, two jobs. The registry keeps one handler per
    -- (event, token), so both have to be reached from a single registration.
    ns.db.sync.specIDs.HUNTER = {}
    Wow.fire("PLAYER_ENTERING_WORLD", true, false)
    check(ns.db.sync.specIDs.HUNTER[1] == Wow.specID,
        "PLAYER_ENTERING_WORLD still remembers the spec ID",
        ns.db.sync.specIDs.HUNTER[1])

    -- Pending timers cannot be cancelled, so disabling the feature invalidates
    -- them: nothing may capture, apply or import afterwards.
    Wow.playerName = "Tester"
    local capturedAt = setOf(ns.db, "HUNTER", 1).capturedAt
    Wow.fire("PLAYER_TALENT_UPDATE")
    check(#Wow.timers > 0, "a loadout change schedules a capture", #Wow.timers)
    ns:SetFeatureEnabled("alt-sync", false)
    Wow.runTimers()
    Wow.runTimers()
    check(setOf(ns.db, "HUNTER", 1).capturedAt == capturedAt,
        "a capture pending at disable never fires")
    ns:SetFeatureEnabled("alt-sync", true)

    Wow.playerName = "Alt"
    ns.db.sync.follow["Alt-TestRealm"] = true
    Wow.actionBar = { [1] = { type = "spell", id = 8940 } }
    Wow.fire("PLAYER_ENTERING_WORLD", true, false)
    check(#Wow.timers > 0, "a follow schedules its apply", #Wow.timers)
    ns:SetFeatureEnabled("alt-sync", false)
    Wow.runTimers()
    check(Wow.actionBar[1] and Wow.actionBar[1].id == 8940,
        "a follow pending at disable never applies", Wow.actionBar[1] and Wow.actionBar[1].id)
    ns.db.sync.follow["Alt-TestRealm"] = nil
    ns:SetFeatureEnabled("alt-sync", true)

    -- Ownership follows a successful capture, not the attempt.
    Wow.playerName = "Tester"
    ns.db.sync.owners.HUNTER = nil
    Wow.inCombat = true
    Wow.clearMessages()
    ns.HandleCommand("sync save")
    check(ns.db.sync.owners.HUNTER == nil,
        "a refused capture does not claim the template", Wow.output())
    Wow.inCombat = false

    -- No owner and a character the client will not name are not the same owner.
    Wow.playerName = nil
    Wow.clearMessages()
    Wow.fire("PLAYER_TALENT_UPDATE")
    check(#Wow.timers == 0, "an unidentifiable character schedules no capture", #Wow.timers)
    Wow.playerName = "Tester"
end

do
    -- A set named "Bars" must survive a reload. Its key collides with the field a
    -- legacy single-record layout uses, so the two shapes are told apart by the
    -- capture stamp a record always carries.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    ns.db.sync.templates.HUNTER = { [1] = {
        bars = {
            capturedAt = 100, setKey = "bars", setName = "Bars",
            bars = { [1] = { type = "spell", id = 133 } },
            loadout = { configID = 9, name = "Bars", savedLoadout = true, sharedBars = false },
        },
        raid = {
            capturedAt = 101, setKey = "raid", setName = "Raid",
            bars = { [1] = { type = "spell", id = 8092 } },
            loadout = { configID = 11, name = "Raid", savedLoadout = true, sharedBars = false },
        },
    } }

    ns = loadAddon()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    local sets = ns.db.sync.templates.HUNTER[1]
    check(type(sets) == "table" and sets.bars ~= nil and sets.raid ~= nil,
        "a set named Bars survives the reload", sets and tostring(sets.bars))
    check(sets and sets.active == nil,
        "and is not refiled as one legacy record under the active set")
    check(sets and sets.bars.setName == "Bars" and sets.raid.setName == "Raid",
        "and both sets keep their names")
end

do
    -- Two loadouts with the same name are a key collision, not an overwrite.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.talents = {
        activeConfigID = 25754,
        configIDs = { 9, 11 },
        configInfo = {
            [25754] = { name = "Shadow", usesSharedActionBars = false },
            [9] = { name = "Raid", usesSharedActionBars = false },
            [11] = { name = "Raid", usesSharedActionBars = false },
        },
        importString = string.rep("B", 105),
        importStrings = { [9] = string.rep("A", 105), [11] = string.rep("B", 105) },
        lastSelectedConfigID = 11,
        serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    -- The stored set belongs to the other config of the same name.
    ns.db.sync.templates.HUNTER = { [1] = { raid = {
        capturedAt = 100, setKey = "raid", setName = "Raid",
        specIndex = 1, specID = 253,
        bars = { [1] = { type = "spell", id = 8092 } },
        loadout = { configID = 9, name = "Raid", savedLoadout = true, sharedBars = false },
        talents = { importString = string.rep("A", 105), specID = 253 },
    } } }

    local captured, reason = ns.AltSync:Capture("manual")
    check(captured == nil, "a capture onto another config's set is refused", captured)
    check(tostring(reason):find("two loadouts are named", 1, true),
        "and the refusal names the collision", reason)
    check(setOf(ns.db, "HUNTER", 1, "raid").loadout.configID == 9,
        "and the stored set is left alone",
        setOf(ns.db, "HUNTER", 1, "raid").loadout.configID)
end

do
    -- The import guards the review asked for.
    ns = freshLoad()
    Wow.playerName = "Alt"
    Wow.playerClass = "HUNTER"
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    local function fixture()
        Wow.talents = {
            activeConfigID = 25754,
            configIDs = {},
            configInfo = { [25754] = { name = "Shadow", usesSharedActionBars = false } },
            importString = string.rep("O", 105),
            importStrings = {},
            serializationVersion = 2,
            imports = {}, loadCalls = {}, createdConfigIDs = {},
            importBehaviour = "create",
        }
        ns.db.sync.templates.HUNTER = { [1] = { raid = {
            setName = "Raid",
            bars = { [1] = { type = "spell", id = 133 } },
            loadout = { name = "Raid", savedLoadout = true, sharedBars = false },
            talents = {
                importString = string.rep("T", 105),
                serializationVersion = 2,
                specID = 253,
                nodes = {
                    { nodeID = 100, ranksGranted = 0, ranksPurchased = 1, selectionEntryID = 1001 },
                },
            },
        } } }
        Wow.clearMessages()
    end

    fixture()
    Wow.talents.canEdit = false
    ns.HandleCommand("sync import raid")
    check(Wow.output():find("the client will not edit talents now", 1, true),
        "CanEditTalents is checked on its own", Wow.output())
    check(#Wow.talents.imports == 0, "and nothing is imported while editing is closed")

    fixture()
    ns.db.sync.templates.HUNTER[1].raid.talents.serializationVersion = 1
    ns.HandleCommand("sync import raid")
    check(Wow.output():find("serialization version 1 and this client uses 2", 1, true),
        "a set captured on another serialization version is refused", Wow.output())
    check(#Wow.talents.imports == 0, "and nothing is imported across versions")

    fixture()
    ns.HandleCommand("sync import raid")
    Wow.specIndex = 2
    Wow.runTimers()
    check(Wow.output():find("stopped: this character is on spec 2", 1, true),
        "a spec change while the server catches up stops the run", Wow.output())
    check(#Wow.talents.loadCalls == 0, "and nothing is switched to afterwards")
    Wow.specIndex = 1
end

--------------------------------------------------------------------------
-- Alt sync: follow-up regressions
--
-- Four gaps the first review round left open: an unnamed capture was refused as
-- a collision with the very set it had just joined, undo could not restore a
-- legitimately empty bar snapshot, a partially applied restore consumed its
-- snapshot, and CanWrite still compared client answers before checking them for
-- secrecy.
--------------------------------------------------------------------------

do
    -- Reuses the outer namespace instead of declaring one: this chunk is at Lua
    -- 5.1's 200-local limit.
    ns = freshLoad()
    Wow.playerName = "Tester"
    Wow.playerClass = "HUNTER"
    Wow.specIndex = 1
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.talents = {
        activeConfigID = 25754,
        configIDs = { 9 },
        configInfo = {
            [25754] = { name = "Shadow", usesSharedActionBars = false },
            [9] = { name = "Raid", usesSharedActionBars = false },
        },
        -- The live talents match no saved loadout and nothing is selected, so a
        -- capture cannot name itself.
        importString = string.rep("A", 105),
        importStrings = { [9] = string.rep("B", 105) },
        serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    -- A set captured earlier on the Raid loadout, holding the layout now live.
    ns.db.sync.templates.HUNTER = { [1] = { raid = {
        capturedAt = 100, setKey = "raid", setName = "Raid",
        specIndex = 1, specID = 253,
        pages = { 1, 6, 5 },
        bars = { [1] = { type = "spell", id = 133 } },
        macros = {},
        loadout = { configID = 9, name = "Raid", savedLoadout = true, sharedBars = false },
        talents = { importString = string.rep("A", 105), specID = 253 },
    } } }

    local joined, message = ns.AltSync:Capture("manual")
    check(joined ~= nil, "an unnamed capture is not refused as a collision", message)
    check(setOf(ns.db, "HUNTER", 1, "raid") ~= nil and setOf(ns.db, "HUNTER", 1, "shadow") == nil,
        "and it joins the set holding its layout instead of filing a second set")
    check(setOf(ns.db, "HUNTER", 1, "raid").loadout.configID == 9,
        "and the set keeps the loadout stamp it was captured on",
        setOf(ns.db, "HUNTER", 1, "raid").loadout.configID)

    -- A capture that does claim a name still replaces its own set, and the
    -- revision it keeps is a whole record rather than just the bars.
    Wow.talents.lastSelectedConfigID = 9
    Wow.talents.importStrings[9] = string.rep("A", 105)
    Wow.actionBar = { [1] = { type = "spell", id = 8092 } }
    local recaptured, recaptureMessage = ns.AltSync:Capture("manual")
    check(recaptured ~= nil, "a named capture onto its own set is stored", recaptureMessage)

    local previous = setOf(ns.db, "HUNTER", 1, "raid").previous
    check(previous ~= nil, "a changed layout keeps one previous revision")
    check(previous and previous.setKey == "raid" and previous.setName == "Raid"
        and previous.specID == 253 and type(previous.pages) == "table"
        and type(previous.loadout) == "table" and previous.loadout.configID == 9,
        "and that revision carries the pages, spec and loadout stamp too")
    check(previous and previous.bars[1] and previous.bars[1].id == 133,
        "including the bars it replaced", previous and previous.bars[1] and previous.bars[1].id)
end

do
    -- Undo restores a legitimately empty snapshot; a template may still not be one.
    ns = freshLoad()
    Wow.playerName = "Alt"
    Wow.playerClass = "HUNTER"
    Wow.specIndex = 1
    Wow.actionBar = {}
    Wow.talents = {
        activeConfigID = nil, configIDs = {}, configInfo = {},
        importString = "", importStrings = {}, serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    ns.db.sync.templates.HUNTER = { [1] = { active = {
        capturedAt = 100, setKey = "active",
        specIndex = 1, specID = 253,
        pages = { 1, 6, 5 },
        bars = { [1] = { type = "spell", id = 133 } },
        macros = {},
    } } }

    local emptyReport, emptyReason = ns.AltSync:Apply({ bars = {}, pages = { 1, 6, 5 } })
    check(emptyReport == nil and tostring(emptyReason):find("empty", 1, true),
        "apply still refuses an empty template", emptyReason)

    Wow.clearMessages()
    ns.HandleCommand("sync apply")
    local snapshot = ns.db.sync.undo["Alt-TestRealm"]
    check(snapshot ~= nil and type(snapshot.bars) == "table" and next(snapshot.bars) == nil,
        "an apply over empty bars snapshots that emptiness", Wow.output())
    check(Wow.actionBar[1] and Wow.actionBar[1].id == 133, "and the template landed")

    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(not Wow.actionBar[1], "undo clears what the apply placed",
        Wow.actionBar[1] and Wow.actionBar[1].id)
    check(ns.db.sync.undo["Alt-TestRealm"] == nil, "and a completed restore drops the snapshot")
    check(not Wow.output():find("apply refused", 1, true),
        "without refusing the empty snapshot", Wow.output())
end

do
    -- A restore that only partly takes keeps its snapshot, so it can be retried.
    ns = freshLoad()
    Wow.playerName = "Alt"
    Wow.playerClass = "HUNTER"
    Wow.specIndex = 1
    Wow.actionBar = {
        [1] = { type = "spell", id = 8940 },
        [61] = { type = "spell", id = 8921 },
    }
    Wow.talents = {
        activeConfigID = nil, configIDs = {}, configInfo = {},
        importString = "", importStrings = {}, serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    ns.db.sync.templates.HUNTER = { [1] = { active = {
        capturedAt = 100, setKey = "active",
        specIndex = 1, specID = 253,
        pages = { 1, 6, 5 },
        bars = {
            [1] = { type = "spell", id = 133 },
            [61] = { type = "spell", id = 8092 },
        },
        macros = {},
    } } }

    ns.HandleCommand("sync apply")
    check(ns.db.sync.undo["Alt-TestRealm"] ~= nil, "the apply is remembered")

    -- The client accepts the click on slot 61 but the slot does not change.
    Wow.refusedSlots = { [61] = true }
    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(Wow.output():find("did not take", 1, true), "a partial restore says so", Wow.output())
    check(ns.db.sync.undo["Alt-TestRealm"] ~= nil, "and keeps the snapshot")
    check(Wow.actionBar[1] and Wow.actionBar[1].id == 8940,
        "the part that took is restored", Wow.actionBar[1] and Wow.actionBar[1].id)
    -- The slot was cleared before the write failed, so it is empty rather than
    -- holding either action; that ordering is worth its own look, not a silence.
    check(not Wow.actionBar[61], "and the slot that did not take is left empty",
        Wow.actionBar[61] and Wow.actionBar[61].id)

    Wow.refusedSlots = {}
    Wow.clearMessages()
    ns.HandleCommand("sync undo")
    check(Wow.actionBar[61] and Wow.actionBar[61].id == 8921,
        "the retry completes the restore", Wow.actionBar[61] and Wow.actionBar[61].id)
    check(ns.db.sync.undo["Alt-TestRealm"] == nil, "and then drops the snapshot")
end

do
    -- CanWrite checks secrecy before comparing, truthiness included.
    ns = freshLoad()
    Wow.playerName = "Alt"
    Wow.playerClass = "HUNTER"
    Wow.specIndex = 1
    Wow.actionBar = { [1] = { type = "spell", id = 133 } }
    Wow.talents = {
        activeConfigID = nil, configIDs = {}, configInfo = {},
        importString = "", importStrings = {}, serializationVersion = 2,
    }
    Wow.fire("ADDON_LOADED", "MyQol")
    Wow.fire("PLAYER_LOGIN")

    ns.db.sync.templates.HUNTER = { [1] = { active = {
        capturedAt = 100, setKey = "active",
        specIndex = 1, specID = 253,
        pages = { 1, 6, 5 },
        bars = { [1] = { type = "spell", id = 8092 } },
        macros = {},
    } } }

    local originalIsSecret = _G.issecretvalue
    local originalCombat = _G.InCombatLockdown
    Wow.secret = "secret-combat-answer"
    _G.issecretvalue = function(value)
        return value == Wow.secret
    end
    _G.InCombatLockdown = function()
        return Wow.secret
    end

    Wow.clearMessages()
    ns.HandleCommand("sync apply")
    check(Wow.output():find("would not say whether this character is in combat", 1, true),
        "a secret combat answer refuses the write instead of being compared", Wow.output())
    check(Wow.actionBar[1] and Wow.actionBar[1].id == 133, "and nothing was written",
        Wow.actionBar[1] and Wow.actionBar[1].id)

    _G.InCombatLockdown = originalCombat
    _G.issecretvalue = originalIsSecret
    Wow.secret = nil
end

--------------------------------------------------------------------------
-- Report
--------------------------------------------------------------------------

if #failures > 0 then
    io.stderr:write(("\n%d/%d checks failed:\n"):format(#failures, checks))
    for _, failure in ipairs(failures) do
        io.stderr:write("  - " .. failure .. "\n")
    end
    os.exit(1)
end

emit(("%d checks passed"):format(checks))
