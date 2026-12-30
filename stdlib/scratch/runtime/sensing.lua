-- sensing -- Sensing blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local RT = state.RT
local config = state.config
local decode_slice = state.decode_slice
local os_clock = state.os_clock

local values = require("scratch.runtime.values")
local to_number = values.to_number
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target
local ordered_targets = runtime_mod.ordered_targets
local parse_clock_local = runtime_mod.parse_clock_local

local target = require("scratch.runtime.target")
local costume_name = target.costume_name
local note_color_samplers = target.note_color_samplers

local threads = require("scratch.runtime.threads")
local clear_bubble_if_usage = threads.clear_bubble_if_usage
local require_current = threads.require_current
local set_bubble = threads.set_bubble
local yield_frame = threads.yield_frame

local inputs = require("scratch.runtime.inputs")
local normalize_key_name = inputs.normalize_key_name

local type = type
local floor = LIB.floor
local ceil = LIB.ceil
local byte = LIB.byte
local abs = LIB.abs

-- ---------------------------------------------------------------------------
-- Sensing
-- ---------------------------------------------------------------------------

function S.touching(requested)
    local target = RT.target
    if target == nil then
        local _, current = require_current("touching")
        target = current
    end
    return inputs.touching_target(target, requested)
end

local RGB_CACHE = {}
local RGB_CACHE_N = 0

local last_rgb_key
local last_rgb_r, last_rgb_g, last_rgb_b
local last_rgb_r8, last_rgb_g8, last_rgb_b16

local function color_rgb(color)
    local kind = type(color)
    if kind == "string" then
        if byte(color, 1) == 35 then
            local body = LIB.sub(color, 2)
            if #body == 3 then
                body = LIB.sub(body, 1, 1) .. LIB.sub(body, 1, 1) ..
                    LIB.sub(body, 2, 2) .. LIB.sub(body, 2, 2) ..
                    LIB.sub(body, 3, 3) .. LIB.sub(body, 3, 3)
            end
            local number = tonumber(body, 16) or 0
            number = number % 16777216
            local r = floor(number / 65536) % 256
            local g = floor(number / 256) % 256
            local b = number % 256
            return r, g, b, floor(r / 8), floor(g / 8), floor(b / 16)
        end
        color = to_number(color)
    elseif kind ~= "number" then
        color = to_number(color)
    end
    local key = color
    if key == last_rgb_key then
        return last_rgb_r, last_rgb_g, last_rgb_b, last_rgb_r8, last_rgb_g8, last_rgb_b16
    end
    local cached = RGB_CACHE[key]
    if cached ~= nil then
        last_rgb_key = key
        last_rgb_r, last_rgb_g, last_rgb_b = cached[1], cached[2], cached[3]
        last_rgb_r8, last_rgb_g8, last_rgb_b16 = cached[4], cached[5], cached[6]
        return cached[1], cached[2], cached[3], cached[4], cached[5], cached[6]
    end
    local number = floor(key) % 4294967296
    local r = floor(number / 65536) % 256
    local g = floor(number / 256) % 256
    local b = number % 256
    local r8 = floor(r / 8)
    local g8 = floor(g / 8)
    local b16 = floor(b / 16)
    if RGB_CACHE_N < 4096 then
        RGB_CACHE_N = RGB_CACHE_N + 1
        RGB_CACHE[key] = { r, g, b, r8, g8, b16 }
    end
    last_rgb_key = key
    last_rgb_r, last_rgb_g, last_rgb_b = r, g, b
    last_rgb_r8, last_rgb_g8, last_rgb_b16 = r8, g8, b16
    return r, g, b, r8, g8, b16
end

local function color_matches(r, g, b, tr, tg, tb)
    return LIB.floor(r / 8) == LIB.floor(tr / 8) and
        LIB.floor(g / 8) == LIB.floor(tg / 8) and
        LIB.floor(b / 16) == LIB.floor(tb / 16)
end

local function round_u8(value)
    if value <= 0 then
        return 0
    end
    if value >= 255 then
        return 255
    end
    local floor = LIB.floor(value)
    local diff = value - floor
    if diff > 0.5 then
        return floor + 1
    elseif diff < 0.5 then
        return floor
    elseif floor % 2 == 0 then
        return floor
    end
    return floor + 1
