-- scratch.png -- PNG chunk parsing, scanline unfiltering and pixel decoding.
--
-- No bitwise operators, string.pack, utf8, goto or third-party modules are
-- used.  Pixel data is packed as one integer per pixel, 0xRRGGBBAA:
--
--   packed = r * 16777216 + g * 65536 + b * 256 + a

local bytes = require("scratch.bytes")
local inflate = require("scratch.inflate")
local state = require("scratch.runtime.state")
local decode_slice = state.decode_slice
local os_clock = state.os_clock

local sbyte = string.byte
local floor = math.floor

local png = {}

local POW2 = {
  1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
  32768, 65536,
}

local PNG_SIGNATURE = "\137PNG\r\n\26\n"

local function pack(r, g, b, a)
  return r * 16777216 + g * 65536 + b * 256 + (a or 255)
end

local function png_chunks(data)
  if type(data) ~= "string" or #data < 8 then
    return nil, "not a PNG (file too short)"
  end
  if data:sub(1, 8) ~= PNG_SIGNATURE then
    return nil, "not a PNG (bad signature)"
  end
  local chunks = {}
  local pos = 9
  while true do
    if pos + 7 > #data then
      return nil, "truncated PNG chunk header"
    end
    local length = bytes.be32(data, pos)
    local kind = data:sub(pos + 4, pos + 7)
    if kind == "" then
      return nil, "invalid PNG chunk name"
    end
    local start = pos + 8
    local finish = start + length - 1
    if finish > #data then
      return nil, "truncated PNG " .. kind .. " chunk"
    end
    chunks[#chunks + 1] = {
      kind = kind,
      data = data:sub(start, finish),
    }
    pos = finish + 5
    if kind == "IEND" then
      return chunks
    end
  end
end

local function valid_depth(color_type, bit_depth)
  if color_type == 0 then
    return bit_depth == 1 or bit_depth == 2 or bit_depth == 4
        or bit_depth == 8 or bit_depth == 16
  elseif color_type == 2 then
    return bit_depth == 8 or bit_depth == 16
  elseif color_type == 3 then
    return bit_depth == 1 or bit_depth == 2 or bit_depth == 4
        or bit_depth == 8
  elseif color_type == 4 then
    return bit_depth == 8 or bit_depth == 16
  elseif color_type == 6 then
    return bit_depth == 8 or bit_depth == 16
  end
  return false
end

local COLOR_CHANNELS = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

local function parse_ihdr(header)
  if #header ~= 13 then
    return nil, "invalid IHDR length"
  end
  local width = bytes.be32(header, 1)
  local height = bytes.be32(header, 5)
  local bit_depth = header:byte(9)
  local color_type = header:byte(10)
  local compression = header:byte(11)
  local filter = header:byte(12)
  local interlace = header:byte(13)
  if width == 0 or height == 0 then
    return nil, "invalid PNG dimensions"
  end
  if not valid_depth(color_type, bit_depth) then
    return nil, "unsupported PNG colour type/bit depth combination"
  end
  if compression ~= 0 then
    return nil, "unsupported PNG compression method"
  end
  if filter ~= 0 then
    return nil, "unsupported PNG filter method"
  end
  if interlace ~= 0 then
    return nil, "interlaced PNG (Adam7) is not supported"
  end
  return {
    w = width,
    h = height,
    bit_depth = bit_depth,
    color_type = color_type,
    compression = compression,
    filter = filter,
    interlace = interlace,
  }
end

