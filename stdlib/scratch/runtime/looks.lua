-- looks -- Looks blocks, costumes/backdrops, effects and layers.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local STOP_THREAD = state.STOP_THREAD
local RT = state.RT

local values = require("scratch.runtime.values")
local clamp = values.clamp
local round_half_up = values.round_half_up
local to_number = values.to_number
local to_string = values.to_string
local trim = values.trim

local runtime_mod = require("scratch.runtime.runtime")
local ordered_targets = runtime_mod.ordered_targets
local random_unit = runtime_mod.random_unit

local target = require("scratch.runtime.target")
local clear_target_effects = target.clear_target_effects
local costume_name = target.costume_name
local set_target_costume = target.set_target_costume
local set_target_size = target.set_target_size
local touch_visual = target.touch_visual

local threads = require("scratch.runtime.threads")
local clear_bubble_if_usage = threads.clear_bubble_if_usage
local require_current = threads.require_current
local set_bubble = threads.set_bubble
local start_hats = threads.start_hats
local wait_for_threads = threads.wait_for_threads
local wait_seconds = threads.wait_seconds

local type = type
local tonumber = tonumber
local byte = LIB.byte

-- ---------------------------------------------------------------------------
-- Looks
-- ---------------------------------------------------------------------------

function S.say(message)
    local _, target = require_current("say")
    set_bubble(target, message, "say")
end

function S.say_for(message, seconds)
    local _, target = require_current("say_for")
    local usage = set_bubble(target, message, "say")
    wait_seconds(seconds, "say_for")
    clear_bubble_if_usage(target, usage)
end

function S.think(message)
    local _, target = require_current("think")
    set_bubble(target, message, "think")
end

function S.think_for(message, seconds)
    local _, target = require_current("think_for")
    local usage = set_bubble(target, message, "think")
    wait_seconds(seconds, "think_for")
    clear_bubble_if_usage(target, usage)
end

function S.show()
    local _, target = require_current("show")
    if not target.is_stage then
        target.visible = true
        touch_visual(target)
    end
end

function S.hide()
    local _, target = require_current("hide")
    if not target.is_stage then
        target.visible = false
        touch_visual(target)
    end
end

local function costume_index_by_name(target, name)
    local index = target.costume_index
    if index == nil then
        index = {}
        local costumes = target.costumes
        for i = 1, #costumes do
            local costume_name = costumes[i].name
            if index[costume_name] == nil then
                index[costume_name] = i
            end
        end
        target.costume_index = index
    end
    return index[name]
end

local function looks_set_costume(target, requested)
    local requested_type = type(requested)
    if requested_type == "number" then
        local count = #target.costumes
        if count <= 0 then
            if target.current_costume ~= 0 then
                target.current_costume = 0
                target._appearance_version = target._appearance_version + 1
                touch_visual(target)
            end
            return
        end
        local index = requested - 1
        if index ~= index or index == LIB.huge or index == -LIB.huge then
            index = 0
        else
            index = LIB.floor(index + 0.5)
        end
        local next_costume = index - LIB.floor(index / count) * count
        if next_costume ~= target.current_costume then
            target.current_costume = next_costume
            target._appearance_version = target._appearance_version + 1
            touch_visual(target)
        end
        return
    end
    local name = requested_type == "string" and requested or to_string(requested)
    local index = target.costume_index
    if index == nil then
        index = {}
        local costumes = target.costumes
        for i = 1, #costumes do
            local costume_name = costumes[i].name
            if index[costume_name] == nil then
                index[costume_name] = i
            end
        end
        target.costume_index = index
    end
    local found = index[name]
    if found ~= nil then
        local next_costume = found - 1
        if next_costume ~= target.current_costume then
            target.current_costume = next_costume
            target._appearance_version = target._appearance_version + 1
            touch_visual(target)
        end
        return
    end
    if name == "next costume" then
        set_target_costume(target, target.current_costume + 1)
    elseif name == "previous costume" then
        set_target_costume(target, target.current_costume - 1)
    else
        local first = byte(name, 1)
        if first ~= nil and ((first >= 48 and first <= 57) or first == 73 or
                first == 43 or first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13) or first == 78 or first == 105 or
                first == 110) then
            local trimmed = trim(name)
            if trimmed ~= "" then
                local number = tonumber(trimmed)
                if number ~= nil and number == number then
                    set_target_costume(target, number - 1)
                end
            end
        end
    end
