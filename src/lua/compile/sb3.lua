return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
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
    if not v.undeclared then
      out[v.id] = array({ v.name, v.value == nil and "" or v.value })
    end
  end
  return out
end

local function list_map(target)
  local out = {}
  for _, l in ipairs(target.lists) do
    if not l.undeclared then
      out[l.id] = array({ l.name, array(l.items or {}) })
    end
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
  elseif not project.asset_set[base] then
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = io.open(path, "rb")
    if not f then fail(nil, "cannot read asset '" .. path .. "'") end
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  local resolution = costume.resolution or 1
  local out = {
    name = costume.name, bitmapResolution = resolution, dataFormat = ext,
    assetId = id, md5ext = base,
    rotationCenterX = (costume.cx or 0) * resolution,
    rotationCenterY = (costume.cy or 0) * resolution,
  }
  if costume.w ~= nil and costume.h ~= nil then
    out.w = costume.w
    out.h = costume.h
  end
  return out
end

local function sound_json(sound)
  local asset = sound.asset or (PLACEHOLDER_MD5 .. ".wav")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "wav"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "sound asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not sound.asset then add_asset(PLACEHOLDER_MD5 .. ".wav", PLACEHOLDER_WAV)
  elseif not project.asset_set[base] then
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = assert(io.open(path, "rb"))
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  return {
    name = sound.name, assetId = id, dataFormat = ext, format = sound.format or "",
    md5ext = base, rate = sound.rate or 44100, sampleCount = sound.samples or 0,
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
    blocks = target.blocks or {}, comments = target.comments or {}, currentCostume = target.current_costume or 0,
    costumes = array(costumes), sounds = array(sounds), volume = target.volume or 100,
    layerOrder = layer,
  }
  if target.is_stage then
    out.tempo = target.tempo or 60
    out.videoTransparency = target.video_transparency or 50
    out.videoState = target.video_state or "off"
    out.textToSpeechLanguage = target.text_to_speech_language == nil and null or target.text_to_speech_language
    local b = {}
    for name, id in pairs(project.broadcast_ids or {}) do b[id] = name end
    out.broadcasts = b
  else
    out.visible = target.visible and true or false
    out.x = target.x + 0.0; out.y = target.y + 0.0
    out.size = target.size + 0.0; out.direction = target.direction + 0.0
    out.draggable = target.draggable and true or false
    out.rotationStyle = target.rotation_style or "all around"
  end
  return out
end

local function monitor_json(monitor)
  local params = {}
  for key, value in pairs(monitor.params or {}) do params[key] = value end
  local is_list = monitor.opcode == "data_listcontents"
  local value = monitor.value
  if value == nil then value = is_list and array({}) or 0
  elseif type(value) == "table" then value = array(value) end
  local out = {
    id = monitor.id,
    mode = monitor.mode or "default",
    opcode = monitor.opcode,
    params = params,
    spriteName = monitor.sprite_name == nil and null or monitor.sprite_name,
    value = value,
    width = monitor.width or 0,
    height = monitor.height or 0,
    x = monitor.x == nil and null or (monitor.x + 0.0),
    y = monitor.y == nil and null or (monitor.y + 0.0),
    visible = monitor.visible and true or false,
  }
  if not is_list then
    out.sliderMin = monitor.slider_min or 0
    out.sliderMax = monitor.slider_max or 100
    out.isDiscrete = monitor.is_discrete and true or false
  end
  return out
end

local function project_json()
  local targets = { target_json(project.stage, 0) }
  for i, t in ipairs(project.sprites) do targets[#targets + 1] = target_json(t, t.layer_order or i) end
  local extensions = {}
  local seen_extension = {}
  local function add_extension(name)
    if not seen_extension[name] then
      seen_extension[name] = true
      extensions[#extensions + 1] = name
    end
  end
  for _, name in ipairs(project.extensions or {}) do add_extension(name) end
  local function uses_pen(t)
    if t._uses_pen ~= nil then return t._uses_pen end
    for _, b in pairs(t.blocks or {}) do
      if type(b) == "table" and b.opcode and b.opcode:byte(1) == 112
          and b.opcode:byte(2) == 101 and b.opcode:byte(3) == 110
          and b.opcode:byte(4) == 95 then
        return true
      end
    end
    return false
  end
  for _, t in ipairs({ project.stage, table.unpack(project.sprites) }) do
    if uses_pen(t) then add_extension("pen"); break end
  end
  local monitors = {}
  for _, monitor in ipairs(project.monitors or {}) do
    monitors[#monitors + 1] = monitor_json(monitor)
  end
  local meta = project.meta or {}
  return {
    targets = array(targets), monitors = array(monitors), extensions = array(extensions),
    meta = {
      semver = meta.semver or "3.0.0",
      vm = meta.vm or "0.2.0",
      agent = meta.agent or "s2l-lua-to-sb3",
    },
  }
end

-- ---------------------------------------------------------------------------
-- Store-only ZIP writer
-- ---------------------------------------------------------------------------

local function write_sb3(path, text, assets)
  s2l_write_sb3(path, text, assets)
end

M.project_json = project_json
M.write_sb3 = write_sb3
return M
end
