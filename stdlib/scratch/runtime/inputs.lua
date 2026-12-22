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
    n = LIB.floor(n + 0.5)
    local half = CONST.STAGE_WIDTH / 2
    if n < -half then return -half end
    if n > half then return half end
    return n
end

local function clamp_mouse_y(value)
    local n = to_number(value)
    if n ~= n then return 0 end
    n = LIB.floor(n + 0.5)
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

    if source == CONST.EMPTY_INPUTS then
        runtime.prev_keys = runtime.keys_down
        if runtime.keys_down ~= CONST.EMPTY_KEYS then
            runtime.keys_down = CONST.EMPTY_KEYS
        end
        runtime.prev_mouse_down = runtime.mouse_down
    else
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
                    LIB.sort(list)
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
    LIB.sort(pressed)
    for i = 1, #pressed do
        local key = pressed[i]
        if key ~= "any" then
            start_hats(runtime, "key_pressed", { key = key, restart = false })
        end
        start_hats(runtime, "key_pressed", { key = "any", restart = false })
    end
end

local function click_target(runtime)
    local targets = ordered_targets(runtime)
    for i = #targets, 1, -1 do
        local target = targets[i]
        if not target.is_stage and target.visible then
            local bounds = target_bounds(target)
            if bounds ~= nil and point_in_bounds(runtime.mouse_x, runtime.mouse_y, bounds) then
                return target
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
