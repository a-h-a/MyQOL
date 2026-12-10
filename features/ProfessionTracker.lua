-- features/ProfessionTracker.lua - concentration across alts and professions.
--
-- Concentration is a per-character currency, so like the vault it can only be
-- learned while that character is logged in. Unlike weekly progress it keeps
-- regenerating, so a stored quantity is projected forward from the recharge
-- cycle until it reaches the cap.

local addonName, ns = ...

local Util = ns.Util

local FEATURE = "profession-tracker"

local Tracker = {}
ns.ProfessionTracker = Tracker

--------------------------------------------------------------------------
-- Saved data
--------------------------------------------------------------------------

local function GetDB()
    local db = ns.db
    if not db then
        return nil
    end

    db.professions = db.professions or {}
    db.professions.chars = db.professions.chars or {}
    return db.professions
end

-- Returns the skill lines this character actually has. Do NOT use
-- C_TradeSkillUI.GetAllProfessionTradeSkillLines here: that is every profession
-- variant in the game (Dragon Isles Alchemy, Khaz Algar Alchemy, Midnight
-- Alchemy, ...), which listed ten professions on a character with two.
local function GetProfessionLines()
    if type(GetProfessions) ~= "function" or type(GetProfessionInfo) ~= "function" then
        return {}
    end

    local slots = { GetProfessions() }
    local lines = {}

    for position = 1, 7 do
        local skillIndex = slots[position]
        if skillIndex then
            -- GetProfessionInfo: name, texture, rank, maxRank, numSpells,
            -- spellOffset, skillLine, ...
            local ok, _, _, _, _, _, _, skillLine = pcall(GetProfessionInfo, skillIndex)
            if ok and type(skillLine) == "number" and skillLine > 0 then
                lines[#lines + 1] = skillLine
            end
        end
    end

    return lines
end

-- "Midnight Alchemy" reads better as "Alchemy"; drop the expansion prefix the
-- API prepends, using the expansion name the API also returns.
local function ShortProfessionName(info)
    local name = info.professionName or tostring(info.professionID)
    local expansion = info.expansionName
    if type(expansion) == "string" and expansion ~= ""
        and name:sub(1, #expansion + 1) == expansion .. " " then
        return name:sub(#expansion + 2)
    end
    return name
end

local function ReadProfession(skillLineID)
    local getInfo = C_TradeSkillUI.GetProfessionInfoBySkillLineID
    local ok, info = pcall(getInfo, skillLineID)
    if not ok or type(info) ~= "table" or not info.professionID then
        return nil
    end

    local profession = {
        professionID = info.professionID,
        name = ShortProfessionName(info),
        skill = info.skillLevel or 0,
        maxSkill = info.maxSkillLevel or 0,
    }

    -- Gathering professions have no concentration currency; they are kept out
    -- of the snapshot entirely because the view is about concentration.
    local getCurrency = C_TradeSkillUI.GetConcentrationCurrencyID
    local currencyID = getCurrency and select(2, pcall(getCurrency, info.professionID)) or nil
    if type(currencyID) ~= "number" or currencyID == 0 then
        return nil
    end

    local currency = C_CurrencyInfo and C_CurrencyInfo.GetCurrencyInfo
        and select(2, pcall(C_CurrencyInfo.GetCurrencyInfo, currencyID)) or nil
    if type(currency) ~= "table" then
        return nil
    end

    local current = Util.SafeValue(currency.quantity)
    local max = Util.SafeValue(currency.maxQuantity)
    if type(current) ~= "number" or type(max) ~= "number" or max <= 0 then
        return nil
    end

    profession.currencyID = currencyID
    profession.current = current
    profession.max = max
    profession.rechargeAmount = Util.SafeValue(currency.rechargingAmountPerCycle) or 0
    profession.rechargeCycleSeconds = math.floor((Util.SafeValue(currency.rechargingCycleDurationMS) or 0) / 1000)
    profession.capturedAt = time()

    return profession
end

--------------------------------------------------------------------------
-- Snapshot of the current character
--------------------------------------------------------------------------

function Tracker:Scan()
    local db = GetDB()
    if not db then
        return nil
    end

    local name, realm = UnitName("player"), GetRealmName()
    if not name then
        return nil
    end

    local char = {
        name = name,
        realm = realm or "",
        class = select(2, UnitClass("player")),
        lastSeen = time(),
        professions = {},
    }

    local seen = {}
    for _, skillLineID in ipairs(GetProfessionLines()) do
        local profession = ReadProfession(skillLineID)
        if profession and not seen[profession.professionID] then
            seen[profession.professionID] = true
            char.professions[#char.professions + 1] = profession
        end
    end

    db.chars[name .. "-" .. char.realm] = char
    ns:Debug(("profession snapshot for %s (%d with concentration)"):format(name, #char.professions))
    return char
end

--------------------------------------------------------------------------
-- Projection and report (pure, so the harness can test it)
--------------------------------------------------------------------------

-- Concentration regenerates one `rechargeAmount` per cycle, so the stored
-- quantity stays usable days later instead of reporting a stale number.
function Tracker:Project(profession, now)
    local current = profession.current or 0
    local max = profession.max or 0
    local amount = profession.rechargeAmount or 0
    local cycle = profession.rechargeCycleSeconds or 0

    if amount <= 0 or cycle <= 0 or current >= max then
        return current
    end

    local capturedAt = profession.capturedAt or now
    local cycles = math.floor(math.max(0, now - capturedAt) / cycle)
    return math.min(max, current + cycles * amount)
end

local function BuildRows()
    local db = ns.db and ns.db.professions
    local rows = {}
    if not db or not db.chars then
        return rows
    end

    local now = time()
    for key, char in pairs(db.chars) do
        local professions = {}
        local bestPercent = -1

        for _, profession in ipairs(char.professions or {}) do
            local current = Tracker:Project(profession, now)
            local max = profession.max or 0
            if max > 0 then
                local percent = math.floor((current / max) * 100 + 0.5)
                professions[#professions + 1] = {
                    name = profession.name,
                    current = current,
                    max = max,
                    percent = percent,
                    capped = current >= max,
                }
                if percent > bestPercent then
                    bestPercent = percent
                end
            end
        end

        if #professions > 0 then
            rows[#rows + 1] = {
                key = key,
                name = char.name,
                realm = char.realm or "",
                class = char.class,
                lastSeen = char.lastSeen or 0,
                bestPercent = bestPercent,
                professions = professions,
            }
        end
    end

    -- One row per alt, fullest first: a capped profession is what needs a login.
    table.sort(rows, function(a, b)
        if a.bestPercent ~= b.bestPercent then
            return a.bestPercent > b.bestPercent
        end
        if a.name ~= b.name then
            return a.name < b.name
        end
        return a.realm < b.realm
    end)

    return rows
end

-- One row per character, with that character's professions in slot order.
function Tracker:GetReport()
    return BuildRows()
end

--------------------------------------------------------------------------
-- Feature registration
--------------------------------------------------------------------------

local function Refresh()
    if ns.ProfessionWindow and ns.ProfessionWindow:IsShown() then
        ns.ProfessionWindow:Refresh()
    end
end

ns:NewFeature({
    name = FEATURE,
    title = "Profession concentration",
    description = "Concentration per alt and profession, projected to the current time",
    defaultEnabled = true,
    OnEnable = function(self)
        ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, function()
            Tracker:Scan()
            Refresh()
        end)
        ns:RegisterEvent("SKILL_LINES_CHANGED", self, function()
            Tracker:Scan()
            Refresh()
        end)
        ns:RegisterEvent("CURRENCY_DISPLAY_UPDATE", self, function()
            Tracker:Scan()
            Refresh()
        end)
        ns:RegisterCommand("profs", "Concentration across alts", function()
            ns.ProfessionWindow:Toggle()
        end)

        Tracker:Scan()
    end,
    OnDisable = function(self)
        ns:UnregisterAllEvents(self)
        ns:UnregisterCommand("profs")
        if ns.ProfessionWindow then
            ns.ProfessionWindow:Hide()
        end
    end,
})
