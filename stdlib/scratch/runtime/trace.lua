-- trace -- Frame snapshots, trace encoding and frame emission.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local values = require("scratch.runtime.values")
local json_array = values.json_array
local json_escape = values.json_escape
local json_map = values.json_map
local json_number = values.json_number
local json_scalar = values.json_scalar
local sorted_keys = values.sorted_keys

local runtime_mod = require("scratch.runtime.runtime")
local ordered_targets = runtime_mod.ordered_targets

local trace_support = require("scratch.runtime.trace_support")
local monitors = require("scratch.runtime.monitors")

local state = require("scratch.runtime.state")
state.S.pen_entries = trace_support.pen_entries

local type = type

local function effect_snapshot(target)
    local effects = {}
    for _, name in ipairs({ "brightness", "color", "fisheye", "ghost",
        "mosaic", "pixelate", "whirl" }) do
        local value = target.effects[name]
        if value ~= nil and value ~= 0 then
            effects[name] = value
        end
    end
    return effects
end

local function target_snapshot(target, config)
    local variables = {}
    local variable_filter = config.variables
    if variable_filter ~= false then
        local names = target.variable_order or target.var_names
        local aliases = target.variable_names
        local vars = target.vars
        if variable_filter == nil or variable_filter == true then
            if aliases then
                for i = 1, #names do
                    local name = names[i]
                    variables[aliases[name] or name] = vars[name]
                end
            else
                for i = 1, #names do
                    local name = names[i]
                    variables[name] = vars[name]
                end
            end
        else
            for i = 1, #names do
                local name = names[i]
                local original = aliases and aliases[name] or name
                if trace_support.selection_includes(variable_filter, original) then
                    variables[original] = vars[name]
                end
            end
        end
    end
    local lists = {}
    local include_lists = config.lists ~= false
    if include_lists and config.auto_lists then
        for i = 1, #target.list_names do
            if #target.lists[target.list_names[i]] >
                    trace_support.TRACE_LIST_AUTO_LIMIT then
                include_lists = false
                break
            end
        end
    end
    if include_lists then
        local names = target.list_order or target.list_names
        if target.list_order then
            local ordered, seen = {}, {}
            for i = 1, #target.list_order do
                local name = target.list_order[i]
                if not seen[name] then
                    seen[name] = true
                    ordered[#ordered + 1] = name
                end
            end
            for i = 1, #target.list_names do
                local name = target.list_names[i]
                if not seen[name] then
                    seen[name] = true
                    ordered[#ordered + 1] = name
                end
            end
            names = ordered
        end
        local aliases = target.list_aliases
        for i = 1, #names do
            local key = names[i]
            local name = aliases and aliases[key] or key
            if trace_support.selection_includes(config.lists, name) then
                local source = target.lists[key]
                local copy = {}
                for j = 1, #source do
                    copy[j] = source[j]
                end
                lists[name] = copy
            end
        end
    end
    return {
        name = target.name,
        clone = target.is_clone,
        x = target.x,
        y = target.y,
        direction = target.direction,
        size = target.size,
        visible = target.visible,
        costume = target.current_costume + 1,
        volume = target.volume,
        effects = effect_snapshot(target),
        variables = variables,
        lists = lists,
        say = (target.say ~= "" and target.say or nil),
        pen_down = target._pen_down,
    }
end

local function snapshot_runtime(runtime)
    local config = runtime.trace_config or {}
    local targets = ordered_targets(runtime)
    local target_snapshots = {}
    for i = 1, #targets do
        local target = targets[i]
        if trace_support.selection_includes(config.targets, target.name) then
            target_snapshots[#target_snapshots + 1] = target_snapshot(target, config)
        end
    end
    local mouse = {
        x = runtime.mouse_x,
        y = runtime.mouse_y,
        down = runtime.mouse_down,
    }
    local pen = nil
    local pen_n = 0
    if config.pen == "full" then
        -- The flat array is handed over as it is; each stamp reference is
        -- resolved in place to its target's position in the ordered target
        -- list (stage, originals, clones), zero-based.
        pen = runtime.pen_flat
        pen_n = runtime.pen_n
        local stamps = runtime.pen_stamps
        local stamp_n = runtime.pen_stamp_n
        for s = 1, stamp_n do
            local index = stamps[s]
            local target_ref = pen[index + 6]
            if type(target_ref) == "table" then
                local position = -1
                for idx = 1, #targets do
                    if targets[idx] == target_ref then
                        position = idx - 1
                        break
                    end
                end
                pen[index + 6] = position
            end
        end
    end
    local frame = runtime.frame
    if frame > 0 then
        frame = frame - 1
    end
    local snapshot = {
        frame = frame,
        targets = target_snapshots,
        timer = (runtime.now - runtime.timer_base) / 1000,
        answer = runtime.answer,
        mouse = mouse,
        clones = runtime.clone_count,
        monitors = monitors.snapshot(runtime),
        question = runtime.ask_pending and runtime.question or nil,
        question_in_bubble = (runtime.ask_pending and runtime.ask_in_bubble) and true or false,
    }
    if config.pen ~= false then
        snapshot.pen_count = runtime.pen_count
        snapshot.pen_hash = runtime.pen_hash
    end
    if pen ~= nil then
        snapshot.pen = pen
        snapshot.pen_n = pen_n
    end
    return snapshot
end

local function encode_target(target)
    local parts = {}
    parts[#parts + 1] = '{"name":' .. json_escape(target.name)
    parts[#parts + 1] = ',"clone":' .. (target.clone and "true" or "false")
    parts[#parts + 1] = ',"x":' .. json_number(target.x)
    parts[#parts + 1] = ',"y":' .. json_number(target.y)
    parts[#parts + 1] = ',"direction":' .. json_number(target.direction)
    parts[#parts + 1] = ',"size":' .. json_number(target.size)
    parts[#parts + 1] = ',"visible":' .. (target.visible and "true" or "false")
    parts[#parts + 1] = ',"costume":' .. json_number(target.costume)
    parts[#parts + 1] = ',"volume":' .. json_number(target.volume)
    parts[#parts + 1] = ',"effects":' .. json_map(target.effects)
    if target.variables ~= nil then
        parts[#parts + 1] = ',"variables":' .. json_map(target.variables)
    end
    if target.lists ~= nil then
        local list_parts = {}
        local list_names = sorted_keys(target.lists)
        for i = 1, #list_names do
            local name = list_names[i]
            list_parts[#list_parts + 1] = json_escape(name) .. ":" ..
                json_array(target.lists[name])
        end
        parts[#parts + 1] = ',"lists":{' .. table.concat(list_parts, ",") .. "}"
    end
    if target.say == nil then
        parts[#parts + 1] = ',"say":null'
    else
        parts[#parts + 1] = ',"say":' .. json_escape(target.say)
    end
    parts[#parts + 1] = ',"pen_down":' .. (target.pen_down and "true" or "false")
    parts[#parts + 1] = "}"
    return table.concat(parts)
end

local function encode_monitor(monitor)
    local parts = {}
    parts[#parts + 1] = '{"id":' .. json_escape(monitor.id)
    parts[#parts + 1] = ',"opcode":' .. json_escape(monitor.opcode)
    parts[#parts + 1] = ',"label":' .. json_escape(monitor.label)
    if monitor.sprite_name == nil then
        parts[#parts + 1] = ',"sprite_name":null'
    else
        parts[#parts + 1] = ',"sprite_name":' .. json_escape(monitor.sprite_name)
    end
    parts[#parts + 1] = ',"mode":' .. json_escape(monitor.mode)
    parts[#parts + 1] = ',"category":' .. json_number(monitor.category)
    if monitor.x == nil then
        parts[#parts + 1] = ',"x":null'
    else
        parts[#parts + 1] = ',"x":' .. json_number(monitor.x)
    end
    if monitor.y == nil then
        parts[#parts + 1] = ',"y":null'
    else
        parts[#parts + 1] = ',"y":' .. json_number(monitor.y)
    end
    parts[#parts + 1] = ',"has_position":' .. (monitor.has_position and "true" or "false")
    parts[#parts + 1] = ',"visible":' .. (monitor.visible and "true" or "false")
    parts[#parts + 1] = ',"width":' .. json_number(monitor.width)
    parts[#parts + 1] = ',"height":' .. json_number(monitor.height)
    parts[#parts + 1] = ',"slider_min":' .. json_number(monitor.slider_min)
    parts[#parts + 1] = ',"slider_max":' .. json_number(monitor.slider_max)
    parts[#parts + 1] = ',"is_discrete":' .. (monitor.is_discrete and "true" or "false")
    parts[#parts + 1] = ',"value":' .. json_escape(monitor.value or "")
    local items = monitor.items or {}
    local item_parts = {}
    for i = 1, #items do
        item_parts[i] = json_escape(items[i])
    end
    parts[#parts + 1] = ',"items":[' .. table.concat(item_parts, ",") .. "]}"
    return table.concat(parts)
end

local function encode_trace(snapshot)
    local targets = {}
    for i = 1, #snapshot.targets do
        targets[i] = encode_target(snapshot.targets[i])
    end
    local monitor_parts = {}
    local monitor_list = snapshot.monitors or {}
    for i = 1, #monitor_list do
        monitor_parts[i] = encode_monitor(monitor_list[i])
    end
    local pen_parts = {}
    if snapshot.pen ~= nil then
        local flat = snapshot.pen
        local n = snapshot.pen_n or #flat
        local count = 0
        local i = 1
        while i <= n do
            local tag = flat[i]
            local part = nil
            if tag == 1 then
                part = '{"a":' .. json_scalar(flat[i + 7]) ..
                    ',"color":' .. json_scalar(flat[i + 5]) ..
                    ',"op":"line"' ..
                    ',"size":' .. json_scalar(flat[i + 6]) ..
                    ',"x1":' .. json_scalar(flat[i + 1]) ..
                    ',"x2":' .. json_scalar(flat[i + 3]) ..
                    ',"y1":' .. json_scalar(flat[i + 2]) ..
                    ',"y2":' .. json_scalar(flat[i + 4]) .. "}"
                i = i + 8
            elseif tag == 2 then
                part = '{"a":' .. json_scalar(flat[i + 5]) ..
                    ',"color":' .. json_scalar(flat[i + 3]) ..
                    ',"op":"dot"' ..
                    ',"size":' .. json_scalar(flat[i + 4]) ..
                    ',"x":' .. json_scalar(flat[i + 1]) ..
                    ',"y":' .. json_scalar(flat[i + 2]) .. "}"
                i = i + 6
            elseif tag == 3 then
                part = '{"a":' .. json_scalar(flat[i + 7]) ..
                    ',"costume":' .. json_scalar(flat[i + 5]) ..
                    ',"direction":' .. json_scalar(flat[i + 3]) ..
                    ',"op":"stamp"' ..
                    ',"size":' .. json_scalar(flat[i + 4]) ..
                    ',"target":' .. json_scalar(flat[i + 6]) ..
                    ',"x":' .. json_scalar(flat[i + 1]) ..
                    ',"y":' .. json_scalar(flat[i + 2]) .. "}"
                i = i + 8
            elseif tag == 4 then
                part = '{"a":' .. json_scalar(flat[i + 5]) ..
                    ',"op":"text"' ..
                    ',"size":' .. json_scalar(flat[i + 4]) ..
                    ',"text":' .. json_scalar(flat[i + 1]) ..
                    ',"x":' .. json_scalar(flat[i + 2]) ..
                    ',"y":' .. json_scalar(flat[i + 3]) .. "}"
                i = i + 6
            elseif tag == 5 then
                part = '{"op":"clear"}'
                i = i + 1
            elseif tag == 6 then
                i = i + 2
            else
                i = i + 1
            end
            if part ~= nil then
                count = count + 1
                pen_parts[count] = part
            end
        end
    end
    local encoded = '{"frame":' .. tostring(snapshot.frame) ..
        ',"targets":[' .. table.concat(targets, ",") .. "]" ..
        ',"timer":' .. json_number(snapshot.timer) ..
        ',"answer":' .. json_escape(snapshot.answer) ..
        ',"mouse":' .. json_map(snapshot.mouse, { "x", "y", "down" }) ..
        ',"clones":' .. tostring(snapshot.clones)
    if snapshot.pen_count ~= nil then
        encoded = encoded .. ',"pen_count":' .. tostring(snapshot.pen_count) ..
            ',"pen_hash":' .. tostring(snapshot.pen_hash)
    end
    if snapshot.pen ~= nil then
        encoded = encoded .. ',"pen":[' .. table.concat(pen_parts, ",") .. "]"
    end
    encoded = encoded .. ',"monitors":[' .. table.concat(monitor_parts, ",") .. "]" ..
        ',"question":' .. (snapshot.question == nil and "null" or json_escape(snapshot.question)) ..
        ',"question_in_bubble":' .. (snapshot.question_in_bubble and "true" or "false")
    return encoded .. "}"
end

local function emit_frame(runtime)
    local options = runtime.options
    local needs_snapshot = options.trace == true or
        type(options.trace) == "function" or
        type(options.trace) == "table" or options.render ~= nil
    if not needs_snapshot then
        return
    end
    local snapshot = snapshot_runtime(runtime)
    if options.trace == true or type(options.trace) == "table" then
        io.write(encode_trace(snapshot), "\n")
    elseif type(options.trace) == "function" then
        options.trace(snapshot)
    end
    if options.render ~= nil then
        options.render(snapshot.targets[1])
    end
    -- The pen array holds this frame's ops only, like the reference capture:
    -- a snapshot keeps the array it was handed, so a fresh one starts the next
    -- frame. pen_count and pen_hash stay cumulative.
    runtime.pen_flat = {}
    runtime.pen_n = 0
    runtime.pen_segments = 0
    runtime.pen_stamp_n = 0
    runtime.pen_tail_n = -1
    runtime.pen_tail_target = false
end

return {
    effect_snapshot = effect_snapshot,
    target_snapshot = target_snapshot,
    snapshot_runtime = snapshot_runtime,
    encode_target = encode_target,
    encode_trace = encode_trace,
    emit_frame = emit_frame,
}
