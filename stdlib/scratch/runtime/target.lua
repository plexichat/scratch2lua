-- target -- Target and pen state, variable shadows, bounds and movement.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB
local config = state.config

local values = require("scratch.runtime.values")
local clamp = values.clamp
local hsv_to_rgb = values.hsv_to_rgb
local round_half_up = values.round_half_up
local to_number = values.to_number
local to_string = values.to_string
local wrap_clamp = values.wrap_clamp

local trace_support = require("scratch.runtime.trace_support")
local PEN_LINE = trace_support.PEN_LINE
local PEN_SEGMENT_LIMIT = trace_support.PEN_SEGMENT_LIMIT
local PEN_MERGE_SLOT_LIMIT = PEN_SEGMENT_LIMIT * 8 - 8

local type = type
local tonumber = tonumber
local rawget = rawget
local math_type = math.type
local floor = LIB.floor
local ceil = LIB.ceil
local byte = LIB.byte

-- ---------------------------------------------------------------------------
-- Runtime state
-- ---------------------------------------------------------------------------

local function update_pen_rgb(pen)
    pen._last_color = nil
    local cs = pen.cs
    local r, g, b = hsv_to_rgb(cs.color * 360 / 100,
        cs.saturation / 100, cs.brightness / 100)
    cs.r, cs.g, cs.b = r, g, b
    pen._decimal = r * 65536 + g * 256 + b
end

local function ensure_pen_rgb(pen)
    if pen._decimal == nil then
        update_pen_rgb(pen)
    end
end

local function new_pen_state()
    local pen = {
        transparency = 0,
        size = 1,
        cs = {
            color = 66.66,
            saturation = 100,
            brightness = 100,
            shade = 50,
        },
    }
    update_pen_rgb(pen)
    return pen
end

local function pen_color_decimal(pen)
    local decimal = pen._decimal
    if decimal == nil then
        update_pen_rgb(pen)
        decimal = pen._decimal
    end
    return decimal
end

local function copy_plain_value(value)
    return value
end

