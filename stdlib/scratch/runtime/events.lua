-- events -- Broadcast blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local STOP_THREAD = state.STOP_THREAD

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
    local _, target = require_current("broadcast")
    local runtime = target.__runtime
    local name
    if type(message) == "string" and runtime.broadcast_names[message] ~= nil then
        name = message
    else
        name = to_string(message):lower()
        if runtime.broadcast_names[name] == nil then
            return
        end
    end
    local options = runtime.broadcast_options
    if options == nil then
        options = { restart = true }
        runtime.broadcast_options = options
    end
    options.message = name
    local _, killed_current = start_hats(runtime, "broadcast", options)
    if killed_current then
        error(STOP_THREAD, 0)
    end
end

function S.broadcast_and_wait(message)
    local _, target = require_current("broadcast_and_wait")
    local runtime = target.__runtime
    local name
    if type(message) == "string" and runtime.broadcast_names[message] ~= nil then
        name = message
    else
        name = to_string(message):lower()
        if runtime.broadcast_names[name] == nil then
            return
        end
    end
    local options = runtime.broadcast_wait_options
    if options == nil then
        options = { restart = true }
        runtime.broadcast_wait_options = options
    end
    options.message = name
    local started, killed_current = start_hats(runtime, "broadcast", options)
    if killed_current then
        error(STOP_THREAD, 0)
    end
    wait_for_threads(started, "broadcast_and_wait", true)
end

return {}
