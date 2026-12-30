-- scratch.inflate -- zlib / DEFLATE decompression for stock Lua 5.4.
--
-- No bitwise operators, string.pack, utf8, goto or third-party modules are
-- used.

local bytes = require("scratch.bytes")
local state = require("scratch.runtime.state")
local decode_slice = state.decode_slice
local os_clock = state.os_clock

local inflate = {}

local POW2 = {
  1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
  32768, 65536,
}

local unpack = table.unpack or unpack
local sbyte = string.byte

local BitReader = {}
BitReader.__index = BitReader

local function new_bit_reader(data, pos)
  return setmetatable({ data = data, pos = pos or 1, byte = 0, bitpos = 8 },
                      BitReader)
end

function BitReader:read_bit()
  local bitpos = self.bitpos
  local byte = self.byte
  if bitpos > 7 then
    local pos = self.pos
    local data = self.data
    if pos > #data then
      error("unexpected end of zlib stream", 0)
    end
    byte = sbyte(data, pos)
    self.pos = pos + 1
    self.byte = byte
    bitpos = 0
  end
  self.bitpos = bitpos + 1
  return (byte // POW2[bitpos + 1]) % 2
end

function BitReader:read_bits(count)
  local data = self.data
  local pos = self.pos
  local byte = self.byte
  local bitpos = self.bitpos
  local len = #data
  local value = 0
  local place = 1
  local shift
  if bitpos > 7 then
    shift = 1
  else
    shift = POW2[bitpos + 1]
  end
  for _ = 1, count do
    if bitpos > 7 then
      if pos > len then
        self.pos = pos
        self.byte = byte
        self.bitpos = bitpos
        error("unexpected end of zlib stream", 0)
      end
      byte = sbyte(data, pos)
      pos = pos + 1
      bitpos = 0
      shift = 1
    end
    local bit = (byte // shift) % 2
    shift = shift * 2
    bitpos = bitpos + 1
    value = value + bit * place
    place = place * 2
  end
  self.pos = pos
  self.byte = byte
  self.bitpos = bitpos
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
  local data = reader.data
  local pos = reader.pos
  local byte = reader.byte
  local bitpos = reader.bitpos
  local len = #data
  local shift
  if bitpos > 7 then
    shift = 1
  else
    shift = POW2[bitpos + 1]
  end
  for _ = 1, 15 do
    if bitpos > 7 then
      if pos > len then
        reader.pos = pos
        reader.byte = byte
        reader.bitpos = bitpos
        error("unexpected end of zlib stream", 0)
      end
      byte = sbyte(data, pos)
      pos = pos + 1
      bitpos = 0
      shift = 1
    end
    local bit = (byte // shift) % 2
    shift = shift * 2
    bitpos = bitpos + 1
    node = node[bit]
    if not node then
      reader.pos = pos
      reader.byte = byte
      reader.bitpos = bitpos
      error("invalid huffman code", 0)
    end
    local symbol = node.symbol
    if symbol ~= nil then
      reader.pos = pos
      reader.byte = byte
      reader.bitpos = bitpos
      return symbol
    end
  end
  reader.pos = pos
  reader.byte = byte
  reader.bitpos = bitpos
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

local function bytes_to_string(bytes_out)
  local chunks = {}
  local index = 1
  while index <= #bytes_out do
    local last = index + 1023
    if last > #bytes_out then
      last = #bytes_out
    end
    chunks[#chunks + 1] = string.char(unpack(bytes_out, index, last))
    index = last + 1
  end
  return table.concat(chunks)
end

local function adler32(s)
  local a = 1
  local b = 0
  local started = os_clock()
  local ticks = 0
  for i = 1, #s do
    a = a + sbyte(s, i)
    b = b + a
    ticks = ticks + 1
    if ticks >= 65536 then
      ticks = 0
      a = a % 65521
      b = b % 65521
      started = decode_slice(started)
    end
  end
  return (b % 65521) * 65536 + (a % 65521)
end

local function inflate_raw(data, start_pos)
  local reader = new_bit_reader(data, start_pos)
  local out = {}
  local started = os_clock()

  local function copy_back(distance, length)
    local out_len = #out
    if distance > out_len then
      error("deflate distance beyond start of output", 0)
    end
    local start = out_len - distance + 1
    for i = 0, length - 1 do
      out_len = out_len + 1
      out[out_len] = out[start + i]
    end
  end

  local function compressed_block(literal_tree, distance_tree)
    local ticks = 0
    while true do
      ticks = ticks + 1
      if ticks >= 4096 then
        ticks = 0
        started = decode_slice(started)
      end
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
      local ticks = 0
      for i = 1, length do
        out[#out + 1] = chunk:byte(i)
        ticks = ticks + 1
        if ticks >= 4096 then
          ticks = 0
          started = decode_slice(started)
        end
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

function inflate.zlib(data)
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
  local expected = bytes.be32(data, #data - 3)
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

return inflate
