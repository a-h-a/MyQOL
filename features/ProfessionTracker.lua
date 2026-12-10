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

--------------------------------------------------------------------------
-- Which skill lines belong to this character
--
-- C_TradeSkillUI.GetProfessionInfoBySkillLineID answers for every profession
-- variant in the game (Dragon Isles Alchemy, Khaz Algar Alchemy, Midnight
-- Alchemy, ...), so a list built straight from
-- C_TradeSkillUI.GetAllProfessionTradeSkillLines() shows every expansion on a
-- character with two professions. Two independent sources narrow it down, and
-- either one can be unreadable to addon code (12.x hands back secret values
-- for some client data), so Scan() tries them in turn and keeps the first
-- source that yields professions.
--------------------------------------------------------------------------

-- Reads one member of an API table. Indexing such a table can raise when the
-- client hands back secret values, so no field access happens unguarded.
local function Field(info, key)
    if Util.IsSecret(info) or type(info) ~= "table" then
        return nil
    end

    local ok, value = pcall(function()
        return info[key]
    end)
    if not ok then
        return nil
    end

    return (Util.SafeValue(value))
end

local function CurrentExpansionName()
    if type(GetExpansionLevel) ~= "function" or type(GetExpansionName) ~= "function" then
        return nil
    end

    local ok, name = pcall(function()
        return GetExpansionName(GetExpansionLevel())
    end)
    if not ok or Util.IsSecret(name) or type(name) ~= "string" or name == "" then
        return nil
    end

    return name
end

