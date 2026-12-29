-- target_object -- Target object model, properties, setters and method wrappers.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local RT = state.RT
local TARGET_METHODS = state.TARGET_METHODS
local TARGET_PROPERTIES = state.TARGET_PROPERTIES
local TARGET_SETTERS = state.TARGET_SETTERS
local TARGET_OBJECT_MT = state.TARGET_OBJECT_MT
local is_target_object = state.is_target_object
local target_state = state.target_state
local rerror = state.rerror
local make_target_object = state.make_target_object

local values = require("scratch.runtime.values")
local clamp = values.clamp
local limit_precision = values.limit_precision
local round_half_up = values.round_half_up
local to_number = values.to_number
local to_string = values.to_string

local target = require("scratch.runtime.target")
local costume_name = target.costume_name
local set_target_direction = target.set_target_direction
local set_target_size = target.set_target_size
local set_target_xy = target.set_target_xy
local touch_visual = target.touch_visual

local threads = require("scratch.runtime.threads")
local call_procedure = threads.call_procedure
local require_current = threads.require_current

require("scratch.runtime.motion")
require("scratch.runtime.looks")
require("scratch.runtime.sound")
require("scratch.runtime.pen")
require("scratch.runtime.control")
require("scratch.runtime.sensing")
require("scratch.runtime.data")
require("scratch.runtime.events")
require("scratch.runtime.operators")

local type = type

function S.self()
    local _, target = require_current("self")
    return make_target_object(target)
end

-- ---------------------------------------------------------------------------
-- Target object model
-- ---------------------------------------------------------------------------

TARGET_PROPERTIES.x = function(target)
    return limit_precision(target.x)
end
TARGET_PROPERTIES.y = function(target)
    return limit_precision(target.y)
end
TARGET_PROPERTIES.direction = function(target)
    return target.direction
end
TARGET_PROPERTIES.size = function(target)
    return round_half_up(target.size)
end
TARGET_PROPERTIES.visible = function(target)
    return target.visible
end
TARGET_PROPERTIES.costume_number = function(target)
    return target.current_costume + 1
end
TARGET_PROPERTIES.costume_name = function(target)
    return costume_name(target)
end
TARGET_PROPERTIES.backdrop_number = function(target)
    return target.__runtime.stage.current_costume + 1
end
TARGET_PROPERTIES.backdrop_name = function(target)
    return costume_name(target.__runtime.stage)
end
TARGET_PROPERTIES.volume = function(target)
    return target.volume
end

TARGET_SETTERS.x = function(target, value)
    set_target_xy(target, value, target.y, nil, nil, 1)
end
TARGET_SETTERS.y = function(target, value)
    set_target_xy(target, target.x, value, nil, nil, 2)
end
TARGET_SETTERS.direction = function(target, value)
    set_target_direction(target, value)
end
TARGET_SETTERS.size = function(target, value)
    set_target_size(target, value)
end
TARGET_SETTERS.visible = function(target, value)
    if not target.is_stage then
        local visible
        if value == true then
            visible = true
        elseif value == false or value == nil then
            visible = false
        elseif type(value) == "number" then
            visible = value ~= 0 and value == value
        elseif type(value) == "string" then
            visible = #value > 0
        else
            visible = true
        end
        if target.visible ~= visible then
            target.visible = visible
            touch_visual(target)
        end
    end
end
TARGET_SETTERS.volume = function(target, value)
    target.volume = clamp(to_number(value), 0, 100)
end

local function procedure_method(state, key, procedure)
    return function(_, ...)
        return call_procedure(state.__runtime, state, key, procedure, ...)
    end
end

local function proc_method(state)
    return function(object, procedure_key, ...)
        return call_procedure(state.__runtime, state, to_string(procedure_key), nil, ...)
    end
end

-- Computed properties are the only keys that reach target_object_index on
-- every read (everything stable is cached as a raw field on the object), so
-- the hot ones are dispatched inline without a table lookup and closure call.
local function target_object_index(object, key)
    local state = object.__state
    if key == "x" then
        local value = state.x
        local rounded = LIB.floor(value + 0.5)
        local diff = value - rounded
        if diff > -1e-9 and diff < 1e-9 then
            return rounded
        end
        return value
    elseif key == "y" then
        local value = state.y
        local rounded = LIB.floor(value + 0.5)
        local diff = value - rounded
        if diff > -1e-9 and diff < 1e-9 then
            return rounded
        end
        return value
    elseif key == "direction" then
        return state.direction
    elseif key == "size" then
        return LIB.floor(state.size + 0.5)
    elseif key == "visible" then
        return state.visible
    elseif key == "volume" then
        return state.volume
    elseif key == "costume_number" then
        return state.current_costume + 1
    elseif key == "costume_name" then
        local costume = state.costumes[state.current_costume + 1]
        if costume ~= nil then
            return costume.name
        end
        return ""
    end
    local property = TARGET_PROPERTIES[key]
    if property ~= nil then
        return property(state)
    end
    local value
    if key == "vars" then
        value = state.vars
    elseif key == "vars_raw" then
        -- The decompiler's fast variable path writes the raw table directly and
        -- keeps the numeric shadow in step itself.
        value = state.vars_raw
    elseif key == "lists" then
        value = state.lists
    elseif key == "n" then
        value = state.n
    elseif key == "s" then
        value = state.s
    elseif key == "name" then
        value = state.name
    elseif key == "stage" then
        if state.is_stage then
            value = object
        else
            local runtime = state.__runtime
            if runtime ~= nil then
                value = runtime.stage_obj
            end
        end
    end
    if value == nil then
        local procedure = state.procedures[key]
        if procedure ~= nil then
            value = procedure_method(state, key, procedure)
        elseif key == "proc" then
            value = proc_method(state)
        else
            value = TARGET_METHODS[key]
        end
    end
    if value ~= nil then
        rawset(object, key, value)
    end
    return value
