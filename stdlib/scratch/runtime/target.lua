-- target -- Target and pen state, variable shadows, bounds and movement.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB
local config = state.config

local values = require("scratch.runtime.values")
local cast_color = values.cast_color
local clamp = values.clamp
local hsv_to_rgb = values.hsv_to_rgb
local rgb_to_hsv = values.rgb_to_hsv
local round_half_up = values.round_half_up
local to_number = values.to_number
local to_string = values.to_string
local wrap_clamp = values.wrap_clamp

local trace_support = require("scratch.runtime.trace_support")

local type = type
local tonumber = tonumber
local rawget = rawget
local rawset = rawset
local setmetatable = setmetatable
local huge = math.huge

-- ---------------------------------------------------------------------------
-- Runtime state
-- ---------------------------------------------------------------------------

local function update_pen_rgb(pen)
    local r, g, b = hsv_to_rgb(pen[7] * 360 / 100,
        pen[8] / 100, pen[9] / 100)
    pen[2], pen[3], pen[4] = r, g, b
    pen[13] = false
end

local function ensure_pen_rgb(pen)
    if pen[13] then
        update_pen_rgb(pen)
    end
end

-- set_pen_color is called once per textured pixel. The decimal-to-HSV-to-RGB
-- round trip is deterministic, so cache the resulting pen fields by the raw
-- colour argument; the cache is bounded so arbitrary colours cannot grow it
-- without limit.
local function apply_pen_color(pen, color)
    local cache = CONST.PEN_COLOR_CACHE
    local entry = cache[color]
    if entry ~= nil then
        pen[7] = entry[1]
        pen[8] = entry[2]
        pen[9] = entry[3]
        pen[6] = entry[4]
        pen[10] = entry[5]
        pen[2] = entry[6]
        pen[3] = entry[7]
        pen[4] = entry[8]
        pen[13] = false
        return
    end
    local r, g, b, a = cast_color(color)
    local h, s, v = rgb_to_hsv(r, g, b)
    local pc = (h / 360) * 100
    local ps = s * 100
    local pv = v * 100
    local pt = 100 * (1 - (a / 255))
    local shade = pv / 2
    local rr, gg, bb = hsv_to_rgb(pc * 360 / 100, ps / 100, pv / 100)
    pen[7] = pc
    pen[8] = ps
    pen[9] = pv
    pen[6] = pt
    pen[10] = shade
    pen[2] = rr
    pen[3] = gg
    pen[4] = bb
    pen[13] = false
    local count = CONST.PEN_COLOR_CACHE_COUNT
    if count < 32768 and color ~= nil and color == color then
        cache[color] = { pc, ps, pv, pt, shade, rr, gg, bb }
        CONST.PEN_COLOR_CACHE_COUNT = count + 1
    end
end

local function new_pen_state()
    local pen = {
        [1] = false,
        [5] = 1,
        [6] = 0,
        [7] = 66.66,
        [8] = 100,
        [9] = 100,
        [10] = 50,
    }
    update_pen_rgb(pen)
    return pen
end

local function pen_color_decimal(pen)
    ensure_pen_rgb(pen)
    return pen[2] * 65536 + pen[3] * 256 + pen[4]
end

