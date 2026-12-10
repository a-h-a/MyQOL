-- features/ProfessionTrackerWindow.lua - movable concentration overview.
--
-- Same pattern as the vault window: built on first use, one row per alt and
-- profession, highest concentration first.

local addonName, ns = ...

local Window = {}
ns.ProfessionWindow = Window

local FRAME_NAME = "MyQolProfessionFrame"
local WIDTH = 380
local ROW_HEIGHT = 34
local PADDING = 12
-- 14 rows fit above the bottom of a 1080p screen; more is reported, not drawn.
local MAX_ROWS = 14

local function ClassColor(class)
    local color = class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
    if color then
        return color.r or 1, color.g or 1, color.b or 1
    end
    return 1, 1, 1
end

local function FormatDuration(seconds)
    if not seconds then
        return nil
    end
    if seconds < 60 then
        return "<1m"
    end

    local minutes = math.floor(seconds / 60)
    if minutes < 60 then
        return ("%dm"):format(minutes)
    end

    local hours = math.floor(minutes / 60)
    if hours < 24 then
        return ("%dh"):format(hours)
    end

    return ("%dd %dh"):format(math.floor(hours / 24), hours % 24)
end

local function SavePosition(frame)
    local db = ns.db and ns.db.professions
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

    local position = ns.db and ns.db.professions and ns.db.professions.window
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
    frame.Title:SetText("Professions")

    local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -4, -4)

    frame.Empty = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    frame.Empty:SetPoint("TOPLEFT", PADDING, -44)
    frame.Empty:SetText("No concentration recorded yet. Log into an alt.")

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
    local report = ns.ProfessionTracker:GetReport()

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
        widget.Name:SetFormattedText("|cff%02x%02x%02x%s|r  |cff888888%s|r",
            math.floor(red * 255), math.floor(green * 255), math.floor(blue * 255),
            row.name, row.profession)

        local eta = FormatDuration(row.secondsToFull)
        widget.Badge:SetText(row.capped
            and "|cff33ff33full|r"
            or (eta and ("|cff888888%s|r"):format(eta) or ""))

        widget.Detail:SetText(("%d/%d  (%d%%)"):format(row.current, row.max, row.percent))
        widget:Show()
    end

    for hidden = index + 1, #self.rows do
        self.rows[hidden]:Hide()
    end

    if index == 0 then
        frame.Empty:SetText("No concentration recorded yet. Log into an alt.")
    else
        frame.Empty:SetText("")
    end

    local hidden = #report - shown
    frame.Footer:SetText(hidden > 0
        and ("|cff888888%d more (log the rest of your alts in to see them)|r"):format(hidden)
        or "")

    frame:SetHeight(44 + index * ROW_HEIGHT + (hidden > 0 and 18 or 0) + PADDING)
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
