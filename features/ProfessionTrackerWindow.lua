-- features/ProfessionTrackerWindow.lua - movable concentration overview.
--
-- One line per character: "<name>  Alchemy 785/1000 | Inscription 743/1000".
-- Highest concentration first, so a capped profession is at the top.

local addonName, ns = ...

local Window = {}
ns.ProfessionWindow = Window

local FRAME_NAME = "MyQolProfessionFrame"
local WIDTH = 470
local ROW_HEIGHT = 22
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

-- Numbers in green mean that profession is at the cap.
local function FormatRow(row)
    local red, green, blue = ClassColor(row.class)
    local parts = {}

    for _, profession in ipairs(row.professions) do
        local value = ("%d/%d"):format(profession.current, profession.max)
        if profession.capped then
            value = "|cff33ff33" .. value .. "|r"
        end
        parts[#parts + 1] = ("%s %s"):format(profession.name, value)
    end

    return ("|cff%02x%02x%02x%s|r  %s"):format(
        math.floor(red * 255), math.floor(green * 255), math.floor(blue * 255),
        row.name, table.concat(parts, " |cff555555| |r"))
end

local function CreateRow(frame)
    local row = CreateFrame("Frame", nil, frame)
    row:SetHeight(ROW_HEIGHT)

    row.Text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.Text:SetPoint("TOPLEFT", 0, 0)
    row.Text:SetPoint("RIGHT", 0, 0)
    row.Text:SetJustifyH("LEFT")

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
    frame.Empty:SetPoint("TOPLEFT", PADDING, -40)
    frame.Empty:SetText("No concentration recorded yet. Log into an alt, or run /mq profs debug.")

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
    local report, silent = ns.ProfessionTracker:GetReport()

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
        widget:SetPoint("TOPLEFT", PADDING, -40 - (index - 1) * ROW_HEIGHT)
        widget:SetPoint("RIGHT", -PADDING, 0)
        widget.Text:SetText(FormatRow(row))
        widget:Show()
    end

    for hidden = index + 1, #self.rows do
        self.rows[hidden]:Hide()
    end

    if index == 0 then
        frame.Empty:SetText("No concentration recorded yet. Log into an alt, or run /mq profs debug.")
    else
        frame.Empty:SetText("")
    end

    local hidden = #report - shown
    local footer = {}
    if hidden > 0 then
        footer[#footer + 1] = ("%d more (log the rest of your alts in to see them)"):format(hidden)
    end
    -- A character with nothing to show is not hidden without a trace: a read
    -- the client refused looks exactly like a gathering-only alt otherwise.
    if silent > 0 then
        footer[#footer + 1] = ("%d alt(s) recorded no concentration (/mq profs debug)"):format(silent)
    end

    frame.Footer:SetText(#footer > 0 and ("|cff888888" .. table.concat(footer, "  ") .. "|r") or "")
    frame:SetHeight(40 + index * ROW_HEIGHT + (#footer > 0 and 18 or 0) + PADDING)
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
