-- inputs -- Input normalization, key/mouse/click and edge hat events.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB
local config = state.config
local decode_slice = state.decode_slice
local os_clock = state.os_clock

local values = require("scratch.runtime.values")
local to_boolean = values.to_boolean
local to_number = values.to_number
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target
local ordered_targets = runtime_mod.ordered_targets
local timer_seconds = runtime_mod.timer_seconds

local target = require("scratch.runtime.target")
local bounds_overlap = target.bounds_overlap
local point_in_bounds = target.point_in_bounds
local target_bounds = target.target_bounds
local target_bounds_edges = target.target_bounds_edges

local threads = require("scratch.runtime.threads")
local start_hats = threads.start_hats
local start_single_hat = threads.start_single_hat

local type = type
local tonumber = tonumber
local floor = math.floor
local char = string.char

-- ---------------------------------------------------------------------------
-- Inputs and hat events
-- ---------------------------------------------------------------------------

local function normalize_key_name(key)
    local cache = CONST.KEY_NAME_CACHE
    local cached = cache[key]
    if cached ~= nil then
        return cached
    end
    local name = to_string(key):lower()
    if name == " " or name == "spacebar" then
        name = "space"
    elseif name == "arrowup" or name == "up" then
        name = "up arrow"
    elseif name == "arrowdown" or name == "down" then
        name = "down arrow"
    elseif name == "arrowleft" or name == "left" then
        name = "left arrow"
    elseif name == "arrowright" or name == "right" then
        name = "right arrow"
    end
    cache[key] = name
    return name
end

local function clamp_mouse_x(value)
    local n = to_number(value)
    if n ~= n then return 0 end
    n = math.floor(n + 0.5)
    local half = CONST.STAGE_WIDTH / 2
    if n < -half then return -half end
    if n > half then return half end
    return n
end

local function clamp_mouse_y(value)
    local n = to_number(value)
    if n ~= n then return 0 end
    n = math.floor(n + 0.5)
    local half = CONST.STAGE_HEIGHT / 2
    if n < -half then return -half end
    if n > half then return half end
    return n
end

local function mouse_inside_stage(runtime)
    return runtime.mouse_x > -CONST.STAGE_WIDTH / 2 and runtime.mouse_x < CONST.STAGE_WIDTH / 2
        and runtime.mouse_y > -CONST.STAGE_HEIGHT / 2 and runtime.mouse_y < CONST.STAGE_HEIGHT / 2
end

