-- monitors -- On-stage monitor state: variables, lists and built-in reporters.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local values = require("scratch.runtime.values")
local js_number_string = values.js_number_string
local to_string = values.to_string

local type = type
local math_floor = math.floor
local math_huge = math.huge
local string_format = string.format
local string_sub = string.sub
local string_lower = string.lower
local tonumber = tonumber

local M = {}

-- ---------------------------------------------------------------------------
-- Scalar formatting
-- ---------------------------------------------------------------------------

-- scratch-gui's monitor-adapter formats a numeric monitor value as
-- Number(value.toFixed(6)) then String(...), so 1/3 reads "0.333333" and
-- 0.1 + 0.2 reads "0.3".
local function format_scalar(value)
    local t = type(value)
    if t == "number" then
        if value ~= value or value == math_huge or value == -math_huge then
            return js_number_string(value)
        end
        if value >= 1e21 or value <= -1e21 then
            return js_number_string(value)
        end
        if value == math_floor(value) then
            return js_number_string(value)
        end
        local rounded = tonumber(string_format("%.6f", value))
        if rounded == nil then
            return js_number_string(value)
        end
        return js_number_string(rounded)
    elseif t == "string" then
        return value
    elseif t == "boolean" then
        return value and "true" or "false"
    elseif t == "nil" then
        return ""
    end
    return to_string(value)
end

-- JavaScript Math.round: floor(x + 0.5), with non-finite values unchanged.
local function js_round(value)
    if value ~= value or value == math_huge or value == -math_huge then
        return value
    end
    return math_floor(value + 0.5)
end

-- ---------------------------------------------------------------------------
-- Labels and categories
-- ---------------------------------------------------------------------------

local CURRENT_LABELS = {
    year = "year",
    month = "month",
    date = "date",
    dayofweek = "day of week",
    hour = "hour",
    minute = "minute",
    second = "second",
}

local function monitor_label(monitor)
    local opcode = monitor.opcode
    local params = monitor.params or {}
    local label
    if opcode == "data_variable" then
        label = params.VARIABLE or ""
    elseif opcode == "data_listcontents" then
        label = params.LIST or ""
    elseif opcode == "motion_xposition" then
        label = "x position"
    elseif opcode == "motion_yposition" then
        label = "y position"
    elseif opcode == "motion_direction" then
        label = "direction"
    elseif opcode == "looks_size" then
        label = "size"
    elseif opcode == "looks_costumenumbername" then
        label = params.NUMBER_NAME == "number" and "costume number" or "costume name"
    elseif opcode == "looks_backdropnumbername" then
        label = params.NUMBER_NAME == "number" and "backdrop number" or "backdrop name"
    elseif opcode == "looks_backdropname" then
        label = "backdrop name"
    elseif opcode == "sound_volume" then
        label = "volume"
    elseif opcode == "sound_tempo" then
        label = "tempo"
    elseif opcode == "sensing_answer" then
        label = "answer"
    elseif opcode == "sensing_loudness" then
        label = "loudness"
    elseif opcode == "sensing_username" then
        label = "username"
    elseif opcode == "sensing_timer" then
        label = "timer"
    elseif opcode == "sensing_current" then
        local menu = params.CURRENTMENU
        if type(menu) == "string" then
            menu = string_lower(menu)
        else
            menu = ""
        end
        label = CURRENT_LABELS[menu] or opcode
    else
        label = opcode
    end
    if monitor.sprite_name ~= nil then
        label = monitor.sprite_name .. ": " .. label
    end
    return label
end

local function monitor_category(opcode)
    if opcode == "data_variable" then
        return 0
    elseif opcode == "data_listcontents" then
        return 1
    elseif string_sub(opcode, 1, 7) == "motion_" then
        return 2
    elseif string_sub(opcode, 1, 6) == "looks_" then
        return 3
    elseif string_sub(opcode, 1, 6) == "sound_" then
        return 4
    elseif string_sub(opcode, 1, 8) == "sensing_" then
        return 5
    end
    return 6
end

-- ---------------------------------------------------------------------------
-- Monitor state
-- ---------------------------------------------------------------------------

local function resolve_target(runtime, sprite_name)
    if sprite_name == nil then
        return runtime.stage
    end
    local originals = runtime.originals
    for i = 1, #originals do
        if originals[i].name == sprite_name then
            return originals[i]
        end
    end
    return runtime.stage
end

local function alias_name(target, name, field)
    local aliases = target and target[field]
    if aliases ~= nil then
        local original = aliases[name]
        if original ~= nil then
            return original
        end
    end
    return name
end

local function canonical_name(target, raw, field)
    local aliases = target and target[field]
    if aliases ~= nil then
        for key, value in pairs(aliases) do
            if value == raw then
                return key
            end
        end
    end
    return raw
end

local function variable_owner(runtime, target, name, scope)
    local stage = runtime.stage
    if scope == "global" or target.is_stage then
        return stage
    end
    if target.vars[name] ~= nil then
        return target
    end
    if stage.vars[name] ~= nil then
        return stage
    end
    return target
