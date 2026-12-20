-- Shared helpers for the Lua stdlib tests.
local scratch = require("scratch")

local H = { scratch = scratch }

function H.costume(name, width, height)
    local costume = {
        name = name or "costume",
        asset = "",
        resolution = 1,
    }
    if width ~= nil then
        costume.w = width
        costume.h = height
        costume.cx = width / 2
        costume.cy = height / 2
    end
    return costume
end

function H.sprite(spec)
    spec = spec or {}
    local sprite = {
        name = "Sprite1",
        x = 0,
        y = 0,
        direction = 90,
        size = 100,
        visible = true,
        draggable = false,
        rotation_style = "all around",
        layer_order = 1,
        current_costume = 0,
        volume = 100,
        costumes = { H.costume("costume1", 100, 100) },
        sounds = {},
        variables = {},
        lists = {},
        procedures = {},
        scripts = {},
    }
    for key, value in pairs(spec) do
        sprite[key] = value
    end
    return sprite
end

function H.project(spec)
    spec = spec or {}
    local stage = spec.stage or {}
    if stage.costumes == nil then
        stage.costumes = { H.costume("backdrop1", 480, 360) }
    end
    if stage.sounds == nil then stage.sounds = {} end
    if stage.variables == nil then stage.variables = {} end
    if stage.lists == nil then stage.lists = {} end
    if stage.scripts == nil then stage.scripts = {} end
    if stage.procedures == nil then stage.procedures = {} end
    spec.stage = stage
    spec.sprites = spec.sprites or {}
    return scratch.project(spec)
end

function H.check(condition, message)
    if not condition then
        error(message or "check failed", 2)
    end
end

function H.eq(actual, expected, message)
    if actual ~= expected then
        error((message or "values differ") .. ": expected " .. tostring(expected) ..
            ", got " .. tostring(actual), 2)
    end
end

function H.near(actual, expected, tolerance, message)
    tolerance = tolerance or 1e-9
    if type(actual) ~= "number" or math.abs(actual - expected) > tolerance then
        error((message or "numbers differ") .. ": expected " .. tostring(expected) ..
            ", got " .. tostring(actual), 2)
    end
end

function H.fail(message)
    error(message, 2)
end

function H.step(project, count)
    count = count or 1
    local snapshot
    for _ = 1, count do
        snapshot = scratch.step(project)
    end
    return snapshot
end

function H.snap(project)
    return scratch.trace(project)
end

function H.target(snapshot, name, clone)
    for i = 1, #snapshot.targets do
        local target = snapshot.targets[i]
        if target.name == name and (clone == nil or target.clone == clone) then
            return target
        end
    end
    error("target not found: " .. tostring(name), 2)
end

function H.stage(snapshot)
    return snapshot.targets[1]
end

function H.run(project, frames, options)
    options = options or {}
    options.frames = frames
    scratch.run(project, options)
    return scratch.trace(project)
end

return H