end

local function target_object_newindex(object, key, value)
    local state = object.__state
    if key == "x" then
        set_target_xy(state, value, state.y, nil, nil, 1)
        return
    elseif key == "y" then
        set_target_xy(state, state.x, value, nil, nil, 2)
        return
    elseif key == "direction" then
        set_target_direction(state, value)
        return
    elseif key == "size" then
        set_target_size(state, value)
        return
    elseif key == "visible" then
        if not state.is_stage then
            local visible
            if value == true then
                visible = true
            elseif value == false or value == nil then
                visible = false
            elseif type(value) == "number" then
                visible = value ~= 0 and value == value
            elseif type(value) == "string" then
                visible = #value > 0
            else
                visible = true
            end
            if state.visible ~= visible then
                state.visible = visible
                touch_visual(state)
            end
        end
        return
    end
    local setter = TARGET_SETTERS[key]
    if setter ~= nil then
        setter(state, value)
        return
    end
    rawset(object, key, value)
end

TARGET_OBJECT_MT.__index = target_object_index
TARGET_OBJECT_MT.__newindex = target_object_newindex

CONST.TARGET_IMPLEMENTATION_NAMES = {
    "move", "turn_right", "turn_left", "goto_", "goto_xy", "glide_to",
    "glide_to_xy", "point_in_direction", "point_towards", "change_x",
    "set_x", "change_y", "set_y", "bounce_on_edge", "set_rotation_style",
    "say", "say_for", "think", "think_for", "show", "hide",
    "switch_costume_to", "next_costume", "switch_backdrop_to",
    "switch_backdrop_to_and_wait", "next_backdrop", "change_size", "set_size",
    "change_effect", "set_effect", "clear_graphic_effects",
    "go_to_front_back", "go_forward_backward", "costume_number",
    "costume_name", "backdrop_number", "backdrop_name", "size",
    "play_sound", "play_sound_until_done", "stop_all_sounds", "set_volume",
    "change_volume", "volume", "set_sound_effect", "change_sound_effect",
    "clear_sound_effects",
    "touching", "touching_color", "color_touching_color", "distance_to",
    "ask_and_wait", "set_drag_mode", "of", "create_clone_of",
    "create_clone", "delete_this_clone", "delete_clone", "pen_clear",
    "stamp", "pen_down", "pen_up", "set_pen_color",
    "change_pen_color_param", "set_pen_color_param", "change_pen_size",
    "set_pen_size", "set_pen_shade", "change_pen_shade", "set_pen_hue",
    "change_pen_hue", "set_var", "get_var", "proc",
    "show_variable", "hide_variable", "show_list", "hide_list",
    "wait", "yield", "broadcast", "broadcast_and_wait", "stop_all",
    "stop_this_script", "stop_other_scripts", "reset_timer", "timer",
    "mouse_x", "mouse_y", "mouse_down", "key_pressed", "answer",
    "username", "days_since_2000", "current", "loudness", "random",
}

local IMPLEMENTATIONS = {}
for i = 1, #CONST.TARGET_IMPLEMENTATION_NAMES do
    local name = CONST.TARGET_IMPLEMENTATION_NAMES[i]
    IMPLEMENTATIONS[name] = S[name]
end

local function call_with_target(object, fn, ...)
    local state = target_state(object)
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 3)
    end
    local previous = RT.target
    RT.target = state
    -- Target methods return at most four values (pen and colour queries), so
    -- fixed locals keep the per-call table off the hot path. The tiered return
    -- preserves the arity of everything except a method that returns nothing,
    -- which comes back as a single nil.
    local ok, a, b, c, d = pcall(fn, ...)
    RT.target = previous
    if not ok then
        error(a, 0)
    end
    if d ~= nil then
        return a, b, c, d
    end
    if c ~= nil then
        return a, b, c
    end
    if b ~= nil then
        return a, b
    end
    return a
end