end

local PREMUL = {}
do
    for sr = 0, 255 do
        local base = sr * 256
        for sa = 0, 255 do
            local value = sr * (sa / 255)
            local floor = LIB.floor(value)
            local diff = value - floor
            if diff > 0.5 or (diff == 0.5 and floor % 2 == 1) then
                floor = floor + 1
            end
            PREMUL[base + sa] = floor
        end
    end
end

local function pen_samplers(runtime)
    local n = runtime.pen_color_stamp_n
    if runtime.pen_color_sampler_n == n and runtime.pen_color_samplers ~= nil then
        return runtime.pen_color_samplers
    end
    local stamps = runtime.pen_color_stamps
    local list = {}
    local i = 7
    while i <= n do
        local x = stamps[i - 6]
        local y = stamps[i - 5]
        local direction = stamps[i - 4]
        local size = stamps[i - 3]
        local costume = stamps[i - 2]
        local target = stamps[i - 1]
        local alpha = stamps[i]
        local costume_def = target.costumes[costume]
        if costume_def ~= nil then
            local stamp_target = {
                costumes = target.costumes,
                current_costume = costume - 1,
                x = x, y = y, direction = direction, size = size,
                rotation_style = target.rotation_style,
            }
            local sampler = CONST.pick_sampler(stamp_target)
            if sampler ~= nil then
                list[#list + 1] = { sampler = sampler, alpha = alpha }
            end
        end
        i = i + 7
    end
    runtime.pen_color_samplers = list
    runtime.pen_color_sampler_n = n
    return list
end

local function color_samplers(runtime, target)
    local sig = runtime.scene_version - (target.visual_version or 0)
    local cached = runtime._color_samplers
    if cached ~= nil and cached.sig == sig and cached.target == target then
        return cached.items, cached.gen
    end
    local originals = runtime.originals_sorted
    if originals == nil then
        ordered_targets(runtime)
        originals = runtime.originals_sorted
    end
    local clones = runtime.clones
    local n_orig = #originals
    local n_clones = #clones
    local total = 1 + n_orig + n_clones
    local sprites = {}
    local stage = nil
    for i = 1, total do
        local other
        if i == 1 then
            other = runtime.stage
        elseif i <= 1 + n_orig then
            other = originals[i - 1]
        else
            other = clones[i - 1 - n_orig]
        end
        if other ~= target and (other.is_stage or other.visible) then
            local sampler = CONST.pick_sampler(other)
            if sampler ~= nil then
                local ghost = other.effects and other.effects.ghost or 0
                local item = { sampler = sampler, ghost = ghost }
                if ghost ~= 0 then
                    local factor = (100 - ghost) / 100
                    if factor < 0 then
                        factor = 0
                    elseif factor > 1 then
                        factor = 1
                    end
                    local lut = {}
                    for v = 0, 255 do
                        lut[v] = round_u8(v * factor)
                    end
                    item.ghost_lut = lut
                end
                if other.is_stage then
                    stage = item
                else
                    sprites[#sprites + 1] = item
                end
            end
        end
    end
    local items = {}
    for i = #sprites, 1, -1 do
        items[#items + 1] = sprites[i]
    end
    local stamps = pen_samplers(runtime)
    for i = #stamps, 1, -1 do
        items[#items + 1] = stamps[i]
    end
    if stage ~= nil then
        items[#items + 1] = stage
    end
    local gen = (runtime._color_cache_gen or 0) + 1
    runtime._color_cache_gen = gen
    local final_sig = runtime.scene_version - (target.visual_version or 0)
    if final_sig == sig then
        runtime._color_samplers = { sig = sig, target = target, items = items, gen = gen }
        note_color_samplers()
    end
    return items, gen
end

local function sample_stage_color(runtime, items, px, py)
    local first = items[1]
    if first ~= nil then
        local alpha_scale = first.alpha
        if (alpha_scale == nil or alpha_scale == 1) and first.ghost_lut == nil then
            local sampler = first.sampler
            if sampler.opaque and sampler.entry.all_255 then
                local u = 0.5 - (px * sampler.inv00 + py * sampler.inv10 + sampler.inv12)
                local v = (px * sampler.inv01 + py * sampler.inv11 + sampler.inv13) + 0.5
                if u > -1e-6 and u < 1e-6 then
                    u = 0
                end
                if v > -1e-6 and v < 1e-6 then
                    v = 0
                end
                if u >= -1e-9 and u <= 1 + 1e-9 and v >= -1e-9 and v <= 1 + 1e-9 then
                    local entry = sampler.entry
                    local ex = floor(u * (entry.w - 1))
                    local ey = floor(v * (entry.h - 1))
                    if ex >= 0 and ex < entry.w and ey >= 0 and ey < entry.h then
                        local offset = (ey * entry.w + ex) * 3
                        local rgb = entry.rgb
                        return byte(rgb, offset + 1), byte(rgb, offset + 2), byte(rgb, offset + 3)
                    end
                end
            end
        end
    end
    local r, g, b = 0, 0, 0
    local blend = 1
    local pick_uv_from = CONST.pick_uv_from
    local premul = PREMUL
    for i = 1, #items do
        local item = items[i]
        local entry, u, v = pick_uv_from(item.sampler, px, py)
        if entry ~= nil and entry ~= false and entry.kind == "png" then
            local ex = floor(u * (entry.w - 1))
            local ey = floor(v * (entry.h - 1))
            if ex >= 0 and ex < entry.w and ey >= 0 and ey < entry.h then
                local index = ey * entry.w + ex
                local sa = byte(entry.alpha, index + 1)
                if sa ~= nil and sa > 0 then
                    local alpha_scale = item.alpha
                    if alpha_scale ~= nil and alpha_scale ~= 1 then
                        sa = round_u8(sa * alpha_scale)
                    end
                    if sa > 0 then
                        local offset = index * 3
                        local rgb = entry.rgb
                        local pr = premul[byte(rgb, offset + 1) * 256 + sa]
                        local pg = premul[byte(rgb, offset + 2) * 256 + sa]
                        local pb = premul[byte(rgb, offset + 3) * 256 + sa]
                        local pa = sa
                        local ghost_lut = item.ghost_lut
                        if ghost_lut ~= nil then
                            pr = ghost_lut[pr]
                            pg = ghost_lut[pg]
                            pb = ghost_lut[pb]
                            pa = ghost_lut[pa]
                        end
                        if blend == 1 then
                            r, g, b = pr, pg, pb
                        else
                            local vr = r + pr * blend
                            local fr = floor(vr)
                            local dr = vr - fr
                            if dr > 0.5 or (dr == 0.5 and fr % 2 == 1) then
                                fr = fr + 1
                            end
                            r = fr
                            local vg = g + pg * blend
                            local fg = floor(vg)
                            local dg = vg - fg
                            if dg > 0.5 or (dg == 0.5 and fg % 2 == 1) then
                                fg = fg + 1
                            end
                            g = fg
                            local vb = b + pb * blend
                            local fb = floor(vb)
                            local db = vb - fb
                            if db > 0.5 or (db == 0.5 and fb % 2 == 1) then
                                fb = fb + 1
                            end
                            b = fb
                        end
                        blend = blend * (1 - pa / 255)
                        if blend <= 0 then
                            return r, g, b
                        end
                    end
                end
            end
        end
    end
    if blend > 0 then
        local v = blend * 255
        local fr = floor(r + v)
        local dr = (r + v) - fr
        if dr > 0.5 or (dr == 0.5 and fr % 2 == 1) then
            fr = fr + 1
        end
        r = fr
        local fg = floor(g + v)
        local dg = (g + v) - fg
        if dg > 0.5 or (dg == 0.5 and fg % 2 == 1) then
            fg = fg + 1
        end
        g = fg
        local fb = floor(b + v)
        local db = (b + v) - fb
        if db > 0.5 or (db == 0.5 and fb % 2 == 1) then
            fb = fb + 1
        end
        b = fb
    end
    return r, g, b
end

local function sprite_pixel_bounds(target)
    if target.is_stage then
        return nil
    end
    local sw, sh = config.stage_width, config.stage_height
    local cache = target._pixel_bounds_cache
    local appearance = target._appearance_version
    local stale
    if cache == nil or cache.sw ~= sw or cache.sh ~= sh then
        stale = true
    elseif appearance ~= nil then
        stale = cache.appearance ~= appearance
    else
        stale = cache.costume ~= target.costumes[target.current_costume + 1] or
            cache.size ~= target.size
    end
    if stale then
        local costume = target.costumes[target.current_costume + 1]
        local size = target.size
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
        local scale = size / 100
        local resolution = (costume and costume.resolution) or 1
        local cx = costume and costume.cx
        local cy = costume and costume.cy
        local center_x = (cx or (width * resolution / 2)) / resolution
        local center_y = (cy or (height * resolution / 2)) / resolution
        cache = {
            appearance = appearance,
            costume = costume, size = size, sw = sw, sh = sh,
            left_off = center_x * scale,
            right_off = (width - center_x) * scale,
            bottom_off = (height - center_y) * scale,
            top_off = center_y * scale,
            half_w = sw / 2,
            half_h = sh / 2,
            tx = false,
            ty = false,
        }
        target._pixel_bounds_cache = cache
    end
    local tx, ty = target.x, target.y
    if cache.tx == tx and cache.ty == ty then
        if cache.left == nil then
            return nil
        end
        return cache.left, cache.right, cache.bottom, cache.top
    end
    local raw_left, raw_right, raw_bottom, raw_top
    if cache.raw_left ~= nil then
        local dx = tx - cache.tx
        local dy = ty - cache.ty
        if dx % 1 == 0 and dy % 1 == 0 then
            raw_left = cache.raw_left + dx
            raw_right = cache.raw_right + dx
            raw_bottom = cache.raw_bottom + dy
            raw_top = cache.raw_top + dy
        end
    end
    if raw_left == nil then
        raw_left = ceil(tx - cache.left_off)
        raw_right = floor(tx + cache.right_off)
        raw_bottom = ceil(ty - cache.bottom_off)
        raw_top = floor(ty + cache.top_off)
    end
    local left, right, bottom, top = raw_left, raw_right, raw_bottom, raw_top
    local half_w = cache.half_w
    local half_h = cache.half_h
    if left < -half_w then left = -half_w end
    if right > half_w then right = half_w end
    if bottom < -half_h then bottom = -half_h end
    if top > half_h then top = half_h end
    cache.tx = tx
    cache.ty = ty
    cache.raw_left = raw_left
    cache.raw_right = raw_right
    cache.raw_bottom = raw_bottom
    cache.raw_top = raw_top
    if left > right or bottom > top then
        cache.left = nil
        return nil
    end
    cache.left = left
    cache.right = right
    cache.bottom = bottom
    cache.top = top
    return left, right, bottom, top
end

function S.touching_color(color)
    local target = RT.target
    if target == nil then
        local _, current = require_current("touching_color")
        target = current
    end
    if target.is_stage then
        return false
    end
    local own_sampler = CONST.pick_sampler(target)
    if own_sampler == nil then
        return false
    end
    local left, right, bottom, top = sprite_pixel_bounds(target)
    if left == nil then
        return false
    end
    local tr8, tg8, tb16
    if type(color) == "number" then
        local number = floor(color) % 4294967296
        tr8 = floor(number / 524288) % 32
        tg8 = floor(number / 2048) % 32
        tb16 = floor(number / 16) % 16
    else
        local _, _, _, r8, g8, b16 = color_rgb(color)
        tr8, tg8, tb16 = r8, g8, b16
    end
    local runtime = target.__runtime
    local cached = runtime._color_samplers
    local sig = runtime.scene_version - (target.visual_version or 0)
    local items, gen
    if cached ~= nil and cached.sig == sig and cached.target == target then
        items, gen = cached.items, cached.gen
    else
        items, gen = color_samplers(runtime, target)
    end
    local cache = runtime._color_cache
    if cache == nil then
        cache = {}
        runtime._color_cache = cache
    end
    local gen_base = gen * 16777216
    local gen_end = gen_base + 16777216
    local target_key = gen_base + tr8 * 4096 + tg8 * 256 + tb16
    local own_opaque = own_sampler.opaque
    if own_opaque and left == right and bottom == top then
        local idx = (bottom + 181) * 482 + (left + 241) + 1
        local packed = cache[idx]
        if packed == target_key then
            return true
        end
        if packed == nil or packed < gen_base or packed >= gen_end then
            local r, g, b = sample_stage_color(runtime, items, left, bottom)
            local key = gen_base + floor(r / 8) * 4096 + floor(g / 8) * 256 + floor(b / 16)
            cache[idx] = key
            return key == target_key
        end
        return false
    end
    local pick_uv_from = CONST.pick_uv_from
    local pick_alpha_from = CONST.pick_alpha_from
    local started
    local ticks = 0
    for py = bottom, top do
        local row_base = (py + 181) * 482 + 241 + 1
        for px = left, right do
            ticks = ticks + 1
            if ticks >= 4096 then
                ticks = 0
                started = decode_slice(started or os_clock())
            end
            local opaque
            if own_opaque then
                opaque = true
            else
                local entry, u, v = pick_uv_from(own_sampler, px, py)
                if entry ~= nil and entry ~= false then
                    if entry.kind == "png" then
                        local ex = floor(u * (entry.w - 1))
                        local ey = floor(v * (entry.h - 1))
                        opaque = ex >= 0 and ex < entry.w and ey >= 0 and ey < entry.h and
                            byte(entry.alpha, ey * entry.w + ex + 1) > 0
                    else
                        opaque = pick_alpha_from(entry, u, v) == true
                    end
                end
            end
            if opaque then
                local idx = row_base + px
                local packed = cache[idx]
                if packed == target_key then
                    return true
                end
                if packed == nil or packed < gen_base or packed >= gen_end then
                    local r, g, b = sample_stage_color(runtime, items, px, py)
                    local key = gen_base + floor(r / 8) * 4096 + floor(g / 8) * 256 + floor(b / 16)
                    cache[idx] = key
                    if key == target_key then
                        return true
                    end
                end
            end
        end
    end
    return false
end

function S.color_touching_color(color, other_color)
    local target = RT.target
    if target == nil then
        local _, current = require_current("color_touching_color")
        target = current
    end
    if target.is_stage then
        return false
    end
    local own_sampler = CONST.pick_sampler(target)
    if own_sampler == nil then
        return false
    end
    local left, right, bottom, top = sprite_pixel_bounds(target)
    if left == nil then
        return false
    end
    local ar8, ag8, ab16
    if type(color) == "number" then
        local number = floor(color) % 4294967296
        ar8 = floor(number / 524288) % 32
        ag8 = floor(number / 2048) % 32
        ab16 = floor(number / 16) % 16
    else
        local _, _, _, r8, g8, b16 = color_rgb(color)
        ar8, ag8, ab16 = r8, g8, b16
    end
    local br8, bg8, bb16
    if type(other_color) == "number" then
        local number = floor(other_color) % 4294967296
        br8 = floor(number / 524288) % 32
        bg8 = floor(number / 2048) % 32
        bb16 = floor(number / 16) % 16
    else
        local _, _, _, r8, g8, b16 = color_rgb(other_color)
        br8, bg8, bb16 = r8, g8, b16
    end
    local runtime = target.__runtime
    local cached = runtime._color_samplers
    local sig = runtime.scene_version - (target.visual_version or 0)
    local items, gen
    if cached ~= nil and cached.sig == sig and cached.target == target then
        items, gen = cached.items, cached.gen
    else
        items, gen = color_samplers(runtime, target)
    end
    local cache = runtime._color_cache
    if cache == nil then
        cache = {}
        runtime._color_cache = cache
    end
    local gen_base = gen * 16777216
    local gen_end = gen_base + 16777216
    local other_key = gen_base + br8 * 4096 + bg8 * 256 + bb16
    local pick_uv_from = CONST.pick_uv_from
    local pick_color_at = CONST.pick_color_at
    local started
    local ticks = 0
    for py = bottom, top do
        local row_base = (py + 181) * 482 + 241 + 1
        for px = left, right do
            ticks = ticks + 1
            if ticks >= 4096 then
                ticks = 0
                started = decode_slice(started or os_clock())
            end
            local entry, u, v = pick_uv_from(own_sampler, px, py)
            if entry ~= nil and entry ~= false then
                local sr, sg, sb = pick_color_at(entry, u, v)
                if sr ~= nil and floor(sr / 8) == ar8 and floor(sg / 8) == ag8 and floor(sb / 16) == ab16 then
                    local idx = row_base + px
                    local packed = cache[idx]
                    if packed == other_key then
                        return true
                    end
                    if packed == nil or packed < gen_base or packed >= gen_end then
                        local r, g, b = sample_stage_color(runtime, items, px, py)
                        local key = gen_base + floor(r / 8) * 4096 + floor(g / 8) * 256 + floor(b / 16)
                        cache[idx] = key
                        if key == other_key then
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

function S.distance_to(requested)
    local _, target = require_current("distance_to")
    if target.is_stage then
        return 10000
    end
    local runtime = target.__runtime
    local target_x, target_y
    if requested == "_mouse_" then
        target_x, target_y = runtime.mouse_x, runtime.mouse_y
    else
        local other = get_sprite_target(runtime, requested)
        if other == nil then
            return 10000
        end
        target_x, target_y = other.x, other.y
    end
    local dx = target.x - target_x
    local dy = target.y - target_y
    return math.sqrt(dx * dx + dy * dy)
end

local function try_host_answer(runtime, question)
    if runtime.pending_answer ~= nil then
        local value = runtime.pending_answer
        runtime.pending_answer = nil
        return value
    end
    local options = runtime.options
    if type(options.answer) == "function" then
        local value = options.answer(question)
        if value ~= nil then
            return to_string(value)
        end
    end
    local source = runtime.inputs and runtime.inputs.answer
    if type(source) == "function" then
        local value = source(question)
        if value ~= nil then
            return to_string(value)
        end
    elseif type(source) == "table" then
        local value = source[runtime.answer_queue_index]
        if value ~= nil then
            runtime.answer_queue_index = runtime.answer_queue_index + 1
            return to_string(value)
        end
    elseif source ~= nil then
        return to_string(source)
    end
    return nil
end

function S.ask_and_wait(question)
    local _, target = require_current("ask_and_wait")
    local runtime = target.__runtime
    question = to_string(question)
    runtime.question = question
    local in_bubble = (target.visible and not target.is_stage) and true or false
    runtime.ask_in_bubble = in_bubble
    runtime.ask_thread = RT.thread
    runtime.ask_target = target
    local usage = nil
    if in_bubble then
        usage = set_bubble(target, question, "say")
    end
    runtime.ask_bubble_usage = usage
    runtime.answer_ready = false
    runtime.ask_pending = true
    yield_frame("ask_and_wait")
    while not runtime.answer_ready do
        local value = try_host_answer(runtime, question)
        if value ~= nil then
            runtime.answer = value
            runtime.answer_ready = true
            runtime.ask_pending = false
        else
            runtime.ask_pending = true
            yield_frame("ask_and_wait")
        end
    end
    runtime.ask_pending = false
    runtime.answer_ready = false
    runtime.question = ""
    runtime.ask_in_bubble = false
    runtime.ask_thread = nil
    runtime.ask_target = nil
    runtime.ask_bubble_usage = nil
    if usage ~= nil then
        clear_bubble_if_usage(target, usage)
    end
end

function S.answer()
    local _, target = require_current("answer")
    return target.__runtime.answer
end

function S.key_pressed(key)
    local target = RT.target
    if target == nil then
        require_current("key_pressed")
    end
    local runtime = target.__runtime
    local name = normalize_key_name(key)
    if name == "any" then
        for _, down in pairs(runtime.keys_down) do
            if down then
                return true
            end
        end
        return false
    end
    return runtime.keys_down[name] == true
end

function S.mouse_down()
    local target = RT.target
    if target == nil then
        require_current("mouse_down")
    end
    return target.__runtime.mouse_down
end

function S.mouse_x()
    local _, target = require_current("mouse_x")
    return target.__runtime.mouse_x
end

function S.mouse_y()
    local _, target = require_current("mouse_y")
    return target.__runtime.mouse_y
end

function S.set_drag_mode(mode)
    local _, target = require_current("set_drag_mode")
    if target.is_stage then
        return
    end
    target.draggable = (mode == "draggable")
end

function S.loudness()
    local _, target = require_current("loudness")
    return target.__runtime.loudness
end

function S.timer()
    local target = RT.target
    if target == nil then
        require_current("timer")
    end
    local runtime = target.__runtime
    return (runtime.now - runtime.timer_base) / 1000
end

function S.reset_timer()
    local _, target = require_current("reset_timer")
    target.__runtime.timer_base = target.__runtime.now
end

function S.of(property, object)
    local _, target = require_current("of")
    local runtime = target.__runtime
    local attribute_target
    if object == "_stage_" then
        attribute_target = runtime.stage
    else
        attribute_target = get_sprite_target(runtime, object)
    end
    if attribute_target == nil then
        return 0
    end
    if attribute_target.is_stage then
        if property == "background #" or property == "backdrop #" then
            return attribute_target.current_costume + 1
        elseif property == "backdrop name" then
            return costume_name(attribute_target)
        elseif property == "volume" then
            return attribute_target.volume
        end
    else
        if property == "x position" then
            return attribute_target.x
        elseif property == "y position" then
            return attribute_target.y
        elseif property == "direction" then
            return attribute_target.direction
        elseif property == "costume #" then
            return attribute_target.current_costume + 1
        elseif property == "costume name" then
            return costume_name(attribute_target)
        elseif property == "size" then
            return attribute_target.size
        elseif property == "volume" then
            return attribute_target.volume
        end
    end
    local value = attribute_target.vars[property]
    if value ~= nil then
        return value
    end
    return 0
end

local function current_value(runtime, unit)
    unit = to_string(unit):lower()
    local date
    if runtime ~= nil and runtime.clock_ms ~= nil then
        date = os.date("*t", math.floor((runtime.clock_ms + runtime.now) / 1000))
    else
        date = os.date("*t")
    end
    if unit == "year" then
        return date.year
    elseif unit == "month" then
        return date.month
    elseif unit == "date" then
        return date.day
    elseif unit == "dayofweek" or unit == "day" then
        return date.wday
    elseif unit == "hour" then
        return date.hour
    elseif unit == "minute" then
        return date.min
    elseif unit == "second" then
        return date.sec
    end
    return 0
end

function S.current(unit)
    return current_value(RT.active, unit)
end

-- scratch-vm reads Date.now(), so this clock has millisecond resolution;
-- os.time() only counts whole seconds. At 30 fps a whole-second clock gives
-- dt = 0 on 29 frames out of 30 and then a one-second jump, which stalls any
-- project that runs its simulation from dt (Mast 3D drives its camera from it
-- and divides 1/dt for its FPS readout). Advance the runtime's millisecond
-- clock instead, seeded once from the wall clock so the absolute date is
-- right; a run therefore gets a steady dt of one frame.
function S.days_since_2000()
    local runtime = RT.active
    if runtime == nil then
        local clock_ms = parse_clock_local()
        if clock_ms ~= nil then
            return (math.floor(clock_ms) - 946684800000) / 86400000
        end
        return (os.time() - 946684800) / 86400
    end
    if runtime.clock_ms ~= nil then
        return (math.floor(runtime.clock_ms + runtime.now) - 946684800000) / 86400000
    end
    if runtime.clock_base_days == nil then
        runtime.clock_base_days = (os.time() - 946684800) / 86400
    end
    return runtime.clock_base_days + math.floor(runtime.now) / 86400000
end

function S.username()
    local target = RT.target
    if target == nil then
        require_current("username")
    end
    return target.__runtime.username
end

return {
    touching = S.touching,
    touching_color = S.touching_color,
    color_touching_color = S.color_touching_color,
    distance_to = S.distance_to,
    try_host_answer = try_host_answer,
    ask_and_wait = S.ask_and_wait,
    answer = S.answer,
    key_pressed = S.key_pressed,
    mouse_down = S.mouse_down,
    mouse_x = S.mouse_x,
    mouse_y = S.mouse_y,
    set_drag_mode = S.set_drag_mode,
    loudness = S.loudness,
    timer = S.timer,
    reset_timer = S.reset_timer,
    of = S.of,
    current = S.current,
    current_value = current_value,
    days_since_2000 = S.days_since_2000,
    username = S.username,
}
