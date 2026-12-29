-- scheduler -- Step loop, runtime lifecycle and public entry points.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local STOP_ALL = state.STOP_ALL
local STOP_THIS = state.STOP_THIS
local STOP_THREAD = state.STOP_THREAD
local RT = state.RT
local config = state.config
local os_clock = state.os_clock
local set_work_deadline = state.set_work_deadline
local set_warp_deadline = state.set_warp_deadline
local warp_deadline_ms = state.warp_deadline_ms

local runtime_mod = require("scratch.runtime.runtime")
local new_runtime = runtime_mod.new_runtime
local ordered_targets = runtime_mod.ordered_targets

local threads = require("scratch.runtime.threads")
local clear_bubble_if_usage = threads.clear_bubble_if_usage
local clear_edge_values = threads.clear_edge_values
local start_hats = threads.start_hats

local clones = require("scratch.runtime.clones")
local stop_all_runtime = clones.stop_all_runtime

local inputs = require("scratch.runtime.inputs")
local process_edge_hats = inputs.process_edge_hats
local process_key_events = inputs.process_key_events
local process_mouse_events = inputs.process_mouse_events
local resume_pending_clicks = inputs.resume_pending_clicks
local update_inputs = inputs.update_inputs

local target = require("scratch.runtime.target")
local clear_target_effects = target.clear_target_effects

local trace = require("scratch.runtime.trace")
local emit_frame = trace.emit_frame
local snapshot_runtime = trace.snapshot_runtime

local type = type

local normalized_projects = setmetatable({}, { __mode = "k" })

local function normalize_project(project)
    if project._scratch_project then
        return project
    end
    local normalized = normalized_projects[project]
    if normalized == nil then
        normalized = S.project(project)
        normalized_projects[project] = normalized
    end
    return normalized
end

local function attach_runtime(original, normalized, runtime)
    normalized._rt = runtime
    if original ~= normalized then
        original._rt = runtime
    end
end

-- ---------------------------------------------------------------------------
-- Scheduler, trace and public entry points
-- ---------------------------------------------------------------------------

local function has_threads(runtime)
    for i = 1, #runtime.threads do
        if not runtime.threads[i].dead then
            return true
        end
    end
    return false
end

