-- features/VaultTracker.lua - Great Vault progress for every alt.
--
-- The client only reports the logged-in character, so an alt is only known
-- because it logged in and wrote its snapshot into account-wide saved
-- variables. Everything here is therefore explicitly "as of that login".

local addonName, ns = ...

local Util = ns.Util

local FEATURE = "vault-tracker"

-- Stored in saved variables, so these keys must stay stable even if Blizzard
-- renumbers the enum.
local CATEGORY_ORDER = { "raid", "dungeon", "delves", "pvp" }
local CATEGORY_LABEL = {
    raid = "Raid",
    dungeon = "Dungeons",
    delves = "Delves",
    pvp = "PvP",
}

local Tracker = {}
ns.VaultTracker = Tracker

--------------------------------------------------------------------------
-- Saved data
--------------------------------------------------------------------------

local function GetDB()
    local db = ns.db
    if not db then
        return nil
    end

    db.vault = db.vault or {}
    db.vault.chars = db.vault.chars or {}
    db.vault.weekResetAt = db.vault.weekResetAt or 0
    return db.vault
end

-- End of the current reset period, used as the week identity so snapshots from
-- different weeks can never be confused for each other.
local function CurrentWeekReset()
    local remaining = C_DateAndTime and C_DateAndTime.GetSecondsUntilWeeklyReset
        and C_DateAndTime.GetSecondsUntilWeeklyReset()
    if type(remaining) ~= "number" then
        return 0
    end
    return time() + remaining
end

local function CategoryByType()
    local types = Enum and Enum.WeeklyRewardChestThresholdType
    if not types then
        return {}
    end

    return {
        [types.Raid] = "raid",
        [types.Activities] = "dungeon",
        [types.World] = "delves",
        [types.RankedPvP] = "pvp",
    }
end

local function ReadActivities()
    local getActivities = C_WeeklyRewards and C_WeeklyRewards.GetActivities
    if type(getActivities) ~= "function" then
        return {}
    end

    local ok, activities = pcall(getActivities)
    if not ok or type(activities) ~= "table" then
        return {}
    end
    return activities
end

local function CallFlag(name)
    local call = C_WeeklyRewards and C_WeeklyRewards[name]
    if type(call) ~= "function" then
        return false
    end

    local ok, value = pcall(call)
    return ok and value and true or false
end

--------------------------------------------------------------------------
-- Snapshot of the current character
--------------------------------------------------------------------------