local function png_header_and_chunks(data)
  local chunks, chunk_error = png_chunks(data)
  if not chunks then
    return nil, chunk_error
  end
  local ihdr
  local palette
  local transparency
  local idat = {}
  for _, chunk in ipairs(chunks) do
    if chunk.kind == "IHDR" then
      if ihdr then
        return nil, "duplicate IHDR chunk"
      end
      local parsed, header_error = parse_ihdr(chunk.data)
      if not parsed then
        return nil, header_error
      end
      ihdr = parsed
    elseif chunk.kind == "PLTE" then
      palette = chunk.data
    elseif chunk.kind == "tRNS" then
      transparency = chunk.data
    elseif chunk.kind == "IDAT" then
      idat[#idat + 1] = chunk.data
    elseif chunk.kind == "IEND" then
      break
    end
  end
  if not ihdr then
    return nil, "missing IHDR chunk"
  end
  if #idat == 0 then
    return nil, "missing IDAT chunk"
  end
  if ihdr.color_type == 3 and not palette then
    return nil, "indexed PNG is missing its palette"
  end
  return ihdr, table.concat(idat), palette, transparency
end

function png.info_bytes(data)
  local header, err = png_header_and_chunks(data)
  if not header then
    return nil, err
  end
  return {
    w = header.w,
    h = header.h,
    bit_depth = header.bit_depth,
    color_type = header.color_type,
    compression = header.compression,
    filter = header.filter,
    interlace = header.interlace,
  }
end

local function unfilter(raw, height, row_bytes, bpp)
  local rows = {}
  local offset = 1
  local previous = {}
  for _ = 1, row_bytes do
    previous[#previous + 1] = 0
  end
  local started = os_clock()
  for y = 1, height do
    local filter = sbyte(raw, offset)
    if filter == nil then
      return nil, "truncated PNG image data"
    end
    offset = offset + 1
    if offset + row_bytes - 1 > #raw then
      return nil, "truncated PNG scanline"
    end
    local row = { sbyte(raw, offset, offset + row_bytes - 1) }
    offset = offset + row_bytes
    if filter == 0 then
      -- none
    elseif filter == 1 then
      for i = 1, row_bytes do
        local left = 0
        if i > bpp then
          left = row[i - bpp]
        end
        local value = row[i] + left
        if value >= 256 then
          value = value - 256
        end
        row[i] = value
      end
    elseif filter == 2 then
      local prev = previous
      for i = 1, row_bytes do
        local value = row[i] + prev[i]
        if value >= 256 then
          value = value - 256
        end
        row[i] = value
      end
    elseif filter == 3 then
      local prev = previous
      for i = 1, row_bytes do
        local left = 0
        if i > bpp then
          left = row[i - bpp]
        end
        local value = row[i] + floor((left + prev[i]) / 2)
        if value >= 256 then
          value = value - 256
        end
        row[i] = value
      end
    elseif filter == 4 then
      local prev = previous
      for i = 1, row_bytes do
        local left = 0
        local upper_left = 0
        if i > bpp then
          left = row[i - bpp]
          upper_left = prev[i - bpp]
        end
        local up = prev[i]
        local p = left + up - upper_left
        local pa = p - left
        if pa < 0 then
          pa = -pa
        end
        local pb = p - up
        if pb < 0 then
          pb = -pb
        end
        local pc = p - upper_left
        if pc < 0 then
          pc = -pc
        end
        local predictor
        if pa <= pb and pa <= pc then
          predictor = left
        elseif pb <= pc then
          predictor = up
        else
          predictor = upper_left
        end
        local value = row[i] + predictor
        if value >= 256 then
          value = value - 256
        end
        row[i] = value
      end
    else
      return nil, "invalid PNG filter type " .. tostring(filter)
    end
    rows[y] = row
    previous = row
    if y % 8 == 0 then
      started = decode_slice(started)
    end
  end
  return rows
end

-- Read one sample (0-based index) from a scanline at the given bit depth.
local function row_sample(row, index, bit_depth)
  if bit_depth == 8 then
    return row[index + 1] or 0
  elseif bit_depth == 16 then
    local high = row[2 * index + 1] or 0
    local low = row[2 * index + 2] or 0
    return high * 256 + low
  end
  local bit_position = index * bit_depth
  local byte = row[math.floor(bit_position / 8) + 1] or 0
  local shift = 8 - bit_depth - (bit_position % 8)
  return math.floor(byte / POW2[shift + 1]) % POW2[bit_depth + 1]
end

local function scale_sample(value, bit_depth)
  if bit_depth == 8 then
    return value
  elseif bit_depth == 16 then
    return math.floor(value / 257 + 0.5)
  end
  local maximum = POW2[bit_depth + 1] - 1
  return math.floor(value * 255 / maximum + 0.5)
end

function png.decode_bytes(data)
  local header, idat, palette, transparency = png_header_and_chunks(data)
  if not header then
    return nil, idat
  end

  local raw, inflate_error = inflate.zlib(idat)
  if not raw then
    return nil, "PNG " .. tostring(inflate_error)
  end

  local channels = COLOR_CHANNELS[header.color_type]
  local bits_per_pixel = channels * header.bit_depth
  local row_bytes = math.floor((header.w * bits_per_pixel + 7) / 8)
  local bpp = math.floor((bits_per_pixel + 7) / 8)
  if bpp < 1 then
    bpp = 1
  end
  local needed = header.h * (row_bytes + 1)
  if #raw < needed then
    return nil, "PNG image data is short (" .. #raw .. " < " .. needed .. ")"
  end

  local rows, filter_error = unfilter(raw, header.h, row_bytes, bpp)
  if not rows then
    return nil, filter_error
  end

  local palette_entries = {}
  if header.color_type == 3 then
    if #palette % 3 ~= 0 then
      return nil, "PNG palette length is not a multiple of 3"
    end
    for i = 1, #palette, 3 do
      palette_entries[#palette_entries + 1] = {
        palette:byte(i), palette:byte(i + 1), palette:byte(i + 2),
      }
    end
    if #palette_entries > 256 then
      return nil, "PNG palette has too many entries"
    end
  end

  local palette_alpha = {}
  local transparent_gray
  local transparent_red
  local transparent_green
  local transparent_blue
  if transparency then
    if header.color_type == 3 then
      for i = 1, #transparency do
        palette_alpha[i - 1] = transparency:byte(i)
      end
    elseif header.color_type == 0 and #transparency >= 2 then
      transparent_gray = bytes.be16(transparency, 1)
    elseif header.color_type == 2 and #transparency >= 6 then
      transparent_red = bytes.be16(transparency, 1)
      transparent_green = bytes.be16(transparency, 3)
      transparent_blue = bytes.be16(transparency, 5)
    end
  end

  local width = header.w
  local height = header.h
  local bit_depth = header.bit_depth
  local color_type = header.color_type
  local pixels = {}
  local out_index = 0
  local started = os_clock()
  if bit_depth == 8 then
    if color_type == 6 then
      for y = 1, height do
        local row = rows[y]
        for x = 0, width - 1 do
          local i = x * 4
          local r = row[i + 1]
          local g = row[i + 2]
          local b = row[i + 3]
          local a = row[i + 4]
          out_index = out_index + 1
          pixels[out_index] = r * 16777216 + g * 65536 + b * 256 + a
        end
        if y % 8 == 0 then
          started = decode_slice(started)
        end
      end
      return { w = width, h = height, pixels = pixels,
               bit_depth = bit_depth, color_type = color_type }
    elseif color_type == 2 then
      for y = 1, height do
        local row = rows[y]
        for x = 0, width - 1 do
          local i = x * 3
          local red = row[i + 1]
          local green = row[i + 2]
          local blue = row[i + 3]
          local a = 255
          if transparent_red ~= nil and red == transparent_red
              and green == transparent_green and blue == transparent_blue then
            a = 0
          end
          out_index = out_index + 1
          pixels[out_index] = red * 16777216 + green * 65536 + blue * 256 + a
        end
        if y % 8 == 0 then
          started = decode_slice(started)
        end
      end
      return { w = width, h = height, pixels = pixels,
               bit_depth = bit_depth, color_type = color_type }
    elseif color_type == 3 then
      for y = 1, height do
        local row = rows[y]
        for x = 0, width - 1 do
          local index = row[x + 1] or 0
          local entry = palette_entries[index + 1]
          if not entry then
            return nil, "PNG palette index " .. tostring(index) .. " out of range"
          end
          local a = palette_alpha[index]
          if a == nil then
            a = 255
          end
          out_index = out_index + 1
          pixels[out_index] = entry[1] * 16777216 + entry[2] * 65536 +
              entry[3] * 256 + a
        end
        if y % 8 == 0 then
          started = decode_slice(started)
        end
      end
      return { w = width, h = height, pixels = pixels,
               bit_depth = bit_depth, color_type = color_type }
    elseif color_type == 0 then
      for y = 1, height do
        local row = rows[y]
        for x = 0, width - 1 do
          local value = row[x + 1] or 0
          local a = 255
          if transparent_gray ~= nil and value == transparent_gray then
            a = 0
          end
          out_index = out_index + 1
          pixels[out_index] = value * 16777216 + value * 65536 + value * 256 + a
        end
        if y % 8 == 0 then
          started = decode_slice(started)
        end
      end
      return { w = width, h = height, pixels = pixels,
               bit_depth = bit_depth, color_type = color_type }
    elseif color_type == 4 then
      for y = 1, height do
        local row = rows[y]
        for x = 0, width - 1 do
          local i = x * 2
          local gray = row[i + 1]
          local a = row[i + 2]
          out_index = out_index + 1
          pixels[out_index] = gray * 16777216 + gray * 65536 + gray * 256 + a
        end
        if y % 8 == 0 then
          started = decode_slice(started)
        end
      end
      return { w = width, h = height, pixels = pixels,
               bit_depth = bit_depth, color_type = color_type }
    end
  end
  for y = 1, height do
    local row = rows[y]
    for x = 0, width - 1 do
      local r, g, b, a
      if color_type == 0 then
        local value = row_sample(row, x, bit_depth)
        local gray = scale_sample(value, bit_depth)
        r, g, b, a = gray, gray, gray, 255
        if transparent_gray ~= nil and value == transparent_gray then
          a = 0
        end
      elseif color_type == 2 then
        local red = row_sample(row, x * 3, bit_depth)
        local green = row_sample(row, x * 3 + 1, bit_depth)
        local blue = row_sample(row, x * 3 + 2, bit_depth)
        r = scale_sample(red, bit_depth)
        g = scale_sample(green, bit_depth)
        b = scale_sample(blue, bit_depth)
        a = 255
        if transparent_red ~= nil and red == transparent_red
            and green == transparent_green and blue == transparent_blue then
          a = 0
        end
      elseif color_type == 3 then
        local index = row_sample(row, x, bit_depth)
        local entry = palette_entries[index + 1]
        if not entry then
          return nil, "PNG palette index " .. tostring(index) .. " out of range"
        end
        r, g, b = entry[1], entry[2], entry[3]
        a = palette_alpha[index]
        if a == nil then
          a = 255
        end
      elseif color_type == 4 then
        local gray = scale_sample(row_sample(row, x * 2, bit_depth), bit_depth)
        a = scale_sample(row_sample(row, x * 2 + 1, bit_depth), bit_depth)
        r, g, b = gray, gray, gray
      else -- color_type == 6
        r = scale_sample(row_sample(row, x * 4, bit_depth), bit_depth)
        g = scale_sample(row_sample(row, x * 4 + 1, bit_depth), bit_depth)
        b = scale_sample(row_sample(row, x * 4 + 2, bit_depth), bit_depth)
        a = scale_sample(row_sample(row, x * 4 + 3, bit_depth), bit_depth)
      end
      out_index = out_index + 1
      pixels[out_index] = pack(r, g, b, a)
    end
    if y % 8 == 0 then
      started = decode_slice(started)
    end
  end

  return {
    w = width,
    h = height,
    pixels = pixels,
    bit_depth = bit_depth,
    color_type = color_type,
  }
end

return png
