-- clones -- Clone creation, disposal and stop-all/stop-other handling.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local CONST = state.CONST
local STOP_ALL = state.STOP_ALL
local RT = state.RT
local config = state.config
local make_target_object = state.make_target_object

local target = require("scratch.runtime.target")
local new_target_state = target.new_target_state
local copy_variable_map = target.copy_variable_map
local attach_name_tracking = target.attach_name_tracking
local clear_target_effects = target.clear_target_effects
local ensure_pen_rgb = target.ensure_pen_rgb

local trace_support = require("scratch.runtime.trace_support")

local threads = require("scratch.runtime.threads")
local start_hats = threads.start_hats

-- ---------------------------------------------------------------------------
-- Stopping and clones
-- ---------------------------------------------------------------------------

local function dispose_clone(runtime, clone)
    if not clone.is_clone then
        return
    end
    for i = 1, #runtime.threads do
        local thread = runtime.threads[i]
        if not thread.dead and thread.target == clone then
            thread.dead = true
            runtime.has_dead = true
        end
    end
    for i = #runtime.clones, 1, -1 do
        if runtime.clones[i] == clone then
            table.remove(runtime.clones, i)
        end
    end
    for i = #runtime.targets, 1, -1 do
        if runtime.targets[i] == clone then
            table.remove(runtime.targets, i)
        end
    end
    runtime.clone_count = runtime.clone_count - 1
    if runtime.clone_count < 0 then
        runtime.clone_count = 0
    end
    runtime.scene_version = (runtime.scene_version or 0) + 1
    runtime.clone_version = (runtime.clone_version or 0) + 1
end

local function stop_all_runtime(runtime)
    if RT.thread ~= nil then
        -- scratch-vm's stopAll clears runtime.threads while stepThreads keeps
        -- stepping its captured pass, so threads queued behind the caller run
        -- their last slice this frame and nothing runs afterwards. Kill the
        -- caller now, the rest at the end of the frame (step_runtime consumes
        -- stop_pending).
        RT.thread.dead = true
        runtime.has_dead = true
        runtime.stop_pending = true
    else
        for i = 1, #runtime.threads do
            runtime.threads[i].dead = true
        end
        runtime.has_dead = true
        runtime.threads = {}
    end
    local clones = {}
    for i = 1, #runtime.clones do
        clones[#clones + 1] = runtime.clones[i]
    end
    for i = 1, #clones do
        dispose_clone(runtime, clones[i])
    end
    runtime.clones = {}
    runtime.clone_version = (runtime.clone_version or 0) + 1
    runtime.clone_count = 0
    runtime.ask_pending = false
    runtime.question = ""
    runtime.ask_in_bubble = false
    runtime.ask_thread = nil
    runtime.ask_target = nil
    runtime.ask_bubble_usage = nil
    runtime.pending_answer = nil
    runtime.pending_clicks = nil
    for i = 1, #runtime.targets do
        local target = runtime.targets[i]
        target.say = ""
        clear_target_effects(target)
        for name in pairs(target.sound_effects) do
            target.sound_effects[name] = 0
        end
    end
    if RT.thread ~= nil then
        error(STOP_ALL, 0)
    end
end

local function stop_other_runtime(runtime, current)
    local target = current.target
    for i = 1, #runtime.threads do
        local thread = runtime.threads[i]
        if not thread.dead and thread ~= current and thread.target == target then
            thread.dead = true
            runtime.has_dead = true
        end
    end
end

local function make_clone(runtime, source)
    if source == nil or source.is_stage or runtime.clone_count >= config.max_clones then
        return nil
    end
    runtime.clone_count = runtime.clone_count + 1
    runtime.clone_sequence = runtime.clone_sequence + 1
    local clone = new_target_state(source.def, false, true, runtime.clone_sequence)
    clone.__runtime = runtime
    clone.x = source.x
    clone.y = source.y
    clone.direction = source.direction
    clone.size = source.size
    clone.visible = source.visible
    clone.draggable = source.draggable
    clone.current_costume = source.current_costume
    clone.rotation_style = source.rotation_style
    local raw_vars, var_names = copy_variable_map(source.vars_raw or source.vars)
    -- A numeric-only variable has no raw entry to copy; its value lives in the
    -- numeric shadow, so take it from there and the clone starts where the
    -- parent is.
    local numeric_only = source.def.numeric_only
    if numeric_only ~= nil then
        for i = 1, #numeric_only do
            local name = numeric_only[i]
            if raw_vars[name] == nil then
                raw_vars[name] = source.n[name]
                var_names[#var_names + 1] = name
            end
        end
        table.sort(var_names)
    end
    CONST.install_variable_proxy(clone, raw_vars, var_names, numeric_only)
    clone.lists, clone.list_names = trace_support.copy_lists_for_clone(source.lists)
    clone.variable_names = source.variable_names
    clone.list_aliases = source.list_aliases
    attach_name_tracking(clone.lists, clone.list_names)
    local clone_effects = clone.effects
    local source_effects = source.effects
    clone_effects.color = source_effects.color
    clone_effects.fisheye = source_effects.fisheye
    clone_effects.whirl = source_effects.whirl
    clone_effects.pixelate = source_effects.pixelate
    clone_effects.mosaic = source_effects.mosaic
    clone_effects.brightness = source_effects.brightness
    clone_effects.ghost = source_effects.ghost
    clone._pen_down = source._pen_down
    ensure_pen_rgb(source.pen)
    local source_cs = source.pen.cs
    clone.pen = {
        transparency = source.pen.transparency,
        size = source.pen.size,
        cs = {
            color = source_cs.color,
            saturation = source_cs.saturation,
            brightness = source_cs.brightness,
            shade = source_cs.shade,
            r = source_cs.r,
            g = source_cs.g,
            b = source_cs.b,
        },
        _decimal = source.pen._decimal,
    }
    clone.layer_order = source.layer_order
    clone.original = source
    make_target_object(clone)
    runtime.clones[#runtime.clones + 1] = clone
    runtime.targets[#runtime.targets + 1] = clone
    runtime.scene_version = (runtime.scene_version or 0) + 1
    runtime.clone_version = (runtime.clone_version or 0) + 1
    start_hats(runtime, "cloned", { target = clone, restart = false, fresh = true })
    return clone
end

return {
    dispose_clone = dispose_clone,
    stop_all_runtime = stop_all_runtime,
    stop_other_runtime = stop_other_runtime,
    make_clone = make_clone,
}