end

local function list_owner(runtime, target, name, scope)
    local stage = runtime.stage
    if scope == "global" or target.is_stage then
        return stage
    end
    if target.lists[name] ~= nil then
        return target
    end
    if stage.lists[name] ~= nil then
        return stage
    end
    return target
end

function M.new_monitor_state(runtime, project)
    local list = {}
    local specs = project.monitors or {}
    for i = 1, #specs do
        local spec = specs[i]
        local sprite_name = spec.sprite_name
        local x = spec.x
        local y = spec.y
        local monitor = {
            id = spec.id,
            opcode = spec.opcode,
            params = spec.params or {},
            key = spec.key,
            sprite_name = sprite_name,
            target = resolve_target(runtime, sprite_name),
            mode = spec.mode or "default",
            x = x,
            y = y,
            has_position = (x ~= nil and y ~= nil) and true or false,
            visible = spec.visible ~= false,
            width = spec.width or 0,
            height = spec.height or 0,
            slider_min = spec.slider_min or 0,
            slider_max = spec.slider_max or 100,
            is_discrete = spec.is_discrete ~= false,
        }
        monitor._label = monitor_label(monitor)
        monitor._category = monitor_category(monitor.opcode)
        list[#list + 1] = monitor
    end
    runtime.monitors = list
    return list
end

local function find_monitor(runtime, opcode, sprite_name, param_key, name, key)
    local list = runtime.monitors
    if list == nil then
        return nil
    end
    for i = 1, #list do
        local monitor = list[i]
        if monitor.opcode == opcode and monitor.sprite_name == sprite_name then
            if monitor.key ~= nil then
                if monitor.key == key then
                    return monitor
                end
            elseif monitor.params[param_key] == name then
                return monitor
            end
        end
    end
    return nil
end

local function original_target(target)
    while target ~= nil and target.is_clone and target.original ~= nil do
        target = target.original
    end
    return target
end

local function show_monitor(runtime, opcode, param_key, prefix, target, name, scope)
    if runtime == nil or runtime.monitors == nil or type(name) ~= "string" then
        return
    end
    local owner
    if opcode == "data_variable" then
        owner = variable_owner(runtime, target, name, scope)
    else
        owner = list_owner(runtime, target, name, scope)
    end
    owner = original_target(owner)
    local owner_name
    if owner.is_stage then
        owner_name = nil
    else
        owner_name = owner.name
    end
    local field = opcode == "data_variable" and "variable_names" or "list_aliases"
    local raw = alias_name(owner, name, field)
    local monitor = find_monitor(runtime, opcode, owner_name, param_key, raw, name)
    if monitor ~= nil then
        monitor.visible = true
        monitor.target = owner
        return
    end
    local params = {}
    params[param_key] = raw
    local monitor = {
        id = prefix .. (owner_name or "") .. ":" .. name,
        opcode = opcode,
        params = params,
        key = name,
        sprite_name = owner_name,
        target = owner,
        mode = opcode == "data_listcontents" and "list" or "default",
        x = nil,
        y = nil,
        has_position = false,
        visible = true,
        width = 0,
        height = 0,
        slider_min = 0,
        slider_max = 100,
        is_discrete = true,
    }
    monitor._label = monitor_label(monitor)
    monitor._category = monitor_category(monitor.opcode)
    runtime.monitors[#runtime.monitors + 1] = monitor
end

local function hide_monitor(runtime, opcode, param_key, target, name, scope)
    if runtime == nil or runtime.monitors == nil or type(name) ~= "string" then
        return
    end
    local owner
    if opcode == "data_variable" then
        owner = variable_owner(runtime, target, name, scope)
    else
        owner = list_owner(runtime, target, name, scope)
    end
    owner = original_target(owner)
    local owner_name
    if owner.is_stage then
        owner_name = nil
    else
        owner_name = owner.name
    end
    local field = opcode == "data_variable" and "variable_names" or "list_aliases"
    local raw = alias_name(owner, name, field)
    local monitor = find_monitor(runtime, opcode, owner_name, param_key, raw, name)
    if monitor ~= nil then
        monitor.visible = false
    end
end

function M.show_variable(target, name, scope)
    show_monitor(target.__runtime, "data_variable", "VARIABLE", "var:", target, name, scope)
end

function M.hide_variable(target, name, scope)
    hide_monitor(target.__runtime, "data_variable", "VARIABLE", target, name, scope)
end

function M.show_list(target, name, scope)
    show_monitor(target.__runtime, "data_listcontents", "LIST", "list:", target, name, scope)
end

function M.hide_list(target, name, scope)
    hide_monitor(target.__runtime, "data_listcontents", "LIST", target, name, scope)
end

-- ---------------------------------------------------------------------------
-- Snapshot
-- ---------------------------------------------------------------------------

local function list_items(list)
    local items = {}
    if list == nil then
        return items
    end
    for i = 1, #list do
        local item = list[i]
        if item == nil then
            items[i] = ""
        else
            items[i] = to_string(item)
        end
    end
    return items
end

local function costume_name_at(target, index)
    local costumes = target.costumes
    local costume = costumes and costumes[index + 1]
    if costume == nil then
        return ""
    end
    return costume.name or ""
end

local function monitor_value(runtime, monitor)
    local opcode = monitor.opcode
    local params = monitor.params or {}
    local target = monitor.target or runtime.stage
    if opcode == "data_variable" then
        if monitor.key ~= nil then
            local owner = monitor.target or runtime.stage
            return format_scalar(owner.vars[monitor.key])
        end
        local name = params.VARIABLE
        if type(name) ~= "string" then
            return ""
        end
        local key = canonical_name(target, name, "variable_names")
        local owner = variable_owner(runtime, target, key, nil)
        local owner_key = canonical_name(owner, name, "variable_names")
        return format_scalar(owner.vars[owner_key])
    elseif opcode == "motion_xposition" then
        return format_scalar(target.x)
    elseif opcode == "motion_yposition" then
        return format_scalar(target.y)
    elseif opcode == "motion_direction" then
        return format_scalar(target.direction)
    elseif opcode == "looks_size" then
        return format_scalar(js_round(target.size))
    elseif opcode == "looks_costumenumbername" then
        if params.NUMBER_NAME == "number" then
            return format_scalar(target.current_costume + 1)
        end
        return format_scalar(costume_name_at(target, target.current_costume))
    elseif opcode == "looks_backdropnumbername" then
        local stage = runtime.stage
        if params.NUMBER_NAME == "number" then
            return format_scalar(stage.current_costume + 1)
        end
        return format_scalar(costume_name_at(stage, stage.current_costume))
    elseif opcode == "looks_backdropname" then
        local stage = runtime.stage
        return format_scalar(costume_name_at(stage, stage.current_costume))
    elseif opcode == "sound_volume" then
        return format_scalar(target.volume)
    elseif opcode == "sound_tempo" then
        return format_scalar(target.tempo or 60)
    elseif opcode == "sensing_answer" then
        return format_scalar(runtime.answer)
    elseif opcode == "sensing_loudness" then
        return format_scalar(runtime.loudness)
    elseif opcode == "sensing_username" then
        return format_scalar(runtime.username)
    elseif opcode == "sensing_timer" then
        return format_scalar((runtime.now - runtime.timer_base) / 1000)
    elseif opcode == "sensing_current" then
        local sensing = require("scratch.runtime.sensing")
        return format_scalar(sensing.current_value(runtime, params.CURRENTMENU or ""))
    end
    return ""
end

function M.snapshot(runtime)
    local list = runtime.monitors
    local skip_hidden = runtime.skip_hidden_monitors == true
    local result
    if skip_hidden then
        result = runtime._monitor_snapshot
        if result == nil then
            result = {}
            runtime._monitor_snapshot = result
        else
            local previous = runtime._monitor_snapshot_len or 0
            local count = list and #list or 0
            if previous > count then
                for i = count + 1, previous do result[i] = nil end
            end
        end
    else
        result = {}
    end
    if list == nil then
        if skip_hidden then runtime._monitor_snapshot_len = 0 end
        return result
    end
    for i = 1, #list do
        local monitor = list[i]
        local opcode = monitor.opcode
        local params = monitor.params or {}
        local value = ""
        local items = nil
        if not (skip_hidden and not monitor.visible) then
            if opcode == "data_listcontents" then
                local owner = monitor.target or runtime.stage
                local source = nil
                if monitor.key ~= nil then
                    source = owner.lists[monitor.key]
                else
                    local name = params.LIST
                    if type(name) == "string" then
                        local key = canonical_name(owner, name, "list_aliases")
                        owner = list_owner(runtime, owner, key, nil)
                        local owner_key = canonical_name(owner, name, "list_aliases")
                        source = owner.lists[owner_key]
                    end
                end
                items = list_items(source)
            else
                value = monitor_value(runtime, monitor)
            end
        end
        local entry
        if skip_hidden then
            entry = result[i]
            if entry == nil then
                entry = {}
                result[i] = entry
            end
        else
            entry = {}
            result[i] = entry
        end
        entry.id = monitor.id
        entry.opcode = opcode
        entry.label = monitor._label or monitor_label(monitor)
        entry.sprite_name = monitor.sprite_name
        entry.mode = monitor.mode
        entry.category = monitor._category or monitor_category(opcode)
        entry.x = monitor.x
        entry.y = monitor.y
        entry.has_position = monitor.has_position
        entry.visible = monitor.visible
        entry.width = monitor.width
        entry.height = monitor.height
        entry.slider_min = monitor.slider_min
        entry.slider_max = monitor.slider_max
        entry.is_discrete = monitor.is_discrete
        entry.value = value
        entry.items = items
    end
    if skip_hidden then
        runtime._monitor_snapshot_len = #list
    end
    return result
end

return {
    new_monitor_state = M.new_monitor_state,
    show_variable = M.show_variable,
    hide_variable = M.hide_variable,
    show_list = M.show_list,
    hide_list = M.hide_list,
    snapshot = M.snapshot,
}