local function copy_variable_map(source)
    local values = {}
    local names = {}
    for name, value in pairs(source) do
        values[name] = copy_plain_value(value)
        names[#names + 1] = name
    end
    table.sort(names)
    return values, names
end

local function copy_list_map(source)
    local lists = {}
    local names = {}
    for name, list in pairs(source) do
        local copy = {}
        for i = 1, #list do
            copy[i] = copy_plain_value(list[i])
        end
        lists[name] = copy
        names[#names + 1] = name
    end
    table.sort(names)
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
    n[name] = to_number(state.vars[name])
end

-- The lowercased string shadow is read only by comparisons and joins, but
-- building it costs a full number-to-string conversion. It is therefore built
-- on demand and cached against the value it was built from, so a read after a
-- write rebuilds it and no write site has to invalidate anything: every write
-- stays a plain table store, which is most of a pen-heavy frame.
local function new_string_shadow(state)
    local cache = {}
    return setmetatable({}, {
        __index = function(_, name)
            state.s_used = true
            local value = state.vars[name]
            local entry = cache[name]
            if entry ~= nil and entry[1] ~= nil and entry[1] == value then
                return entry[2]
            end
            local text = to_string(value):lower()
            cache[name] = { value, text }
            return text
        end,
    })
end

-- Emitted code writes variables as native field assignments (`self.vars.x = v`).
-- The proxy keeps the canonical raw table behind __index and refreshes the
-- numeric/string shadows and name list on every write through __newindex.
--
-- A numeric_only variable keeps no raw entry at all: the emitter writes only
-- its numeric shadow, so the raw table would hold the value the project started
-- with forever. Its entry is dropped once the shadow is built and the raw
-- table's __index answers for it from the numeric shadow, which keeps every
-- canonical read -- a trace, a clone, sensing "of", a get by name -- returning
-- the value the script last stored.
CONST.install_numeric_shadow_index = function(state, raw)
    setmetatable(raw, { __index = state.n })
end

local function add_variable_name(names, key)
    for i = 1, #names do
        if names[i] == key then
            return
        end
    end
    names[#names + 1] = key
    table.sort(names)
end

CONST.install_variable_proxy = function(state, raw, names, numeric_only)
    state.vars_raw = raw
    state.var_names = names
    state.vars = raw
    local n = {}
    state.n = n
    state.s = new_string_shadow(state)
    for name in pairs(raw) do
        refresh_variable_shadows(state, name)
    end
    if numeric_only ~= nil then
        for i = 1, #numeric_only do
            raw[numeric_only[i]] = nil
        end
        CONST.install_numeric_shadow_index(state, raw)
    end
    local FAST = rawget(_G, "__s2l_fast")
    if type(FAST) == "table" and FAST.var_proxy ~= nil then
        state.vars = FAST.var_proxy(raw, n, names)
        return
    end
    state.vars = setmetatable({}, {
        __index = raw,
        __newindex = function(_, key, value)
            local prev = n[key]
            if prev == value and value ~= nil then
                local raw_value = rawget(raw, key)
                if raw_value ~= nil and (raw_value ~= value or
                        (value == 0 and 1 / raw_value ~= 1 / value) or
                        (math_type ~= nil and math_type(raw_value) ~= math_type(value))) then
                    raw[key] = value
                end
                return
            end
            if type(value) == "number" then
                if prev == nil and raw[key] == nil then
                    add_variable_name(names, key)
                end
                raw[key] = value
                if value ~= value then
                    value = 0
                end
                n[key] = value
                return
            end
            local store = value == nil and "" or value
            if prev == nil and raw[key] == nil then
                add_variable_name(names, key)
            end
            raw[key] = store
            local nv = tonumber(store)
            if nv == nil then
                if type(store) == "string" then
                    local first = byte(store, 1)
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
            n[key] = nv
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
        variable_names = def.variable_names,
        variable_order = def.variable_order,
        list_aliases = def.list_names,
        list_order = def.list_order,
        effects = { color = 0, fisheye = 0, whirl = 0, pixelate = 0,
            mosaic = 0, brightness = 0, ghost = 0 },
        sound_effects = { pitch = 0, pan = 0 },
        say = "",
        say_type = "say",
        say_usage = 0,
        pen = (not is_clone) and new_pen_state() or nil,
        index = def.index,
        _appearance_version = 0,
        visual_version = 0,
        _pen_down = false,
    }
    if not is_clone then
        local raw_vars, var_names = copy_variable_map(def.variables)
        CONST.install_variable_proxy(target, raw_vars, var_names, def.numeric_only)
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

local color_samplers_active = false

local function note_color_samplers()
    color_samplers_active = true
end

local function touch_visual(target)
    if not color_samplers_active then
        return
    end
    local runtime = target.__runtime
    if runtime ~= nil and runtime._color_samplers ~= nil then
        target.visual_version = target.visual_version + 1
        runtime.scene_version = runtime.scene_version + 1
    end
end

local function set_target_costume(target, index)
    index = round_half_up(index)
    if index ~= index or index == math.huge or index == -math.huge then
        index = 0
    end
    local count = #target.costumes
    if count <= 0 then
        if target.current_costume ~= 0 then
            target.current_costume = 0
            target._appearance_version = target._appearance_version + 1
            touch_visual(target)
        end
        return
    end
    local next_costume = wrap_clamp(index, 0, count - 1)
    if next_costume ~= target.current_costume then
        target.current_costume = next_costume
        target._appearance_version = target._appearance_version + 1
        touch_visual(target)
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
    if width <= 0 or height <= 0 then
        width, height = 8, 8
    end
    local scale = target.size / 100
    local resolution = (costume and costume.resolution) or 1
    local cx = costume and costume.cx
    local cy = costume and costume.cy
    local center_x = (cx or (width * resolution / 2)) / resolution
    local center_y = (cy or (height * resolution / 2)) / resolution
    return {
        left = target.x - center_x * scale,
        right = target.x + (width - center_x) * scale,
        top = target.y + center_y * scale,
        bottom = target.y - (height - center_y) * scale,
    }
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
local FENCE_WIDTH = 15

-- target_bounds without the table: same expressions, four numbers. The fence
-- runs on every move, and building a bounds table per move was a measurable
-- share of a pen-heavy frame.
local function target_bounds_edges(target)
    if target.is_stage then
        return nil
    end
    local costume = target.costumes[target.current_costume + 1]
    local scale = target.size / 100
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
            width, height = 8, 8
        end
        local resolution = (costume and costume.resolution) or 1
        local cx = costume and costume.cx
        local cy = costume and costume.cy
        local center_x = (cx or (width * resolution / 2)) / resolution
        local center_y = (cy or (height * resolution / 2)) / resolution
        left_off = center_x * scale
        right_off = (width - center_x) * scale
        top_off = center_y * scale
        bottom_off = (height - center_y) * scale
        target._bounds_costume = costume
        target._bounds_scale = scale
        target._bounds_left = left_off
        target._bounds_right = right_off
        target._bounds_top = top_off
        target._bounds_bottom = bottom_off
    end
    local x, y = target.x, target.y
    return x - left_off, x + right_off, y + top_off, y - bottom_off
end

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
    local delta_x = new_x - target.x
    local delta_y = new_y - target.y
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
    if old_x == target.x and old_y == target.y then
        return
    end
    local color = pen_color_decimal(target.pen)
    trace_support.pen_add_count(runtime,
        floor(old_x * 1000) + floor(old_y * 1000) * 7 +
        floor(target.x * 1000) * 13 + floor(target.y * 1000) * 31 +
        color * 37 + target.pen.size * 101)
    if runtime.pen_store and runtime.pen_segments < PEN_SEGMENT_LIMIT then
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_LINE
        flat[n + 2] = old_x
        flat[n + 3] = old_y
        flat[n + 4] = target.x
        flat[n + 5] = target.y
        flat[n + 6] = color
        flat[n + 7] = target.pen.size
        flat[n + 8] = (100 - target.pen.transparency) / 100
        runtime.pen_n = n + 8
    end
end

-- `axis` is an internal fast-path hint: 1 when only x changes and y is the
-- caller's unchanged target.y, 2 for the symmetric change_y case. Callers
-- must pass the untouched coordinate read straight from `target`; nil writes
-- both coordinates.
local function set_target_xy(target, x, y, numeric, known_sprite, axis)
    if not known_sprite and target.is_stage then
        return
    end
    local write_x = axis ~= 2
    local write_y = axis ~= 1
    local runtime
    if color_samplers_active then
        runtime = target.__runtime
        if runtime ~= nil and runtime._color_samplers ~= nil then
            target.visual_version = target.visual_version + 1
            runtime.scene_version = runtime.scene_version + 1
        end
    end
    -- Emitted code passes numbers through scratch.num, so the common case is
    -- already numeric; only coerce when it is not. NaN still becomes 0, as
    -- to_number would.
    if numeric then
        if x ~= x then
            x = 0
            write_x = true
        end
        if y ~= y then
            y = 0
            write_y = true
        end
    else
        local nx = tonumber(x)
        if nx == nil then
            x = to_number(x)
            write_x = true
        elseif nx ~= nx then
            x = 0
            write_x = true
        else
            if nx ~= x then
                write_x = true
            end
            x = nx
        end
        local ny = tonumber(y)
        if ny == nil then
            y = to_number(y)
            write_y = true
        elseif ny ~= ny then
            y = 0
            write_y = true
        else
            if ny ~= y then
                write_y = true
            end
            y = ny
        end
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
            local costume = target.costumes[target.current_costume + 1]
            local scale = target.size / 100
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
                width, height = 8, 8
            end
            local resolution = (costume and costume.resolution) or 1
            local cx = costume and costume.cx
            local cy = costume and costume.cy
            local center_x = (cx or (width * resolution / 2)) / resolution
            local center_y = (cy or (height * resolution / 2)) / resolution
            left_off = center_x * scale
            right_off = (width - center_x) * scale
            top_off = center_y * scale
            bottom_off = (height - center_y) * scale
            local w = left_off + right_off
            local h = top_off + bottom_off
            local inset = floor((w < h and w or h) / 2)
            local fence = FENCE_WIDTH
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
            x = ceil(-fa)
            write_x = true
        elseif x > fb then
            x = floor(fb)
            write_x = true
        end
        if y < -fc then
            y = ceil(-fc)
            write_y = true
        elseif y > fd then
            y = floor(fd)
            write_y = true
        end
    end
    if not target._pen_down then
        if write_x then target.x = x end
        if write_y then target.y = y end
        return
    end
    if runtime == nil then
        runtime = target.__runtime
    end
    if runtime == nil or not runtime.pen_active then
        if write_x then target.x = x end
        if write_y then target.y = y end
        return
    end
    local pen = target.pen
    local pen_size = pen.size
    local pen_transparency = pen.transparency
    local old_x, old_y = target.x, target.y
    if old_x == x and old_y == y then
        return
    end
    if write_x then target.x = x end
    if write_y then target.y = y end
    local color = pen._decimal
    if color == nil then
        update_pen_rgb(pen)
        color = pen._decimal
    end
    runtime.pen_count = runtime.pen_count + 1
    if runtime.pen_merge then
        if runtime.pen_store then
            local flat = runtime.pen_flat
            local n = runtime.pen_n
            if n < PEN_MERGE_SLOT_LIMIT and n == runtime.pen_tail_n and
                    runtime.pen_tail_color == color and pen_transparency == 0 and
                    runtime.pen_tail_target == target and runtime.pen_tail_size == pen_size and
                    old_x == runtime.pen_tail_x2 and old_y == runtime.pen_tail_y2 and
                    ((old_y == y and runtime.pen_tail_y1 == y and
                      (x - old_x) * (old_x - runtime.pen_tail_x1) > 0) or
                     (old_x == x and runtime.pen_tail_x1 == x and
                      (y - old_y) * (old_y - runtime.pen_tail_y1) > 0)) then
                flat[n - 4] = x
                flat[n - 3] = y
                runtime.pen_tail_x2 = x
                runtime.pen_tail_y2 = y
            elseif n + 8 <= PEN_MERGE_SLOT_LIMIT then
                flat[n + 1] = PEN_LINE
                flat[n + 2] = old_x
                flat[n + 3] = old_y
                flat[n + 4] = x
                flat[n + 5] = y
                flat[n + 6] = color
                flat[n + 7] = pen_size
                flat[n + 8] = pen_transparency == 0 and 1.0 or (100 - pen_transparency) / 100
                runtime.pen_n = n + 8
                if pen_transparency == 0 then
                    runtime.pen_tail_n = n + 8
                    runtime.pen_tail_target = target
                    runtime.pen_tail_x1 = old_x
                    runtime.pen_tail_y1 = old_y
                    runtime.pen_tail_x2 = x
                    runtime.pen_tail_y2 = y
                    runtime.pen_tail_color = color
                    runtime.pen_tail_size = pen_size
                else
                    runtime.pen_tail_n = -1
                end
            end
        end
        return
    end
    local old_fx, old_fy
    if target._pen_fx_x == old_x then
        old_fx = target._pen_fx
    else
        old_fx = floor(old_x * 1000)
        target._pen_fx_x = old_x
        target._pen_fx = old_fx
    end
    if target._pen_fy_y == old_y then
        old_fy = target._pen_fy
    else
        old_fy = floor(old_y * 1000)
        target._pen_fy_y = old_y
        target._pen_fy = old_fy
    end
    local new_fx, new_fy
    if x == old_x then
        new_fx = old_fx
    else
        new_fx = floor(x * 1000)
        target._pen_fx_x = x
        target._pen_fx = new_fx
    end
    if y == old_y then
        new_fy = old_fy
    else
        new_fy = floor(y * 1000)
        target._pen_fy_y = y
        target._pen_fy = new_fy
    end
    local hash = old_fx + old_fy * 7 + new_fx * 13 + new_fy * 31 +
        color * 37 + pen_size * 101
    if hash < 0 or hash >= 2147483647 then
        hash = hash % 2147483647
    end
    local sum = runtime.pen_hash + hash
    if sum >= 2147483647 then
        sum = sum - 2147483647
    end
    runtime.pen_hash = sum
    if runtime.pen_store and runtime.pen_segments < PEN_SEGMENT_LIMIT then
        runtime.pen_segments = runtime.pen_segments + 1
        local flat = runtime.pen_flat
        local n = runtime.pen_n
        flat[n + 1] = PEN_LINE
        flat[n + 2] = old_x
        flat[n + 3] = old_y
        flat[n + 4] = x
        flat[n + 5] = y
        flat[n + 6] = color
        flat[n + 7] = pen_size
        flat[n + 8] = pen_transparency == 0 and 1.0 or (100 - pen_transparency) / 100
        runtime.pen_n = n + 8
    end
end

local function set_target_direction(target, direction)
    if target.is_stage then
        return
    end
    local number = tonumber(direction)
    if number == nil then
        direction = to_number(direction)
    elseif number ~= number then
        direction = 0
    else
        direction = number
    end
    if direction == LIB.huge or direction == -LIB.huge then
        return
    end
    target.direction = wrap_clamp(direction, -179, 180)
    touch_visual(target)
end

local function set_target_size(target, size)
    if target.is_stage then
        return
    end
    local number = tonumber(size)
    if number == nil then
        size = to_number(size)
    elseif number ~= number then
        size = 0
    else
        size = number
    end
    local costume = target.costumes[target.current_costume + 1]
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
                target._appearance_version = target._appearance_version + 1
                touch_visual(target)
            end
            target._size_costume = costume
            target._size_sw = sw
            target._size_sh = sh
            return
        end
    end
    if size ~= target.size then
        target.size = size
        target._appearance_version = target._appearance_version + 1
        touch_visual(target)
    end
    target._size_costume = costume
    target._size_sw = sw
    target._size_sh = sh
end

local function clear_target_effects(target)
    for name in pairs(target.effects) do
        target.effects[name] = 0
    end
    touch_visual(target)
end

return {
    update_pen_rgb = update_pen_rgb,
    ensure_pen_rgb = ensure_pen_rgb,
    new_pen_state = new_pen_state,
    pen_color_decimal = pen_color_decimal,
    copy_plain_value = copy_plain_value,
    copy_variable_map = copy_variable_map,
    copy_list_map = copy_list_map,
    attach_name_tracking = attach_name_tracking,
    refresh_variable_shadows = refresh_variable_shadows,
    new_target_state = new_target_state,
    current_costume = current_costume,
    costume_name = costume_name,
    set_target_costume = set_target_costume,
    target_bounds = target_bounds,
    bounds_overlap = bounds_overlap,
    point_in_bounds = point_in_bounds,
    target_bounds_edges = target_bounds_edges,
    keep_in_fence_stage = keep_in_fence_stage,
    record_pen_move = record_pen_move,
    set_target_xy = set_target_xy,
    set_target_direction = set_target_direction,
    set_target_size = set_target_size,
    clear_target_effects = clear_target_effects,
    touch_visual = touch_visual,
    note_color_samplers = note_color_samplers,
}