local function step_runtime(runtime)
    runtime.frame_start = os_clock()
    local step_index = runtime.frame
    runtime.frame = step_index + 1
    -- Match the reference harness's virtual clock expression exactly
    -- (frame * 1000 / fps): multiplying by a pre-rounded step_ms lands a
    -- hair above the boundary at frames like 10 or 16 and fires waits and
    -- timer hats one frame early.
    runtime.now = step_index * 1000 / runtime.fps
    update_inputs(runtime, step_index)
    process_key_events(runtime)
    resume_pending_clicks(runtime)
    process_mouse_events(runtime)
    local script_now = runtime.now
    if step_index > 0 then
        runtime.now = (step_index - 1) * 1000 / runtime.fps
    end
    process_edge_hats(runtime)
    runtime.now = script_now
    local stage_obj = runtime.stage_obj
    if S.stage ~= stage_obj then
        S.stage = stage_obj
    end

    local gen = (runtime.run_gen or 0) + 1
    runtime.run_gen = gen
    local executed = 0
    local budget_ms = nil
    if config.work_time > 0 then
        budget_ms = config.work_time * runtime.step_ms
        runtime.work_deadline = os_clock() * 1000 + budget_ms
        if set_work_deadline ~= nil then
            set_work_deadline(runtime.work_deadline)
        end
    else
        if runtime.work_deadline ~= nil and set_work_deadline ~= nil then
            set_work_deadline(0)
        end
        runtime.work_deadline = nil
    end
    -- The thread list stays in append order like scratch-vm's sequencer:
    -- new threads push onto the end, restarts replace in place, and the
    -- end-of-frame compaction preserves relative order. Sorting by target
    -- rank reordered execution against the reference renderer.
    local threads = runtime.threads
    local resume = coroutine.resume
    local scanned = 0
    local full_scan = true
    while true do
        -- Like TurboWarp's outer stepThreads loop, the work-time budget is
        -- checked between passes: one heavy thread yields itself (the warp
        -- loop and S.yield checks) and the rest of the pass still runs, so a
        -- loading thread cannot starve the other scripts every frame.
        if budget_ms ~= nil and os_clock() * 1000 >= runtime.work_deadline then
            break
        end
        threads = runtime.threads
        local total = #threads
        local first
        if full_scan then
            first = 1
            full_scan = false
        else
            first = scanned + 1
            if first > total then
                break
            end
        end
        local have_coop = false
        for i = first, total do
            local thread = threads[i]
            if not thread.dead and thread.run_gen ~= gen then
                thread.run_gen = gen
                executed = executed + 1
                RT.thread = thread
                RT.target = thread.target
                -- A warp block gets a fresh CONST.WARP_TIME slice on each
                -- turn, so the wall clock is re-armed rather than carried
                -- over from the previous frame. Trace runs re-arm the warp
                -- timer the same way.
                thread.warp_start = nil
                if runtime.trace_warp then
                    thread.warp_timer_active = false
                end
                if set_warp_deadline ~= nil then
                    if thread.warp_depth > 0 and config.misc_limits and not runtime.trace_warp then
                        set_warp_deadline(warp_deadline_ms(runtime, os_clock()))
                    else
                        set_warp_deadline(0)
                    end
                end
                local ok, result = resume(thread.co)
                if not ok then
                    if result == STOP_ALL or result == STOP_THIS or result == STOP_THREAD then
                        thread.dead = true
                        runtime.has_dead = true
                    else
                        RT.thread = nil
                        RT.target = nil
                        error("scratch: runtime error in " .. thread.target.name .. ": " ..
                            tostring(result), 0)
                    end
                elseif thread.finished then
                    thread.dead = true
                    runtime.has_dead = true
                elseif result == CONST.COOPERATIVE_YIELD then
                    thread.yield_state = 2
                    have_coop = true
                else
                    thread.yield_state = 1
                end
                if executed >= 10000 then
                    break
                end
            end
        end
        scanned = total
        if executed >= 10000 then
            break
        end
        -- A stop_all mid-pass ends the frame after this pass: scratch-vm's
        -- outer stepThreads loop finds runtime.threads empty and exits, so
        -- cooperative re-runs never happen in the stop frame.
        if runtime.stop_pending then
            break
        end
        if have_coop then
            for j = 1, #runtime.threads do
                local thread = runtime.threads[j]
                if thread.yield_state == 2 and not thread.dead then
                    thread.yield_state = 0
                    thread.run_gen = 0
                end
            end
            full_scan = true
        elseif #runtime.threads == total then
            break
        end
    end
    runtime.work_deadline = nil
    if budget_ms ~= nil and set_work_deadline ~= nil then
        set_work_deadline(0)
    end
    if set_warp_deadline ~= nil then
        set_warp_deadline(0)
    end

    -- Threads queued behind a stop_all ran their last slice above; now the
    -- frame is over and nothing may survive into the next one.
    if runtime.stop_pending then
        runtime.stop_pending = false
        for i = 1, #threads do
            threads[i].dead = true
        end
        runtime.has_dead = true
    end

    if runtime.has_dead then
        runtime.has_dead = false
        threads = runtime.threads
        local n = #threads
        local keep = 0
        for i = 1, n do
            local thread = threads[i]
            if not thread.dead then
                keep = keep + 1
                threads[keep] = thread
            end
        end
        for i = keep + 1, n do
            threads[i] = nil
        end
    end
    if runtime.ask_pending or runtime.ask_thread ~= nil then
        local ask_thread = runtime.ask_thread
        local alive = false
        if ask_thread ~= nil and not ask_thread.dead then
            for i = 1, #runtime.threads do
                if runtime.threads[i] == ask_thread then
                    alive = true
                    break
                end
            end
        end
        if not alive then
            runtime.ask_pending = false
            runtime.answer_ready = false
            runtime.pending_answer = nil
            runtime.question = ""
            runtime.ask_in_bubble = false
            runtime.ask_thread = nil
            local ask_target = runtime.ask_target
            local usage = runtime.ask_bubble_usage
            runtime.ask_target = nil
            runtime.ask_bubble_usage = nil
            if ask_target ~= nil and usage ~= nil then
                clear_bubble_if_usage(ask_target, usage)
            end
        end
    end
    RT.thread = nil
    RT.target = nil
end

