-- inputs -- Input normalization, key/mouse/click and edge hat events.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB

local values = require("scratch.runtime.values")
local to_boolean = values.to_boolean
local to_number = values.to_number
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target
local ordered_targets = runtime_mod.ordered_targets
local timer_seconds = runtime_mod.timer_seconds

local target = require("scratch.runtime.target")
local point_in_bounds = target.point_in_bounds
local target_bounds = target.target_bounds

local threads = require("scratch.runtime.threads")
local start_hats = threads.start_hats
local start_single_hat = threads.start_single_hat

local type = type
local tonumber = tonumber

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
        local png = CONST.load_pick_module("scratch.png")
        if png ~= nil and png.decode_bytes ~= nil then
            local ok, decoded = pcall(png.decode_bytes, data)
            if ok and decoded ~= nil then
                local pixels = decoded.pixels
                local alpha = {}
                for i = 1, #pixels do
                    alpha[i] = (pixels[i] % 256 > 0) and "\1" or "\0"
                end
                result = {
                    kind = "png",
                    w = decoded.w,
                    h = decoded.h,
                    alpha = LIB.concat(alpha),
                }
            end
        end
    elseif lower:sub(-4) == ".svg" then
        local svg = CONST.load_pick_module("scratch.svg_hit")
        if svg ~= nil and svg.parse ~= nil then
            local ok, parsed = pcall(svg.parse, data)
            if ok and parsed ~= nil then
                result = { kind = "svg", parsed = parsed }
            end
        end
    end
    cache[asset] = result
    return result
end

CONST.pick_alpha_at = function(target, mx, my)
    local costumes = target[14] or target.costumes
    local index = target[12] or target.current_costume or 0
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
    local cx = costume.cx
    if cx == nil then
        cx = w / 2
    end
    local cy = costume.cy
    if cy == nil then
        cy = h / 2
    end
    local size = target[13] or target.size or 100
    local direction = target.direction or 90
    local style = target.rotation_style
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
    local s = LIB.sin(rotation)
    local adjusted0 = (cx - w / 2) * scale_x / 100
    local adjusted1 = -((cy - h / 2) * scale_y / 100)
    local skin0 = w * scale_x / 100
    local skin1 = h * scale_y / 100
    local m00 = skin0 * c
    local m01 = skin0 * s
    local m10 = skin1 * (-s)
    local m11 = skin1 * c
    local tx = c * adjusted0 + (-s) * adjusted1 + (target[15] or target.x or 0)
    local ty = s * adjusted0 + c * adjusted1 + (target[16] or target.y or 0)
    local det = m00 * m11 - m01 * m10
    if det == 0 then
        return nil
    end
    local inv00 = m11 / det
    local inv01 = -m01 / det
    local inv10 = -m10 / det
    local inv11 = m00 / det
    local inv12 = -(inv00 * tx + inv01 * ty)
    local inv13 = -(inv10 * tx + inv11 * ty)
    local u = 0.5 - (mx * inv00 + my * inv10 + inv12)
    local v = (mx * inv01 + my * inv11 + inv13) + 0.5
    if LIB.abs(u) < 1e-6 then
        u = 0
    end
    if LIB.abs(v) < 1e-6 then
        v = 0
    end
    if u >= 0 and u < 1 and v >= 0 and v < 1 then
        local effects = target.effects
        if effects ~= nil then
            local mosaic = effects.mosaic or 0
            if mosaic ~= 0 then
                local m = LIB.floor((LIB.abs(mosaic) + 10) / 10 + 0.5)
                if m < 1 then
                    m = 1
                elseif m > 512 then
                    m = 512
                end
                u = (m * u) % 1
                v = (m * v) % 1
            end
            local pixelate = effects.pixelate or 0
            if pixelate ~= 0 then
                local p = LIB.abs(pixelate) / 10
                if p > 0 then
                    local texel_x = w / p
                    local texel_y = h / p
                    u = (LIB.floor(u * texel_x) + 0.5) / texel_x
                    v = (LIB.floor(v * texel_y) + 0.5) / texel_y
                end
            end
            local whirl = effects.whirl or 0
            if whirl ~= 0 then
                local angle = -whirl * LIB.pi / 180
                local ox = u - 0.5
                local oy = v - 0.5
                local magnitude = LIB.sqrt(ox * ox + oy * oy)
                local factor = 1 - magnitude / 0.5
                if factor < 0 then
                    factor = 0
                end
                local actual = angle * factor * factor
                local sw = LIB.sin(actual)
                local cw = LIB.cos(actual)
                u = cw * ox + sw * oy + 0.5
                v = -sw * ox + cw * oy + 0.5
            end
            local fisheye = effects.fisheye or 0
            if fisheye ~= 0 then
                local power = (fisheye + 100) / 100
                if power < 0 then
                    power = 0
                end
                local vx = (u - 0.5) / 0.5
                local vy = (v - 0.5) / 0.5
                local length = LIB.sqrt(vx * vx + vy * vy)
                if length > 0 then
                    local capped = length < 1 and length or 1
                    local r = capped ^ power * (length > 1 and length or 1)
                    u = 0.5 + r * (vx / length) * 0.5
                    v = 0.5 + r * (vy / length) * 0.5
                end
            end
        end
    end
    if u < -1e-9 or u > 1 + 1e-9 or v < -1e-9 or v > 1 + 1e-9 then
        return false
    end
    if entry.kind == "png" then
        local px = LIB.floor(u * (entry.w - 1))
        local py = LIB.floor(v * (entry.h - 1))
        if px < 0 or px >= entry.w or py < 0 or py >= entry.h then
            return false
        end
        return entry.alpha:byte(py * entry.w + px + 1) == 1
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
                    start_click_hats(runtime, click_target(runtime), new_down)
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
    local target = nil
    if click then
        if click ~= runtime.prev_click then
            clicked = true
            if click == true then
                target = click_target(runtime)
            elseif to_string(click):lower() == "stage" then
                target = nil
            else
                target = get_sprite_target(runtime, to_string(click))
            end
        end
    elseif runtime.mouse_down and not runtime.prev_mouse_down then
        if mouse_inside_stage(runtime) then
            clicked = true
            target = click_target(runtime)
        end
    elseif runtime.prev_mouse_down and not runtime.mouse_down then
        if mouse_inside_stage(runtime) then
            local up_target = click_target(runtime)
            if up_target ~= nil and up_target.draggable then
                start_hats(runtime, "this_sprite_clicked", { target = up_target, restart = true })
            end
        end
    end
    runtime.prev_click = click
    if not clicked then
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
    process_mouse_events = process_mouse_events,
    process_edge_hats = process_edge_hats,
}
