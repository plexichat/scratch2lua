-- pen_helpers -- Pen drawing helpers (S.pen).
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local LIB = state.LIB
local is_target_object = state.is_target_object
local target_state = state.target_state

local values = require("scratch.runtime.values")
local to_number = values.to_number
local to_string = values.to_string

local target = require("scratch.runtime.target")
local ensure_pen_rgb = target.ensure_pen_rgb

local trace_support = require("scratch.runtime.trace_support")

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

local select = select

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
    local runtime = target[2]
    local pen = target[1]
    ensure_pen_rgb(pen)
    local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
    trace_support.pen_add_count(runtime,
        LIB.floor(x1 * 1000) + LIB.floor(y1 * 1000) * 7 +
        LIB.floor(x2 * 1000) * 13 + LIB.floor(y2 * 1000) * 31 +
        color * 37 + pen[5] * 101)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "line",
            x1 = x1, y1 = y1, x2 = x2, y2 = y2,
            color = color, size = pen[5],
            a = (100 - pen[6]) / 100,
        }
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
    segments = LIB.max(3, LIB.floor(segments or 24))
    for i = 0, segments do
        local angle = (i / segments) * LIB.pi * 2
        points[#points + 1] = cx + LIB.cos(angle) * radius
        points[#points + 1] = cy + LIB.sin(angle) * radius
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
    local sides = LIB.max(3, LIB.floor(to_number(arguments[first + 3] or 3)))
    local rotation = to_number(arguments[first + 4] or -90) * LIB.pi / 180
    local points = {}
    for i = 0, sides do
        local angle = rotation + (i / sides) * LIB.pi * 2
        points[#points + 1] = cx + LIB.cos(angle) * radius
        points[#points + 1] = cy + LIB.sin(angle) * radius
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
    local runtime = target[2]
    local text_x = x ~= nil and to_number(x) or target[15]
    local text_y = y ~= nil and to_number(y) or target[16]
    local text_size = size ~= nil and to_number(size) or target[13]
    trace_support.pen_add_count(runtime,
        LIB.floor(text_x * 1000) + LIB.floor(text_y * 1000) * 7 +
        LIB.floor(text_size * 1000) * 13 + #text * 17 + 888888)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "text",
            text = text,
            x = text_x,
            y = text_y,
            size = text_size,
            a = (100 - target[1][6]) / 100,
        }
    end
end

S.pen = pen_helpers

return {
    pen_helpers = pen_helpers,
}
