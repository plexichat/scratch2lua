-- Asset lookup, image dimensions, target/variable/list/costume/sound parsing,
-- sidecar metadata, and project naming.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local ASSETS = S.ASSETS
local PROJECT = S.PROJECT
local util = require("s2l_util")
local as_bool = util.as_bool
local as_number = util.as_number
local as_string = util.as_string
local clean_number = util.clean_number
local ordered_keys = util.ordered_keys

local M = {}

-- -- assets / dimensions -----------------------------------------------------

local function asset_data(md5ext)
  if not md5ext or md5ext == '' then return nil end
  return ASSETS[md5ext] or ASSETS['assets/' .. md5ext]
end

local function svg_length(text)
  if not text then return nil end
  local number, unit = string.match(
    text, '^%s*([%+%-]?%d*%.?%d+[eE]?[%+%-]?%d*)%s*([%a%%]*)%s*$')
  if not number then return nil end
  local n = tonumber(number)
  if not n then return nil end
  unit = string.lower(unit or '')
  local factors = {
    [''] = 1, px = 1, pt = 96 / 25.4, pc = 16, mm = 96 / 25.4,
    cm = 96 / 2.54, ['in'] = 96,
  }
  if unit == '%' then return nil end
  local factor = factors[unit]
  if not factor then return nil end
  return n * factor
end