function Tracker:Scan()
    local db = GetDB()
    if not db then
        return nil
    end

    local weekResetAt = CurrentWeekReset()
    if weekResetAt ~= 0 then
        db.weekResetAt = weekResetAt
    end

    local name, realm = UnitName("player"), GetRealmName()
    if not name then
        return nil
    end

    local ilvl = GetAverageItemLevel and GetAverageItemLevel() or 0
    if Util.IsSecret(ilvl) then
        ilvl = 0
    end

    local char = {
        name = name,
        realm = realm or "",
        class = select(2, UnitClass("player")),
        ilvl = math.floor((tonumber(ilvl) or 0) + 0.5),
        week = db.weekResetAt,
        lastSeen = time(),
        slots = {},
        hasRewards = CallFlag("HasAvailableRewards"),
    }
    char.claimable = char.hasRewards and CallFlag("AreRewardsForCurrentRewardPeriod")

    local categories = CategoryByType()
    for _, activity in ipairs(ReadActivities()) do
        local category = categories[activity.type]
        -- Secret or malformed progress is dropped rather than formatted; the
        -- character simply shows less information instead of erroring.
        local progress = Util.SafeValue(activity.progress)
        local threshold = Util.SafeValue(activity.threshold)
        if category and type(progress) == "number" and type(threshold) == "number" then
            char.slots[#char.slots + 1] = {
                category = category,
                index = activity.index,
                progress = progress,
                threshold = threshold,
            }
        end
    end

    db.chars[name .. "-" .. char.realm] = char
    ns:Debug(("vault snapshot for %s (%d slots)"):format(name, #char.slots))
    return char
end

--------------------------------------------------------------------------
-- Report (pure view over saved data, so it is testable offline)
--------------------------------------------------------------------------

local function BuildCategories(char)
    local byKey = {}
    local categories = {}

    for _, slot in ipairs(char.slots or {}) do
        local category = byKey[slot.category]
        if not category then
            category = {
                key = slot.category,
                label = CATEGORY_LABEL[slot.category] or slot.category,
                unlocked = 0,
                total = 0,
            }
            byKey[slot.category] = category
            categories[#categories + 1] = category
        end

        category.total = category.total + 1
        local progress = slot.progress or 0
        local threshold = slot.threshold or 0

        if progress >= threshold then
            category.unlocked = category.unlocked + 1
        elseif not category.nextProgress or threshold < category.nextThreshold then
            -- Cheapest unfinished slot is the one worth filling next.
            category.nextProgress = progress
            category.nextThreshold = threshold
        end
    end

    table.sort(categories, function(a, b)
        local orderA, orderB = 99, 99
        for index, key in ipairs(CATEGORY_ORDER) do
            if key == a.key then orderA = index end
            if key == b.key then orderB = index end
        end
        return orderA < orderB
    end)

    return categories
end

local function BuildRow(key, char, weekResetAt)
    if type(char) ~= "table" or not char.name then
        return nil
    end

    local row = {
        key = key,
        name = char.name,
        realm = char.realm or "",
        class = char.class,
        ilvl = char.ilvl or 0,
        lastSeen = char.lastSeen or 0,
        stale = (char.week or 0) ~= weekResetAt,
        claimable = false,
        categories = BuildCategories(char),
        pending = {},
    }

    -- A reward from a past reset is gone, so only current-week data counts.
    row.claimable = not row.stale and char.claimable and true or false

    for _, category in ipairs(row.categories) do
        if category.nextThreshold and (category.nextProgress or 0) > 0 then
            row.pending[#row.pending + 1] = category
        end
    end

    row.needsAction = row.claimable or #row.pending > 0
    return row
end

-- Returns the alts that still need work, claim-ready first, plus a count of
-- alts whose stored snapshot predates the current reset.
function Tracker:GetReport()
    local db = ns.db and ns.db.vault
    local rows = { stale = 0 }
    if not db or not db.chars then
        return rows
    end

    for key, char in pairs(db.chars) do
        local row = BuildRow(key, char, db.weekResetAt or 0)
        if row then
            if row.stale then
                rows.stale = rows.stale + 1
            elseif row.needsAction then
                rows[#rows + 1] = row
            end
        end
    end

    table.sort(rows, function(a, b)
        if a.claimable ~= b.claimable then
            return a.claimable
        end
        if a.name ~= b.name then
            return a.name < b.name
        end
        return a.realm < b.realm
    end)

    return rows
end

--------------------------------------------------------------------------
-- Feature registration
--------------------------------------------------------------------------

local function Refresh()
    if ns.VaultWindow and ns.VaultWindow:IsShown() then
        ns.VaultWindow:Refresh()
    end
end

local function ScanAndRefresh()
    Tracker:Scan()
    Refresh()
end

local feature = ns:NewFeature({
    name = FEATURE,
    title = "Great Vault tracker",
    description = "Remembers each alt's vault progress and flags what needs doing",
    defaultEnabled = true,
    OnEnable = function(self)
        ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, ScanAndRefresh)
        ns:RegisterEvent("WEEKLY_REWARDS_UPDATE", self, ScanAndRefresh)
        ns:RegisterCommand("vault", "Alts that still need vault work", function()
            if ns.VaultWindow:IsShown() then
                ns.VaultWindow:Hide()
            else
                -- Only the first login of a session reaches OnEnable, so read
                -- the character the player is on whenever the panel opens.
                ScanAndRefresh()
                ns.VaultWindow:Show()
            end
        end)

        ScanAndRefresh()
    end,
    OnDisable = function(self)
        ns:UnregisterAllEvents(self)
        ns:UnregisterCommand("vault")
        if ns.VaultWindow then
            ns.VaultWindow:Hide()
        end
    end,
})
