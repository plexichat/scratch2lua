-- pen -- Pen blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local LIB = state.LIB
local RT = state.RT

local values = require("scratch.runtime.values")
local clamp = values.clamp
local hsv_to_rgb = values.hsv_to_rgb
local mix_rgb = values.mix_rgb
local rgb_to_hsv = values.rgb_to_hsv
local to_number = values.to_number
local to_string = values.to_string
local wrap_clamp = values.wrap_clamp

local target = require("scratch.runtime.target")
local apply_pen_color = target.apply_pen_color
local ensure_pen_rgb = target.ensure_pen_rgb
local update_pen_rgb = target.update_pen_rgb

local trace_support = require("scratch.runtime.trace_support")

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

-- ---------------------------------------------------------------------------
-- Pen
-- ---------------------------------------------------------------------------

local function require_sprite(name)
    local thread, target = require_current(name)
    if target.is_stage then
        return thread, nil
    end
    return thread, target
end

function S.pen_clear()
    local _, target = require_current("pen_clear")
    local runtime = target.__runtime
    if runtime[3] then
        runtime.pen_entries[#runtime.pen_entries + 1] = { op = "clear" }
    end
    runtime[1] = 0
    runtime[2] = 0
end

function S.stamp()
    local _, target = require_sprite("stamp")
    if target == nil then
        return
    end
    local runtime = target[2]
    trace_support.pen_add_count(runtime,
        LIB.floor(target[15] * 1000) + LIB.floor(target[16] * 1000) * 7 +
        LIB.floor(target.direction * 1000) * 13 +
        LIB.floor(target[13] * 1000) * 31 +
        (target[12] + 1) * 37 + 999999)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "stamp",
            x = target[15],
            y = target[16],
            direction = target.direction,
            size = target[13],
            costume = target[12] + 1,
            a = (100 - target[1][6]) / 100,
            target_ref = target,
        }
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
    local pen = target[1]
    pen[1] = true
    pen[11] = target[15]
    pen[12] = target[16]
    target._pen_down = true
end

function S.pen_up()
    local target = RT.target
    if target == nil then
        require_sprite("pen_up")
    end
    if target.is_stage then
        return
    end
    local pen = target[1]
    if pen[1] then
        local runtime = target[2]
        -- pen_down -> pen_up without moving draws a dot (a zero-length
        -- line, what PenSkin.drawPoint becomes); record it here, since
        -- record_pen_move only sees actual moves.
        if runtime ~= nil and runtime[3] and
                target[15] == pen[11] and target[16] == pen[12] and
                #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
            ensure_pen_rgb(pen)
            local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
            trace_support.pen_add_count(runtime,
                LIB.floor(target[15] * 1000) + LIB.floor(target[16] * 1000) * 7 +
                color * 37 + pen[5] * 101 + 777777)
            runtime.pen_entries[#runtime.pen_entries + 1] = {
                op = "dot",
                x = target[15], y = target[16],
                color = color, size = pen[5],
                a = (100 - pen[6]) / 100,
            }
        end
    end
    pen[1] = false
    target._pen_down = false
end

function S.set_pen_color(color)
    local _, target = require_sprite("set_pen_color")
    if target == nil then
        return
    end
    apply_pen_color(target[1], color)
end

local function set_or_change_color_param(param, value, change)
    local _, target = require_sprite("set_pen_color_param")
    if target == nil then
        return
    end
    if param ~= "color" and param ~= "saturation" and
            param ~= "brightness" and param ~= "transparency" then
        param = to_string(param):lower()
    end
    local pen = target[1]
    if param == "color" then
        pen[7] = wrap_clamp(value + (change and pen[7] or 0), 0, 100)
        pen[13] = true
    elseif param == "saturation" then
        pen[8] = clamp(value + (change and pen[8] or 0), 0, 100)
        pen[13] = true
    elseif param == "brightness" then
        pen[9] = clamp(value + (change and pen[9] or 0), 0, 100)
        pen[13] = true
    elseif param == "transparency" then
        pen[6] = clamp(value + (change and pen[6] or 0), 0, 100)
    else
        return
    end
end

function S.change_pen_color_param(param, value)
    set_or_change_color_param(param, to_number(value), true)
end

function S.set_pen_color_param(param, value)
    set_or_change_color_param(param, to_number(value), false)
end

function S.change_pen_size(change)
    local _, target = require_sprite("change_pen_size")
    if target == nil then
        return
    end
    local pen = target[1]
    pen[5] = clamp(pen[5] + to_number(change), 1, 1200)
end

function S.set_pen_size(size)
    local _, target = require_sprite("set_pen_size")
    if target == nil then
        return
    end
    target[1][5] = clamp(to_number(size), 1, 1200)
end

local function legacy_update_pen_color(pen)
    local r, g, b = hsv_to_rgb(pen[7] * 360 / 100, 1, 1)
    local shade = pen[10]
    if shade > 100 then
        shade = 200 - shade
    end
    if shade < 50 then
        r, g, b = mix_rgb(0, 0, 0, r, g, b, (10 + shade) / 60)
    else
        r, g, b = mix_rgb(r, g, b, 255, 255, 255, (shade - 50) / 60)
    end
    local h, s, v = rgb_to_hsv(r, g, b)
    pen[7] = (h / 360) * 100
    pen[8] = s * 100
    pen[9] = v * 100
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
    local pen = target[1]
    pen[10] = value
    legacy_update_pen_color(pen)
end

function S.change_pen_shade(change)
    local _, target = require_sprite("change_pen_shade")
    if target == nil then
        return
    end
    local pen = target[1]
    local value = (pen[10] + to_number(change)) % 200
    if value < 0 then
        value = value + 200
    end
    pen[10] = value
    legacy_update_pen_color(pen)
end

function S.set_pen_hue(hue)
    local _, target = require_sprite("set_pen_hue")
    if target == nil then
        return
    end
    local pen = target[1]
    pen[7] = wrap_clamp(to_number(hue) / 2, 0, 100)
    pen[6] = 0
    legacy_update_pen_color(pen)
end

function S.change_pen_hue(change)
    local _, target = require_sprite("change_pen_hue")
    if target == nil then
        return
    end
    local pen = target[1]
    pen[7] = wrap_clamp(pen[7] + to_number(change) / 2, 0, 100)
    legacy_update_pen_color(pen)
end

return {
    require_sprite = require_sprite,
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
