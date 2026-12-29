-- target_methods -- Hot-path TARGET_METHODS overrides.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB
local RT = state.RT
local TARGET_METHODS = state.TARGET_METHODS
local rerror = state.rerror
local STOP_THREAD = state.STOP_THREAD

local values = require("scratch.runtime.values")
local cast_color = values.cast_color
local to_number = values.to_number
local to_string = values.to_string

local target = require("scratch.runtime.target")
local pen_color_decimal = target.pen_color_decimal
local set_target_size = target.set_target_size
local set_target_xy = target.set_target_xy
local touch_visual = target.touch_visual

local trace_support = require("scratch.runtime.trace_support")
local PEN_DOT = trace_support.PEN_DOT
local PEN_SEGMENT_LIMIT = trace_support.PEN_SEGMENT_LIMIT
local PEN_MERGE_SLOT_LIMIT = PEN_SEGMENT_LIMIT * 8 - 8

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

local pen_mod = require("scratch.runtime.pen")

local tonumber = tonumber
local type = type
local floor = math.floor
local ceil = math.ceil
local config = state.config

-- The hottest pen and motion methods skip the generic wrapper: the receiver's
-- state is already the target, so the implementation runs directly on it
-- instead of going through CURRENT.target and a second Lua call.
TARGET_METHODS.goto_xy = function(object, x, y)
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
    local nx = x
    if type(nx) ~= "number" then
        nx = tonumber(x)
        if nx == nil then
            nx = to_number(x)
        elseif nx ~= nx then
            nx = 0
        end
    elseif nx ~= nx then
        nx = 0
    end
    local ny = y
    if type(ny) ~= "number" then
        ny = tonumber(y)
        if ny == nil then
            ny = to_number(y)
        elseif ny ~= ny then
            ny = 0
        end
    elseif ny ~= ny then
        ny = 0
    end
    set_target_xy(state, nx, ny, true, true)
end

TARGET_METHODS.move = function(object, steps)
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
    local step = steps
    if type(step) ~= "number" then
        step = tonumber(steps)
        if step == nil then
            step = to_number(steps)
        elseif step ~= step then
            step = 0
        end
    elseif step ~= step then
        step = 0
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
    set_target_xy(state, state.x + step * cos_dir, state.y + step * sin_dir, true, true)
end

TARGET_METHODS.change_x = function(object, dx)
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
    local old_x, old_y = state.x, state.y
    local x, y = old_x + step, old_y
    if x ~= x then x = 0 end
    if y ~= y then y = 0 end
    local runtime = state.__runtime
    if state._pen_down and runtime ~= nil and runtime.pen_active and
            runtime.pen_merge and runtime.pen_store and runtime._color_samplers == nil then
        local pen = state.pen
        local color = pen._decimal
        if color ~= nil and pen.transparency == 0 then
            local fenced = true
            if config.fencing then
                local sw, sh = config.stage_width, config.stage_height
                if state._fence_version == state._appearance_version and
                        state._fence_sw == sw and state._fence_sh == sh then
                    local fa, fb = state._fence_a, state._fence_b
                    local fc, fd = state._fence_c, state._fence_d
                    if x < -fa then x = ceil(-fa) elseif x > fb then x = floor(fb) end
                    if y < -fc then y = ceil(-fc) elseif y > fd then y = floor(fd) end
                else
                    fenced = false
                end
            end
            if fenced then
                if old_x == x and old_y == y then return end
                local flat = runtime.pen_flat
                local n = runtime.pen_n
                local pen_size = pen.size
                if n < PEN_MERGE_SLOT_LIMIT and n == runtime.pen_tail_n and
                        runtime.pen_tail_color == color and
                        runtime.pen_tail_target == state and runtime.pen_tail_size == pen_size and
                        old_x == runtime.pen_tail_x2 and old_y == runtime.pen_tail_y2 and
                        ((old_y == y and runtime.pen_tail_y1 == y and
                          (x - old_x) * (old_x - runtime.pen_tail_x1) > 0) or
                         (old_x == x and runtime.pen_tail_x1 == x and
                          (y - old_y) * (old_y - runtime.pen_tail_y1) > 0)) then
                    state.x, state.y = x, y
                    runtime.pen_count = runtime.pen_count + 1
                    flat[n - 4] = x
                    flat[n - 3] = y
                    runtime.pen_tail_x2 = x
                    runtime.pen_tail_y2 = y
                    return
                end
            end
        end
    end
    set_target_xy(state, x, y, true, true, y == old_y and 1 or nil)
