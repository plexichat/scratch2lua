-- scratch.assets -- asset lookup, PNG/SVG/WAV probing and a pure-Lua PNG
-- decoder (zlib inflate + PNG scanline filters) for stock Lua 5.4.
--
-- All loaders return either a value or nil plus a short error string; they do
-- not raise for malformed files.  Paths are resolved against the current asset
-- directory ("./assets" by default).  Pixel data is packed as one integer per
-- pixel, 0xRRGGBBAA without bitwise operators:
--
--   packed = r * 16777216 + g * 65536 + b * 256 + a
--
-- No bitwise operators, string.pack, utf8, goto or third-party modules are
-- used.

local assets = {}

local current_dir = "assets"

local POW2 = {
  1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
  32768, 65536,
}

local unpack = table.unpack

-- Paths and files ------------------------------------------------------------

function assets.dir(path)
  if path == nil then
    return current_dir
  end
  path = tostring(path)
  if path == "" then
    path = "."
  end
  current_dir = path
  return current_dir
end

local function is_absolute(name)
  if name:sub(1, 1) == "/" or name:sub(1, 1) == "\\" then
    return true
  end
  if name:match("^%a:[/\\]") then
    return true
  end
  return false
end

local function asset_path(name)
  name = tostring(name)
  if is_absolute(name) then
    return name
  end
  local dir = current_dir
  if dir == "" or dir == "." then
    return name
  end
  local last = dir:sub(-1)
  if last == "/" or last == "\\" then
    return dir .. name
  end
  return dir .. "/" .. name
end

function assets.path(name)
  return asset_path(name)
end

-- Read an asset as a binary string.  Returns nil, error when it is missing or
-- unreadable.
function assets.read(name)
  local path = asset_path(name)
  local file, open_error = io.open(path, "rb")
  if not file then
    return nil, "assets: cannot open '" .. path .. "'"
        .. (open_error and (" (" .. tostring(open_error) .. ")") or "")
  end
  local data = file:read("*a")
  file:close()
  if data == nil then
    return nil, "assets: cannot read '" .. path .. "'"
  end
  return data
end

function assets.exists(name)
  local path = asset_path(name)
  local file = io.open(path, "rb")
  if not file then
    return false
  end
  file:close()
  return true
end

-- Big- and little-endian scalar readers over byte strings. --------------------

local function be16(s, i)
  local a, b = s:byte(i, i + 1)
  if not a or not b then
    return nil
  end
  return a * 256 + b
end

local function be32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not a or not b or not c or not d then
    return nil
  end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function le16(s, i)
  local a, b = s:byte(i, i + 1)
  if not a or not b then
    return nil
  end
  return a + b * 256
end

local function le32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  if not a or not b or not c or not d then
    return nil
  end
  return a + b * 256 + c * 65536 + d * 16777216
end

-- Pixels ---------------------------------------------------------------------

function assets.pack(r, g, b, a)
  return r * 16777216 + g * 65536 + b * 256 + (a or 255)
end

function assets.unpack(pixel)
  local r = math.floor(pixel / 16777216) % 256
  local g = math.floor(pixel / 65536) % 256
  local b = math.floor(pixel / 256) % 256
  local a = pixel % 256
  return r, g, b, a
end

-- zlib / DEFLATE -------------------------------------------------------------

local BitReader = {}
BitReader.__index = BitReader

local function new_bit_reader(data, pos)
  return setmetatable({ data = data, pos = pos or 1, byte = 0, bitpos = 8 },
                      BitReader)
end

function BitReader:read_bit()
  if self.bitpos > 7 then
    if self.pos > #self.data then
      error("unexpected end of zlib stream", 0)
    end
    self.byte = self.data:byte(self.pos)
    self.pos = self.pos + 1
    self.bitpos = 0
  end
  local bit = math.floor(self.byte / POW2[self.bitpos + 1]) % 2
  self.bitpos = self.bitpos + 1
  return bit
end

function BitReader:read_bits(count)
  local value = 0
  local place = 1
  for _ = 1, count do
    value = value + self:read_bit() * place
    place = place * 2
  end
  return value
end

function BitReader:align()
  self.bitpos = 8
end

function BitReader:read_byte()
  if self.bitpos ~= 8 then
    self:align()
  end
  if self.pos > #self.data then
    error("unexpected end of zlib stream", 0)
  end
  local byte = self.data:byte(self.pos)
  self.pos = self.pos + 1
  return byte
end

