-- dev/mock/wow.lua - the smallest WoW client stand-in that can load this addon.
--
-- Only the API surface the addon actually touches is implemented. When a new
-- feature needs another function, add it here: a missing global fails loudly,
-- which is exactly what we want from a harness.

local Wow = {
    frames = {},
    fontStrings = {},
    messages = {},
    -- controllable client state
    now = 1700000000,
    secondsUntilReset = 3600,
    playerName = "Tester",
    playerRealm = "TestRealm",
    playerClass = "HUNTER",
    itemLevel = 615.4,
    weeklyRewards = {
        activities = {},
        hasRewards = false,
        currentPeriod = true,
    },
    timers = {},                 -- pending C_Timer.After callbacks
    professions = {},            -- the character's own professions (with skillIndex)
    allProfessionVariants = {},  -- one entry per expansion variant in the game
    currencies = {},
    expansionLevel = 11,
    expansionNames = { [11] = "Midnight" },
    -- action bars: slot -> { type =, id =, subType = }
    actionBar = {},
    actionBarReads = 0,
    secretActionFields = false,  -- answer with a secret value instead of the id
    secret = {},                 -- sentinel issecretvalue recognizes when installed
    knownSpells = {},            -- spellID -> false means "not in the spellbook"
    grantedSpells = {},          -- spellID -> true means "known, not in the book"
    spells = {},                 -- spellID -> { name = } for C_Spell.GetSpellInfo
    cooldowns = {},              -- cooldownID -> { spellID =, category = }
    cooldownCategories = {},     -- category value -> { cooldownID, ... }
    interruptSlots = {},         -- slot -> true for C_ActionBar.IsInterruptAction
    -- Which page the main bar is pointed at: the guards read this the way the
    -- client does, so a test can put the character in a form or a vehicle.
    actionBarState = {
        page = 1,
        vehicle = false,
        override = false,
        shapeshift = false,
        bonus = false,
    },
    baseSpells = {},             -- spellID -> base spell ID for the probe
    macroCounts = { 0, 0 },
    macros = {},
    inCombat = false,
    cursorItem = nil,
    -- What the mouse is dragging: { kind = "spell"|"macro"|"item"|"action", id }.
    -- The real client reports it through GetCursorInfo and takes it from there
    -- into a bar slot, so the mock has to move it too or an apply would look
    -- like it worked while writing nothing.
    cursor = nil,
    itemCounts = {},             -- itemID -> how many the character carries
    refusedPickups = {},         -- spellID -> true: the client will not pick it up
    refusedSlots = {},           -- slot -> true: the click is accepted but the slot does not change
    playerLevel = 80,
    specIndex = 1,
    specName = "Beast Mastery",
    specID = 253,
    -- What PlayerUtil.GetCurrentSpecID answers when it disagrees with the spec
    -- API: the two sources exist so the addon can print the difference.
    specIDOverride = nil,
    loadedAddons = {},
    -- What the client lists as installed: C_AddOns.GetAddOnName walks this, which
    -- is how the bar-holding-addon guard finds forks it does not know by name.
    installedAddons = { "MyQol" },
    talents = {
        canEdit = true,
        canChange = true,
        canAdd = true,
        changeError = nil,
        activeConfigID = nil,
        lastSelectedConfigID = nil,
        configIDs = {},
        -- configID -> { name =, usesSharedActionBars = }. A loadout that keeps
        -- its own bars swaps in its own set, which is what the record stamps and
        -- what apply compares against.
        configInfo = {},
        -- The import string of the *live* talents: what GenerateImportString
        -- answers for the base config. Loading a loadout applies its talents into
        -- that config, so this is how the addon works out which loadout is live.
        importString = "",
        -- configID -> import string, for the saved loadouts. A loadout whose
        -- string equals the live one is the loadout that has been applied.
        importStrings = {},
        serializationVersion = 2,
        -- The talent tree, as C_Traits reports it: treeIDs per config, the node
        -- IDs of each tree, per-node info, and per-entry sizes for tiered nodes.
        treeNodes = {},          -- treeID -> { nodeID, ... }
        nodeInfo = {},           -- nodeID -> { type, ranksPurchased, activeRank, maxRanks, entryIDs, activeEntry }
        entryInfo = {},          -- entryID -> { maxRanks }
        createdConfigIDs = {},   -- what RequestNewConfig hands out, in order
        -- What ImportLoadout does with the entries it is given: "rewrite" writes
        -- them into the config it was handed, "create" allocates a new loadout
        -- from createdConfigIDs and reports a fresh ID in the list. The live
        -- client has to answer which one it does; both are modelled so the addon
        -- can be shown to handle either.
        importBehaviour = "create",
        importRefusal = nil,     -- an error string that makes ImportLoadout fail
        rewriteConfigID = nil,   -- which config a rewrite lands in, when not the one handed over
        imports = {},            -- every ImportLoadout call: { configID, name, entries, importString }
        loadCalls = {},          -- every LoadConfig call: { configID, autoApply }
    },
}

