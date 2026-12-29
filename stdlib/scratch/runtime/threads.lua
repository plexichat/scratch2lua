-- threads -- Threads and hats, procedure calls, yields, waits and bubbles.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local STOP_THIS = state.STOP_THIS
local RT = state.RT
local config = state.config
local rerror = state.rerror
local make_target_object = state.make_target_object
local os_clock = state.os_clock
local set_warp_deadline = state.set_warp_deadline
local warp_deadline_ms = state.warp_deadline_ms

local values = require("scratch.runtime.values")
local to_number = values.to_number
local to_string = values.to_string

local runtime_mod = require("scratch.runtime.runtime")
local ordered_targets = runtime_mod.ordered_targets

local type = type

local call_procedure

-- ---------------------------------------------------------------------------
-- Threads and hats
-- ---------------------------------------------------------------------------

local function make_thread(runtime, target, hat)
    runtime.next_thread_sequence = runtime.next_thread_sequence + 1
    local thread = {
        runtime = runtime,
        target = target,
        hat = hat,
        sequence = runtime.next_thread_sequence,
        dead = false,
        yield_state = 0,
        call_keys = {},
        warp_ticks = 0,
        warp_depth = 0,
        warp_start = nil,
        warp_inner = false,
        warp_timer_active = false,
        work_ticks = 0,
        finished = false,
    }
    local object = make_target_object(target)
    thread.co = coroutine.create(function()
        hat.fn(object)
        thread.finished = true
    end)
    runtime.threads[#runtime.threads + 1] = thread
    runtime.threads_dirty = true
    return thread
end

local function find_thread(runtime, target, hat)
    for i = 1, #runtime.threads do
        local thread = runtime.threads[i]
        if not thread.dead and thread.target == target and thread.hat == hat then
            return thread
        end
    end
    return nil
end

local function kill_thread(runtime, thread)
    thread.dead = true
    runtime.has_dead = true
    if RT.thread == thread then
        return true
    end
    return false
end

-- scratch-vm replaces a restarted thread in place so its position in the
-- execution order never moves; the sequencer's order is append order, not
-- target order, and the pen ops and broadcasts interleave accordingly.
local function restart_thread(runtime, thread, target, hat)
    local killed_current = false
    if RT.thread == thread then
        killed_current = true
    end
    thread.runtime = runtime
    thread.target = target
    thread.hat = hat
    thread.dead = false
    thread.yield_state = 0
    thread.call_keys = {}
    thread.warp_ticks = 0
    thread.warp_depth = 0
    thread.warp_start = nil
    thread.warp_inner = false
    thread.warp_timer_active = false
    thread.work_ticks = 0
    thread.finished = false
    local object = make_target_object(target)
    thread.co = coroutine.create(function()
        hat.fn(object)
        thread.finished = true
    end)
    runtime.threads_dirty = true
    return thread, killed_current
end

local function hat_matches(hat, kind, options)
    if hat.kind ~= kind then
        return false
    end
    if options.key ~= nil then
        local key = hat.key_lower
        if key == nil then
            if hat.key == nil then
                return false
            end
            key = LIB.lower(hat.key)
        end
        if key ~= options.key then
            return false
        end
    end
    if options.message ~= nil then
        local message = hat.message_lower
        if message == nil then
            if hat.message == nil then
                return false
            end
            message = LIB.lower(hat.message)
        end
        if message ~= options.message then
            return false
        end
    end
    if options.backdrop ~= nil then
        local backdrop = hat.backdrop_lower
        if backdrop == nil then
            if hat.backdrop == nil then
                return false
            end
            backdrop = LIB.lower(hat.backdrop)
        end
        if backdrop ~= options.backdrop then
            return false
        end
    end
    return true
end

local function start_hats(runtime, kind, options)
    options = options or {}
    local started = {}
    local killed_current = false
    local only = options.target
    if only ~= nil then
        -- A targeted hit only ever matches one target, so the ordered target
        -- list (and its sort) is not needed.
        if (kind ~= "cloned" or only.is_clone) and (kind ~= "stage_clicked" or only.is_stage) then
            local scripts = only.scripts
            for j = 1, #scripts do
                local hat = scripts[j]
                if hat.kind == kind and hat_matches(hat, kind, options) then
                    local existing = nil
                    if not options.fresh then
                        existing = find_thread(runtime, only, hat)
                    end
                    if existing ~= nil then
                        if options.restart then
                            local restarted, killed = restart_thread(runtime, existing, only, hat)
                            if killed then
                                killed_current = true
                            end
                            started[#started + 1] = restarted
                        end
                    else
                        started[#started + 1] = make_thread(runtime, only, hat)
                    end
                end
            end
        end
        return started, killed_current
    end
    local message = options.message
    if kind == "broadcast" and message ~= nil then
        local clones = runtime.clones
        for i = #clones, 1, -1 do
            local target = clones[i]
            local scripts = target.scripts
            local hats = scripts.broadcast_hats and scripts.broadcast_hats[message]
            if hats ~= nil then
                for j = 1, #hats do
                    local hat = hats[j]
                    local existing = find_thread(runtime, target, hat)
                    if existing ~= nil then
                        if options.restart then
                            local restarted, killed = restart_thread(runtime, existing, target, hat)
                            if killed then
                                killed_current = true
                            end
                            started[#started + 1] = restarted
                        end
                    else
                        started[#started + 1] = make_thread(runtime, target, hat)
                    end
                end
            elseif scripts.broadcast_hats == nil
                    and scripts.broadcast_messages ~= nil
                    and scripts.broadcast_messages[message] then
                for j = 1, #scripts do
                    local hat = scripts[j]
                    if hat.kind == kind and hat_matches(hat, kind, options) then
                        local existing = find_thread(runtime, target, hat)
                        if existing ~= nil then
                            if options.restart then
                                local restarted, killed = restart_thread(runtime, existing, target, hat)
                                if killed then
                                    killed_current = true
                                end
                                started[#started + 1] = restarted
                            end
                        else
                            started[#started + 1] = make_thread(runtime, target, hat)
                        end
                    end
                end
            end
        end
        local key = runtime.originals_sorted
        if key == nil then
            ordered_targets(runtime)
            key = runtime.originals_sorted
        end
        local cache = runtime.broadcast_original_entries
        if cache == nil or runtime.broadcast_original_key ~= key then
            cache = {}
            runtime.broadcast_original_entries = cache
            runtime.broadcast_original_key = key
        end
        local entries = cache[message]
        if entries == nil then
            entries = {}
            local targets = ordered_targets(runtime)
            for i = #targets, 1, -1 do
                local target = targets[i]
                if not target.is_clone then
                    local scripts = target.scripts
                    local hats = scripts.broadcast_hats and scripts.broadcast_hats[message]
                    if hats ~= nil then
                        entries[#entries + 1] = target
                        entries[#entries + 1] = hats
                    elseif scripts.broadcast_hats == nil
                            and scripts.broadcast_messages ~= nil
                            and scripts.broadcast_messages[message] then
                        local matched = {}
                        for j = 1, #scripts do
                            local hat = scripts[j]
                            if hat.kind == kind and hat_matches(hat, kind, options) then
                                matched[#matched + 1] = hat
                            end
                        end
                        if #matched > 0 then
                            entries[#entries + 1] = target
                            entries[#entries + 1] = matched
                        end
                    end
                end
            end
            cache[message] = entries
        end
        for i = 1, #entries, 2 do
            local target = entries[i]
            local hats = entries[i + 1]
            for j = 1, #hats do
                local hat = hats[j]
                local existing = find_thread(runtime, target, hat)
                if existing ~= nil then
                    if options.restart then
                        local restarted, killed = restart_thread(runtime, existing, target, hat)
                        if killed then
                            killed_current = true
                        end
                        started[#started + 1] = restarted
                    end
                else
                    started[#started + 1] = make_thread(runtime, target, hat)
                end
            end
        end
        return started, killed_current
    end
    local targets = ordered_targets(runtime)
    -- scratch-vm walks its executable-target list backwards when starting
    -- hats, so the thread array ends up in reverse target order; match it or
    -- the pen ops and broadcasts interleave in a different order than the
    -- reference renderer records.
    for i = #targets, 1, -1 do
        local target = targets[i]
        if kind ~= "cloned" or target.is_clone then
            if kind ~= "stage_clicked" or target.is_stage then
                local scripts = target.scripts
                if message == nil or scripts.broadcast_messages == nil
                        or scripts.broadcast_messages[message] then
                    for j = 1, #scripts do
                        local hat = scripts[j]
                        if hat.kind == kind and hat_matches(hat, kind, options) then
                            local existing = find_thread(runtime, target, hat)
                            if existing ~= nil then
                                if options.restart then
                                    local restarted, killed = restart_thread(runtime, existing, target, hat)
                                    if killed then
                                        killed_current = true
                                    end
                                    started[#started + 1] = restarted
                                end
                            else
                                started[#started + 1] = make_thread(runtime, target, hat)
                            end
                        end
                    end
                end
            end
        end
    end
    return started, killed_current
end

local function start_single_hat(runtime, target, hat, restart)
    local existing = find_thread(runtime, target, hat)
    if existing ~= nil then
        if not restart then
            return nil
        end
        kill_thread(runtime, existing)
    end
    return make_thread(runtime, target, hat)
end

local function clear_edge_values(runtime)
    runtime.edge_values = {}
end

-- ---------------------------------------------------------------------------
-- Procedure calls
-- ---------------------------------------------------------------------------

local function require_current(name)
    if RT.thread == nil then
        rerror(name, "must be called from a running script")
    end
    return RT.thread, RT.target
end

local function yield_frame(name)
    local thread = RT.thread
    if thread == nil then
        rerror(name or "yield", "must be called from a running script")
    end
    coroutine.yield()
end

local function yield_same_frame(name)
    local thread = RT.thread
    if thread == nil then
        rerror(name or "yield", "must be called from a running script")
    end
    coroutine.yield(CONST.COOPERATIVE_YIELD)
end

-- scratch-vm's isWarp: any "run without screen refresh" frame anywhere in
-- the call stack makes the whole subtree run without yielding, including
-- non-warp procedures called from inside a warp procedure. warp_depth counts
-- the warp frames on the stack, so a positive depth is the same predicate
-- without a per-call table push/pop and reverse scan.
local function thread_is_warp(thread)
    return thread.warp_depth > 0
end

local function work_budget_exceeded(thread)
    local runtime = thread.runtime
    if runtime == nil or runtime.work_deadline == nil then
        return false
    end
    return os_clock() * 1000 >= runtime.work_deadline
end

local function warp_work_yield(thread)
    if config.work_time <= 0 then
        return
    end
    local ticks = thread.work_ticks + 1
    if ticks >= CONST.WORK_CHECK_INTERVAL then
        thread.work_ticks = 0
        if work_budget_exceeded(thread) then
            yield_frame("work_time")
        end
    else
        thread.work_ticks = ticks
    end
end

-- A warp ("run without screen refresh") block keeps the frame until
-- CONST.WARP_TIME milliseconds of wall time have gone by, which is what
-- scratch-vm measures. Counting loop iterations instead made a fifty-line
-- parse run out of budget: Mast 3D's OBJ cache was cut after ~200 of its
-- 40,813 lines every time, so the region loader that runs next in the frame
-- found an empty mesh and the scene drew no triangles at all. The clock is
-- read once every CONST.WARP_CHECK_TICKS iterations so the check stays cheap.
CONST.WARP_CHECK_TICKS = 16

local function warp_budget_spent(thread)
    if not config.misc_limits then
        return false
    end
    local ticks = thread.warp_ticks + 1
    if ticks < CONST.WARP_CHECK_TICKS then
        thread.warp_ticks = ticks
        return false
    end
    thread.warp_ticks = 0
    local now = os_clock()
    local started = thread.warp_start
    if started == nil then
        thread.warp_start = now
        return false
    end
    if now * 1000 >= warp_deadline_ms(thread.runtime, started) then
        thread.warp_start = nil
        return true
    end
    return false
end

-- Trace runs pin the warp timer to the virtual frame clock, which does not
-- advance inside a step: a warp thread gets CONST.WARP_TIME milliseconds per
-- frame (the timer is re-created on every stepThread), so a warp procedure
-- runs to completion in one frame regardless of how slow the host is. Reading
-- the wall clock here made traces load-dependent: Mast 3D's OBJ parsing
-- crossed the 500 ms budget on a busy machine and changed usemtl values
-- between runs. The budget is checked at loop back-edges, procedure calls
-- from warp context, and yields inside warp mode.
local function trace_warp_tick(thread)
    local runtime = thread.runtime
    local now = runtime ~= nil and runtime.now or 0
    local started = thread.warp_start
    if started == nil then
        thread.warp_start = now
        return false
    end
    return now - started >= CONST.WARP_TIME
end

local function trace_warp_yield(thread, name)
    thread.warp_start = nil
    yield_frame(name)
end

local function loop_yield(thread)
    if thread_is_warp(thread) then
        local runtime = thread.runtime
        if runtime ~= nil and runtime.trace_warp then
            if trace_warp_tick(thread) then
                trace_warp_yield(thread, "loop")
            end
            return
        end
        if warp_budget_spent(thread) then
            yield_frame("loop")
            return
        end
        if config.work_time > 0 then
            warp_work_yield(thread)
        end
    else
        yield_frame("loop")
    end
end

call_procedure = function(runtime, target, key, definition, ...)
    if definition == nil then
        definition = target.procedures[key]
        if definition == nil then
            return
        end
    end
    local nparams = #definition.params

    local thread = RT.thread
    local warp = definition.warp
    local previous_warp_inner = nil
    local trace_warp = false
    if thread ~= nil then
        trace_warp = runtime ~= nil and runtime.trace_warp
        local caller_warp = trace_warp and thread.warp_depth > 0
        local recursive = false
        if warp then
            local depth = thread.warp_depth
            if depth == 0 then
                if trace_warp then
                    if not thread.warp_timer_active then
                        thread.warp_start = nil
                        thread.warp_timer_active = true
                    end
                else
                    thread.warp_ticks = 0
                    if set_warp_deadline ~= nil and config.misc_limits then
                        set_warp_deadline(warp_deadline_ms(runtime, os_clock()))
                    end
                end
            end
            thread.warp_depth = depth + 1
            previous_warp_inner = thread.warp_inner
            if not previous_warp_inner then
                thread.warp_inner = true
            end
        else
            local call_keys = thread.call_keys
            local nkeys = #call_keys
            if nkeys > 0 then
                if call_keys[1] == key then
                    recursive = true
                elseif nkeys > 1 then
                    for i = 2, nkeys do
                        if call_keys[i] == key then
                            recursive = true
                            break
                        end
                    end
                end
            end
            call_keys[nkeys + 1] = key
            previous_warp_inner = thread.warp_inner
            if previous_warp_inner then
                thread.warp_inner = false
            end
        end
        if caller_warp then
            if trace_warp_tick(thread) then
                trace_warp_yield(thread, "call")
            end
        end
        if not warp and recursive then
            if caller_warp then
                if trace_warp_tick(thread) then
                    trace_warp_yield(thread, "call")
                end
            else
                yield_frame("call")
            end
        end
    end

    -- scratch-vm's stopThisScript pops the stack to the enclosing
    -- procedures_call and continues in the CALLER after it; only a stop with
    -- no procedure frame left ends the thread. A custom block therefore has
    -- to swallow the sentinel and return normally, or every "stop this
    -- script" inside a procedure kills the whole thread (Mast 3D's filler
    -- raises it mid-frame and the render thread dies). STOP_ALL and
    -- STOP_THREAD still unwind to the thread.
    local object = target.object
    if object == nil then
        object = make_target_object(target)
    end
    local body = definition.body
    local ok, result
    if definition.stops == false then
        -- The decompiler proves this body can never raise STOP_THIS, so the
        -- protected call would only ever be unwound by a real error, which
        -- unwinds to the thread anyway. Mast 3D's rasteriser is called tens of
        -- thousands of times a frame, and paying for a pcall on each call is
        -- 8% of the frame.
        if nparams == 0 then
            body(object)
        elseif select("#", ...) >= nparams then
            body(object, ...)
        else
            local arguments = { ... }
            local values = {}
            for i = 1, nparams do
                local value = arguments[i]
                if value == nil then
                    value = definition.params[i].default
                end
                values[i] = value
            end
            body(object, LIB.unpack(values, 1, nparams))
        end
        ok = true
    elseif nparams == 0 then
        ok, result = pcall(body, object)
    elseif select("#", ...) >= nparams then
        ok, result = pcall(body, object, ...)
    else
        local arguments = { ... }
        local values = {}
        for i = 1, nparams do
            local value = arguments[i]
            if value == nil then
                value = definition.params[i].default
            end
            values[i] = value
        end
        ok, result = pcall(body, object, LIB.unpack(values, 1, nparams))
    end

    if thread ~= nil then
        if warp then
            local depth = thread.warp_depth - 1
            thread.warp_depth = depth
            if depth == 0 and not trace_warp then
                thread.warp_ticks = 0
                if set_warp_deadline ~= nil then
                    set_warp_deadline(0)
                end
            end
            if not previous_warp_inner then
                thread.warp_inner = false
            end
        else
            local call_keys = thread.call_keys
            call_keys[#call_keys] = nil
            if previous_warp_inner then
                thread.warp_inner = true
            end
        end
    end

    if not ok then
        if result == STOP_THIS then
            return
        end
        error(result, 0)
    end
end

-- ---------------------------------------------------------------------------
-- Waiting and bubbles
-- ---------------------------------------------------------------------------

local function wait_seconds(seconds, name)
    local target = RT.target
    if target == nil then
        require_current(name)
    end
    local runtime = target.__runtime
    local duration
    if type(seconds) == "number" then
        if seconds ~= seconds then seconds = 0 end
        duration = seconds * 1000
    else
        duration = to_number(seconds) * 1000
    end
    if duration < 0 then
        duration = 0
    end
    local wake = runtime.now + duration
    yield_frame(name)
    while runtime.now < wake do
        yield_frame(name)
    end
end

local function format_bubble_text(text)
    if type(text) == "number" and math.abs(text) >= 0.01 and text % 1 ~= 0 then
        text = string.format("%.2f", text)
    else
        text = to_string(text)
    end
    if #text > 330 then
        text = text:sub(1, 330)
    end
    return text
end

local function set_bubble(target, text, kind)
    target.say_type = kind
    target.say_usage = target.say_usage + 1
    target.say = format_bubble_text(text)
    return target.say_usage
end

local function clear_bubble_if_usage(target, usage)
    if target.say_usage == usage then
        target.say = ""
    end
end

local function thread_is_alive(thread)
    return not thread.dead and coroutine.status(thread.co) ~= "dead"
end

local function wait_for_threads(threads, name, first_frame)
    if #threads == 0 then
        return
    end
    local frame_yield = first_frame == true
    while true do
        local waiting = false
        local all_frame_waiting = true
        for i = 1, #threads do
            local thread = threads[i]
            if thread_is_alive(thread) then
                waiting = true
                if thread.yield_state ~= 1 then
                    all_frame_waiting = false
                end
            end
        end
        if not waiting then
            return
        end
        if frame_yield or all_frame_waiting then
            frame_yield = false
            yield_frame(name)
        elseif config.work_time > 0 and RT.thread ~= nil and
                RT.thread.runtime ~= nil and
                RT.thread.runtime.work_deadline ~= nil and
                os_clock() * 1000 >= RT.thread.runtime.work_deadline then
            yield_frame(name)
        else
            yield_same_frame(name)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Custom procedure compatibility entry point
-- ---------------------------------------------------------------------------

function S.call(key, ...)
    local _, target = require_current("call")
    call_procedure(target.__runtime, target, to_string(key), nil, ...)
end

function S.proc(key, ...)
    local _, target = require_current("proc")
    call_procedure(target.__runtime, target, to_string(key), nil, ...)
end

return {
    make_thread = make_thread,
    find_thread = find_thread,
    kill_thread = kill_thread,
    restart_thread = restart_thread,
    hat_matches = hat_matches,
    start_hats = start_hats,
    start_single_hat = start_single_hat,
    clear_edge_values = clear_edge_values,
    require_current = require_current,
    yield_frame = yield_frame,
    yield_same_frame = yield_same_frame,
    thread_is_warp = thread_is_warp,
    work_budget_exceeded = work_budget_exceeded,
    warp_work_yield = warp_work_yield,
    warp_budget_spent = warp_budget_spent,
    trace_warp_tick = trace_warp_tick,
    trace_warp_yield = trace_warp_yield,
    loop_yield = loop_yield,
    call_procedure = call_procedure,
    wait_seconds = wait_seconds,
    format_bubble_text = format_bubble_text,
    set_bubble = set_bubble,
    clear_bubble_if_usage = clear_bubble_if_usage,
    thread_is_alive = thread_is_alive,
    wait_for_threads = wait_for_threads,
}
