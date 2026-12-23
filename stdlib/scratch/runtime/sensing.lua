-- sensing -- Sensing blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local RT = state.RT
local config = state.config

local values = require("scratch.runtime.values")
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target
local ordered_targets = runtime_mod.ordered_targets
local parse_clock_local = runtime_mod.parse_clock_local

local target = require("scratch.runtime.target")
local bounds_overlap = target.bounds_overlap
local costume_name = target.costume_name
local target_bounds = target.target_bounds
local target_bounds_edges = target.target_bounds_edges

local threads = require("scratch.runtime.threads")
local clear_bubble_if_usage = threads.clear_bubble_if_usage
local require_current = threads.require_current
local set_bubble = threads.set_bubble
local yield_frame = threads.yield_frame

local inputs = require("scratch.runtime.inputs")
local normalize_key_name = inputs.normalize_key_name

local type = type

-- ---------------------------------------------------------------------------
-- Sensing
-- ---------------------------------------------------------------------------

function S.touching(requested)
    local target = RT.target
    if target == nil then
        require_current("touching")
    end
    if target.is_stage then
        return false
    end
    local runtime = target.__runtime
    if requested == "_mouse_" then
        local alpha = CONST.pick_alpha_at(target, runtime.mouse_x, runtime.mouse_y)
        if alpha ~= nil then
            return alpha == true
        end
        local left, right, top, bottom = target_bounds_edges(target)
        if left == nil then
            return false
        end
        local x, y = runtime.mouse_x, runtime.mouse_y
        return x >= left and x <= right and y >= bottom and y <= top
    elseif requested == "_edge_" then
        local bounds = target_bounds(target)
        if bounds == nil then
            return false
        end
        return bounds.left < -config.stage_width / 2 or
            bounds.right > config.stage_width / 2 or
            bounds.top > config.stage_height / 2 or
            bounds.bottom < -config.stage_height / 2
    end
    if not target.visible then
        return false
    end
    local name = to_string(requested)
    local bounds = target_bounds(target)
    if bounds == nil then
        return false
    end
    local candidates = ordered_targets(runtime)
    for i = 1, #candidates do
        local other = candidates[i]
        if other.name == name and other.visible then
            local other_bounds = target_bounds(other)
            if other_bounds ~= nil then
                if bounds_overlap(bounds, other_bounds) then
                    return true
                end
            end
        end
    end
    return false
end

function S.touching_color(color)
    require_current("touching_color")
    return false
end

function S.color_touching_color(color, other_color)
    require_current("color_touching_color")
    return false
end

function S.distance_to(requested)
    local _, target = require_current("distance_to")
    if target.is_stage then
        return 10000
    end
    local runtime = target.__runtime
    local target_x, target_y
    if requested == "_mouse_" then
        target_x, target_y = runtime.mouse_x, runtime.mouse_y
    else
        local other = get_sprite_target(runtime, requested)
        if other == nil then
            return 10000
        end
        target_x, target_y = other.x, other.y
    end
    local dx = target.x - target_x
    local dy = target.y - target_y
    return math.sqrt(dx * dx + dy * dy)
end

local function try_host_answer(runtime, question)
    if runtime.pending_answer ~= nil then
        local value = runtime.pending_answer
        runtime.pending_answer = nil
        return value
    end
    local options = runtime.options
    if type(options.answer) == "function" then
        local value = options.answer(question)
        if value ~= nil then
            return to_string(value)
        end
    end
    local source = runtime.inputs and runtime.inputs.answer
    if type(source) == "function" then
        local value = source(question)
        if value ~= nil then
            return to_string(value)
        end
    elseif type(source) == "table" then
        local value = source[runtime.answer_queue_index]
        if value ~= nil then
            runtime.answer_queue_index = runtime.answer_queue_index + 1
            return to_string(value)
        end
    elseif source ~= nil then
        return to_string(source)
    end
    return nil
end

function S.ask_and_wait(question)
    local _, target = require_current("ask_and_wait")
    local runtime = target.__runtime
    question = to_string(question)
    runtime.question = question
    local usage = nil
    if target.visible and not target.is_stage then
        usage = set_bubble(target, question, "say")
    end
    runtime.answer_ready = false
    runtime.ask_pending = true
    yield_frame("ask_and_wait")
    while not runtime.answer_ready do
        local value = try_host_answer(runtime, question)
        if value ~= nil then
            runtime.answer = value
            runtime.answer_ready = true
            runtime.ask_pending = false
        else
            runtime.ask_pending = true
            yield_frame("ask_and_wait")
        end
    end
    runtime.ask_pending = false
    runtime.answer_ready = false
    runtime.question = ""
    if usage ~= nil then
        clear_bubble_if_usage(target, usage)
    end
end

function S.answer()
    local _, target = require_current("answer")
    return target.__runtime.answer
end