end

TARGET_METHODS.change_y = function(object, dy)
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
    set_target_xy(state, state.x, state.y + step, true, true, 2)
end

TARGET_METHODS.pen_down = function(object)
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
    local pen = state.pen
    state._pen_down = true
    pen.down_x = state.x
    pen.down_y = state.y
end

TARGET_METHODS.pen_up = function(object)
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
    if not state._pen_down then
        return
    end
    local pen = state.pen
    if state.x ~= pen.down_x or state.y ~= pen.down_y then
        state._pen_down = false
        return
    end
    local runtime = state.__runtime
    if runtime ~= nil and runtime.pen_store and
            runtime.pen_segments < PEN_SEGMENT_LIMIT then
        local color = pen_color_decimal(pen)
        trace_support.pen_add_count(runtime,
            LIB.floor(state.x * 1000) + LIB.floor(state.y * 1000) * 7 +
            color * 37 + pen.size * 101 + 777777)
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_DOT
        flat[n + 2] = state.x
        flat[n + 3] = state.y
        flat[n + 4] = color
        flat[n + 5] = pen.size
        flat[n + 6] = (100 - pen.transparency) / 100
        runtime.pen_n = n + 6
    end
    state._pen_down = false
end

TARGET_METHODS.set_pen_color = function(object, color)
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    local pen = state.pen
    if color ~= nil and pen._last_color == color then
        return
    end
    if state.is_stage then
        return
    end
    local cache
    if color ~= nil and color == color then
        cache = pen._color_cache
        if cache == nil then
            cache = {}
            pen._color_cache = cache
            pen._color_cache_count = 0
        end
        local entry = cache[color]
        if entry ~= nil then
            pen.cs = entry[1]
            if pen.transparency ~= entry[2] then
                pen.transparency = entry[2]
            end
            pen._decimal = entry[3]
            pen._last_color = color
            return
        end
    end
    local r, g, b, a
    local number
    if type(color) == "number" then
        number = color
    else
        number = tonumber(color)
    end
    if number ~= nil then
        if number ~= number then
            number = 0
        end
        local value = number % 4294967296
        if value < 0 then
            value = value + 4294967296
        end
        local alpha = floor(value / 16777216)
        r = floor(value / 65536) % 256
        g = floor(value / 256) % 256
        b = value % 256
        a = (alpha > 0) and alpha or 255
    else
        r, g, b, a = cast_color(color)
    end
    local rn, gn, bn = r / 255, g / 255, b / 255
    local x = rn
    if gn < x then x = gn end
    if bn < x then x = bn end
    local v = rn
    if gn > v then v = gn end
    if bn > v then v = bn end
    local h, s = 0, 0
    if x ~= v then
        local f, i
        if rn == x then
            f = gn - bn
            i = 3
        elseif gn == x then
            f = bn - rn
            i = 5
        else
            f = rn - gn
            i = 1
        end
        h = ((i - (f / (v - x))) * 60) % 360
        s = (v - x) / v
    end
    local color_value = (h / 360) * 100
    local saturation = s * 100
    local brightness = v * 100
    local transparency
    if a == 255 then
        transparency = 0
    else
        transparency = 100 * (1 - (a / 255))
    end
    local shade = brightness / 2
    local ph = (color_value * 360) / 100
    local ps = saturation / 100
    local pv = brightness / 100
    ph = ph % 360
    if ps < 0 then
        ps = 0
    elseif ps > 1 then
        ps = 1
    end
    if pv < 0 then
        pv = 0
    elseif pv > 1 then
        pv = 1
    end
    local h60 = ph / 60
    local i = floor(h60)
    local f = h60 - i
    local p = pv * (1 - ps)
    local q = pv * (1 - (ps * f))
    local t = pv * (1 - (ps * (1 - f)))
    local rr, gg, bb
    if i == 0 then
        rr, gg, bb = pv, t, p
    elseif i == 1 then
        rr, gg, bb = q, pv, p
    elseif i == 2 then
        rr, gg, bb = p, pv, t
    elseif i == 3 then
        rr, gg, bb = p, q, pv
    elseif i == 4 then
        rr, gg, bb = t, p, pv
    else
        rr, gg, bb = pv, p, q
    end
    local r_out = floor(rr * 255)
    local g_out = floor(gg * 255)
    local b_out = floor(bb * 255)
    local decimal = r_out * 65536 + g_out * 256 + b_out
    local cs = {
        color = color_value,
        saturation = saturation,
        brightness = brightness,
        shade = shade,
        r = r_out,
        g = g_out,
        b = b_out,
    }
    pen.cs = cs
    pen.transparency = transparency
    pen._decimal = decimal
    pen._last_color = color
    if cache ~= nil then
        if pen._color_cache_count >= 8192 then
            cache = {}
            pen._color_cache = cache
            pen._color_cache_count = 0
        end
        pen._color_cache_count = pen._color_cache_count + 1
        cache[color] = { cs, transparency, decimal }
    end
