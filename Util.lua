-- Util.lua - small helpers shared by every module.
-- Loaded before Core.lua, so nothing here may depend on ns.db or ns.features.

local addonName, ns = ...

local Util = {}
ns.Util = Util

-- Deep copy of plain tables (WoW's CopyTable is shallow).
function Util.Copy(source)
    if type(source) ~= "table" then
        return source
    end

    local copy = {}
    for key, value in pairs(source) do
        copy[key] = Util.Copy(value)
    end
    return copy
end

-- Fill in missing keys from `defaults` without overwriting existing values.
-- Nested tables are merged recursively; arrays are treated as values.
function Util.FillDefaults(target, defaults)
    for key, default in pairs(defaults) do
        local current = target[key]
        if current == nil then
            target[key] = Util.Copy(default)
        elseif type(current) == "table" and type(default) == "table" then
            Util.FillDefaults(current, default)
        end
    end
    return target
end

-- 12.0+ marks combat data as "secret": it can be compared only through the
-- APIs Blizzard allows and must never be fed to string/number operations.
-- Every read of health, power, or combat values goes through this guard.
function Util.IsSecret(value)
    if type(issecretvalue) ~= "function" then
        return false
    end
    return issecretvalue(value) and true or false
end

-- Returns `value` when it is safe to use in Lua, otherwise `nil` plus a flag.
-- Callers decide how to degrade instead of erroring inside a combat path.
function Util.SafeValue(value)
    if Util.IsSecret(value) then
        return nil, true
    end
    return value, false
end
