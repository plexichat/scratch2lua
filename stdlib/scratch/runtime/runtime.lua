-- runtime -- Runtime construction, RNG, timer and ordered target lookup.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local LIB = state.LIB
local make_target_object = state.make_target_object

local values = require("scratch.runtime.values")
local to_string = values.to_string

local target = require("scratch.runtime.target")
local new_target_state = target.new_target_state

local trace_support = require("scratch.runtime.trace_support")

local type = type
local tonumber = tonumber
local huge = math.huge

-- ---------------------------------------------------------------------------
-- Runtime construction
-- ---------------------------------------------------------------------------

local function normalize_seed(seed)
    if seed == nil then
        return 0
    end
    if type(seed) ~= "number" or seed ~= seed or seed == huge or seed == -huge then
        error("scratch.run: seed must be a finite number", 3)
    end
    local state = LIB.floor(seed) % 4294967296
    if state < 0 then
        state = state + 4294967296
    end
    return state
end

local function random_unit(runtime)
    runtime.rng_state = (1664525 * runtime.rng_state + 1013904223) % 4294967296
    return runtime.rng_state / 4294967296
end

local function timer_seconds(runtime)
    return (runtime.now - runtime.timer_base) / 1000
end

local function parse_clock_local()
    local text = os.getenv("S2L_CLOCK_LOCAL")
    if text == nil or text == "" then
        return nil
    end
    local year, month, day, hour, minute, second = LIB.match(
        text, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)$")
    if year == nil then
        return nil
    end
    local epoch = os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
    })
    if epoch == nil then
        return nil
    end
    return epoch * 1000
end

local function new_runtime(project, options)
    local runtime = {
        project = project,
        options = options,
        fps = project.fps,
        step_ms = 1000 / project.fps,
        frame = 0,
        now = 0,
        timer_base = 0,
        clock_ms = parse_clock_local(),
        rng_state = normalize_seed(options.seed),
        threads = {},
        threads_dirty = false,
        targets = {},
        originals = {},
        clones = {},
        targets_version = 0,
        ordered_cache = nil,
        ordered_originals_cache = nil,
        ordered_cache_version = -1,
        has_edge_hats = false,
        has_cooperative = false,
        snapshot_buf = {},
        snapshot_count = 0,
        clone_count = 0,
        clone_sequence = 0,
        next_thread_sequence = 0,
        pen_entries = {},
        pen_count = 0,
        pen_hash = 0,
        [1] = 0,
        [2] = 0,
        [3] = false,
        pen_store = false,
        has_dead = false,
        trace_huge = false,
        trace_config = {},
        stop_pending = false,
        clock_base_days = nil,
        work_deadline = nil,
        answer = "",
        answer_ready = false,
        answer_queue_index = 1,
        answer_events = options.answers,
        answer_event_index = 1,
        ask_pending = false,
        pending_answer = nil,
        question = "",
        inputs = {},
        keys_down = CONST.EMPTY_KEYS,
        prev_keys = CONST.EMPTY_KEYS,
        mouse_x = 0,
        mouse_y = 0,
        mouse_down = false,
        prev_mouse_down = false,
        loudness = 0,
        username = "",
        prev_click = nil,
        edge_values = {},
        broadcast_names = {},
        broadcast_order = {},
    }

    local stage = new_target_state(project.stage, true, false, 0)
    stage.__runtime = runtime
    runtime.stage_obj = make_target_object(stage)
    runtime.stage = stage
    runtime.targets[1] = stage

    for i = 1, #project.sprites do
        local target = new_target_state(project.sprites[i], true, false, 0)
        target.__runtime = runtime
        make_target_object(target)
        runtime.originals[#runtime.originals + 1] = target
        runtime.targets[#runtime.targets + 1] = target
    end

    local function register_broadcast(name)
        local lowered = to_string(name):lower()
        if runtime.broadcast_names[lowered] == nil then
            runtime.broadcast_names[lowered] = to_string(name)
            runtime.broadcast_order[#runtime.broadcast_order + 1] = lowered
        end
    end
    for i = 1, #project.broadcasts do
        register_broadcast(project.broadcasts[i])
    end
    for i = 1, #project.stage.scripts do
        local hat = project.stage.scripts[i]
        if hat.kind == "broadcast" then
            register_broadcast(hat.message)
        end
    end
    local edge_hats = false
    for j = 1, #project.stage.scripts do
        if project.stage.scripts[j].kind == "greater_than" then
            edge_hats = true
        end
    end
    for i = 1, #project.sprites do
        local scripts = project.sprites[i].scripts
        for j = 1, #scripts do
            local hat = scripts[j]
            if hat.kind == "broadcast" then
                register_broadcast(hat.message)
            elseif hat.kind == "greater_than" then
                edge_hats = true
            end
        end
    end
    runtime.has_edge_hats = edge_hats

    local has_edge_hats = false
    for i = 1, #project.stage.scripts do
        if project.stage.scripts[i].kind == "greater_than" then
            has_edge_hats = true
            break
        end
    end
    if not has_edge_hats then
        for i = 1, #project.sprites do
            local scripts = project.sprites[i].scripts
            for j = 1, #scripts do
                if scripts[j].kind == "greater_than" then
                    has_edge_hats = true
                    break
                end
            end
            if has_edge_hats then
                break
            end
        end
    end
    runtime.has_edge_hats = has_edge_hats
    runtime.stage.__runtime = runtime
    runtime.trace_huge = trace_support.runtime_has_huge_lists(runtime)
    runtime.trace_config = trace_support.build_trace_config(options, runtime.trace_huge)
    runtime[3] = runtime.trace_config.pen == "full"
    return runtime
end

local function ordered_targets(runtime)
    local version = runtime.targets_version
    if runtime.ordered_cache_version == version then
        return runtime.ordered_cache
    end
    local result = { runtime.stage }
    local originals = runtime.originals_sorted
    if originals == nil then
        originals = {}
        for i = 1, #runtime.originals do
            originals[i] = runtime.originals[i]
        end
        LIB.sort(originals, function(a, b)
            if a.layer_order == b.layer_order then
                return a.index < b.index
            end
            return a.layer_order < b.layer_order
        end)
        runtime.originals_sorted = originals
    end
    local count = 1
    for i = 1, #originals do
        count = count + 1
        result[count] = originals[i]
    end
    -- runtime.clones is kept in clone_sequence order: clones are appended
    -- with increasing sequence numbers and removal preserves the order.
    local clones = runtime.clones
    for i = 1, #clones do
        count = count + 1
        result[count] = clones[i]
    end
    runtime.ordered_cache = result
    runtime.ordered_originals_cache = originals
    runtime.ordered_cache_version = version
    return result
end

local function get_sprite_target(runtime, name)
    name = to_string(name)
    for i = 1, #runtime.originals do
        if runtime.originals[i].name == name then
            return runtime.originals[i]
        end
    end
    for i = 1, #runtime.clones do
        if runtime.clones[i].name == name then
            return runtime.clones[i]
        end
    end
    return nil
end

return {
    normalize_seed = normalize_seed,
    random_unit = random_unit,
    timer_seconds = timer_seconds,
    parse_clock_local = parse_clock_local,
    new_runtime = new_runtime,
    ordered_targets = ordered_targets,
    get_sprite_target = get_sprite_target,
}