local function start_project(runtime)
    runtime.answer = ""
    runtime.answer_ready = false
    runtime.question = ""
    runtime.answer_queue_index = 1
    runtime.answer_event_index = 1
    runtime.ask_pending = false
    runtime.ask_in_bubble = false
    runtime.ask_thread = nil
    runtime.ask_target = nil
    runtime.ask_bubble_usage = nil
    runtime.pending_answer = nil
    runtime.pending_clicks = nil
    runtime.timer_base = 0
    runtime.now = 0
    runtime.frame = 0
    clear_edge_values(runtime)
    local targets = ordered_targets(runtime)
    for i = 1, #targets do
        targets[i].say = ""
        clear_target_effects(targets[i])
        for name in pairs(targets[i].sound_effects) do
            targets[i].sound_effects[name] = 0
        end
    end
    start_hats(runtime, "green_flag", { restart = true })
end

local function initialize_runtime(project, options)
    if type(project) ~= "table" then
        error("scratch.run: project must be created by scratch.project", 3)
    end
    local original = project
    project = normalize_project(project)
    options = options or {}
    local runtime = new_runtime(project, options)
    attach_runtime(original, project, runtime)
    RT.active = runtime
    S.stage = runtime.stage.object
    start_project(runtime)
    return runtime
end

local function ensure_runtime(project)
    if type(project) ~= "table" then
        error("scratch.step: project must be created by scratch.project", 3)
    end
    local original = project
    project = normalize_project(project)
    if project._rt == nil then
        return initialize_runtime(original, {})
    end
    attach_runtime(original, project, project._rt)
    RT.active = project._rt
    S.stage = project._rt.stage.object
    return project._rt
end

local function sleep_for(seconds)
    local finish = os.clock() + seconds
    while os.clock() < finish do
        -- Busy wait: stock Lua has no portable sub-second sleep.
    end
end

function S.step(project)
    local runtime = ensure_runtime(project)
    runtime.pen_trace = true
    runtime.pen_active = true
    step_runtime(runtime)
    return snapshot_runtime(runtime)
end

function S.run(project, options)
    if type(project) ~= "table" then
        error("scratch.run: project must be created by scratch.project", 3)
    end
    local original = project
    project = normalize_project(project)
    if options == nil then
        options = {}
    end
    if options.frames ~= nil then
        local frames = options.frames
        if type(frames) ~= "number" or frames ~= math.floor(frames) or frames < 0 then
            error("scratch.run: frames must be a non-negative integer", 3)
        end
    end
    local runtime = initialize_runtime(original, options)
    -- Pen geometry is only observable through a trace snapshot or the
    -- renderer, so a plain simulation run skips the per-move bookkeeping.
    runtime.pen_trace = options.trace == true or type(options.trace) == "function" or
        type(options.trace) == "table" or options.render ~= nil
    runtime.pen_active = runtime.pen_trace or runtime.pen_store
    if options.warmup ~= nil then
        local warmup = options.warmup
        if type(warmup) ~= "number" or warmup ~= math.floor(warmup) or warmup < 0 then
            error("scratch.run: warmup must be a non-negative integer", 3)
        end
        for _ = 1, warmup do
            step_runtime(runtime)
            emit_frame(runtime)
        end
        if type(options.on_warmup) == "function" then
            options.on_warmup()
        end
    end
    if options.frames ~= nil then
        for _ = 1, options.frames do
            step_runtime(runtime)
            emit_frame(runtime)
            if options.realtime and not config.turbo then
                sleep_for(runtime.step_ms / 1000)
            end
        end
    else
        while has_threads(runtime) do
            step_runtime(runtime)
            emit_frame(runtime)
            if options.realtime and not config.turbo then
                sleep_for(runtime.step_ms / 1000)
            end
        end
    end
    return project
end

function S.trace(project)
    local runtime = ensure_runtime(project)
    runtime.pen_trace = true
    runtime.pen_active = true
    return snapshot_runtime(runtime)
end

function S.stop()
    if RT.active ~= nil then
        stop_all_runtime(RT.active)
    end
end

return {
    has_threads = has_threads,
    step_runtime = step_runtime,
    start_project = start_project,
    initialize_runtime = initialize_runtime,
    ensure_runtime = ensure_runtime,
    sleep_for = sleep_for,
}