local function split_words(text)
  local result = {}
  for word in string.gmatch(text or '', '[^%s,]+') do result[#result + 1] = word end
  return result
end

local function svg_size(data)
  if not data then return nil end
  local head = string.sub(data, 1, 4096)
  local width_text = string.match(head, '<svg[^>]-width%s*=%s*["\']([^"\']+)["\']')
  local height_text = string.match(head, '<svg[^>]-height%s*=%s*["\']([^"\']+)["\']')
  local width = svg_length(width_text)
  local height = svg_length(height_text)
  if width and height and width > 0 and height > 0 then
    return clean_number(width), clean_number(height)
  end
  local view = string.match(head, '<svg[^>]-viewBox%s*=%s*["\']([^"\']+)["\']')
  if view then
    local parts = split_words(view)
    if #parts == 4 then
      local vb_width = tonumber(parts[3])
      local vb_height = tonumber(parts[4])
      if vb_width and vb_height and vb_width > 0 and vb_height > 0 then
        return clean_number(vb_width), clean_number(vb_height)
      end
    end
  end
  return nil
end

local function png_size(data)
  if not data or #data < 24 then return nil end
  if string.sub(data, 1, 8) ~= '\137PNG\r\n\26\n' then return nil end
  if string.sub(data, 13, 16) ~= 'IHDR' then return nil end
  local w = string.byte(data, 17) * 16777216 + string.byte(data, 18) * 65536 +
    string.byte(data, 19) * 256 + string.byte(data, 20)
  local h = string.byte(data, 21) * 16777216 + string.byte(data, 22) * 65536 +
    string.byte(data, 23) * 256 + string.byte(data, 24)
  if w <= 0 or h <= 0 then return nil end
  return w, h
end

local function gif_size(data)
  if not data or #data < 10 or string.sub(data, 1, 3) ~= 'GIF' then return nil end
  local w = string.byte(data, 7) + string.byte(data, 8) * 256
  local h = string.byte(data, 9) + string.byte(data, 10) * 256
  if w <= 0 or h <= 0 then return nil end
  return w, h
end

local function jpeg_size(data)
  if not data or #data < 4 or string.byte(data, 1) ~= 255 or
      string.byte(data, 2) ~= 216 then return nil end
  local index = 3
  while index + 9 < #data do
    if string.byte(data, index) ~= 255 then
      index = index + 1
    else
      local marker = string.byte(data, index + 1)
      if marker == 216 or marker == 217 then
        index = index + 2
      elseif index + 4 <= #data then
        local length = string.byte(data, index + 2) * 256 + string.byte(data, index + 3)
        if length < 2 then return nil end
        if (marker >= 192 and marker <= 195) or
            (marker >= 197 and marker <= 199) or
            (marker >= 201 and marker <= 203) then
          local h = string.byte(data, index + 5) * 256 + string.byte(data, index + 6)
          local w = string.byte(data, index + 7) * 256 + string.byte(data, index + 8)
          if w > 0 and h > 0 then return w, h end
          return nil
        end
        index = index + 2 + length
      else
        return nil
      end
    end
  end
  return nil
end

local function costume_size(data, md5ext, data_format, resolution)
  if not data then return nil end
  local fmt = string.lower(as_string(data_format, ''))
  if fmt == '' then
    fmt = string.lower(string.match(md5ext or '', '%.([%a%d]+)$') or '')
  end
  local head = string.sub(data, 1, 16)
  if fmt == 'svg' or string.sub(head, 1, 4) == '<svg' or
      string.sub(head, 1, 5) == '<?xml' then
    return svg_size(data)
  end
  local w, h
  if fmt == 'png' or string.sub(data, 1, 8) == '\137PNG\r\n\26\n' then
    w, h = png_size(data)
  elseif fmt == 'gif' or string.sub(data, 1, 3) == 'GIF' then
    w, h = gif_size(data)
  elseif fmt == 'jpg' or fmt == 'jpeg' or
      (string.byte(data, 1) == 255 and string.byte(data, 2) == 216) then
    w, h = jpeg_size(data)
  end
  if not w then return nil end
  return clean_number(w / resolution), clean_number(h / resolution)
end

-- -- target parsing ----------------------------------------------------------

local function parse_variables(raw)
  local result = {}
  if type(raw) ~= 'table' then return result end
  for _, ident in ipairs(ordered_keys(raw)) do
    local entry = raw[ident]
    local name, value
    if type(entry) == 'table' then
      name = entry[1]
      value = entry[2]
      if value == nil then value = '' end
    else
      name = ''
      value = ''
    end
    result[#result + 1] = {
      id = tostring(ident), name = as_string(name, ''), value = value,
    }
  end
  return result
end

local function parse_lists(raw)
  local result = {}
  if type(raw) ~= 'table' then return result end
  for _, ident in ipairs(ordered_keys(raw)) do
    local entry = raw[ident]
    local name, items
    if type(entry) == 'table' then
      name = entry[1]
      items = entry[2]
      if type(items) ~= 'table' then items = {} end
    else
      name = ''
      items = {}
    end
    result[#result + 1] = {
      id = tostring(ident), name = as_string(name, ''), items = items,
    }
  end
  return result
end

local function assign_unique_names(items)
  local raw_names = {}
  for _, item in ipairs(items) do raw_names[item.name] = true end
  local assigned = {}
  for _, item in ipairs(items) do
    if not assigned[item.name] then
      item.lua_name = item.name
      assigned[item.name] = true
    else
      local suffix = 2
      local candidate = item.name .. '$' .. suffix
      while raw_names[candidate] or assigned[candidate] do
        suffix = suffix + 1
        candidate = item.name .. '$' .. suffix
      end
      item.lua_name = candidate
      assigned[candidate] = true
    end
  end
end

local function parse_costumes(raw, target_name)
  local result = {}
  if type(raw) ~= 'table' then return result end
  for _, entry in ipairs(raw) do
    if type(entry) == 'table' then
      local name = as_string(entry.name, '')
      local md5ext = as_string(entry.md5ext, '')
      if md5ext == '' and type(entry.assetId) == 'string' and
          type(entry.dataFormat) == 'string' then
        md5ext = entry.assetId .. '.' .. entry.dataFormat
      end
      local resolution = as_number(entry.bitmapResolution, 1)
      if type(resolution) ~= 'number' or resolution <= 0 then resolution = 1 end
      local data = asset_data(md5ext)
      local width, height = costume_size(data, md5ext, entry.dataFormat, resolution)
      if width == nil or height == nil then
        local fallback = entry.size
        if type(fallback) == 'table' and #fallback >= 2 then
          width = as_number(fallback[1], 0)
          height = as_number(fallback[2], 0)
        elseif entry.width ~= nil and entry.height ~= nil then
          width = as_number(entry.width, 0)
          height = as_number(entry.height, 0)
        end
        if width == 0 and height == 0 then width, height = nil, nil end
      end
      local cx = as_number(entry.rotationCenterX, 0)
      local cy = as_number(entry.rotationCenterY, 0)
      result[#result + 1] = {
        name = name,
        md5ext = md5ext,
        resolution = clean_number(resolution),
        cx = clean_number(cx / resolution),
        cy = clean_number(cy / resolution),
        w = width and clean_number(width) or nil,
        h = height and clean_number(height) or nil,
        data_format = entry.dataFormat,
      }
    end
  end
  return result
end

local function parse_sounds(raw)
  local result = {}
  if type(raw) ~= 'table' then return result end
  for _, entry in ipairs(raw) do
    if type(entry) == 'table' then
      local md5ext = as_string(entry.md5ext, '')
      if md5ext == '' and type(entry.assetId) == 'string' and
          type(entry.dataFormat) == 'string' then
        md5ext = entry.assetId .. '.' .. entry.dataFormat
      end
      local format = as_string(entry.format, '')
      result[#result + 1] = {
        name = as_string(entry.name, ''),
        md5ext = md5ext,
        rate = as_number(entry.rate, 44100),
        samples = as_number(entry.sampleCount, 0),
        format = format,
      }
    end
  end
  return result
end

local function parse_monitors(raw)
  local result = {}
  if type(raw) ~= 'table' then return result end
  for _, entry in ipairs(raw) do
    if type(entry) == 'table' then
      local params = {}
      if type(entry.params) == 'table' then
        for key, value in pairs(entry.params) do
          if type(key) == 'string' then
            params[key] = as_string(value, '')
          end
        end
      end
      local sprite_name = entry.spriteName
      if type(sprite_name) ~= 'string' or sprite_name == '' then sprite_name = nil end
      local value = entry.value
      local value_kind = type(value)
      if value_kind ~= 'string' and value_kind ~= 'number' and
          value_kind ~= 'boolean' and value_kind ~= 'table' then
        value = nil
      end
      result[#result + 1] = {
        id = as_string(entry.id, ''),
        mode = as_string(entry.mode, 'default'),
        opcode = as_string(entry.opcode, ''),
        params = params,
        sprite_name = sprite_name,
        value = value,
        x = as_number(entry.x, nil),
        y = as_number(entry.y, nil),
        visible = as_bool(entry.visible, true),
        width = as_number(entry.width, 0),
        height = as_number(entry.height, 0),
        slider_min = as_number(entry.sliderMin, 0),
        slider_max = as_number(entry.sliderMax, 100),
        is_discrete = as_bool(entry.isDiscrete, true),
      }
    end
  end
  return result
end

local function parse_target(raw, is_stage, index)
  local name = as_string(raw.name, is_stage and 'Stage' or ('Sprite' .. index))
  local target = {
    name = name,
    is_stage = is_stage,
    costumes = parse_costumes(raw.costumes, name),
    sounds = parse_sounds(raw.sounds),
    variables = parse_variables(raw.variables),
    lists = parse_lists(raw.lists),
  }
  if is_stage then
    target.layer_order = math.floor(as_number(raw.layerOrder, 0))
    target.current_costume = math.floor(as_number(raw.currentCostume, 0))
    target.volume = as_number(raw.volume, 100)
    target.tempo = as_number(raw.tempo, 60)
    local video_transparency = as_number(raw.videoTransparency, nil)
    if video_transparency ~= nil then target.video_transparency = video_transparency end
    if type(raw.videoState) == 'string' then target.video_state = raw.videoState end
    if type(raw.textToSpeechLanguage) == 'string' then
      target.text_to_speech_language = raw.textToSpeechLanguage
    end
  else
    target.x = as_number(raw.x, 0)
    target.y = as_number(raw.y, 0)
    target.direction = as_number(raw.direction, 90)
    target.size = as_number(raw.size, 100)
    target.visible = as_bool(raw.visible, true)
    target.draggable = as_bool(raw.draggable, false)
    target.rotation_style = as_string(raw.rotationStyle, 'all around')
    target.layer_order = math.floor(as_number(raw.layerOrder, index))
    target.current_costume = math.floor(as_number(raw.currentCostume, 0))
    target.volume = as_number(raw.volume, 100)
  end
  return target
end

-- A Scratch project does not record who made it or what it is, so the README
-- takes that from --description/--credits or, failing those, from a sidecar
-- next to the .sb3: <project>.meta.json or project.meta.json.
local function read_sidecar_meta()
  if not S2L_INPUT then return nil end
  local dir = string.match(S2L_INPUT, '^(.*)[/\\][^/\\]*$') or ''
  local candidates = {
    (string.match(S2L_INPUT, '^(.*)%.[^./\\]*$') or S2L_INPUT) .. '.meta.json',
    (dir ~= '' and (dir .. '/project.meta.json') or 'project.meta.json'),
  }
  for _, path in ipairs(candidates) do
    local text = s2l.read_file and s2l.read_file(path)
    if text then
      local ok, value = pcall(s2l.json_decode, text)
      if ok and type(value) == 'table' then return value end
    end
  end
  return nil
end

local function project_metadata()
  local sidecar = read_sidecar_meta() or {}
  local description = (S2L_DESCRIPTION and S2L_DESCRIPTION ~= '' and S2L_DESCRIPTION)
    or (type(sidecar.description) == 'string' and sidecar.description ~= '' and sidecar.description)
    or nil
  local credits = (S2L_CREDITS and S2L_CREDITS ~= '' and S2L_CREDITS)
    or (type(sidecar.credits) == 'string' and sidecar.credits ~= '' and sidecar.credits)
    or nil
  local author = (type(sidecar.author) == 'string' and sidecar.author ~= '' and sidecar.author) or nil
  return description, credits, author
end

local function project_name()
  local meta = PROJECT.meta
  if type(meta) == 'table' and type(meta.name) == 'string' and meta.name ~= '' then
    return meta.name
  end
  if type(PROJECT.name) == 'string' and PROJECT.name ~= '' then
    return PROJECT.name
  end
  return S2L_SOURCE_STEM or 'project'
end

local function attach_monitor_ids(project, stage, sprites)
  local targets = { stage }
  for _, sprite in ipairs(sprites) do targets[#targets + 1] = sprite end
  local owners = {}
  local function register(item, target, kind)
    if type(item.id) ~= 'string' or item.id == '' then return end
    local list = owners[item.id]
    if not list then list = {}; owners[item.id] = list end
    list[#list + 1] = { target = target, item = item, kind = kind }
  end
  for _, target in ipairs(targets) do
    for _, item in ipairs(target.variables or {}) do register(item, target, 'variable') end
    for _, item in ipairs(target.lists or {}) do register(item, target, 'list') end
  end
  for _, raw in ipairs(project.monitors or {}) do
    if type(raw) == 'table' and
        (raw.opcode == 'data_variable' or raw.opcode == 'data_listcontents') and
        type(raw.id) == 'string' then
      local entries = owners[raw.id]
      if entries then
        local sprite_name = type(raw.spriteName) == 'string' and raw.spriteName ~= '' and
          raw.spriteName or nil
        local normal = false
        for _, owner in ipairs(entries) do
          local target = owner.target
          if target.is_stage then
            if sprite_name == nil or sprite_name == target.name then normal = true; break end
          elseif sprite_name == target.name then
            normal = true; break
          end
        end
        if not normal then
          for _, owner in ipairs(entries) do
            local field = owner.kind == 'variable' and 'variable_ids' or 'list_ids'
            owner.target[field] = owner.target[field] or {}
            owner.target[field][owner.item.lua_name or owner.item.name] = owner.item.id
          end
        end
      end
    end
  end
end

M.asset_data = asset_data
M.assign_unique_names = assign_unique_names
M.attach_monitor_ids = attach_monitor_ids
M.parse_monitors = parse_monitors
M.parse_target = parse_target
M.project_metadata = project_metadata
M.project_name = project_name

return M
