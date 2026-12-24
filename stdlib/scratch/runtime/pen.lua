-- pen -- Pen blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local RT = state.RT

local values = require("scratch.runtime.values")
local cast_color = values.cast_color
local clamp = values.clamp
local fast_number = values.fast_number
local hsv_to_rgb = values.hsv_to_rgb
local mix_rgb = values.mix_rgb
local rgb_to_hsv = values.rgb_to_hsv
local to_number = values.to_number
local to_string = values.to_string
local wrap_clamp = values.wrap_clamp

local target = require("scratch.runtime.target")
local pen_color_decimal = target.pen_color_decimal
local record_pen_move = target.record_pen_move
local update_pen_rgb = target.update_pen_rgb

local trace_support = require("scratch.runtime.trace_support")
local PEN_CLEAR = trace_support.PEN_CLEAR
local PEN_DOT = trace_support.PEN_DOT
local PEN_STAMP = trace_support.PEN_STAMP
local PEN_SEGMENT_LIMIT = trace_support.PEN_SEGMENT_LIMIT

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

local tonumber = tonumber
local type = type
local floor = math.floor

-- ---------------------------------------------------------------------------
-- Pen
-- ---------------------------------------------------------------------------

local function require_sprite(name)
    local thread = RT.thread
    local target = RT.target
    if thread == nil or target == nil then
        thread, target = require_current(name)
    end
    if target.is_stage then
        return thread, nil
    end
    return thread, target
end

function S.pen_clear()
    local _, target = require_current("pen_clear")
    local runtime = target.__runtime
    if runtime.pen_store then
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_CLEAR
        runtime.pen_n = n + 1
    end
    runtime.pen_count = 0
    runtime.pen_hash = 0
    runtime.pen_tail_n = -1
    runtime.pen_tail_target = false
    runtime.pen_color_stamp_n = 0
    runtime.pen_color_samplers = nil
    runtime.pen_color_sampler_n = -1
    runtime.scene_version = (runtime.scene_version or 0) + 1
end

function S.stamp()
    local _, target = require_sprite("stamp")
    if target == nil then
        return
    end
    local runtime = target.__runtime
    trace_support.pen_add_count(runtime,
        math.floor(target.x * 1000) + math.floor(target.y * 1000) * 7 +
        math.floor(target.direction * 1000) * 13 +
        math.floor(target.size * 1000) * 31 +
        (target.current_costume + 1) * 37 + 999999)
    local color_stamps = runtime.pen_color_stamps
    local cn = runtime.pen_color_stamp_n
    color_stamps[cn + 1] = target.x
    color_stamps[cn + 2] = target.y
    color_stamps[cn + 3] = target.direction
    color_stamps[cn + 4] = target.size
    color_stamps[cn + 5] = target.current_costume + 1
    color_stamps[cn + 6] = target
    color_stamps[cn + 7] = (100 - target.pen.transparency) / 100
    runtime.pen_color_stamp_n = cn + 7
    runtime.pen_color_samplers = nil
    runtime.scene_version = (runtime.scene_version or 0) + 1
    if runtime.pen_store and runtime.pen_segments < PEN_SEGMENT_LIMIT then
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_STAMP
        flat[n + 2] = target.x
        flat[n + 3] = target.y
        flat[n + 4] = target.direction
        flat[n + 5] = target.size
        flat[n + 6] = target.current_costume + 1
        flat[n + 7] = target
        flat[n + 8] = (100 - target.pen.transparency) / 100
        runtime.pen_n = n + 8
        local stamps = runtime.pen_stamps
        local sn = runtime.pen_stamp_n
        stamps[sn + 1] = n + 1
        runtime.pen_stamp_n = sn + 1
    end
end

function S.pen_down()
    local target = RT.target
    if target == nil then
        require_sprite("pen_down")
    end
    if target.is_stage then
        return
    end
    target.pen.down = true
    target._pen_down = true
    target.pen.down_x = target.x
    target.pen.down_y = target.y
