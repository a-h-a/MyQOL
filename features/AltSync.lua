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

-- A spec change fires before the client has swapped the bars, so the capture
-- is deferred; capturing immediately would file the old spec's bars under the
-- new spec's key.
local SPEC_CAPTURE_DELAY = 2

local Sync = {}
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
    if value == nil then
        return "nil"
    end
    if Util.IsSecret(value) then
        return "|cffff5555secret|r"
    end
    return tostring(value)
end

-- The spec ID is a derived detail the client does not always answer for, so an
-- unknown one reads as "-" rather than "nil" or a literal 0, neither of which
-- tells the player whether anything is broken.
local function DescribeSpecID(value)
    if type(value) ~= "number" or value <= 0 then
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
                    if loadedOk and (loadedOrLoading == true or loaded == true) then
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
        if ok and active == true then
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

local function ActiveLoadout()
    local idOk, configID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    if not idOk or Util.IsSecret(configID) or type(configID) ~= "number" or configID <= 0 then
        return nil
    end

    local loadout = { configID = configID }
    local infoOk, info = Call(C_Traits and C_Traits.GetConfigInfo, configID)
    if not infoOk or type(info) ~= "table" then
        return loadout
    end

    if not Util.IsSecret(info.name) and type(info.name) == "string" and info.name ~= "" then
        loadout.name = info.name
    end

    loadout.savedLoadout = IsSavedLoadout(configID)
    if loadout.savedLoadout and not Util.IsSecret(info.usesSharedActionBars)
        and type(info.usesSharedActionBars) == "boolean" then
        loadout.sharedBars = info.usesSharedActionBars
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
    return name .. (loadout.sharedBars and " (shared bars)" or " (own bars)")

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

-- Set while a loadout sweep is loading configs itself. The sweep owns the
-- captures it makes: the deferred capture a talent update schedules would read
-- the bars before the client has swapped the new set in.
local sweeping = false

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

