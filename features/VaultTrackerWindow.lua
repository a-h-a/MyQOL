-- features/VaultTrackerWindow.lua - the movable "who still needs vault work" list.
--
-- Built lazily on first use: nothing here runs at load time except defining the
-- module, which keeps the offline harness (no widget mocks) honest.

local addonName, ns = ...

local Window = {}
ns.VaultWindow = Window

local FRAME_NAME = "MyQolVaultFrame"
local WIDTH = 360
local ROW_HEIGHT = 34
local PADDING = 12
local MAX_ROWS = 14

local function ClassColor(class)
    local color = class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
    if color then
        return color.r or 1, color.g or 1, color.b or 1
    end
    return 1, 1, 1
end

local function SavePosition(frame)
    local db = ns.db and ns.db.vault
    if not db then
        return
    end

    local point, _, relativePoint, x, y = frame:GetPoint(1)
    db.window = {
        point = point,
        relativePoint = relativePoint,
        x = math.floor((x or 0) + 0.5),
        y = math.floor((y or 0) + 0.5),
    }
end

local function FormatCategories(row)
    local parts = {}
    for _, category in ipairs(row.categories) do
        local text = ("%s %d/%d"):format(category.label, category.unlocked, category.total)
        if not category.nextThreshold then
            text = "|cff33ff33" .. text .. "|r"
        elseif (category.nextProgress or 0) > 0 then
            text = "|cffffd100" .. text .. "|r"
        else
            text = "|cff888888" .. text .. "|r"
        end
        parts[#parts + 1] = text
    end
    return table.concat(parts, " |cff555555-|r ")
end

local function CreateRow(frame)
    local row = CreateFrame("Frame", nil, frame)
    row:SetHeight(ROW_HEIGHT)

    row.Name = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.Name:SetPoint("TOPLEFT", 0, 0)

    row.Badge = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.Badge:SetPoint("TOPRIGHT", 0, 0)
    row.Badge:SetJustifyH("RIGHT")

    row.Detail = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.Detail:SetPoint("TOPLEFT", 0, -15)
    row.Detail:SetPoint("RIGHT", 0, 0)
    row.Detail:SetJustifyH("LEFT")

    return row
end

function Window:Ensure()
    if self.frame then
        return self.frame
    end

    local frame = CreateFrame("Frame", FRAME_NAME, UIParent, "BackdropTemplate")
    frame:SetSize(WIDTH, 120)
    frame:SetFrameStrata("DIALOG")
    frame:SetClampedToScreen(true)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true,
        tileSize = 32,
        edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 },
    })
    frame:SetBackdropColor(0, 0, 0, 0.85)

    local position = ns.db and ns.db.vault and ns.db.vault.window
    if position and position.point then
        frame:SetPoint(position.point, UIParent, position.relativePoint or position.point,
            position.x or 0, position.y or 0)
    else
        frame:SetPoint("CENTER")
    end

    frame:SetScript("OnDragStart", function(this)
        this:StartMoving()
    end)
    frame:SetScript("OnDragStop", function(this)
        this:StopMovingOrSizing()
        SavePosition(this)
    end)

    frame.Title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    frame.Title:SetPoint("TOP", 0, -14)
    frame.Title:SetText("Great Vault")

    local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -4, -4)

    frame.Empty = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    frame.Empty:SetPoint("TOPLEFT", PADDING, -44)
    frame.Empty:SetText("No alts need attention.")

    frame.Footer = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    frame.Footer:SetPoint("BOTTOMLEFT", PADDING, PADDING)
    frame.Footer:SetJustifyH("LEFT")

    self.frame = frame
    self.rows = {}

    tinsert(UISpecialFrames, FRAME_NAME)
    return frame
end

function Window:Refresh()
    local frame = self:Ensure()
    local report = ns.VaultTracker:GetReport()

    local index = 0
    local shown = math.min(#report, MAX_ROWS)
    for position = 1, shown do
        local row = report[position]
        index = index + 1
        local widget = self.rows[index]
        if not widget then
            widget = CreateRow(frame)
            self.rows[index] = widget
        end

        widget:ClearAllPoints()
        widget:SetPoint("TOPLEFT", PADDING, -44 - (index - 1) * ROW_HEIGHT)
        widget:SetPoint("RIGHT", -PADDING, 0)

        local red, green, blue = ClassColor(row.class)
        widget.Name:SetFormattedText("|cff%02x%02x%02x%s|r  |cff888888%d|r",
            math.floor(red * 255), math.floor(green * 255), math.floor(blue * 255),
            row.name, row.ilvl)
        widget.Badge:SetText(row.claimable and "|cff33ff33reward ready|r" or "")
        widget.Detail:SetText(FormatCategories(row))
        widget:Show()
    end

    for hidden = index + 1, #self.rows do
        self.rows[hidden]:Hide()
    end

    if index == 0 then
        frame.Empty:SetText(report.stale > 0
            and "No alts need attention. Log into an alt to refresh its vault."
            or "No alts need attention.")
    else
        frame.Empty:SetText("")
    end

    local hidden = #report - shown
    local footer = {}
    if hidden > 0 then
        footer[#footer + 1] = ("%d more"):format(hidden)
    end
    if report.stale > 0 then
        footer[#footer + 1] = ("%d alt(s) not seen since the reset"):format(report.stale)
    end
    frame.Footer:SetText(#footer > 0 and ("|cff888888" .. table.concat(footer, " - ") .. "|r") or "")

    local footerHeight = #footer > 0 and 18 or 0
    frame:SetHeight(44 + index * ROW_HEIGHT + footerHeight + PADDING)
end

function Window:IsShown()
    return self.frame ~= nil and self.frame:IsShown()
end

function Window:Show()
    local frame = self:Ensure()
    self:Refresh()
    frame:Show()
end

function Window:Hide()
    if self.frame then
        self.frame:Hide()
    end
end

function Window:Toggle()
    if self:IsShown() then
        self:Hide()
    else
        self:Show()
    end
end
