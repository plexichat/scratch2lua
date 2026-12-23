-- control -- Control blocks, loops, waits and clone lifecycle blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local STOP_ALL = state.STOP_ALL
local STOP_THIS = state.STOP_THIS
local STOP_THREAD = state.STOP_THREAD
local RT = state.RT
local config = state.config
local make_target_object = state.make_target_object
local rerror = state.rerror
local type_name = state.type_name

local values = require("scratch.runtime.values")
local round_half_up = values.round_half_up
local to_boolean = values.to_boolean
local to_number = values.to_number

local runtime_mod = require("scratch.runtime.runtime")
local get_sprite_target = runtime_mod.get_sprite_target

local target = require("scratch.runtime.target")
local refresh_variable_shadows = target.refresh_variable_shadows

local threads = require("scratch.runtime.threads")
local loop_yield = threads.loop_yield
local require_current = threads.require_current
local wait_seconds = threads.wait_seconds
local warp_budget_spent = threads.warp_budget_spent
local warp_work_yield = threads.warp_work_yield
local yield_frame = threads.yield_frame
local trace_warp_tick = threads.trace_warp_tick
local trace_warp_yield = threads.trace_warp_yield

local clones = require("scratch.runtime.clones")
local dispose_clone = clones.dispose_clone
local make_clone = clones.make_clone
local stop_all_runtime = clones.stop_all_runtime
local stop_other_runtime = clones.stop_other_runtime

local data = require("scratch.runtime.data")
local lookup_list = data.lookup_list
local lookup_variable = data.lookup_variable

local type = type

-- ---------------------------------------------------------------------------
-- Control
-- ---------------------------------------------------------------------------

function S.yield()
    local thread = RT.thread
    if thread == nil then
        require_current("yield")
    end
    -- In warp ("run without screen refresh") scratch-vm's sequencer keeps
    -- stepping the thread: a yield only hands the frame back once the warp
    -- budget is spent. The decompiler injects this call into loop bodies, so
    -- letting every one of them break the frame made a warp loop advance a
    -- single iteration per frame - Mast 3D's OBJ parser ran at 0.04 lines a
    -- frame instead of TurboWarp's 19 and its scene never finished loading.
    if thread.warp_depth > 0 then
        local runtime = thread.runtime
        if runtime ~= nil and runtime.trace_warp then
            if trace_warp_tick(thread) then
                trace_warp_yield(thread, "yield")
            end
            return
        end
        -- Only a yield in the warp procedure's own body spends the warp
        -- budget. A non-warp procedure called from inside warp (Mast 3D's
        -- per-character OBJ splitter) yields once per character; charging
        -- those to the budget throttled the loader to a few hundred
        -- characters a frame and the scene never finished loading.
        if thread.warp_inner and warp_budget_spent(thread) then
            yield_frame("yield")
            return
        end
        if config.work_time > 0 then
            warp_work_yield(thread)
        end
        return
    end
    coroutine.yield()
end

-- Emitted at the back-edge of a loop inside a warp procedure. In trace runs
-- it reports whether scratch-vm's 500ms warp timer has expired; the caller
-- then flushes cached variables, yields a frame and reloads them. Real runs
-- return false so the wall-clock path is unchanged.
local function warp_tick_trace()
    local thread = RT.thread
    if thread == nil then
        require_current("warp_tick")
    end
    local runtime = thread.runtime
    if runtime == nil or not runtime.trace_warp or thread.warp_depth == 0 then
        return false
    end
    return trace_warp_tick(thread)
end

-- Live runtimes never spend the trace warp budget, so the emitted back-edge
-- check is a constant false until a trace runtime turns it on.
function S.warp_tick()
    return false
end

function S.enable_warp_trace()
    S.warp_tick = warp_tick_trace
    state.TARGET_METHODS.warp_tick = function(object)
        local target_state = object.__state
        if target_state == nil then
            rerror("method", "first argument must be a target object")
        end
        if RT.thread == nil then
            error("scratch: target methods require a running script", 2)
        end
        return S.warp_tick()
    end
    local runtime = RT.active
    if runtime ~= nil and runtime.targets ~= nil then
        for i = 1, #runtime.targets do
            local object = runtime.targets[i].object
            if object ~= nil then
                rawset(object, "warp_tick", nil)
            end
        end
    end