end

function S.pen_up()
    local target = RT.target
    if target == nil then
        require_sprite("pen_up")
    end
    if target.is_stage then
        return
    end
    local pen = target.pen
    if not pen.down then
        target._pen_down = false
        return
    end
    local runtime = target.__runtime
    -- pen_down -> pen_up without moving draws a dot (a zero-length
    -- line, what PenSkin.drawPoint becomes); record it here, since
    -- record_pen_move only sees actual moves.
    if runtime ~= nil and runtime.pen_store and
            target.x == pen.down_x and target.y == pen.down_y and
            runtime.pen_segments < PEN_SEGMENT_LIMIT then
        local color = pen_color_decimal(pen)
        trace_support.pen_add_count(runtime,
            math.floor(target.x * 1000) + math.floor(target.y * 1000) * 7 +
            color * 37 + pen.size * 101 + 777777)
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_DOT
        flat[n + 2] = target.x
        flat[n + 3] = target.y
        flat[n + 4] = color
        flat[n + 5] = pen.size
        flat[n + 6] = (100 - pen.transparency) / 100
        runtime.pen_n = n + 6
    end
    pen.down = false
    target._pen_down = false
end

function S.set_pen_color(color)
    local _, target = require_sprite("set_pen_color")
    if target == nil then
        return
    end
    local r, g, b, a = cast_color(color)
    local h, s, v = rgb_to_hsv(r, g, b)
    local brightness = v * 100
    local pen = target.pen
    pen.cs = {
        color = (h / 360) * 100,
        saturation = s * 100,
        brightness = brightness,
        shade = brightness / 2,
    }
    pen.transparency = 100 * (1 - (a / 255))
    update_pen_rgb(pen)
end

local COLOR_PARAMS = {
    color = 1,
    saturation = 2,
    brightness = 3,
    transparency = 4,
}

local function copy_color_state(cs)
    return {
        color = cs.color,
        saturation = cs.saturation,
        brightness = cs.brightness,
        shade = cs.shade,
        r = cs.r,
        g = cs.g,
        b = cs.b,
    }
end

local function apply_color_param(pen, param, value, change)
    if param == "transparency" then
        local next_value = value + (change and pen.transparency or 0)
        if next_value < 0 then
            next_value = 0
        elseif next_value > 100 then
            next_value = 100
        end
        pen.transparency = next_value
        pen._last_color = nil
        return
    end
    if param == "color" then
        local cs = pen.cs
        local next_value = value + (change and cs.color or 0)
        if next_value < 0 or next_value > 100 then
            next_value = next_value - floor(next_value / 101) * 101
        end
        pen.cs = copy_color_state(cs)
        pen.cs.color = next_value
        pen._decimal = nil
        pen._last_color = nil
        return
    end
    local index = COLOR_PARAMS[param]
    if index == nil then
        param = to_string(param):lower()
        index = COLOR_PARAMS[param]
        if index == nil then
            return
        end
        if index == 1 then
            return apply_color_param(pen, "color", value, change)
        elseif index == 4 then
            return apply_color_param(pen, "transparency", value, change)
        end
    end
    local cs = pen.cs
    if index == 2 then
        local next_value = value + (change and cs.saturation or 0)
        if next_value < 0 then
            next_value = 0
        elseif next_value > 100 then
            next_value = 100
        end
        pen.cs = copy_color_state(cs)
        pen.cs.saturation = next_value
    else
        local next_value = value + (change and cs.brightness or 0)
        if next_value < 0 then
            next_value = 0
        elseif next_value > 100 then
            next_value = 100
        end
        pen.cs = copy_color_state(cs)
        pen.cs.brightness = next_value
    end
    pen._decimal = nil
    pen._last_color = nil
end

local function set_or_change_color_param(param, value, change)
    local _, target = require_sprite("set_pen_color_param")
    if target == nil then
        return
    end
    apply_color_param(target.pen, param, value, change)
end

