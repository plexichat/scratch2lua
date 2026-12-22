-- motion -- Motion blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local RT = state.RT
local config = state.config

local values = require("scratch.runtime.values")
local limit_precision = values.limit_precision
local round_half_up = values.round_half_up
local to_number = values.to_number
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target
local random_unit = runtime_mod.random_unit

local target = require("scratch.runtime.target")
local keep_in_fence_stage = target.keep_in_fence_stage
local set_target_direction = target.set_target_direction
local set_target_xy = target.set_target_xy
local target_bounds = target.target_bounds

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current
local yield_frame = threads.yield_frame

local type = type
local huge = math.huge

-- ---------------------------------------------------------------------------
-- Motion
-- ---------------------------------------------------------------------------

function S.move(steps)
    local target = RT.target
    if target == nil then
        require_current("move")
    end
    if target.is_stage then
        return
    end
    if type(steps) == "number" then
        if steps ~= steps then steps = 0 end
    else
        steps = to_number(steps)
    end
    local direction = target.direction
    local cos_dir, sin_dir
    if target._move_dir == direction then
        cos_dir = target._move_cos
        sin_dir = target._move_sin
    else
        local radians = (90 - direction) * LIB.pi / 180
        cos_dir = LIB.cos(radians)
        sin_dir = LIB.sin(radians)
        target._move_dir = direction
        target._move_cos = cos_dir
        target._move_sin = sin_dir
    end
    set_target_xy(target, target[15] + steps * cos_dir, target[16] + steps * sin_dir)
end

function S.turn_right(degrees)
    local target = RT.target
    if target == nil then
        require_current("turn_right")
    end
    if type(degrees) == "number" then
        if degrees ~= degrees then degrees = 0 end
    else
        degrees = to_number(degrees)
    end
    set_target_direction(target, target.direction + degrees)
end

function S.turn_left(degrees)
    local target = RT.target
    if target == nil then
        require_current("turn_left")
    end
    if type(degrees) == "number" then
        if degrees ~= degrees then degrees = 0 end
    else
        degrees = to_number(degrees)
    end
    set_target_direction(target, target.direction - degrees)
end

local function lookup_goto_position(runtime, target_name)
    if target_name == "_mouse_" then
        return runtime.mouse_x, runtime.mouse_y
    elseif target_name == "_random_" then
        return round_half_up(config.stage_width * (random_unit(runtime) - 0.5)),
            round_half_up(config.stage_height * (random_unit(runtime) - 0.5))
    end
    local other = get_sprite_target(runtime, target_name)
    if other == nil then
        return nil
    end
    return other.x, other.y
end

function S.goto_(target_name)
    local target = RT.target
    if target == nil then
        require_current("goto_")
    end
    if target.is_stage then
        return
    end
    local x, y = lookup_goto_position(target.__runtime, target_name)
    if x ~= nil then
        set_target_xy(target, x, y)
    end
end

function S.goto_xy(x, y)
    local target = RT.target
    if target == nil then
        require_current("goto_xy")
    end
    if target.is_stage then
        return
    end
    set_target_xy(target, x, y)
end

local function glide_to_position(target, seconds, end_x, end_y)
    if target.is_stage then
        return
    end
    local runtime = target.__runtime
    seconds = to_number(seconds)
    if seconds <= 0 then
        set_target_xy(target, end_x, end_y)
        return
    end
    local start_x, start_y = target[15], target[16]
    local duration = seconds * 1000
    local start_time = runtime.now
    yield_frame("glide")
    while true do
        local fraction = (runtime.now - start_time) / duration
        if fraction < 1 then
            set_target_xy(target,
                start_x + (end_x - start_x) * fraction,
                start_y + (end_y - start_y) * fraction)
            yield_frame("glide")
        else
            set_target_xy(target, end_x, end_y)
            return
        end
    end
end

function S.glide_to(seconds, target_name)
    local _, target = require_current("glide_to")
    local x, y = lookup_goto_position(target.__runtime, target_name)
    if x ~= nil then
        glide_to_position(target, seconds, x, y)
    end
end

function S.glide_to_xy(seconds, x, y)
    local _, target = require_current("glide_to_xy")
    glide_to_position(target, seconds, to_number(x), to_number(y))
end

function S.point_in_direction(direction)
    local _, target = require_current("point_in_direction")
    set_target_direction(target, direction)
end

