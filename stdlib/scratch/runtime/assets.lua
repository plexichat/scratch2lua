-- assets -- Asset probing (S.assets).
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S

local values = require("scratch.runtime.values")
local to_string = values.to_string

local tonumber = tonumber

-- ---------------------------------------------------------------------------
-- Asset probing
-- ---------------------------------------------------------------------------

local assets = {}
local bin = {}

function bin.read(path)
    local file = io.open(path, "rb")
    if file == nil then
        return nil
    end
    local contents = file:read("*a")
    file:close()
    return contents
end

function assets.exists(path)
    local file = io.open(path, "rb")
    if file == nil then
        return false
    end
    file:close()
    return true
end

function assets.read(path)
    return bin.read(path)
end

function bin.u16le(data, position)
    local a, b = data:byte(position, position + 1)
    if a == nil or b == nil then return nil end
    return a + b * 256
end

function bin.u32le(data, position)
    local a, b, c, d = data:byte(position, position + 3)
    if a == nil then return nil end
    return a + b * 256 + c * 65536 + d * 16777216
end

function bin.u32be(data, position)
    local a, b, c, d = data:byte(position, position + 3)
    if a == nil then return nil end
    return a * 16777216 + b * 65536 + c * 256 + d
end

function assets.png_size(path)
    local data = bin.read(path)
    if data == nil or #data < 24 then
        return nil
    end
    if data:sub(1, 8) ~= "\137PNG\r\n\26\n" then
        return nil
    end
    return bin.u32be(data, 17), bin.u32be(data, 21)
end

function assets.svg_size(path)
    local data = bin.read(path)
    if data == nil then
        return nil
    end
    local width = data:match('width%s*=%s*"([%d%.]+)')
    local height = data:match('height%s*=%s*"([%d%.]+)')
    if width ~= nil and height ~= nil then
        return tonumber(width), tonumber(height)
    end
    local view_box = data:match('viewBox%s*=%s*"([^"]+)"')
    if view_box ~= nil then
        local _, _, w, h = view_box:match("([%-%d%.]+)%s+([%-%d%.]+)%s+([%-%d%.]+)%s+([%-%d%.]+)")
        return tonumber(w), tonumber(h)
    end
    return nil
end

function assets.wav_info(path)
    local data = bin.read(path)
    if data == nil or #data < 12 then
        return nil
    end
    if data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WAVE" then
        return nil
    end
    local position = 13
    local channels, rate, bits, sample_count = 1, 44100, 16, 0
    while position + 7 <= #data do
        local chunk = data:sub(position, position + 3)
        local size = bin.u32le(data, position + 4)
        if chunk == "fmt " then
            channels = bin.u16le(data, position + 10) or channels
            rate = bin.u32le(data, position + 12) or rate
            bits = bin.u16le(data, position + 22) or bits
        elseif chunk == "data" then
            if channels * bits > 0 then
                sample_count = size / (channels * bits / 8)
            end
        end
        position = position + 8 + size + (size % 2)
    end
    return {
        channels = channels,
        rate = rate,
        bits = bits,
        samples = sample_count,
        duration = rate > 0 and sample_count / rate or 0,
    }
end

function assets.probe(path)
    local lowered = to_string(path):lower()
    if lowered:sub(-4) == ".png" then
        local width, height = assets.png_size(path)
        if width == nil then return nil end
        return { kind = "png", width = width, height = height }
    elseif lowered:sub(-4) == ".svg" then
        local width, height = assets.svg_size(path)
        if width == nil then return nil end
        return { kind = "svg", width = width, height = height }
    elseif lowered:sub(-4) == ".wav" then
        local info = assets.wav_info(path)
        if info == nil then return nil end
        info.kind = "wav"
        return info
    end
    return nil
end

function assets.sample(path, x, y)
    return nil, "unsupported"
end

S.assets = assets

return {
    assets = assets,
    bin = bin,
}
