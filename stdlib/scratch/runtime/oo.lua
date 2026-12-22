-- oo -- Object-oriented helper (S.oo).
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S

local type = type
local rawget = rawget
local setmetatable = setmetatable

-- ---------------------------------------------------------------------------
-- Object-oriented helper
-- ---------------------------------------------------------------------------

local function make_class(name, methods, base)
    local class = { __name = name, __base = base }
    if base ~= nil then
        setmetatable(class, { __index = base })
    end
    if methods ~= nil then
        for key, value in pairs(methods) do
            class[key] = value
        end
    end
    class.__index = class
    class.new = function(...)
        local object = setmetatable({ __class = class }, class)
        local init = object.init
        if init ~= nil then
            init(object, ...)
        end
        return object
    end
    class.extend = function(_, child_name, child_methods)
        return make_class(child_name, child_methods, class)
    end
    return class
end

S.oo = {}

function S.oo.class(name, methods)
    if type(name) ~= "string" then
        error("scratch.oo.class: class name must be a string", 2)
    end
    return make_class(name, methods, nil)
end

function S.oo.instanceof(object, class)
    if type(object) ~= "table" then
        return false
    end
    local current = rawget(object, "__class")
    while current ~= nil do
        if current == class then
            return true
        end
        current = rawget(current, "__base")
    end
    return false
end

return {
    make_class = make_class,
}
