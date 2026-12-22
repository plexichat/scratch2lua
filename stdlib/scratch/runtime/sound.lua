-- sound -- Sound blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST

local values = require("scratch.runtime.values")
local clamp = values.clamp
local to_number = values.to_number
local to_string = values.to_string
local wrap_clamp = values.wrap_clamp

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current
local wait_seconds = threads.wait_seconds

local type = type
local tonumber = tonumber

-- ---------------------------------------------------------------------------
-- Sound
-- ---------------------------------------------------------------------------

local function sound_index(target, requested)
    local count = #target.sounds
    if count == 0 then
        return nil
    end
    local name = to_string(requested)
    for i = 1, count do
        if target.sounds[i].name == name then
            return i
        end
    end
    local leading = name:match("^%s*([-+]?%d+)")
    if leading ~= nil then
        local number = tonumber(leading)
        if number ~= nil then
            return wrap_clamp(number - 1, 0, count - 1) + 1
        end
    end
    return nil
end

local function play_audio(target, index, loops)
    if index == nil then
        return
    end
    local sound = target.sounds[index]
    if sound == nil or sound.asset == nil or sound.asset == "" then
        return
    end
    if type(S.audio_backend) == "function" then
        S.audio_backend(sound.asset, loops)
    end
end

function S.play_sound(name)
    local _, target = require_current("play_sound")
    play_audio(target, sound_index(target, name), true)
end

function S.play_sound_until_done(name)
    local _, target = require_current("play_sound_until_done")
    local index = sound_index(target, name)
    if index == nil then
        return
    end
    local sound = target.sounds[index]
    local duration = 0
    if sound.samples ~= nil and sound.rate ~= nil and sound.rate > 0 then
        duration = sound.samples / sound.rate
    end
    play_audio(target, index, false)
    wait_seconds(duration, "play_sound_until_done")
end

function S.stop_all_sounds()
    require_current("stop_all_sounds")
end

function S.set_volume(volume)
    local _, target = require_current("set_volume")
    target.volume = clamp(to_number(volume), 0, 100)
end

function S.change_volume(change)
    local _, target = require_current("change_volume")
    target.volume = clamp(target.volume + to_number(change), 0, 100)
end

function S.volume()
    local _, target = require_current("volume")
    return target.volume
end

function S.set_sound_effect(effect, value)
    local _, target = require_current("set_sound_effect")
    effect = to_string(effect):lower()
    if not CONST.SOUND_EFFECT_NAMES[effect] then
        return
    end
    local limits = effect == "pitch" and { -360, 360 } or { -100, 100 }
    target.sound_effects[effect] = clamp(to_number(value), limits[1], limits[2])
end

function S.change_sound_effect(effect, value)
    local _, target = require_current("change_sound_effect")
    effect = to_string(effect):lower()
    if not CONST.SOUND_EFFECT_NAMES[effect] then
        return
    end
    local limits = effect == "pitch" and { -360, 360 } or { -100, 100 }
    target.sound_effects[effect] = clamp(target.sound_effects[effect] +
        to_number(value), limits[1], limits[2])
end

function S.clear_sound_effects()
    local _, target = require_current("clear_sound_effects")
    for name in pairs(target.sound_effects) do
        target.sound_effects[name] = 0
    end
end

return {
    sound_index = sound_index,
    play_audio = play_audio,
    play_sound = S.play_sound,
    play_sound_until_done = S.play_sound_until_done,
    stop_all_sounds = S.stop_all_sounds,
    set_volume = S.set_volume,
    change_volume = S.change_volume,
    volume = S.volume,
    set_sound_effect = S.set_sound_effect,
    change_sound_effect = S.change_sound_effect,
    clear_sound_effects = S.clear_sound_effects,
}
