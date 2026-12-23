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
    if config.variables ~= false then
        local names = target.variable_order or target.var_names
        local aliases = target.variable_names
        for i = 1, #names do
            local name = names[i]
            local original = aliases and aliases[name] or name
            if trace_support.selection_includes(config.variables, original) then
                variables[original] = target.vars[name]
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
        for i = 1, #target.list_names do
            local name = target.list_names[i]
            if trace_support.selection_includes(config.lists, name) then
                local source = target.lists[name]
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
        pen_down = target.pen.down,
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
    if config.pen == "full" then
        -- The entries are built fresh for this frame and dropped once the
        -- snapshot is taken, so they are handed over as they are and the stamp
        -- reference is resolved in place. Copying each one cost a table
        -- allocation and a pairs() walk per pen segment per frame.
        pen = runtime.pen_entries
        for i = 1, #pen do
            local entry = pen[i]
            if entry.op == "stamp" then
                local target_ref = entry.target_ref
                entry.target_ref = nil
                -- The reference indexes a stamp by its target's position in the
                -- ordered target list (stage, originals, clones), zero-based.
                local index = -1
                for idx = 1, #targets do
                    if targets[idx] == target_ref then
                        index = idx - 1
                        break
                    end
                end
                entry.target = index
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
    }
    if config.pen ~= false then
        snapshot.pen_count = runtime.pen_count
        snapshot.pen_hash = runtime.pen_hash
    end
    if pen ~= nil then
        snapshot.pen = pen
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

local function encode_trace(snapshot)
    local targets = {}
    for i = 1, #snapshot.targets do
        targets[i] = encode_target(snapshot.targets[i])
    end
    local pen_parts = {}
    if snapshot.pen ~= nil then
        for i = 1, #snapshot.pen do
            local entry = snapshot.pen[i]
            local fields = {}
            local names = sorted_keys(entry)
            for j = 1, #names do
                local name = names[j]
                fields[#fields + 1] = json_escape(name) .. ":" .. json_scalar(entry[name])
            end
            pen_parts[i] = "{" .. table.concat(fields, ",") .. "}"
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
    -- a snapshot copies the entries, so the list can be dropped once the
    -- frame is emitted. pen_count and pen_hash stay cumulative.
    runtime.pen_entries = {}
end

return {
    effect_snapshot = effect_snapshot,
    target_snapshot = target_snapshot,
    snapshot_runtime = snapshot_runtime,
    encode_target = encode_target,
    encode_trace = encode_trace,
    emit_frame = emit_frame,
}