end

function S.switch_costume_to(costume)
    local target = RT.target
    if target == nil then
        require_current("switch_costume_to")
    end
    looks_set_costume(target, costume)
end

function S.next_costume()
    local _, target = require_current("next_costume")
    set_target_costume(target, target.current_costume + 1)
end

local function set_backdrop(runtime, requested)
    local stage = runtime.stage
    local count = #stage.costumes
    if type(requested) == "number" then
        set_target_costume(stage, requested - 1)
    else
        local name = to_string(requested)
        local index = costume_index_by_name(stage, name)
        if index ~= nil then
            set_target_costume(stage, index - 1)
        elseif name == "next backdrop" then
            set_target_costume(stage, stage.current_costume + 1)
        elseif name == "previous backdrop" then
            set_target_costume(stage, stage.current_costume - 1)
        elseif name == "random backdrop" then
            if count > 1 then
                local lower = 0
                local upper = count - 1
                local excluded = stage.current_costume
                local possible = upper - lower
                local selected = lower + math.floor(random_unit(runtime) * possible)
                if selected >= excluded then
                    selected = selected + 1
                end
                set_target_costume(stage, selected)
            end
        else
            local trimmed = trim(name)
            if trimmed ~= "" then
                local number = tonumber(trimmed)
                if number ~= nil and number == number then
                    set_target_costume(stage, number - 1)
                end
            end
        end
    end
    return costume_name(stage)
end

local function start_backdrop_hats(runtime, backdrop_name)
    local _, killed_current = start_hats(runtime, "backdrop_switches", {
        backdrop = backdrop_name:lower(),
        restart = true,
    })
    return killed_current
end

function S.switch_backdrop_to(backdrop)
    local _, target = require_current("switch_backdrop_to")
    local runtime = target.__runtime
    local name = set_backdrop(runtime, backdrop)
    if start_backdrop_hats(runtime, name) then
        error(STOP_THREAD, 0)
    end
end

function S.switch_backdrop_to_and_wait(backdrop)
    local _, target = require_current("switch_backdrop_to_and_wait")
    local runtime = target.__runtime
    local name = set_backdrop(runtime, backdrop)
    local started, killed_current = start_hats(runtime, "backdrop_switches", {
        backdrop = name:lower(), restart = true,
    })
    if killed_current then
        error(STOP_THREAD, 0)
    end
    wait_for_threads(started, "switch_backdrop_to_and_wait", true)
end

function S.next_backdrop()
    local _, target = require_current("next_backdrop")
    local runtime = target.__runtime
    local stage = runtime.stage
    set_target_costume(stage, stage.current_costume + 1)
    if start_backdrop_hats(runtime, costume_name(stage)) then
        error(STOP_THREAD, 0)
    end
end

function S.change_size(change)
    local target = RT.target
    if target == nil then
        require_current("change_size")
    end
    if type(change) == "number" then
        if change ~= change then change = 0 end
    else
        change = to_number(change)
    end
    set_target_size(target, target.size + change)
end

function S.set_size(size)
    local _, target = require_current("set_size")
    set_target_size(target, size)
end

local function clamp_effect(effect, value)
    if effect == "ghost" then
        return clamp(value, 0, 100)
    elseif effect == "brightness" then
        return clamp(value, -100, 100)
    end
    return value
end

function S.change_effect(effect, change)
    local target = RT.target
    if target == nil then
        require_current("change_effect")
    end
    if effect ~= "brightness" and effect ~= "ghost" then
        effect = to_string(effect):lower()
        if not CONST.EFFECT_NAMES[effect] then
            return
        end
    end
    local delta
    if type(change) == "number" then
        if change ~= change then change = 0 end
        delta = change
    else
        delta = to_number(change)
    end
    local effects = target.effects
    local value = effects[effect] + delta
    if effect == "brightness" then
        if value < -100 then
            value = -100
        elseif value > 100 then
            value = 100
        end
    elseif effect == "ghost" then
        if value < 0 then
            value = 0
        elseif value > 100 then
            value = 100
        end
    end
    effects[effect] = value
    touch_visual(target)
end

