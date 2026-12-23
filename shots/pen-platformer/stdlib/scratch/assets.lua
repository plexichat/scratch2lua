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

local png = require("scratch.png")
local wav = require("scratch.wav")
local svg = require("scratch.svg")

local assets = {}

local current_dir = "assets"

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

-- PNG ------------------------------------------------------------------------

function assets.png_info_bytes(data)
  return png.info_bytes(data)
end

function assets.png_info(name)
  local data, err = assets.read(name)
  if not data then
    return nil, err
  end
  return png.info_bytes(data)
end

function assets.png_decode_bytes(data)
  return png.decode_bytes(data)
end

function assets.png_decode(name)
  local data, err = assets.read(name)
  if not data then
    return nil, err
  end
  return png.decode_bytes(data)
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
  return wav.info(data)
end

-- SVG ------------------------------------------------------------------------

function assets.svg_size(name)
  local data, err = assets.read(name)
  if not data then
    return nil, nil, err
  end
  return svg.size(data)
end

return assets