local FontStringMethods = {}
FontStringMethods.__index = FontStringMethods

function FontStringMethods:SetPoint() end
function FontStringMethods:SetJustifyH() end

function FontStringMethods:SetText(text)
    self.text = tostring(text)
end

function FontStringMethods:SetFormattedText(pattern, ...)
    self.text = string.format(pattern, ...)
end

function FontStringMethods:GetText()
    return self.text
end

function FontStringMethods:Show()
    self.shown = true
end

function FontStringMethods:Hide()
    self.shown = false
end

local FrameMethods = {}
FrameMethods.__index = FrameMethods

function FrameMethods:RegisterEvent(event)
    self.events[event] = true
end

function FrameMethods:UnregisterEvent(event)
    self.events[event] = nil
end

function FrameMethods:IsEventRegistered(event)
    return self.events[event] or false
end

function FrameMethods:SetScript(handler, script)
    self.scripts[handler] = script
end

function FrameMethods:GetScript(handler)
    return self.scripts[handler]
end

function FrameMethods:Show()
    self.shown = true
end

function FrameMethods:Hide()
    self.shown = false
end

function FrameMethods:SetShown(shown)
    self.shown = shown and true or false
end

function FrameMethods:IsShown()
    return self.shown
end

function FrameMethods:SetSize(width, height)
    self.width, self.height = width, height
end

function FrameMethods:SetHeight(height)
    self.height = height
end

function FrameMethods:SetPoint(point)
    self.point = point
end

function FrameMethods:GetPoint()
    local point = self.point or "CENTER"
    return point, _G.UIParent, point, 0, 0
end

function FrameMethods:ClearAllPoints()
    self.point = nil
end