function S.key_pressed(key)
    local target = RT.target
    if target == nil then
        require_current("key_pressed")
    end
    local runtime = target.__runtime
    local name = normalize_key_name(key)
    if name == "any" then
        for _, down in pairs(runtime.keys_down) do
            if down then
                return true
            end
        end
        return false
    end
    return runtime.keys_down[name] == true
end

function S.mouse_down()
    local target = RT.target
    if target == nil then
        require_current("mouse_down")
    end
    return target.__runtime.mouse_down
end

function S.mouse_x()
    local _, target = require_current("mouse_x")
    return target.__runtime.mouse_x
end

function S.mouse_y()
    local _, target = require_current("mouse_y")
    return target.__runtime.mouse_y
end

function S.set_drag_mode(mode)
    local _, target = require_current("set_drag_mode")
    if target.is_stage then
        return
    end
    target.draggable = (mode == "draggable")
end

function S.loudness()
    local _, target = require_current("loudness")
    return target.__runtime.loudness
end

function S.timer()
    local target = RT.target
    if target == nil then
        require_current("timer")
    end
    local runtime = target.__runtime
    return (runtime.now - runtime.timer_base) / 1000
end

function S.reset_timer()
    local _, target = require_current("reset_timer")
    target.__runtime.timer_base = target.__runtime.now
end

function S.of(property, object)
    local _, target = require_current("of")
    local runtime = target.__runtime
    local attribute_target
    if object == "_stage_" then
        attribute_target = runtime.stage
    else
        attribute_target = get_sprite_target(runtime, object)
    end
    if attribute_target == nil then
        return 0
    end
    if attribute_target.is_stage then
        if property == "background #" or property == "backdrop #" then
            return attribute_target.current_costume + 1
        elseif property == "backdrop name" then
            return costume_name(attribute_target)
        elseif property == "volume" then
            return attribute_target.volume
        end
    else
        if property == "x position" then
            return attribute_target.x
        elseif property == "y position" then
            return attribute_target.y
        elseif property == "direction" then
            return attribute_target.direction
        elseif property == "costume #" then
            return attribute_target.current_costume + 1
        elseif property == "costume name" then
            return costume_name(attribute_target)
        elseif property == "size" then
            return attribute_target.size
        elseif property == "volume" then
            return attribute_target.volume
        end
    end
    local value = attribute_target.vars[property]
    if value ~= nil then
        return value
    end
    return 0
end

function S.current(unit)
    unit = to_string(unit):lower()
    local runtime = RT.active
    local date
    if runtime ~= nil and runtime.clock_ms ~= nil then
        date = os.date("*t", math.floor((runtime.clock_ms + runtime.now) / 1000))
    else
        date = os.date("*t")
    end
    if unit == "year" then
        return date.year
    elseif unit == "month" then
        return date.month
    elseif unit == "date" then
        return date.day
    elseif unit == "dayofweek" or unit == "day" then
        return date.wday
    elseif unit == "hour" then
        return date.hour
    elseif unit == "minute" then
        return date.min
    elseif unit == "second" then
        return date.sec
    end
    return 0
end

-- scratch-vm reads Date.now(), so this clock has millisecond resolution;
-- os.time() only counts whole seconds. At 30 fps a whole-second clock gives
-- dt = 0 on 29 frames out of 30 and then a one-second jump, which stalls any
-- project that runs its simulation from dt (Mast 3D drives its camera from it
-- and divides 1/dt for its FPS readout). Advance the runtime's millisecond
-- clock instead, seeded once from the wall clock so the absolute date is
-- right; a run therefore gets a steady dt of one frame.
function S.days_since_2000()
    local runtime = RT.active
    if runtime == nil then
        local clock_ms = parse_clock_local()
        if clock_ms ~= nil then
            return (math.floor(clock_ms) - 946684800000) / 86400000
        end
        return (os.time() - 946684800) / 86400
    end
    if runtime.clock_ms ~= nil then
        return (math.floor(runtime.clock_ms + runtime.now) - 946684800000) / 86400000
    end
    if runtime.clock_base_days == nil then
        runtime.clock_base_days = (os.time() - 946684800) / 86400
    end
    return runtime.clock_base_days + math.floor(runtime.now) / 86400000
end

function S.username()
    local target = RT.target
    if target == nil then
        require_current("username")
    end
    return target.__runtime.username
end

return {
    touching = S.touching,
    touching_color = S.touching_color,
    color_touching_color = S.color_touching_color,
    distance_to = S.distance_to,
    try_host_answer = try_host_answer,
    ask_and_wait = S.ask_and_wait,
    answer = S.answer,
    key_pressed = S.key_pressed,
    mouse_down = S.mouse_down,
    mouse_x = S.mouse_x,
    mouse_y = S.mouse_y,
    set_drag_mode = S.set_drag_mode,
    loudness = S.loudness,
    timer = S.timer,
    reset_timer = S.reset_timer,
    of = S.of,
    current = S.current,
    days_since_2000 = S.days_since_2000,
    username = S.username,
}