local function update_inputs(runtime, frame_index)
    local source = runtime.options.inputs
    if type(source) == "function" then
        source = source(frame_index)
    end
    if source == nil then
        source = CONST.EMPTY_INPUTS
    end
    runtime.inputs = source
    runtime.frame_key_events = nil
    runtime.frame_mouse_events = nil

    if type(source.key_events) == "table" then
        runtime.frame_key_events = source.key_events
    else
        local raw_keys = source.keys
        local single_key = source.key
        if raw_keys == nil and single_key == nil then
            if runtime.keys_down ~= CONST.EMPTY_KEYS then
                runtime.prev_keys = runtime.keys_down
                runtime.keys_down = CONST.EMPTY_KEYS
            end
        else
            local keys = {}
            if type(raw_keys) == "table" then
                local list = {}
                for key, value in pairs(raw_keys) do
                    if type(key) == "number" and type(value) == "string" then
                        list[#list + 1] = value
                    elseif value then
                        list[#list + 1] = to_string(key)
                    end
                end
                table.sort(list)
                for i = 1, #list do
                    keys[normalize_key_name(list[i])] = true
                end
            end
            if single_key ~= nil then
                keys[normalize_key_name(single_key)] = true
            end
            runtime.prev_keys = runtime.keys_down
            runtime.keys_down = keys
        end
    end

    if type(source.mouse_events) == "table" then
        runtime.frame_mouse_events = source.mouse_events
    else
        if source.mouse_x ~= nil then
            runtime.mouse_x = clamp_mouse_x(source.mouse_x)
        end
        if source.mouse_y ~= nil then
            runtime.mouse_y = clamp_mouse_y(source.mouse_y)
        end
        runtime.prev_mouse_down = runtime.mouse_down
        if source.mouse_down ~= nil then
            runtime.mouse_down = to_boolean(source.mouse_down)
        end
    end
    if source.loudness ~= nil then
        runtime.loudness = to_number(source.loudness)
    end
    if source.username ~= nil then
        runtime.username = to_string(source.username)
    end

    local answer_events = runtime.answer_events
    if type(answer_events) == "table" then
        while runtime.answer_event_index <= #answer_events do
            local event = answer_events[runtime.answer_event_index]
            local due = tonumber(event.frame) or 0
            if due > frame_index then break end
            local force = event.force == true
            if not runtime.ask_pending and not force then break end
            runtime.answer_event_index = runtime.answer_event_index + 1
            local answer = to_string(event.answer or "")
            if runtime.ask_pending then
                runtime.ask_pending = false
                runtime.pending_answer = answer
            end
            if force then
                runtime.answer = answer
            end
        end
    end
end

local function process_key_events(runtime)
    local events = runtime.frame_key_events
    if type(events) == "table" then
        if runtime.keys_down == CONST.EMPTY_KEYS then
            runtime.keys_down = {}
        end
        for i = 1, #events do
            local event = events[i]
            local key = normalize_key_name(event.key)
            if event.down == true then
                runtime.keys_down[key] = true
                if key ~= "any" then
                    start_hats(runtime, "key_pressed", { key = key, restart = false })
                end
                start_hats(runtime, "key_pressed", { key = "any", restart = false })
            else
                runtime.keys_down[key] = nil
            end
        end
        return
    end
    local keys_down = runtime.keys_down
    if keys_down == CONST.EMPTY_KEYS then
        return
    end
    local pressed = {}
    local prev_keys = runtime.prev_keys
    for key, down in pairs(keys_down) do
        if down and not prev_keys[key] then
            pressed[#pressed + 1] = key
        end
    end
    if #pressed == 0 then
        return
    end
    table.sort(pressed)
    for i = 1, #pressed do
        local key = pressed[i]
        if key ~= "any" then
            start_hats(runtime, "key_pressed", { key = key, restart = false })
        end
        start_hats(runtime, "key_pressed", { key = "any", restart = false })
    end
end

CONST.PICK_ASSET_CACHE = {}
CONST.PICK_MODULES = {}

CONST.load_pick_module = function(name)
    local modules = CONST.PICK_MODULES
    local module = modules[name]
    if module == nil then
        local ok, loaded = pcall(require, name)
        if ok and type(loaded) == "table" then
            modules[name] = loaded
            return loaded
        end
        modules[name] = false
        return nil
    end
    return module or nil
end

CONST.pick_asset_path = function(asset)
    if type(asset) ~= "string" or asset == "" then
        return nil
    end
    if io == nil or io.open == nil then
        return nil
    end
    if asset:match("^%a:[/\\]") or asset:sub(1, 1) == "/" or asset:sub(1, 1) == "\\" then
        return asset
    end
    local path = (package and package.path) or ""
    for entry in path:gmatch("[^;]+") do
        local prefix = entry:match("^(.-)[/\\]stdlib[/\\]%?%.lua$")
        if prefix ~= nil then
            if prefix == "" then
                prefix = "."
            end
            local candidate = prefix .. "/assets/" .. asset
            local file = io.open(candidate, "rb")
            if file ~= nil then
                file:close()
                return candidate
            end
        end
    end
    local candidate = "assets/" .. asset
    local file = io.open(candidate, "rb")
    if file ~= nil then
        file:close()
        return candidate
    end
    return nil
end

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_VALUES = {}
for i = 1, #B64_ALPHABET do
    B64_VALUES[LIB.byte(B64_ALPHABET, i)] = i - 1
end

local function decode_base64(text)
    local out = {}
    local count = 0
    local acc = 0
    local bits = 0
    local started = os_clock()
    for i = 1, #text do
        local byte = LIB.byte(text, i)
        if byte == 61 then
            break
        end
        local value = B64_VALUES[byte]
        if value ~= nil then
            acc = acc * 64 + value
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                local divisor = 2 ^ bits
                count = count + 1
                out[count] = string.char(LIB.floor(acc / divisor) % 256)
                acc = acc % divisor
            end
        end
        if i % 4096 == 0 then
            started = decode_slice(started)
        end
    end
    return LIB.concat(out)
end

local function png_color_data(data)
    local png = CONST.load_pick_module("scratch.png")
    if png == nil or png.decode_bytes == nil then
        return nil
    end
    local ok, decoded = pcall(png.decode_bytes, data)
    if not ok or decoded == nil then
        return nil
    end
    local pixels = decoded.pixels
    local alpha = {}
    local rgb = {}
    local all_opaque = true
    local all_255 = true
    local started = os_clock()
    for i = 1, #pixels do
        local pixel = pixels[i]
        local a = pixel % 256
        if a == 0 then
            all_opaque = false
        end
        if a ~= 255 then
            all_255 = false
        end
        alpha[i] = char(a)
        rgb[i] = char(floor(pixel / 16777216) % 256,
            floor(pixel / 65536) % 256, floor(pixel / 256) % 256)
        if i % 4096 == 0 then
            started = decode_slice(started)
        end
    end
    return {
        kind = "png",
        w = decoded.w,
        h = decoded.h,
        alpha = LIB.concat(alpha),
        rgb = LIB.concat(rgb),
        all_opaque = all_opaque,
        all_255 = all_255,
    }
end

CONST.pick_asset_data = function(asset)
    local cache = CONST.PICK_ASSET_CACHE
    local entry = cache[asset]
    if entry ~= nil then
        return entry
    end
    local path = CONST.pick_asset_path(asset)
    if path == nil then
        cache[asset] = false
        return false
    end
    local file = io.open(path, "rb")
    if file == nil then
        cache[asset] = false
        return false
    end
    local data = file:read("*a")
    file:close()
    if data == nil then
        cache[asset] = false
        return false
    end
    local lower = LIB.lower(asset)
    local result = false
    if lower:sub(-4) == ".png" then
        result = png_color_data(data) or false
    elseif lower:sub(-4) == ".svg" then
        local svg = CONST.load_pick_module("scratch.svg_hit")
        if svg ~= nil and svg.parse ~= nil then
            local ok, parsed = pcall(svg.parse, data)
            if ok and parsed ~= nil then
                result = { kind = "svg", parsed = parsed }
                local has_image = LIB.find(data, "<image", 1, true) ~= nil
                local has_shape = LIB.find(data, "<path", 1, true) ~= nil or
                    LIB.find(data, "<rect", 1, true) ~= nil or
                    LIB.find(data, "<circle", 1, true) ~= nil or
                    LIB.find(data, "<ellipse", 1, true) ~= nil or
                    LIB.find(data, "<polygon", 1, true) ~= nil or
                    LIB.find(data, "<polyline", 1, true) ~= nil or
                    LIB.find(data, "<line", 1, true) ~= nil or
                    LIB.find(data, "<text", 1, true) ~= nil
                if has_image and not has_shape then
                    local b64 = data:match("base64,([A-Za-z0-9+/=%s]+)")
                    if b64 ~= nil then
                        local embedded = png_color_data(decode_base64(b64))
                        if embedded ~= nil then
                            result = embedded
                        end
                    end
                end
            end
        end
    end
    cache[asset] = result
    return result
end

CONST.pick_sampler = function(target)
    local effects = target.effects
    local mosaic = effects and effects.mosaic or 0
    local pixelate = effects and effects.pixelate or 0
    local whirl = effects and effects.whirl or 0
    local fisheye = effects and effects.fisheye or 0
    local x = target[15] or target.x or 0
    local y = target[16] or target.y or 0
    local direction = target.direction or 90
    local size = target[13] or target.size or 100
    local index = target[12] or target.current_costume or 0
    local style = target.rotation_style
    local s = target._pick_sampler
    if s ~= nil and s.direction == direction and s.size == size and
            s.costume == index and s.style == style and
            s.mosaic == mosaic and s.pixelate == pixelate and
            s.whirl == whirl and s.fisheye == fisheye then
        if s.x ~= x or s.y ~= y then
            s.x = x
            s.y = y
            s.version = (s.version or 0) + 1
            if s.valid then
                s.inv12 = s.base_inv12 - (s.inv00 * x + s.inv01 * y)
                s.inv13 = s.base_inv13 - (s.inv10 * x + s.inv11 * y)
            end
        end
        if s.valid then
            return s
        end
        return nil
    end
    local costumes = target[14] or target.costumes
    local costume = costumes and costumes[index + 1]
    if costume == nil then
        return nil
    end
    local w, h = costume.w, costume.h
    if w == nil or h == nil or w <= 0 or h <= 0 then
        return nil
    end
    local asset = costume.asset
    if asset == nil or asset == "" then
        return nil
    end
    local entry = CONST.pick_asset_data(asset)
    if entry == false then
        return nil
    end
    -- pick_asset_data can yield while decoding a large costume, so write the
    -- sampler only after it returns, and rebuild if the target moved meanwhile.
    if (target[15] or target.x or 0) ~= x or (target[16] or target.y or 0) ~= y or
            (target.direction or 90) ~= direction or
            (target[13] or target.size or 100) ~= size or
            (target[12] or target.current_costume or 0) ~= index or
            target.rotation_style ~= style then
        return CONST.pick_sampler(target)
    end
    local current_effects = target.effects
    if (current_effects and current_effects.mosaic or 0) ~= mosaic or
            (current_effects and current_effects.pixelate or 0) ~= pixelate or
            (current_effects and current_effects.whirl or 0) ~= whirl or
            (current_effects and current_effects.fisheye or 0) ~= fisheye then
        return CONST.pick_sampler(target)
    end
    local cx = costume.cx
    if cx == nil then
        cx = w / 2
    end
    local cy = costume.cy
    if cy == nil then
        cy = h / 2
    end
    local scale_x, scale_y = size, size
    local final_direction = direction
    if style == "don't rotate" then
        final_direction = 90
    elseif style == "left-right" then
        final_direction = 90
        if direction < 0 then
            scale_x = -size
        end
    end
    local rotation = (270 - final_direction) * LIB.pi / 180
    local c = LIB.cos(rotation)
    local sn = LIB.sin(rotation)
    local adjusted0 = (cx - w / 2) * scale_x / 100
    local adjusted1 = -((cy - h / 2) * scale_y / 100)
    local skin0 = w * scale_x / 100
    local skin1 = h * scale_y / 100
    local m00 = skin0 * c
    local m01 = skin0 * sn
    local m10 = skin1 * (-sn)
    local m11 = skin1 * c
    local tx = c * adjusted0 + (-sn) * adjusted1 + x
    local ty = sn * adjusted0 + c * adjusted1 + y
    local det = m00 * m11 - m01 * m10
    if det == 0 then
        return nil
    end
    local inv00 = m11 / det
    local inv01 = -m01 / det
    local inv10 = -m10 / det
    local inv11 = m00 / det
    if s == nil then
        s = {}
        target._pick_sampler = s
    end
    s.x = x
    s.y = y
    s.direction = direction
    s.size = size
    s.costume = index
    s.style = style
    s.mosaic = mosaic
    s.pixelate = pixelate
    s.whirl = whirl
    s.fisheye = fisheye
    s.version = (s.version or 0) + 1
    s.entry = entry
    s.inv00 = inv00
    s.inv01 = inv01
    s.inv10 = inv10
    s.inv11 = inv11
    s.base_inv12 = -(inv00 * (tx - x) + inv01 * (ty - y))
    s.base_inv13 = -(inv10 * (tx - x) + inv11 * (ty - y))
    s.inv12 = -(inv00 * tx + inv01 * ty)
    s.inv13 = -(inv10 * tx + inv11 * ty)
    local mosaic_n = 0
    if mosaic ~= 0 then
        mosaic_n = LIB.floor((LIB.abs(mosaic) + 10) / 10 + 0.5)
        if mosaic_n < 1 then
            mosaic_n = 1
        elseif mosaic_n > 512 then
            mosaic_n = 512
        end
    end
    s.mosaic_n = mosaic_n
    local pixelate_p = 0
    if pixelate ~= 0 then
        pixelate_p = LIB.abs(pixelate) / 10
    end
    s.pixelate_p = pixelate_p
    if pixelate_p > 0 then
        s.texel_x = w / pixelate_p
        s.texel_y = h / pixelate_p
    end
    s.whirl_angle = whirl ~= 0 and (-whirl * LIB.pi / 180) or 0
    local fish_power = 0
    if fisheye ~= 0 then
        fish_power = (fisheye + 100) / 100
        if fish_power < 0 then
            fish_power = 0
        end
    end
    s.fish_power = fish_power
    s.simple = mosaic == 0 and pixelate == 0 and whirl == 0 and fisheye == 0
    s.opaque = s.simple and entry.kind == "png" and entry.all_opaque == true and
        final_direction % 180 == 90
    s.valid = true
    return s
end

CONST.pick_uv_from = function(s, mx, my)
    local u = 0.5 - (mx * s.inv00 + my * s.inv10 + s.inv12)
    local v = (mx * s.inv01 + my * s.inv11 + s.inv13) + 0.5
    if s.simple then
        if u > -1e-6 and u < 1e-6 then
            u = 0
        end
        if v > -1e-6 and v < 1e-6 then
            v = 0
        end
        if u < -1e-9 or u > 1 + 1e-9 or v < -1e-9 or v > 1 + 1e-9 then
            return false
        end
        return s.entry, u, v
    end
    if LIB.abs(u) < 1e-6 then
        u = 0
    end
    if LIB.abs(v) < 1e-6 then
        v = 0
    end
    if u >= 0 and u < 1 and v >= 0 and v < 1 then
        local mosaic_n = s.mosaic_n
        if mosaic_n ~= 0 then
            u = (mosaic_n * u) % 1
            v = (mosaic_n * v) % 1
        end
        local pixelate_p = s.pixelate_p
        if pixelate_p > 0 then
            u = (LIB.floor(u * s.texel_x) + 0.5) / s.texel_x
            v = (LIB.floor(v * s.texel_y) + 0.5) / s.texel_y
        end
        local whirl = s.whirl
        if whirl ~= 0 then
            local ox = u - 0.5
            local oy = v - 0.5
            local magnitude = LIB.sqrt(ox * ox + oy * oy)
            local factor = 1 - magnitude / 0.5
            if factor < 0 then
                factor = 0
            end
            local actual = s.whirl_angle * factor * factor
            local sw = LIB.sin(actual)
            local cw = LIB.cos(actual)
            u = cw * ox + sw * oy + 0.5
            v = -sw * ox + cw * oy + 0.5
        end
        local fisheye = s.fisheye
        if fisheye ~= 0 then
            local vx = (u - 0.5) / 0.5
            local vy = (v - 0.5) / 0.5
            local length = LIB.sqrt(vx * vx + vy * vy)
            if length > 0 then
                local capped = length < 1 and length or 1
                local r = capped ^ s.fish_power * (length > 1 and length or 1)
                u = 0.5 + r * (vx / length) * 0.5
                v = 0.5 + r * (vy / length) * 0.5
            end
        end
    end
    if u < -1e-9 or u > 1 + 1e-9 or v < -1e-9 or v > 1 + 1e-9 then
        return false
    end
    return s.entry, u, v
end

CONST.pick_uv = function(target, mx, my)
    local sampler = CONST.pick_sampler(target)
    if sampler == nil then
        return nil
    end
    return CONST.pick_uv_from(sampler, mx, my)
end

CONST.pick_alpha_from = function(entry, u, v)
    if entry.kind == "png" then
        local px = LIB.floor(u * (entry.w - 1))
        local py = LIB.floor(v * (entry.h - 1))
        if px < 0 or px >= entry.w or py < 0 or py >= entry.h then
            return false
        end
        return entry.alpha:byte(py * entry.w + px + 1) > 0
    elseif entry.kind == "svg" then
        local svg = CONST.load_pick_module("scratch.svg_hit")
        if svg == nil or svg.contains == nil then
            return nil
        end
        if u < 0 then u = 0 elseif u > 1 then u = 1 end
        if v < 0 then v = 0 elseif v > 1 then v = 1 end
        return svg.contains(entry.parsed, u, v)
    end
    return nil
end

CONST.pick_alpha_from_sampler = function(s, mx, my)
    local entry, u, v = CONST.pick_uv_from(s, mx, my)
    if entry == nil then
        return nil
    end
    if entry == false then
        return false
    end
    if entry.kind == "png" then
        local px = LIB.floor(u * (entry.w - 1))
        local py = LIB.floor(v * (entry.h - 1))
        if px < 0 or px >= entry.w or py < 0 or py >= entry.h then
            return false
        end
        return entry.alpha:byte(py * entry.w + px + 1) > 0
    end
    return CONST.pick_alpha_from(entry, u, v)
end

CONST.pick_alpha_at = function(target, mx, my)
    local sampler = CONST.pick_sampler(target)
    if sampler == nil then
        return nil
    end
    return CONST.pick_alpha_from_sampler(sampler, mx, my)
end

local function touching_target(target, requested)
    if target == nil or target.is_stage then
        return false
    end
    local runtime = target.__runtime
    if requested == "_mouse_" then
        local alpha = CONST.pick_alpha_at(target, runtime.mouse_x, runtime.mouse_y)
        if alpha ~= nil then
            return alpha == true
        end
        local left, right, top, bottom = target_bounds_edges(target)
        if left == nil then
            return false
        end
        local x, y = runtime.mouse_x, runtime.mouse_y
        return x >= left and x <= right and y >= bottom and y <= top
    elseif requested == "_edge_" then
        local bounds = target_bounds(target)
        if bounds == nil then
            return false
        end
        return bounds.left < -config.stage_width / 2 or
            bounds.right > config.stage_width / 2 or
            bounds.top > config.stage_height / 2 or
            bounds.bottom < -config.stage_height / 2
    end
    if not target.visible then
        return false
    end
    local name = to_string(requested)
    local bounds = target_bounds(target)
    if bounds == nil then
        return false
    end
    local candidates = ordered_targets(runtime)
    for i = 1, #candidates do
        local other = candidates[i]
        if other.name == name and other.visible then
            local other_bounds = target_bounds(other)
            if other_bounds ~= nil and bounds_overlap(bounds, other_bounds) then
                return true
            end
        end
    end
    return false
end

CONST.pick_color_at = function(entry, u, v)
    if entry == nil or entry == false or entry.kind ~= "png" or entry.rgb == nil then
        return nil
    end
    local px = LIB.floor(u * (entry.w - 1))
    local py = LIB.floor(v * (entry.h - 1))
    if px < 0 or px >= entry.w or py < 0 or py >= entry.h then
        return nil
    end
    local index = py * entry.w + px
    local alpha = entry.alpha:byte(index + 1)
    if alpha == nil or alpha == 0 then
        return nil
    end
    local offset = index * 3
    return entry.rgb:byte(offset + 1), entry.rgb:byte(offset + 2), entry.rgb:byte(offset + 3), alpha
end

local function click_target(runtime)
    local targets = ordered_targets(runtime)
    local mx, my = runtime.mouse_x, runtime.mouse_y
    for i = #targets, 1, -1 do
        local target = targets[i]
        if not target.is_stage and target.visible then
            local effects = target.effects
            local ghost = effects and effects.ghost or 0
            if ghost < 100 then
                local alpha = CONST.pick_alpha_at(target, mx, my)
                if alpha == true then
                    return target
                elseif alpha == nil then
                    local bounds = target_bounds(target)
                    if bounds ~= nil and point_in_bounds(mx, my, bounds) then
                        return target
                    end
                end
            end
        end
    end
    return nil
end

local function start_click_hats(runtime, target, is_down)
    if target ~= nil then
        if target.draggable then
            if not is_down then
                start_hats(runtime, "this_sprite_clicked", { target = target, restart = true })
            end
        elseif is_down then
            start_hats(runtime, "this_sprite_clicked", { target = target, restart = true })
        end
    elseif is_down then
        start_hats(runtime, "stage_clicked", { restart = true })
    end
end

local function any_draggable(runtime)
    local targets = ordered_targets(runtime)
    for i = 1, #targets do
        local target = targets[i]
        if not target.is_stage and target.visible and target.draggable then
            return true
        end
    end
    return false
end

-- The hit test decodes the costume under the pointer, which for a large PNG
-- takes seconds in pure Lua. It runs in its own coroutine so a decode slice
-- can hand the frame back to the window; the scheduler resumes it each frame
-- and starts the click hat once the target is known. Trace runs never yield
-- here, so the hat still starts in the same frame.
local function dispatch_click(runtime, is_down)
    local co = coroutine.create(function()
        return click_target(runtime)
    end)
    local ok, result = coroutine.resume(co)
    if not ok then
        error("scratch: runtime error in click hit test: " .. tostring(result), 0)
    end
    if coroutine.status(co) == "dead" then
        start_click_hats(runtime, result, is_down)
        return
    end
    local pending = runtime.pending_clicks
    if pending == nil then
        pending = {}
        runtime.pending_clicks = pending
    end
    pending[#pending + 1] = { co = co, is_down = is_down }
end

local function resume_pending_clicks(runtime)
    local pending = runtime.pending_clicks
    if pending == nil or #pending == 0 then
        return
    end
    local i = 1
    while i <= #pending do
        local entry = pending[i]
        local ok, result = coroutine.resume(entry.co)
        if not ok then
            LIB.remove(pending, i)
            error("scratch: runtime error in click hit test: " .. tostring(result), 0)
        end
        if coroutine.status(entry.co) == "dead" then
            LIB.remove(pending, i)
            start_click_hats(runtime, result, entry.is_down)
        else
            i = i + 1
        end
    end
end

local function process_mouse_events(runtime)
    local events = runtime.frame_mouse_events
    if type(events) == "table" then
        for i = 1, #events do
            local event = events[i]
            if event.x ~= nil then
                runtime.mouse_x = clamp_mouse_x(event.x)
            end
            if event.y ~= nil then
                runtime.mouse_y = clamp_mouse_y(event.y)
            end
            if event.down ~= nil then
                local new_down = to_boolean(event.down)
                local old_down = runtime.mouse_down
                runtime.mouse_down = new_down
                if new_down ~= old_down and not event.was_dragged and not event.wasDragged
                    and mouse_inside_stage(runtime) then
                    if new_down or any_draggable(runtime) then
                        dispatch_click(runtime, new_down)
                    end
                end
            end
        end
        runtime.prev_mouse_down = runtime.mouse_down
        runtime.prev_click = runtime.inputs.click
        return
    end
    local click = runtime.inputs.click
    if click == nil and runtime.prev_click == nil and
            runtime.mouse_down == runtime.prev_mouse_down then
        return
    end
    local clicked = false
    local dispatched = false
    local target = nil
    if click then
        if click ~= runtime.prev_click then
            clicked = true
            if click == true then
                dispatched = true
                dispatch_click(runtime, true)
            elseif to_string(click):lower() == "stage" then
                target = nil
            else
                target = get_sprite_target(runtime, to_string(click))
            end
        end
    elseif runtime.mouse_down and not runtime.prev_mouse_down then
        if mouse_inside_stage(runtime) then
            clicked = true
            dispatched = true
            dispatch_click(runtime, true)
        end
    elseif runtime.prev_mouse_down and not runtime.mouse_down then
        if mouse_inside_stage(runtime) and any_draggable(runtime) then
            dispatch_click(runtime, false)
        end
    end
    runtime.prev_click = click
    if not clicked or dispatched then
        return
    end
    if target ~= nil then
        if target.draggable then
            return
        end
        start_hats(runtime, "this_sprite_clicked", { target = target, restart = true })
    else
        start_hats(runtime, "stage_clicked", { restart = true })
    end
end

local function process_edge_hats(runtime)
    if not runtime.has_edge_hats then
        return
    end
    local targets = ordered_targets(runtime)
    for i = 1, #targets do
        local target = targets[i]
        local values = runtime.edge_values[target]
        if values == nil then
            values = {}
            runtime.edge_values[target] = values
        end
        local scripts = target.scripts
        for j = 1, #scripts do
            local hat = scripts[j]
            if hat.kind == "greater_than" then
                local current_value
                if hat.menu == "timer" then
                    current_value = timer_seconds(runtime)
                else
                    current_value = runtime.loudness
                end
                local predicate = current_value > hat.value
                local old = values[hat]
                values[hat] = predicate
                if predicate and not old then
                    start_single_hat(runtime, target, hat, false)
                end
            elseif hat.kind == "touching" then
                local predicate = touching_target(target, hat.object)
                local old = values[hat]
                values[hat] = predicate
                if predicate and not old then
                    start_single_hat(runtime, target, hat, false)
                end
            end
        end
    end
end

return {
    normalize_key_name = normalize_key_name,
    clamp_mouse_x = clamp_mouse_x,
    clamp_mouse_y = clamp_mouse_y,
    mouse_inside_stage = mouse_inside_stage,
    update_inputs = update_inputs,
    process_key_events = process_key_events,
    click_target = click_target,
    start_click_hats = start_click_hats,
    resume_pending_clicks = resume_pending_clicks,
    process_mouse_events = process_mouse_events,
    process_edge_hats = process_edge_hats,
    touching_target = touching_target,
}