function FrameMethods:CreateFontString()
    local fontString = setmetatable({ text = "", shown = true }, FontStringMethods)
    Wow.fontStrings[#Wow.fontStrings + 1] = fontString
    return fontString
end

-- Cosmetic calls the addon makes but the harness has no reason to model.
local noopMethods = {
    "SetBackdrop", "SetBackdropColor", "SetFrameStrata", "SetClampedToScreen",
    "SetMovable", "EnableMouse", "RegisterForDrag", "StartMoving",
    "StopMovingOrSizing", "SetJustifyH", "SetParent",
}

for _, name in ipairs(noopMethods) do
    FrameMethods[name] = function() end
end

function Wow.reset()
    Wow.frames = {}
    Wow.fontStrings = {}
    Wow.messages = {}
    Wow.timers = {}
    Wow.actionBarReads = 0
end

function Wow.install()
    _G.CreateFrame = function(frameType, frameName, _, _)
        local frame = setmetatable({
            frameType = frameType,
            frameName = frameName,
            events = {},
            scripts = {},
            shown = true,
        }, FrameMethods)
        Wow.frames[#Wow.frames + 1] = frame
        if frameName then
            _G[frameName] = frame
        end
        return frame
    end

    _G.tinsert = table.insert
    _G.UISpecialFrames = {}

    _G.UIParent = setmetatable({
        frameType = "Frame",
        frameName = "UIParent",
        events = {},
        scripts = {},
        shown = true,
        point = "CENTER",
    }, FrameMethods)

    _G.DEFAULT_CHAT_FRAME = {
        AddMessage = function(_, message)
            Wow.messages[#Wow.messages + 1] = message
        end,
    }

    _G.print = function(...)
        local parts = {}
        for index = 1, select("#", ...) do
            parts[index] = tostring((select(index, ...)))
        end
        Wow.messages[#Wow.messages + 1] = table.concat(parts, " ")
    end

    _G.format = string.format
    _G.wipe = function(tbl)
        for key in pairs(tbl) do
            tbl[key] = nil
        end
        return tbl
    end

    -- WoW ships a shallow CopyTable; deep copies live in Util.
    _G.CopyTable = function(source)
        local copy = {}
        for key, value in pairs(source) do
            copy[key] = value
        end
        return copy
    end

    _G.strsplit = function(separator, text, limit)
        local parts = {}
        local start = 1
        while true do
            local found = text:find(separator, start, true)
            if not found or (limit and #parts >= limit - 1) then
                parts[#parts + 1] = text:sub(start)
                break
            end
            parts[#parts + 1] = text:sub(start, found - 1)
            start = found + #separator
        end
        return unpack(parts)
    end

    _G.C_AddOns = {
        GetAddOnMetadata = function(_, field)
            if field == "Version" then
                return "0.1.0"
            end
        end,
        IsAddOnLoaded = function(name)
            return Wow.loadedAddons[name] == true
        end,
        GetNumAddOns = function()
            return #Wow.installedAddons
        end,
        GetAddOnName = function(index)
            return Wow.installedAddons[index]
        end,
        LoadAddOn = function(name)
            Wow.loadedAddons[name] = true
            return true
        end,
    }

    _G.GetBuildInfo = function()
        return "12.1.7", "71401", "Dec 10 2026", 120107
    end

    _G.UnitName = function()
        return Wow.playerName
    end

    _G.GetRealmName = function()
        return Wow.playerRealm
    end

    _G.UnitClass = function()
        return Wow.playerClass, Wow.playerClass, 3
    end

    _G.GetAverageItemLevel = function()
        return Wow.itemLevel
    end

    _G.time = function()
        return Wow.now
    end

    _G.RAID_CLASS_COLORS = {
        HUNTER = { r = 0.67, g = 0.83, b = 0.45 },
        WARRIOR = { r = 0.78, g = 0.61, b = 0.43 },
    }

    _G.Enum = {
        WeeklyRewardChestThresholdType = {
            Raid = 1,
            Activities = 2,
            World = 3,
            RankedPvP = 4,
            Concession = 5,
        },
        -- Blizzard's own per-spec classification, as the Cooldown Manager uses
        -- it. Cross-class role alignment reads this instead of copying tables.
        CooldownViewerCategory = {
            Essential = 0,
            Utility = 1,
            TrackedBuff = 2,
            TrackedBar = 3,
            GroupBuff = 4,
            SpecAgnosticEssential = 5,
            SpecAgnosticTracked = 6,
            EquipSlotEssential = 7,
            EquipSlotTracked = 8,
        },
        -- TraitConstantsDocumentation.lua, unchanged in 12.1.7.
        TraitNodeType = {
            Single = 0,
            Tiered = 1,
            Selection = 2,
            SubTreeSelection = 3,
        },
        LoadConfigResult = {
            Error = 0,
            NoChangesNecessary = 1,
            LoadInProgress = 2,
            Ready = 3,
        },
    }

    _G.C_DateAndTime = {
        GetSecondsUntilWeeklyReset = function()
            return Wow.secondsUntilReset
        end,
    }

    _G.C_TradeSkillUI = {
        -- Game-wide: one entry per expansion variant. The addon must not use it
        -- to decide which professions the character has.
        GetAllProfessionTradeSkillLines = function()
            local lines = {}
            for _, profession in ipairs(Wow.allProfessionVariants) do
                lines[#lines + 1] = profession.skillLineID
            end
            return lines
        end,
        GetProfessionInfoBySkillLineID = function(skillLineID)
            for _, group in ipairs({ Wow.professions, Wow.allProfessionVariants }) do
                for _, profession in ipairs(group) do
                    if profession.skillLineID == skillLineID then
                        return {
                            professionID = profession.professionID,
                            professionName = profession.name,
                            expansionName = profession.expansion,
                            skillLevel = profession.skill,
                            maxSkillLevel = profession.maxSkill,
                        }
                    end
                end
            end
        end,
        GetConcentrationCurrencyID = function(professionID)
            for _, group in ipairs({ Wow.professions, Wow.allProfessionVariants }) do
                for _, profession in ipairs(group) do
                    if profession.professionID == professionID then
                        return profession.currencyID or 0
                    end
                end
            end
            return 0
        end,
    }

    _G.GetExpansionLevel = function()
        return Wow.expansionLevel
    end

    _G.GetExpansionName = function(level)
        return Wow.expansionNames[level] or ""
    end

    -- name, texture, rank, maxRank, numSpells, spellOffset, skillLine, ...
    _G.GetProfessions = function()
        local slots = {}
        for index, profession in ipairs(Wow.professions) do
            slots[index] = profession.skillIndex
        end
        return unpack(slots)
    end

    _G.GetProfessionInfo = function(skillIndex)
        for _, profession in ipairs(Wow.professions) do
            if profession.skillIndex == skillIndex then
                return profession.name, nil, profession.skill, profession.maxSkill, 0, 0,
                    profession.skillLineID, 0, 0, 0, profession.name
            end
        end
    end

    _G.C_CurrencyInfo = {
        GetCurrencyInfo = function(currencyID)
            local currency = Wow.currencies[currencyID]
            if not currency then
                return nil
            end
            return {
                currencyID = currencyID,
                quantity = currency.quantity or 0,
                maxQuantity = currency.maxQuantity or 0,
                rechargingAmountPerCycle = currency.rechargingAmountPerCycle or 0,
                rechargingCycleDurationMS = currency.rechargingCycleDurationMS or 0,
            }
        end,
    }

    _G.C_WeeklyRewards = {
        GetActivities = function(filter)
            local activities = {}
            for _, activity in ipairs(Wow.weeklyRewards.activities) do
                if filter == nil or activity.type == filter then
                    activities[#activities + 1] = activity
                end
            end
            return activities
        end,
        HasAvailableRewards = function()
            return Wow.weeklyRewards.hasRewards
        end,
        AreRewardsForCurrentRewardPeriod = function()
            return Wow.weeklyRewards.currentPeriod
        end,
    }

    _G.C_Timer = {
        After = function(delay, callback)
            Wow.timers[#Wow.timers + 1] = { delay = delay, callback = callback }
        end,
    }

    -- Action bars. GetActionInfo is an undocumented global the Blizzard action
    -- buttons read too, which is exactly why the addon has to probe it.
    _G.NUM_ACTIONBAR_PAGES = 6
    _G.NUM_ACTIONBAR_BUTTONS = 12

    _G.GetActionInfo = function(slot)
        Wow.actionBarReads = Wow.actionBarReads + 1
        local entry = Wow.actionBar[slot]
        if not entry then
            return nil
        end
        if Wow.secretActionFields then
            return entry.type, Wow.secret, entry.subType
        end
        return entry.type, entry.id, entry.subType
    end

    _G.C_ActionBar = {
        GetSpell = function(slot)
            local entry = Wow.actionBar[slot]
            return entry and entry.id
        end,
        HasAction = function(slot)
            return Wow.actionBar[slot] ~= nil
        end,
        -- Per slot, from the client: no table of interrupt spell IDs needed.
        IsInterruptAction = function(slot)
            return Wow.interruptSlots[slot] == true
        end,
        GetActionBarPage = function()
            return Wow.actionBarState.page
        end,
        HasVehicleActionBar = function()
            return Wow.actionBarState.vehicle
        end,
        HasOverrideActionBar = function()
            return Wow.actionBarState.override
        end,
        HasTempShapeshiftActionBar = function()
            return Wow.actionBarState.shapeshift
        end,
        HasBonusActionBar = function()
            return Wow.actionBarState.bonus
        end,
        PutActionInSlot = function(slot)
            return _G.PlaceAction(slot)
        end,
    }

    -- The write path, modelled on the cursor: a pickup puts something on the
    -- cursor, a place consumes it. Picking up from a bar empties that slot,
    -- exactly as the client does, which is why clearing is PickupAction plus
    -- ClearCursor rather than a setter.
    _G.GetCursorInfo = function()
        if not Wow.cursor then
            return nil
        end
        return Wow.cursor.kind, Wow.cursor.id
    end

    _G.ClearCursor = function()
        Wow.cursor = nil
    end

    _G.PickupAction = function(slot)
        local entry = Wow.actionBar[slot]
        Wow.actionBar[slot] = nil
        Wow.cursor = entry and { kind = entry.type, id = entry.id, subType = entry.subType } or nil
    end

    _G.PlaceAction = function(slot)
        local cursor = Wow.cursor
        if not cursor or slot < 1 or slot > 72 then
            return
        end
        -- A write the client accepts without landing: the cursor is consumed and
        -- the slot keeps what it had, which is what "landed wrong" reports look
        -- like in game.
        if Wow.refusedSlots and Wow.refusedSlots[slot] then
            Wow.cursor = nil
            return
        end
        Wow.actionBar[slot] = { type = cursor.kind, id = cursor.id, subType = cursor.subType }
        Wow.cursor = nil
    end

    _G.C_Spell = {
        PickupSpell = function(spellID)
            -- A real refusal leaves the cursor empty and gives no reason, and it
            -- is *not* predicted by IsSpellKnownOrInSpellBook: measured live,
            -- spells both checks call unknown were placed on an alt. So the mock
            -- refuses only what a test marks refused, never what looks unknown.
            if Wow.refusedPickups[spellID] then
                return
            end
            Wow.cursor = { kind = "spell", id = spellID }
        end,
        GetSpellInfo = function(spellID)
            local spell = Wow.spells[spellID]
            return {
                spellID = spellID,
                name = spell and spell.name or ("Spell " .. spellID),
                castTime = 0,
            }
        end,
    }

    -- Cooldown Manager classification: category -> cooldown IDs -> spell ID.
    _G.C_CooldownViewer = {
        GetCooldownViewerCategorySet = function(category)
            local ids = {}
            for _, cooldownID in ipairs(Wow.cooldownCategories[category] or {}) do
                ids[#ids + 1] = cooldownID
            end
            return ids
        end,
        GetCooldownViewerCooldownInfo = function(cooldownID)
            local entry = Wow.cooldowns[cooldownID]
            if not entry then
                return nil
            end
            return {
                cooldownID = cooldownID,
                spellID = entry.spellID,
                category = entry.category,
                isKnown = true,
            }
        end,
    }
    _G.PickupMacro = function(index)
        if Wow.macros[index] then
            Wow.cursor = { kind = "macro", id = index }
        end
    end

    _G.C_Item = {
        PickupItem = function(itemID)
            if (Wow.itemCounts[itemID] or 0) > 0 then
                Wow.cursor = { kind = "item", id = itemID }
            end
        end,
        GetItemCount = function(itemID)
            return Wow.itemCounts[itemID] or 0
        end,
    }
    _G.C_SpellBook = {
        IsSpellKnownOrInSpellBook = function(spellID)
            return Wow.knownSpells[spellID] ~= false, spellID
        end,
        -- The second question: an ability the client grants without listing it
        -- ("temporarily-granted abilities", per the API documentation).
        IsSpellKnown = function(spellID)
            return Wow.grantedSpells[spellID] == true
        end,
        FindBaseSpellByID = function(spellID)
            return Wow.baseSpells[spellID] or spellID
        end,
    }

    -- Macro caps moved out of the globals in 12.x; the UI reads them here.
    _G.Constants = {
        MacroConsts = {
            MAX_ACCOUNT_MACROS = 120,
            MAX_CHARACTER_MACROS = 30,
        },
    }

    _G.MAX_ACCOUNT_MACROS = 120
    _G.MAX_CHARACTER_MACROS = 30
    _G.GetNumMacros = function()
        return Wow.macroCounts[1], Wow.macroCounts[2]
    end
    _G.GetMacroInfo = function(index)
        local macro = Wow.macros[index]
        if not macro then
            return nil
        end
        return macro.name, macro.icon, macro.body, macro.isCharacter
    end

    -- Creation takes the name (as Blizzard's own macro popup passes it) and
    -- leaves the body empty; EditMacro() fills name and body in afterwards, so
    -- the addon's "create then write" sequence is what the mock exercises.
    _G.CreateMacro = function(name, icon, sticky, isCharacter)
        local pool = isCharacter and 2 or 1
        local base = isCharacter and Constants.MacroConsts.MAX_ACCOUNT_MACROS or 0
        local cap = isCharacter and Constants.MacroConsts.MAX_CHARACTER_MACROS
            or Constants.MacroConsts.MAX_ACCOUNT_MACROS
        if Wow.macroCounts[pool] >= cap then
            return nil
        end

        local index = base + 1
        while Wow.macros[index] do
            index = index + 1
        end

        Wow.macros[index] = { name = name or "", icon = icon, body = "", isCharacter = isCharacter }
        Wow.macroCounts[pool] = Wow.macroCounts[pool] + 1
        return index
    end

    _G.EditMacro = function(index, name, icon, body)
        local macro = Wow.macros[index]
        if not macro then
            return nil
        end
        macro.name = name or macro.name
        macro.icon = icon or macro.icon
        macro.body = body or macro.body
        return index
    end

    _G.InCombatLockdown = function()
        return Wow.inCombat
    end
    _G.UnitHasVehicleUI = function() end
    _G.C_Cursor = {
        GetCursorItem = function()
            return Wow.cursorItem
        end,
    }
    _G.UnitLevel = function()
        return Wow.playerLevel
    end

    _G.GetSpecialization = function()
        return Wow.specIndex
    end
    -- specId comes first, then the name; reading it the other way round put an
    -- icon fileID where the spec ID belongs. specInfoUnavailable models logout,
    -- where the live client answers 0 for the spec while the bars still read.
    _G.GetSpecializationInfo = function()
        if Wow.specInfoUnavailable then
            return 0, nil
        end
        return Wow.specID, Wow.specName, nil, 999, "DAMAGER"
    end

    -- The client's own helper (Blizzard_SharedXML/UnitUtil.lua): the spec ID with
    -- no index to get wrong. `specIDOverride` models the two answers disagreeing;
    -- `nil` as the whole table models a client that does not expose PlayerUtil.
    _G.PlayerUtil = {
        GetCurrentSpecID = function()
            if Wow.specInfoUnavailable then
                return nil
            end
            return Wow.specIDOverride or Wow.specID
        end,
    }

    _G.C_ClassTalents = {
        CanEditTalents = function()
            return Wow.talents.canEdit, Wow.talents.changeError
        end,
        CanChangeTalents = function()
            return Wow.talents.canChange, Wow.talents.canAdd, Wow.talents.changeError
        end,
        GetActiveConfigID = function()
            return Wow.talents.activeConfigID
        end,
        GetConfigIDsBySpecID = function()
            return Wow.talents.configIDs
        end,
        -- The client's own import, as the talent frame calls it. The live client
        -- is gated on CanCreateNewConfig, which says an import allocates a
        -- loadout; whether it also rewrites an existing one is not documented, so
        -- `importBehaviour` models both and the addon has to cope with either.
        CanCreateNewConfig = function()
            return Wow.talents.canAdd ~= false
        end,
        ImportLoadout = function(configID, entries, name, importString)
            Wow.talents.imports = Wow.talents.imports or {}
            Wow.talents.createdConfigIDs = Wow.talents.createdConfigIDs or {}
            if Wow.talents.importRefusal then
                return false, Wow.talents.importRefusal
            end
            if type(entries) ~= "table" then
                return false, "bad entries"
            end

            table.insert(Wow.talents.imports, {
                configID = configID,
                name = name,
                entries = entries,
                importString = importString,
            })

            if Wow.talents.importBehaviour == "create" then
                local newID = Wow.talents.createdConfigIDs[#Wow.talents.imports]
                    or (9000 + #Wow.talents.imports)
                table.insert(Wow.talents.configIDs, newID)
                Wow.talents.configInfo[newID] = {
                    name = name,
                    usesSharedActionBars = false,
                }
                Wow.talents.importStrings[newID] = importString
                return true
            end

            -- In place: a config now holds the imported talents. Which one is
            -- the client's own business, so `rewriteConfigID` models a client
            -- that writes into the loadout it was told about rather than into the
            -- config it was handed.
            local target = Wow.talents.rewriteConfigID or configID
            Wow.talents.importStrings[target] = importString
            return true
        end,
        RequestNewConfig = function(name)
            Wow.talents.createdConfigIDs = Wow.talents.createdConfigIDs or {}
            if Wow.talents.canAdd == false then
                return false
            end
            table.insert(Wow.talents.createdConfigIDs, 9000 + #Wow.talents.createdConfigIDs + 1)
            return true
        end,
        DeleteConfig = function(configID)
            for index, candidate in ipairs(Wow.talents.configIDs) do
                if candidate == configID then
                    table.remove(Wow.talents.configIDs, index)
                    return true
                end
            end
            return false
        end,
        -- Answers (result, changeError, newLearnedNodeIDs) like the client, and
        -- records the call: a loadout that is switched to is the only way its own
        -- bars become the live ones.
        LoadConfig = function(configID, autoApply)
            Wow.talents.loadCalls = Wow.talents.loadCalls or {}
            table.insert(Wow.talents.loadCalls, { configID = configID, autoApply = autoApply })
            if Wow.talents.loadResult ~= nil then
                return Wow.talents.loadResult, Wow.talents.loadError, {}
            end
            Wow.talents.activeConfigID = configID
            return Enum.LoadConfigResult.Ready, nil, {}
        end,
        -- The loadout the talent UI last selected for a spec: a different
        -- question from GetActiveConfigID, and the client answers both.
        GetLastSelectedSavedConfigID = function()
            return Wow.talents.lastSelectedConfigID
        end,
    }

    _G.C_Traits = {
        -- Takes a config ID, like the real one: a saved loadout that has been
        -- applied serializes to the same string as the live config, which is how
        -- the addon names the set it just captured. A loadout with no string of
        -- its own has its own talents, so it does not match the live ones.
        GenerateImportString = function(configID)
            local perConfig = configID and Wow.talents.importStrings
                and Wow.talents.importStrings[configID]
            if perConfig then
                return perConfig
            end
            if configID == nil or configID == Wow.talents.activeConfigID then
                return Wow.talents.importString
            end
            return ("config:%d:%s"):format(configID, Wow.talents.importString)
        end,
        -- The talent tree reads the importer needs. Node and entry data is tree
        -- data: it answers for any config of that spec, which is how an addon
        -- reads a layout's nodes while the character runs something else.
        GetTreeNodes = function(treeID)
            return Wow.talents.treeNodes[treeID] or {}
        end,
        GetNodeInfo = function(configID, nodeID)
            local node = Wow.talents.nodeInfo[nodeID]
            if not node then
                return nil
            end
            local entryIDs = node.entryIDs or { nodeID * 10 }
            return {
                ID = nodeID,
                type = node.type or Enum.TraitNodeType.Single,
                ranksPurchased = node.ranksPurchased or 0,
                activeRank = node.activeRank or node.ranksPurchased or 0,
                maxRanks = node.maxRanks or 1,
                entryIDs = entryIDs,
                activeEntry = node.activeEntry or { entryID = entryIDs[1] },
            }
        end,
        GetEntryInfo = function(configID, entryID)
            local entry = Wow.talents.entryInfo[entryID]
            if not entry then
                return nil
            end
            return { ID = entryID, maxRanks = entry.maxRanks }
        end,
        GetConfigInfo = function(configID)
            local info = Wow.talents.configInfo[configID]
            if not info then
                return nil
            end
            -- The documented TraitConfigInfo shape: ID and treeIDs are there even
            -- though the addon only reads the name and the bar-set flag.
            return {
                ID = configID,
                type = 1,
                name = info.name,
                treeIDs = info.treeIDs or {},
                usesSharedActionBars = info.usesSharedActionBars,
            }
        end,
        GetLoadoutSerializationVersion = function()
            return Wow.talents.serializationVersion
        end,
    }

    _G.SlashCmdList = {}
end

-- Runs every scheduled timer, the way the client would after their delay.
function Wow.runTimers()
    local pending = Wow.timers
    Wow.timers = {}
    for _, timer in ipairs(pending) do
        timer.callback()
    end
end

-- Fires an event into every frame registered for it, the way the client does.
function Wow.fire(event, ...)
    for _, frame in ipairs(Wow.frames) do
        if frame.events[event] then
            local handler = frame.scripts.OnEvent
            if handler then
                handler(frame, event, ...)
            end
        end
    end
end

function Wow.clearMessages()
    Wow.messages = {}
end

function Wow.lastMessage()
    return Wow.messages[#Wow.messages]
end

function Wow.output()
    return table.concat(Wow.messages, "\n")
end

return Wow
