-- trace_support -- Trace configuration, clone list copying and pen counters.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local type = type

local trace_support = {
    PEN_SEGMENT_LIMIT = 200000,
    CLONE_LIST_SHARE_THRESHOLD = 10000,
    CLONE_LIST_COPY_BUDGET = 100000,
    TRACE_LIST_AUTO_LIMIT = 10000,
    -- Flat pen-op tags.  Each op is a run of slots in runtime.pen_flat:
    --   line   1, x1, y1, x2, y2, color, size, a
    --   dot    2, x, y, color, size, a
    --   stamp  3, x, y, direction, size, costume, target_ref, a
    --   text   4, text, x, y, size, a
    --   clear  5
    --   tri_run 6, userdata
    PEN_LINE = 1,
    PEN_DOT = 2,
    PEN_STAMP = 3,
    PEN_TEXT = 4,
    PEN_CLEAR = 5,
    PEN_TRI_RUN = 6,
}

-- Decode a snapshot's flat pen array into the entry tables the trace API
-- documents.  The runtime keeps the flat form so a frame's segments cost no
-- per-segment table allocation; callers that want to inspect a snapshot use
-- this helper.
function trace_support.pen_entries(snapshot)
    local flat = snapshot.pen
    if flat == nil then
        return {}
    end
    local n = snapshot.pen_n or #flat
    local entries = {}
    local i = 1
    while i <= n do
        local tag = flat[i]
        if tag == 1 then
            entries[#entries + 1] = {
                op = "line",
                x1 = flat[i + 1], y1 = flat[i + 2],
                x2 = flat[i + 3], y2 = flat[i + 4],
                color = flat[i + 5], size = flat[i + 6], a = flat[i + 7],
            }
            i = i + 8
        elseif tag == 2 then
            entries[#entries + 1] = {
                op = "dot",
                x = flat[i + 1], y = flat[i + 2],
                color = flat[i + 3], size = flat[i + 4], a = flat[i + 5],
            }
            i = i + 6
        elseif tag == 3 then
            entries[#entries + 1] = {
                op = "stamp",
                x = flat[i + 1], y = flat[i + 2], direction = flat[i + 3],
                size = flat[i + 4], costume = flat[i + 5],
                target = flat[i + 6], a = flat[i + 7],
            }
            i = i + 8
        elseif tag == 4 then
            entries[#entries + 1] = {
                op = "text",
                text = flat[i + 1], x = flat[i + 2], y = flat[i + 3],
                size = flat[i + 4], a = flat[i + 5],
            }
            i = i + 6
        elseif tag == 5 then
            entries[#entries + 1] = { op = "clear" }
            i = i + 1
        elseif tag == 6 then
            i = i + 2
        else
            i = i + 1
        end
    end
    return entries
end

function trace_support.copy_lists_for_clone(source)
    local lists = {}
    local names = {}
    local budget = trace_support.CLONE_LIST_COPY_BUDGET
    for name, list in pairs(source) do
        local length = #list
        local copy
        if length > trace_support.CLONE_LIST_SHARE_THRESHOLD or length > budget then
            -- Very large buffers are shared between the original and the
            -- clone rather than duplicating tens of thousands of items.
            copy = list
        else
            copy = {}
            for i = 1, length do
                copy[i] = list[i]
            end
            budget = budget - length
        end
        lists[name] = copy
        names[#names + 1] = name
    end
    table.sort(names)
    return lists, names
end

function trace_support.pen_add_count(runtime, hash_value)
    runtime.pen_count = runtime.pen_count + 1
    -- Both terms are below the modulus, so one conditional subtract is exactly
    -- the modulo and skips a second fmod per pen segment.
    if hash_value < 0 or hash_value >= 2147483647 then
        hash_value = hash_value % 2147483647
    end
    local sum = runtime.pen_hash + hash_value
    if sum >= 2147483647 then
        sum = sum - 2147483647
    end
    runtime.pen_hash = sum
end

function trace_support.selection_includes(filter, name)
    if filter == nil or filter == true then
        return true
    end
    if filter == false then
        return false
    end
    if type(filter) == "string" then
        return filter == name
    end
    if type(filter) == "table" then
        if filter[name] ~= nil then
            return filter[name] ~= false
        end
        for i = 1, #filter do
            if filter[i] == name then
                return true
            end
        end
    end
    return false
end

function trace_support.normalize_pen_mode(value)
    if value == true or value == "full" then
        return "full"
    elseif value == false or value == "none" or value == "0" then
        return false
    end
    return "count"
end

function trace_support.build_trace_config(options, is_huge)
    local trace_option = options.trace
    local trace_table = type(trace_option) == "table" and trace_option or nil
    local config = {
        targets = trace_table and trace_table.targets or nil,
        variables = trace_table and trace_table.variables or nil,
    }

    if trace_table ~= nil and trace_table.lists ~= nil then
        if type(trace_table.lists) == "table" then
            config.lists = trace_table.lists
        else
            config.lists = trace_table.lists and true or false
        end
    else
        local lists = os.getenv("S2L_TRACE_LISTS")
        if lists == "0" then
            config.lists = false
        elseif lists == "1" then
            config.lists = true
        else
            config.lists = not is_huge
            config.auto_lists = true
        end
    end

    if options.trace_pen ~= nil then
        config.pen = trace_support.normalize_pen_mode(options.trace_pen)
    elseif trace_table ~= nil and trace_table.pen ~= nil then
        config.pen = trace_support.normalize_pen_mode(trace_table.pen)
    elseif options.pen_trace ~= nil then
        config.pen = trace_support.normalize_pen_mode(options.pen_trace)
    else
        local pen_mode = os.getenv("S2L_TRACE_PEN")
        if pen_mode == "0" then
            config.pen = false
        elseif pen_mode == "full" then
            config.pen = "full"
        else
            config.pen = "count"
        end
    end
    return config
end

function trace_support.runtime_has_huge_lists(runtime)
    local total = 0
    local function count_target(target)
        for _, list in pairs(target.lists) do
            total = total + #list
            if total > trace_support.TRACE_LIST_AUTO_LIMIT then
                return true
            end
        end
        return false
    end
    if count_target(runtime.stage) then
        return true
    end
    for i = 1, #runtime.originals do
        if count_target(runtime.originals[i]) then
            return true
        end
    end
    return false
end

return trace_support
