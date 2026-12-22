-- events -- Broadcast blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local SENTINEL = state.SENTINEL
local RT = state.RT

local values = require("scratch.runtime.values")
local to_string = values.to_string

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current
local start_hats = threads.start_hats
local wait_for_threads = threads.wait_for_threads

local type = type

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------

function S.broadcast(message)
    local target = RT.target
    if target == nil then
        require_current("broadcast")
    end
    local runtime = target.__runtime
    local name = message
    if type(name) ~= "string" then
        name = to_string(name)
    end
    if runtime.broadcast_names[name] == nil then
        name = name:lower()
        if runtime.broadcast_names[name] == nil then
            return
        end
    end
    local _, killed_current = start_hats(runtime, "broadcast", {
        message = name,
        restart = true,
    })
    if killed_current then
        error(SENTINEL.thread, 0)
    end
end

function S.broadcast_and_wait(message)
    local _, target = require_current("broadcast_and_wait")
    local runtime = target.__runtime
    local name = to_string(message):lower()
    if runtime.broadcast_names[name] == nil then
        return
    end
    local started, killed_current = start_hats(runtime, "broadcast", {
        message = name,
        restart = true,
    })
    if killed_current then
        error(SENTINEL.thread, 0)
    end
    wait_for_threads(started, "broadcast_and_wait", true)
end

return {}