function BitReader:read_bytes(count)
  self:align()
  if self.pos + count - 1 > #self.data then
    error("unexpected end of zlib stream", 0)
  end
  local chunk = self.data:sub(self.pos, self.pos + count - 1)
  self.pos = self.pos + count
  return chunk
end

-- Build a canonical Huffman decoding tree from an array of code lengths.
-- lengths[i] is the length for symbol i-1; 0 means unused.
local function build_huffman(lengths)
  local counts = {}
  for i = 0, 15 do
    counts[i] = 0
  end
  for i = 1, #lengths do
    local len = lengths[i]
    if len < 0 or len > 15 then
      error("invalid huffman code length", 0)
    end
    counts[len] = counts[len] + 1
  end
  counts[0] = 0
  local next_code = {}
  local code = 0
  for bits = 1, 15 do
    code = (code + counts[bits - 1]) * 2
    next_code[bits] = code
  end
  local root = {}
  for i = 1, #lengths do
    local len = lengths[i]
    if len > 0 then
      local value = next_code[len]
      next_code[len] = value + 1
      if value >= POW2[len + 1] then
        error("over-subscribed huffman tree", 0)
      end
      local node = root
      for bit_index = len - 1, 0, -1 do
        local bit = math.floor(value / POW2[bit_index + 1]) % 2
        local child = node[bit]
        if not child then
          child = {}
          node[bit] = child
        end
        node = child
      end
      if node.symbol ~= nil then
        error("duplicate huffman code", 0)
      end
      node.symbol = i - 1
    end
  end
  return root
end

local function decode_symbol(reader, tree)
  local node = tree
  for _ = 1, 15 do
    local bit = reader:read_bit()
    node = node[bit]
    if not node then
      error("invalid huffman code", 0)
    end
    if node.symbol ~= nil then
      return node.symbol
    end
  end
  error("huffman code too long", 0)
end

local LENGTH_BASE = {
  3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51,
  59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
}
local LENGTH_EXTRA = {
  0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4,
  4, 5, 5, 5, 5, 0,
}
local DIST_BASE = {
  1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385,
  513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
}
local DIST_EXTRA = {
  0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9,
  10, 10, 11, 11, 12, 12, 13, 13,
}

local fixed_literal_lengths = {}
for i = 1, 288 do
  local symbol = i - 1
  if symbol <= 143 then
    fixed_literal_lengths[i] = 8
  elseif symbol <= 255 then
    fixed_literal_lengths[i] = 9
  elseif symbol <= 279 then
    fixed_literal_lengths[i] = 7
  else
    fixed_literal_lengths[i] = 8
  end
end
local fixed_distance_lengths = {}
for i = 1, 32 do
  fixed_distance_lengths[i] = 5
end

local fixed_literal_tree = build_huffman(fixed_literal_lengths)
local fixed_distance_tree = build_huffman(fixed_distance_lengths)

