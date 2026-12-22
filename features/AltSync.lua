-- features/AltSync.lua - per-class action bar, macro and talent templates.
--
-- Phase 0 is the probe. 12.x hands addon code secret values for some client
-- state (profession skill lines among them), so whether bar contents can be
-- read at all is the one question this feature cannot be designed around: if
-- GetActionInfo answers with secrets, capture is impossible and the bar half
-- has to be rebuilt on a different source. The probe therefore only reads and
-- reports; it changes nothing, which keeps it safe to run on any character.

local addonName, ns = ...

local Util = ns.Util

local FEATURE = "alt-sync"

local Sync = {}
ns.AltSync = Sync

--------------------------------------------------------------------------
-- Reading defensively
--------------------------------------------------------------------------

-- A client that refuses an argument (secret value in a secret slot, or a slot
-- past the last one) raises instead of returning nil, so every read is wrapped.
local function Call(fn, ...)
    if type(fn) ~= "function" then
        return false
    end

    local ok, first, second, third, fourth = pcall(fn, ...)
    if not ok then
        return false
    end
    return true, first, second, third, fourth
end

-- Concatenating or formatting a secret value raises, so secrets are named
-- rather than printed.
local function Describe(value)
    if value == nil then
        return "nil"
    end
    if Util.IsSecret(value) then
        return "|cffff5555secret|r"
    end
    return tostring(value)
end

local function Exists(tbl, field)
    return type(tbl) == "table" and type(tbl[field]) == "function"
end

local function Report(name, present)
    return present and name or (name .. " |cffff5555missing|r")
end

--------------------------------------------------------------------------
-- Action bars
--------------------------------------------------------------------------

-- The page model the client ships: 6 pages of 12 buttons, page N owning slots
-- N*12-11 to N*12. Read from the globals so a future client that widens the
-- bar reports its own numbers instead of being measured against ours.
local function BarDimensions()
    return tonumber(NUM_ACTIONBAR_PAGES) or 6, tonumber(NUM_ACTIONBAR_BUTTONS) or 12
end

local function IsKnownSpell(spellID)
    if type(spellID) ~= "number" or Util.IsSecret(spellID) then
        return nil
    end

    local ok, known = Call(C_SpellBook.IsSpellKnownOrInSpellBook, spellID)
    if not ok or Util.IsSecret(known) then
        return nil
    end
    return known and true or false
end