end

TARGET_METHODS.set_pen_size = function(object, size)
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
    local pen = state.pen
    if size == pen.size then
        return
    end
    local value = size
    if type(value) ~= "number" then
        value = tonumber(size)
        if value == nil then
            value = to_number(size)
        elseif value ~= value then
            value = 0
        end
    elseif value ~= value then
        value = 0
    end
    if value < 1 then
        value = 1
    elseif value > 1200 then
        value = 1200
    end
    pen.size = value
end

TARGET_METHODS.change_pen_size = function(object, change)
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
    local value = change
    if type(value) ~= "number" then
        value = tonumber(change)
        if value == nil then
            value = to_number(change)
        elseif value ~= value then
            value = 0
        end
    elseif value ~= value then
        value = 0
    end
    local size = state.pen.size + value
    if size < 1 then
        size = 1
    elseif size > 1200 then
        size = 1200
    end
    state.pen.size = size
end

TARGET_METHODS.set_pen_color_param = function(object, param, value)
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
    local number = value
    if type(number) ~= "number" then
        number = tonumber(value)
        if number == nil then
            number = to_number(value)
        elseif number ~= number then
            number = 0
        end
    elseif number ~= number then
        number = 0
    end
    pen_mod.apply_color_param(state.pen, param, number, false)
end

TARGET_METHODS.change_pen_color_param = function(object, param, value)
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
    local number = value
    if type(number) ~= "number" then
        number = tonumber(value)
        if number == nil then
            number = to_number(value)
        elseif number ~= number then
            number = 0
        end
    elseif number ~= number then
        number = 0
    end
    pen_mod.apply_color_param(state.pen, param, number, true)
end

TARGET_METHODS.switch_costume_to = function(object, costume)
    local state = object.__state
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
    local state = object.__state
    if state == nil then
        rerror("method", "first argument must be a target object")
    end
    if RT.thread == nil then
        error("scratch: target methods require a running script", 2)
    end
    local store = value
    if store == nil then
        store = ""
    end
    local vars = state.vars_raw or state.vars
    if scope == nil and vars[name] ~= nil then
        vars[name] = store
        local n = state.n
        local nv = tonumber(store)
        if nv == nil then
            if type(store) == "string" then
                local first = LIB.byte(store, 1)
                if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
                        first == 43 or first == 45 or first == 46 or first == 32 or
                        (first >= 9 and first <= 13)) then
                    nv = 0
                else
                    nv = to_number(store)
                end
            else
                nv = to_number(store)
            end
        elseif nv ~= nv then
            nv = 0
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
        local nv = tonumber(stored)
        if nv ~= nil then
            if nv ~= nv then nv = 0 end
            n[key] = nv
        else
            n[key] = to_number(stored)
        end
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
    local number = tonumber(value)
    if number == nil then
        number = to_number(value)
    elseif number ~= number then
        number = 0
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
    touch_visual(state)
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
    local step = change
    if type(step) ~= "number" then
        step = tonumber(change)
        if step == nil then
            step = to_number(change)
        elseif step ~= step then
            step = 0
        end
    elseif step ~= step then
        step = 0
    end
    set_target_size(state, state.size + step)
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
    error(STOP_THREAD, 0)
end
TARGET_METHODS.delete_clone = TARGET_METHODS.delete_this_clone

return {}
