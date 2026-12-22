return function(deps)
local core = deps.core
local fail = core.fail
local null = core.null
local array = core.array
local assets_dir = core.assets_dir
local project_mod = deps.project
local project = project_mod.project

local M = {}

local PLACEHOLDER_SVG = '<svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="1" height="1" viewBox="0 0 1 1"><rect width="1" height="1" fill="#ffffff"/></svg>'
local PLACEHOLDER_MD5 = "8eb1b6c33e8df4193b7480a1900e9ff6"
local PLACEHOLDER_WAV = "RIFF" .. string.char(36, 0, 0, 0) .. "WAVEfmt " ..
  string.char(16, 0, 0, 0, 1, 0, 1, 0, 68, 172, 0, 0, 136, 88, 1, 0, 2, 0, 16, 0) ..
  "data" .. string.char(0, 0, 0, 0)

local function add_asset(name, data)
  if project.asset_set[name] then return end
  project.asset_set[name] = true
  project.assets[#project.assets + 1] = { name = name, data = data }
end

-- ---------------------------------------------------------------------------
-- JSON project construction
-- ---------------------------------------------------------------------------

local function variable_map(target)
  local out = {}
  for _, v in ipairs(target.variables) do
    out[v.id] = array({ v.name, v.value == nil and "" or v.value })
  end
  return out
end

local function list_map(target)
  local out = {}
  for _, l in ipairs(target.lists) do
    out[l.id] = array({ l.name, array(l.items or {}) })
  end
  return out
end

-- Assets are content addressed: the file name is the md5 of the bytes plus the
-- format extension. Decompiled projects reference them under an owner folder, so
-- the archive entry (and the assetId) is the base name only.
local function asset_entry(name)
  local base = name:match("([^/\\]+)$") or name
  local ext = base:match("%.([%a%d]+)$") or ""
  local id = base:gsub("%.[^.]*$", "")
  return base, ext, id
end

local function costume_json(costume)
  local asset = costume.asset or (PLACEHOLDER_MD5 .. ".svg")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "svg"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "costume asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not costume.asset then
    add_asset(PLACEHOLDER_MD5 .. ".svg", PLACEHOLDER_SVG)
  else
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = io.open(path, "rb")
    if not f then fail(nil, "cannot read asset '" .. path .. "'") end
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  -- The runtime bounds drop to a centred 1x1 box when w/h are absent, while
  -- scratch-vm's headless bounds fall back to 8x8 around rotationCenter.  Emit
  -- the same 1x1 box so touching and edge bounce agree between the two.
  local w, h = costume.w, costume.h
  local cx, cy = costume.cx, costume.cy
  if w == nil or h == nil then
    w, h, cx, cy = 1, 1, 0.5, 0.5
  end
  return {
    name = costume.name, bitmapResolution = 1, dataFormat = ext,
    assetId = id, md5ext = base,
    rotationCenterX = cx or 0, rotationCenterY = cy or 0,
    w = w, h = h,
  }
end

local function sound_json(sound)
  local asset = sound.asset or (PLACEHOLDER_MD5 .. ".wav")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "wav"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "sound asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not sound.asset then add_asset(PLACEHOLDER_MD5 .. ".wav", PLACEHOLDER_WAV)
  else
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = assert(io.open(path, "rb"))
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  return {
    name = sound.name, assetId = id, dataFormat = ext, md5ext = base,
    rate = sound.rate or 44100, sampleCount = sound.samples or 0,
  }
end

local function target_json(target, layer)
  local costumes = {}
  for _, c in ipairs(target.costumes) do costumes[#costumes + 1] = costume_json(c) end
  if #costumes == 0 then costumes[1] = costume_json({ name = "backdrop1" }) end
  local sounds = {}
  for _, s in ipairs(target.sounds) do sounds[#sounds + 1] = sound_json(s) end
  local out = {
    isStage = target.is_stage, name = target.name,
    variables = variable_map(target), lists = list_map(target), broadcasts = {},
    blocks = target.blocks or {}, comments = {}, currentCostume = target.current_costume or 0,
    costumes = array(costumes), sounds = array(sounds), volume = 100,
    layerOrder = layer,
  }
  if target.is_stage then
    out.tempo = 60; out.videoTransparency = 50; out.videoState = "off"
    out.textToSpeechLanguage = null
    local b = {}
    for name, id in pairs(project.broadcast_ids or {}) do b[id] = name end
    out.broadcasts = b
  else
    out.visible = target.visible and true or false
    out.x = target.x + 0.0; out.y = target.y + 0.0
    out.size = target.size + 0.0; out.direction = target.direction + 0.0
    out.draggable = false
    out.rotationStyle = target.rotation_style or "all around"
  end
  return out
end

local function project_json()
  local targets = { target_json(project.stage, 0) }
  for i, t in ipairs(project.sprites) do targets[#targets + 1] = target_json(t, t.layer_order or i) end
  local extensions = {}
  local function scan(blocks)
    for _, b in pairs(blocks) do
      if type(b) == "table" and b.opcode and b.opcode:match("^pen_") then extensions[1] = "pen" end
    end
  end
  for _, t in ipairs(targets) do scan(t.blocks) end
  return {
    targets = array(targets), monitors = array({}), extensions = array(extensions),
    meta = { semver = "3.0.0", vm = "0.2.0", agent = "s2l-lua-to-sb3" },
  }
end

-- ---------------------------------------------------------------------------
-- Store-only ZIP writer
-- ---------------------------------------------------------------------------

local CRC_TABLE = nil
local function crc32(s)
  if not CRC_TABLE then
    CRC_TABLE = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if c % 2 == 1 then c = ((c // 2) ~ 0xedb88320) & 0xffffffff
        else c = math.floor(c / 2) end
      end
      CRC_TABLE[i] = c
    end
  end
  local c = 0xffffffff
  for i = 1, #s do
    local b = s:byte(i)
    c = CRC_TABLE[(c ~ b) & 0xff] ~ (c // 256)
    c = c & 0xffffffff
  end
  return (c ~ 0xffffffff) & 0xffffffff
end

local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
local function u32(n)
  n = n % 4294967296
  return string.char(n % 256, math.floor(n / 256) % 256,
    math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function write_sb3(path, text, assets)
  s2l_write_sb3(path, text, assets)
end

M.project_json = project_json
M.write_sb3 = write_sb3
return M
end