function S.set_effect(effect, value)
    local target = RT.target
    if target == nil then
        require_current("set_effect")
    end
    if effect ~= "brightness" and effect ~= "ghost" then
        effect = to_string(effect):lower()
        if not CONST.EFFECT_NAMES[effect] then
            return
        end
    end
    local number = tonumber(value)
    if number == nil then
        number = to_number(value)
    elseif number ~= number then
        number = 0
    end
    if effect == "brightness" then
        if number < -100 then
            number = -100
        elseif number > 100 then
            number = 100
        end
    elseif effect == "ghost" then
        if number < 0 then
            number = 0
        elseif number > 100 then
            number = 100
        end
    end
    target.effects[effect] = number
    touch_visual(target)
end

function S.clear_graphic_effects()
    local _, target = require_current("clear_graphic_effects")
    clear_target_effects(target)
end

local function ordered_originals(runtime)
    local originals = {}
    for i = 1, #runtime.originals do
        originals[#originals + 1] = runtime.originals[i]
    end
    table.sort(originals, function(a, b)
        if a.layer_order == b.layer_order then
            return a.index < b.index
        end
        return a.layer_order < b.layer_order
    end)
    return originals
end

function S.go_to_front_back(front_back)
    local target = RT.target
    if target == nil then
        require_current("go_to_front_back")
    end
    if target.is_stage or target.is_clone then
        return
    end
    local runtime = target.__runtime
    local originals = runtime.originals
    local count = #originals
    if front_back == "front" then
        local highest = originals[1].layer_order
        for i = 2, count do
            local order = originals[i].layer_order
            if order > highest then
                highest = order
            end
        end
        target.layer_order = highest + 1
    else
        local lowest = originals[1].layer_order
        for i = 2, count do
            local order = originals[i].layer_order
            if order < lowest then
                lowest = order
            end
        end
        target.layer_order = lowest - 1
    end
    runtime.originals_sorted = nil
    runtime.scene_version = runtime.scene_version + 1
end

function S.go_forward_backward(direction, layers)
    local target = RT.target
    if target == nil then
        require_current("go_forward_backward")
    end
    if target.is_stage or target.is_clone then
        return
    end
    local runtime = target.__runtime
    local originals = ordered_originals(runtime)
    local index = nil
    for i = 1, #originals do
        if originals[i] == target then
            index = i
            break
        end
    end
    if index == nil then
        return
    end
    local delta
    if layers == nil then
        delta = math.floor(to_number(direction))
    else
        delta = math.floor(to_number(layers))
        if direction ~= "forward" then
            delta = -delta
        end
    end
    table.remove(originals, index)
    local new_index = index + delta
    if new_index < 1 then
        new_index = 1
    elseif new_index > #originals + 1 then
        new_index = #originals + 1
    end
    table.insert(originals, new_index, target)
    for i = 1, #originals do
        originals[i].layer_order = i
    end
    runtime.originals_sorted = nil
    runtime.scene_version = runtime.scene_version + 1
end

function S.costume_number()
    local _, target = require_current("costume_number")
    return target.current_costume + 1
end

function S.costume_name()
    local _, target = require_current("costume_name")
    return costume_name(target)
end

function S.backdrop_number()
    local _, target = require_current("backdrop_number")
    return target.__runtime.stage.current_costume + 1
end

function S.backdrop_name()
    local _, target = require_current("backdrop_name")
    return costume_name(target.__runtime.stage)
end

function S.size()
    local _, target = require_current("size")
    return round_half_up(target.size)
end

return {
    say = S.say,
    say_for = S.say_for,
    think = S.think,
    think_for = S.think_for,
    show = S.show,
    hide = S.hide,
    costume_index_by_name = costume_index_by_name,
    looks_set_costume = looks_set_costume,
    switch_costume_to = S.switch_costume_to,
    next_costume = S.next_costume,
    set_backdrop = set_backdrop,
    start_backdrop_hats = start_backdrop_hats,
    switch_backdrop_to = S.switch_backdrop_to,
    switch_backdrop_to_and_wait = S.switch_backdrop_to_and_wait,
    next_backdrop = S.next_backdrop,
    change_size = S.change_size,
    set_size = S.set_size,
    clamp_effect = clamp_effect,
    change_effect = S.change_effect,
    set_effect = S.set_effect,
    clear_graphic_effects = S.clear_graphic_effects,
    ordered_originals = ordered_originals,
    go_to_front_back = S.go_to_front_back,
    go_forward_backward = S.go_forward_backward,
    costume_number = S.costume_number,
    costume_name = S.costume_name,
    backdrop_number = S.backdrop_number,
    backdrop_name = S.backdrop_name,
    size = S.size,
}