-- Target methods run with CURRENT.target pointing at the receiver so the
-- `scratch.*` implementations can find it. The receiver's state is restored
-- after the call. No protected call: the thread's own resume turns an error
-- into thread death, and the pcall here only caught and re-raised it, which
-- cost ~7% of a method-heavy frame.
local function make_method(implementation)
    return function(object, ...)
        -- `object` is the receiver of a `self:method()` call, so it is a table;
        -- the type test target_state makes is not needed here. `__state` is a
        -- raw field on every target object, so the plain index is a raw read.
        local state = object.__state
        if state == nil then
            rerror("method", "first argument must be a target object")
        end
        if RT.thread == nil then
            error("scratch: target methods require a running script", 2)
        end
        local previous = RT.target
        RT.target = state
        -- Target methods return at most four values (pen and colour queries), so
        -- fixed locals keep the per-call table off the hot path. The tiered
        -- return preserves the arity of everything except a method that returns
        -- nothing, which comes back as a single nil.
        local a, b, c, d = implementation(...)
        RT.target = previous
        if d ~= nil then
            return a, b, c, d
        end
        if c ~= nil then
            return a, b, c
        end
        if b ~= nil then
            return a, b
        end
        return a
    end
end

-- Methods that never return a value skip the tiered return checks above.
local VOID_METHODS = {
    move = true, turn_right = true, turn_left = true,
    goto_ = true, goto_xy = true, glide_to = true, glide_to_xy = true,
    point_in_direction = true, change_x = true, set_x = true, change_y = true,
    set_y = true, bounce_on_edge = true, set_rotation_style = true,
    say = true, say_for = true, think = true, think_for = true,
    show = true, hide = true, switch_costume_to = true, next_costume = true,
    switch_backdrop_to = true, switch_backdrop_to_and_wait = true,
    next_backdrop = true, change_size = true, set_size = true,
    change_effect = true, set_effect = true, clear_graphic_effects = true,
    go_to_front_back = true, go_forward_backward = true,
    play_sound = true, play_sound_until_done = true, stop_all_sounds = true,
    set_volume = true, change_volume = true, set_sound_effect = true,
    change_sound_effect = true, clear_sound_effects = true,
    ask_and_wait = true, set_drag_mode = true, create_clone_of = true,
    create_clone = true, delete_this_clone = true, delete_clone = true,
    pen_clear = true, stamp = true, pen_down = true, pen_up = true,
    set_pen_color = true, change_pen_color_param = true,
    set_pen_color_param = true, change_pen_size = true, set_pen_size = true,
    set_pen_shade = true, change_pen_shade = true, set_pen_hue = true,
    change_pen_hue = true, set_var = true, proc = true,
    show_variable = true, hide_variable = true, show_list = true, hide_list = true,
    wait = true, yield = true, broadcast = true, broadcast_and_wait = true,
    stop_all = true, stop_this_script = true, stop_other_scripts = true,
    reset_timer = true,
}

local function make_void_method(implementation)
    return function(object, ...)
        local state = object.__state
        if state == nil then
            rerror("method", "first argument must be a target object")
        end
        if RT.thread == nil then
            error("scratch: target methods require a running script", 2)
        end
        local previous = RT.target
        RT.target = state
        implementation(...)
        RT.target = previous
    end
end

CONST.TARGET_METHOD_ALIASES = {
    ["goto"] = "goto_",
    goto_ = "goto_",
    switch_costume = "switch_costume_to",
    switch_costume_to = "switch_costume_to",
    switch_backdrop = "switch_backdrop_to",
    switch_backdrop_and_wait = "switch_backdrop_to_and_wait",
    delete_clone = "delete_this_clone",
    set_x = "set_x",
    set_y = "set_y",
    set_size = "set_size",
    point_in_direction = "point_in_direction",
}

for method_name, implementation_name in pairs(CONST.TARGET_METHOD_ALIASES) do
    local impl = IMPLEMENTATIONS[implementation_name]
    TARGET_METHODS[method_name] = VOID_METHODS[implementation_name] and make_void_method(impl)
        or make_method(impl)
end

for i = 1, #CONST.TARGET_IMPLEMENTATION_NAMES do
    local name = CONST.TARGET_IMPLEMENTATION_NAMES[i]
    if TARGET_METHODS[name] == nil then
        local impl = IMPLEMENTATIONS[name]
        TARGET_METHODS[name] = VOID_METHODS[name] and make_void_method(impl) or make_method(impl)
    end
end

for i = 1, #CONST.TARGET_IMPLEMENTATION_NAMES do
    local name = CONST.TARGET_IMPLEMENTATION_NAMES[i]
    local implementation = IMPLEMENTATIONS[name]
    S[name] = function(first, ...)
        if is_target_object(first) then
            return call_with_target(first, implementation, ...)
        end
        return implementation(first, ...)
    end
end

for method_name, implementation_name in pairs(CONST.TARGET_METHOD_ALIASES) do
    if S[method_name] == nil then
        local implementation = IMPLEMENTATIONS[implementation_name]
        S[method_name] = function(first, ...)
            if is_target_object(first) then
                return call_with_target(first, implementation, ...)
            end
            return implementation(first, ...)
        end
    end
end

TARGET_METHODS.warp_tick = function(object)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    return false
end

return {
    target_object_index = target_object_index,
    target_object_newindex = target_object_newindex,
    call_with_target = call_with_target,
    make_method = make_method,
    make_void_method = make_void_method,
}