local function copy_variable_map(source)
    local values = {}
    local names = {}
    for name, value in pairs(source) do
        values[name] = value
        names[#names + 1] = name
    end
    LIB.sort(names)
    return values, names
end

local function copy_list_map(source)
    local lists = {}
    local names = {}
    for name, list in pairs(source) do
        local copy = {}
        for i = 1, #list do
            copy[i] = list[i]
        end
        lists[name] = copy
        names[#names + 1] = name
    end
    LIB.sort(names)
    return lists, names
end

CONST.NAME_TRACKING = setmetatable({}, { __mode = "k" })
CONST.NAME_TRACKING_NEWINDEX = function(tracked, key, value)
    local names = CONST.NAME_TRACKING[tracked]
    if names ~= nil then
        local found = false
        for i = 1, #names do
            if names[i] == key then
                found = true
                break
            end
        end
        if not found then
            names[#names + 1] = key
            LIB.sort(names)
        end
    end
    rawset(tracked, key, value)
end
CONST.NAME_TRACKING_MT = { __newindex = CONST.NAME_TRACKING_NEWINDEX }

local function attach_name_tracking(map, names)
    CONST.NAME_TRACKING[map] = names
    setmetatable(map, CONST.NAME_TRACKING_MT)
    return map
end

-- §3.0.1 typed shadows: beside the canonical value each variable keeps a
-- numeric form (self.n.x) and a lowercased string form (self.s.x) so emitted
-- code can use native operators on the right representation. Shadow tables
-- are refreshed at every runtime write site and at clone creation.
local function refresh_variable_shadows(state, name)
    local n = state.n
    if n == nil then
        return
    end
    n[name] = to_number((state.vars_raw or state.vars)[name])
end

-- The lowercased string shadow is read only by comparisons and joins. It is
-- computed on demand and never cached: a cached entry would have to be
-- invalidated on every variable write, and the hot pen loops write far more
-- often than any UI script reads the string form.
CONST.SHADOW_STATE_KEY = {}
CONST.STRING_SHADOW_INDEX = function(shadow, name)
    local state = rawget(shadow, CONST.SHADOW_STATE_KEY)
    return to_string(state.vars_raw[name]):lower()
end
CONST.STRING_SHADOW_MT = { __index = CONST.STRING_SHADOW_INDEX }

local function new_string_shadow(state)
    local shadow = {}
    rawset(shadow, CONST.SHADOW_STATE_KEY, state)
    return setmetatable(shadow, CONST.STRING_SHADOW_MT)
end

-- Variables are stored in a raw table; scripts read and write them through a
-- proxy whose __newindex keeps the numeric shadow and the sorted name list in
-- sync. The raw table is also exposed as state.vars_raw / state[6] so the
-- runtime's own hot writes can skip the metamethod.
CONST.install_variable_proxy = function(state, raw, names)
    state.vars_raw = raw
    state.var_names = names
    state.vars = raw
    state.n = {}
    state.s = new_string_shadow(state)
    for name in pairs(raw) do
        refresh_variable_shadows(state, name)
    end
    state.vars = setmetatable({}, {
        __index = raw,
        __newindex = function(_, key, value)
            local store = value == nil and "" or value
            if raw[key] == nil then
                names[#names + 1] = key
                LIB.sort(names)
            end
            raw[key] = store
            local n = state.n
            if n ~= nil then
                local nv = n[key]
                if nv ~= store then
                    if type(store) == "number" then
                        nv = store
                        if nv ~= nv then
                            nv = 0
                        end
                    else
                        nv = tonumber(store)
                        if nv ~= nil then
                            if nv ~= nv then
                                nv = 0
                            end
                        else
                            nv = to_number(store)
                        end
                    end
                    n[key] = nv
                end
            end
        end,
    })
end

local function new_target_state(def, is_original, is_clone, clone_sequence)
    local target = {
        def = def,
        name = def.name,
        is_stage = def.is_stage,
        is_original = is_original,
        is_clone = is_clone,
        clone_sequence = clone_sequence or 0,
        x = def.x,
        y = def.y,
        direction = def.direction,
        size = def.size,
        visible = def.visible,
        draggable = def.draggable,
        rotation_style = def.rotation_style,
        layer_order = def.layer_order,
        current_costume = def.current_costume,
        volume = def.volume,
        tempo = def.tempo,
        costumes = def.costumes,
        sounds = def.sounds,
        scripts = def.scripts,
        procedures = def.procedures,
        effects = { color = 0, fisheye = 0, whirl = 0, pixelate = 0,
            mosaic = 0, brightness = 0, ghost = 0 },
        sound_effects = { pitch = 0, pan = 0 },
        say = "",
        say_type = "say",
        say_usage = 0,
        pen = (not is_clone) and new_pen_state() or nil,
        index = def.index,
        _appearance_version = 0,
        _pen_down = false,
    }
    if not is_clone then
        local raw_vars, var_names = copy_variable_map(def.variables)
        CONST.install_variable_proxy(target, raw_vars, var_names)
        target.lists, target.list_names = copy_list_map(def.lists)
        attach_name_tracking(target.lists, target.list_names)
    end
    return target
end

local function current_costume(target)
    return target.costumes[target.current_costume + 1]
end

local function costume_name(target)
    local costume = current_costume(target)
    if costume == nil then
        return ""
    end
    return costume.name
end

local function set_target_costume(target, index)
    index = round_half_up(index)
    if index ~= index or index == huge or index == -huge then
        index = 0
    end
    local count = #target.costumes
    if count <= 0 then
        if target.current_costume ~= 0 then
            target.current_costume = 0
            target[12] = 0
            target._appearance_version = target._appearance_version + 1
        end
        return
    end
    local next_costume = wrap_clamp(index, 0, count - 1)
    if next_costume ~= target.current_costume then
        target.current_costume = next_costume
        target[12] = next_costume
        target._appearance_version = target._appearance_version + 1
    end
end

local function target_bounds(target)
    if target.is_stage then
        return nil
    end
    local costume = current_costume(target)
    local width, height = 0, 0
    if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
        width = costume.w
        height = costume.h
        if width <= 0 or height <= 0 then
            width, height = 0, 0
        end
    end
    local scale = target.size / 100
    if width <= 0 or height <= 0 then
        local half = 0.5 * scale
        return {
            left = target[15] - half,
            right = target[15] + half,
            top = target[16] + half,
            bottom = target[16] - half,
        }
    end
    local resolution = costume.resolution or 1
    local center_x = (costume.cx or (costume.w * resolution / 2)) / resolution
    local center_y = (costume.cy or (costume.h * resolution / 2)) / resolution
    return {
        left = target[15] - center_x * scale,
        right = target[15] + (width - center_x) * scale,
        top = target[16] + center_y * scale,
        bottom = target[16] - (height - center_y) * scale,
    }
end

-- target_bounds without the table: same expressions, four numbers. The fence
-- runs on every move, and building a bounds table per move was a measurable
-- share of a pen-heavy frame.
local function target_bounds_edges(target)
    if target.is_stage then
        return nil
    end
    local costume = target[14][target[12] + 1]
    local scale = target[13] / 100
    local left_off, right_off, top_off, bottom_off
    if target._bounds_costume == costume and target._bounds_scale == scale then
        left_off = target._bounds_left
        right_off = target._bounds_right
        top_off = target._bounds_top
        bottom_off = target._bounds_bottom
    else
        local width, height = 0, 0
        if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
            width = costume.w
            height = costume.h
            if width <= 0 or height <= 0 then
                width, height = 0, 0
            end
        end
        if width <= 0 or height <= 0 then
            local half = 0.5 * scale
            left_off, right_off, top_off, bottom_off = half, half, half, half
        else
            local resolution = costume.resolution or 1
            local center_x = (costume.cx or (costume.w * resolution / 2)) / resolution
            local center_y = (costume.cy or (costume.h * resolution / 2)) / resolution
            left_off = center_x * scale
            right_off = (width - center_x) * scale
            top_off = center_y * scale
            bottom_off = (height - center_y) * scale
        end
        target._bounds_costume = costume
        target._bounds_scale = scale
        target._bounds_left = left_off
        target._bounds_right = right_off
        target._bounds_top = top_off
        target._bounds_bottom = bottom_off
    end
    local x, y = target[15], target[16]
    return x - left_off, x + right_off, y + top_off, y - bottom_off
end

local function bounds_overlap(a, b)
    return a.left <= b.right and a.right >= b.left and
        a.bottom <= b.top and a.top >= b.bottom
end

local function point_in_bounds(x, y, bounds)
    return x >= bounds.left and x <= bounds.right and
        y >= bounds.bottom and y <= bounds.top
end

-- scratch-render RenderWebGL.js: a sprite must keep at least this many
-- pixels onscreen around the stage edge. SCRA-7 ported the exact clamp of
-- getFencedPositionOfDrawable (including its ceil/floor rounding) into
-- src/host/tw/tw_limits.c; this is that port.

-- scratch-vm RenderedTarget.keepInFence, used by ifOnEdgeBounce: clamp the
-- sprite's bounding box fully inside the stage rectangle. Unlike the
-- renderer fence above this is unconditional and keeps the whole box on
-- stage, so an 8x8 sprite bouncing at x=275 lands at 236, not 240.
local function keep_in_fence_stage(target, new_x, new_y)
    local bounds = target_bounds(target)
    if bounds == nil then
        return new_x, new_y
    end
    local fence_left = -config.stage_width / 2
    local fence_right = config.stage_width / 2
    local fence_top = config.stage_height / 2
    local fence_bottom = -config.stage_height / 2
    local delta_x = new_x - target[15]
    local delta_y = new_y - target[16]
    local left = bounds.left + delta_x
    local right = bounds.right + delta_x
    local top = bounds.top + delta_y
    local bottom = bounds.bottom + delta_y
    local dx, dy = 0, 0
    if left < fence_left then
        dx = dx + (fence_left - left)
    end
    if right > fence_right then
        dx = dx + (fence_right - right)
    end
    if top > fence_top then
        dy = dy + (fence_top - top)
    end
    if bottom < fence_bottom then
        dy = dy + (fence_bottom - bottom)
    end
    return new_x + dx, new_y + dy
end

local function record_pen_move(runtime, target, old_x, old_y)
    if target.is_stage or not target._pen_down then
        return
    end
    if old_x == target[15] and old_y == target[16] then
        return
    end
    local pen = target[1]
    ensure_pen_rgb(pen)
    local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
    trace_support.pen_add_count(runtime,
        LIB.floor(old_x * 1000) + LIB.floor(old_y * 1000) * 7 +
        LIB.floor(target[15] * 1000) * 13 + LIB.floor(target[16] * 1000) * 31 +
        color * 37 + pen[5] * 101)
    if runtime[3] and #runtime.pen_entries < trace_support.PEN_SEGMENT_LIMIT then
        runtime.pen_entries[#runtime.pen_entries + 1] = {
            op = "line",
            x1 = old_x, y1 = old_y, x2 = target[15], y2 = target[16],
            color = color, size = pen[5],
            a = (100 - pen[6]) / 100,
        }
    end
end

local function set_target_xy(target, x, y)
    if target[3] then
        return
    end
    -- Emitted code passes numbers through scratch.num, so the common case is
    -- already numeric; only coerce when it is not. NaN still becomes 0, as
    -- to_number would.
    local nx = tonumber(x)
    if nx == nil then
        x = to_number(x)
    elseif nx ~= nx then
        x = 0
    else
        x = nx
    end
    local ny = tonumber(y)
    if ny == nil then
        y = to_number(y)
    elseif ny ~= ny then
        y = 0
    else
        y = ny
    end
    if config.fencing then
        local sw, sh = config.stage_width, config.stage_height
        local fa, fb, fc, fd
        if target._fence_version == target._appearance_version
                and target._fence_sw == sw and target._fence_sh == sh then
            fa = target._fence_a
            fb = target._fence_b
            fc = target._fence_c
            fd = target._fence_d
        else
            local costume = target[14][target[12] + 1]
            local scale = target[13] / 100
            local left_off, right_off, top_off, bottom_off
            local width, height = 0, 0
            if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
                width = costume.w
                height = costume.h
                if width <= 0 or height <= 0 then
                    width, height = 0, 0
                end
            end
            if width <= 0 or height <= 0 then
                local half = 0.5 * scale
                left_off, right_off, top_off, bottom_off = half, half, half, half
            else
                local resolution = costume.resolution or 1
                local center_x = (costume.cx or (costume.w * resolution / 2)) / resolution
                local center_y = (costume.cy or (costume.h * resolution / 2)) / resolution
                left_off = center_x * scale
                right_off = (width - center_x) * scale
                top_off = center_y * scale
                bottom_off = (height - center_y) * scale
            end
            local w = left_off + right_off
            local h = top_off + bottom_off
            local inset = math.floor((w < h and w or h) / 2)
            local fence = CONST.FENCE_WIDTH
            if inset < fence then
                fence = inset
            end
            local sx = sw / 2 - fence
            local sy = sh / 2 - fence
            fa = sx + right_off
            fb = sx + left_off
            fc = sy + top_off
            fd = sy + bottom_off
            target._bounds_costume = costume
            target._bounds_scale = scale
            target._bounds_left = left_off
            target._bounds_right = right_off
            target._bounds_top = top_off
            target._bounds_bottom = bottom_off
            target._fence_version = target._appearance_version
            target._fence_sw = sw
            target._fence_sh = sh
            target._fence_a = fa
            target._fence_b = fb
            target._fence_c = fc
            target._fence_d = fd
        end
        if x < -fa then
            x = LIB.ceil(-fa)
        elseif x > fb then
            x = LIB.floor(fb)
        end
        if y < -fc then
            y = LIB.ceil(-fc)
        elseif y > fd then
            y = LIB.floor(fd)
        end
    end
    if not target._pen_down then
        target.x, target.y = x, y
        target[15], target[16] = x, y
        return
    end
    local runtime = target[2]
    if runtime == nil then
        target.x, target.y = x, y
        target[15], target[16] = x, y
        return
    end
    local pen = target[1]
    local old_x, old_y = target[15], target[16]
    target.x, target.y = x, y
    target[15], target[16] = x, y
    if old_x == x and old_y == y then
        return
    end
    ensure_pen_rgb(pen)
    local color = pen[2] * 65536 + pen[3] * 256 + pen[4]
    runtime[1] = runtime[1] + 1
    local hash = math.floor(old_x * 1000) + math.floor(old_y * 1000) * 7 +
        math.floor(x * 1000) * 13 + math.floor(y * 1000) * 31 +
        color * 37 + pen[5] * 101
    local sum = runtime[2] + hash % 2147483647
    if sum >= 2147483647 then
        sum = sum - 2147483647
    end
    runtime[2] = sum
    if runtime[3] then
        local entries = runtime.pen_entries
        local count = #entries
        if count < trace_support.PEN_SEGMENT_LIMIT then
            entries[count + 1] = {
                op = "line",
                x1 = old_x, y1 = old_y, x2 = x, y2 = y,
                color = color, size = pen[5],
                a = (100 - pen[6]) / 100,
            }
        end
    end
end

local function set_target_direction(target, direction)
    if target.is_stage then
        return
    end
    if type(direction) == "number" then
        if direction ~= direction then
            direction = 0
        end
    else
        direction = to_number(direction)
    end
    if direction == LIB.huge or direction == -LIB.huge then
        return
    end
    target.direction = wrap_clamp(direction, -179, 180)
end

local function set_target_size(target, size)
    if target.is_stage then
        return
    end
    if type(size) == "number" then
        if size ~= size then
            size = 0
        end
    else
        size = to_number(size)
    end
    local costume = target[14][target[12] + 1]
    local sw, sh = config.stage_width, config.stage_height
    if size == target.size and target._size_costume == costume
            and target._size_sw == sw and target._size_sh == sh then
        return
    end
    if costume ~= nil and costume.w ~= nil and costume.h ~= nil then
        local width = costume.w
        local height = costume.h
        if width > 0 and height > 0 then
            local minimum = costume._min_scale
            if minimum == nil then
                minimum = 5 / width
                local other = 5 / height
                if other > minimum then
                    minimum = other
                end
                if minimum > 1 then
                    minimum = 1
                end
                costume._min_scale = minimum
            end
            local maximum = costume._max_scale
            if maximum == nil or costume._max_sw ~= sw or costume._max_sh ~= sh then
                maximum = (1.5 * sw) / width
                local other_max = (1.5 * sh) / height
                if other_max < maximum then
                    maximum = other_max
                end
                costume._max_scale = maximum
                costume._max_sw = sw
                costume._max_sh = sh
            end
            local scaled = size / 100
            if scaled < minimum then
                scaled = minimum
            elseif scaled > maximum then
                scaled = maximum
            end
            local new_size = scaled * 100
            if new_size ~= target.size then
                target.size = new_size
                target[13] = new_size
                target._appearance_version = target._appearance_version + 1
            end
            target._size_costume = costume
            target._size_sw = sw
            target._size_sh = sh
            return
        end
    end
    if size ~= target.size then
        target.size = size
        target[13] = size
        target._appearance_version = target._appearance_version + 1
    end
    target._size_costume = costume
    target._size_sw = sw
    target._size_sh = sh
end

local function clear_target_effects(target)
    for name in pairs(target.effects) do
        target.effects[name] = 0
    end
end

return {
    update_pen_rgb = update_pen_rgb,
    ensure_pen_rgb = ensure_pen_rgb,
    apply_pen_color = apply_pen_color,
    new_pen_state = new_pen_state,
    pen_color_decimal = pen_color_decimal,
    copy_variable_map = copy_variable_map,
    copy_list_map = copy_list_map,
    attach_name_tracking = attach_name_tracking,
    refresh_variable_shadows = refresh_variable_shadows,
    new_target_state = new_target_state,
    current_costume = current_costume,
    costume_name = costume_name,
    set_target_costume = set_target_costume,
    target_bounds = target_bounds,
    target_bounds_edges = target_bounds_edges,
    bounds_overlap = bounds_overlap,
    point_in_bounds = point_in_bounds,
    keep_in_fence_stage = keep_in_fence_stage,
    record_pen_move = record_pen_move,
    set_target_xy = set_target_xy,
    set_target_direction = set_target_direction,
    set_target_size = set_target_size,
    clear_target_effects = clear_target_effects,
}
