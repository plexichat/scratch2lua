-- pen_helpers -- Pen drawing helpers (S.pen).
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local is_target_object = state.is_target_object
local target_state = state.target_state

local values = require("scratch.runtime.values")
local to_number = values.to_number
local to_string = values.to_string

local target = require("scratch.runtime.target")
local pen_color_decimal = target.pen_color_decimal

local trace_support = require("scratch.runtime.trace_support")
local PEN_LINE = trace_support.PEN_LINE
local PEN_TEXT = trace_support.PEN_TEXT
local PEN_SEGMENT_LIMIT = trace_support.PEN_SEGMENT_LIMIT

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

local function pack_values(...)
    return { n = select("#", ...), ... }
end

-- ---------------------------------------------------------------------------
-- Pen drawing helpers
-- ---------------------------------------------------------------------------

local pen_helpers = {}

local function drawing_target(name, first)
    if is_target_object(first) then
        local state = target_state(first)
        local next_index = 2
        return state, next_index
    end
    local _, target = require_current(name)
    return target, 1
end

local function append_drawn_segment(target, x1, y1, x2, y2)
    local runtime = target.__runtime
    local color = pen_color_decimal(target.pen)
    trace_support.pen_add_count(runtime,
        math.floor(x1 * 1000) + math.floor(y1 * 1000) * 7 +
        math.floor(x2 * 1000) * 13 + math.floor(y2 * 1000) * 31 +
        color * 37 + target.pen.size * 101)
    if runtime.pen_store and runtime.pen_segments < PEN_SEGMENT_LIMIT then
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_LINE
        flat[n + 2] = x1
        flat[n + 3] = y1
        flat[n + 4] = x2
        flat[n + 5] = y2
        flat[n + 6] = color
        flat[n + 7] = target.pen.size
        flat[n + 8] = (100 - target.pen.transparency) / 100
        runtime.pen_n = n + 8
    end
end

function pen_helpers.line(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.line", arguments[1])
    local x1 = to_number(arguments[first])
    local y1 = to_number(arguments[first + 1])
    local x2 = to_number(arguments[first + 2])
    local y2 = to_number(arguments[first + 3])
    append_drawn_segment(target, x1, y1, x2, y2)
end

function pen_helpers.triangle(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.triangle", arguments[1])
    local x1, y1 = to_number(arguments[first]), to_number(arguments[first + 1])
    local x2, y2 = to_number(arguments[first + 2]), to_number(arguments[first + 3])
    local x3, y3 = to_number(arguments[first + 4]), to_number(arguments[first + 5])
    append_drawn_segment(target, x1, y1, x2, y2)
    append_drawn_segment(target, x2, y2, x3, y3)
    append_drawn_segment(target, x3, y3, x1, y1)
end

local function pen_circle_points(cx, cy, radius, segments)
    local points = {}
    segments = math.max(3, math.floor(segments or 24))
    for i = 0, segments do
        local angle = (i / segments) * math.pi * 2
        points[#points + 1] = cx + math.cos(angle) * radius
        points[#points + 1] = cy + math.sin(angle) * radius
    end
    return points, segments
end

function pen_helpers.circle(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.circle", arguments[1])
    local cx = to_number(arguments[first])
    local cy = to_number(arguments[first + 1])
    local radius = to_number(arguments[first + 2])
    local segments = arguments[first + 3]
    local points, count = pen_circle_points(cx, cy, radius, segments)
    for i = 0, count - 1 do
        append_drawn_segment(target, points[i * 2 + 1], points[i * 2 + 2],
            points[i * 2 + 3], points[i * 2 + 4])
    end
end

function pen_helpers.polygon(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.polygon", arguments[1])
    local cx = to_number(arguments[first])
    local cy = to_number(arguments[first + 1])
    local radius = to_number(arguments[first + 2])
    local sides = math.max(3, math.floor(to_number(arguments[first + 3] or 3)))
    local rotation = to_number(arguments[first + 4] or -90) * math.pi / 180
    local points = {}
    for i = 0, sides do
        local angle = rotation + (i / sides) * math.pi * 2
        points[#points + 1] = cx + math.cos(angle) * radius
        points[#points + 1] = cy + math.sin(angle) * radius
    end
    for i = 0, sides - 1 do
        append_drawn_segment(target, points[i * 2 + 1], points[i * 2 + 2],
            points[i * 2 + 3], points[i * 2 + 4])
    end
end

function pen_helpers.text(...)
    local arguments = pack_values(...)
    local target, first = drawing_target("pen.text", arguments[1])
    local text = to_string(arguments[first])
    local x = arguments[first + 1]
    local y = arguments[first + 2]
    local size = arguments[first + 3]
    local runtime = target.__runtime
    local text_x = x ~= nil and to_number(x) or target.x
    local text_y = y ~= nil and to_number(y) or target.y
    local text_size = size ~= nil and to_number(size) or target.size
    trace_support.pen_add_count(runtime,
        math.floor(text_x * 1000) + math.floor(text_y * 1000) * 7 +
        math.floor(text_size * 1000) * 13 + #text * 17 + 888888)
    if runtime.pen_store and runtime.pen_segments < PEN_SEGMENT_LIMIT then
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_TEXT
        flat[n + 2] = text
        flat[n + 3] = text_x
        flat[n + 4] = text_y
        flat[n + 5] = text_size
        flat[n + 6] = (100 - target.pen.transparency) / 100
        runtime.pen_n = n + 6
    end
end

S.pen = pen_helpers

return {
    pen_helpers = pen_helpers,
}
