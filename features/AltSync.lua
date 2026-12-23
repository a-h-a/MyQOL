-- features/AltSync.lua - per-class action bar, macro and talent templates.
--
-- Phase 1 is capture. A character designated as the template for its class
-- records the active spec's bars, the macros those bars reference and the
-- talent import string. Capture runs on logout and on spec change, never from a
-- bar write.
--
-- Phase 2 is apply. An alt of the same class takes that layout either on demand
-- (`/mq sync apply`) or on login when it opts in (`/mq sync follow`). Only the
-- configured bars are covered (Action Bars 1-3 by default): those carry combat
-- muscle memory, while the rows past them hold level- and stock-dependent
-- consumables that must stay per character.
--
-- Two client facts shape the code. Bars are per specialization and only the
-- active spec is readable, so a template is stored per class *and* spec.
-- Macro caps moved to Constants.MacroConsts and bars reference macros by
-- index (account 1..120, character 121+), so a template carries only the
-- macros its own bars use and an import can remap them.

local addonName, ns = ...

local Util = ns.Util

local FEATURE = "alt-sync"

local Sync = {}

-- A C_Timer.After callback cannot be cancelled, and the feature can be disabled
-- while one is pending: the callback would still capture, apply bars or import
-- talents afterwards. Every timer is armed through `Arm`, which stamps the epoch
-- it was scheduled in; OnEnable and OnDisable advance the epoch, so a callback
-- from an earlier life of the feature becomes a no-op.
local epoch = 0

local function Arm(seconds, fn)
    if type(C_Timer) ~= "table" or type(C_Timer.After) ~= "function" then
        return false
    end

    local mine = epoch
    C_Timer.After(seconds, function(...)
        if epoch ~= mine then
            return
        end
        fn(...)
    end)
    return true
end
ns.AltSync = Sync

--------------------------------------------------------------------------
-- Reading defensively
--------------------------------------------------------------------------

-- A client that refuses an argument raises instead of returning nil, so every
-- read is wrapped.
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
    -- Secrets first: even the comparison against nil below is a comparison, and
    -- the client forbids those on a secret value.
    if Util.IsSecret(value) then
        return "|cffff5555secret|r"
    end
    if value == nil then
        return "nil"
    end
    return tostring(value)
end

-- The spec ID is a derived detail the client does not always answer for, so an
-- unknown one reads as "-" rather than "nil" or a literal 0, neither of which
-- tells the player whether anything is broken.
local function DescribeSpecID(value)
    if Util.IsSecret(value) or type(value) ~= "number" or value <= 0 then
        return "-"
    end
    return tostring(value)
end

local function Exists(tbl, field)
    return type(tbl) == "table" and type(tbl[field]) == "function"
end

local function Report(name, present)
    return present and name or (name .. " |cffff5555missing|r")
end

local function DescribeAge(stamp)
    if type(stamp) ~= "number" then
        return "never"
    end

    local seconds = time() - stamp
    if seconds < 60 then
        return "just now"
    end
    if seconds < 3600 then
        return ("%dm ago"):format(math.floor(seconds / 60))
    end
    return ("%dh ago"):format(math.floor(seconds / 3600))
end

--------------------------------------------------------------------------
-- Identity
--------------------------------------------------------------------------

local function ClassFile()
    local ok, _, classFile = Call(UnitClass, "player")
    if not ok or Util.IsSecret(classFile) or type(classFile) ~= "string" then
        return nil
    end
    return classFile
end

local function CharKey()
    local ok, name = Call(UnitName, "player")
    if not ok or Util.IsSecret(name) or type(name) ~= "string" then
        return nil
    end

    local realmOk, realm = Call(GetRealmName)
    if not realmOk or Util.IsSecret(realm) or type(realm) ~= "string" or realm == "" then
        return name
    end
    return name .. "-" .. realm
end

local function CurrentSpec()
    local ok, index = Call(GetSpecialization)
    if not ok or Util.IsSecret(index) then
        return nil
    end
    return index
end

-- GetSpecializationInfo(specIndex) -> specId, name, description, icon, role.
-- The ID comes *first*; reading the fourth value yields the icon fileID, which
-- is how an icon number once ended up filed as a spec ID here.
--
-- During logout teardown the same call answers 0, so a non-positive ID means
-- "not available right now", never "spec zero".
local function SpecInfo(index)
    if index == nil then
        return nil, nil
    end

    local ok, specID, name = Call(GetSpecializationInfo, index)
    if not ok then
        return nil, nil
    end
    if Util.IsSecret(specID) or type(specID) ~= "number" or specID <= 0 then
        specID = nil
    end
    if Util.IsSecret(name) or type(name) ~= "string" or name == "" then
        name = nil
    end
    return specID, name
end

-- The spec ID, asked for the way the client's own code asks for it.
--
-- `PlayerUtil.GetCurrentSpecID()` (Blizzard_SharedXML/UnitUtil.lua:36) is
-- `C_SpecializationInfo.GetSpecializationInfo(C_SpecializationInfo.GetSpecialization())`:
-- the same number `SpecInfo` returns, with no index to get wrong. That matters
-- because an index mixup is not hypothetical here — the first version read the
-- fourth return value and filed an icon fileID as a spec ID, which quietly made
-- every loadout question answer "0 saved". `SpecInfo` stays as the fallback for a
-- client that does not expose PlayerUtil, and callers that would act on the ID
-- can compare the two (see `/mq sync loadouts`).
local function CurrentSpecID(index)
    local ok, specID = Call(PlayerUtil and PlayerUtil.GetCurrentSpecID)
    if ok and not Util.IsSecret(specID) and type(specID) == "number" and specID > 0 then
        return specID
    end
    return (SpecInfo(index or CurrentSpec()))
end

-- Two kinds of addon own the same slots this feature writes:
--
--   * a loadout manager with bars per talent loadout (TalentLoadoutManager and
--     forks), which makes "one bar set per spec" false: the live bars then
--     depend on the selected loadout, so a capture files one loadout's bars and
--     an apply is undone by the next loadout change;
--   * a bar backup tool (MySlot and friends), whose whole job is to hold a copy
--     of the bars and write it back on demand.
--
-- Both are replaced by this feature, so a loaded one is a hard refusal rather
-- than a warning. Matching is on a lowercase substring because the folders ship
-- as TalentLoadoutManager, TalentLoadoutManager_*, MySlot, MySlot-master, ...
local BAR_HOLDING_ADDONS = { "talentloadoutmanager", "myslot" }

local function BarHoldingAddon()
    local ok, count = Call(C_AddOns and C_AddOns.GetNumAddOns)
    if not ok or Util.IsSecret(count) or type(count) ~= "number" then
        return nil
    end

    for index = 1, count do
        local nameOk, name = Call(C_AddOns.GetAddOnName, index)
        if nameOk and not Util.IsSecret(name) and type(name) == "string" then
            local lower = name:lower()
            for _, pattern in ipairs(BAR_HOLDING_ADDONS) do
                if lower:find(pattern, 1, true) then
                    local loadedOk, loadedOrLoading, loaded = Call(C_AddOns.IsAddOnLoaded, name)
                    if loadedOk and not Util.IsSecret(loadedOrLoading) and not Util.IsSecret(loaded)
                        and (loadedOrLoading == true or loaded == true) then
                        return name
                    end
                end
            end
        end
    end
    return nil
end

-- Slots 1-12 are not fixed: ActionBarController_UpdateAll points the main bar's
-- "actionpage" at the vehicle, override, temp-shapeshift (druid forms) or bonus
-- bar page while one of those is active, so those twelve slots read and receive
-- a different page than the character's own row 1. Capturing there would file a
-- form's bar as row 1 and applying would write it over a real one, so both sides
-- refuse instead. The multi-bars (25 and up) live on fixed pages and are safe in
-- every state, but a half-synced record is worse than none.
local function MainBarPageBlocker()
    local states = {
        { "HasVehicleActionBar", "in a vehicle" },
        { "HasOverrideActionBar", "on an override action bar" },
        { "HasTempShapeshiftActionBar", "in a shapeshift form" },
        { "HasBonusActionBar", "on a bonus action bar" },
    }

    for _, state in ipairs(states) do
        local ok, active = Call(C_ActionBar and C_ActionBar[state[1]])
        if ok and not Util.IsSecret(active) and active == true then
            return state[2]
        end
    end

    local ok, page = Call(C_ActionBar and C_ActionBar.GetActionBarPage)
    if ok and not Util.IsSecret(page) and type(page) == "number" and page ~= 1 then
        return ("on action bar page %d"):format(page)
    end
    return nil
end

-- A talent loadout can keep its own action bars: the loadout edit dialog exposes
-- C_ClassTalents.SetUsesSharedActionBars, and C_Traits.GetConfigInfo answers it
-- back as `usesSharedActionBars`. A private-bar loadout swaps its own set in when
-- it is activated, so the live slots then describe that loadout, not the spec.
-- The name is stored too: it is what the player recognises in `/mq sync show`,
-- and unlike configID it survives re-importing a loadout.
--
-- The flag only means something for a **saved loadout**. Measured live: the
-- client's active config can be a config that does not appear in
-- `GetConfigIDsBySpecID` at all (it reported 25754 "Shadow" that way), and its
-- flag reads `false` — the normal state, read as "own bars". Taking that at face
-- value would have refused every apply, so the flag is trusted only when the
-- active config is one of the spec's saved loadouts, and an unrecognised config
-- is recorded as "the spec's bars" instead.
--
-- GetConfigInfo is documented `MayReturnNothing`, so a missing answer still
-- yields the config ID and leaves the rest nil; a nil `sharedBars` means "the
-- client did not say", never "shared".
local function IsSavedLoadout(configID)
    local specIndex = CurrentSpec()
    local specID = SpecInfo(specIndex)
    if not specID then
        return nil
    end

    local ok, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not ok or type(configIDs) ~= "table" then
        return nil
    end
    for _, candidate in ipairs(configIDs) do
        if candidate == configID then
            return true
        end
    end
    return false
end

-- A config's own metadata, read without touching the character's talents.
--
-- `C_Traits.GetConfigInfo(configID)` answers `TraitConfigInfo { ID, type, name,
-- treeIDs, usesSharedActionBars }` for any config ID, applied or not, which is
-- what names a loadout and says which bar set it uses while the character is
-- running something else entirely. It is documented `MayReturnNothing`, and the
-- fields can come back secret, so a nil here means "the client did not say" —
-- never "shared".
local function ConfigMeta(configID)
    local ok, info = Call(C_Traits and C_Traits.GetConfigInfo, configID)
    if not ok or type(info) ~= "table" then
        return nil, nil, false
    end

    local name, shared
    if not Util.IsSecret(info.name) and type(info.name) == "string" and info.name ~= "" then
        name = info.name
    end
    if not Util.IsSecret(info.usesSharedActionBars)
        and type(info.usesSharedActionBars) == "boolean" then
        shared = info.usesSharedActionBars
    end
    return name, shared, true
end

-- The saved loadout the talent UI treats as current, or nil.
--
-- `C_ClassTalents.GetLastSelectedSavedConfigID(specID)` is what Blizzard itself
-- reads to decide which loadout the talent frame shows as selected
-- (`Blizzard_ClassTalentsFrame.lua:254`, on SELECTED_LOADOUT_CHANGED), and on
-- login the frame *loads* it (`SetSelectedSavedConfigID` → `LoadConfigInternal`
-- unless `skipLoad`). So it is the loadout the client re-applies, which is closer
-- to "which bar set is on screen" than the talent points are. It is still a
-- preference, not a proof: editing talents after applying a loadout leaves it in
-- place, and Blizzard guards it for staleness (a deleted loadout, or the base
-- config stored as the selection) before using it.
local function SelectedSavedConfigID(specID)
    if type(specID) ~= "number" or specID <= 0 then
        return nil
    end

    local ok, configID = Call(C_ClassTalents and C_ClassTalents.GetLastSelectedSavedConfigID, specID)
    if not ok or Util.IsSecret(configID) or type(configID) ~= "number" or configID <= 0 then
        return nil
    end
    return configID
end

local function ImportStringOf(configID)
    local ok, importString = Call(C_Traits and C_Traits.GenerateImportString, configID)
    if not ok or Util.IsSecret(importString)
        or type(importString) ~= "string" or importString == "" then
        return nil
    end
    return importString
end