local function bytes_to_string(bytes)
  local chunks = {}
  local index = 1
  while index <= #bytes do
    local last = index + 1023
    if last > #bytes then
      last = #bytes
    end
    chunks[#chunks + 1] = string.char(unpack(bytes, index, last))
    index = last + 1
  end
  return table.concat(chunks)
end

local function adler32(s)
  local a = 1
  local b = 0
  for i = 1, #s do
    a = (a + s:byte(i)) % 65521
    b = (b + a) % 65521
  end
  return b * 65536 + a
end

local function inflate_raw(data, start_pos)
  local reader = new_bit_reader(data, start_pos)
  local out = {}

  local function copy_back(distance, length)
    if distance > #out then
      error("deflate distance beyond start of output", 0)
    end
    local start = #out - distance + 1
    for i = 0, length - 1 do
      out[#out + 1] = out[start + i]
    end
  end

  local function compressed_block(literal_tree, distance_tree)
    while true do
      local symbol = decode_symbol(reader, literal_tree)
      if symbol < 256 then
        out[#out + 1] = symbol
      elseif symbol == 256 then
        return
      elseif symbol <= 285 then
        local index = symbol - 256
        local length = LENGTH_BASE[index]
            + reader:read_bits(LENGTH_EXTRA[index])
        local distance_symbol = decode_symbol(reader, distance_tree)
        if distance_symbol > 29 then
          error("invalid deflate distance symbol", 0)
        end
        local distance = DIST_BASE[distance_symbol + 1]
            + reader:read_bits(DIST_EXTRA[distance_symbol + 1])
        copy_back(distance, length)
      else
        error("invalid deflate literal/length symbol", 0)
      end
    end
  end

  local final = 0
  while final == 0 do
    final = reader:read_bits(1)
    local block_type = reader:read_bits(2)
    if block_type == 0 then
      reader:align()
      local length = reader:read_byte() + reader:read_byte() * 256
      local inverse = reader:read_byte() + reader:read_byte() * 256
      if length + inverse ~= 65535 then
        error("deflate stored block length mismatch", 0)
      end
      local chunk = reader:read_bytes(length)
      for i = 1, length do
        out[#out + 1] = chunk:byte(i)
      end
    elseif block_type == 1 then
      compressed_block(fixed_literal_tree, fixed_distance_tree)
    elseif block_type == 2 then
      local literal_count = reader:read_bits(5) + 257
      local distance_count = reader:read_bits(5) + 1
      local code_count = reader:read_bits(4) + 4
      local order = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13,
                      2, 14, 1, 15 }
      local code_lengths = {}
      for i = 1, 19 do
        code_lengths[i] = 0
      end
      for i = 1, code_count do
        code_lengths[order[i] + 1] = reader:read_bits(3)
      end
      local code_tree = build_huffman(code_lengths)
      local lengths = {}
      local wanted = literal_count + distance_count
      while #lengths < wanted do
        local symbol = decode_symbol(reader, code_tree)
        if symbol <= 15 then
          lengths[#lengths + 1] = symbol
        elseif symbol == 16 then
          if #lengths == 0 then
            error("deflate repeat with no previous length", 0)
          end
          local previous = lengths[#lengths]
          local repeat_count = 3 + reader:read_bits(2)
          for _ = 1, repeat_count do
            lengths[#lengths + 1] = previous
          end
        elseif symbol == 17 then
          local repeat_count = 3 + reader:read_bits(3)
          for _ = 1, repeat_count do
            lengths[#lengths + 1] = 0
          end
        elseif symbol == 18 then
          local repeat_count = 11 + reader:read_bits(7)
          for _ = 1, repeat_count do
            lengths[#lengths + 1] = 0
          end
        else
          error("invalid deflate code-length symbol", 0)
        end
      end
      if #lengths > wanted then
        error("too many deflate huffman code lengths", 0)
      end
      local literal_lengths = {}
      for i = 1, literal_count do
        literal_lengths[i] = lengths[i]
      end
      local distance_lengths = {}
      for i = 1, distance_count do
        distance_lengths[i] = lengths[literal_count + i]
      end
      compressed_block(build_huffman(literal_lengths),
                       build_huffman(distance_lengths))
    else
      error("invalid deflate block type", 0)
    end
  end
  return bytes_to_string(out)
end

local function inflate_zlib(data)
  if #data < 6 then
    return nil, "zlib stream too short"
  end
  local cmf = data:byte(1)
  local flg = data:byte(2)
  local compression_method = cmf % 16
  local window_bits = math.floor(cmf / 16)
  if compression_method ~= 8 then
    return nil, "unsupported zlib compression method"
  end
  if window_bits > 7 then
    return nil, "invalid zlib window size"
  end
  if (cmf * 256 + flg) % 31 ~= 0 then
    return nil, "bad zlib header check"
  end
  if math.floor(flg / 32) % 2 == 1 then
    return nil, "zlib preset dictionaries are not supported"
  end
  local expected = be32(data, #data - 3)
  local ok, result = pcall(inflate_raw, data, 3)
  if not ok then
    return nil, "deflate: " .. tostring(result)
  end
  local actual = adler32(result)
  if expected ~= nil and actual ~= expected then
    return nil, "zlib adler32 mismatch"
  end
  return result
end

-- PNG ------------------------------------------------------------------------

local PNG_SIGNATURE = "\137PNG\r\n\26\n"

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
    local length = be32(data, pos)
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
  local width = be32(header, 1)
  local height = be32(header, 5)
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

function assets.png_info_bytes(data)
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

function assets.png_info(name)
  local data, err = assets.read(name)
  if not data then
    return nil, err
  end
  return assets.png_info_bytes(data)
end

local function paeth(a, b, c)
  local p = a + b - c
  local pa = math.abs(p - a)
  local pb = math.abs(p - b)
  local pc = math.abs(p - c)
  if pa <= pb and pa <= pc then
    return a
  elseif pb <= pc then
    return b
  end
  return c
end

local function unfilter(raw, height, row_bytes, bpp)
  local rows = {}
  local offset = 1
  local previous = {}
  for _ = 1, row_bytes do
    previous[#previous + 1] = 0
  end
  for y = 1, height do
    local filter = raw:byte(offset)
    if filter == nil then
      return nil, "truncated PNG image data"
    end
    offset = offset + 1
    if offset + row_bytes - 1 > #raw then
      return nil, "truncated PNG scanline"
    end
    local row = {}
    for i = 1, row_bytes do
      row[i] = raw:byte(offset + i - 1)
    end
    offset = offset + row_bytes
    if filter == 0 then
      -- none
    elseif filter == 1 then
      for i = 1, row_bytes do
        local left = 0
        if i > bpp then
          left = row[i - bpp]
        end
        row[i] = (row[i] + left) % 256
      end
    elseif filter == 2 then
      for i = 1, row_bytes do
        row[i] = (row[i] + previous[i]) % 256
      end
    elseif filter == 3 then
      for i = 1, row_bytes do
        local left = 0
        if i > bpp then
          left = row[i - bpp]
        end
        row[i] = (row[i] + math.floor((left + previous[i]) / 2)) % 256
      end
    elseif filter == 4 then
      for i = 1, row_bytes do
        local left = 0
        local upper_left = 0
        if i > bpp then
          left = row[i - bpp]
          upper_left = previous[i - bpp]
        end
        row[i] = (row[i] + paeth(left, previous[i], upper_left)) % 256
      end
    else
      return nil, "invalid PNG filter type " .. tostring(filter)
    end
    rows[y] = row
    previous = row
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

function assets.png_decode_bytes(data)
  local header, idat, palette, transparency = png_header_and_chunks(data)
  if not header then
    return nil, idat
  end

  local raw, inflate_error = inflate_zlib(idat)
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
      transparent_gray = be16(transparency, 1)
    elseif header.color_type == 2 and #transparency >= 6 then
      transparent_red = be16(transparency, 1)
      transparent_green = be16(transparency, 3)
      transparent_blue = be16(transparency, 5)
    end
  end

  local pixels = {}
  local out_index = 0
  for y = 1, header.h do
    local row = rows[y]
    for x = 0, header.w - 1 do
      local r, g, b, a
      if header.color_type == 0 then
        local value = row_sample(row, x, header.bit_depth)
        local gray = scale_sample(value, header.bit_depth)
        r, g, b, a = gray, gray, gray, 255
        if transparent_gray ~= nil and value == transparent_gray then
          a = 0
        end
      elseif header.color_type == 2 then
        local red = row_sample(row, x * 3, header.bit_depth)
        local green = row_sample(row, x * 3 + 1, header.bit_depth)
        local blue = row_sample(row, x * 3 + 2, header.bit_depth)
        r = scale_sample(red, header.bit_depth)
        g = scale_sample(green, header.bit_depth)
        b = scale_sample(blue, header.bit_depth)
        a = 255
        if transparent_red ~= nil and red == transparent_red
            and green == transparent_green and blue == transparent_blue then
          a = 0
        end
      elseif header.color_type == 3 then
        local index = row_sample(row, x, header.bit_depth)
        local entry = palette_entries[index + 1]
        if not entry then
          return nil, "PNG palette index " .. tostring(index) .. " out of range"
        end
        r, g, b = entry[1], entry[2], entry[3]
        a = palette_alpha[index]
        if a == nil then
          a = 255
        end
      elseif header.color_type == 4 then
        local gray = scale_sample(
          row_sample(row, x * 2, header.bit_depth), header.bit_depth)
        a = scale_sample(
          row_sample(row, x * 2 + 1, header.bit_depth), header.bit_depth)
        r, g, b = gray, gray, gray
      else -- color_type == 6
        r = scale_sample(row_sample(row, x * 4, header.bit_depth),
                         header.bit_depth)
        g = scale_sample(row_sample(row, x * 4 + 1, header.bit_depth),
                         header.bit_depth)
        b = scale_sample(row_sample(row, x * 4 + 2, header.bit_depth),
                         header.bit_depth)
        a = scale_sample(row_sample(row, x * 4 + 3, header.bit_depth),
                         header.bit_depth)
      end
      out_index = out_index + 1
      pixels[out_index] = assets.pack(r, g, b, a)
    end
  end

  return {
    w = header.w,
    h = header.h,
    pixels = pixels,
    bit_depth = header.bit_depth,
    color_type = header.color_type,
  }
end

function assets.png_decode(name)
  local data, err = assets.read(name)
  if not data then
    return nil, err
  end
  return assets.png_decode_bytes(data)
end

-- Return a decoded image (currently PNG only), or nil when the asset is
-- missing or is not a supported image.
function assets.image(name)
  return assets.png_decode(name)
end

-- Nearest-neighbour sample.  u/v are normalised 0..1 with the origin at the
-- image's top-left pixel (the PNG scanline order).  Returns r, g, b, a.
function assets.sample(image, u, v)
  if type(image) ~= "table" or not image.pixels or not image.w or not image.h then
    return nil, "sample: not a decoded image"
  end
  u = tonumber(u) or 0
  v = tonumber(v) or 0
  if u < 0 then u = 0 elseif u > 1 then u = 1 end
  if v < 0 then v = 0 elseif v > 1 then v = 1 end
  local x = math.floor(u * image.w)
  local y = math.floor(v * image.h)
  if x >= image.w then x = image.w - 1 end
  if y >= image.h then y = image.h - 1 end
  local pixel = image.pixels[y * image.w + x + 1]
  if pixel == nil then
    return nil, "sample: missing pixel"
  end
  return assets.unpack(pixel)
end

-- WAV ------------------------------------------------------------------------

function assets.wav_info(name)
  local data, err = assets.read(name)
  if not data then
    return nil, err
  end
  if #data < 12 or data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WAVE" then
    return nil, "not a RIFF/WAVE file"
  end
  local pos = 13
  local format
  local data_size
  while pos + 7 <= #data do
    local kind = data:sub(pos, pos + 3)
    local size = le32(data, pos + 4)
    local start = pos + 8
    if size == nil or start + size - 1 > #data then
      return nil, "truncated WAV " .. kind .. " chunk"
    end
    if kind == "fmt " then
      if size < 16 then
        return nil, "WAV fmt chunk is too short"
      end
      local audio_format = le16(data, start)
      local channels = le16(data, start + 2)
      local rate = le32(data, start + 4)
      local byte_rate = le32(data, start + 8)
      local block_align = le16(data, start + 12)
      local bits = le16(data, start + 14)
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

-- SVG ------------------------------------------------------------------------

local SVG_UNITS = {
  [""] = 1,
  px = 1,
  pt = 96 / 72,
  pc = 16,
  ["in"] = 96,
  cm = 96 / 2.54,
  mm = 96 / 25.4,
  q = 96 / 101.6,
}

local function parse_svg_length(text)
  if not text then
    return nil
  end
  local number_part, unit = text:match("^%s*([%-%+]?[%d%.]+)%s*(%a*)%s*$")
  if not number_part then
    return nil
  end
  local value = tonumber(number_part)
  if value == nil then
    return nil
  end
  unit = string.lower(unit)
  local factor = SVG_UNITS[unit]
  if factor == nil then
    return nil
  end
  return value * factor
end

local function svg_attribute(tag, name)
  -- Attributes are whitespace-separated.  Requiring the leading whitespace
  -- prevents matching "width" inside "stroke-width" or "data-width".
  local pattern = "%s" .. name .. "%s*=%s*[\"']([^\"']*)[\"']"
  return string.match(tag, pattern)
end

-- Returns width, height on success, or nil, nil, error on failure so the
-- second result is always a height when the call succeeds.
function assets.svg_size(name)
  local data, err = assets.read(name)
  if not data then
    return nil, nil, err
  end
  local start = string.find(data, "<svg", 1, true)
  if not start then
    return nil, nil, "no <svg> element"
  end
  local close = string.find(data, ">", start, true)
  if not close then
    return nil, nil, "unterminated <svg> tag"
  end
  local tag = data:sub(start, close)
  local width = parse_svg_length(svg_attribute(tag, "width"))
  local height = parse_svg_length(svg_attribute(tag, "height"))
  local view_box = svg_attribute(tag, "viewBox")
      or svg_attribute(tag, "viewbox")
  local view_width, view_height
  if view_box then
    local parts = {}
    for part in string.gmatch(view_box, "[^%s,]+") do
      local value = tonumber(part)
      if value then
        parts[#parts + 1] = value
      end
    end
    if #parts >= 4 then
      view_width, view_height = parts[3], parts[4]
    end
  end
  if width and height then
    return width, height
  end
  if width and not height and view_width and view_height and view_width ~= 0 then
    return width, width * view_height / view_width
  end
  if height and not width and view_width and view_height and view_height ~= 0 then
    return height * view_width / view_height, height
  end
  if view_width and view_height then
    return view_width, view_height
  end
  return nil, nil, "SVG has no usable width/height or viewBox"
end

return assets