-- "Midnight Alchemy" reads better as "Alchemy"; the API prefixes the variant
-- with the expansion it belongs to and also returns that expansion name.
local function ShortName(name, expansion)
    if Util.IsSecret(name) or type(name) ~= "string" then
        return nil
    end

    if type(expansion) == "string" and expansion ~= ""
        and name:sub(1, #expansion + 1) == expansion .. " " then
        return name:sub(#expansion + 2)
    end

    return name
end

-- 12.x numbers the profession slots from 7 up (GetProfessions returns 7, 8, ...
-- for the two primary professions), not from 1, so the literal sweep runs past
-- the old five slots. Reading literals at all avoids passing a secret value
-- into a client function, which the client refuses to addon code.
local MAX_SLOTS = 14

-- Appends the skill lines behind `indices` to `lines`, skipping duplicates.
-- GetProfessionInfo: name, texture, rank, maxRank, numSpells, spellOffset,
-- skillLine, ...
local function SlotLinesFrom(indices, lines, seen)
    for _, skillIndex in ipairs(indices) do
        if not Util.IsSecret(skillIndex) then
            local ok, _, _, _, _, _, _, skillLine = pcall(GetProfessionInfo, skillIndex)
            if ok and not Util.IsSecret(skillLine) and type(skillLine) == "number"
                and skillLine > 0 and not seen[skillLine] then
                seen[skillLine] = true
                lines[#lines + 1] = skillLine
            end
        end
    end

    return lines
end

-- The character's own professions, from the literal slot indices plus whatever
-- the client names. Both are needed: a secret index cannot be passed on, and a
-- client that renumbers the slots would otherwise be missed.
local function SlotLines()
    if type(GetProfessionInfo) ~= "function" then
        return {}
    end

    local lines, seen = {}, {}

    local literal = {}
    for position = 1, MAX_SLOTS do
        literal[position] = position
    end
    SlotLinesFrom(literal, lines, seen)

    if type(GetProfessions) == "function" then
        local ok, prof1, prof2, prof3, prof4, prof5 = pcall(GetProfessions)
        if ok then
            SlotLinesFrom({ prof1, prof2, prof3, prof4, prof5 }, lines, seen)
        end
    end

    return lines
end

-- Every profession variant the character has trained, in any expansion, with
-- the fields that tell the expansions apart.
local function TrainedVariants()
    local getAll = C_TradeSkillUI and C_TradeSkillUI.GetAllProfessionTradeSkillLines
    local getInfo = C_TradeSkillUI and C_TradeSkillUI.GetProfessionInfoBySkillLineID
    if type(getAll) ~= "function" or type(getInfo) ~= "function" then
        return {}
    end

    local ok, all = pcall(getAll)
    if not ok or type(all) ~= "table" then
        return {}
    end

    local variants = {}
    for _, skillLineID in ipairs(all) do
        if not Util.IsSecret(skillLineID) and type(skillLineID) == "number" then
            local infoOk, info = pcall(getInfo, skillLineID)
            local skill = infoOk and Field(info, "skillLevel") or nil
            -- An untrained variant sits at skill 0, which is how the game-wide
            -- list is cut down to this character's professions.
            if type(skill) == "number" and skill > 0 then
                local expansion = Field(info, "expansionName")
                local name = Field(info, "professionName")
                variants[#variants + 1] = {
                    skillLineID = skillLineID,
                    name = name,
                    expansion = expansion,
                    short = ShortName(name, expansion) or tostring(skillLineID),
                }
            end
        end
    end

    return variants
end

-- Variants of the expansion the player is in: one line per profession the
-- character has, and no rows left over from earlier expansions.
local function CurrentExpansionLines()
    local expansion = CurrentExpansionName()
    if not expansion then
        return {}
    end

    local lines = {}
    for _, variant in ipairs(TrainedVariants()) do
        if variant.expansion == expansion then
            lines[#lines + 1] = variant.skillLineID
        end
    end

    return lines
end

-- Last resort when the expansion is unknown: one line per profession, keeping
-- the highest skill line ID, which is the variant added most recently.
local function NewestVariantLines()
    local order, chosen = {}, {}
    for _, variant in ipairs(TrainedVariants()) do
        local existing = chosen[variant.short]
        if not existing then
            order[#order + 1] = variant.short
            chosen[variant.short] = variant
        elseif variant.skillLineID > existing.skillLineID then
            chosen[variant.short] = variant
        end
    end

    local lines = {}
    for _, key in ipairs(order) do
        lines[#lines + 1] = chosen[key].skillLineID
    end

    return lines
end

local Strategies = {
    { name = "character slots", lines = SlotLines },
    { name = "current expansion", lines = CurrentExpansionLines },
    { name = "newest variant", lines = NewestVariantLines },
}

local function ReadProfession(skillLineID)
    local getInfo = C_TradeSkillUI and C_TradeSkillUI.GetProfessionInfoBySkillLineID
    if type(getInfo) ~= "function" then
        return nil
    end

    local ok, info = pcall(getInfo, skillLineID)
    if not ok or type(info) ~= "table" or Util.IsSecret(info) then
        return nil
    end

    local professionID = Field(info, "professionID")
    if type(professionID) ~= "number" then
        return nil
    end

    local skill = Field(info, "skillLevel")
    local maxSkill = Field(info, "maxSkillLevel")

    local profession = {
        professionID = professionID,
        name = ShortName((Field(info, "professionName")), (Field(info, "expansionName")))
            or tostring(professionID),
        skill = type(skill) == "number" and skill or 0,
        maxSkill = type(maxSkill) == "number" and maxSkill or 0,
    }

    -- Gathering professions have no concentration currency; they are kept out
    -- of the snapshot entirely because the view is about concentration.
    local getCurrency = C_TradeSkillUI.GetConcentrationCurrencyID
    local currencyID = getCurrency and select(2, pcall(getCurrency, professionID)) or nil
    if Util.IsSecret(currencyID) or type(currencyID) ~= "number" or currencyID == 0 then
        return nil
    end

    local getCurrencyInfo = C_CurrencyInfo and C_CurrencyInfo.GetCurrencyInfo
    local currency = getCurrencyInfo and select(2, pcall(getCurrencyInfo, currencyID)) or nil
    if type(currency) ~= "table" or Util.IsSecret(currency) then
        return nil
    end

    local current = (Util.SafeValue(currency.quantity))
    local max = (Util.SafeValue(currency.maxQuantity))
    if type(current) ~= "number" or type(max) ~= "number" or max <= 0 then
        return nil
    end

    local rechargeAmount = (Util.SafeValue(currency.rechargingAmountPerCycle))
    local rechargeCycle = (Util.SafeValue(currency.rechargingCycleDurationMS))

    profession.currencyID = currencyID
    profession.current = current
    profession.max = max
    profession.rechargeAmount = type(rechargeAmount) == "number" and rechargeAmount or 0
    profession.rechargeCycleSeconds = type(rechargeCycle) == "number"
        and math.floor(rechargeCycle / 1000) or 0
    profession.capturedAt = time()

    return profession
end

local function ReadProfessions(lines)
    local professions, seen = {}, {}
    for _, skillLineID in ipairs(lines) do
        local profession = ReadProfession(skillLineID)
        if profession and not seen[profession.professionID] then
            seen[profession.professionID] = true
            professions[#professions + 1] = profession
        end
    end

    return professions
end

--------------------------------------------------------------------------
-- Snapshot of the current character
--------------------------------------------------------------------------

-- Which source produced the last snapshot; the debug command reports it.
Tracker.lastStrategy = nil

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

    Tracker.lastStrategy = nil
    -- A source that returned skill lines shows the client answered; it just
    -- answered without concentration (gathering professions, or unreadable
    -- profession info). Only a source that returned nothing at all is a read
    -- failure worth preserving the previous snapshot for.
    local answered = false
    for _, strategy in ipairs(Strategies) do
        local lines = strategy.lines()
        if #lines > 0 then
            answered = true
            local professions = ReadProfessions(lines)
            if #professions > 0 then
                char.professions = professions
                Tracker.lastStrategy = strategy.name
                break
            end
        end
    end

    local key = name .. "-" .. char.realm
    local previous = db.chars[key]
    local previousCount = previous and previous.professions and #previous.professions or 0

    if #char.professions == 0 and previousCount > 0 then
        -- A good snapshot is never replaced by an empty one: an empty read is
        -- far more often a client that answered before its currency data was
        -- ready than a character that unlearned every profession.
        char.professions = previous.professions
        ns:Debug(("no concentration readable for %s, keeping %d stored")
            :format(name, previousCount))
    elseif #char.professions == 0 then
        ns:Debug(answered and ("no concentration for %s"):format(name)
            or ("no profession source answered for %s"):format(name))
    else
        ns:Debug(("profession snapshot for %s (%d with concentration, via %s)")
            :format(name, #char.professions, tostring(Tracker.lastStrategy)))
    end

    db.chars[key] = char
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

-- Returns the rows to draw plus the number of recorded characters that have
-- no concentration to show (gathering only, or a read the client refused), so
-- the window can say so instead of hiding them.
local function BuildRows()
    local db = ns.db and ns.db.professions
    local rows = {}
    local silent = 0
    if not db or not db.chars then
        return rows, silent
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
        else
            silent = silent + 1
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

    return rows, silent
end

-- One row per character, with that character's professions in slot order.
-- The second return value counts characters stored without concentration.
function Tracker:GetReport()
    return BuildRows()
end

--------------------------------------------------------------------------
-- Diagnostics
--
-- /myqol profs debug prints the API chain behind a snapshot. The client
-- changes which values addon code may read between builds, so when the window
-- is empty this says which step lost the data.
--------------------------------------------------------------------------

-- Never let a secret reach tostring: doing so raises and would hide the very
-- information this command exists to show.
local function Describe(value)
    if Util.IsSecret(value) then
        return "<secret>"
    end
    if value == nil then
        return "nil"
    end
    if type(value) == "table" then
        return "<table>"
    end
    return tostring(value)
end

-- "3h ago" reads better than an epoch in a chat dump.
local function DescribeAge(lastSeen)
    if type(lastSeen) ~= "number" then
        return "never"
    end

    local seconds = time() - lastSeen
    if seconds < 60 then
        return "just now"
    end
    if seconds < 3600 then
        return ("%dm ago"):format(math.floor(seconds / 60))
    end
    return ("%dh ago"):format(math.floor(seconds / 3600))
end

local function DescribeCurrency(professionID)
    local getCurrencyID = C_TradeSkillUI and C_TradeSkillUI.GetConcentrationCurrencyID
    if type(getCurrencyID) ~= "function" then
        return "no GetConcentrationCurrencyID"
    end

    local ok, currencyID = pcall(getCurrencyID, professionID)
    if not ok then
        return "currency id error: " .. Describe(currencyID)
    end
    if Util.IsSecret(currencyID) then
        return "<secret currency id>"
    end
    if type(currencyID) ~= "number" or currencyID == 0 then
        return "no concentration currency"
    end

    local getCurrencyInfo = C_CurrencyInfo and C_CurrencyInfo.GetCurrencyInfo
    local infoOk, currency = false, nil
    if type(getCurrencyInfo) == "function" then
        infoOk, currency = pcall(getCurrencyInfo, currencyID)
    end
    if not infoOk or type(currency) ~= "table" then
        return ("currency %s: unreadable"):format(tostring(currencyID))
    end

    return ("currency %s: %s/%s"):format(tostring(currencyID),
        Describe((Field(currency, "quantity"))), Describe((Field(currency, "maxQuantity"))))
end

local function DescribeProfessionInfo(skillLineID)
    local getInfo = C_TradeSkillUI and C_TradeSkillUI.GetProfessionInfoBySkillLineID
    if type(getInfo) ~= "function" then
        return "no GetProfessionInfoBySkillLineID"
    end

    local ok, info = pcall(getInfo, skillLineID)
    if not ok then
        return "error: " .. Describe(info)
    end
    if type(info) ~= "table" or Util.IsSecret(info) then
        return "no info"
    end

    return ("professionID %s, expansion %s, skill %s, %s"):format(
        Describe((Field(info, "professionID"))), Describe((Field(info, "expansionName"))),
        Describe((Field(info, "skillLevel"))), DescribeCurrency((Field(info, "professionID"))))
end

function Tracker:PrintDebug()
    ns:Print("concentration diagnostics")

    local levelOk, level = false, nil
    if type(GetExpansionLevel) == "function" then
        levelOk, level = pcall(GetExpansionLevel)
    end
    ns:Print(("  expansion: %s (level %s)"):format(
        Describe(CurrentExpansionName()), levelOk and Describe(level) or "unknown"))

    local _, prof1, prof2, prof3, prof4, prof5 = false, nil, nil, nil, nil, nil
    if type(GetProfessions) == "function" then
        _, prof1, prof2, prof3, prof4, prof5 = pcall(GetProfessions)
    end
    ns:Print(("  GetProfessions: %s, %s, %s, %s, %s"):format(
        Describe(prof1), Describe(prof2), Describe(prof3), Describe(prof4), Describe(prof5)))

    local position = 0
    for _, skillIndex in ipairs({ prof1, prof2, prof3, prof4, prof5 }) do
        position = position + 1

        local infoOk, name, _, rank, maxRank, _, _, skillLine = false, nil, nil, nil, nil, nil, nil, nil
        if type(GetProfessionInfo) == "function" then
            infoOk, name, _, rank, maxRank, _, _, skillLine = pcall(GetProfessionInfo, skillIndex)
        end
        ns:Print(("  slot %d: %s rank %s/%s skillLine %s"):format(
            position, Describe(name), Describe(rank), Describe(maxRank), Describe(skillLine)))

        if infoOk then
            ns:Print("    " .. DescribeProfessionInfo(skillLine))
        end
    end

    local variants = TrainedVariants()
    ns:Print(("  trained variants in the game-wide list: %d"):format(#variants))
    for _, variant in ipairs(variants) do
        local infoOk, info = pcall(C_TradeSkillUI.GetProfessionInfoBySkillLineID, variant.skillLineID)
        local professionID = infoOk and Field(info, "professionID") or nil
        ns:Print(("    %s %s [%s] %s"):format(Describe(variant.skillLineID),
            Describe(variant.name), Describe(variant.expansion), DescribeCurrency(professionID)))
    end

    for _, strategy in ipairs(Strategies) do
        ns:Print(("  source '%s': %d skill lines"):format(strategy.name, #strategy.lines()))
    end
    ns:Print(("  last snapshot from: %s"):format(tostring(Tracker.lastStrategy or "none")))

    -- What the saved variables hold, so "nothing stored" and "stored but not
    -- shown" can be told apart from the output.
    local db = ns.db and ns.db.professions
    local stored = {}
    for key, char in pairs((db and db.chars) or {}) do
        stored[#stored + 1] = ("%s: %d profession(s), last seen %s"):format(
            key, #(char.professions or {}), DescribeAge(char.lastSeen))
    end
    table.sort(stored)
    ns:Print(("  stored characters: %d"):format(#stored))
    for _, line in ipairs(stored) do
        ns:Print("    " .. line)
    end
end

--------------------------------------------------------------------------
-- Feature registration
--------------------------------------------------------------------------

local function Refresh()
    if ns.ProfessionWindow and ns.ProfessionWindow:IsShown() then
        ns.ProfessionWindow:Refresh()
    end
end

local function ScanAndRefresh()
    local char = Tracker:Scan()
    Refresh()
    return char
end

-- Logging into a character other than the first one of the session only ever
-- reaches the tracker through PLAYER_ENTERING_WORLD, and the client can fire
-- that before it answers for professions. One delayed retry covers the
-- ordering; without it the alt is never recorded and the report keeps showing
-- the character the addon was enabled on.
local RETRY_SECONDS = 3

local function ScanOnLogin()
    local char = ScanAndRefresh()
    if not char or #char.professions > 0 then
        return
    end
    if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
        C_Timer.After(RETRY_SECONDS, ScanAndRefresh)
    end
end

ns:NewFeature({
    name = FEATURE,
    title = "Profession concentration",
    description = "Concentration per alt and profession, projected to the current time",
    defaultEnabled = true,
    OnEnable = function(self)
        ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, ScanOnLogin)
        ns:RegisterEvent("SKILL_LINES_CHANGED", self, function()
            ScanAndRefresh()
        end)
        ns:RegisterEvent("CURRENCY_DISPLAY_UPDATE", self, function()
            ScanAndRefresh()
        end)
        ns:RegisterCommand("profs", "Concentration across alts (debug for diagnostics)",
            function(rest)
                local verb = type(rest) == "string" and rest:match("^%s*(%S*)") or ""
                if verb == "debug" then
                    Tracker:PrintDebug()
                elseif ns.ProfessionWindow:IsShown() then
                    ns.ProfessionWindow:Hide()
                else
                    -- Whatever character the player is on can be read right
                    -- now, so opening the panel captures it first.
                    ScanAndRefresh()
                    ns.ProfessionWindow:Show()
                end
            end)

        ScanOnLogin()
    end,
    OnDisable = function(self)
        ns:UnregisterAllEvents(self)
        ns:UnregisterCommand("profs")
        if ns.ProfessionWindow then
            ns.ProfessionWindow:Hide()
        end
    end,
})