end

function S.wait(seconds)
    wait_seconds(seconds, "wait")
end

local function call_body(object, fn, ...)
    if type(fn) == "function" then
        return fn(object, ...)
    end
    rerror("block", "expected a callback function, got " .. type_name(fn))
end

function S.repeat_(times, callback)
    local _, target = require_current("repeat_")
    local count = round_half_up(to_number(times))
    local thread = RT.thread
    local index = 0
    while index < count do
        index = index + 1
        call_body(make_target_object(target), callback)
        loop_yield(thread)
    end
end

function S.forever(callback)
    local _, target = require_current("forever")
    local thread = RT.thread
    while true do
        call_body(make_target_object(target), callback)
        loop_yield(thread)
    end
end

local function condition_value(condition, object)
    if type(condition) == "function" then
        condition = condition(object)
    end
    return to_boolean(condition)
end

function S.repeat_until(condition, callback)
    local _, target = require_current("repeat_until")
    local thread = RT.thread
    local object = make_target_object(target)
    while not condition_value(condition, object) do
        call_body(object, callback)
        loop_yield(thread)
    end
end

function S.wait_until(condition)
    local _, target = require_current("wait_until")
    local object = make_target_object(target)
    while not condition_value(condition, object) do
        yield_frame("wait_until")
    end
end

function S.while_(condition, callback)
    local _, target = require_current("while_")
    local thread = RT.thread
    local object = make_target_object(target)
    while condition_value(condition, object) do
        call_body(object, callback)
        loop_yield(thread)
    end
end

function S.for_each(variable_name, list_name, callback)
    local _, target = require_current("for_each")
    local thread = RT.thread
    local object = make_target_object(target)
    local list = lookup_list(target, list_name)
    local variable_map, variable_key, variable_owner = lookup_variable(target, variable_name)
    local index = 0
    while index < #list do
        index = index + 1
        variable_map[variable_key] = list[index]
        refresh_variable_shadows(variable_owner, variable_key)
        call_body(object, callback)
        loop_yield(thread)
    end
end

function S.if_(condition, callback)
    local _, target = require_current("if_")
    if condition_value(condition, make_target_object(target)) then
        call_body(make_target_object(target), callback)
    end
end

function S.if_else(condition, callback, alternate)
    local _, target = require_current("if_else")
    local object = make_target_object(target)
    if condition_value(condition, object) then
        call_body(object, callback)
    elseif alternate ~= nil then
        call_body(object, alternate)
    end
end

function S.stop_all()
    local _, target = require_current("stop_all")
    stop_all_runtime(target.__runtime)
    error(STOP_ALL, 0)
end

function S.stop_this_script()
    require_current("stop_this_script")
    error(STOP_THIS, 0)
end

function S.stop_other_scripts()
    local thread, target = require_current("stop_other_scripts")
    stop_other_runtime(target.__runtime, thread)
end

function S.create_clone_of(clone_option)
    local _, target = require_current("create_clone_of")
    local runtime = target.__runtime
    local source
    if clone_option == "_myself_" then
        source = target
    else
        source = get_sprite_target(runtime, clone_option)
    end
    if source == nil then
        return
    end
    make_clone(runtime, source)
end

function S.create_clone(clone_option)
    return S.create_clone_of(clone_option)
end

function S.delete_this_clone()
    local _, target = require_current("delete_this_clone")
    if not target.is_clone then
        return
    end
    dispose_clone(target.__runtime, target)
    error(STOP_THREAD, 0)
end

function S.delete_clone()
    return S.delete_this_clone()
end

return {
    yield = S.yield,
    wait = S.wait,
    call_body = call_body,
    repeat_ = S.repeat_,
    forever = S.forever,
    condition_value = condition_value,
    repeat_until = S.repeat_until,
    wait_until = S.wait_until,
    while_ = S.while_,
    for_each = S.for_each,
    if_ = S.if_,
    if_else = S.if_else,
    stop_all = S.stop_all,
    stop_this_script = S.stop_this_script,
    stop_other_scripts = S.stop_other_scripts,
    create_clone_of = S.create_clone_of,
    create_clone = S.create_clone,
    delete_this_clone = S.delete_this_clone,
    delete_clone = S.delete_clone,
}