-- Which saved loadout the live talents belong to.
--
-- The running config cannot answer this. Measured live on the priest: after a
-- loadout was applied the client kept reporting `25754 "Shadow"` as the active
-- config — the character's own base config — while the talent UI had `M+`, then
-- `Raid`, selected and applied. Loading a loadout applies its talents *into* the
-- base config, so every config ID question about "what am I running" is answered
-- with the base config.
--
-- The talents answer it: a loadout that has been applied serializes to the same
-- import string as the live config, and `GenerateImportString` takes any config
-- ID. Several loadouts can hold the same talents (a loadout saved from the live
-- state is a copy), so the one the talent UI has selected wins when it is among
-- the matches; with no such answer, ambiguity is reported as "none of them"
-- rather than guessed, and the capture keeps the base config's name.
local function OwningLoadout(specID, liveString)
    if not liveString then
        return nil
    end

    local ok, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not ok or type(configIDs) ~= "table" then
        return nil
    end

    local matches = {}
    for _, configID in ipairs(configIDs) do
        if ImportStringOf(configID) == liveString then
            matches[#matches + 1] = configID
        end
    end

    if #matches == 0 then
        return nil
    end
    if #matches == 1 then
        return matches[1]
    end

    local selectedOk, selectedID = Call(C_ClassTalents and C_ClassTalents.GetLastSelectedSavedConfigID, specID)
    if selectedOk then
        for _, configID in ipairs(matches) do
            if configID == selectedID then
                return configID
            end
        end
    end
    return nil
end

-- What the character is running, as a loadout-shaped answer: the base config, or
-- the saved loadout the client has applied. Everything that names a set or
-- compares bar sets goes through this, so "which set am I looking at" is one
-- answer rather than three that disagree.
--
-- Two signals, in this order, because they answer different questions:
--
--   * the talent UI's selection is what the client itself acts on: on login it
--     loads that loadout (`SetSelectedSavedConfigID` → `LoadConfigInternal`), and
--     it survives talent edits made after applying it. A preference rather than a
--     proof, so the stamp carries `bySelection`.
--   * the talents say whether a loadout *is* what you are running. Exact in
--     principle, but measured live it does not hold: a loadout that was applied,
--     selected, and committed by the client still serialized differently from the
--     live config, which is why this is the fallback and not the primary answer.
--
-- The bars are what this feature copies, and a bar set follows the loadout that
-- was applied rather than the exact talent points, which is why the first signal
-- leads.
local function ActiveLoadout()
    local idOk, configID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    if not idOk or Util.IsSecret(configID) or type(configID) ~= "number" or configID <= 0 then
        return nil
    end

    local specID = CurrentSpecID()
    local liveString = ImportStringOf(configID)
    local ownerByTalents = specID and OwningLoadout(specID, liveString) or nil

    local selectedID = specID and SelectedSavedConfigID(specID) or nil
    if selectedID and not IsSavedLoadout(selectedID) then
        selectedID = nil
    end

    local ownerID, bySelection = ownerByTalents, false
    if selectedID then
        ownerID, bySelection = selectedID, true
    end

    if ownerID then
        configID = ownerID
    end

    local loadout = { configID = configID }
    if bySelection then
        loadout.bySelection = true
    end

    local name, shared, known = ConfigMeta(configID)
    if not known then
        -- The client would not even name the config. That says nothing about
        -- whether it is a loadout, so the stamp stays unknown (nil), which is the
        -- answer that never refuses an apply.
        if ownerID then
            loadout.savedLoadout = true
        end
        return loadout
    end

    loadout.name = name

    local saved = ownerID ~= nil or IsSavedLoadout(configID)
    loadout.savedLoadout = saved
    if saved then
        loadout.sharedBars = shared
    end
    return loadout
end

-- `"Dungeon" (own bars)` in reports and refusals: the loadout name is what the
-- player recognises, the bar-set word is what decides where a write lands.
local function DescribeLoadout(loadout)
    if type(loadout) ~= "table" then
        return "no loadout"
    end
    local name = loadout.name and ("\"%s\""):format(loadout.name) or "unnamed config"
    if loadout.savedLoadout == false then
        -- Not a saved loadout, so there is no checkbox either way. Whether those
        -- bars are the spec's shared set or something of its own is not
        -- something the client answers, so it is not claimed.
        return name .. " (active config, not a saved loadout)"
    end
    if type(loadout.sharedBars) ~= "boolean" then
        return name .. " (bar set unknown)"
    end
    local bars = loadout.sharedBars and " (shared bars)" or " (own bars)"
    if loadout.bySelection then
        -- Named by the talent UI's selection rather than by the talents, worded as
        -- provenance: a stored record says how it was named when it was captured,
        -- not which loadout is selected now.
        return name .. bars .. ", via the talent UI selection"
    end
    return name .. bars

end

-- Which action-bar set a config is looking at, as an identity that can be
-- compared across characters:
--
--   "shared"           the spec's one set, used by a loadout that ticks the box
--   "own:<name>"       a set that belongs to that loadout, named so the same
--                      loadout on two characters compares equal
--   "active"           the config the client reports as active without it being
--                      one of the saved loadouts; it has no checkbox of its own
--
-- nil means "cannot tell", and nil never causes a refusal: an API that did not
-- answer must not block a run.
local function BarSetID(loadout)
    if type(loadout) ~= "table" then
        return nil
    end
    if loadout.savedLoadout == false then
        return "active"
    end
    if loadout.savedLoadout ~= true or type(loadout.sharedBars) ~= "boolean" then
        return nil
    end
    if loadout.sharedBars then
        return "shared"
    end
    return "own:" .. tostring(loadout.name or loadout.configID or "?")
end

local function DescribeBarSet(id)
    if id == "shared" then
        return "spec's shared"
    end
    if id == "active" then
        return "active config's"
    end
    if type(id) == "string" and id:find("^own:") then
        return ("loadout \"%s\" own"):format(id:sub(5))
    end
    return "unknown"
end

--------------------------------------------------------------------------
-- Sets
--
-- Switching a talent loadout is what changes both the talents and the action
-- bars on the template character, so the unit worth storing is not "the spec"
-- but "the spec's set", named after the config that was live when it was
-- captured. The bars of any other config cannot be read at all, which is why a
-- set is filled while it runs and not assembled afterwards.
--
-- The key is the config's name, saved loadout or not: an alt recognises a name,
-- while config IDs are per character. `active` is the fallback for a client that
-- will not name the running config at all, which is also how a record written
-- before sets existed is filed when it has no name to go on.
local ACTIVE_SET = "active"

local function SetKeyOf(loadout)
    if type(loadout) == "table" and not Util.IsSecret(loadout.name)
        and type(loadout.name) == "string" and loadout.name ~= "" then
        return loadout.name:lower()
    end
    return ACTIVE_SET
end

-- How a set is shown: the loadout name the player gave it, else "active set".
local function DescribeSet(record, key)
    local name = type(record) == "table" and record.setName or nil
    if type(name) ~= "string" or name == "" then
        name = (key == ACTIVE_SET) and "active set" or tostring(key)
    end
    return name
end

-- How a set is named in a line. The active set is not a loadout, so quoting it
-- as one would read as a loadout no player can find in the talent UI.
local function SetLabel(record, key)
    local name = type(record) == "table" and record.setName or nil
    if type(name) == "string" and name ~= "" then
        return ("set \"%s\""):format(name)
    end
    if key == ACTIVE_SET then
        return "the active set"
    end
    return ("set \"%s\""):format(tostring(key))
end

-- How a record's talents are summarised: the string's size, and how many node
-- rows can be written from it. A record captured before the rows existed says
-- "0 node(s)", which is what `/mq sync import` refuses on.
local function DescribeTalents(talents)
    if type(talents) ~= "table" then
        return "none"
    end
    local length = type(talents.importString) == "string" and #talents.importString or 0
    local nodes = type(talents.nodes) == "table" and #talents.nodes or 0
    return ("%d chars, %d node(s)"):format(length, nodes)
end

--------------------------------------------------------------------------
-- Saved data
--
-- db.sync = {
--   owners    = { [classFile] = charKey },            -- who owns the template
--   templates = { [classFile] = { [specIndex] = { [setKey] = record } } },
--   specIDs   = { [classFile] = { [specIndex] = specID } },
--   follow    = { [charKey] = true },                 -- applies on login
--   undo      = { [charKey] = { bars, macros, pages, specIndex, at } },
--                                                 -- what the last apply replaced;
--                                                 -- pages and specIndex because the
--                                                 -- restore is planned and checked
--                                                 -- like any other apply
-- }
--
-- `specIDs` exists because logout is a bad moment to ask the client which spec
-- it is: GetSpecializationInfo answers 0 there while the bars still read fine.
-- The ID is remembered whenever it is readable, so a logout capture can fill in
-- what the teardown would have blanked.
--
-- `previous` keeps one revision of a record, because a template that captures
-- itself on logout can silently promote an experimental layout.
--------------------------------------------------------------------------

local function Db()
    local db = ns.db
    if not db then
        return nil
    end

    db.sync = db.sync or {}
    db.sync.owners = db.sync.owners or {}
    db.sync.templates = db.sync.templates or {}
    db.sync.specIDs = db.sync.specIDs or {}
    db.sync.follow = db.sync.follow or {}
    db.sync.undo = db.sync.undo or {}
    return db.sync
end

-- A non-positive ID is the client saying "not available now" (logout teardown),
-- never a spec. It must not be stored, and a stored one must not be served: 0 is
-- truthy in Lua, so a single stale entry here poisons every later capture that
-- falls back to the cache. That is exactly what happened once.
local function RememberSpecID(classFile, specIndex, specID)
    local db = Db()
    if not db or not classFile or not specIndex then
        return nil
    end
    if type(specID) ~= "number" or specID <= 0 then
        return nil
    end

    local perClass = db.specIDs[classFile]
    if not perClass then
        perClass = {}
        db.specIDs[classFile] = perClass
    end
    perClass[specIndex] = specID
    return specID
end

local function CachedSpecID(classFile, specIndex)
    local db = Db()
    local perClass = db and db.specIDs[classFile]
    local specID = perClass and perClass[specIndex]
    if type(specID) ~= "number" or specID <= 0 then
        return nil
    end
    return specID
end

-- Every stored record, whatever shape the saved data is in. Callers that walk
-- templates must go through this rather than indexing the tables, because the
-- shape changed once already (one record per spec became a table of sets).
-- A stored record, as opposed to the table of sets a spec holds. The two can look
-- alike: a loadout named "Bars" gives the sets table a `bars` field whose value is
-- a record, which is exactly the shape a legacy single-record layout has. Records
-- always carry the capture stamp and a sets table never does, so the stamp is what
-- tells them apart.
local function IsRecord(value)
    return type(value) == "table"
        and type(value.capturedAt) == "number"
        and type(value.bars) == "table"
end

local function EachRecord(db, fn)
    for _, perClass in pairs(db.templates or {}) do
        for _, sets in pairs(perClass) do
            for key, record in pairs(sets or {}) do
                if IsRecord(record) then
                    fn(record, key)
                end
            end
        end
    end
end

-- Saved data from before sets existed holds one record per spec, directly under
-- the spec index. It is filed under the set its own stamp names — the loadout
-- that was live when it was captured, or "active" — so an upgrade keeps the
-- template instead of losing it to a shape change.
local function RepairSets()
    local db = Db()
    if not db then
        return
    end

    for _, perClass in pairs(db.templates) do
        for specIndex, value in pairs(perClass) do
            if IsRecord(value) then
                local key = SetKeyOf(value.loadout)
                value.setKey = key
                if type(value.loadout) == "table" and type(value.loadout.name) == "string" then
                    value.setName = value.setName or value.loadout.name
                end
                perClass[specIndex] = { [key] = value }
            elseif type(value) == "table" then
                for key, record in pairs(value) do
                    if IsRecord(record) then
                        record.setKey = record.setKey or key
                    end
                end
            end
        end
    end
end

-- Saved data written before the non-positive guard can hold a 0 in the cache or
-- in a record. Both mean "the client could not answer", so they are dropped once
-- at load: a stale 0 is otherwise served, copied into every new capture, and
-- printed as a real spec ID.
local function RepairSpecIDs()
    local db = Db()
    if not db then
        return
    end

    for _, perClass in pairs(db.specIDs) do
        for specIndex, specID in pairs(perClass) do
            if type(specID) ~= "number" or specID <= 0 then
                perClass[specIndex] = nil
            end
        end
    end

    EachRecord(db, function(record)
        if type(record.specID) ~= "number" or record.specID <= 0 then
            record.specID = nil
        end
    end)
end

-- The sets stored for one class and spec, with their keys sorted: a table of
-- sets is not ordered, and a list the player reads must be.
local function StoredSets(db, classFile, specIndex)
    local perClass = db and db.templates[classFile]
    local sets = perClass and perClass[specIndex]
    if type(sets) ~= "table" then
        return nil
    end

    local keys = {}
    for key, record in pairs(sets) do
        if type(record) == "table" and type(record.bars) == "table" then
            keys[#keys + 1] = key
        end
    end
    if #keys == 0 then
        return nil
    end
    table.sort(keys)
    return sets, keys
end

local function SetList(sets, keys)
    local parts = {}
    for _, key in ipairs(keys) do
        parts[#parts + 1] = DescribeSet(sets[key], key)
    end
    return table.concat(parts, ", ")
end

-- Which set a command means. An explicit name wins; otherwise the set named
-- after the loadout this character is running, because that is the one on
-- screen; a lone set needs no name. Two sets and no name is a refusal that lists
-- them, never a guess: writing one layout over another is the failure this
-- feature exists to avoid.
local function ResolveSet(db, classFile, specIndex, wanted)
    local sets, keys = StoredSets(db, classFile, specIndex)
    if not sets then
        return nil, ("no template for %s spec %s; /mq sync show lists what exists"):format(
            classFile, Describe(specIndex))
    end

    if type(wanted) == "string" and wanted ~= "" then
        local key = wanted:lower()
        if sets[key] then
            return sets[key], nil, key
        end
        for _, candidate in ipairs(keys) do
            if DescribeSet(sets[candidate], candidate):lower() == key then
                return sets[candidate], nil, candidate
            end
        end
        return nil, ("no set \"%s\" for %s spec %s; stored: %s"):format(
            wanted, classFile, Describe(specIndex), SetList(sets, keys))
    end

    local liveKey = SetKeyOf(ActiveLoadout())
    if sets[liveKey] then
        return sets[liveKey], nil, liveKey
    end
    if #keys == 1 then
        return sets[keys[1]], nil, keys[1]
    end
    return nil, ("%d sets for %s spec %s; name one in the command (%s)"):format(
        #keys, classFile, Describe(specIndex), SetList(sets, keys))
end

--------------------------------------------------------------------------
-- Action bars
--------------------------------------------------------------------------

-- The client's bars are **not** consecutive slot ranges. Each bar frame carries
-- its own action page and a button's slot is
--     (page - 1) * NUM_ACTIONBAR_BUTTONS + button
-- (`SecureActionButtonMixin:CalculateAction`, Blizzard_FrameXML/SecureTemplates.lua),
-- and `MultiActionBars.xml` gives the frames these pages:
--
--   MultiBarBottomLeft  6  -> slots  61- 72   Edit Mode "Action Bar 2"
--   MultiBarBottomRight 5  -> slots  49- 60   Edit Mode "Action Bar 3"
--   MultiBarLeft        4  -> slots  37- 48   Edit Mode "Action Bar 4"
--   MultiBarRight       3  -> slots  25- 36   Edit Mode "Action Bar 5"
--   MultiBar5/6/7      13/14/15 -> 145+       Edit Mode "Action Bar 6-8"
--
-- The first three rows a player sees are therefore slots 1-12, 61-72 and 49-60.
-- Reading them as 1-36 is how the first live test "synced" two bars nobody can
-- see, so the bars are named here and the set is configurable rather than
-- derived from arithmetic.
-- Bars past the third are where character-specific things live - consumables and
-- flasks (level- and stock-dependent), hearthstones, profession tools, quest
-- items - so the default covers the three combat rows and no more.
local BARS = {
    { name = "Action Bar 1", page = 1 },   -- ActionButton (the main bar)
    { name = "Action Bar 2", page = 6 },   -- MultiBarBottomLeft
    { name = "Action Bar 3", page = 5 },   -- MultiBarBottomRight
    { name = "Action Bar 4", page = 4 },   -- MultiBarLeft
    { name = "Action Bar 5", page = 3 },   -- MultiBarRight
    { name = "Action Bar 6", page = 13 },  -- MultiBar5
    { name = "Action Bar 7", page = 14 },  -- MultiBar6
    { name = "Action Bar 8", page = 15 },  -- MultiBar7
}

-- The three rows most players fight with. Stored as pages, so a record keeps
-- meaning even if the list above is ever reordered.
local DEFAULT_BAR_PAGES = { 1, 6, 5 }

local function PerBar()
    return tonumber(NUM_ACTIONBAR_BUTTONS) or 12
end

local function BarByPage(page)
    for _, bar in ipairs(BARS) do
        if bar.page == page then
            return bar
        end
    end
    return nil
end

-- Configured bar pages, in the order they are listed for the player. A stored
-- set is validated on read: junk is dropped rather than trusted. Any positive
-- page is allowed, not only the named bars - the main bar has pages of its own
-- (a druid's forms, a rogue's stealth), and a player who wants one synced should
-- not be stopped by a name table.
local function SyncedPages()
    local db = Db()
    local stored = db and db.bars
    local pages, seen = {}, {}

    if type(stored) == "table" then
        for _, page in ipairs(stored) do
            local valid = type(page) == "number" and page >= 1 and page == math.floor(page)
            if valid and not seen[page] then
                seen[page] = true
                pages[#pages + 1] = page
            end
        end
    end

    if #pages == 0 then
        for _, page in ipairs(DEFAULT_BAR_PAGES) do
            pages[#pages + 1] = page
        end
    end
    return pages
end

local function BarLabel(page)
    local bar = BarByPage(page)
    return bar and bar.name or ("page %d"):format(page)
end

-- Every synced slot, ascending, so a plan and a capture walk the same list.
local function SyncedSlotList()
    local perBar = PerBar()
    local slots = {}

    for _, page in ipairs(SyncedPages()) do
        local first = (page - 1) * perBar + 1
        for slot = first, first + perBar - 1 do
            slots[#slots + 1] = slot
        end
    end

    table.sort(slots)
    return slots
end

local function SamePages(left, right)
    if type(left) ~= "table" or type(right) ~= "table" or #left ~= #right then
        return false
    end
    for index, page in ipairs(left) do
        if right[index] ~= page then
            return false
        end
    end
    return true
end

local function CopyPages(pages)
    local copy = {}
    for index, page in ipairs(pages) do
        copy[index] = page
    end
    return copy
end

-- Records captured before the bar set was stamped covered slots 1-36, which the
-- old code took for "the first three bars". Keeping that as the legacy answer is
-- what lets an old record be refused instead of planned against new slots it says
-- nothing about.
local LEGACY_PAGES = { 1, 2, 3 }

local function RecordPages(record)
    if record and type(record.pages) == "table" and #record.pages > 0 then
        return record.pages
    end
    return LEGACY_PAGES
end

local function PageList(pages)
    local names = {}
    for _, page in ipairs(pages) do
        names[#names + 1] = BarLabel(page)
    end
    return table.concat(names, ", ")
end

-- nil when a record can be planned against the bars configured now, otherwise the
-- sentence that says why not. Slots the record never looked at read as "the
-- template leaves this empty" and would be cleared, so this is a refusal and not
-- a warning.
local function PagesMismatch(record)
    local have = RecordPages(record)
    local want = SyncedPages()
    if SamePages(have, want) then
        return nil
    end
    return ("the template was captured over %s but this character syncs %s; capture it again"):format(
        PageList(have), PageList(want))
end

-- A loadout with its own bars makes the live slots that loadout's set, not the
-- spec's. Writing a shared-bar template into a private-bar loadout (or the other
-- way round) puts the right abilities into the wrong set, where the next loadout
-- switch hides them again. Unknown on either side is not a mismatch: the client
-- may simply not answer, and refusing then would block every apply on a build
-- that predates the flag.
local function LoadoutMismatch(record)
    local stored = type(record) == "table" and record.loadout or nil
    local storedSet = BarSetID(stored)
    if not storedSet then
        -- Records written before the stamp existed carry no bar-set claim. They
        -- were all captured on whatever bars the character had, so refusing them
        -- would break working setups on upgrade; they stay permissive.
        return nil
    end

    local live = ActiveLoadout()
    local liveSet = BarSetID(live)
    if not liveSet or liveSet == storedSet then
        return nil
    end

    return (("the template was captured on %s, which uses the %s bars, but this character is on %s, which uses the %s bars; activate the same loadout on both (or the spec's own set) and try again"):format(
        DescribeLoadout(stored), DescribeBarSet(storedSet),
        DescribeLoadout(live), DescribeBarSet(liveSet)))
end

-- Two different questions: IsSpellKnownOrInSpellBook asks about the spellbook,
-- IsSpellKnown also covers abilities the client grants without listing them
-- ("temporarily-granted abilities", per its own documentation). A slot holding
-- a granted ability is placeable on this character even though the spellbook
-- check rejects it, so both answers are needed.
local function SpellKnowledge(spellID)
    if type(spellID) ~= "number" or Util.IsSecret(spellID) then
        return nil
    end

    local bookOk, inBook = Call(C_SpellBook and C_SpellBook.IsSpellKnownOrInSpellBook, spellID)
    local knownOk, known = Call(C_SpellBook and C_SpellBook.IsSpellKnown, spellID)

    if bookOk and not Util.IsSecret(inBook) and inBook == true then
        return "book"
    end
    if knownOk and not Util.IsSecret(known) and known == true then
        return "granted"
    end
    if bookOk or knownOk then
        return "unknown"
    end
    return nil
end

-- 12.x reports some spells as macro actions: type "macro", the *spell* ID in
-- `id`, and subType "spell" (Blizzard's own ActionButton.lua compares exactly
-- that pair). Such an action is a spell for every purpose here: it is picked up
-- from the spellbook, it has no macro body to compare, and a macro index can
-- never be a spell ID. Reading it as a macro would try PickupMacro(121536) and
-- never match the slot it came from, so it is normalised at every read.
local function NormalizeAction(actionType, id, subType)
    if actionType == "macro" and subType == "spell" then
        return "spell", id, subType
    end
    return actionType, id, subType
end

-- Same rule for an action already read into a table, including records captured
-- before this was known.
local function Normalized(action)
    if not action then
        return nil
    end
    if action.type == "macro" and action.subType == "spell" then
        return { type = "spell", id = action.id, subType = action.subType, role = action.role }
    end
    return action
end

-- Returns the slots that hold an action, plus counts. A secret slot is
-- reported instead of stored: a partial template is worse than none.
local function SweepBars()
    local list = SyncedSlotList()
    local slots = {}
    local stats = {
        total = #list, filled = 0, secret = 0, spells = 0,
        known = 0, granted = 0, unknown = 0, unreadable = 0, interrupts = 0, skipped = {},
    }

    for _, slot in ipairs(list) do
        local ok, actionType, id, subType = Call(GetActionInfo, slot)
        -- Secrets are checked before any comparison, the nil check included.
        if ok and (Util.IsSecret(actionType) or Util.IsSecret(id) or Util.IsSecret(subType)) then
            stats.secret = stats.secret + 1
        elseif ok and actionType ~= nil then
            actionType, id, subType = NormalizeAction(actionType, id, subType)
            slots[slot] = { type = actionType, id = id, subType = subType }
            stats.filled = stats.filled + 1

            if actionType == "spell" then
                stats.spells = stats.spells + 1
                local knowledge = SpellKnowledge(id)
                if knowledge == "book" then
                    stats.known = stats.known + 1
                elseif knowledge == "granted" then
                    stats.known = stats.known + 1
                    stats.granted = stats.granted + 1
                elseif knowledge == "unknown" then
                    stats.unknown = stats.unknown + 1
                    if #stats.skipped < 8 then
                        stats.skipped[#stats.skipped + 1] = { slot = slot, id = id }
                    end
                else
                    stats.unreadable = stats.unreadable + 1
                end

                -- The client answers this per slot, so an interrupt needs no table
                -- of our own and no guess from cooldown length.
                local interruptOk, isInterrupt = Call(
                    C_ActionBar and C_ActionBar.IsInterruptAction, slot)
                if interruptOk and not Util.IsSecret(isInterrupt) and isInterrupt == true then
                    slots[slot].role = "interrupt"
                    stats.interrupts = stats.interrupts + 1
                end
            end
        end
    end

    return slots, stats
end

-- A short fingerprint of the whole bar, so `show` can prove that a capture
-- noticed a change. Slot count alone cannot: moving one ability leaves it at
-- 55. Plain modular arithmetic keeps it exact in Lua 5.1 (no bit library).
local TYPE_CODES = { spell = 1, macro = 2, item = 3, summon = 4, mount = 5 }

local function Signature(bars)
    local hash = 7

    -- Only the synced slots: a consumable moved on another bar is not a template
    -- change and must not look like one.
    for _, slot in ipairs(SyncedSlotList()) do
        local action = bars[slot]
        if action then
            local id = type(action.id) == "number" and action.id or 0
            local code = TYPE_CODES[action.type] or 9
            hash = (hash * 31 + slot * 17 + id * 3 + code) % 2147483647
        end
    end

    return ("%08x"):format(hash)
end

--------------------------------------------------------------------------
-- Macros
--------------------------------------------------------------------------

-- name, texture, body. The client adds no "is character" flag, so the index
-- itself says which pool it belongs to.
local function ReadMacro(index)
    local ok, name, icon, body = Call(GetMacroInfo, index)
    -- Secrets before the nil comparison: that comparison is a comparison too.
    if not ok or Util.IsSecret(name) or Util.IsSecret(icon) or Util.IsSecret(body)
        or name == nil then
        return nil
    end

    return { index = index, name = name, icon = icon, body = body or "" }
end

-- Only macros the template's own bars reference. Copying every macro on the
-- character would drag unrelated account macros onto every alt of the class.
local function CaptureMacros(bars)
    local macros, seen = {}, {}

    for _, action in pairs(bars) do
        if action.type == "macro" and type(action.id) == "number" and not seen[action.id] then
            seen[action.id] = true
            local macro = ReadMacro(action.id)
            if macro then
                macros[#macros + 1] = macro
            end
        end
    end

    table.sort(macros, function(a, b)
        return a.index < b.index
    end)
    return macros
end

local function MacroCaps()
    local constants = type(Constants) == "table" and Constants.MacroConsts
    local account = (type(constants) == "table" and constants.MAX_ACCOUNT_MACROS) or MAX_ACCOUNT_MACROS
    local character = (type(constants) == "table" and constants.MAX_CHARACTER_MACROS) or MAX_CHARACTER_MACROS
    return account, character
end

--------------------------------------------------------------------------
-- Talents
--------------------------------------------------------------------------

-- The stored form is the import string, not a Blizzard loadout name: a
-- character can have an active config and zero saved loadouts, and the alt
-- that imports the template never had the loadout to begin with.
-- A config's talent tree as rows `C_ClassTalents.ImportLoadout` can be fed.
--
-- The import string alone is not enough to write talents on another character:
-- `ImportLoadout(configID, entries, name, importString)` takes decoded entries,
-- and Blizzard's decoder lives in Blizzard_PlayerSpells, which an addon does not
-- get to use. What it decodes to is known, though, because the client's own
-- export writes the same numbers into the string
-- (Blizzard_ClassTalentImportExport.lua:WriteLoadoutContent):
--
--     selected  = ranksPurchased > 0 or the node has a granted rank
--     granted   = activeRank - ranksPurchased > 0   (the rank nobody paid for)
--     purchased = ranksPurchased                    (an absolute count)
--
-- and a selection node's choice is `activeEntry.entryID`. The rows are stored as
-- they are read, one per node: a tiered node's ranks have to be split across its
-- entries, and that split needs each entry's size, which is read on the character
-- doing the importing (see ImportEntries).
--
-- nil means "the client would not say", never "no talents": a record without
-- rows can still be diffed and applied, it just cannot be imported elsewhere.
local function TalentNodes(configID)
    local ok, info = Call(C_Traits and C_Traits.GetConfigInfo, configID)
    if not ok or type(info) ~= "table" or type(info.treeIDs) ~= "table" then
        return nil
    end

    local nodeTypes = Enum and Enum.TraitNodeType
    local rows = {}

    for _, treeID in ipairs(info.treeIDs) do
        local treeOk, nodeIDs = Call(C_Traits and C_Traits.GetTreeNodes, treeID)
        if treeOk and type(nodeIDs) == "table" then
            for _, nodeID in ipairs(nodeIDs) do
                local nodeOk, node = Call(C_Traits and C_Traits.GetNodeInfo, configID, nodeID)
                if nodeOk and type(node) == "table" and not Util.IsSecret(node.ranksPurchased) then
                    local purchased = tonumber(node.ranksPurchased)
                    local activeRank = Util.IsSecret(node.activeRank) and nil or tonumber(node.activeRank)
                    local granted = (activeRank and purchased and activeRank - purchased > 0) and 1 or 0

                    if granted == 1 or (purchased and purchased > 0) then
                        local entryID
                        if type(node.activeEntry) == "table"
                            and type(node.activeEntry.entryID) == "number" then
                            entryID = node.activeEntry.entryID
                        elseif type(node.entryIDs) == "table" then
                            entryID = node.entryIDs[1]
                        end
                        if entryID then
                            rows[#rows + 1] = {
                                nodeID = nodeID,
                                ranksGranted = granted,
                                ranksPurchased = granted == 1 and 0 or (purchased or 0),
                                selectionEntryID = entryID,
                                tiered = (nodeTypes and node.type == nodeTypes.Tiered) or false,
                            }
                        end
                    end
                end
            end
        end
    end

    if #rows == 0 then
        return nil
    end
    return rows
end

local function CaptureTalents(specIndex, specID)
    local activeOk, configID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    if not activeOk or configID == nil then
        return nil
    end

    local stringOk, importString = Call(C_Traits and C_Traits.GenerateImportString, configID)
    if not stringOk or Util.IsSecret(importString)
        or type(importString) ~= "string" or importString == "" then
        return nil
    end

    local versionOk, version = Call(C_Traits and C_Traits.GetLoadoutSerializationVersion)

    return {
        importString = importString,
        serializationVersion = versionOk and version or nil,
        configID = configID,
        specID = specID,
        specIndex = specIndex,
        -- The same layout as rows, for characters that cannot read the string
        -- back but can be handed the rows.
        nodes = TalentNodes(configID),
    }
end

-- The stored node rows as the entries `C_ClassTalents.ImportLoadout` takes, read
-- against a config of *this* character.
--
-- The rows are per node, the API wants per entry, and only a tiered node differs:
-- its ranks are spread over the node's entries in order until they run out, one
-- row per entry that got any (Blizzard's own
-- `CreateImportLoadoutEntryInfoFromTieredNode`). Each entry's size comes from the
-- client here, because it is tree data for the spec, not for the character the
-- rows were read on.
function Sync:ImportEntries(rows, configID)
    if type(rows) ~= "table" or #rows == 0 then
        return nil, "the set has no talent rows"
    end

    local entries = {}
    for _, row in ipairs(rows) do
        if row.tiered then
            local nodeOk, node = Call(C_Traits and C_Traits.GetNodeInfo, configID, row.nodeID)
            local entryIDs = nodeOk and type(node) == "table" and node.entryIDs or nil
            if type(entryIDs) ~= "table" or #entryIDs == 0 then
                return nil, ("this character cannot read the entries of talent node %s"):format(
                    Describe(row.nodeID))
            end

            local remaining = row.ranksPurchased or 0
            for index, entryID in ipairs(entryIDs) do
                local entryOk, entry = Call(C_Traits and C_Traits.GetEntryInfo, configID, entryID)
                local maxRanks
                if entryOk and type(entry) == "table" and not Util.IsSecret(entry.maxRanks) then
                    maxRanks = tonumber(entry.maxRanks)
                end
                if maxRanks and maxRanks > 0 then
                    local ranks = math.min(remaining, maxRanks)
                    local granted = (index == 1) and (row.ranksGranted or 0) or 0
                    if ranks > 0 or granted > 0 then
                        entries[#entries + 1] = {
                            nodeID = row.nodeID,
                            ranksGranted = granted,
                            ranksPurchased = ranks,
                            selectionEntryID = entryID,
                        }
                    end
                    remaining = remaining - ranks
                end
            end
        else
            entries[#entries + 1] = {
                nodeID = row.nodeID,
                ranksGranted = row.ranksGranted or 0,
                ranksPurchased = row.ranksPurchased or 0,
                selectionEntryID = row.selectionEntryID,
            }
        end
    end

    if #entries == 0 then
        return nil, "the stored talent rows came out empty"
    end
    return entries
end

--------------------------------------------------------------------------
-- Capture
--------------------------------------------------------------------------

local function BarsEqual(left, right)
    for slot, action in pairs(left or {}) do
        local other = right and right[slot]
        if not other or other.type ~= action.type or other.id ~= action.id then
            return false
        end
    end
    for slot in pairs(right or {}) do
        if not (left and left[slot]) then
            return false
        end
    end
    return true
end

local function MacrosEqual(left, right)
    if #(left or {}) ~= #(right or {}) then
        return false
    end
    for index, macro in ipairs(left or {}) do
        local other = right[index]
        if not other or other.name ~= macro.name or other.body ~= macro.body then
            return false
        end
    end
    return true
end

local function SameContent(left, right)
    if not SamePages(left.pages, right.pages) then
        return false
    end
    if not BarsEqual(left.bars, right.bars) or not MacrosEqual(left.macros, right.macros) then
        return false
    end
    local leftString = left.talents and left.talents.importString
    local rightString = right.talents and right.talents.importString
    return leftString == rightString
end

-- The other sets of this spec that hold exactly this layout — same pages, same
-- slots, same macros, same talents — split by whether their stamp already named a
-- saved loadout.
--
-- One layout can end up stored twice: a capture taken when the addon could not
-- name the loadout (stamped `savedLoadout` nil or false, keyed after the spec's
-- own config) and one taken when it could. Reading the stamp of the *stored*
-- record is the only way to tell, because a capture running at logout cannot ask
-- the client. Same layout is a strict comparison on purpose: two loadouts can
-- hold identical bars and different talents, and those are two sets.
--
-- Two *named* loadouts can still hold the same layout (saving a loadout copies
-- the live talents), which is why an ambiguous match is reported rather than used.
local function SameLayoutSets(sets, record, skipKey)
    local savedKeys, unnamedKeys = {}, {}
    for key, other in pairs(sets) do
        if key ~= skipKey and type(other) == "table" and SameContent(other, record) then
            local stamp = other.loadout
            if type(stamp) == "table" and stamp.savedLoadout == true then
                savedKeys[#savedKeys + 1] = key
            else
                unnamedKeys[#unnamedKeys + 1] = key
            end
        end
    end
    return savedKeys, unnamedKeys
end

-- Records the active spec. Returns the stored record plus "stored"/"unchanged",
-- or nil plus the reason it refused.
function Sync:Capture(source)
    local db = Db()
    if not db then
        return nil, "saved variables are not ready"
    end

    if InCombatLockdown and InCombatLockdown() then
        return nil, "cannot read bars in combat"
    end

    local pageProblem = MainBarPageBlocker()
    if pageProblem then
        return nil, "cannot read bars while " .. pageProblem
    end

    local barHoldingAddon = BarHoldingAddon()
    if barHoldingAddon then
        return nil, ("cannot read bars while %s is loaded; it keeps its own copy of them"):format(
            barHoldingAddon)
    end

    local classFile = ClassFile()
    local charKey = CharKey()
    local specIndex = CurrentSpec()
    if not classFile or not charKey or not specIndex then
        return nil, "cannot identify this character"
    end

    local bars, stats = SweepBars()
    if stats.secret > 0 then
        return nil, ("%d slot(s) came back secret"):format(stats.secret)
    end
    if stats.filled == 0 then
        return nil, "no bar slots read"
    end

    -- The spec can change while the bars are read; a record filed under the wrong
    -- spec would be applied to bars it never described.
    if CurrentSpec() ~= specIndex then
        return nil, "spec changed while capturing"
    end

    -- Logout answers 0 for the spec, so the remembered ID covers that case and
    -- a live read is remembered for the next logout.
    local liveSpecID = CurrentSpecID(specIndex)
    if liveSpecID then
        RememberSpecID(classFile, specIndex, liveSpecID)
    end
    local specID = liveSpecID or CachedSpecID(classFile, specIndex)

    -- The bar set is stamped into the record: a template captured over bars the
    -- addon is no longer syncing says nothing about the slots it now covers, and
    -- applying it would clear them. Comparing the stamp is what turns that into a
    -- refusal instead of a wiped bar.
    local loadout = ActiveLoadout()
    local setKey = SetKeyOf(loadout)
    local record = {
        capturedAt = time(),
        capturedBy = charKey,
        source = source or "manual",
        specIndex = specIndex,
        specID = specID,
        -- The set this record belongs to, and the loadout it was captured on.
        -- Neither is part of the layout comparison: renaming a loadout must not
        -- stack a revision, it must relabel the set.
        setKey = setKey,
        setName = (type(loadout) == "table" and type(loadout.name) == "string")
            and loadout.name or nil,
        loadout = loadout,
        pages = CopyPages(SyncedPages()),
        signature = Signature(bars),
        bars = bars,
        filled = stats.filled,
        macros = CaptureMacros(bars),
        talents = CaptureTalents(specIndex, specID),
    }

    local perClass = db.templates[classFile]
    if not perClass then
        perClass = {}
        db.templates[classFile] = perClass
    end
    local sets = perClass[specIndex]
    if not sets then
        sets = {}
        perClass[specIndex] = sets
    end

    -- A rename is not a new layout. The set key is the loadout's name, because
    -- that is what an alt can recognise and match against its own loadout, so a
    -- renamed loadout would otherwise look like a second set. The config ID is
    -- the identity, so a record that already describes this config moves over.
    if not sets[record.setKey] and type(loadout) == "table" and loadout.savedLoadout
        and type(loadout.configID) == "number" then
        -- Found first, moved after: adding or removing keys while walking a
        -- table with pairs() is undefined, and this table is the saved data.
        local oldKey
        for key, other in pairs(sets) do
            if type(other) == "table" and type(other.loadout) == "table"
                and other.loadout.configID == loadout.configID then
                oldKey = key
                break
            end
        end
        if oldKey then
            local other = sets[oldKey]
            sets[oldKey] = nil
            other.setKey = record.setKey
            sets[record.setKey] = other
        end
    end

    -- One set, one record. A capture that cannot name its loadout is filed under
    -- a set that already holds this exact layout, rather than inventing a second
    -- name for one layout; a capture that can name it drops the unnamed copy.
    local namedSaved = type(loadout) == "table" and loadout.savedLoadout == true
    local namedKeys, unnamedKeys = SameLayoutSets(sets, record, record.setKey)
    if not namedSaved then
        -- Exactly one other set holds this layout: file the capture there. Any
        -- more and the choice would be a guess between loadouts.
        if #namedKeys + #unnamedKeys == 1 then
            record.setKey = (#namedKeys == 1) and namedKeys[1] or unnamedKeys[1]
            if type(sets[record.setKey].setName) == "string" then
                record.setName = sets[record.setKey].setName
            end
        end
    else
        for _, key in ipairs(unnamedKeys) do
            sets[key] = nil
        end
    end

    local existing = sets[record.setKey]

    -- The set key is the loadout's name, so a name two loadouts share is a key two
    -- sets would share. Overwriting the one already stored would destroy another
    -- loadout's layout and leave this config filed under two names, so a capture
    -- that *claims* a name is refused and the player is told to rename one of them.
    --
    -- A capture that cannot name its loadout claims nothing. It was filed under a
    -- set that already holds its layout above, and the config ID it carries is the
    -- working config's — comparing that against the set's loadout ID would refuse
    -- every such join, which is the opposite of what the join is for.
    if namedSaved and existing and type(loadout.configID) == "number"
        and type(existing.loadout) == "table" and type(existing.loadout.configID) == "number"
        and existing.loadout.configID ~= loadout.configID then
        return nil, ("two loadouts are named %s (configs %d and %d); rename one in the talent UI so their sets stay apart"):format(
            DescribeSet(existing, record.setKey), existing.loadout.configID, loadout.configID)
    end

    if not record.specID and existing and type(existing.specID) == "number"
        and existing.specID > 0 then
        -- The live read is unavailable and the cache does not know this spec
        -- yet. Keeping the ID the stored record already has beats blanking it.
        record.specID = existing.specID
    end

    if existing and SameContent(existing, record) then
        -- Same layout: refresh the timestamp so "stale" means what it says,
        -- but keep the older revision for undo.
        --
        -- Derived fields are still refreshed: records written before the
        -- signature existed, or during a logout that could not name the spec,
        -- get repaired here instead of staying wrong until the next change.
        existing.capturedAt = record.capturedAt
        existing.capturedBy = record.capturedBy
        existing.source = record.source
        existing.signature = record.signature
        -- The bars compare equal on type and id, but the fresh read may carry
        -- metadata the stored copy does not yet have (a slot's role). Take it,
        -- so a template recorded before roles existed gains them on the next
        -- capture even when the player changed nothing.
        existing.bars = record.bars
        if type(record.specID) == "number" and record.specID > 0 then
            existing.specID = record.specID
        end
        -- A stamp that names the loadout is the one worth keeping: a refresh can
        -- come from a moment the client would not say (logout), and losing "this
        -- layout belongs to Raid" to "bar set unknown" would make the next apply
        -- refuse for no reason.
        local keepsStamp = type(existing.loadout) == "table" and existing.loadout.savedLoadout == true
            and (type(record.loadout) ~= "table" or record.loadout.savedLoadout ~= true)
        if record.loadout and not keepsStamp then
            existing.loadout = record.loadout
            -- Renaming a loadout relabels the set rather than creating one, so
            -- the display name follows the client's answer.
            existing.setName = record.setName
        end
        if record.talents then
            existing.talents = record.talents
        end
        return existing, "unchanged"
    end

    if existing then
        -- A whole record, not just the layout: anything that reads a record back
        -- (apply, undo, a future template-side restore) needs the pages, the spec
        -- and the loadout stamp too, and a revision without them would be refused
        -- or filed wrongly.
        record.previous = {
            capturedAt = existing.capturedAt,
            capturedBy = existing.capturedBy,
            source = existing.source,
            specIndex = existing.specIndex,
            specID = existing.specID,
            setKey = existing.setKey,
            setName = existing.setName,
            loadout = existing.loadout,
            pages = existing.pages,
            bars = existing.bars,
            filled = existing.filled,
            signature = existing.signature,
            macros = existing.macros,
            talents = existing.talents,
        }
        record.previous.previous = nil
    end

    sets[record.setKey] = record
    return record, "stored"
end

local function IsOwner(classFile)
    local db = Db()
    local charKey = CharKey()
    -- Both sides nil would otherwise compare equal: no owner, and a character the
    -- client will not name.
    return db ~= nil and charKey ~= nil and db.owners[classFile] == charKey
end

local function CaptureIfOwner(source)
    local classFile = ClassFile()
    if not classFile or not IsOwner(classFile) then
        return nil
    end
    return Sync:Capture(source)
end

-- The spec ID is readable while the world is up, and not during logout, so it
-- is remembered whenever it can be read. Keyed by specIndex, so every spec the
-- character has been in leaves its ID behind.
local function RememberCurrentSpec()
    local classFile = ClassFile()
    local specIndex = CurrentSpec()
    local specID = CurrentSpecID(specIndex)
    if classFile and specIndex and specID then
        RememberSpecID(classFile, specIndex, specID)
    end
end

-- A spec change or a loadout load is reported before the bars are swapped, so the
-- capture waits for the client to settle; Capture() still re-checks the spec it is
-- writing.
--
-- "Settle" is measured, not guessed: a fixed wait was too short. A loadout applied
-- live had its talent commit land about four seconds after the call, past the
-- two-second wait, and the sweep that read at two seconds read the layout it was
-- leaving. So the wait polls what a capture reads — the synced slots, the talents,
-- the spec and the loadout answers — and fires when two reads in a row agree. The
-- cap keeps a layout that genuinely does not change from waiting forever: two
-- loadouts can hold identical bars, and then only the talents differ.
local SETTLE_POLL = 0.5
local SETTLE_MAX_POLLS = 20

-- One string standing for everything a capture would file, so two reads can be
-- compared. `Describe` is the secret-safe formatter, so a combat read compares as
-- "secret" rather than raising.
local function ReadStamp()
    local bars = SweepBars()
    local activeOk, configID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    local stringOk, importString = Call(C_Traits and C_Traits.GenerateImportString, configID)
    local selectedOk, selectedID = Call(
        C_ClassTalents and C_ClassTalents.GetLastSelectedSavedConfigID, CurrentSpecID())

    return table.concat({
        Describe(CurrentSpec()),
        Describe(Signature(bars)),
        Describe(activeOk and configID or nil),
        Describe(stringOk and importString or nil),
        Describe(selectedOk and selectedID or nil),
    }, "|")
end

-- A loadout switch announces itself twice (PLAYER_TALENT_UPDATE and
-- TRAIT_CONFIG_UPDATED) and a spec change can arrive with it, so one wait is
-- enough: it polls the live state, which is whatever the client settled on.
local capturePending = false

local function WaitThenCapture(source)
    -- Nothing to wait for on a character that does not own a template.
    if not IsOwner(ClassFile()) or capturePending then
        return
    end
    if type(C_Timer) ~= "table" or type(C_Timer.After) ~= "function" then
        return
    end

    capturePending = true
    local previous
    local polls = 0

    local function tick()
        polls = polls + 1
        local stamp = ReadStamp()
        if previous == stamp or polls >= SETTLE_MAX_POLLS then
            capturePending = false
            RememberCurrentSpec()
            CaptureIfOwner(source)
            return
        end

        previous = stamp
        Arm(SETTLE_POLL, tick)
    end

    Arm(SETTLE_POLL, tick)
end

local function ScheduleSpecCapture()
    WaitThenCapture("spec-change")
end

-- Loading a loadout on the template character is what fills a set: the capture
-- is filed under the loadout's name, which is how a second layout becomes
-- something an alt can pick instead of overwriting the only one stored.
local function ScheduleLoadoutCapture()
    WaitThenCapture("loadout-change")
end

--------------------------------------------------------------------------
-- Probe (phase 0)
--
-- Read-only report of what the client will reveal. Kept because the answers it
-- gives (secret values, spec/loadout availability, macro index base) are what
-- every later decision rests on, and they can change with a client patch.
--------------------------------------------------------------------------

local function ProbeBars()
    local pages = SyncedPages()
    local names = {}
    for _, page in ipairs(pages) do
        names[#names + 1] = BarLabel(page)
    end

    ns:Print(("  bars: syncing %d slot(s) across %s, %d buttons per bar"):format(
        #SyncedSlotList(), table.concat(names, ", "), PerBar()))
    ns:Print("  bar api: " .. table.concat({
        Report("GetActionInfo", type(GetActionInfo) == "function"),
        Report("C_ActionBar.GetSpell", Exists(C_ActionBar, "GetSpell")),
        Report("C_ActionBar.HasAction", Exists(C_ActionBar, "HasAction")),
        Report("C_ActionBar.PutActionInSlot", Exists(C_ActionBar, "PutActionInSlot")),
        Report("PlaceAction", type(PlaceAction) == "function"),
        Report("PickupAction", type(PickupAction) == "function"),
        Report("GetCursorInfo", type(GetCursorInfo) == "function"),
        Report("CreateMacro", type(CreateMacro) == "function"),
        Report("EditMacro", type(EditMacro) == "function"),
        Report("C_Spell.PickupSpell", Exists(C_Spell, "PickupSpell")),
        Report("PickupMacro", type(PickupMacro) == "function"),
        Report("C_Item.PickupItem", Exists(C_Item, "PickupItem")),
    }, ", "))

    local slots, stats = SweepBars()
    ns:Print(("  slots: %d of %d filled, %d unreadable (secret)"):format(
        stats.filled, stats.total, stats.secret))
    -- "Granted" means the client says the character has the ability without
    -- listing it in the spellbook; an import must not treat those as missing.
    ns:Print(("  spell slots: %d known (%d granted outside the spellbook), %d rejected, %d unreadable"):format(
        stats.known, stats.granted, stats.unknown, stats.unreadable))

    -- Interrupts are recognised per slot by the client, so one line suffices to
    -- confirm the classification is readable at all.
    local interruptSlots = {}
    for slot, action in pairs(slots) do
        if action.role == "interrupt" then
            interruptSlots[#interruptSlots + 1] = slot
        end
    end
    table.sort(interruptSlots)
    ns:Print(("  interrupt: %s"):format(
        #interruptSlots > 0 and table.concat(interruptSlots, ", ") or "none seen"))

    -- The knowledge check is the filter an import depends on, so a slot it
    -- rejects has to be named, with both answers, before it is trusted.
    for _, skipped in ipairs(stats.skipped) do
        local baseOk, baseID = Call(C_SpellBook and C_SpellBook.FindBaseSpellByID, skipped.id)
        local bookOk, inBook = Call(C_SpellBook and C_SpellBook.IsSpellKnownOrInSpellBook, skipped.id)
        local knownOk, known = Call(C_SpellBook and C_SpellBook.IsSpellKnown, skipped.id)
        ns:Print(("    slot %2d: spell %s rejected (base %s, inBook %s, known %s)"):format(
            skipped.slot, Describe(skipped.id), baseOk and Describe(baseID) or "?",
            bookOk and Describe(inBook) or "?", knownOk and Describe(known) or "?"))
    end

    local shown = 0
    -- The synced slot list, not 1..total: with the default bar set the synced slots
    -- are 1-12, 61-72 and 49-60, and a preview numbered 1-36 would point at bars
    -- nobody is looking at.
    for _, slot in ipairs(SyncedSlotList()) do
        local action = slots[slot]
        if action and shown < 6 then
            shown = shown + 1
            local detail = Describe(action.type) .. " " .. Describe(action.id)
            if action.subType ~= nil then
                detail = detail .. " " .. Describe(action.subType)
            end
            ns:Print(("    slot %2d: %s"):format(slot, detail))
        end
    end

    if stats.secret > 0 then
        return "bars unreadable: client returns secret values"
    elseif stats.filled == 0 then
        return "bars readable but empty on this character"
    end
    return "bars readable"
end

local function ProbeMacros()
    local ok, account, character = Call(GetNumMacros)
    if not ok then
        ns:Print("  macros: GetNumMacros is missing")
        return
    end

    local accountCap, characterCap = MacroCaps()
    ns:Print(("  macros: %s account, %s character (cap %s / %s)"):format(
        Describe(account), Describe(character), Describe(accountCap), Describe(characterCap)))

    local count = math.min(tonumber(account) or 0, 3)
    for index = 1, count do
        local macro = ReadMacro(index)
        if not macro then
            ns:Print(("    %d: unreadable"):format(index))
        else
            ns:Print(("    %d: %s body %d chars"):format(index, macro.name, #macro.body))
        end
    end

    -- Character macros live past the account cap; the first index is what an
    -- import has to write to, so it is worth confirming on the live client.
    if tonumber(character) and tonumber(character) > 0 then
        local base = tonumber(accountCap) or 120
        for index = base + 1, base + 2 do
            local macro = ReadMacro(index)
            if macro then
                ns:Print(("    %d (character): %s body %d chars"):format(
                    index, macro.name, #macro.body))
            end
        end
    end
end

-- Blizzard's own classification of a spec's abilities, used by the Cooldown
-- Manager. If it is readable from addon code it replaces every table we would
-- otherwise copy: the reader is per spec, live, and updated with the client.
-- Reading it at capture time is what makes cross-class alignment possible
-- without logging in as the other class.
local CATEGORY_NAMES = {
    "Essential", "Utility", "TrackedBuff", "TrackedBar", "GroupBuff",
    "SpecAgnosticEssential", "SpecAgnosticTracked",
}

local function SpellLabel(spellID)
    local info = C_Spell and C_Spell.GetSpellInfo and select(2, Call(C_Spell.GetSpellInfo, spellID))
    local name = type(info) == "table" and info.name or nil
    if Util.IsSecret(name) or name == nil then
        return ("#%s"):format(Describe(spellID))
    end
    return ("%s (%s)"):format(name, Describe(spellID))
end

local function ProbeRoles()
    local enum = type(Enum) == "table" and Enum.CooldownViewerCategory
    if type(C_CooldownViewer) ~= "table" or type(enum) ~= "table" then
        ns:Print("  roles: C_CooldownViewer or its category enum is missing")
        return
    end

    for _, categoryName in ipairs(CATEGORY_NAMES) do
        local category = enum[categoryName]
        if category ~= nil then
            local ok, cooldownIDs = Call(C_CooldownViewer.GetCooldownViewerCategorySet, category, false)
            if not ok or Util.IsSecret(cooldownIDs) or type(cooldownIDs) ~= "table" then
                ns:Print(("  roles: %s unreadable"):format(categoryName))
            else
                local labels = {}
                for index, cooldownID in ipairs(cooldownIDs) do
                    local infoOk, info = Call(C_CooldownViewer.GetCooldownViewerCooldownInfo, cooldownID)
                    local spellID = infoOk and type(info) == "table" and info.spellID or nil
                    if index <= 6 and spellID then
                        labels[#labels + 1] = SpellLabel(spellID)
                    end
                end
                ns:Print(("  roles: %s has %d entr%s%s"):format(
                    categoryName, #cooldownIDs, #cooldownIDs == 1 and "y" or "ies",
                    #labels > 0 and (": " .. table.concat(labels, ", ")) or ""))
            end
        end
    end
end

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

    local specIndex = CurrentSpec()
    local specID = SpecInfo(specIndex)

    local activeOk, activeConfigID = Call(C_ClassTalents.GetActiveConfigID)
    local listOk, configIDs = Call(C_ClassTalents.GetConfigIDsBySpecID, specID)
    ns:Print(("  talents: spec %s (ID %s), active config %s, %s saved"):format(
        Describe(specIndex), Describe(specID),
        activeOk and Describe(activeConfigID) or "unknown",
        Describe(listOk and configIDs and #configIDs or nil)))

    local talents = CaptureTalents()
    if talents then
        -- The rows are what an import needs; the string alone is not enough, so
        -- both are reported. `GetTreeNodes`/`GetNodeInfo` are what a client can
        -- stop answering, and that would only show up here.
        ns:Print(("  talents: import string %d chars, %s node row(s)"):format(
            #talents.importString,
            type(talents.nodes) == "table" and #talents.nodes or "no readable"))
    else
        ns:Print("  talents: no readable import string")
    end

    local versionOk, version = Call(C_Traits and C_Traits.GetLoadoutSerializationVersion)
    ns:Print(("  talents: decoder ExportUtil=%s ImportDataStreamMixin=%s serialization=%s"):format(
        type(ExportUtil), type(ImportDataStreamMixin), versionOk and Describe(version) or "unknown"))
    ns:Print(("  talents: Blizzard_PlayerSpells loaded=%s"):format(
        Describe(select(2, Call(C_AddOns and C_AddOns.IsAddOnLoaded, "Blizzard_PlayerSpells")))))
end

function Sync:Probe()
    local specIndex = CurrentSpec()
    local specID, specName = SpecInfo(specIndex)

    ns:Print(("alt sync probe (%s %s, level %s, %s)"):format(
        Describe(CharKey() or "unknown"), Describe(ClassFile()), Describe(UnitLevel("player")),
        specName and ("%s %s"):format(specName, Describe(specID))
            or ("spec " .. Describe(specIndex))))

    ns:Print(("  state: combat=%s vehicle=%s cursor=%s"):format(
        Describe(InCombatLockdown and InCombatLockdown() or false),
        Describe(UnitHasVehicleUI and UnitHasVehicleUI("player") or false),
        Describe(select(2, Call(C_Cursor and C_Cursor.GetCursorItem)) ~= nil)))

    local verdict = ProbeBars()
    ProbeMacros()
    ProbeTalents()
    ProbeRoles()

    ns:Print("  verdict: " .. verdict)
end

--------------------------------------------------------------------------
-- Planning
--
-- Bars 1-3 carry combat muscle memory, so the *position* is the product: an
-- ability must land on the same button on every alt. That rules out compacting
-- or shifting slots to fill gaps. A slot the template leaves empty is an
-- instruction to clear the target's slot, and an ability that cannot be placed
-- leaves a hole instead of dragging its neighbours left.
--
-- The plan is pure - template in, current bars in, ordered operations out - so
-- the invariant can be tested without touching a bar.
--------------------------------------------------------------------------

-- The same macro is the same macro even when its index differs between
-- characters: account macros and character macros live in different ranges.
local function SameMacro(leftIndex, rightIndex)
    if leftIndex == rightIndex then
        return true
    end

    local left = ReadMacro(leftIndex)
    local right = ReadMacro(rightIndex)
    if not left or not right then
        return false
    end
    return left.name == right.name and left.body == right.body
end

function Sync:PlanBars(templateBars, currentBars)
    local ops = {}

    for _, slot in ipairs(SyncedSlotList()) do
        local want = Normalized(templateBars and templateBars[slot])
        local have = Normalized(currentBars and currentBars[slot])

        if want and have and want.type == have.type then
            local same = want.id == have.id
            if want.type == "macro" then
                -- Indices are per character; compare what the macro actually does.
                same = SameMacro(want.id, have.id)
            end
            if not same then
                ops[#ops + 1] = { slot = slot, op = "place", want = want, have = have }
            end
        elseif want then
            ops[#ops + 1] = { slot = slot, op = "place", want = want, have = have }
        elseif have then
            ops[#ops + 1] = { slot = slot, op = "clear", have = have }
        end
    end

    return ops
end

function Sync:CountOps(ops)
    local place, clear = 0, 0
    for _, entry in ipairs(ops) do
        if entry.op == "place" then
            place = place + 1
        else
            clear = clear + 1
        end
    end
    return place, clear
end

local function DescribeAction(action)
    if not action then
        return "empty"
    end

    local detail = ("%s %s"):format(Describe(action.type), Describe(action.id))
    if action.type == "macro" then
        local macro = ReadMacro(action.id)
        if macro then
            detail = detail .. (" (%s)"):format(macro.name)
        end
    end
    return detail
end

--------------------------------------------------------------------------
-- Writing
--------------------------------------------------------------------------

-- Apply is the only code here that changes the character, so it fails in one
-- piece: every reason to refuse is checked before the first write. The client
-- allows a bar write only out of combat, out of a vehicle and with an empty
-- cursor, and a refused call raises instead of returning nil, so the writes go
-- through Call() and each placement is read back before it is reported as done.
--
-- Macros are the one write that cannot be undone by a bar write: a created
-- macro stays in the pool. That is why an existing macro with the same name and
-- body is reused rather than recreated, and why the pools are checked for room
-- before anything is written at all.

local function CanWrite()
    -- Every answer is checked for secrecy before it is compared, truthiness
    -- included, and an answer the client will not give is a refusal rather than
    -- an assumption that the way is clear.
    local combatOk, inCombat = Call(InCombatLockdown)
    if combatOk and Util.IsSecret(inCombat) then
        return false, "the client would not say whether this character is in combat"
    end
    if combatOk and inCombat then
        return false, "in combat"
    end

    local vehicleOk, hasVehicle = Call(UnitHasVehicleUI, "player")
    if vehicleOk and Util.IsSecret(hasVehicle) then
        return false, "the client would not say whether this character is in a vehicle"
    end
    if vehicleOk and hasVehicle then
        return false, "in a vehicle"
    end

    local pageProblem = MainBarPageBlocker()
    if pageProblem then
        return false, pageProblem
    end

    local barHoldingAddon = BarHoldingAddon()
    if barHoldingAddon then
        return false, ("%s is loaded and keeps its own copy of the bars"):format(barHoldingAddon)
    end

    local ok, cursorType = Call(GetCursorInfo)
    if ok and not Util.IsSecret(cursorType) and cursorType ~= nil then
        return false, "something is on the cursor; drop it first"
    end
    return true
end

local function MacroCounts()
    local ok, account, character = Call(GetNumMacros)
    if not ok then
        return 0, 0
    end
    return tonumber(account) or 0, tonumber(character) or 0
end

-- Caps are read from Constants.MacroConsts by MacroCaps(), which answers nil on
-- a client that moved them; the addon ships for 12.1.7, whose values are these.
local function MacroCapsList()
    local account, character = MacroCaps()
    return tonumber(account) or 120, tonumber(character) or 30
end

-- Account macros are 1..accountCap, character macros the block above them. A
-- template's index is not reusable here: the pools filled up differently on
-- every character, so only the shape of the pools says where they live. Both
-- pools are scanned whole rather than up to their counts, because deleting a
-- macro leaves a hole and a hole is still a valid index.
local function MacroIndices()
    local accountCap, characterCap = MacroCapsList()
    local indices = {}

    for index = 1, accountCap + characterCap do
        indices[#indices + 1] = index
    end
    return indices
end

-- Identity is name plus body, the same rule the plan uses to decide two macro
-- slots already match. A match is returned untouched: rewriting an existing
-- macro would edit a macro the character may share with something else.
local function FindMacro(entry)
    for _, index in ipairs(MacroIndices()) do
        local macro = ReadMacro(index)
        if macro and macro.name == entry.name and macro.body == (entry.body or "") then
            return index
        end
    end
    return nil
end

-- A macro created for an alt goes to the *character* pool, never the account
-- one: an account macro would appear in the macro list of every character on the
-- account, which is interference nobody asked for. A full character pool is a
-- refusal with a reason, not a silent fallback into the shared pool.
local function NewMacro(entry)
    local _, characterCap = MacroCapsList()
    local _, character = MacroCounts()
    if character >= characterCap then
        return nil, ("no character macro slots left (%d/%d)"):format(character, characterCap)
    end

    local icon = type(entry.icon) == "number" and entry.icon or nil

    -- Blizzard's own macro popup passes the name here and sets the body through
    -- EditMacro(), so the call below is only asked for a free index; the name
    -- and body are then written explicitly and the result read back.
    local ok, index = Call(CreateMacro, entry.name or "", icon, nil, true)
    if not ok or type(index) ~= "number" then
        return nil, "the client refused the macro"
    end

    local edited = Call(EditMacro, index, entry.name, icon, entry.body or "")
    if not edited then
        return nil, "the macro was created but could not be written"
    end

    local macro = ReadMacro(index)
    if not macro or macro.body ~= (entry.body or "") then
        return nil, "the macro did not read back as written"
    end
    return index, nil, true
end

-- Returns the index this character's bar slot should point at, whether it had
-- to be created, and the reason it failed.
--
-- `entry.index` is where the macro lived on the template: at or below the
-- account cap it was a general macro, shared by every character. Finding no
-- match for one of those means it was renamed or deleted on the account since
-- the capture, so the slot is served by a character macro instead — worth
-- saying out loud, because the alt's copy will not follow later edits to the
-- general one.
local function ResolveMacro(entry)
    local existing = FindMacro(entry)
    if existing then
        return existing, false, nil
    end

    local index, reason, created = NewMacro(entry)
    if created and type(entry.index) == "number" then
        local accountCap = MacroCapsList()
        if entry.index <= accountCap then
            return index, true, nil,
                ("the template's copy was a general macro and is gone; this character got its own copy")
        end
    end
    return index, created == true, reason
end

local function ClearSlot(slot)
    local ok = Call(PickupAction, slot)
    ClearCursor()
    return ok
end

-- A slot read back as secret cannot be compared with anything, so it is
-- reported as its own outcome instead of being folded into "empty" - claiming a
-- slot is empty when the client refused to say so would be a lie the player
-- would only discover by pressing the button.
local function ReadSlotAction(slot)
    local ok, actionType, id, subType = Call(GetActionInfo, slot)
    if not ok or Util.IsSecret(actionType) or Util.IsSecret(id) then
        return nil, true
    end
    if actionType == nil then
        return nil, false
    end
    actionType, id, subType = NormalizeAction(actionType, id, subType)
    return { type = actionType, id = id, subType = subType }, false
end

local function VerifySlot(slot, action, macroIndex)
    local found = ReadSlotAction(slot)
    if not found or found.type ~= action.type then
        return false
    end
    if action.type == "macro" then
        return SameMacro(found.id, macroIndex)
    end
    return found.id == action.id
end

-- An item on bar 1-3 is character-specific by nature (a trinket, a profession
-- tool), so it is placed only when this character actually carries one; picking
-- up an item the bags do not have leaves the slot empty and reports success.
local function PickUp(action, macroMap)
    if action.type == "spell" then
        return Call(C_Spell.PickupSpell, action.id)
    elseif action.type == "macro" then
        local index = macroMap[action.id]
        if not index then
            return false, "its macro is missing here"
        end
        return Call(PickupMacro, index)
    elseif action.type == "item" then
        local ok, count = Call(C_Item.GetItemCount, action.id)
        if ok and (tonumber(count) or 0) < 1 then
            return false, "not in the bags"
        end
        return Call(C_Item.PickupItem, action.id)
    end

    return false, ("%s actions are not synced yet"):format(Describe(action.type))
end

-- PlaceAction is the global Blizzard's own drag-and-drop ends in;
-- C_ActionBar.PutActionInSlot is the same write under the namespace. Trying both
-- keeps the feature from depending on which one a client keeps.
local function PlaceOnSlot(slot)
    local place = PlaceAction or (C_ActionBar and C_ActionBar.PutActionInSlot)
    return Call(place, slot)
end

-- The client answers a failed pickup with an empty cursor and no reason. The
-- spellbook answers a *related* question, which is enough to say something true:
-- a racial or another class's ability is simply not in this character's book.
-- It is not a placement predicate - measured live, spells both checks call
-- unknown (9484, 205364) were placed on an alt without complaint - so it is used
-- only to word a failure, never to predict one.
local function ExplainNoPickup(action)
    if action.type ~= "spell" then
        return "the client would not pick it up"
    end
    if SpellKnowledge(action.id) == "unknown" then
        return "not in this character's spellbook"
    end
    return "the client would not pick it up"
end

-- Items are the one kind of slot a template must not enforce. A row can be
-- half abilities and half consumables (a healthstone beside the rotation), and
-- the item a template holds is level- and stock-dependent: clearing the alt's
-- slot because *this* character's item is unavailable would delete the alt's own
-- potion in the name of one it cannot have. So an item slot is left exactly as it
-- was, and the report says so.
local function ItemMissing(action)
    if action.type ~= "item" then
        return false
    end
    local ok, count = Call(C_Item.GetItemCount, action.id)
    return ok and (tonumber(count) or 0) < 1
end

local function PlaceInto(slot, action, macroMap)
    if ItemMissing(action) then
        return false, "not in the bags", true
    end

    ClearSlot(slot)

    local ok, reason = PickUp(action, macroMap)
    if not ok then
        ClearCursor()
        return false, reason or "the client refused the pickup"
    end

    local cursorOk, cursorType = Call(GetCursorInfo)
    if not cursorOk or cursorType == nil or Util.IsSecret(cursorType) then
        ClearCursor()
        return false, ExplainNoPickup(action)
    end

    local placed = PlaceOnSlot(slot)
    ClearCursor()
    if not placed then
        return false, "the client refused the placement"
    end
    return true
end

local function RunPlace(report, op, macroMap)
    local ok, reason, kept = PlaceInto(op.slot, op.want, macroMap)
    if not ok then
        report.skipped = report.skipped + 1
        report.lines[#report.lines + 1] = ("  %2d: |cffffaa00skipped|r %s (%s)%s"):format(
            op.slot, DescribeAction(op.want), tostring(reason),
            kept and ", left the alt's own action here" or "")
        return
    end

    if VerifySlot(op.slot, op.want, macroMap[op.want.id]) then
        report.placed = report.placed + 1
        report.lines[#report.lines + 1] = ("  %2d: %s"):format(
            op.slot, DescribeAction(op.want))
    else
        report.failed = report.failed + 1
        local found, secret = ReadSlotAction(op.slot)
        report.lines[#report.lines + 1] = ("  %2d: |cffff5555landed wrong|r %s (found %s)"):format(
            op.slot, DescribeAction(op.want),
            secret and "a secret slot" or DescribeAction(found))
    end
end

local function RunClear(report, op)
    ClearSlot(op.slot)
    local found, secret = ReadSlotAction(op.slot)
    if found then
        report.failed = report.failed + 1
        report.lines[#report.lines + 1] = ("  %2d: |cffff5555could not clear|r %s"):format(
            op.slot, DescribeAction(found))
    elseif secret then
        report.failed = report.failed + 1
        report.lines[#report.lines + 1] = ("  %2d: |cffff5555could not confirm|r the slot came back secret"):format(
            op.slot)
    else
        report.cleared = report.cleared + 1
        report.lines[#report.lines + 1] = ("  %2d: cleared %s"):format(
            op.slot, DescribeAction(op.have))
    end
end

-- Applies a stored record to this character's active spec. Returns the report,
-- or nil plus the reason the run was refused before any write happened. The
-- pre-run bars and macros travel in the report, which is what `undo` restores.
function Sync:Apply(record, options)
    local canWrite, reason = CanWrite()
    if not canWrite then
        return nil, reason
    end
    if type(record) ~= "table" or type(record.bars) ~= "table" then
        return nil, "the stored template is empty"
    end
    if next(record.bars) == nil and not (options and options.allowEmpty) then
        -- An empty slot map would plan a clear for every slot this character has,
        -- so a template may not be empty. `undo` is the exception: its snapshot was
        -- read off this character, and "these slots were empty" is a state worth
        -- restoring rather than a corrupt record.
        return nil, "the stored template is empty"
    end

    local mismatch = PagesMismatch(record)
    if mismatch then
        return nil, mismatch
    end

    local loadoutMismatch = LoadoutMismatch(record)
    if loadoutMismatch then
        return nil, loadoutMismatch
    end

    local bars, stats = SweepBars()
    if stats.secret > 0 then
        return nil, ("%d current slot(s) came back secret"):format(stats.secret)
    end

    local report = {
        placed = 0, cleared = 0, skipped = 0, failed = 0,
        macrosReused = 0, macrosCreated = 0, lines = {},
        -- The snapshot is applied back through this same path, so it carries
        -- everything that path checks: the bars and macros being replaced, the
        -- pages they were read over (a snapshot without them would be read as the
        -- legacy 1-36 and refused against a configured bar set), and the spec they
        -- belong to (bars are per spec, and the snapshot is one deep per character).
        before = {
            bars = bars,
            macros = CaptureMacros(bars),
            pages = CopyPages(SyncedPages()),
            specIndex = CurrentSpec(),
        },
    }

    local ops = Sync:PlanBars(record.bars, bars)
    report.ops = #ops
    if #ops == 0 then
        return report
    end

    -- Macros first: a bar slot can only point at a macro that exists, and the
    -- plan's slot numbers refer to the stored indices. Only macros the plan
    -- actually places are resolved; creating the rest would leave a macro on the
    -- alt that nothing uses.
    local needed, macroMap = {}, {}
    for _, op in ipairs(ops) do
        if op.op == "place" and op.want.type == "macro" then
            needed[op.want.id] = true
        end
    end

    for _, entry in ipairs(record.macros or {}) do
        if needed[entry.index] then
            local index, created, macroReason, note = ResolveMacro(entry)
            if index then
                macroMap[entry.index] = index
                if created then
                    report.macrosCreated = report.macrosCreated + 1
                else
                    report.macrosReused = report.macrosReused + 1
                end
                if note then
                    report.lines[#report.lines + 1] = ("  macro %s: |cffffaa00%s|r"):format(
                        tostring(entry.name), note)
                end
            else
                report.lines[#report.lines + 1] = ("  macro %s: |cffff5555not written|r (%s)"):format(
                    tostring(entry.name), tostring(macroReason))
            end
        end
    end

    for _, op in ipairs(ops) do
        if op.op == "clear" then
            RunClear(report, op)
        else
            RunPlace(report, op, macroMap)
        end
    end

    return report
end

--------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------

-- What apply would do, without doing it. Read-only.
-- Every slot the client has, bar by bar, with the bar it belongs to. Exists
-- because "my bar 3 is empty" cannot be answered from a screenshot: the addon's
-- slot numbers are the client's, and a player's visual rows are Edit Mode's, so
-- the two have to be matched by a read someone can compare against what they see.
function Sync:Slots()
    local perBar = PerBar()
    local seen, listed = {}, {}

    for _, page in ipairs(SyncedPages()) do
        seen[page] = true
    end

    -- Named bars first, then any configured page that has no frame of its own
    -- (the main bar's extra pages), so a synced page is never invisible here.
    local pages = {}
    for _, bar in ipairs(BARS) do
        pages[#pages + 1] = { page = bar.page, name = bar.name }
        listed[bar.page] = true
    end
    for _, page in ipairs(SyncedPages()) do
        if not listed[page] then
            pages[#pages + 1] = { page = page, name = ("page %d"):format(page) }
        end
    end

    for _, entry in ipairs(pages) do
        local first = (entry.page - 1) * perBar + 1
        local last = first + perBar - 1
        local parts = {}

        for slot = first, last do
            local action = ReadSlotAction(slot)
            if action then
                parts[#parts + 1] = ("%d=%s%s"):format(slot, Describe(action.type), Describe(action.id))
            else
                parts[#parts + 1] = ("%d=-"):format(slot)
            end
        end

        -- A named bar shows the page it answers to; a bare page is its own name.
        local label = entry.name
        if BarByPage(entry.page) then
            label = ("%s (page %d)"):format(entry.name, entry.page)
        end

        ns:Print(("  %s, slots %d-%d, %s: %s"):format(
            label, first, last,
            seen[entry.page] and "synced" or "not synced",
            table.concat(parts, " ")))
    end

    -- A signature over the synced slots, so "did the bars change" is a
    -- comparison of two short strings instead of a memory of icons. Switch
    -- loadout or spec, run this again, and equal signatures mean the same set.
    local bars = {}
    for _, slot in ipairs(SyncedSlotList()) do
        bars[slot] = ReadSlotAction(slot)
    end
    ns:Print(("  synced bars signature: %s (compare this after switching loadout or spec)"):format(
        Signature(bars)))
end

function Sync:Diff(wanted)
    local db = Db()
    local classFile = ClassFile()
    local specIndex = CurrentSpec()
    if not db or not classFile or not specIndex then
        ns:Print("cannot identify this character")
        return
    end

    local template, reason, setKey = ResolveSet(db, classFile, specIndex, wanted)
    if not template then
        ns:Print(reason)
        return
    end

    local mismatch = PagesMismatch(template)
    if mismatch then
        ns:Print(mismatch)
        return
    end

    if InCombatLockdown and InCombatLockdown() then
        ns:Print("cannot read the bars in combat")
        return
    end

    local bars, stats = SweepBars()
    if stats.secret > 0 then
        ns:Print(("%d slot(s) came back secret; nothing to compare"):format(stats.secret))
        return
    end

    local ops = Sync:PlanBars(template.bars, bars)
    local place, clear = Sync:CountOps(ops)

    ns:Print(("diff %s spec %s (ID %s) against %s (sig %s, captured %s)"):format(
        classFile, Describe(specIndex), DescribeSpecID(template.specID),
        SetLabel(template, setKey), Describe(template.signature or "-"),
        DescribeAge(template.capturedAt)))

    if #ops == 0 then
        ns:Print("  the synced bars already match the template")
        return
    end

    for index, entry in ipairs(ops) do
        if index > 12 then
            ns:Print(("  ... %d more change(s)"):format(#ops - 12))
            break
        end

        if entry.op == "place" then
            ns:Print(("  slot %2d: place %s (now %s)"):format(
                entry.slot, DescribeAction(entry.want), DescribeAction(entry.have)))
        else
            ns:Print(("  slot %2d: clear, template has nothing here (now %s)"):format(
                entry.slot, DescribeAction(entry.have)))
        end
    end

    ns:Print(("  %d to place, %d to clear, %d slot(s) already match"):format(
        place, clear, (template.filled or 0) - place))
end

-- Where every template puts its interrupt, across classes. This is the review
-- view: alignment is deliberately not implemented until the data exists to
-- choose a layout, so the job now is to make that data readable.
function Sync:Roles()
    local db = Db()
    if not db then
        ns:Print("saved variables are not ready")
        return
    end

    local classFiles = {}
    for classFile in pairs(db.templates) do
        classFiles[#classFiles + 1] = classFile
    end
    table.sort(classFiles)

    if #classFiles == 0 then
        ns:Print("no templates stored yet")
        return
    end

    local seenSlots, rows = {}, 0
    for _, classFile in ipairs(classFiles) do
        local perClass = db.templates[classFile]
        local specs = {}
        for specIndex in pairs(perClass) do
            specs[#specs + 1] = specIndex
        end
        table.sort(specs)

        for _, specIndex in ipairs(specs) do
            local sets, keys = StoredSets(db, classFile, specIndex)
            for _, key in ipairs(keys or {}) do
                local record = sets[key]
                local interruptSlot, interruptAction
                for slot, action in pairs(record.bars or {}) do
                    if action.role == "interrupt" then
                        interruptSlot, interruptAction = slot, action
                    end
                end

                rows = rows + 1
                if interruptSlot then
                    seenSlots[interruptSlot] = (seenSlots[interruptSlot] or 0) + 1
                    ns:Print(("  %s spec %s (ID %s), %s: interrupt on slot %d, %s"):format(
                        classFile, Describe(specIndex), DescribeSpecID(record.specID),
                        SetLabel(record, key), interruptSlot, SpellLabel(interruptAction.id)))
                else
                    ns:Print(("  %s spec %s (ID %s), %s: |cffffaa00no interrupt recorded|r"):format(
                        classFile, Describe(specIndex), DescribeSpecID(record.specID),
                        SetLabel(record, key)))
                end
            end
        end
    end

    local slots = {}
    for slot in pairs(seenSlots) do
        slots[#slots + 1] = slot
    end
    table.sort(slots)

    local summary = {}
    for _, slot in ipairs(slots) do
        summary[#summary + 1] = ("%d on slot %d"):format(seenSlots[slot], slot)
    end
    ns:Print(("  %d template(s): %s"):format(
        rows, #summary > 0 and table.concat(summary, ", ") or "no interrupts found"))
end

function Sync:Show()
    local db = Db()
    if not db then
        ns:Print("saved variables are not ready")
        return
    end

    local classFile = ClassFile()
    local charKey = CharKey()
    if not classFile then
        ns:Print("cannot identify this character")
        return
    end

    local owner = db.owners[classFile]
    ns:Print(("alt sync: %s template, owned by %s"):format(
        Describe(classFile), owner and Describe(owner) or "|cffff5555nobody|r"))
    if owner and charKey and owner ~= charKey then
        ns:Print("  this character is not the template; /mq sync template here to take over")
    end

    local perClass = db.templates[classFile]
    if not perClass or next(perClass) == nil then
        ns:Print("  nothing captured for this class yet")
        return
    end

    local specs = {}
    for specIndex in pairs(perClass) do
        if StoredSets(db, classFile, specIndex) then
            specs[#specs + 1] = specIndex
        end
    end
    table.sort(specs)

    -- Staleness is per set list, not per class: the other spec's captures say
    -- nothing about whether this spec's set is behind.
    local function PrintSet(specIndex, sets, key)
        local record = sets[key]
        -- A record written before the signature existed shows "-" rather than
        -- a nil that reads like a bug; the next capture fills it in.
        local signature = record.signature or "-"
        ns:Print(("  spec %s (ID %s), %s: %d slots sig %s, %d macro(s), talents %s, loadout %s, captured %s"):format(
            Describe(specIndex), DescribeSpecID(record.specID), SetLabel(record, key),
            record.filled or 0, signature, #(record.macros or {}),
            record.talents and DescribeTalents(record.talents) or "|cffff5555none|r",
            DescribeLoadout(record.loadout),
            DescribeAge(record.capturedAt)))
    end

    for _, specIndex in ipairs(specs) do
        local sets, keys = StoredSets(db, classFile, specIndex)
        for _, key in ipairs(keys) do
            PrintSet(specIndex, sets, key)
        end
    end
end

local function Save()
    local db = Db()
    local classFile = ClassFile()
    local charKey = CharKey()
    if not db or not classFile or not charKey then
        ns:Print("cannot identify this character")
        return
    end

    -- An alt must not silently take over a template it did not own; claiming
    -- is a separate command so it is always deliberate.
    local owner = db.owners[classFile]
    if owner and owner ~= charKey then
        ns:Print(("%s owns the %s template; /mq sync template here to take it over"):format(
            owner, classFile))
        return
    end
    -- Ownership is committed after the capture, not before: a capture refused in
    -- combat or by a bar-holding addon must not leave this character recorded as
    -- the template owner.
    local record, message = Sync:Capture("manual")
    if not record then
        ns:Print("capture failed: " .. Describe(message))
        return
    end
    db.owners[classFile] = charKey

    -- The loadout belongs in the report: bars captured on a loadout that keeps
    -- its own set describe that set, not the spec's. The set label is what an
    -- alt has to name, so it is printed here rather than left to be guessed.
    ns:Print(("spec %s: %s, %d slots, %d macro(s), talents %s, loadout %s, filed under %s"):format(
        Describe(record.specIndex), message, record.filled or 0, #(record.macros or {}),
        record.talents and DescribeTalents(record.talents) or "none",
        DescribeLoadout(record.loadout), SetLabel(record, record.setKey)))
end

local function Claim()
    local db = Db()
    local classFile = ClassFile()
    local charKey = CharKey()
    if not db or not classFile or not charKey then
        ns:Print("cannot identify this character")
        return
    end

    local previous = db.owners[classFile]
    db.owners[classFile] = charKey
    if previous == charKey then
        ns:Print(("already the %s template"):format(classFile))
    elseif previous then
        ns:Print(("took the %s template over from %s"):format(classFile, previous))
    else
        ns:Print(("this character now owns the %s template"):format(classFile))
    end

    -- Capture now so the template exists before the first logout, and so a
    -- failed read is visible instead of being discovered next session.
    local record, message = Sync:Capture("manual")
    if record then
        ns:Print(("captured spec %s: %s, %d slots, loadout %s"):format(
            Describe(record.specIndex), message, record.filled or 0,
            DescribeLoadout(record.loadout)))
    else
        ns:Print("capture failed: " .. Describe(message))
    end
end

local function PrintReport(heading, report)
    ns:Print(heading)
    for _, line in ipairs(report.lines) do
        ns:Print(line)
    end
    ns:Print(("  %d placed, %d cleared, %d skipped, %d landed wrong"):format(
        report.placed, report.cleared, report.skipped, report.failed))
    local touched = report.macrosCreated + report.macrosReused
    if touched > 0 then
        ns:Print(("  %d macro(s): %d created, %d reused"):format(
            touched, report.macrosCreated, report.macrosReused))
    end
end

-- One apply path for the command, the login follow-up and undo. The bars this
-- character had are stored before the first write, because a template that turns
-- out to be wrong is otherwise only recoverable by hand. `remember` is off for
-- undo: an undo that recorded itself would be repeatable, and the second run
-- would reapply the template instead of restoring anything.
local function ApplyRecord(record, heading, options)
    local db = Db()
    local charKey = CharKey()
    local quiet = options and options.quiet
    local remember = not (options and options.remember == false)

    local report, reason = Sync:Apply(record, options)
    if not report then
        if not quiet then
            ns:Print("apply refused: " .. Describe(reason))
        end
        return nil, reason
    end

    if db and charKey and remember and report.ops > 0 then
        report.before.at = time()
        db.undo[charKey] = report.before
    end

    if quiet and report.ops == 0 then
        return report
    end
    PrintReport(heading, report)
    return report
end

local function ApplyTemplate(wanted)
    local db = Db()
    local classFile = ClassFile()
    local specIndex = CurrentSpec()
    if not db or not classFile or not specIndex then
        ns:Print("cannot identify this character")
        return
    end

    local record, reason, setKey = ResolveSet(db, classFile, specIndex, wanted)
    if not record then
        ns:Print(reason)
        return
    end

    ApplyRecord(record, ("alt sync: %s template, spec %s, %s (sig %s, captured %s)"):format(
        classFile, Describe(specIndex), SetLabel(record, setKey),
        Describe(record.signature or "-"), DescribeAge(record.capturedAt)))
end

local function Undo()
    local db = Db()
    local charKey = CharKey()
    if not db or not charKey then
        ns:Print("cannot identify this character")
        return
    end

    local snapshot = db.undo[charKey]
    if not snapshot then
        ns:Print("nothing to undo; apply stores the bars it replaces")
        return
    end

    local specIndex = CurrentSpec()
    -- Bars belong to a spec and the snapshot is one deep per character, so a
    -- snapshot taken on another spec is not this spec's way back.
    if type(snapshot.specIndex) ~= "number" or snapshot.specIndex ~= specIndex then
        ns:Print(("nothing to undo on spec %s: the bars this character last replaced were on spec %s"):format(
            Describe(specIndex), Describe(snapshot.specIndex)))
        return
    end

    -- The snapshot is applied through the same code path as a template, so it
    -- obeys the same combat and cursor rules. It is dropped only once the restore
    -- happened: a refusal (combat, cursor, a bar-holding addon) must leave the way
    -- back in place, or the refusal would also destroy the undo.
    local before = {
        bars = snapshot.bars,
        macros = snapshot.macros,
        pages = snapshot.pages,
    }
    local report = ApplyRecord(before, ("alt sync undo: bars as they were %s"):format(
        DescribeAge(snapshot.at)), { remember = false, allowEmpty = true })
    if not report then
        return
    end

    if report.failed > 0 then
        -- Part of the restore did not take. Keeping the snapshot means the next
        -- undo retries the whole restore instead of forgetting what was there.
        ns:Print(("  %d slot(s) did not take, so the snapshot is kept; run /mq sync undo again to retry"):format(
            report.failed))
        return
    end

    db.undo[charKey] = nil
end
-- Which rows a template covers. Asked for in bar numbers, because that is what
-- Edit Mode shows and what the player is looking at; stored as action pages,
-- because that is what the client answers.
-- What a bar actually holds. The point is to stop asking the player which rows
-- they use: Edit Mode's checkboxes say what is *shown*, not what is fought on. An
-- empty row is unused, a row of spells and macros is muscle memory, and a row of
-- potions, flasks and mounts is per character by nature.
local function BarContents(page)
    local perBar = PerBar()
    local first = (page - 1) * perBar + 1
    local counts = { filled = 0, spells = 0, macros = 0, items = 0, other = 0 }

    for slot = first, first + perBar - 1 do
        local action = ReadSlotAction(slot)
        if action then
            counts.filled = counts.filled + 1
            if action.type == "spell" then
                counts.spells = counts.spells + 1
            elseif action.type == "macro" then
                counts.macros = counts.macros + 1
            elseif action.type == "item" then
                counts.items = counts.items + 1
            else
                -- companions, mounts, flyouts: placeable only through a pickup the
                -- client does not expose, and per character besides
                counts.other = counts.other + 1
            end
        end
    end

    return counts
end

local function BarVerdict(counts)
    if counts.filled == 0 then
        return "empty, nothing to sync"
    end
    if counts.items + counts.other == 0 then
        return "sync"
    end
    if counts.spells + counts.macros == 0 then
        return "consumables, leave per character"
    end
    return "mixed, review"
end

local function DescribeBars()
    local rows, suggested = {}, {}

    for index, bar in ipairs(BARS) do
        local counts = BarContents(bar.page)
        local first = (bar.page - 1) * PerBar() + 1
        local verdict = BarVerdict(counts)

        rows[#rows + 1] = ("  %d %-14s %3d-%-3d %2d filled (%d spell, %d macro, %d item, %d other) -> %s"):format(
            index, bar.name, first, first + PerBar() - 1, counts.filled,
            counts.spells, counts.macros, counts.items, counts.other, verdict)

        -- Suggested set: what a template can actually reproduce and what carries
        -- the muscle memory. Consumables and empty rows are left out.
        if verdict == "sync" or verdict == "mixed, review" then
            suggested[#suggested + 1] = tostring(index)
        end
    end

    return rows, suggested
end

local function SetBars(rest)
    local db = Db()
    if not db then
        ns:Print("saved variables are not ready")
        return
    end

    if type(rest) ~= "string" or rest:match("^%s*$") then
        ns:Print(("bars synced: %s (%d slot(s))"):format(
            PageList(SyncedPages()), #SyncedSlotList()))

        local rows, suggested = DescribeBars()
        for _, row in ipairs(rows) do
            ns:Print(row)
        end

        if #suggested > 0 then
            ns:Print(("  what the bars hold suggests: /mq sync bars %s"):format(
                table.concat(suggested, " ")))
        end
        return
    end

    local pages = {}
    for token in rest:gmatch("%S+") do
        local number = tonumber(token)
        local bar = number and BARS[number]
        if not bar then
            ns:Print(("bars: '%s' is not a bar; pick from 1-%d"):format(token, #BARS))
            return
        end
        pages[#pages + 1] = bar.page
    end

    if #pages == 0 then
        ns:Print("bars: nothing to set")
        return
    end

    db.bars = pages
    ns:Print(("bars now: %s (%d slot(s)); the template is captured again on its next save or logout"):format(
        PageList(pages), #SyncedSlotList()))
end

local function ToggleFollow()
    local db = Db()
    local classFile = ClassFile()
    local charKey = CharKey()
    if not db or not classFile or not charKey then
        ns:Print("cannot identify this character")
        return
    end

    if db.follow[charKey] then
        db.follow[charKey] = nil
        ns:Print(("this character no longer follows the %s template"):format(classFile))
    elseif db.owners[classFile] == charKey then
        ns:Print(("this character owns the %s template; it does not follow it"):format(classFile))
    else
        db.follow[charKey] = true
        ns:Print(("this character applies the %s template on login"):format(classFile))
    end
end

-- Bars and macros settle a moment after PLAYER_ENTERING_WORLD, so the follow-up
-- waits instead of reading a half-restored bar. A character that lands in
-- combat simply gets skipped: nothing here is worth fighting the client for,
-- and /mq sync apply does the same work when the fight is over.
local FOLLOW_DELAY = 5

local function FollowOnLogin(isInitialLogin, isUIReload)
    -- PLAYER_ENTERING_WORLD also fires on zoning and instance transitions, where
    -- the bars on screen are the ones the player is using. Following is a login
    -- behaviour, so only a real login starts it; a /reload restores the bars from
    -- the client's own saved state and must not be overwritten either.
    if isInitialLogin ~= true or isUIReload == true then
        return
    end

    local db = Db()
    local classFile = ClassFile()
    local charKey = CharKey()
    if not db or not classFile or not charKey then
        return
    end
    if db.owners[classFile] == charKey or not db.follow[charKey] then
        return
    end

    Arm(FOLLOW_DELAY, function()
        local current = Db()
        if not current or not current.follow[charKey] then
            return
        end

        local specIndex = CurrentSpec()
        local record, _, setKey = ResolveSet(current, classFile, specIndex)
        if not record then
            -- Nothing stored, or more than one set and the live loadout names
            -- none of them: following must pick silently or not at all, so it
            -- stays quiet and /mq sync apply is the deliberate path.
            return
        end

        local report = ApplyRecord(record,
            ("alt sync: following the %s template, spec %s, %s"):format(
                classFile, Describe(specIndex), SetLabel(record, setKey)), { quiet = true })
        if report and report.ops == 0 then
            return
        end
    end)
end

-- Read-only, and the answer to "which bar set am I actually looking at": every
-- loadout of the current spec, which one is active, and whether it keeps its own
-- bars. A private-bar loadout swaps its own set in, so the slots a capture would
-- file belong to that loadout, not to the spec.
function Sync:Loadouts()
    local specIndex = CurrentSpec()
    local specID, specName = SpecInfo(specIndex)
    if not specIndex then
        ns:Print("cannot identify this character's spec")
        return
    end

    -- Two ways to the same number, printed when they disagree: every loadout
    -- question below is asked with it, and the wrong ID answers "0 saved" without
    -- any sign of failure. That is exactly how an icon fileID once got here.
    local directID = specID
    specID = CurrentSpecID(specIndex) or specID
    if directID and specID and directID ~= specID then
        ns:Print(("  |cffffaa00the client gives two spec IDs: %s (PlayerUtil.GetCurrentSpecID) and %s (GetSpecializationInfo); the first is used|r"):format(
            DescribeSpecID(specID), DescribeSpecID(directID)))
    end

    local idsOk, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not idsOk then
        ns:Print("this client cannot list talent loadouts (C_ClassTalents.GetConfigIDsBySpecID)")
        return
    end

    local active = ActiveLoadout()
    -- The live talents, read once: they are the only thing that says which saved
    -- loadout the character is actually running, because the client keeps naming
    -- the base config (see OwningLoadout). Comparing each loadout against this
    -- turns "no active marker" into a readable answer instead of a silence.
    local runningOk, runningID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    if not runningOk or Util.IsSecret(runningID) or type(runningID) ~= "number" or runningID <= 0 then
        runningID = nil
    end
    local liveString = runningID and ImportStringOf(runningID) or nil
    -- Two answers, and they are not the same question: GetActiveConfigID is the
    -- config the character is running (always its base config), the selection is
    -- the saved loadout the talent UI applied and re-applies on login. Printing
    -- both, next to every loadout's ID, is what turns "which set am I looking at"
    -- into a read.
    local selectedID = SelectedSavedConfigID(specID)

    if type(configIDs) ~= "table" or #configIDs == 0 then
        ns:Print(("spec %s (%s): no saved loadouts, just the one being edited"):format(
            Describe(specIndex), DescribeSpecID(specID)))
        return
    end

    ns:Print(("spec %s (%s%s): %d loadout(s)"):format(
        Describe(specIndex), DescribeSpecID(specID),
        specName and (" " .. specName) or "", #configIDs))

    local ownBars, sharedBars = 0, 0
    for index, configID in ipairs(configIDs) do
        local metaName, shared = ConfigMeta(configID)
        local name = metaName or "unnamed"

        local bars = "bar set unknown"
        if shared == true then
            bars = "shared bars"
            sharedBars = sharedBars + 1
        elseif shared == false then
            bars = "|cffffaa00own bars|r"
            ownBars = ownBars + 1
        end

        -- One marker, because the selection already decides which loadout wins:
        -- a separate "(selected)" would always sit on the same line as "(active)".
        local marker = (type(active) == "table" and active.configID == configID)
            and " |cff66ccff(active)|r" or ""

        -- Whether these are the talents the character is running. This is what
        -- decides which set a capture is filed under, so it is worth a word.
        local talents = ""
        local theirString = liveString and ImportStringOf(configID) or nil
        if theirString then
            talents = (theirString == liveString) and ", talents as now" or ", talents differ"
        end

        ns:Print(("  %d. %s%s%s - %s%s"):format(index, name,
            type(configID) == "number" and (" [%d]"):format(configID) or "", marker, bars, talents))
    end

    -- The running config, named as what the client actually reports. Applying a
    -- loadout writes its talents into the spec's own working config, so this
    -- answer is the spec, never the loadout: called "active" it read like a
    -- loadout and sent the reader looking for a name the client does not give.
    if runningID then
        local runningName = ConfigMeta(runningID)
        ns:Print(("  running config: %d%s - %s"):format(
            runningID,
            runningName and (" \"%s\""):format(runningName) or "",
            IsSavedLoadout(runningID) and "a saved loadout"
                or "the spec's own working config, not a loadout"))
    else
        ns:Print("  running config: the client did not name one")
    end

    local selectionName = selectedID and ConfigMeta(selectedID) or nil
    ns:Print(("  talent UI selection: %s"):format(
        selectedID and ("config %d%s"):format(selectedID,
            selectionName and (" \"%s\""):format(selectionName) or "")
            or "|cffffaa00none|r"))

    -- The answer the other lines exist for: what `/mq sync save` and the logout
    -- capture would call this set. It is one line so it cannot be assembled
    -- wrongly out of three.
    local liveKey = SetKeyOf(active)
    ns:Print(("  a capture now would file this under: %s%s"):format(
        liveKey == ACTIVE_SET and "the active set" or ("set \"%s\""):format(liveKey),
        (type(active) == "table" and active.bySelection)
            and " (named by the talent UI selection)"
            or ""))
    if not liveString then
        ns:Print("  the live talents are not readable (C_Traits.GenerateImportString), so a capture cannot tell which loadout it belongs to")
    end

    if ownBars > 0 then
        ns:Print(("  %d of %d saved loadout(s) keep their own bars, so playing one swaps its own set in; a capture records whichever set is live"):format(
            ownBars, #configIDs))
    else
        ns:Print(("  every saved loadout shares the spec's one bar set (%d shared); nothing to capture twice"):format(
            sharedBars))
    end

    -- Which loadouts have no set stored yet. Playing one is what captures it, so
    -- this is the to-do list rather than a warning, and it is the honest way to
    -- show what a switch would add.
    local _, storedKeys = StoredSets(Db(), ClassFile(), specIndex)
    local missing = {}
    for _, configID in ipairs(configIDs) do
        local name = ConfigMeta(configID)
        if name then
            local stored = false
            for _, key in ipairs(storedKeys or {}) do
                if key == name:lower() then
                    stored = true
                    break
                end
            end
            if not stored then
                missing[#missing + 1] = name
            end
        end
    end
    if #missing > 0 then
        ns:Print(("  no set stored yet for: %s - play each one and its bars are captured"):format(
            table.concat(missing, ", ")))
    end
end

-- The saved loadouts this character has for a spec, as rows a mirror plan is
-- built from. Read fresh every time: a cached list is how a mirror would write
-- into a loadout the player has since renamed or deleted.
local function OwnLoadouts(specID)
    local ok, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not ok or type(configIDs) ~= "table" then
        return nil
    end

    local rows = {}
    for _, configID in ipairs(configIDs) do
        local name, shared = ConfigMeta(configID)
        rows[#rows + 1] = {
            configID = configID,
            name = name,
            sharedBars = shared,
            key = name and name:lower() or nil,
        }
    end
    return rows
end

-- What mirroring this class's sets onto this character would do.
--
-- Pure: it takes the stored sets and this character's own loadouts and answers
-- with three lists, so the decision is testable without a client.
--
--   actions   one per stored set, in the order the template stores them
--             (alphabetical by name): { kind = "update" | "create" | "skip",
--             setKey, name, configID?, sharedBars? }
--   extras    this character's loadouts that match no set, reported and left
--             alone: they are usually what is left of a former set, and deleting
--             them is a talent-UI decision, not a side effect of a bar sync
--   activate  the action to finish on: the loadout the talent UI has selected
--             when it is one of the sets, else the first set
--
-- A set and a loadout are matched by name, because a config ID belongs to one
-- character and a name is the only thing both sides can agree on (see SetKeyOf).
-- A set with no name to create a loadout from is "skip" rather than an invented
-- name, and a second loadout carrying a name a set already claimed is an extra:
-- two loadouts cannot both be that set's target.
function Sync:PlanMirror(sets, keys, loadouts, selectedID)
    local actions, byKey = {}, {}

    for _, key in ipairs(keys or {}) do
        local record = sets and sets[key]
        if type(record) == "table" then
            local stored = type(record.setName) == "string" and record.setName ~= "" and record.setName or nil
            local sharedBars
            if type(record.loadout) == "table" then
                -- Not `and ... or nil`: a shared set is `false`, and `false or nil`
                -- would lose it.
                sharedBars = record.loadout.sharedBars
            end
            local action = {
                setKey = key,
                -- The player's own name, never the key: a loadout called "raid"
                -- because the key is lowercased would be a name nobody chose.
                name = stored,
                sharedBars = sharedBars,
            }
            action.kind = stored and "create" or "skip"
            actions[#actions + 1] = action
            byKey[key] = action
        end
    end

    local extras = {}
    for _, loadout in ipairs(loadouts or {}) do
        local action = loadout.key and byKey[loadout.key]
        if action and action.name and not action.configID then
            action.kind = "update"
            action.configID = loadout.configID
            action.targetSharedBars = loadout.sharedBars
        else
            extras[#extras + 1] = loadout
        end
    end

    local activate
    for _, action in ipairs(actions) do
        if selectedID and action.kind == "update" and action.configID == selectedID then
            activate = action
            activate.keptSelection = true
        end
    end
    if not activate then
        for _, action in ipairs(actions) do
            if action.kind ~= "skip" then
                activate = action
                break
            end
        end
    end
    return actions, extras, activate
end

-- Read-only, and the honest first half of mirroring: what would be created,
-- what would be overwritten, what is left alone, and which loadout the character
-- would end up on. Nothing here writes, so it is safe to run at any time and on
-- any character.
function Sync:Mirror()
    local db = Db()
    local classFile = ClassFile()
    if not db or not classFile then
        ns:Print("saved variables are not ready")
        return
    end

    local specIndex = CurrentSpec()
    if not specIndex then
        ns:Print("cannot identify this character's spec")
        return
    end

    local sets, keys = StoredSets(db, classFile, specIndex)
    if not sets then
        -- A mirror copies what the template holds. With nothing stored the only
        -- useful answer is how to fill it, so this is not a failure.
        ns:Print(("alt sync mirror: nothing stored for %s spec %s, so there is nothing to mirror"):format(
            classFile, Describe(specIndex)))
        ns:Print(("  log the template character in, switch it to spec %s and play each of its loadouts once; each one is captured"):format(
            Describe(specIndex)))
        return
    end

    -- Two ways to the same number, and the wrong one answers "no loadouts"
    -- silently, so the ID is asked for the way `/mq sync loadouts` asks for it.
    local specID, specName = SpecInfo(specIndex)
    specID = CurrentSpecID(specIndex) or specID
    if not specID then
        ns:Print("cannot identify this character's spec ID, so its loadouts cannot be listed")
        return
    end

    local loadouts = OwnLoadouts(specID)
    if not loadouts then
        ns:Print("this client cannot list this character's talent loadouts (C_ClassTalents.GetConfigIDsBySpecID)")
        return
    end

    local actions, extras, activate = Sync:PlanMirror(sets, keys, loadouts, SelectedSavedConfigID(specID))

    ns:Print(("alt sync mirror: %s spec %s (%s%s) onto this character"):format(
        classFile, Describe(specIndex), DescribeSpecID(specID), specName and (" " .. specName) or ""))

    for _, action in ipairs(actions) do
        if action.kind == "update" then
            local bars = ""
            if type(action.targetSharedBars) == "boolean" and type(action.sharedBars) == "boolean"
                and action.targetSharedBars ~= action.sharedBars then
                bars = (", bars: this loadout %s, the template's set %s"):format(
                    action.targetSharedBars and "shares them" or "keeps its own",
                    action.sharedBars and "shares them" or "keeps its own")
            end
            ns:Print(("  %s [%d] - update: talents and bars as the template has them%s"):format(
                action.name, action.configID, bars))
        elseif action.kind == "create" then
            ns:Print(("  %s - create: a new loadout with the template's set on it"):format(action.name))
        else
            ns:Print(("  %s - skipped: the set has no loadout name to create; name it on the template character"):format(
                action.name or DescribeSet(sets[action.setKey], action.setKey)))
        end
    end

    for _, loadout in ipairs(extras) do
        ns:Print(("  not in the template: \"%s\" [%d] - left alone; delete it in the talent UI if it is a leftover"):format(
            loadout.name or "unnamed", loadout.configID))
    end

    if activate then
        local how = ""
        if activate.kind == "update" then
            if activate.keptSelection then
                how = " (the talent UI selection, kept)"
            end
        else
            how = " (created here, because the talent UI selection is not one of the sets)"
        end
        ns:Print(("  would end on: %s%s"):format(activate.name, how))
    end

    -- Which sets cannot be written yet: a capture from before the rows existed
    -- (or from a client that would not read the tree) still has its import
    -- string, so this is a "capture it again", not a broken record.
    local thin = {}
    for _, action in ipairs(actions) do
        local record = sets[action.setKey]
        if not (type(record) == "table" and type(record.talents) == "table"
            and type(record.talents.nodes) == "table") then
            thin[#thin + 1] = action.name or DescribeSet(record, action.setKey)
        end
    end
    if #thin > 0 then
        ns:Print(("  no talent rows stored for: %s - capture %s again on the template character first"):format(
            table.concat(thin, ", "), #thin == 1 and "it" or "them"))
    end

    ns:Print("  read-only plan: nothing was written")
    ns:Print("  /mq sync import <set> writes one set's talents here; /mq sync apply <set> its bars")
end

-- How long to wait for the server to hand back the loadout it created. A loadout
-- switch was measured at a few seconds, so the same shape is used here.
local IMPORT_POLL = 0.5
local IMPORT_POLLS = 20

-- An ID this spec has that `known` does not. The client does not answer which
-- config its import created, so its own list is read once the server has caught
-- up; the last new ID wins, because a list that grew by two (a stray create from
-- the talent UI) is not something to guess between.
local function NewConfigID(specID, known)
    local ok, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not ok or type(configIDs) ~= "table" then
        return nil
    end

    local found
    for _, configID in ipairs(configIDs) do
        if not known[configID] then
            found = configID
        end
    end
    return found
end

-- Writes one stored set's talents into a talent loadout on this character.
--
-- Talents only, and one set per command: writing talents is the destructive half
-- of a mirror, and a run that does several of them is a run nobody can watch.
-- The bars follow with `/mq sync apply`, which already knows how to put a set on
-- a character's bars.
--
-- The client's own wording is followed here. Blizzard imports into the config it
-- is editing (`C_ClassTalents.ImportLoadout(configID, entries, name, string)`,
-- with `configID` from the frame it is showing), and its import is gated on
-- `CanCreateNewConfig`, which says an import *allocates a loadout* rather than
-- rewriting one. Which of the two the client did is not something the API
-- answers, so it is read back from the client's own list and reported: creating a
-- second loadout where the character already had one is the case that needs the
-- player's own hand in the talent UI.
function Sync:Import(wanted)
    local db = Db()
    local classFile = ClassFile()
    local specIndex = CurrentSpec()
    if not db or not classFile or not specIndex then
        ns:Print("cannot identify this character")
        return
    end

    local sets = StoredSets(db, classFile, specIndex)
    if not sets then
        ns:Print(("alt sync import: nothing stored for %s spec %s; /mq sync show lists what exists"):format(
            classFile, Describe(specIndex)))
        return
    end

    local record, reason, setKey = ResolveSet(db, classFile, specIndex, wanted)
    if not record then
        ns:Print(reason)
        return
    end

    local specID = CurrentSpecID(specIndex) or select(1, SpecInfo(specIndex))
    if not specID then
        ns:Print("cannot identify this character's spec ID, so its loadouts cannot be listed")
        return
    end

    -- A set captured on another spec holds another tree's node IDs.
    local storedSpecID = type(record.talents) == "table" and record.talents.specID or nil
    if type(storedSpecID) == "number" and storedSpecID > 0 and storedSpecID ~= specID then
        ns:Print(("alt sync import: %s was captured on spec ID %s, this character runs %s"):format(
            SetLabel(record, setKey), DescribeSpecID(storedSpecID), DescribeSpecID(specID)))
        return
    end

    local nodes = type(record.talents) == "table" and record.talents.nodes or nil
    if type(nodes) ~= "table" then
        ns:Print(("alt sync import: %s has an import string but no talent rows; capture it again on the template character"):format(
            SetLabel(record, setKey)))
        return
    end

    local name = record.setName
    if type(name) ~= "string" or name == "" then
        ns:Print(("alt sync import: %s has no loadout name, and a loadout needs one"):format(
            SetLabel(record, setKey)))
        return
    end

    local canWrite, writeReason = CanWrite()
    if not canWrite then
        ns:Print("alt sync import refused: " .. Describe(writeReason))
        return
    end

    -- Both permissions the client documents: CanEditTalents covers the talent
    -- system being editable at all (rated PvP, a spec still settling), and
    -- CanChangeTalents covers changing it right now.
    local editOk, canEdit, editError = Call(C_ClassTalents and C_ClassTalents.CanEditTalents)
    if editOk and not Util.IsSecret(canEdit) and canEdit == false then
        ns:Print(("alt sync import refused: the client will not edit talents now%s"):format(
            editError and (": " .. Describe(editError)) or ""))
        return
    end

    local changeOk, canChange, _, changeError = Call(
        C_ClassTalents and C_ClassTalents.CanChangeTalents)
    if changeOk and not Util.IsSecret(canChange) and canChange == false then
        ns:Print(("alt sync import refused: the client will not change talents now%s"):format(
            changeError and (": " .. Describe(changeError)) or ""))
        return
    end

    -- The rows were read against one serialization version. A client that moved to
    -- another one reads the tree differently, so the stored rows are not necessarily
    -- the layout they came from; the set has to be captured again.
    local storedVersion = type(record.talents) == "table" and record.talents.serializationVersion or nil
    local versionOk, liveVersion = Call(C_Traits and C_Traits.GetLoadoutSerializationVersion)
    if type(storedVersion) == "number" and versionOk and not Util.IsSecret(liveVersion)
        and type(liveVersion) == "number" and storedVersion ~= liveVersion then
        ns:Print(("alt sync import: %s was captured with serialization version %d and this client uses %d; capture it again on the template character"):format(
            SetLabel(record, setKey), storedVersion, liveVersion))
        return
    end

    if not Exists(C_ClassTalents, "ImportLoadout") then
        ns:Print("this client cannot import a talent loadout (C_ClassTalents.ImportLoadout)")
        return
    end

    local liveOk, liveConfigID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    if not liveOk or type(liveConfigID) ~= "number" then
        ns:Print("the client will not name the config it is editing, so nothing was written")
        return
    end

    local entries, entryReason = Sync:ImportEntries(nodes, liveConfigID)
    if not entries then
        ns:Print("alt sync import refused: " .. Describe(entryReason))
        return
    end

    -- What this character already has, so the answer can say whether the import
    -- created a loadout or rewrote one.
    local known, targetID = {}, nil
    local idsOk, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if idsOk and type(configIDs) == "table" then
        for _, configID in ipairs(configIDs) do
            known[configID] = true
            local theirName = ConfigMeta(configID)
            if theirName and theirName:lower() == name:lower() then
                targetID = configID
            end
        end
    end

    ns:Print(("alt sync import: %s, %s onto this character (%d node(s) stored, sent as %d entr%s)"):format(
        classFile, SetLabel(record, setKey), #nodes, #entries, #entries == 1 and "y" or "ies"))

    local calledOk, success, importError = Call(C_ClassTalents.ImportLoadout,
        liveConfigID, entries, name, record.talents.importString)
    if not calledOk then
        ns:Print("  the client refused the import before doing anything, so nothing was written")
        return
    end
    if not success then
        ns:Print(("  the client refused the import: %s"):format(Describe(importError)))
        return
    end

    local polls = 0

    -- Switching to the imported loadout is deliberate, not a side effect: a loadout
    -- that keeps its own bars only shows them while it is active, and
    -- `/mq sync loadouts` can only read "talents as now" for the config being run.
    -- The run ends on the set the player named, which is the layout they asked for.
    local function load(configID)
        local loadOk, result, loadError = Call(C_ClassTalents.LoadConfig, configID, true)
        if not loadOk then
            ns:Print(("  it could not be switched to; select \"%s\" in the talent UI"):format(name))
            return
        end

        local ready = Enum and Enum.LoadConfigResult and result == Enum.LoadConfigResult.Ready
        ns:Print(("  %s%s"):format(
            ready and "loaded it: the talents on this character are the set's now"
                or ("the client is committing it (%s)"):format(Describe(result)),
            loadError and (", " .. Describe(loadError)) or ""))
        ns:Print(("  its bars follow with /mq sync apply %s"):format(name))
    end

    -- Three answers, because the client gives none of them itself: it created a
    -- loadout, it rewrote one, or it wrote into the config it was editing (which
    -- is this character's working config, not a loadout anyone can find later).
    -- Each needs different words, and the third needs the player to save it.
    local function finish(newID, rewrittenID)
        if newID then
            ns:Print(("  the client created loadout \"%s\" [%d]"):format(name, newID))
            if targetID and targetID ~= newID then
                ns:Print(("  this character already had \"%s\" [%d], and the import made a second loadout instead of rewriting it; delete the old one in the talent UI"):format(
                    name, targetID))
            end
            load(newID)
        elseif rewrittenID and rewrittenID == targetID then
            ns:Print(("  the client rewrote \"%s\" [%d] in place"):format(name, targetID))
            load(targetID)
        elseif rewrittenID then
            ns:Print(("  the client put the talents into config %d, the config it edits, and not into a loadout"):format(
                rewrittenID))
            ns:Print(("  save it as \"%s\" in the talent UI: this character is running the set, but has no loadout of that name yet"):format(
                name))
            ns:Print(("  its bars follow with /mq sync apply %s"):format(name))
        else
            ns:Print("  the client accepted the import but nothing readable changed; open the talent UI once and /mq sync loadouts shows what it did")
        end
    end

    local function holds(configID)
        return configID ~= nil and ImportStringOf(configID) == record.talents.importString
    end

    local function look()
        -- The server can take a while, and the character may have moved on: the rows
        -- belong to one spec's tree, so finishing on another spec would write them
        -- into the wrong one.
        if CurrentSpec() ~= specIndex then
            ns:Print(("  stopped: this character is on spec %s now and the set belongs to spec %s"):format(
                Describe(CurrentSpec()), Describe(specIndex)))
            return
        end

        polls = polls + 1
        local newID = NewConfigID(specID, known)
        if newID then
            finish(newID)
            return
        end

        -- A rewrite leaves the ID list alone, so the configs involved are read
        -- back rather than waiting out the cap for a create that never comes.
        if holds(liveConfigID) then
            finish(nil, liveConfigID)
            return
        end
        if holds(targetID) then
            finish(nil, targetID)
            return
        end
        if polls >= IMPORT_POLLS then
            finish(nil, nil)
            return
        end

        Arm(IMPORT_POLL, look)
    end

    if not Arm(IMPORT_POLL, look) then
        -- No timer library: answer from whatever the client says right now.
        look()
    end
end

local HELP = {
    "probe                - report whether bars, macros and talents are readable",
    "template             - make this character the template for its class",
    "save                 - capture the active spec now",
    "show                 - what is stored for this class, by set, and how old",
    "diff [set]           - what apply would change on this character",
    "apply [set]          - put this class's template on this character",
    "undo                 - put back the bars the last apply replaced",
    "follow               - toggle applying the template on login",
    "roles                - where each template puts its interrupt",
    "bars                 - which bars a template covers (show, or set: 1 2 3)",
    "slots                - every action slot by bar, to match the UI to slot numbers",
    "loadouts             - this spec's talent loadouts and which bar set each uses",
    "mirror               - what mirroring this class's sets here would do (read-only)",
    "import <set>         - write one set's talents into a loadout here (bars: apply)",
}

local function PrintHelp()
    ns:Print("alt sync commands:")
    for _, line in ipairs(HELP) do
        ns:Print("  " .. line)
    end
    ns:Print("  the template covers the bars listed by /mq sync bars")
    ns:Print("  import <set> writes one set's talents here, apply <set> its bars; nothing runs on login unless follow is on")
end

ns:NewFeature({
    name = FEATURE,
    title = "Alt sync",
    description = "Per-class bar, macro and talent templates",
    -- On by default so the probe and capture work without first finding the
    -- feature name.
    defaultEnabled = true,
    OnEnable = function(self)
        -- Anything still pending from an earlier life of this feature is dead.
        epoch = epoch + 1
        capturePending = false

        -- Logout is the capture point the owner asked for: no prompt, no
        -- extra step, and it sees the bars as they were actually used.
        ns:RegisterEvent("PLAYER_LOGOUT", self, function()
            CaptureIfOwner("logout")
        end)
        ns:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED", self, ScheduleSpecCapture)
        -- A loadout load changes talents and bars together; TRAIT_CONFIG_UPDATED
        -- also fires when the loadout is renamed or re-saved, which is when a
        -- set's name changes.
        ns:RegisterEvent("PLAYER_TALENT_UPDATE", self, ScheduleLoadoutCapture)
        ns:RegisterEvent("TRAIT_CONFIG_UPDATED", self, ScheduleLoadoutCapture)
        -- One handler for both jobs: the registry keeps a single handler per
        -- (event, token), so a second registration with the same token would
        -- replace the first and the spec ID would never be remembered.
        ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, function(event, ...)
            -- Remember the spec ID while the client can still answer for it; the
            -- logout capture needs it and cannot ask for it then. Handlers are
            -- called as handler(event, ...), so the payload starts after `event`.
            RememberCurrentSpec()
            FollowOnLogin(...)
        end)
        RepairSets()
        RepairSpecIDs()
        RememberCurrentSpec()

        ns:RegisterCommand("sync", "Alt sync templates", function(rest)
            local verb = type(rest) == "string" and rest:match("^%s*(%S*)") or ""
            verb = (verb or ""):lower()
            local restOfLine = type(rest) == "string" and rest:match("^%s*%S*%s*(.*)$") or nil

            if verb == "probe" then
                Sync:Probe()
            elseif verb == "save" then
                Save()
            elseif verb == "template" then
                Claim()
            elseif verb == "bars" then
                SetBars(restOfLine)
            elseif verb == "show" then
                Sync:Show()
            elseif verb == "diff" then
                Sync:Diff(restOfLine)
            elseif verb == "apply" then
                ApplyTemplate(restOfLine)
            elseif verb == "undo" then
                Undo()
            elseif verb == "follow" then
                ToggleFollow()
            elseif verb == "slots" then
                Sync:Slots()
            elseif verb == "roles" then
                Sync:Roles()
            elseif verb == "loadouts" then
                Sync:Loadouts()
            elseif verb == "mirror" then
                Sync:Mirror()
            elseif verb == "import" then
                Sync:Import(restOfLine)
            else
                PrintHelp()
            end
        end)
    end,
    OnDisable = function(self)
        -- Pending timers cannot be cancelled, so they are invalidated instead.
        epoch = epoch + 1
        capturePending = false
        ns:UnregisterAllEvents(self)
        ns:UnregisterCommand("sync")
    end,
})
