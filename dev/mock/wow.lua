-- dev/mock/wow.lua - the smallest WoW client stand-in that can load this addon.
--
-- Only the API surface the addon actually touches is implemented. When a new
-- feature needs another function, add it here: a missing global fails loudly,
-- which is exactly what we want from a harness.

local Wow = {
    frames = {},
    messages = {},
}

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

function Wow.reset()
    Wow.frames = {}
    Wow.messages = {}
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
    }

    _G.GetBuildInfo = function()
        return "12.1.7", "71401", "Dec 10 2026", 120107
    end

    _G.UnitName = function()
        return "Tester"
    end

    _G.GetRealmName = function()
        return "TestRealm"
    end

    _G.SlashCmdList = {}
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