--------------------------------------------------------------------------
-- Saved data
--
-- db.sync = {
--   owners    = { [classFile] = charKey },            -- who owns the template
--   templates = { [classFile] = { [specIndex] = { [setKey] = record } } },
--   specIDs   = { [classFile] = { [specIndex] = specID } },
--   follow    = { [charKey] = true },                 -- applies on login
--   undo      = { [charKey] = { bars, macros, at } }, -- what the last apply replaced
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
local function EachRecord(db, fn)
    for _, perClass in pairs(db.templates or {}) do
        for _, sets in pairs(perClass) do
            for key, record in pairs(sets or {}) do
                if type(record) == "table" and type(record.bars) == "table" then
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
            if type(value) == "table" and type(value.bars) == "table" then
                local key = SetKeyOf(value.loadout)
                value.setKey = key
                if type(value.loadout) == "table" and type(value.loadout.name) == "string" then
                    value.setName = value.setName or value.loadout.name
                end
                perClass[specIndex] = { [key] = value }
            elseif type(value) == "table" then
                for key, record in pairs(value) do
                    if type(record) == "table" and type(record.bars) == "table" then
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

-- Every synced slot, ascending, so a plan and a sweep walk the same list.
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

    if bookOk and inBook == true and not Util.IsSecret(inBook) then
        return "book"
    end
    if knownOk and known == true and not Util.IsSecret(known) then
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
        if ok and actionType ~= nil then
            if Util.IsSecret(actionType) or Util.IsSecret(id) or Util.IsSecret(subType) then
                stats.secret = stats.secret + 1
            else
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

                    -- The client answers this per slot, so an interrupt needs no
                    -- table of our own and no guess from cooldown length.
                    local interruptOk, isInterrupt = Call(
                        C_ActionBar and C_ActionBar.IsInterruptAction, slot)
                    if interruptOk and isInterrupt == true and not Util.IsSecret(isInterrupt) then
                        slots[slot].role = "interrupt"
                        stats.interrupts = stats.interrupts + 1
                    end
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
    if not ok or name == nil then
        return nil
    end
    if Util.IsSecret(name) or Util.IsSecret(icon) or Util.IsSecret(body) then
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
local function CaptureTalents(specIndex, specID)
    local activeOk, configID = Call(C_ClassTalents and C_ClassTalents.GetActiveConfigID)
    if not activeOk or configID == nil then
        return nil
    end

    local stringOk, importString = Call(C_Traits and C_Traits.GenerateImportString, configID)
    if not stringOk or type(importString) ~= "string" or importString == ""
        or Util.IsSecret(importString) then
        return nil
    end

    local versionOk, version = Call(C_Traits and C_Traits.GetLoadoutSerializationVersion)

    return {
        importString = importString,
        serializationVersion = versionOk and version or nil,
        configID = configID,
        specID = specID,
        specIndex = specIndex,
    }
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

    -- The spec can change while the sweep runs; a record filed under the wrong
    -- spec would be applied to bars it never described.
    if CurrentSpec() ~= specIndex then
        return nil, "spec changed while capturing"
    end

    -- Logout answers 0 for the spec, so the remembered ID covers that case and
    -- a live read is remembered for the next logout.
    local liveSpecID = SpecInfo(specIndex)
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

    local existing = sets[record.setKey]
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
        if record.loadout then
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
        record.previous = {
            capturedAt = existing.capturedAt,
            capturedBy = existing.capturedBy,
            source = existing.source,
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
    return db ~= nil and db.owners[classFile] == CharKey()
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
    local specID = SpecInfo(specIndex)
    if classFile and specIndex and specID then
        RememberSpecID(classFile, specIndex, specID)
    end
end

-- A spec change or a loadout load is reported before the bars are swapped, so
-- the capture waits for the client to settle; Capture() still re-checks the spec
-- it is writing. A sweep loads configs itself and captures at each step, so the
-- deferred capture stands aside while it runs.
local function WaitThenCapture(source)
    if type(C_Timer) ~= "table" or type(C_Timer.After) ~= "function" then
        return
    end
    if sweeping then
        return
    end

    C_Timer.After(SPEC_CAPTURE_DELAY, function()
        if sweeping then
            return
        end
        RememberCurrentSpec()
        CaptureIfOwner(source)
    end)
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
    for slot = 1, stats.total do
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
    local name = type(info) == "table" and info.name
    if name == nil or Util.IsSecret(name) then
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
        ns:Print(("  talents: import string %d chars"):format(#talents.importString))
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
    if InCombatLockdown and InCombatLockdown() then
        return false, "in combat"
    end
    if UnitHasVehicleUI and UnitHasVehicleUI("player") then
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
    if ok and cursorType ~= nil and not Util.IsSecret(cursorType) then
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
function Sync:Apply(record)
    local canWrite, reason = CanWrite()
    if not canWrite then
        return nil, reason
    end
    if type(record) ~= "table" or type(record.bars) ~= "table" then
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
        before = { bars = bars, macros = CaptureMacros(bars) },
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
    local function Newest(sets)
        local newest = 0
        for _, record in pairs(sets) do
            newest = math.max(newest, record.capturedAt or 0)
        end
        return newest
    end

    local function PrintSet(specIndex, sets, key, newest)
        local record = sets[key]
        local stale = (record.capturedAt or 0) < newest
        -- A record written before the signature existed shows "-" rather than
        -- a nil that reads like a bug; the next capture fills it in.
        local signature = record.signature or "-"
        ns:Print(("  spec %s (ID %s), %s: %d slots sig %s, %d macro(s), talents %s, loadout %s, captured %s%s"):format(
            Describe(specIndex), DescribeSpecID(record.specID), SetLabel(record, key),
            record.filled or 0, signature, #(record.macros or {}),
            record.talents and ("%d chars"):format(#record.talents.importString) or "|cffff5555none|r",
            DescribeLoadout(record.loadout),
            DescribeAge(record.capturedAt),
            stale and " |cffffaa00(stale)|r" or ""))
    end

    for _, specIndex in ipairs(specs) do
        local sets, keys = StoredSets(db, classFile, specIndex)
        local newest = Newest(sets)
        for _, key in ipairs(keys) do
            PrintSet(specIndex, sets, key, newest)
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
    db.owners[classFile] = charKey

    local record, message = Sync:Capture("manual")
    if not record then
        ns:Print("capture failed: " .. tostring(message))
        return
    end

    -- The loadout belongs in the report: bars captured on a loadout that keeps
    -- its own set describe that set, not the spec's. The set label is what an
    -- alt has to name, so it is printed here rather than left to be guessed.
    ns:Print(("spec %s: %s, %d slots, %d macro(s), talents %s, loadout %s, filed under %s"):format(
        Describe(record.specIndex), message, record.filled or 0, #(record.macros or {}),
        record.talents and ("%d chars"):format(#record.talents.importString) or "none",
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
        ns:Print("capture failed: " .. tostring(message))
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

    local report, reason = Sync:Apply(record)
    if not report then
        if not quiet then
            ns:Print("apply refused: " .. tostring(reason))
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

    -- The snapshot is applied through the same code path as a template, so it
    -- obeys the same combat and cursor rules.
    local before = { bars = snapshot.bars, macros = snapshot.macros }
    db.undo[charKey] = nil
    ApplyRecord(before, ("alt sync undo: bars as they were %s"):format(
        DescribeAge(snapshot.at)), { remember = false })
end

--------------------------------------------------------------------------
-- Sweeping the loadouts
--
-- Only the running config's bars can be read, so a set that is never loaded
-- cannot be captured: filling a set means running it for a moment. The sweep does
-- that for the template character — capture what is live, load each saved loadout
-- of the spec, capture that, and put the character back on the config it started
-- from. Talents change while it runs (free in retail, and restored), and the
-- signature printed at the start and at the end is the check that the bars came
-- back unchanged.
--
-- It is a deliberate command, never automatic: it changes the character's talents
-- and bars for a few seconds, and a feature that does that unasked is the kind of
-- thing that gets an addon deleted.
--------------------------------------------------------------------------

local function ConfigLabel(configID)
    local infoOk, info = Call(C_Traits and C_Traits.GetConfigInfo, configID)
    local name = infoOk and type(info) == "table" and not Util.IsSecret(info.name)
        and type(info.name) == "string" and info.name ~= "" and info.name or nil
    return ("config %s%s"):format(Describe(configID), name and (", \"" .. name .. "\"") or "")
end

-- The signature over the synced slots only, so "did the bars change" is a
-- comparison of two short strings. Same question `/mq sync slots` answers.
local function LiveSignature()
    local bars = {}
    for _, slot in ipairs(SyncedSlotList()) do
        bars[slot] = ReadSlotAction(slot)
    end
    return Signature(bars)
end

local function LoadConfigByID(configID)
    local ok, result, changeError = Call(C_ClassTalents and C_ClassTalents.LoadConfig, configID, true)
    if not ok then
        return false, "this client cannot load a talent config (C_ClassTalents.LoadConfig)"
    end
    if result == 0 then -- Enum.LoadConfigResult.Error
        return false, (changeError and tostring(changeError)) or "the client refused the switch"
    end
    return true, nil, result
end

-- Enum.LoadConfigResult: the client answers NoChangesNecessary when the loadout's
-- talents already match the running config, and then it commits nothing — no
-- talent change, and nothing to say the bars were swapped either. That is worth
-- its own line: it is the read that tells the player their loadouts do not
-- actually differ, rather than leaving an empty step in the report.
local LOAD_NO_CHANGES = 1

local SWEEP_POLL = 0.5
local SWEEP_TIMEOUT = 10

-- The client commits a loaded loadout asynchronously: the talent UI animates it,
-- and the spells land seconds later. Measured live, a switch was still in flight
-- after a two-second delay and its talent change arrived around four. Waiting for
-- the result instead of sleeping a fixed time is what turns that into a read.
local function WaitUntil(done, seconds, onFinished)
    local attempts = math.max(1, math.floor(seconds / SWEEP_POLL))

    local function tick(remaining)
        if done() then
            return onFinished(true)
        end
        if remaining <= 0 then
            return onFinished(false)
        end
        C_Timer.After(SWEEP_POLL, function()
            tick(remaining - 1)
        end)
    end

    tick(attempts)
end

-- Why a sweep must not run at all. Switching talents is a real write to the
-- character, so every reason to leave the client alone is a refusal up front
-- rather than a half-finished walk through the loadouts.
local function SweepRefusal(classFile)
    if not IsOwner(classFile) then
        return ("only the %s template sweeps its loadouts; /mq sync template here to take it over"):format(
            classFile)
    end
    if InCombatLockdown and InCombatLockdown() then
        return "cannot switch loadouts in combat"
    end

    local pageProblem = MainBarPageBlocker()
    if pageProblem then
        return "cannot read the bars while " .. pageProblem
    end

    local barHoldingAddon = BarHoldingAddon()
    if barHoldingAddon then
        return ("%s holds its own copy of the bars, so the live slots would say nothing about a loadout"):format(
            barHoldingAddon)
    end

    local changeOk, canChange, _, changeError = Call(C_ClassTalents and C_ClassTalents.CanChangeTalents)
    if changeOk and canChange == false then
        return "the client says talents cannot be changed now"
            .. (changeError and (": " .. tostring(changeError)) or "")
    end

    if type(C_ClassTalents) ~= "table" or type(C_ClassTalents.LoadConfig) ~= "function" then
        return "this client cannot switch loadouts (C_ClassTalents.LoadConfig)"
    end
    if type(C_ClassTalents.GetConfigIDsBySpecID) ~= "function" then
        return "this client cannot list talent loadouts (C_ClassTalents.GetConfigIDsBySpecID)"
    end
    return nil
end

local function SweepLoadouts()
    local db = Db()
    local classFile = ClassFile()
    local specIndex = CurrentSpec()
    if not db or not classFile or not specIndex then
        ns:Print("cannot identify this character")
        return
    end
    if sweeping then
        ns:Print("a sweep is already running")
        return
    end
    if type(C_Timer) ~= "table" or type(C_Timer.After) ~= "function" then
        ns:Print("this client cannot schedule the sweep (C_Timer.After)")
        return
    end

    local refusal = SweepRefusal(classFile)
    if refusal then
        ns:Print("sweep refused: " .. refusal)
        return
    end

    local specID = SpecInfo(specIndex)
    local idsOk, configIDs = Call(C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not idsOk or type(configIDs) ~= "table" then
        ns:Print("this client cannot list talent loadouts (C_ClassTalents.GetConfigIDsBySpecID)")
        return
    end

    -- The config to come back to. It is often not a saved loadout at all, which
    -- is the normal state of a character — and the client cannot switch back to
    -- one: measured live, LoadConfig on the unsaved working config answered Error,
    -- and the character was left on the last loadout the sweep had visited, with
    -- that loadout's talents committed. A running config that is not a saved
    -- loadout is therefore a refusal, not a risk to take.
    local activeOk, startID = Call(C_ClassTalents.GetActiveConfigID)
    if not activeOk or Util.IsSecret(startID) or type(startID) ~= "number" or startID <= 0 then
        ns:Print("cannot read the config this character is running, so there is nothing to switch back to")
        return
    end

    local savedStart = IsSavedLoadout(startID)
    if savedStart == false then
        ns:Print(("sweep refused: this character is running %s, which is not a saved loadout, and the client cannot switch back to an unsaved config. Activate a saved loadout in the talent UI (or save this layout as one) and sweep again"):format(
            ConfigLabel(startID)))
        return
    end
    if savedStart ~= true then
        ns:Print("sweep refused: this client cannot say whether the running config is a saved loadout")
        return
    end

    local ids = {}
    for _, configID in ipairs(configIDs) do
        if type(configID) == "number" and configID > 0 and configID ~= startID then
            ids[#ids + 1] = configID
        end
    end
    table.sort(ids)

    if #ids == 0 then
        ns:Print(("sweep: no other saved loadout for %s spec %s; the live bars are the only set"):format(
            classFile, Describe(specIndex)))
        return
    end

    local state = { ids = ids, index = 1, startID = startID, previous = nil }
    sweeping = true

    ns:Print(("sweep: %s spec %s, %d loadout(s) to visit; the live bars are captured first and %s is restored at the end"):format(
        classFile, Describe(specIndex), #ids, ConfigLabel(startID)))

    local finish, visit

    -- Restoring is unconditional: whatever went wrong, the character goes back to
    -- the config it was running, and the wait is for the client to finish the
    -- switch rather than for a fixed delay. The signature says whether the bars
    -- survived it.
    finish = function(failure)
        ns:Print(("  switching back to %s"):format(ConfigLabel(state.startID)))
        local loaded, reason = LoadConfigByID(state.startID)
        if not loaded then
            sweeping = false
            ns:Print(("  |cffff5555could not switch back: %s; pick %s in the talent UI and check the bars|r"):format(
                reason, ConfigLabel(state.startID)))
            return
        end

        WaitUntil(function()
            local ok, activeID = Call(C_ClassTalents.GetActiveConfigID)
            if ok and activeID == state.startID then
                return true
            end
            return LiveSignature() == state.startSignature
        end, SWEEP_TIMEOUT, function(back)
            sweeping = false
            local now = LiveSignature()
            if not back then
                ns:Print(("  |cffff5555the client did not get back to %s within %d s; pick it in the talent UI and check the bars|r"):format(
                    ConfigLabel(state.startID), SWEEP_TIMEOUT))
                return
            end
            ns:Print(("  back on %s: sig %s (%s at the start)%s"):format(
                ConfigLabel(state.startID), now, state.startSignature,
                now == state.startSignature and " - same bars" or " - |cffff5555the bars differ, check them|r"))
            if failure then
                ns:Print("  sweep stopped: " .. failure)
            else
                ns:Print(("  sweep done: %d set(s) captured"):format(state.captured or 0))
            end
        end)
    end

    visit = function()
        local configID = state.ids[state.index]
        if not configID then
            return finish(nil)
        end
        state.index = state.index + 1

        if InCombatLockdown and InCombatLockdown() then
            return finish("combat started")
        end

        local before = LiveSignature()
        local loaded, reason, result = LoadConfigByID(configID)
        if not loaded then
            ns:Print(("  %s: %s"):format(ConfigLabel(configID), reason))
            return visit()
        end

        -- Wait for the client to finish the load. Two signals, because the
        -- answers differ per case: the running config ID becomes the loadout, or
        -- the live bars changed. A loadout whose talents match the running config
        -- gets a shorter wait — it answered NoChangesNecessary, so the only thing
        -- that could still happen is a bar swap.
        local seconds = (result == LOAD_NO_CHANGES) and (SWEEP_POLL * 4) or SWEEP_TIMEOUT
        WaitUntil(function()
            local activeOk, activeID = Call(C_ClassTalents.GetActiveConfigID)
            return (activeOk and activeID == configID) or LiveSignature() ~= before
        end, seconds, function(switched)
            if not switched then
                ns:Print(("  %s: %s"):format(ConfigLabel(configID),
                    result == LOAD_NO_CHANGES
                        and "same talents as the running config, so the client committed nothing and the bars did not change - this loadout has no set of its own to capture"
                        or ("the client did not finish the switch within %d s, so there is nothing to read"):format(
                            SWEEP_TIMEOUT)))
                return visit()
            end

            local record, message = Sync:Capture("sweep")
            if not record then
                ns:Print(("  %s: capture refused: %s"):format(ConfigLabel(configID), tostring(message)))
                return visit()
            end

            local signature = record.signature or LiveSignature()
            local compared = ""
            if state.previous then
                compared = (signature == state.previous)
                    and " - same bars as the set before it, so this loadout shares them"
                    or " - different bars, so this loadout keeps its own set"
            end
            state.previous = signature
            state.captured = (state.captured or 0) + 1
            ns:Print(("  %s: %d slots, sig %s%s"):format(
                SetLabel(record, record.setKey), record.filled or 0, signature, compared))
            visit()
        end)
    end

    -- The live set first: it is the one the player actually fights with, and it is
    -- stored before anything is switched, so a refused switch cannot cost it.
    local record, message = Sync:Capture("sweep")
    if record then
        state.previous = record.signature or LiveSignature()
        state.captured = 1
        ns:Print(("  live %s: %d slots, sig %s"):format(
            SetLabel(record, record.setKey), record.filled or 0, state.previous))
    else
        ns:Print("  the live bars could not be captured: " .. tostring(message))
    end
    state.startSignature = state.previous or LiveSignature()

    visit()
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

local function FollowOnLogin()
    local db = Db()
    local classFile = ClassFile()
    local charKey = CharKey()
    if not db or not classFile or not charKey then
        return
    end
    if db.owners[classFile] == charKey or not db.follow[charKey] then
        return
    end

    C_Timer.After(FOLLOW_DELAY, function()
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

    local idsOk, configIDs = Call(C_ClassTalents and C_ClassTalents.GetConfigIDsBySpecID, specID)
    if not idsOk then
        ns:Print("this client cannot list talent loadouts (C_ClassTalents.GetConfigIDsBySpecID)")
        return
    end

    local active = ActiveLoadout()
    -- Two answers, and they are not the same question: GetActiveConfigID is the
    -- config the character is running, GetLastSelectedSavedConfigID is the saved
    -- loadout the talent UI had selected for this spec. Printing both, next to
    -- every loadout's ID, is what turns "which set am I looking at" into a read.
    local selectedOk, selectedID = Call(C_ClassTalents and C_ClassTalents.GetLastSelectedSavedConfigID, specID)
    if not selectedOk or Util.IsSecret(selectedID) or type(selectedID) ~= "number" or selectedID <= 0 then
        selectedID = nil
    end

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
        local infoOk, info = Call(C_Traits and C_Traits.GetConfigInfo, configID)
        local name, shared = "unnamed", nil
        if infoOk and type(info) == "table" then
            if not Util.IsSecret(info.name) and type(info.name) == "string" and info.name ~= "" then
                name = info.name
            end
            if not Util.IsSecret(info.usesSharedActionBars)
                and type(info.usesSharedActionBars) == "boolean" then
                shared = info.usesSharedActionBars
            end
        end

        local bars = "bar set unknown"
        if shared == true then
            bars = "shared bars"
            sharedBars = sharedBars + 1
        elseif shared == false then
            bars = "|cffffaa00own bars|r"
            ownBars = ownBars + 1
        end

        local current = (type(active) == "table" and active.configID == configID)
        local marker = current and " |cff66ccff(active)|r" or ""
        if not current and selectedID == configID then
            marker = " |cff66ccff(selected)|r"
        end
        ns:Print(("  %d. %s%s%s - %s"):format(index, name,
            type(configID) == "number" and (" [%d]"):format(configID) or "", marker, bars))
    end

    -- The client can have an active config that is not one of the saved
    -- loadouts, and the API it answers with is what a capture stamps, so say so
    -- instead of leaving a list with no marker on it.
    if type(active) == "table" then
        ns:Print(("  active now: config %d, %s%s"):format(
            active.configID, DescribeLoadout(active),
            active.savedLoadout == false and " - not in the list above" or ""))
    else
        ns:Print("  active now: the client did not name an active config")
    end
    ns:Print(("  selected saved loadout: %s"):format(
        selectedID and ("config %d"):format(selectedID) or "|cffffaa00none|r"))

    -- The running config is usually *not* one of these: saving a loadout makes a
    -- copy, and the copy only becomes the running config when it is loaded and
    -- the talents actually differ (an identical loadout answers
    -- Enum.LoadConfigResult.NoChangesNecessary and commits nothing). Saying
    -- "activate each of those" in that state would send the player hunting for a
    -- difference that cannot appear, so the two cases are worded apart.
    local onSavedLoadout = type(active) == "table" and active.savedLoadout == true
    if ownBars > 0 and onSavedLoadout then
        ns:Print(("  %d of %d saved loadout(s) keep their own bars, and one of them is running; a capture covers the live set only, so switch and save once per set"):format(
            ownBars, #configIDs))
    elseif ownBars > 0 then
        ns:Print(("  %d of %d saved loadout(s) keep their own bars, but the running config is none of them; a capture records whichever set is live, and /mq sync slots prints its signature"):format(
            ownBars, #configIDs))
    else
        ns:Print(("  every saved loadout shares the spec's one bar set (%d shared); nothing to capture twice"):format(
            sharedBars))
    end
end

local HELP = {
    "probe                - report whether bars, macros and talents are readable",
    "template             - make this character the template for its class",
    "save                 - capture the active spec now",
    "show                 - what is stored for this class, by set, and how old",
    "diff [set]           - what apply would change on this character",
    "apply [set]          - put this class's template on this character",
    "sweep                - on the template: capture the live bars, then load each saved loadout, capture it, and switch back",
    "undo                 - put back the bars the last apply replaced",
    "follow               - toggle applying the template on login",
    "roles                - where each template puts its interrupt",
    "bars                 - which bars a template covers (show, or set: 1 2 3)",
    "slots                - every action slot by bar, to match the UI to slot numbers",
    "loadouts             - this spec's talent loadouts and which bar set each uses",
}

local function PrintHelp()
    ns:Print("alt sync commands:")
    for _, line in ipairs(HELP) do
        ns:Print("  " .. line)
    end
    ns:Print("  the template covers the bars listed by /mq sync bars; talents are captured but not applied yet")
end

ns:NewFeature({
    name = FEATURE,
    title = "Alt sync",
    description = "Per-class bar, macro and talent templates",
    -- On by default so the probe and capture work without first finding the
    -- feature name.
    defaultEnabled = true,
    OnEnable = function(self)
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
        -- Remember the spec ID while the client can still answer for it; the
        -- logout capture needs it and cannot ask for it then.
        ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, RememberCurrentSpec)
        ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, FollowOnLogin)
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
            elseif verb == "sweep" then
                SweepLoadouts()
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