local function numeric_value(value)
    if type(value) == "number" then
        if value ~= value then
            return 0
        end
        return value
    end
    local number = fast_number(value)
    if number == nil then
        return to_number(value)
    end
    return number
end

function S.change_pen_color_param(param, value)
    set_or_change_color_param(param, numeric_value(value), true)
end

function S.set_pen_color_param(param, value)
    set_or_change_color_param(param, numeric_value(value), false)
end

function S.change_pen_size(change)
    local _, target = require_sprite("change_pen_size")
    if target == nil then
        return
    end
    target.pen.size = clamp(target.pen.size + numeric_value(change), 1, 1200)
end

function S.set_pen_size(size)
    local _, target = require_sprite("set_pen_size")
    if target == nil then
        return
    end
    target.pen.size = clamp(numeric_value(size), 1, 1200)
end

local function legacy_update_pen_color(pen)
    local cs = pen.cs
    local r, g, b = hsv_to_rgb(cs.color * 360 / 100, 1, 1)
    local shade = cs.shade
    local mix_shade = shade
    if mix_shade > 100 then
        mix_shade = 200 - mix_shade
    end
    if mix_shade < 50 then
        r, g, b = mix_rgb(0, 0, 0, r, g, b, (10 + mix_shade) / 60)
    else
        r, g, b = mix_rgb(r, g, b, 255, 255, 255, (mix_shade - 50) / 60)
    end
    local h, s, v = rgb_to_hsv(r, g, b)
    pen.cs = {
        color = (h / 360) * 100,
        saturation = s * 100,
        brightness = v * 100,
        shade = shade,
    }
    update_pen_rgb(pen)
end

function S.set_pen_shade(shade)
    local _, target = require_sprite("set_pen_shade")
    if target == nil then
        return
    end
    local value = to_number(shade) % 200
    if value < 0 then
        value = value + 200
    end
    local pen = target.pen
    pen.cs = copy_color_state(pen.cs)
    pen.cs.shade = value
    legacy_update_pen_color(pen)
end

function S.change_pen_shade(change)
    local _, target = require_sprite("change_pen_shade")
    if target == nil then
        return
    end
    local pen = target.pen
    local cs = pen.cs
    local value = (cs.shade + to_number(change)) % 200
    if value < 0 then
        value = value + 200
    end
    pen.cs = copy_color_state(cs)
    pen.cs.shade = value
    legacy_update_pen_color(pen)
end

function S.set_pen_hue(hue)
    local _, target = require_sprite("set_pen_hue")
    if target == nil then
        return
    end
    local pen = target.pen
    pen.cs = copy_color_state(pen.cs)
    pen.cs.color = wrap_clamp(to_number(hue) / 2, 0, 100)
    pen.transparency = 0
    legacy_update_pen_color(pen)
end

function S.change_pen_hue(change)
    local _, target = require_sprite("change_pen_hue")
    if target == nil then
        return
    end
    local pen = target.pen
    local cs = pen.cs
    pen.cs = copy_color_state(cs)
    pen.cs.color = wrap_clamp(cs.color + to_number(change) / 2, 0, 100)
    legacy_update_pen_color(pen)
end

return {
    require_sprite = require_sprite,
    apply_color_param = apply_color_param,
    pen_clear = S.pen_clear,
    stamp = S.stamp,
    pen_down = S.pen_down,
    pen_up = S.pen_up,
    set_pen_color = S.set_pen_color,
    set_or_change_color_param = set_or_change_color_param,
    change_pen_color_param = S.change_pen_color_param,
    set_pen_color_param = S.set_pen_color_param,
    change_pen_size = S.change_pen_size,
    set_pen_size = S.set_pen_size,
    legacy_update_pen_color = legacy_update_pen_color,
    set_pen_shade = S.set_pen_shade,
    change_pen_shade = S.change_pen_shade,
    set_pen_hue = S.set_pen_hue,
    change_pen_hue = S.change_pen_hue,
}
