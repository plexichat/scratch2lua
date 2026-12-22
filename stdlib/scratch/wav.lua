-- scratch.wav -- RIFF/WAVE header probing.

local bytes = require("scratch.bytes")

local wav = {}

function wav.info(data)
  if #data < 12 or data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WAVE" then
    return nil, "not a RIFF/WAVE file"
  end
  local pos = 13
  local format
  local data_size
  while pos + 7 <= #data do
    local kind = data:sub(pos, pos + 3)
    local size = bytes.le32(data, pos + 4)
    local start = pos + 8
    if size == nil or start + size - 1 > #data then
      return nil, "truncated WAV " .. kind .. " chunk"
    end
    if kind == "fmt " then
      if size < 16 then
        return nil, "WAV fmt chunk is too short"
      end
      local audio_format = bytes.le16(data, start)
      local channels = bytes.le16(data, start + 2)
      local rate = bytes.le32(data, start + 4)
      local byte_rate = bytes.le32(data, start + 8)
      local block_align = bytes.le16(data, start + 12)
      local bits = bytes.le16(data, start + 14)
      format = {
        format = audio_format,
        channels = channels,
        rate = rate,
        byte_rate = byte_rate,
        block_align = block_align,
        bits = bits,
      }
    elseif kind == "data" then
      data_size = size
      if data_size > #data - start + 1 then
        data_size = #data - start + 1
      end
    end
    pos = start + size + (size % 2)
    if format and data_size then
      break
    end
  end
  if not format then
    return nil, "WAV is missing its fmt chunk"
  end
  if data_size == nil then
    return nil, "WAV is missing its data chunk"
  end
  local channels = format.channels
  local rate = format.rate
  local bits = format.bits
  if not channels or channels < 1 or not rate or rate < 1 or not bits
      or bits < 1 then
    return nil, "WAV has invalid format fields"
  end
  local frame_bytes = format.block_align
  if not frame_bytes or frame_bytes < 1 then
    frame_bytes = channels * math.floor((bits + 7) / 8)
  end
  local samples = math.floor(data_size / frame_bytes)
  return {
    rate = rate,
    channels = channels,
    bits = bits,
    samples = samples,
    duration = samples / rate,
    format = format.format,
    bytes = data_size,
    block_align = frame_bytes,
  }
end

return wav
