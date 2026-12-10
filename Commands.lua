-- Commands.lua - slash command front end.
-- Built-in verbs live here; features register their own through Core, so
-- anything state-changing still goes through the same dispatch path.

local addonName, ns = ...

local builtinHelp = {
    "  list                 - features and their state",
    "  enable <feature>     - turn a feature on",
    "  disable <feature>    - turn a feature off",
    "  toggle <feature>     - flip a feature",
    "  on | off             - master switch",
    "  debug                - toggle debug output",
    "  reset                - restore defaults",
}

local function PrintHelp()
    ns:Print("commands:")
    for _, line in ipairs(builtinHelp) do
        ns:Print(line)
    end

    local featureCommands = ns:GetCommands()
    local verbs = {}
    for verb in pairs(featureCommands) do
        verbs[#verbs + 1] = verb
    end
    table.sort(verbs)

    for _, verb in ipairs(verbs) do
        local command = featureCommands[verb]
        ns:Print(("  %-20s - %s"):format(verb, command.help))
    end
end

local function PrintList()
    local features = ns:GetFeatures()
    if #features == 0 then
        ns:Print("no features registered yet")
        return
    end

    ns:Print(("master switch is %s"):format(ns:IsEnabled() and "on" or "off"))
    for _, feature in ipairs(features) do
        local state = ns:IsFeatureEnabled(feature.name) and "|cff33ff33on|r" or "|cffff5555off|r"
        local line = ("  %s  %s - %s"):format(state, feature.title, feature.description)
        ns:Print((line:gsub("%s+$", "")))
    end
end

local function SetFeature(name, enabled)
    if not name then
        ns:Print("which feature? try /myqol list")
        return
    end

    local changed, err = ns:SetFeatureEnabled(name, enabled)
    if err then
        ns:Print(err)
        return
    end

    local state = enabled and "on" or "off"
    if changed then
        ns:Print(("%s is now %s"):format(name, state))
    else
        ns:Print(("%s was already %s"):format(name, state))
    end
end

local builtins = {
    ["list"] = function()
        PrintList()
    end,
    ["enable"] = function(name)
        SetFeature(name, true)
    end,
    ["disable"] = function(name)
        SetFeature(name, false)
    end,
    ["toggle"] = function(name)
        if not name then
            ns:Print("which feature? try /myqol list")
            return
        end
        if not ns:GetFeature(name) then
            ns:Print("unknown feature: " .. name)
            return
        end
        SetFeature(name, not ns:IsFeatureEnabled(name))
    end,
    ["on"] = function()
        ns:SetEnabled(true)
        ns:Print("master switch on")
    end,
    ["off"] = function()
        ns:SetEnabled(false)
        ns:Print("master switch off")
    end,
    ["debug"] = function()
        ns.db.debug = not ns.db.debug
        ns:Print("debug output " .. (ns.db.debug and "on" or "off"))
    end,
    ["reset"] = function()
        ns:ResetDB()
        ns:Print("defaults restored")
    end,
}

local function HandleCommand(input)
    local command, rest = strsplit(" ", (input or ""):lower(), 2)
    if command == "" or command == nil then
        PrintHelp()
        return
    end

    local handler = builtins[command]
    if not handler then
        local featureCommand = ns:GetCommands()[command]
        handler = featureCommand and featureCommand.handler
    end

    if not handler then
        ns:Print("unknown command: " .. command)
        PrintHelp()
        return
    end

    handler(rest)
end

SLASH_MYQOL1 = "/myqol"
SLASH_MYQOL2 = "/mq"
SlashCmdList["MYQOL"] = HandleCommand

-- Exposed so the offline harness can exercise the command parser.
ns.HandleCommand = HandleCommand