-- Sweeps every slot of every page. Returns counts plus a few sample lines so a
-- readable bar and an empty bar can be told apart from the output.
local function SweepBars()
    local pages, perPage = BarDimensions()
    local stats = { slots = pages * perPage, filled = 0, secret = 0, spells = 0, known = 0, unknown = 0 }
    local samples = {}

    for slot = 1, stats.slots do
        local ok, actionType, id, subType = Call(GetActionInfo, slot)
        if ok and actionType ~= nil then
            stats.filled = stats.filled + 1

            local known
            if Util.IsSecret(actionType) or Util.IsSecret(id) or Util.IsSecret(subType) then
                stats.secret = stats.secret + 1
            elseif actionType == "spell" then
                stats.spells = stats.spells + 1
                known = IsKnownSpell(id)
                if known == true then
                    stats.known = stats.known + 1
                elseif known == false then
                    -- What an import would skip: level, talent, racial, off-spec.
                    stats.unknown = stats.unknown + 1
                end
            end

            if #samples < 8 then
                local detail = Describe(actionType) .. " " .. Describe(id)
                if subType ~= nil then
                    detail = detail .. " " .. Describe(subType)
                end
                if known == true then
                    detail = detail .. " (known)"
                elseif known == false then
                    detail = detail .. " (import would skip)"
                end
                samples[#samples + 1] = ("    slot %2d: %s"):format(slot, detail)
            end
        end
    end

    return stats, samples
end

local function ProbeBars()
    local pages, perPage = BarDimensions()
    ns:Print(("  bars: %d pages x %d buttons"):format(pages, perPage))
    ns:Print("  bar api: " .. table.concat({
        Report("GetActionInfo", type(GetActionInfo) == "function"),
        Report("C_ActionBar.GetSpell", Exists(C_ActionBar, "GetSpell")),
        Report("C_ActionBar.HasAction", Exists(C_ActionBar, "HasAction")),
        Report("C_ActionBar.PutActionInSlot", Exists(C_ActionBar, "PutActionInSlot")),
        Report("PlaceAction", type(PlaceAction) == "function"),
        Report("C_Spell.PickupSpell", Exists(C_Spell, "PickupSpell")),
        Report("PickupMacro", type(PickupMacro) == "function"),
        Report("C_Item.PickupItem", Exists(C_Item, "PickupItem")),
    }, ", "))

    local stats, samples = SweepBars()
    ns:Print(("  slots: %d filled, %d unreadable (secret)"):format(stats.filled, stats.secret))
    ns:Print(("  spell slots: %d known, %d not known, %d unknown-secret"):format(
        stats.known, stats.unknown, stats.spells - stats.known - stats.unknown))

    for _, line in ipairs(samples) do
        ns:Print(line)
    end

    if stats.secret > 0 then
        return "bars unreadable: client returns secret values"
    elseif stats.filled == 0 then
        return "bars readable but empty on this character"
    end
    return "bars readable"
end

--------------------------------------------------------------------------
-- Macros
--------------------------------------------------------------------------

local function ProbeMacros()
    local ok, account, character = Call(GetNumMacros)
    if not ok then
        ns:Print("  macros: GetNumMacros is missing")
        return
    end

    ns:Print(("  macros: %s account, %s character (cap %s / %s)"):format(
        Describe(account), Describe(character),
        Describe(MAX_ACCOUNT_MACROS), Describe(MAX_CHARACTER_MACROS)))

    -- Bars reference macros by index, so the body has to be readable for the
    -- import side to rebuild them; the first three are enough to tell.
    local count = math.min(tonumber(account) or 0, 3)
    for index = 1, count do
        local infoOk, name, _, body = Call(GetMacroInfo, index)
        if not infoOk then
            ns:Print(("    %d: unreadable"):format(index))
        elseif Util.IsSecret(body) then
            ns:Print(("    %d: %s body is secret"):format(index, Describe(name)))
        else
            ns:Print(("    %d: %s body %d chars"):format(index, Describe(name), #(body or "")))
        end
    end
end

--------------------------------------------------------------------------
-- Talents
--------------------------------------------------------------------------

local function ProbeTalents()
    if type(C_ClassTalents) ~= "table" then
        ns:Print("  talents: C_ClassTalents is missing")
        return
    end

    local editOk, canEdit, editError = Call(C_ClassTalents.CanEditTalents)
    ns:Print(("  talents: canEdit %s (%s)"):format(
        editOk and Describe(canEdit) or "unavailable", Describe(editError)))

    local changeOk, canChange, canAdd, changeError = Call(C_ClassTalents.CanChangeTalents)
    ns:Print(("  talents: canChange %s, canAdd %s (%s)"):format(
        changeOk and Describe(canChange) or "unavailable",
        changeOk and Describe(canAdd) or "unavailable", Describe(changeError)))

    local specOk, specIndex = Call(GetSpecialization)
    -- GetSpecializationInfo: name, icon, treeID, specID
    local specIDOk, _, _, _, specID = Call(GetSpecializationInfo, specOk and specIndex or 0)

    local activeOk, activeConfigID = Call(C_ClassTalents.GetActiveConfigID)
    local listOk, configIDs = Call(C_ClassTalents.GetConfigIDsBySpecID, specIDOk and specID or nil)
    ns:Print(("  talents: spec %s (ID %s), active config %s, %s saved"):format(
        Describe(specOk and specIndex or nil), Describe(specIDOk and specID or nil),
        activeOk and Describe(activeConfigID) or "unknown",
        Describe(listOk and configIDs and #configIDs or nil)))

    -- The stored template is an import string, so it has to come out of the
    -- client as plain text.
    if Exists(C_Traits, "GenerateImportString") and activeConfigID ~= nil then
        local stringOk, importString = Call(C_Traits.GenerateImportString, activeConfigID)
        if not stringOk then
            ns:Print("  talents: GenerateImportString failed")
        elseif Util.IsSecret(importString) then
            ns:Print("  talents: import string is |cffff5555secret|r")
        elseif type(importString) == "string" then
            ns:Print(("  talents: import string %d chars"):format(#importString))
        end
    end

    local versionOk, version = Call(C_Traits and C_Traits.GetLoadoutSerializationVersion)
    ns:Print(("  talents: decoder ExportUtil=%s ImportDataStreamMixin=%s serialization=%s"):format(
        type(ExportUtil), type(ImportDataStreamMixin), versionOk and Describe(version) or "unknown"))
    local loadedOk, loaded = Call(C_AddOns and C_AddOns.IsAddOnLoaded, "Blizzard_PlayerSpells")
    ns:Print(("  talents: Blizzard_PlayerSpells loaded=%s"):format(
        loadedOk and Describe(loaded) or "unknown"))
end

--------------------------------------------------------------------------
-- Probe
--------------------------------------------------------------------------

local function CurrentSpecName()
    local ok, index = Call(GetSpecialization)
    if not ok or index == nil then
        return "unknown spec"
    end

    local infoOk, name = Call(GetSpecializationInfo, index)
    if not infoOk or Util.IsSecret(name) or type(name) ~= "string" then
        return "spec " .. Describe(index)
    end
    return name
end

function Sync:Probe()
    local _, classFile = UnitClass("player")
    local name = UnitName("player") or "unknown"

    ns:Print(("alt sync probe (%s %s, level %s, %s)"):format(
        Describe(name), Describe(classFile), Describe(UnitLevel("player")), CurrentSpecName()))

    -- Every writer below is gated on these, so they belong in the report.
    ns:Print(("  state: combat=%s vehicle=%s cursor=%s"):format(
        Describe(InCombatLockdown and InCombatLockdown() or false),
        Describe(UnitHasVehicleUI and UnitHasVehicleUI("player") or false),
        Describe(C_Cursor and C_Cursor.GetCursorItem and select(2, Call(C_Cursor.GetCursorItem)) ~= nil or false)))

    local verdict = ProbeBars()
    ProbeMacros()
    ProbeTalents()

    ns:Print("  verdict: " .. verdict)
end

--------------------------------------------------------------------------
-- Feature registration
--------------------------------------------------------------------------

local HELP = {
    "probe                - report whether bars, macros and talents are readable",
}

local function PrintHelp()
    ns:Print("alt sync commands:")
    for _, line in ipairs(HELP) do
        ns:Print("  " .. line)
    end
    ns:Print("  capture and apply land once the probe has been run in-game")
end

ns:NewFeature({
    name = FEATURE,
    title = "Alt sync",
    description = "Per-class bar, macro and talent templates (phase 0: probe only)",
    -- On by default so the probe can be run on the character that needs it
    -- without first finding the feature name.
    defaultEnabled = true,
    OnEnable = function(self)
        ns:RegisterCommand("sync", "Alt sync templates (phase 0: probe only)", function(rest)
            local verb = type(rest) == "string" and rest:match("^%s*(%S*)") or ""
            verb = (verb or ""):lower()

            if verb == "probe" then
                Sync:Probe()
            else
                PrintHelp()
            end
        end)
    end,
    OnDisable = function(self)
        ns:UnregisterAllEvents(self)
        ns:UnregisterCommand("sync")
    end,
})
