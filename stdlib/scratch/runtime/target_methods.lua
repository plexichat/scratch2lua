-- target_methods -- Hot-path TARGET_METHODS overrides.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB
local RT = state.RT
local TARGET_METHODS = state.TARGET_METHODS
local rerror = state.rerror
local SENTINEL = state.SENTINEL

local values = require("scratch.runtime.values")
local to_number = values.to_number
local to_string = values.to_string

local target = require("scratch.runtime.target")
local apply_pen_color = target.apply_pen_color
local ensure_pen_rgb = target.ensure_pen_rgb
local set_target_size = target.set_target_size
local set_target_xy = target.set_target_xy

local trace_support = require("scratch.runtime.trace_support")

local looks = require("scratch.runtime.looks")
local looks_set_costume = looks.looks_set_costume

local data = require("scratch.runtime.data")
local lookup_variable = data.lookup_variable

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target

local clones = require("scratch.runtime.clones")
local dispose_clone = clones.dispose_clone
local make_clone = clones.make_clone

require("scratch.runtime.target_object")

local type = type
local tonumber = tonumber

-- The hottest pen and motion methods skip the generic wrapper: the receiver's
-- state is already the target, so the implementation runs directly on it
-- instead of going through CURRENT.target and a second Lua call.
TARGET_METHODS.goto_xy = function(object, x, y)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    set_target_xy(state, x, y)
end

TARGET_METHODS.move = function(object, steps)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    if type(steps) == "number" then
        if steps ~= steps then steps = 0 end
    else
        steps = to_number(steps)
    end
    local direction = state.direction
    local cos_dir, sin_dir
    if state._move_dir == direction then
        cos_dir = state._move_cos
        sin_dir = state._move_sin
    else
        local radians = (90 - direction) * LIB.pi / 180
        cos_dir = LIB.cos(radians)
        sin_dir = LIB.sin(radians)
        state._move_dir = direction
        state._move_cos = cos_dir
        state._move_sin = sin_dir
    end
    set_target_xy(state, state[15] + steps * cos_dir, state[16] + steps * sin_dir)
end

TARGET_METHODS.change_x = function(object, dx)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local step = dx
    if type(step) ~= "number" then
        step = tonumber(dx)
        if step == nil then
            step = to_number(dx)
        elseif step ~= step then
            step = 0
        end
    elseif step ~= step then
        step = 0
    end
    set_target_xy(state, state[15] + step, state[16])
end

TARGET_METHODS.change_y = function(object, dy)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local step = dy
    if type(step) ~= "number" then
        step = tonumber(dy)
        if step == nil then
            step = to_number(dy)
        elseif step ~= step then
            step = 0
        end
    elseif step ~= step then
        step = 0
    end
    set_target_xy(state, state[15], state[16] + step)
end

TARGET_METHODS.pen_down = function(object)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local pen = object[4]
    pen[1] = true
    pen[11] = state[15]
    pen[12] = state[16]
    state._pen_down = true
end

TARGET_METHODS.pen_up = function(object)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local pen = object[4]
    if pen[1] then
        local runtime = object[6]
        if runtime ~= nil and runtime[3] and
                state[15] == pen[11] and state[16] == pen[12] and
                #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
            ensure_pen_rgb(pen)
            local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
            trace_support.pen_add_count(runtime,
                math.floor(state[15] * 1000) + math.floor(state[16] * 1000) * 7 +
                color * 37 + pen[5] * 101 + 777777)
            runtime.pen_entries[#runtime.pen_entries + 1] = {
                op = "dot",
                x = state[15], y = state[16],
                color = color, size = pen[5],
                a = (100 - pen[6]) / 100,
            }
        end
    end
    pen[1] = false
    state._pen_down = false
end

TARGET_METHODS.set_pen_color = function(object, color)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    apply_pen_color(object[4], color)
end

TARGET_METHODS.set_pen_size = function(object, size)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if object[5] then
        return
    end
    local value = tonumber(size)
    if value == nil then
        value = to_number(size)
    elseif value ~= value then
        value = 0
    end
    if value < 1 then
        value = 1
    elseif value > 1200 then
        value = 1200
    end
    object[4][5] = value
end

TARGET_METHODS.switch_costume_to = function(object, costume)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    looks_set_costume(state, costume)
end

TARGET_METHODS.switch_costume = TARGET_METHODS.switch_costume_to

-- set_var is the hottest method on pen-heavy projects; inlining the wrapper
-- and the existing-variable fast path removes a Lua call and the tiered
-- return checks from every variable write.
TARGET_METHODS.set_var = function(object, name, value, scope)
    local state = object[1]
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    local store = value == nil and "" or value
    local vars = object[7]
    if scope == nil and vars[name] ~= nil then
        vars[name] = store
        local n = object[3]
        local nv
        if type(store) == "number" then
            nv = store
            if nv ~= nv then nv = 0 end
        else
            nv = tonumber(store)
            if nv ~= nil then
                if nv ~= nv then nv = 0 end
            else
                nv = to_number(store)
            end
        end
        n[name] = nv
        return
    end
    local previous = RT.target
    RT.target = state
    local map, key, owner = lookup_variable(state, name, scope)
    map[key] = store
    local n = owner.n
    if n ~= nil then
        local stored = map[key]
        local nv
        if type(stored) == "number" then
            nv = stored
            if nv ~= nv then nv = 0 end
        else
            nv = tonumber(stored)
            if nv ~= nil then
                if nv ~= nv then nv = 0 end
            else
                nv = to_number(stored)
            end
        end
        n[key] = nv
    end
    RT.target = previous
end

TARGET_METHODS.set_effect = function(object, effect, value)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if effect ~= "brightness" and effect ~= "ghost" then
        effect = to_string(effect):lower()
        if not CONST.EFFECT_NAMES[effect] then
            return
        end
    end
    local number
    if type(value) == "number" then
        if value ~= value then value = 0 end
        number = value
    else
        number = to_number(value)
    end
    if effect == "brightness" then
        if number < -100 then
            number = -100
        elseif number > 100 then
            number = 100
        end
    elseif effect == "ghost" then
        if number < 0 then
            number = 0
        elseif number > 100 then
            number = 100
        end
    end
    state.effects[effect] = number
end

TARGET_METHODS.change_size = function(object, change)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if state.is_stage then
        return
    end
    if type(change) == "number" then
        if change ~= change then change = 0 end
    else
        change = to_number(change)
    end
    set_target_size(state, state.size + change)
end

TARGET_METHODS.create_clone = function(object, clone_option)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    local source
    if clone_option == "_myself_" then
        source = state
    else
        source = get_sprite_target(state.__runtime, clone_option)
    end
    if source ~= nil then
        make_clone(state.__runtime, source)
    end
end
TARGET_METHODS.create_clone_of = TARGET_METHODS.create_clone

TARGET_METHODS.delete_this_clone = function(object)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    if not state.is_clone then
        return
    end
    dispose_clone(state.__runtime, state)
    error(SENTINEL.thread, 0)
end
TARGET_METHODS.delete_clone = TARGET_METHODS.delete_this_clone

return {}