function S.point_towards(target_name)
    local _, target = require_current("point_towards")
    if target.is_stage then
        return
    end
    local runtime = target.__runtime
    if target_name == "_random_" then
        set_target_direction(target, round_half_up(random_unit(runtime) * 360) - 180)
        return
    end
    local target_x, target_y
    if target_name == "_mouse_" then
        target_x, target_y = runtime.mouse_x, runtime.mouse_y
    else
        local other = get_sprite_target(runtime, target_name)
        if other == nil then
            return
        end
        target_x, target_y = other.x, other.y
    end
    local dx = target_x - target[15]
    local dy = target_y - target[16]
    set_target_direction(target, 90 - LIB.atan2(dy, dx) * 180 / LIB.pi)
end

function S.change_x(dx)
    local target = RT.target
    if target == nil then
        require_current("change_x")
    end
    if type(dx) == "number" then
        if dx ~= dx then dx = 0 end
    else
        dx = to_number(dx)
    end
    set_target_xy(target, target[15] + dx, target[16])
end

function S.set_x(x)
    local target = RT.target
    if target == nil then
        require_current("set_x")
    end
    set_target_xy(target, x, target[16])
end

function S.change_y(dy)
    local target = RT.target
    if target == nil then
        require_current("change_y")
    end
    if type(dy) == "number" then
        if dy ~= dy then dy = 0 end
    else
        dy = to_number(dy)
    end
    set_target_xy(target, target[15], target[16] + dy)
end

function S.set_y(y)
    local target = RT.target
    if target == nil then
        require_current("set_y")
    end
    set_target_xy(target, target[15], y)
end

function S.bounce_on_edge()
    local _, target = require_current("bounce_on_edge")
    if target.is_stage then
        return
    end
    local bounds = target_bounds(target)
    if bounds == nil then
        return
    end
    local distance_left = LIB.max(0, (config.stage_width / 2) + bounds.left)
    local distance_top = LIB.max(0, (config.stage_height / 2) - bounds.top)
    local distance_right = LIB.max(0, (config.stage_width / 2) - bounds.right)
    local distance_bottom = LIB.max(0, (config.stage_height / 2) + bounds.bottom)
    local nearest = nil
    local minimum = huge
    if distance_left < minimum then
        minimum = distance_left
        nearest = "left"
    end
    if distance_top < minimum then
        minimum = distance_top
        nearest = "top"
    end
    if distance_right < minimum then
        minimum = distance_right
        nearest = "right"
    end
    if distance_bottom < minimum then
        minimum = distance_bottom
        nearest = "bottom"
    end
    if minimum > 0 then
        return
    end
    local radians = (90 - target.direction) * LIB.pi / 180
    local dx = LIB.cos(radians)
    local dy = -LIB.sin(radians)
    if nearest == "left" then
        dx = LIB.max(0.2, LIB.abs(dx))
    elseif nearest == "top" then
        dy = LIB.max(0.2, LIB.abs(dy))
    elseif nearest == "right" then
        dx = 0 - LIB.max(0.2, LIB.abs(dx))
    elseif nearest == "bottom" then
        dy = 0 - LIB.max(0.2, LIB.abs(dy))
    end
    set_target_direction(target, LIB.atan2(dy, dx) * 180 / LIB.pi + 90)
    local fenced_x, fenced_y = keep_in_fence_stage(target, target[15], target[16])
    set_target_xy(target, fenced_x, fenced_y)
end

function S.set_rotation_style(style)
    local _, target = require_current("set_rotation_style")
    style = to_string(style)
    if CONST.ROTATION_STYLES[style] then
        target.rotation_style = style
    end
end

function S.x()
    local _, target = require_current("x")
    return limit_precision(target[15])
end

function S.y()
    local _, target = require_current("y")
    return limit_precision(target[16])
end

function S.direction()
    local _, target = require_current("direction")
    return target.direction
end

return {
    move = S.move,
    turn_right = S.turn_right,
    turn_left = S.turn_left,
    lookup_goto_position = lookup_goto_position,
    goto_ = S.goto_,
    goto_xy = S.goto_xy,
    glide_to_position = glide_to_position,
    glide_to = S.glide_to,
    glide_to_xy = S.glide_to_xy,
    point_in_direction = S.point_in_direction,
    point_towards = S.point_towards,
    change_x = S.change_x,
    set_x = S.set_x,
    change_y = S.change_y,
    set_y = S.set_y,
    bounce_on_edge = S.bounce_on_edge,
    set_rotation_style = S.set_rotation_style,
    x = S.x,
    y = S.y,
    direction = S.direction,
}
