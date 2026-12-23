-- C-hosted Scratch .sb3 -> canonical Lua decompiler.
-- The host supplies S2L_PROJECT (cJSON-converted project.json), S2L_ASSETS,
-- s2l_order (JSON object key order), output options and s2l.write_file.

local OUT = S2L_OUT_DIR
local PROJECT = S2L_PROJECT
local ASSETS = S2L_ASSETS or {}
local ORDER = s2l_order or {}

local KEYWORDS = {
  ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
  ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
  ["function"] = true, ["goto"] = true, ["if"] = true, ["in"] = true,
  ["local"] = true, ["nil"] = true, ["not"] = true, ["or"] = true,
  ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
  ["until"] = true, ["while"] = true,
}

-- Layout limits.  SCRIPT_LINE_CAP is the most lines any generated script file
-- may have; DATA_LIST_ITEMS and DATA_STRING_BYTES are the sizes at which a
-- literal stops being readable in place and becomes a data file instead.
local SCRIPT_LINE_CAP = 1000
local DATA_LIST_ITEMS = 64
local DATA_STRING_BYTES = 1024
local DATA_LITERAL_LINES = 200

local function lua_string(value)
  local out = { '"' }
  for i = 1, #value do
    local byte = string.byte(value, i)
    if byte == 34 then
      out[#out + 1] = '\\"'
    elseif byte == 92 then
      out[#out + 1] = '\\\\'
    elseif byte == 10 then
      out[#out + 1] = '\\n'
    elseif byte == 13 then
      out[#out + 1] = '\\r'
    elseif byte == 9 then
      out[#out + 1] = '\\t'
    elseif byte < 32 or byte == 127 or byte >= 128 then
      out[#out + 1] = string.format('\\%03d', byte)
    else
      out[#out + 1] = string.char(byte)
    end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function normalize_number(text)
  -- Python's repr switches to exponent form outside this range; C's %g
  -- already does so for very small/large values. Keep the common fixed form.
  local mantissa, exponent = string.match(text, '^(.-)[eE]([%+%-]?%d+)$')
  if not mantissa then return text end
  local exp = tonumber(exponent)
  if exp >= -4 and exp < 16 then
    local value = tonumber(text)
    if value then
      local s = string.format('%.17f', value)
      s = string.gsub(s, '0+$', '')
      s = string.gsub(s, '%.$', '')
      return s
    end
  end
  return text
end

local function lua_number(value)
  if type(value) == 'boolean' then return value and '1' or '0' end
  if type(value) ~= 'number' then
    value = tonumber(value)
    if value == nil then return '0' end
  end
  if value ~= value or value == math.huge or value == -math.huge then return '0' end
  if value == math.floor(value) and math.abs(value) < 1e16 then
    return string.format('%d', value)
  end
  for precision = 1, 17 do
    local text = string.format('%.' .. precision .. 'g', value)
    if tonumber(text) == value then
      return normalize_number(text)
    end
  end
  return normalize_number(string.format('%.17g', value))
end

local function lua_key(name)
  if string.match(name, '^[A-Za-z_][A-Za-z0-9_]*$') and not KEYWORDS[name] then
    return name
  end
  return '[' .. lua_string(name) .. ']'
end

local function lua_value(value)
  if type(value) == 'boolean' then return value and 'true' or 'false' end
  if type(value) == 'number' then return lua_number(value) end
  if type(value) == 'string' then return lua_string(value) end
  if value == nil then return '""' end
  return lua_string('null')
end

local function as_number(value, default)
  if type(value) == 'number' then return value end
  if type(value) == 'string' then
    local n = tonumber(value)
    if n ~= nil then return n end
  end
  return default
end

local function as_bool(value, default)
  if type(value) == 'boolean' then return value end
  if type(value) == 'number' then return value ~= 0 end
  if type(value) == 'string' then
    local s = string.lower(value)
    return s == 'true' or s == '1'
  end
  return default
end

local function as_string(value, default)
  if type(value) == 'string' then return value end
  if value == nil then return default or '' end
  return tostring(value)
end

local function clean_number(value)
  if type(value) == 'number' and value == math.floor(value) and
      math.abs(value) < 1e16 then
    return math.floor(value)
  end
  return value
end

local function ordered_keys(object)
  local order = ORDER[object]
  if order then return order end
  local keys = {}
  for key in pairs(object or {}) do keys[#keys + 1] = key end
  return keys
end

local function ordered_values(array)
  local result = {}
  for i = 1, #(array or {}) do result[i] = array[i] end
  return result
end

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
      local fmt = as_string(entry.dataFormat, '')
      if fmt == '' then
        fmt = string.lower(string.match(md5ext, '%.([%a%d]+)$') or '')
      end
      result[#result + 1] = {
        name = as_string(entry.name, ''),
        md5ext = md5ext,
        rate = as_number(entry.rate, 44100),
        samples = as_number(entry.sampleCount, 0),
        format = fmt,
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

-- -- emitter -----------------------------------------------------------------

local function pad(depth) return string.rep('  ', depth) end

local function sanitize_identifier(text, fallback)
  local value = tostring(text or '')
  value = string.gsub(value, '%%[snb]', '')
  value = string.gsub(value, '[^0-9A-Za-z_]', '_')
  value = string.gsub(value, '_+', '_')
  value = string.gsub(value, '^_+', '')
  value = string.gsub(value, '_+$', '')
  if value == '' then value = fallback or 'proc' end
  if string.match(value, '^%d') then value = '_' .. value end
  if KEYWORDS[value] then value = value .. '_' end
  return value
end

local function unique_identifier(base, used)
  local name = base
  local suffix = 2
  while used[name] do
    name = base .. '_' .. suffix
    suffix = suffix + 1
  end
  used[name] = true
  return name
end

-- File names must also be unique on case-insensitive filesystems, so the
-- comparison folds case: `Cat_1` and `cat_1` would otherwise be one file.
local function unique_filename(base, used)
  local name = base
  local key = string.lower(name)
  local suffix = 2
  while used[key] do
    name = base .. '_' .. suffix
    key = string.lower(name)
    suffix = suffix + 1
  end
  used[key] = true
  return name
end

-- -- data files --------------------------------------------------------------

-- Literals too large to read in place are written to data/<name>.lua and
-- required from the script.  The registry is filled while emitting and flushed
-- by main(), so the file set depends only on the project, never on emit order.
local data_files = {}
local data_names = {}
local data_by_text = {}

local function add_data(base, lines)
  local text = table.concat(lines, '\n')
  local existing = data_by_text[text]
  if existing then return existing end
  local name = unique_identifier(sanitize_identifier(base, 'data'), data_names)
  data_by_text[text] = name
  data_files[#data_files + 1] = { name = name, lines = lines }
  return name
end

local function data_require(base, lines)
  return 'require("data.' .. add_data(base, lines) .. '")'
end

local function list_lines(values)
  local lines = { 'return {' }
  for _, value in ipairs(values) do lines[#lines + 1] = '  ' .. lua_value(value) .. ',' end
  lines[#lines + 1] = '}'
  return lines
end

local function string_lines(value)
  return { 'return ' .. lua_string(value) }
end

-- A literal is extracted when it is big enough that leaving it inline would
-- bury the surrounding code: many items, many bytes, or many emitted lines.
local function list_needs_data(values)
  if #values >= DATA_LIST_ITEMS then return true end
  local bytes = 0
  for _, value in ipairs(values) do
    if type(value) == 'string' then
      if #value >= DATA_STRING_BYTES then return true end
      bytes = bytes + #value
    end
  end
  if bytes >= DATA_STRING_BYTES then return true end
  return #list_lines(values) > DATA_LITERAL_LINES
end

local function string_needs_data(value)
  return #value >= DATA_STRING_BYTES
end


local function emit_costumes(costumes, depth, asset_dir)
  local p = pad(depth)
  if #costumes == 0 then return { p .. 'costumes = {},' } end
  local lines = { p .. 'costumes = {' }
  for _, costume in ipairs(costumes) do
    local fields = {
      'resolution = ' .. lua_number(costume.resolution),
      'cx = ' .. lua_number(costume.cx),
      'cy = ' .. lua_number(costume.cy),
    }
    if costume.w ~= nil then fields[#fields + 1] = 'w = ' .. lua_number(costume.w) end
    if costume.h ~= nil then fields[#fields + 1] = 'h = ' .. lua_number(costume.h) end
    local asset = costume.md5ext
    if asset_dir and asset ~= '' then asset = asset_dir .. '/' .. asset end
    lines[#lines + 1] = p .. '  { name = ' .. lua_string(costume.name) ..
      ', asset = ' .. lua_string(asset) .. ','
    lines[#lines + 1] = p .. '    ' .. table.concat(fields, ', ') .. ' },'
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function emit_sounds(sounds, depth, asset_dir)
  local p = pad(depth)
  if #sounds == 0 then return { p .. 'sounds = {},' } end
  local lines = { p .. 'sounds = {' }
  for _, sound in ipairs(sounds) do
    local asset = sound.md5ext
    if asset_dir and asset ~= '' then asset = asset_dir .. '/' .. asset end
    lines[#lines + 1] = p .. '  { name = ' .. lua_string(sound.name) ..
      ', asset = ' .. lua_string(asset) .. ','
    lines[#lines + 1] = p .. '    rate = ' .. lua_number(sound.rate) ..
      ', samples = ' .. lua_number(sound.samples) ..
      ', format = ' .. lua_string(sound.format) .. ' },'
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function variable_entry(variable)
  local key = lua_key(variable.lua_name or variable.name)
  local value = variable.value
  if type(value) == 'string' and string_needs_data(value) then
    return key .. ' = ' .. data_require(variable.lua_name or variable.name, string_lines(value))
  end
  return key .. ' = ' .. lua_value(value)
end

local function variable_groups(variables, depth)
  local p = pad(depth)
  local groups = {}
  for _, variable in ipairs(variables) do
    groups[#groups + 1] = { p .. variable_entry(variable) .. ',' }
  end
  return groups
end

local function emit_variables(variables, depth)
  local p = pad(depth)
  if #variables == 0 then return { p .. 'variables = {},' } end
  local entries = {}
  for _, variable in ipairs(variables) do entries[#entries + 1] = variable_entry(variable) end
  local inline = p .. 'variables = { ' .. table.concat(entries, ', ') .. ' },'
  if #inline <= 100 then
    local multiline = false
    for _, entry in ipairs(entries) do if string.find(entry, '\n', 1, true) then multiline = true end end
    if not multiline then return { inline } end
  end
  local lines = { p .. 'variables = {' }
  for _, group in ipairs(variable_groups(variables, depth + 1)) do
    for _, line in ipairs(group) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function list_groups(lists, depth)
  local p = pad(depth)
  local groups = {}
  for _, item in ipairs(lists) do
    local key = lua_key(item.lua_name or item.name)
    local values = ordered_values(item.items)
    if list_needs_data(values) then
      groups[#groups + 1] = { p .. key .. ' = ' ..
        data_require(item.lua_name or item.name, list_lines(values)) .. ',' }
    else
      local entries = {}
      for _, value in ipairs(values) do entries[#entries + 1] = lua_value(value) end
      local inline = #entries == 0 and '{}' or ('{ ' .. table.concat(entries, ', ') .. ' }')
      local single = p .. key .. ' = ' .. inline .. ','
      if #single <= 100 then
        groups[#groups + 1] = { single }
      else
        local lines = { p .. key .. ' = {' }
        for _, entry in ipairs(entries) do lines[#lines + 1] = p .. '  ' .. entry .. ',' end
        lines[#lines + 1] = p .. '},'
        groups[#groups + 1] = lines
      end
    end
  end
  return groups
end

local function emit_lists(lists, depth)
  local p = pad(depth)
  if #lists == 0 then return { p .. 'lists = {},' } end
  local lines = { p .. 'lists = {' }
  for _, group in ipairs(list_groups(lists, depth + 1)) do
    for _, line in ipairs(group) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- -- block compiler ---------------------------------------------------------

local function lit(value) return { k = 'lit', value = value } end
local function hex(value) return { k = 'hex', value = value } end
local function var(owner, name) return { k = 'var', owner = owner, name = name } end
local function list(owner, name) return { k = 'list', owner = owner, name = name } end
local function prop(name) return { k = 'prop', name = name } end
local function index(base, idx) return { k = 'index', base = base, index = idx } end
local function len(value) return { k = 'len', value = value } end
local function table_expr(items) return { k = 'table', items = items or {} } end
local function bin(op, left, right) return { k = 'bin', op = op, left = left, right = right } end
local function coalesce(a, b) return { k = 'coalesce', left = a, right = b } end
local function un(op, value) return { k = 'un', op = op, value = value } end
local function call(name, args) return { k = 'call', name = name, args = args or {} } end
local function method(name, args) return { k = 'method', name = name, args = args or {} } end
local function tcall(name, args) return { k = 'tcall', name = name, args = args or {} } end
local function bool(value) return { k = 'bool', value = value } end
local function param(name, ptype, ref) return { k = 'param', name = name, ptype = ptype, ref = ref } end
local function unsupported(opcode) return { k = 'unsupported', opcode = opcode } end

local function stmt_call(name, args) return { k = 'call', name = name, args = args or {} } end
local function stmt_method(name, args) return { k = 'method', name = name, args = args or {} } end
local function stmt_tcall(name, args) return { k = 'tcall', name = name, args = args or {} } end
local function stmt_setvar(owner, name, value) return { k = 'setvar', owner = owner, name = name, value = value } end
local function stmt_changevar(owner, name, value) return { k = 'changevar', owner = owner, name = name, value = value } end
local function stmt_assign(target, value) return { k = 'assign', target = target, value = value } end
local function stmt_if(cond, body, orelse) return { k = 'if', cond = cond, body = body or {}, orelse = orelse or {} } end
local function stmt_repeat(count, body) return { k = 'repeat', count = count, body = body or {} } end
local function stmt_forever(body) return { k = 'forever', body = body or {} } end
local function stmt_repeat_until(cond, body) return { k = 'repeat_until', cond = cond, body = body or {} } end
local function stmt_while(cond, body) return { k = 'while', cond = cond, body = body or {} } end
local function stmt_wait_until(cond) return { k = 'wait_until', cond = cond } end
local function stmt_foreach(owner, name, list_expr, count_expr, body)
  return { k = 'foreach', owner = owner, name = name, list_expr = list_expr,
           count_expr = count_expr, body = body or {} }
end
local function stmt_callproc(key, args) return { k = 'callproc', key = key, args = args or {} } end
local function stmt_unsupported(opcode) return { k = 'unsupported', opcode = opcode } end

local NUMERIC_PROPERTIES = {
  x = true, y = true, direction = true, size = true, volume = true,
  costume_number = true, backdrop_number = true,
}
local STRING_PROPERTIES = { costume_name = true, backdrop_name = true }
local BOOLEAN_PROPERTIES = { visible = true }

local NUMERIC_CALLS = {
  add = true, sub = true, mul = true, div = true, mod = true,
  mouse_x = true, mouse_y = true, timer = true, loudness = true,
  current = true, days_since_2000 = true, random = true, round = true,
  mathop = true, length = true, list_length = true, list_index_of = true,
  distance_to = true,
}
local STRING_CALLS = { answer = true, username = true, letter_of = true, join = true,
  list_contents = true }
local BOOLEAN_CALLS = {
  key_pressed = true, mouse_down = true, contains = true, eq = true,
  not_eq = true, lt = true, gt = true, le = true, ge = true,
  list_contains = true, bool = true, and_ = true, or_ = true, not_ = true,
}
local BOOLEAN_METHODS = { touching = true, touching_color = true, color_touching_color = true }
local NUMERIC_METHODS = { distance_to = true }

local NUMERIC_GLOBAL_LISTS, NUMERIC_LOCAL_LISTS, ACTIVE_LOCAL_LISTS
local NUMBER_GLOBAL_LISTS, NUMBER_LOCAL_LISTS, ACTIVE_LOCAL_NUMBER_LISTS
-- Variables whose every write is an actual Lua number, by target name. A write
-- to one of them can go straight into the value and numeric-shadow tables:
-- there is no coercion to perform, so the runtime call buys nothing. One table
-- holds them all so the chunk stays inside Lua's 200-local limit.
local CLASS = { number = {}, strict = {}, global_number = {}, global_strict = {},
                active_number = {}, active_strict = {} }
local list_is_numeric, list_is_number  -- forward

-- Whether an expression can evaluate to NaN. A NaN only comes from an
-- operation that is undefined on real numbers, so a division, a modulo or one
-- of the maths functions that returns NaN outside its domain covers it; the
-- write path only has to normalise those.
CLASS.may_be_nan = function(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'bin' then
    local op = expr.op
    if op == '/' or op == '%' then return true end
    return CLASS.may_be_nan(expr.left) or CLASS.may_be_nan(expr.right)
  end
  if expr.k == 'method' then
    if expr.name == 'mathop' then
      local argument = expr.args and expr.args[1]
      local text = type(argument) == 'table' and argument.k == 'lit' and argument.value
      if type(text) == 'string' then
        text = string.lower(text)
        if text == 'tan' or text == 'asin' or text == 'acos' or text == 'log'
            or text == 'ln' or text == 'sqrt' then
          return true
        end
      end
    end
    for _, arg in ipairs(expr.args or {}) do
      if CLASS.may_be_nan(arg) then return true end
    end
    return false
  end
  if expr.k == 'tcall' or expr.k == 'call' then
    for _, arg in ipairs(expr.args or {}) do
      if CLASS.may_be_nan(arg) then return true end
    end
    return false
  end
  if expr.k == 'un' or expr.k == 'len' or expr.k == 'index' then
    return CLASS.may_be_nan(expr.value or expr.base)
  end
  if expr.k == 'coalesce' then
    return CLASS.may_be_nan(expr.left) or CLASS.may_be_nan(expr.right)
  end
  if expr.k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    return list_is_number(owner, name) and not CLASS.list_is_finite(owner, name)
  end
  if expr.k == 'call' and expr.name == 'list_item' and #(expr.args or {}) >= 2 and
      type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
    local list_node = expr.args[1]
    return list_is_number(list_node.owner, list_node.name) and
      not CLASS.list_is_finite(list_node.owner, list_node.name)
  end
  return false
end

local function static_type(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then
    local value = expr.value
    if type(value) == 'boolean' then return 'boolean' end
    if type(value) == 'number' then return 'number' end
    if type(value) == 'string' then return 'string' end
    return nil
  end
  if k == 'hex' then return 'number' end
  if k == 'prop' then
    if NUMERIC_PROPERTIES[expr.name] then return 'number' end
    if STRING_PROPERTIES[expr.name] then return 'string' end
    if BOOLEAN_PROPERTIES[expr.name] then return 'boolean' end
    return nil
  end
  if k == 'param' then
    if expr.ptype == 'boolean' then return 'boolean' end
    if expr.ref and expr.ref.numeric then return 'number' end
    return nil
  end
  if k == 'bool' then return 'boolean' end
  if k == 'len' then return 'number' end
  if k == 'listr' then
    if list_is_number(expr.list.owner, expr.list.name) then return 'number' end
    return nil
  end
  if k == 'tcall' then
    return expr.name == 'concat' and 'string' or nil
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then return 'number' end
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then return 'boolean' end
    if op == 'and' or op == 'or' then return 'boolean' end
    if op == '..' then return 'string' end
    return nil
  end
  if k == 'un' then
    return expr.op == 'not' and 'boolean' or nil
  end
  if k == 'call' then
    if NUMERIC_CALLS[expr.name] then return 'number' end
    if STRING_CALLS[expr.name] then return 'string' end
    if BOOLEAN_CALLS[expr.name] then return 'boolean' end
    return nil
  end
  if k == 'method' then
    if BOOLEAN_METHODS[expr.name] then return 'boolean' end
    if NUMERIC_METHODS[expr.name] then return 'number' end
    return nil
  end
  return nil
end

local ARITHMETIC_HELPERS = { ['+'] = 'add', ['-'] = 'sub', ['*'] = 'mul', ['/'] = 'div', ['%'] = 'mod' }
local COMPARISON_HELPERS = { ['=='] = 'eq', ['~='] = 'not_eq', ['<'] = 'lt', ['>'] = 'gt', ['<='] = 'le', ['>='] = 'ge' }
local BINARY_PRECEDENCE = {
  ['or'] = 1, ['and'] = 2, ['=='] = 3, ['~='] = 3, ['<'] = 3, ['>'] = 3,
  ['<='] = 3, ['>='] = 3, ['..'] = 4, ['+'] = 5, ['-'] = 5, ['*'] = 6,
  ['/'] = 6, ['%'] = 6,
}
local RIGHT_ASSOCIATIVE = { ['..'] = true }
local NON_ASSOCIATIVE_RIGHT = { ['-'] = true, ['/'] = true, ['%'] = true }

local function field_access(base, name)
  if string.match(name, '^[A-Za-z_][A-Za-z0-9_]*$') and not KEYWORDS[name] then
    return base .. '.' .. name
  end
  return base .. '[' .. lua_string(name) .. ']'
end

local function method_text(receiver, method, args)
  if string.match(method, '^[A-Za-z_][A-Za-z0-9_]*$') and not KEYWORDS[method] then
    return receiver .. ':' .. method .. '(' .. table.concat(args, ', ') .. ')'
  end
  local joined = table.concat(args, ', ')
  if joined ~= '' then
    return receiver .. '[' .. lua_string(method) .. '](' .. receiver .. ', ' .. joined .. ')'
  end
  return receiver .. '[' .. lua_string(method) .. '](' .. receiver .. ')'
end

local emit_util = {}

emit_util.trim = function(text)
  local first = string.find(text, '%S')
  if not first then return '' end
  local last = #text
  while last > first do
    local c = string.byte(text, last)
    if c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12 then
      last = last - 1
    else
      break
    end
  end
  if first == 1 and last == #text then return text end
  return string.sub(text, first, last)
end

emit_util.cached_var = function(ctx, owner, name)
  if owner == 'local' and ctx.cached_vars then return ctx.cached_vars[name] end
  return nil
end

local function var_text(ctx, owner, name)
  local entry = emit_util.cached_var(ctx, owner, name)
  if entry then
    entry.used_raw = true
    return entry.raw_local
  end
  local base
  if owner == 'local' then
    base = ctx.receiver
  else
    base = ctx.stage_script and 'stage' or 'scratch.stage'
  end
  return field_access(base .. '.vars_raw', name)
end

local function list_text(ctx, owner, name)
  local base
  if owner == 'local' then
    base = ctx.receiver
  else
    base = ctx.stage_script and 'stage' or 'scratch.stage'
  end
  return field_access(base .. '.lists', name)
end

local fold_expr
local numeric_operand
local scratch_round
local truthy
local num_operand_text
local str_operand_text
local emit_comparison
local emit_mathop
local COMPARISON_CALL_OPS = { eq = '==', not_eq = '~=', lt = '<', gt = '>', le = '<=', ge = '>=' }
local hoist_stage_lists
local SB = {}

-- SPEC 3.0.1 typed shadows: the numeric strings Scratch accepts (a
-- conservative decimal subset; everything else stays a coercion call).
local function js_number(text)
  local stripped = emit_util.trim(text)
  if stripped == '' then return 0 end
  local n = #stripped
  local i = 1
  local c = string.byte(stripped, i)
  if c == 43 or c == 45 then i = i + 1 end
  local digits = 0
  while i <= n do
    c = string.byte(stripped, i)
    if c >= 48 and c <= 57 then
      digits = digits + 1
      i = i + 1
    else
      break
    end
  end
  if i <= n and string.byte(stripped, i) == 46 then
    i = i + 1
    while i <= n do
      c = string.byte(stripped, i)
      if c >= 48 and c <= 57 then
        digits = digits + 1
        i = i + 1
      else
        break
      end
    end
  end
  if digits == 0 then return nil end
  if i <= n then
    c = string.byte(stripped, i)
    if c == 101 or c == 69 then
      i = i + 1
      if i <= n then
        c = string.byte(stripped, i)
        if c == 43 or c == 45 then i = i + 1 end
      end
      local exp_digits = 0
      while i <= n do
        c = string.byte(stripped, i)
        if c >= 48 and c <= 57 then
          exp_digits = exp_digits + 1
          i = i + 1
        else
          break
        end
      end
      if exp_digits == 0 then return nil end
    end
  end
  if i <= n then return nil end
  return tonumber(stripped)
end

local function var_base(ctx, owner)
  if owner == 'local' then return ctx.receiver end
  return ctx.stage_script and 'stage' or 'scratch.stage'
end

local function var_num_text(ctx, owner, name)
  local entry = emit_util.cached_var(ctx, owner, name)
  if entry then
    entry.used_num = true
    return entry.num_local
  end
  return field_access(var_base(ctx, owner) .. '.n', name)
end

local function var_str_text(ctx, owner, name)
  local entry = emit_util.cached_var(ctx, owner, name)
  if entry and entry.written then
    ctx.cache_invalid = true
  end
  return field_access(var_base(ctx, owner) .. '.s', name)
end

emit_util.cache_flush_lines = function(ctx, depth)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    if entry.written then
      lines[#lines + 1] = p .. field_access(ctx.receiver .. '.n', entry.name) .. ' = ' .. entry.num_local
      lines[#lines + 1] = p .. field_access(ctx.receiver .. '.vars_raw', entry.name) .. ' = ' .. entry.raw_local
    end
  end
  return lines
end

emit_util.cache_reload_lines = function(ctx, depth)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    lines[#lines + 1] = p .. entry.raw_local .. ' = ' .. field_access(ctx.receiver .. '.vars_raw', entry.name)
    lines[#lines + 1] = p .. entry.num_local .. ' = ' .. field_access(ctx.receiver .. '.n', entry.name)
  end
  return lines
end

emit_util.cache_declaration_lines = function(ctx, depth)
  local lines = {}
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local p = pad(depth)
  for _, entry in ipairs(ctx.cache_order) do
    lines[#lines + 1] = p .. 'local ' .. entry.raw_local .. ' = ' .. field_access(ctx.receiver .. '.vars_raw', entry.name)
    lines[#lines + 1] = p .. 'local ' .. entry.num_local .. ' = ' .. field_access(ctx.receiver .. '.n', entry.name)
  end
  return lines
end

emit_util.cache_boundary_lines = function(ctx, depth, lines, mode)
  if not ctx.cached_vars or mode == 'none' then return lines end
  local before = emit_util.cache_flush_lines(ctx, depth)
  local after = mode == 'flush_reload' and emit_util.cache_reload_lines(ctx, depth) or {}
  if #before == 0 and #after == 0 then return lines end
  local out = {}
  for _, line in ipairs(before) do out[#out + 1] = line end
  for _, line in ipairs(lines) do out[#out + 1] = line end
  for _, line in ipairs(after) do out[#out + 1] = line end
  return out
end

emit_util.cache_callee_lines = function(ctx, depth, lines, callee_key)
  if not ctx.cached_vars or not ctx.cache_order then return lines end
  local writes = CLASS.active_proc_writes and CLASS.active_proc_writes[callee_key]
  local reads = CLASS.active_proc_reads and CLASS.active_proc_reads[callee_key]
  local write_all = writes == nil or writes.all
  local read_all = reads == nil or reads.all
  local p = pad(depth)
  local before, after = {}, {}
  for _, entry in ipairs(ctx.cache_order) do
    local name = entry.name
    if entry.written and (read_all or (reads and reads.locals[name])) then
      before[#before + 1] = p .. field_access(ctx.receiver .. '.n', name) .. ' = ' .. entry.num_local
      before[#before + 1] = p .. field_access(ctx.receiver .. '.vars_raw', name) .. ' = ' .. entry.raw_local
    end
    if write_all or (writes and writes.locals[name]) then
      if entry.written or entry.used_raw or entry.read_any then
        after[#after + 1] = p .. entry.raw_local .. ' = ' .. field_access(ctx.receiver .. '.vars_raw', name)
      end
      if entry.written or entry.used_num or entry.read_any then
        after[#after + 1] = p .. entry.num_local .. ' = ' .. field_access(ctx.receiver .. '.n', name)
      end
    end
  end
  if #before == 0 and #after == 0 then return lines end
  local out = {}
  for _, line in ipairs(before) do out[#out + 1] = line end
  for _, line in ipairs(lines) do out[#out + 1] = line end
  for _, line in ipairs(after) do out[#out + 1] = line end
  return out
end

emit_util.CACHE_SAFE_METHODS = {
  move = true, turn_right = true, turn_left = true, goto_xy = true, ['goto'] = true,
  point_towards = true, set_x = true, set_y = true, change_x = true, change_y = true,
  bounce_on_edge = true, set_rotation_style = true, say = true, think = true,
  next_costume = true, switch_costume = true, switch_backdrop = true, next_backdrop = true,
  change_size = true, set_size = true, change_effect = true, set_effect = true,
  clear_graphic_effects = true, go_to_front_back = true, play_sound = true,
  stop_all_sounds = true, set_volume = true, change_volume = true,
  set_sound_effect = true, clear_sound_effects = true, pen_clear = true, stamp = true,
  pen_down = true, pen_up = true, set_pen_color = true, change_pen_color_param = true,
  set_pen_color_param = true, change_pen_size = true, set_pen_size = true,
  set_pen_shade = true, change_pen_shade = true, set_pen_hue = true, change_pen_hue = true,
  set_drag_mode = true, show = true, hide = true, touching = true, touching_color = true,
  color_touching_color = true, distance_to = true,
}

emit_util.cache_call_mode = function(name)
  if name == 'stop_this_script' or name == 'stop_all' or name == 'delete_clone' then
    return 'flush_exit'
  end
  if name == 'stop_other_scripts' then return 'flush' end
  if name == 'broadcast' or name == 'broadcast_and_wait' or name == 'wait' then
    return 'flush_reload'
  end
  if name == 'reset_timer' or name == 'list_delete_all' or name == 'list_set' then
    return 'none'
  end
  return 'flush_reload'
end

emit_util.cache_method_mode = function(name)
  if name == 'delete_clone' then return 'flush_exit' end
  if emit_util.CACHE_SAFE_METHODS[name] then return 'none' end
  return 'flush_reload'
end

local function var_owner_text(ctx, owner)
  return var_base(ctx, owner)
end

local function var_is_numeric(expr, ctx)
  if ctx.flow then
    local known = (expr.owner == 'local') and ctx.flow.locals.num or ctx.flow.globals.num
    return known[expr.name] == true
  end
  local known = (expr.owner == 'local') and ctx.numeric_locals or ctx.numeric_globals
  return known ~= nil and known[expr.name] or false
end

local function num_form_is_number(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'var' then return true end
  if expr.k == 'call' and expr.name == 'num' then return true end
  if static_type(expr) == 'number' then return true end
  if expr.k == 'lit' and type(expr.value) == 'string' then return js_number(expr.value) ~= nil end
  if expr.k == 'param' then
    return (expr.ref ~= nil and (expr.ref.numeric or expr.ref.hoist_name ~= nil)) or
           expr.ptype == 'number'
  end
  if expr.k == 'method' then return NUMERIC_METHODS[expr.name] or false end
  if expr.k == 'listr' then return list_is_numeric(expr.list.owner, expr.list.name) end
  return false
end

local function cmp_class(expr, ctx)
  local kind = static_type(expr)
  if kind == 'number' then return 'num' end
  if kind == 'boolean' then return 'str' end
  if kind == 'string' then
    if type(expr) == 'table' and expr.k == 'lit' then
      return js_number(expr.value) ~= nil and 'num' or 'str'
    end
    return 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'var' then
    return var_is_numeric(expr, ctx) and 'num' or 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'param' then
    -- A custom block's declared parameter type is advisory: Scratch passes
    -- whatever the caller supplied, and projects rely on that (Mast 3D hands
    -- a 119 KB texture string to a parameter declared "number" and tests it
    -- against 0). Only a parameter whose every call site passes a number is
    -- numeric; the rest stay dynamic.
    if expr.ref and expr.ref.numeric then return 'num' end
    return 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'method' then
    return NUMERIC_METHODS[expr.name] and 'num' or 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'listr' then
    return list_is_numeric(expr.list.owner, expr.list.name) and 'num' or 'dyn'
  end
  if type(expr) == 'table' and expr.k == 'call' and expr.name == 'list_item' and
      #(expr.args or {}) >= 2 and type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
    local list_node, idx = expr.args[1], expr.args[2]
    if list_is_numeric(list_node.owner, list_node.name) and
        (emit_util.integer_shaped(idx) or static_type(idx) == 'number') then
      return 'num'
    end
  end
  return 'dyn'
end

-- Evaluate a literal-only arithmetic expression so the emitter can tell a
-- safe constant (2.5 + 0.5) from a runtime expression whose result may be NaN.
local function constant_number(expr)
  if type(expr) ~= 'table' then return nil end
  if expr.k == 'lit' then
    if type(expr.value) == 'number' then return expr.value end
    if type(expr.value) == 'string' then return js_number(expr.value) end
    return nil
  end
  if expr.k == 'hex' then return expr.value end
  if expr.k == 'bin' then
    local a = constant_number(expr.left)
    if a == nil then return nil end
    local b = constant_number(expr.right)
    if b == nil then return nil end
    local op = expr.op
    if op == '+' then return a + b end
    if op == '-' then return a - b end
    if op == '*' then return a * b end
    if op == '/' then return a / b end
    if op == '%' then
      if b == 0 then return 0 / 0 end
      return a - math.floor(a / b) * b
    end
  end
  return nil
end

function emit_util.list_is_finite(owner, name)
  if owner == 'global' then
    return emit_util.finite_global_lists ~= nil and emit_util.finite_global_lists[name] == true
  end
  return emit_util.active_finite_lists ~= nil and emit_util.active_finite_lists[name] == true
end
CLASS.list_is_finite = emit_util.list_is_finite

function emit_util.expr_is_nonnegative(expr)
  if type(expr) ~= 'table' then return false end
  local value = constant_number(expr)
  if value ~= nil then return value == value and value >= 0 and value ~= math.huge end
  if expr.k == 'len' then return true end
  if expr.k == 'call' then
    if expr.name == 'length' or expr.name == 'list_length' or expr.name == 'list_index_of' then
      return true
    end
    if expr.name == 'mathop' and #expr.args >= 2 and expr.args[1].k == 'lit' and
        type(expr.args[1].value) == 'string' then
      local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
      return op == 'abs' or op == 'sqrt' or op == 'e ^' or op == '10 ^'
    end
  end
  return false
end

function emit_util.expr_is_positive(expr)
  if type(expr) ~= 'table' then return false end
  local value = constant_number(expr)
  if value ~= nil then return value == value and value > 0 and value ~= math.huge end
  return false
end

function emit_util.expr_is_nonzero(expr, local_nonzero, global_nonzero)
  if type(expr) ~= 'table' then return false end
  local value = constant_number(expr)
  if value ~= nil then
    return value == value and value ~= 0 and value ~= math.huge and value ~= -math.huge
  end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'boolean' then return v end
    if type(v) == 'string' then
      local n = js_number(v)
      return n ~= nil and n == n and n ~= 0 and n ~= math.huge and n ~= -math.huge
    end
    return false
  end
  if k == 'hex' then return expr.value ~= 0 end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_nonzero or global_nonzero
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.nonzero == true end
  if k == 'bin' then
    if expr.op == '*' or expr.op == '/' then
      return emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    return false
  end
  if k == 'call' and expr.name == 'mathop' and #expr.args >= 2 and
      expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
    local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
    if op == 'abs' then
      return emit_util.expr_is_nonzero(expr.args[2], local_nonzero, global_nonzero)
    end
  end
  return false
end

function emit_util.expr_is_finite(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  local rec = function(e)
    return emit_util.expr_is_finite(e, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'boolean' then return true end
    if type(v) == 'number' then
      return v == v and v ~= math.huge and v ~= -math.huge
    end
    if type(v) == 'string' then
      local number = js_number(v)
      if number ~= nil then
        return number == number and number ~= math.huge and number ~= -math.huge
      end
      local stripped = string.match(v, '^%s*(.-)%s*$') or ''
      return stripped ~= 'Infinity' and stripped ~= '+Infinity' and stripped ~= '-Infinity'
    end
    return false
  end
  if k == 'hex' then return true end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_finite or global_finite
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.finite == true end
  if k == 'len' then return true end
  if k == 'listr' then return emit_util.list_is_finite(expr.list.owner, expr.list.name) end
  if k == 'index' then
    return type(expr.base) == 'table' and expr.base.k == 'list' and
      emit_util.list_is_finite(expr.base.owner, expr.base.name)
  end
  if k == 'coalesce' then return rec(expr.left) and rec(expr.right) end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' then return rec(expr.left) and rec(expr.right) end
    if op == '/' or op == '%' then
      return rec(expr.left) and rec(expr.right) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' or
        op == 'and' or op == 'or' then
      return true
    end
    return false
  end
  if k == 'un' then
    if expr.op == 'not' then return true end
    return rec(expr.value)
  end
  if k == 'bool' then return true end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if name == 'length' or name == 'list_length' or name == 'list_index_of' or
        name == 'current' or name == 'days_since_2000' or name == 'timer' or
        name == 'mouse_x' or name == 'mouse_y' or name == 'loudness' then
      return true
    end
    if name == 'letter_of' then return true end
    if name == 'round' then return #args == 1 and rec(args[1]) end
    if name == 'random' then return #args == 2 and rec(args[1]) and rec(args[2]) end
    if name == 'mathop' and #args == 2 and args[1].k == 'lit' and
        type(args[1].value) == 'string' then
      local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'sin' or op == 'cos' then return true end
      if op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'atan' then
        return rec(args[2])
      end
      if op == 'tan' then return false end
      if op == 'sqrt' then return rec(args[2]) and emit_util.expr_is_nonnegative(args[2]) end
      if op == 'ln' or op == 'log' then return rec(args[2]) and emit_util.expr_is_positive(args[2]) end
      if op == 'e ^' or op == '10 ^' then
        local c = constant_number(args[2])
        if c ~= nil then
          local result = op == 'e ^' and math.exp(c) or 10 ^ c
          return result == result and result ~= math.huge and result ~= -math.huge
        end
        return false
      end
      return false
    end
    if name == 'list_item' then
      return #args >= 1 and args[1].k == 'list' and
        emit_util.list_is_finite(args[1].owner, args[1].name)
    end
    if BOOLEAN_CALLS[name] then return true end
    if name == 'num' then return #args == 1 and rec(args[1]) end
    return false
  end
  return false
end

function emit_util.expr_is_cast_safe(expr, local_finite, global_finite, local_nonzero, global_nonzero)
  if type(expr) ~= 'table' then return false end
  if static_type(expr) == 'boolean' then return false end
  local k = expr.k
  if k == 'var' then
    local known = (expr.owner == 'local') and (emit_util.active_numeric_locals or {}) or
      (emit_util.numeric_globals or {})
    if not (known ~= nil and known[expr.name] == true) then return false end
  elseif k == 'param' then
    if not (expr.ref ~= nil and expr.ref.numeric == true) then return false end
  elseif k == 'coalesce' then
    if not emit_util.expr_is_cast_safe(expr.left, local_finite, global_finite,
        local_nonzero, global_nonzero) then
      return false
    end
    if not emit_util.expr_is_cast_safe(expr.right, local_finite, global_finite,
        local_nonzero, global_nonzero) then
      return false
    end
  end
  return emit_util.expr_is_finite(expr, local_finite, global_finite, local_nonzero, global_nonzero)
end

-- Scratch's Cast.toNumber maps a NaN result to 0 at every operator input.
-- Expressions that can never produce NaN need no coercion; everything whose
-- result can be NaN (division/modulo, non-finite mathop, nested runtime
-- arithmetic) is wrapped in scratch.num at the operator boundary.
emit_util.same_expr = function(a, b)
  if a == b then return true end
  if type(a) ~= 'table' or type(b) ~= 'table' then return false end
  if a.k ~= b.k then return false end
  local k = a.k
  if k == 'var' then return a.owner == b.owner and a.name == b.name end
  if k == 'param' then return a.ref == b.ref and a.name == b.name end
  if k == 'lit' or k == 'hex' then return a.value == b.value end
  if k == 'listr' then
    return a.list.owner == b.list.owner and a.list.name == b.list.name and
      emit_util.same_expr(a.idx, b.idx)
  end
  if k == 'bin' then
    return a.op == b.op and emit_util.same_expr(a.left, b.left) and
      emit_util.same_expr(a.right, b.right)
  end
  if k == 'un' then return a.op == b.op and emit_util.same_expr(a.value, b.value) end
  return false
end

local function expr_is_nan_free(expr, ctx)
  if type(expr) ~= 'table' then return true end
  local flow = ctx and ctx.flow
  local local_finite = (flow and flow.locals.finite) or emit_util.active_finite_locals or {}
  local global_finite = (flow and flow.globals.finite) or emit_util.finite_globals or {}
  local local_nonzero = (flow and flow.locals.nonzero) or emit_util.active_nonzero_locals or {}
  local global_nonzero = (flow and flow.globals.nonzero) or emit_util.nonzero_globals or {}
  local function finite(e)
    return emit_util.expr_is_finite(e, local_finite, global_finite, local_nonzero, global_nonzero)
  end
  local function rec(e)
    return expr_is_nan_free(e, ctx)
  end
  local k = expr.k
  if k == 'lit' then
    return type(expr.value) ~= 'number' or expr.value == expr.value
  end
  if k == 'hex' or k == 'var' or k == 'prop' or k == 'len' then
    return true
  end
  if k == 'param' then
    return expr.ref ~= nil and expr.ref.finite == true
  end
  if k == 'listr' then
    if list_is_numeric(expr.list.owner, expr.list.name) and
        not emit_util.list_is_finite(expr.list.owner, expr.list.name) then
      return false
    end
    return true
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' then
      return (finite(expr.left) and rec(expr.right)) or
        (finite(expr.right) and rec(expr.left))
    elseif op == '*' then
      if finite(expr.left) and finite(expr.right) then return true end
      if finite(expr.left) and rec(expr.right) then
        return emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero)
      end
      if finite(expr.right) and rec(expr.left) then
        return emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
      end
      if rec(expr.left) and rec(expr.right) then
        if emit_util.same_expr(expr.left, expr.right) then return true end
        if emit_util.expr_is_nonzero(expr.left, local_nonzero, global_nonzero) and
            emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero) then
          return true
        end
      end
      return false
    elseif op == '/' then
      if rec(expr.left) and rec(expr.right) and
          emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero) then
        return finite(expr.right) or finite(expr.left)
      end
      return false
    elseif op == '%' then
      return finite(expr.left) and finite(expr.right) and
        emit_util.expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    return true
  end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if name == 'length' or name == 'list_length' or name == 'list_index_of' or
        name == 'round' or name == 'mouse_x' or name == 'mouse_y' or
        name == 'timer' or name == 'loudness' or name == 'current' or
        name == 'days_since_2000' then
      return true
    end
    if name == 'random' and #args == 2 then
      return finite(args[1]) and finite(args[2])
    end
    if name == 'mathop' and #args == 2 and
        args[1].k == 'lit' and type(args[1].value) == 'string' then
      local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'atan' or
          op == 'e ^' or op == '10 ^' then
        return true
      end
      if op == 'sin' or op == 'cos' then return true end
      if op == 'tan' then return finite(args[2]) end
      if op == 'sqrt' or op == 'ln' or op == 'log' then
        return finite(args[2]) and emit_util.expr_is_nonnegative(args[2])
      end
      return false
    end
    if name == 'list_item' then
      if #args >= 1 and args[1].k == 'list' and
          list_is_numeric(args[1].owner, args[1].name) and
          not emit_util.list_is_finite(args[1].owner, args[1].name) then
        return false
      end
      return true
    end
    if NUMERIC_CALLS[name] then return false end
    return true
  end
  if k == 'method' then
    return not NUMERIC_METHODS[expr.name]
  end
  if k == 'un' then return true end
  return true
end

-- Expressions with no PRNG advance are safe to drop or to move inside a
-- range check: Scratch evaluates a block's inputs even when the operation is
-- a no-op, but a pure input has no observable effect.
function emit_util.expr_without_random(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'call' then
    if expr.name == 'random' then return false end
    for _, arg in ipairs(expr.args or {}) do
      if not emit_util.expr_without_random(arg) then return false end
    end
    return true
  elseif k == 'bin' or k == 'coalesce' then
    return emit_util.expr_without_random(expr.left) and emit_util.expr_without_random(expr.right)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    return emit_util.expr_without_random(expr.value)
  elseif k == 'index' then
    return emit_util.expr_without_random(expr.base) and emit_util.expr_without_random(expr.index)
  elseif k == 'listr' then
    return emit_util.expr_without_random(expr.idx)
  elseif k == 'table' then
    for _, item in ipairs(expr.items or {}) do
      if not emit_util.expr_without_random(item) then return false end
    end
    return true
  elseif k == 'method' or k == 'tcall' then
    for _, arg in ipairs(expr.args or {}) do
      if not emit_util.expr_without_random(arg) then return false end
    end
    return true
  end
  return true
end

-- A direct list read: `read` is the Lua table indexing expression. Numeric
-- forms use the list's item type to drop coercion; raw form returns the empty
-- string for a missing item, as scratch-vm does.
function emit_util.list_read_text(owner, name, read, idx, form, ctx)
  local in_range = ctx ~= nil and emit_util.index_bounds(owner, name, idx, ctx)
  if form == 'num' then
    if list_is_number(owner, name) then
      if in_range then return read end
      local value = '(' .. read .. ' or 0)'
      if emit_util.list_is_finite(owner, name) then return value end
      if emit_util.expr_repeatable(idx) then
        return '(' .. value .. ' ~= ' .. value .. ' and 0 or ' .. value .. ')'
      end
      return 'scratch.num(' .. value .. ')'
    elseif list_is_numeric(owner, name) then
      if in_range then return '(' .. read .. ' + 0)' end
      local value = '(' .. read .. ' or 0)'
      if emit_util.list_is_finite(owner, name) then return '(' .. value .. ' + 0)' end
      if emit_util.expr_repeatable(idx) then
        return '(' .. value .. ' ~= ' .. value .. ' and 0 or ' .. value .. ' + 0)'
      end
      return 'scratch.num(' .. value .. ')'
    elseif emit_util.list_is_finite(owner, name) then
      if in_range then return '(tonumber(' .. read .. ') or 0)' end
      return '(tonumber(' .. read .. ' or "") or 0)'
    end
  end
  if in_range then return read end
  return '(' .. read .. ' or "")'
end

local function emit_expr(expr, ctx, parent, form)
  parent = parent or 0
  form = form or 'auto'
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) ~= 'table' then return '""' end
  if ctx.cse ~= nil then
    local key = SB.cse_key(expr)
    if key ~= nil then
      local name = ctx.cse[key]
      if name ~= nil then return name end
    end
  end
  local k = expr.k
  if k == 'lit' then
    if form == 'num' and type(expr.value) == 'string' then
      local number = js_number(expr.value)
      if number ~= nil then return lua_value(number) end
    end
    return lua_value(expr.value)
  end
  if k == 'hex' then return string.format('0x%06X', expr.value) end
  if k == 'var' then
    local builder = ctx.builders and ctx.builders[expr.owner .. '\0' .. expr.name]
    if builder then
      local text = 'table.concat(' .. builder.local_name .. ')'
      if form == 'num' then return 'scratch.num(' .. text .. ')' end
      if form == 'str' then return 'string.lower(' .. text .. ')' end
      return text
    end
    if form == 'num' then return var_num_text(ctx, expr.owner, expr.name) end
    if form == 'str' then return var_str_text(ctx, expr.owner, expr.name) end
    return var_text(ctx, expr.owner, expr.name)
  end
  if k == 'list' then return list_text(ctx, expr.owner, expr.name) end
  if k == 'prop' then return field_access(ctx.receiver, expr.name) end
  if k == 'index' then
    return emit_expr(expr.base, ctx, 8) .. '[' .. emit_expr(expr.index, ctx) .. ']'
  end
  if k == 'coalesce' then
    return '(' .. emit_expr(expr.left, ctx) .. ' or ' .. emit_expr(expr.right, ctx) .. ')'
  end
  if k == 'listr' then
    -- Raw reads see the empty string Scratch returns for a missing item; a
    -- numeric read may read a missing item as 0 when every item is numeric.
    local owner, name = expr.list.owner, expr.list.name
    -- scratch-vm coerces the index to a number, so `item ("1") of list` is
    -- item 1. A variable index has to be read through the numeric shadow:
    -- a Lua table indexed with the string "1" is nil, and a project that
    -- stores a string index (Mast 3D's TextImage decoder seeds `i` with "1")
    -- would silently read nothing and desync its whole decode.
    local idx_text = emit_expr(expr.idx, ctx, 8, 'num')
    if expr.floor then
      if type(expr.idx) == 'table' and expr.idx.k == 'param' and expr.idx.ref and
          expr.idx.ref.hoist_index then
        idx_text = expr.idx.ref.hoist_index
      elseif not emit_util.expr_is_integer(expr.idx, ctx) then
        idx_text = 'math.floor(' .. idx_text .. ')'
      end
    end
    local list_text = emit_expr(expr.list, ctx, 8)
    local read = list_text .. '[' .. idx_text .. ']'
    return emit_util.list_read_text(owner, name, read, expr.idx, form, ctx)
  end
  if k == 'len' then return '#' .. emit_expr(expr.value, ctx, 8) end
  if k == 'table' then
    if #expr.items == 0 then return '{}' end
    local parts = {}
    for _, item in ipairs(expr.items) do parts[#parts + 1] = emit_expr(item, ctx) end
    return '{ ' .. table.concat(parts, ', ') .. ' }'
  end
  if k == 'bin' then
    local op = expr.op
    local left_type = static_type(expr.left)
    local right_type = static_type(expr.right)
    if ARITHMETIC_HELPERS[op] then
      local precedence = BINARY_PRECEDENCE[op] or 0
      local adjust = NON_ASSOCIATIVE_RIGHT[op] and 1 or 0
      local left = num_operand_text(expr.left, ctx, precedence + adjust)
      local right
      if op == '%' then
        -- Lua raises on an integer modulo zero while JavaScript (and
        -- Scratch) yield NaN. A floating divisor selects Lua's float modulo
        -- path; a nonzero literal keeps the native integer form.
        local literal
        if type(expr.right) == 'table' and expr.right.k == 'lit' then
          if type(expr.right.value) == 'number' then
            literal = expr.right.value
          elseif type(expr.right.value) == 'string' then
            literal = js_number(expr.right.value)
          end
        end
        if literal ~= nil then
          if literal ~= literal then
            right = lua_value(literal)
          elseif literal ~= 0 then
            right = num_operand_text(expr.right, ctx, precedence + adjust)
          else
            right = '0.0'
          end
        else
          right = '(' .. num_operand_text(expr.right, ctx, 0) .. ' + 0.0)'
        end
      else
        right = num_operand_text(expr.right, ctx, precedence + adjust)
      end
      local text = left .. ' ' .. op .. ' ' .. right
      if precedence < parent then return '(' .. text .. ')' end
      return text
    elseif COMPARISON_HELPERS[op] then
      if not (left_type == 'number' and right_type == 'number')
          or not expr_is_nan_free(expr.left, ctx) or not expr_is_nan_free(expr.right, ctx) then
        return 'scratch.' .. COMPARISON_HELPERS[op] .. '(' ..
          emit_expr(expr.left, ctx) .. ', ' .. emit_expr(expr.right, ctx) .. ')'
      end
    elseif op == 'and' or op == 'or' then
      if not (left_type == 'boolean' and right_type == 'boolean') then
        return 'scratch.' .. op .. '_(' ..
          emit_expr(expr.left, ctx) .. ', ' .. emit_expr(expr.right, ctx) .. ')'
      end
    elseif op == '..' then
      if not (left_type == 'string' and right_type == 'string') then
        return 'scratch.join(' .. emit_expr(expr.left, ctx) .. ', ' ..
          emit_expr(expr.right, ctx) .. ')'
      end
    end
    local precedence = BINARY_PRECEDENCE[op] or 0
    local left = emit_expr(expr.left, ctx, precedence + (RIGHT_ASSOCIATIVE[op] and 1 or 0))
    local right = emit_expr(expr.right, ctx, precedence + (NON_ASSOCIATIVE_RIGHT[op] and 1 or 0))
    local text = left .. ' ' .. op .. ' ' .. right
    if precedence < parent then return '(' .. text .. ')' end
    return text
  end
  if k == 'un' then
    if expr.op == 'not' and static_type(expr.value) ~= 'boolean' then
      return 'scratch.not_(' .. emit_expr(expr.value, ctx) .. ')'
    end
    local text = expr.op .. ' ' .. emit_expr(expr.value, ctx, 7)
    if 7 < parent then return '(' .. text .. ')' end
    return text
  end
  if k == 'call' then
    if COMPARISON_CALL_OPS[expr.name] and #expr.args == 2 then
      return emit_comparison(COMPARISON_CALL_OPS[expr.name], expr.args[1], expr.args[2], ctx, parent)
    end
    if expr.name == 'list_item' and #expr.args >= 2 and
        type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
      local list_node, idx = expr.args[1], expr.args[2]
      local idx_text
      if emit_util.integer_shaped(idx) then
        idx_text = emit_expr(idx, ctx, 8, 'num')
      elseif static_type(idx) == 'number' then
        if type(idx) == 'table' and idx.k == 'param' and idx.ref and idx.ref.hoist_index then
          idx_text = idx.ref.hoist_index
        elseif emit_util.expr_is_integer(idx, ctx) then
          idx_text = emit_expr(idx, ctx, 8, 'num')
        else
          idx_text = 'math.floor(' .. emit_expr(idx, ctx, 8, 'num') .. ')'
        end
      end
      if idx_text then
        local list_text = emit_expr(list_node, ctx, 8)
        return emit_util.list_read_text(list_node.owner, list_node.name,
          list_text .. '[' .. idx_text .. ']', idx, form, ctx)
      end
    end
    -- Scratch rounds half up, which is exactly floor(x + 0.5) for negatives too.
    if expr.name == 'round' and #expr.args == 1 then
      return 'math.floor(' .. num_operand_text(expr.args[1], ctx, 0) .. ' + 0.5)'
    end
    if expr.name == 'mathop' and #expr.args == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local folded = emit_mathop(expr.args[1].value, expr.args[2], ctx)
      if folded ~= nil then return folded end
    end
    local parts = {}
    for _, arg in ipairs(expr.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    return 'scratch.' .. expr.name .. '(' .. table.concat(parts, ', ') .. ')'
  end
  if k == 'method' then
    local parts = {}
    for _, arg in ipairs(expr.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    return method_text(ctx.receiver, expr.name, parts)
  end
  if k == 'tcall' then
    local parts = {}
    for _, arg in ipairs(expr.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    if expr.name == 'list_delete_all' then
      return 'scratch.list_delete_all(' .. table.concat(parts, ', ') .. ')'
    end
    return 'table.' .. expr.name .. '(' .. table.concat(parts, ', ') .. ')'
  end
  if k == 'bool' then return 'scratch.bool(' .. emit_expr(expr.value, ctx) .. ')' end
  if k == 'param' then
    if form == 'num' then
      if expr.ref and expr.ref.numeric then return expr.name end
      if expr.ref and expr.ref.hoist_name then return expr.ref.hoist_name end
      return 'scratch.num(' .. expr.name .. ')'
    end
    return expr.name
  end
  if k == 'unsupported' then return 'scratch.unsupported(' .. lua_string(expr.opcode) .. ')' end
  return '""'
end

emit_util.num_wrap = function(text)
  if string.sub(text, 1, 12) == 'scratch.num(' and string.sub(text, -1) == ')' then
    local depth = 0
    for i = 12, #text do
      local c = string.sub(text, i, i)
      if c == '(' then
        depth = depth + 1
      elseif c == ')' then
        depth = depth - 1
        if depth == 0 then
          if i == #text then return text end
          break
        end
      end
    end
  end
  return 'scratch.num(' .. text .. ')'
end

local MATHOP_FOLDS = { abs = 'math.abs', floor = 'math.floor', ceiling = 'math.ceil',
                       sqrt = 'math.sqrt', ln = 'math.log' }

local TRIG_WRAPPERS = { sin = true, cos = true, tan = true, asin = true, acos = true, atan = true }

function num_operand_text(expr, ctx, parent)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent, 'num')
  end
  if static_type(expr) == 'boolean' then
    if type(expr) == 'table' and expr.k == 'param' then
      return emit_util.num_wrap(emit_expr(expr, ctx))
    end
    return '(' .. emit_expr(expr, ctx) .. ' and 1 or 0)'
  end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' then
    local number = js_number(expr.value)
    if number ~= nil then return lua_value(number) end
    return emit_util.num_wrap(lua_value(expr.value))
  end
  if type(expr) == 'table' and expr.k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    if list_is_numeric(owner, name) or emit_util.list_is_finite(owner, name) then
      return emit_expr(expr, ctx, parent, 'num')
    end
  end
  if type(expr) == 'table' and expr.k == 'call' and expr.name == 'list_item' and
      #(expr.args or {}) >= 2 and type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
    local list_node, idx = expr.args[1], expr.args[2]
    if (list_is_numeric(list_node.owner, list_node.name) or
        emit_util.list_is_finite(list_node.owner, list_node.name)) and
        (emit_util.integer_shaped(idx) or static_type(idx) == 'number') then
      return emit_expr(expr, ctx, parent, 'num')
    end
  end
  if num_form_is_number(expr) then
    if expr_is_nan_free(expr, ctx) then
      return emit_expr(expr, ctx, parent, 'num')
    end
    return emit_util.num_wrap(emit_expr(expr, ctx, 0, 'num'))
  end
  return emit_util.num_wrap(emit_expr(expr, ctx))
end

function str_operand_text(expr, ctx, parent)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent, 'str')
  end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' then
    return lua_string(string.lower(expr.value))
  end
  if static_type(expr) == 'string' then
    return 'string.lower(' .. emit_expr(expr, ctx) .. ')'
  end
  return 'string.lower(tostring(' .. emit_expr(expr, ctx) .. '))'
end

function SB.single_nonletter_operand(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'lit' then
    if type(expr.value) ~= 'string' or #expr.value ~= 1 then return false end
    local byte = string.byte(expr.value)
    return not ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
  end
  if expr.k == 'param' then
    return expr.ref ~= nil and expr.ref.single_nonletter == true
  end
  return false
end

function emit_comparison(op, left, right, ctx, parent)
  if op == '==' or op == '~=' then
    local other, target
    if type(left) == 'table' and left.k == 'call' and left.name == 'letter_of' and
        SB.single_nonletter_operand(right) then
      other, target = left, right
    elseif type(right) == 'table' and right.k == 'call' and right.name == 'letter_of' and
        SB.single_nonletter_operand(left) then
      other, target = right, left
    end
    if other ~= nil then
      -- letter_of yields "" or one character, so against a single non-letter
      -- character case folding and numeric coercion cannot change equality.
      local precedence = BINARY_PRECEDENCE[op] or 0
      local lhs = other == left and emit_expr(left, ctx, precedence + 1) or
        emit_expr(right, ctx, precedence + 1)
      local rhs = other == left and emit_expr(right, ctx, precedence + 1) or
        emit_expr(left, ctx, precedence + 1)
      local text = lhs .. ' ' .. op .. ' ' .. rhs
      if precedence < parent then return '(' .. text .. ')' end
      return text
    end
  end
  local left_class = cmp_class(left, ctx)
  local right_class = cmp_class(right, ctx)
  local precedence = BINARY_PRECEDENCE[op] or 0
  local mixed_number_text = (left_class == 'num' and right_class == 'str') or
      (left_class == 'str' and right_class == 'num')
  if (left_class ~= 'num' and right_class ~= 'num' and left_class ~= 'str' and right_class ~= 'str')
      or ((left_class == 'num') ~= (right_class == 'num') and not
      (left_class == 'str' or right_class == 'str'))
      or mixed_number_text
      or (left_class == 'num' and not expr_is_nan_free(left, ctx))
      or (right_class == 'num' and not expr_is_nan_free(right, ctx)) then
    -- Scratch compares both operands as numbers first and only falls back to
    -- a case-insensitive string compare when one is NaN, so any operand whose
    -- type is not provable keeps the helper: a native < would sort strings
    -- lexicographically, and "-0.65" < "-inf" is true that way.
    local helper = ({ ['=='] = 'eq', ['~='] = 'not_eq', ['<'] = 'lt', ['>'] = 'gt',
                      ['<='] = 'le', ['>='] = 'ge' })[op]
    return 'scratch.' .. helper .. '(' .. emit_expr(left, ctx) .. ', ' .. emit_expr(right, ctx) .. ')'
  end
  local lhs, rhs
  if left_class == 'str' or right_class == 'str' or (left_class ~= 'num' and right_class ~= 'num') then
    lhs = str_operand_text(left, ctx, precedence + 1)
    rhs = str_operand_text(right, ctx, precedence + 1)
  else
    lhs = num_operand_text(left, ctx, precedence + 1)
    rhs = num_operand_text(right, ctx, precedence + 1)
  end
  local text = lhs .. ' ' .. op .. ' ' .. rhs
  if precedence < parent then return '(' .. text .. ')' end
  return text
end

function emit_mathop(operator, operand, ctx)
  local op = string.lower(string.match(operator, '^%s*(.-)%s*$') or operator)
  if MATHOP_FOLDS[op] then
    return MATHOP_FOLDS[op] .. '(' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if op == 'log' then
    return 'math.log(' .. num_operand_text(operand, ctx, 0) .. ', 10)'
  end
  if op == 'e ^' then
    return 'math.exp(' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if op == '10 ^' then
    return '10 ^ (' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if TRIG_WRAPPERS[op] then
    return 'scratch.' .. op .. '(' .. emit_expr(operand, ctx) .. ')'
  end
  return nil
end

-- -- variable classification (SPEC 3.0.1) ------------------------------------
-- A variable is numeric-known when the project can only ever store numbers
-- into it; a procedure-local set additionally covers variables whose
-- assignments inside one body are all numeric (Scratch reuses names across
-- types, so the enclosing procedure decides).

local STMT_KINDS = {
  call = true, method = true, tcall = true, setvar = true, changevar = true,
  assign = true, ['if'] = true, ['repeat'] = true, forever = true,
  repeat_until = true, ['while'] = true, wait_until = true, foreach = true,
  callproc = true, unsupported = true,
}

local collect_writes  -- forward

-- List writes carry the item that lands in the list, so a list whose every
-- write is numeric holds numbers and its reads need no coercion.
local LIST_WRITERS = { list_add = 2, list_insert = 3, list_set = 3, list_replace = 3 }

-- Filled before the first module is emitted: a list is numeric when its items
-- and every write to it are numbers (or non-empty numeric strings), and a
-- number-list when every item is an actual Lua number.
NUMERIC_GLOBAL_LISTS, NUMERIC_LOCAL_LISTS = {}, {}
NUMBER_GLOBAL_LISTS, NUMBER_LOCAL_LISTS = {}, {}
COERCED_GLOBAL_LISTS, COERCED_LOCAL_LISTS = {}, {}

-- The list tables of the target whose files are being emitted.
ACTIVE_LOCAL_LISTS = {}
ACTIVE_LOCAL_NUMBER_LISTS = {}
ACTIVE_LOCAL_COERCED_LISTS = {}
CLASS.active_number = {}
CLASS.active_strict = {}

function list_is_numeric(owner, name)
  if owner == 'global' then return NUMERIC_GLOBAL_LISTS[name] == true end
  return ACTIVE_LOCAL_LISTS[name] == true
end

function list_is_number(owner, name)
  if owner == 'global' then return NUMBER_GLOBAL_LISTS[name] == true end
  return ACTIVE_LOCAL_NUMBER_LISTS[name] == true
end

function list_is_coerced(owner, name)
  if owner == 'global' then return COERCED_GLOBAL_LISTS[name] == true end
  return ACTIVE_LOCAL_COERCED_LISTS[name] == true
end

local function walk_value(node, out, mark_changes, stmt)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'bin' or k == 'coalesce' then
    collect_writes(node.left, out, mark_changes, stmt)
    collect_writes(node.right, out, mark_changes, stmt)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    collect_writes(node.value, out, mark_changes, stmt)
  elseif k == 'index' then
    collect_writes(node.base, out, mark_changes, stmt)
    collect_writes(node.index, out, mark_changes, stmt)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do collect_writes(item, out, mark_changes, stmt) end
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    for _, arg in ipairs(node.args or {}) do collect_writes(arg, out, mark_changes, stmt) end
  elseif STMT_KINDS[k] then
    collect_writes(node, out, mark_changes, stmt)
  end
  -- leaves: lit, hex, var, list, prop, param, unsupported
end

collect_writes = function(node, out, mark_changes, stmt)
  if type(node) ~= 'table' then return end
  stmt = stmt or node
  local k = node.k
  if k == 'setvar' then
    out[#out + 1] = { owner = node.owner, name = node.name, value = node.value }
    walk_value(node.value, out, mark_changes, stmt)
  elseif k == 'changevar' then
    out[#out + 1] = { owner = node.owner, name = node.name, value = node.value, is_change = true }
    walk_value(node.value, out, mark_changes, stmt)
  elseif k == 'foreach' then
    if node.list_expr ~= nil then
      out[#out + 1] = { owner = node.owner, name = node.name, foreach = true,
                        list_expr = node.list_expr }
      walk_value(node.list_expr, out, mark_changes, stmt)
    else
      out[#out + 1] = { owner = node.owner, name = node.name, foreach = true, count = true }
      walk_value(node.count_expr, out, mark_changes, stmt)
    end
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'if' then
    walk_value(node.cond, out, mark_changes, stmt)
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
    for _, inner in ipairs(node.orelse or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'repeat' then
    walk_value(node.count, out, mark_changes, stmt)
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'forever' then
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'repeat_until' or k == 'while' then
    walk_value(node.cond, out, mark_changes, stmt)
    for _, inner in ipairs(node.body or {}) do collect_writes(inner, out, mark_changes) end
  elseif k == 'wait_until' then
    walk_value(node.cond, out, mark_changes, stmt)
  elseif k == 'call' and LIST_WRITERS[node.name] ~= nil then
    local list_node = (node.args or {})[1]
    if type(list_node) == 'table' and list_node.k == 'list' then
      out[#out + 1] = { list_owner = list_node.owner, list_name = list_node.name,
                        value = (node.args or {})[LIST_WRITERS[node.name]], stmt = stmt }
    end
    for _, arg in ipairs(node.args or {}) do walk_value(arg, out, mark_changes, stmt) end
  elseif k == 'tcall' and node.name == 'insert' then
    local list_node = (node.args or {})[1]
    if type(list_node) == 'table' and list_node.k == 'list' then
      out[#out + 1] = { list_owner = list_node.owner, list_name = list_node.name,
                        value = (node.args or {})[2], stmt = stmt }
    end
    for _, arg in ipairs(node.args or {}) do walk_value(arg, out, mark_changes, stmt) end
  elseif k == 'call' or k == 'method' or k == 'tcall' or k == 'callproc' then
    for _, arg in ipairs(node.args or {}) do walk_value(arg, out, mark_changes, stmt) end
  elseif k == 'assign' then
    walk_value(node.target, out, mark_changes, stmt)
    walk_value(node.value, out, mark_changes, stmt)
  end
end

local infer = {}

function infer.folded(expr)
  if S2L_OPT >= 1 and type(expr) == 'table' then return fold_expr(expr) end
  return expr
end

function infer.init_list_item_is_numeric(value)
  if type(value) == 'number' then return true end
  if type(value) == 'string' then
    local stripped = emit_util.trim(value)
    return stripped ~= '' and js_number(stripped) ~= nil
  end
  return false
end

function infer.init_list_item_is_number(value)
  return type(value) == 'number'
end

function infer.init_is_finite_value(value)
  if type(value) == 'boolean' then return true end
  if type(value) == 'number' then
    return value == value and value ~= math.huge and value ~= -math.huge
  end
  if type(value) == 'string' then
    local number = js_number(value)
    if number ~= nil then
      return number == number and number ~= math.huge and number ~= -math.huge
    end
    local stripped = emit_util.trim(value)
    return stripped ~= 'Infinity' and stripped ~= '+Infinity' and stripped ~= '-Infinity'
  end
  return false
end

function infer.init_is_cast_safe_value(value)
  if type(value) == 'boolean' then return false end
  return infer.init_is_finite_value(value)
end

function infer.init_is_nonzero_value(value)
  if type(value) == 'boolean' then return value end
  if type(value) == 'number' then
    return value == value and value ~= 0 and value ~= math.huge and value ~= -math.huge
  end
  if type(value) == 'string' then
    local number = js_number(value)
    return number ~= nil and number == number and number ~= 0 and
      number ~= math.huge and number ~= -math.huge
  end
  return false
end

function infer.init_is_numeric(value)
  if type(value) == 'boolean' then return false end
  if type(value) == 'number' then return true end
  if type(value) == 'string' then
    local stripped = emit_util.trim(value)
    return stripped ~= '' and js_number(stripped) ~= nil
  end
  return false
end

function infer.init_is_strict_numeric(value)
  if type(value) == 'boolean' then return false end
  if type(value) == 'number' then return true end
  if type(value) == 'string' then return value ~= '' and js_number(value) ~= nil end
  return false
end

-- An expression whose emitted value is an actual Lua number.
function infer.expr_is_number_value(expr, local_num, global_num, local_strict, global_strict,
                                    local_number, global_number)
  expr = infer.folded(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'var' then
    local known = (expr.owner == 'local') and local_number or global_number
    return known ~= nil and known[expr.name] == true
  end
  if expr.k == 'param' then
    return expr.ref ~= nil and expr.ref.number_value == true
  end
  if expr.k == 'listr' then
    return list_is_number(expr.list.owner, expr.list.name)
  end
  if expr.k == 'call' and expr.name == 'list_item' and #(expr.args or {}) >= 2 and
      type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
    local list_node, idx = expr.args[1], expr.args[2]
    if list_is_number(list_node.owner, list_node.name) and
        (emit_util.integer_shaped(idx) or static_type(idx) == 'number') then
      return true
    end
  end
  return static_type(expr) == 'number'
end

-- An expression whose emitted value is numeric-coercible.  `strict` excludes
-- the empty string, which is numeric for a variable's numeric shadow but not
-- for a list item or a raw parameter.
function infer.expr_is_numeric_value(expr, local_num, global_num, local_strict, global_strict,
                                     strict)
  expr = infer.folded(expr)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local value = expr.value
    if type(value) == 'number' then return true end
    if type(value) == 'string' then
      if strict then return value ~= '' and js_number(value) ~= nil end
      return js_number(value) ~= nil
    end
    return false
  end
  if k == 'hex' then return true end
  local kind = static_type(expr)
  if kind == 'number' then return true end
  if kind ~= nil then return false end
  if k == 'var' then
    local known
    if strict then
      known = (expr.owner == 'local') and local_strict or global_strict
    else
      known = (expr.owner == 'local') and local_num or global_num
    end
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.numeric == true end
  if k == 'method' then return NUMERIC_METHODS[expr.name] or false end
  if k == 'listr' then
    if strict then return false end
    return list_is_numeric(expr.list.owner, expr.list.name)
  end
  if k == 'coalesce' then
    return infer.expr_is_numeric_value(expr.left, local_num, global_num, local_strict, global_strict, strict) and
           infer.expr_is_numeric_value(expr.right, local_num, global_num, local_strict, global_strict, strict)
  end
  if k == 'index' then
    if not strict and type(expr.base) == 'table' and expr.base.k == 'list' then
      return list_is_numeric(expr.base.owner, expr.base.name)
    end
    return false
  end
  if k == 'call' and expr.name == 'list_item' then
    if not strict and #expr.args >= 1 and type(expr.args[1]) == 'table' and expr.args[1].k == 'list' then
      return list_is_numeric(expr.args[1].owner, expr.args[1].name)
    end
    return false
  end
  return false
end

-- Whether a call site argument can be passed to a numeric parameter as an
-- actual Lua number.  A parameter that is never read raw can receive the
-- numeric form of a variable, numeric string literal or caller parameter;
-- a raw-read parameter must already receive a number-valued expression.
function infer.arg_can_be_number(arg, param, local_num, global_num, local_strict, global_strict,
                                 local_number, global_number, known_locals, known_globals)
  -- A numeric parameter that is never read raw is coerced at the call site,
  -- so every argument expression can be passed in numeric form.
  if not param.raw_used then return true end
  if type(arg) ~= 'table' then return false end
  arg = infer.folded(arg)
  if arg == nil then return false end
  if arg.k == 'lit' then
    if type(arg.value) == 'number' then return true end
    if type(arg.value) == 'string' then
      if js_number(arg.value) == nil then return false end
      if param.raw_used then
        if param.compared then return false end
        return arg.value ~= ''
      end
      return true
    end
    return false
  end
  if arg.k == 'hex' then return true end
  local kind = static_type(arg)
  if kind == 'number' then return true end
  if kind ~= nil then return false end
  if arg.k == 'var' then
    if param.raw_used then
      if param.compared then
        return infer.expr_is_number_value(arg, local_num, global_num, local_strict, global_strict,
                                          local_number, global_number)
      end
      return infer.expr_is_numeric_value(arg, local_num, global_num, local_strict, global_strict, true)
    end
    local known = (arg.owner == 'local') and known_locals or known_globals
    return known ~= nil and known[arg.name] == true
  end
  if arg.k == 'param' then
    if param.raw_used or param.compared then return false end
    if arg.ref and (arg.ref.numeric or arg.ref.hoist_name ~= nil) then return true end
    return (param.numeric_uses or 0) > (param.call_count or 0)
  end
  if arg.k == 'listr' then
    -- A numeric parameter that is never read raw is coerced at the call site,
    -- so a raw list item is as good as any other string it might hold.
    return not param.raw_used
  end
  if not param.raw_used and not param.compared and
      (param.numeric_uses or 0) > (param.call_count or 0) then
    if arg.k == 'coalesce' or arg.k == 'index' or arg.k == 'method' or
        (arg.k == 'call' and arg.name == 'list_item') then
      return true
    end
  end
  return false
end

-- Whether a call site passes an actual Lua number to a numeric parameter.
function infer.arg_is_number_value(arg, param, local_num, global_num, local_strict,
                                   global_strict, local_number, global_number)
  if not param.raw_used then return true end
  if type(arg) ~= 'table' then return false end
  arg = infer.folded(arg)
  if arg == nil then return false end
  local k = arg.k
  if k == 'lit' then
    if type(arg.value) == 'number' then return true end
    if type(arg.value) == 'string' then
      if param.raw_used then return false end
      return js_number(arg.value) ~= nil
    end
    return false
  end
  if k == 'hex' then return true end
  if k == 'param' then
    if param.raw_used then return arg.ref ~= nil and arg.ref.number_value == true end
    if arg.ref == nil then return true end
    if not arg.ref.numeric then return true end
    return arg.ref.number_value == true
  end
  if k == 'listr' then
    return not param.raw_used
  end
  if k == 'var' then
    if param.raw_used then
      return infer.expr_is_number_value(arg, local_num, global_num, local_strict,
                                        global_strict, local_number, global_number)
    end
    return true
  end
  if k == 'method' then
    return NUMERIC_METHODS[arg.name] or false
  end
  if k == 'coalesce' or k == 'index' or (k == 'call' and arg.name == 'list_item') then
    if param.raw_used or param.compared then return false end
    return (param.numeric_uses or 0) > (param.call_count or 0)
  end
  return static_type(arg) == 'number'
end

-- Mark how each parameter is read: raw reads observe the exact value, numeric
-- reads coerce it, and comparisons need a real number to stay native.
function infer.mark_param_uses(procedure, procs_by_key, relax_callproc, prev_raw, prev_cmp)
  local function mark(expr, numeric, compared)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'param' then
      local ref = expr.ref
      if ref then
        if numeric then
          ref.numeric_uses = (ref.numeric_uses or 0) + 1
          if compared then
            -- Scratch compares a parameter's raw value: coercing it at the
            -- call site would turn a blank or textual argument into a number
            -- that no longer compares equal to the string it came from.
            ref.compared = true
            ref.raw_used = true
          end
        else
          ref.raw_used = true
        end
      end
      return
    end
    if k == 'bin' then
      local op = expr.op
      if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
        mark(expr.left, true, compared)
        mark(expr.right, true, compared)
      elseif op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
        mark(expr.left, true, true)
        mark(expr.right, true, true)
      else
        mark(expr.left, false, false)
        mark(expr.right, false, false)
      end
      return
    end
    if k == 'un' or k == 'bool' or k == 'len' then
      mark(expr.value, false, false)
      return
    end
    if k == 'coalesce' then
      mark(expr.left, false, false)
      mark(expr.right, false, false)
      return
    end
    if k == 'index' then
      mark(expr.base, false, false)
      mark(expr.index, false, false)
      return
    end
    if k == 'listr' then
      mark(expr.idx, false, false)
      return
    end
    if k == 'table' then
      for _, item in ipairs(expr.items or {}) do mark(item, false, false) end
      return
    end
    if k == 'call' then
      local name = expr.name
      local args = expr.args or {}
      if name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or name == 'mod' then
        for _, arg in ipairs(args) do mark(arg, true, compared) end
      elseif name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
          name == 'le' or name == 'ge' then
        for _, arg in ipairs(args) do mark(arg, true, true) end
      elseif name == 'round' then
        for _, arg in ipairs(args) do mark(arg, true, compared) end
      elseif name == 'mathop' then
        if args[1] then mark(args[1], false, false) end
        if args[2] then mark(args[2], true, compared) end
      elseif name == 'random' then
        for _, arg in ipairs(args) do mark(arg, true, compared) end
      elseif name == 'list_item' then
        if args[1] then mark(args[1], false, false) end
        if args[2] then mark(args[2], true, compared) end
      elseif name == 'list_set' or name == 'list_replace' or name == 'list_insert' then
        if args[1] then mark(args[1], false, false) end
        if args[2] then mark(args[2], true, compared) end
        if args[3] then mark(args[3], false, false) end
      elseif name == 'list_delete' or name == 'list_remove' then
        if args[1] then mark(args[1], false, false) end
        if args[2] then mark(args[2], true, compared) end
      elseif name == 'list_add' or name == 'list_index_of' or name == 'list_contains' then
        for _, arg in ipairs(args) do mark(arg, false, false) end
      else
        for _, arg in ipairs(args) do mark(arg, false, false) end
      end
      return
    end
    if k == 'tcall' then
      if expr.name == 'remove' then
        if expr.args[1] then mark(expr.args[1], false, false) end
        if expr.args[2] then mark(expr.args[2], true, compared) end
      else
        for _, arg in ipairs(expr.args or {}) do mark(arg, false, false) end
      end
      return
    end
    if k == 'method' then
      for _, arg in ipairs(expr.args or {}) do mark(arg, false, false) end
      return
    end
  end
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' then
      mark(stmt.value, false, false)
    elseif k == 'changevar' then
      mark(stmt.value, true, false)
    elseif k == 'assign' then
      mark(stmt.target, false, false)
      mark(stmt.value, false, false)
    elseif k == 'if' then
      mark(stmt.cond, false, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
    elseif k == 'repeat' then
      mark(stmt.count, true, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'forever' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'repeat_until' or k == 'while' then
      mark(stmt.cond, false, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'wait_until' then
      mark(stmt.cond, false, false)
    elseif k == 'foreach' then
      mark(stmt.list_expr, false, false)
      mark(stmt.count_expr, true, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'call' then
      mark(stmt, false, false)
    elseif k == 'method' or k == 'tcall' then
      for _, arg in ipairs(stmt.args or {}) do mark(arg, false, false) end
    elseif k == 'callproc' then
      local callee = procs_by_key and procs_by_key[stmt.key]
      for index, arg in ipairs(stmt.args or {}) do
        local callee_param = callee and callee.params[index]
        local callee_raw = callee_param and (prev_raw and prev_raw[callee_param] or callee_param.raw_used)
        local callee_cmp = callee_param and (prev_cmp and prev_cmp[callee_param] or callee_param.compared)
        if relax_callproc and callee_param and not callee_raw then
          mark(arg, true, callee_cmp)
        else
          mark(arg, false, false)
        end
      end
    end
  end
  for _, statement in ipairs(procedure.body or {}) do walk_stmt(statement) end
end

function infer.collect_calls(node, out)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'callproc' then
    out[#out + 1] = node
    for _, arg in ipairs(node.args or {}) do infer.collect_calls(arg, out) end
  elseif k == 'if' then
    infer.collect_calls(node.cond, out)
    for _, inner in ipairs(node.body or {}) do infer.collect_calls(inner, out) end
    for _, inner in ipairs(node.orelse or {}) do infer.collect_calls(inner, out) end
  elseif k == 'repeat' then
    infer.collect_calls(node.count, out)
    for _, inner in ipairs(node.body or {}) do infer.collect_calls(inner, out) end
  elseif k == 'forever' then
    for _, inner in ipairs(node.body or {}) do infer.collect_calls(inner, out) end
  elseif k == 'repeat_until' or k == 'while' then
    infer.collect_calls(node.cond, out)
    for _, inner in ipairs(node.body or {}) do infer.collect_calls(inner, out) end
  elseif k == 'wait_until' then
    infer.collect_calls(node.cond, out)
  elseif k == 'foreach' then
    infer.collect_calls(node.list_expr, out)
    infer.collect_calls(node.count_expr, out)
    for _, inner in ipairs(node.body or {}) do infer.collect_calls(inner, out) end
  elseif k == 'setvar' or k == 'changevar' then
    infer.collect_calls(node.value, out)
  elseif k == 'assign' then
    infer.collect_calls(node.target, out)
    infer.collect_calls(node.value, out)
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    for _, arg in ipairs(node.args or {}) do infer.collect_calls(arg, out) end
  elseif k == 'bin' or k == 'coalesce' then
    infer.collect_calls(node.left, out)
    infer.collect_calls(node.right, out)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    infer.collect_calls(node.value, out)
  elseif k == 'index' then
    infer.collect_calls(node.base, out)
    infer.collect_calls(node.index, out)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do infer.collect_calls(item, out) end
  end
end

-- Collect how every list item and variable is read. A list whose reads are
-- all numeric contexts can have its writes coerced to numbers: every read
-- then sees a number, and the coercion is unobservable. Contexts that keep a
-- value's string form (join, say, list contents, comparisons, raw variable
-- storage) are recorded as constraints and block coercion.
infer.collect_read_constraints = function(targets)
  local list_constraints, var_constraints, numeric_list_reads = {}, {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    local procs_by_key = {}
    for _, procedure in ipairs(target.parser.procedures or {}) do
      procs_by_key[procedure.key] = procedure
    end
    local function key_of(owner, name)
      return (owner == 'global' and 'global' or tname) .. '\1' .. name
    end
    local function record_list(owner, name, ctx)
      local key = key_of(owner, name)
      if ctx == 'num' then numeric_list_reads[key] = true; return end
      local list = list_constraints[key]
      if not list then list = {}; list_constraints[key] = list end
      list[#list + 1] = ctx
    end
    local function record_var(owner, name, ctx)
      if ctx == 'num' then return end
      local key = key_of(owner, name)
      local list = var_constraints[key]
      if not list then list = {}; var_constraints[key] = list end
      list[#list + 1] = ctx
    end
    local function var_ctx(owner, name)
      return { kind = 'var', key = key_of(owner, name) }
    end
    local function list_ctx(owner, name)
      return { kind = 'list', key = key_of(owner, name) }
    end
    local walk_expr
    local function walk_call(expr, ctx)
      local name = expr.name
      local args = expr.args or {}
      if name == 'list_item' then
        if args[1] and args[1].k == 'list' then
          record_list(args[1].owner, args[1].name, ctx)
        else
          walk_expr(args[1], 'raw')
        end
        walk_expr(args[2], 'num')
        return
      end
      if name == 'list_set' or name == 'list_replace' or name == 'list_insert' then
        local list_node = args[1]
        if list_node and list_node.k == 'list' then
          walk_expr(args[2], 'num')
          walk_expr(args[3], list_ctx(list_node.owner, list_node.name))
        else
          for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
        end
        return
      end
      if name == 'list_add' then
        local list_node = args[1]
        if list_node and list_node.k == 'list' then
          walk_expr(args[2], list_ctx(list_node.owner, list_node.name))
        else
          for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
        end
        return
      end
      if name == 'list_delete' or name == 'list_remove' then
        local list_node = args[1]
        if list_node and list_node.k == 'list' then
          walk_expr(args[2], 'num')
        else
          for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
        end
        return
      end
      if name == 'list_delete_all' or name == 'list_length' then
        if not (args[1] and args[1].k == 'list') then walk_expr(args[1], 'raw') end
        return
      end
      if name == 'list_index_of' or name == 'list_contains' then
        if args[1] and args[1].k == 'list' then
          record_list(args[1].owner, args[1].name, { kind = 'cmpnum', expr = args[2] })
        else
          walk_expr(args[1], 'raw')
        end
        for i = 2, #args do walk_expr(args[i], 'raw') end
        return
      end
      if name == 'list_contents' then
        if args[1] and args[1].k == 'list' then
          record_list(args[1].owner, args[1].name, 'raw')
        else
          walk_expr(args[1], 'raw')
        end
        for i = 2, #args do walk_expr(args[i], 'raw') end
        return
      end
      if name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or
          name == 'mod' or name == 'round' then
        for _, arg in ipairs(args) do walk_expr(arg, 'num') end
        return
      end
      if name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
          name == 'le' or name == 'ge' then
        for _, arg in ipairs(args) do walk_expr(arg, 'cmp') end
        return
      end
      if name == 'mathop' then
        if args[1] then walk_expr(args[1], 'raw') end
        if args[2] then walk_expr(args[2], 'num') end
        return
      end
      if name == 'random' then
        for _, arg in ipairs(args) do walk_expr(arg, 'num') end
        return
      end
      for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
    end
    walk_expr = function(expr, ctx)
      if type(expr) ~= 'table' then return end
      local k = expr.k
      if k == 'var' then
        record_var(expr.owner, expr.name, ctx)
        return
      end
      if k == 'list' then
        record_list(expr.owner, expr.name, ctx)
        return
      end
      if k == 'listr' then
        record_list(expr.list.owner, expr.list.name, ctx)
        walk_expr(expr.idx, 'num')
        return
      end
      if k == 'bin' then
        local op = expr.op
        if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
          walk_expr(expr.left, 'num')
          walk_expr(expr.right, 'num')
        elseif op == '==' or op == '~=' or op == '<' or op == '>' or
            op == '<=' or op == '>=' then
          walk_expr(expr.left, 'cmp')
          walk_expr(expr.right, 'cmp')
        else
          walk_expr(expr.left, 'raw')
          walk_expr(expr.right, 'raw')
        end
        return
      end
      if k == 'un' then
        walk_expr(expr.value, expr.op == '-' and 'num' or 'raw')
        return
      end
      if k == 'bool' then
        walk_expr(expr.value, 'raw')
        return
      end
      if k == 'coalesce' then
        walk_expr(expr.left, 'raw')
        walk_expr(expr.right, 'raw')
        return
      end
      if k == 'len' then
        if not (type(expr.value) == 'table' and expr.value.k == 'list') then
          walk_expr(expr.value, 'raw')
        end
        return
      end
      if k == 'index' then
        walk_expr(expr.base, 'raw')
        walk_expr(expr.index, 'raw')
        return
      end
      if k == 'table' then
        for _, item in ipairs(expr.items or {}) do walk_expr(item, 'raw') end
        return
      end
      if k == 'call' then
        walk_call(expr, ctx)
        return
      end
      if k == 'method' then
        for _, arg in ipairs(expr.args or {}) do walk_expr(arg, 'raw') end
        return
      end
      if k == 'tcall' then
        local args = expr.args or {}
        if expr.name == 'insert' then
          local list_node = args[1]
          if list_node and list_node.k == 'list' then
            walk_expr(args[2], list_ctx(list_node.owner, list_node.name))
          else
            for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
          end
          return
        end
        if expr.name == 'remove' then
          local list_node = args[1]
          if list_node and list_node.k == 'list' then
            walk_expr(args[2], 'num')
          else
            for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
          end
          return
        end
        if expr.name == 'list_delete_all' or expr.name == 'list_length' then
          if not (args[1] and args[1].k == 'list') then walk_expr(args[1], 'raw') end
          return
        end
        for _, arg in ipairs(args) do walk_expr(arg, 'raw') end
        return
      end
    end
    local function walk_stmt(stmt)
      if type(stmt) ~= 'table' then return end
      local k = stmt.k
      if k == 'setvar' then
        walk_expr(stmt.value, var_ctx(stmt.owner, stmt.name))
      elseif k == 'changevar' then
        walk_expr(stmt.value, 'num')
      elseif k == 'assign' then
        walk_expr(stmt.target, 'raw')
        walk_expr(stmt.value, 'raw')
      elseif k == 'if' then
        walk_expr(stmt.cond, 'raw')
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
        for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
      elseif k == 'repeat' then
        walk_expr(stmt.count, 'num')
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'forever' then
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'repeat_until' or k == 'while' then
        walk_expr(stmt.cond, 'raw')
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'wait_until' then
        walk_expr(stmt.cond, 'raw')
      elseif k == 'foreach' then
        if type(stmt.list_expr) == 'table' and stmt.list_expr.k == 'list' then
          record_list(stmt.list_expr.owner, stmt.list_expr.name,
            var_ctx(stmt.owner, stmt.name))
        else
          walk_expr(stmt.list_expr, 'raw')
        end
        walk_expr(stmt.count_expr, 'num')
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'callproc' then
        local callee = procs_by_key[stmt.key]
        for index, arg in ipairs(stmt.args or {}) do
          local callee_param = callee and callee.params[index]
          if callee_param then
            walk_expr(arg, { kind = 'param', param = callee_param })
          else
            walk_expr(arg, 'raw')
          end
        end
      elseif k == 'call' or k == 'method' or k == 'tcall' then
        walk_expr(stmt, 'raw')
      end
    end
    for _, script in ipairs(target.parser.scripts or {}) do
      for _, statement in ipairs(script.body or {}) do walk_stmt(statement) end
    end
    for _, procedure in ipairs(target.parser.procedures or {}) do
      for _, statement in ipairs(procedure.body or {}) do walk_stmt(statement) end
    end
  end
  return list_constraints, var_constraints, numeric_list_reads
end

-- Variables whose numeric shadow is actually read by generated code. A
-- variable that is only ever read raw never needs its numeric shadow kept up
-- to date, so a write to it can skip the coercion and the shadow store.
infer.collect_numeric_reads = function(targets)
  local num_read_locals, num_read_globals = {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    local bucket = {}
    num_read_locals[tname] = bucket
    local procs_by_key = {}
    for _, procedure in ipairs(target.parser.procedures or {}) do
      procs_by_key[procedure.key] = procedure
    end
    local function mark(owner, name)
      if owner == 'global' then num_read_globals[name] = true
      else bucket[name] = true end
    end
    local walk_expr
    local function walk_call(expr)
      local name = expr.name
      local args = expr.args or {}
      if name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or
          name == 'mod' or name == 'round' then
        for _, arg in ipairs(args) do walk_expr(arg, true) end
        return
      end
      if name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
          name == 'le' or name == 'ge' then
        for _, arg in ipairs(args) do walk_expr(arg, true) end
        return
      end
      if name == 'mathop' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
        return
      end
      if name == 'random' then
        for _, arg in ipairs(args) do walk_expr(arg, true) end
        return
      end
      if name == 'list_item' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
        return
      end
      if name == 'list_set' or name == 'list_replace' or name == 'list_insert' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
        if args[3] then walk_expr(args[3], true) end
        return
      end
      if name == 'list_add' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
        return
      end
      if name == 'list_delete' or name == 'list_remove' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
        return
      end
      for _, arg in ipairs(args) do walk_expr(arg, false) end
    end
    walk_expr = function(expr, numeric)
      if type(expr) ~= 'table' then return end
      local k = expr.k
      if k == 'var' then
        if numeric then mark(expr.owner, expr.name) end
        return
      end
      if k == 'bin' then
        local op = expr.op
        if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
          walk_expr(expr.left, true)
          walk_expr(expr.right, true)
        elseif op == '==' or op == '~=' or op == '<' or op == '>' or
            op == '<=' or op == '>=' then
          walk_expr(expr.left, true)
          walk_expr(expr.right, true)
        else
          walk_expr(expr.left, false)
          walk_expr(expr.right, false)
        end
        return
      end
      if k == 'un' or k == 'bool' or k == 'len' then
        walk_expr(expr.value, false)
        return
      end
      if k == 'coalesce' then
        walk_expr(expr.left, false)
        walk_expr(expr.right, false)
        return
      end
      if k == 'index' then
        walk_expr(expr.base, false)
        walk_expr(expr.index, false)
        return
      end
      if k == 'listr' then
        walk_expr(expr.idx, true)
        return
      end
      if k == 'table' then
        for _, item in ipairs(expr.items or {}) do walk_expr(item, false) end
        return
      end
      if k == 'call' then walk_call(expr); return end
      if k == 'method' then
        for _, arg in ipairs(expr.args or {}) do walk_expr(arg, false) end
        return
      end
      if k == 'tcall' then
        local args = expr.args or {}
        if expr.name == 'insert' then
          if args[1] then walk_expr(args[1], false) end
          if args[2] then walk_expr(args[2], true) end
          if args[3] then walk_expr(args[3], true) end
        elseif expr.name == 'remove' then
          if args[1] then walk_expr(args[1], false) end
          if args[2] then walk_expr(args[2], true) end
        else
          for _, arg in ipairs(args) do walk_expr(arg, false) end
        end
        return
      end
    end
    local function walk_stmt(stmt)
      if type(stmt) ~= 'table' then return end
      local k = stmt.k
      if k == 'setvar' then
        walk_expr(stmt.value, false)
      elseif k == 'changevar' then
        mark(stmt.owner, stmt.name)
        walk_expr(stmt.value, true)
      elseif k == 'assign' then
        walk_expr(stmt.target, false)
        walk_expr(stmt.value, false)
      elseif k == 'if' then
        walk_expr(stmt.cond, false)
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
        for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
      elseif k == 'repeat' then
        walk_expr(stmt.count, true)
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'forever' then
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'repeat_until' or k == 'while' then
        walk_expr(stmt.cond, false)
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'wait_until' then
        walk_expr(stmt.cond, false)
      elseif k == 'foreach' then
        walk_expr(stmt.list_expr, false)
        walk_expr(stmt.count_expr, true)
        for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      elseif k == 'callproc' then
        local callee = procs_by_key[stmt.key]
        for index, arg in ipairs(stmt.args or {}) do
          local callee_param = callee and callee.params[index]
          if callee_param and callee_param.numeric and not callee_param.raw_used and
              not callee_param.compared then
            walk_expr(arg, true)
          else
            walk_expr(arg, false)
          end
        end
      elseif k == 'call' or k == 'method' or k == 'tcall' then
        walk_expr(stmt, false)
      end
    end
    for _, script in ipairs(target.parser.scripts or {}) do
      for _, statement in ipairs(script.body or {}) do walk_stmt(statement) end
    end
    for _, procedure in ipairs(target.parser.procedures or {}) do
      for _, statement in ipairs(procedure.body or {}) do walk_stmt(statement) end
    end
  end
  return num_read_locals, num_read_globals
end

-- Per-procedure forward dataflow over variable types. Scratch projects reuse
-- the same variable names for unrelated temporaries across procedures, so the
-- whole-project classification cannot prove that a loop counter is numeric
-- when another procedure stores a string in the same name. Inside a warp
-- procedure no other thread runs, so a forward pass from the project-wide
-- classification can prove a variable numeric at the point it is read. Each
-- statement is annotated with the state before it; the emitter consults that
-- state for comparisons, numeric coercions and the direct-write fast path.
infer.analyze_flow = function(target, tables)
  local tname = target.name
  local numeric_locals = tables.numeric_locals[tname] or {}
  local number_locals = tables.number_locals[tname] or {}
  local finite_locals = tables.finite_locals[tname] or {}
  local nonzero_locals = tables.nonzero_locals[tname] or {}
  local numeric_globals = tables.numeric_globals
  local number_globals = tables.number_globals
  local finite_globals = tables.finite_globals
  local nonzero_globals = tables.nonzero_globals
  ACTIVE_LOCAL_LISTS = tables.numeric_local_lists[tname] or {}
  ACTIVE_LOCAL_NUMBER_LISTS = tables.number_local_lists[tname] or {}
  emit_util.active_finite_lists = tables.finite_local_lists[tname] or {}
  emit_util.active_numeric_locals = numeric_locals
  emit_util.numeric_globals = numeric_globals
  emit_util.active_finite_locals = finite_locals
  emit_util.active_nonzero_locals = nonzero_locals
  emit_util.finite_globals = finite_globals
  emit_util.nonzero_globals = nonzero_globals

  local function copy_set(src)
    local out = {}
    for k, v in pairs(src or {}) do if v then out[k] = true end end
    return out
  end
  local function intersect_set(a, b)
    local out = {}
    for k, v in pairs(a or {}) do if v and b and b[k] then out[k] = true end end
    return out
  end
  local function state_copy(s)
    return {
      locals = { num = copy_set(s.locals.num), number = copy_set(s.locals.number),
                finite = copy_set(s.locals.finite), nonzero = copy_set(s.locals.nonzero) },
      globals = { num = copy_set(s.globals.num), number = copy_set(s.globals.number),
                 finite = copy_set(s.globals.finite), nonzero = copy_set(s.globals.nonzero) },
    }
  end
  local function state_intersect(a, b)
    return {
      locals = { num = intersect_set(a.locals.num, b.locals.num),
                number = intersect_set(a.locals.number, b.locals.number),
                finite = intersect_set(a.locals.finite, b.locals.finite),
                nonzero = intersect_set(a.locals.nonzero, b.locals.nonzero) },
      globals = { num = intersect_set(a.globals.num, b.globals.num),
                 number = intersect_set(a.globals.number, b.globals.number),
                 finite = intersect_set(a.globals.finite, b.globals.finite),
                 nonzero = intersect_set(a.globals.nonzero, b.globals.nonzero) },
    }
  end
  local function state_equal(a, b)
    for _, scope in ipairs({ 'locals', 'globals' }) do
      for _, kind in ipairs({ 'num', 'number', 'finite', 'nonzero' }) do
        local sa, sb = a[scope][kind], b[scope][kind]
        for k in pairs(sa) do if not sb[k] then return false end end
        for k in pairs(sb) do if not sa[k] then return false end end
      end
    end
    return true
  end
  local function state_get(s, owner, name, kind)
    local scope = owner == 'local' and s.locals or s.globals
    return scope[kind][name] == true
  end
  local function state_set(s, owner, name, num, number, finite, nonzero)
    local scope = owner == 'local' and s.locals or s.globals
    if num then scope.num[name] = true else scope.num[name] = nil end
    if number then scope.number[name] = true else scope.number[name] = nil end
    if finite then scope.finite[name] = true else scope.finite[name] = nil end
    if nonzero then scope.nonzero[name] = true else scope.nonzero[name] = nil end
  end
  local function state_clear(s, owner, name)
    state_set(s, owner, name, false, false, false, false)
  end
  local function initial_state()
    return {
      locals = { num = copy_set(numeric_locals), number = copy_set(number_locals),
                finite = copy_set(finite_locals), nonzero = copy_set(nonzero_locals) },
      globals = { num = copy_set(numeric_globals), number = copy_set(number_globals),
                 finite = copy_set(finite_globals), nonzero = copy_set(nonzero_globals) },
    }
  end
  local function expr_num(expr, state)
    return infer.expr_is_numeric_value(expr, state.locals.num, state.globals.num,
      state.locals.num, state.globals.num, false)
  end
  local function expr_number(expr, state)
    return infer.expr_is_number_value(expr, state.locals.num, state.globals.num,
      state.locals.num, state.globals.num, state.locals.number, state.globals.number)
  end
  local function expr_finite(expr, state)
    return emit_util.expr_is_finite(expr, state.locals.finite, state.globals.finite,
      state.locals.nonzero, state.globals.nonzero)
  end
  local function expr_nonzero(expr, state)
    return emit_util.expr_is_nonzero(expr, state.locals.nonzero, state.globals.nonzero)
  end
  local function refine_var_nonzero(state, expr, nonzero)
    if type(expr) ~= 'table' or expr.k ~= 'var' then return end
    local scope = expr.owner == 'local' and state.locals or state.globals
    if nonzero then scope.nonzero[expr.name] = true else scope.nonzero[expr.name] = nil end
  end
  local function refine_condition(state, cond, truth)
    if type(cond) ~= 'table' then return end
    local k = cond.k
    if k == 'un' and cond.op == 'not' then
      refine_condition(state, cond.value, not truth)
      return
    end
    if k == 'bool' then
      refine_condition(state, cond.value, truth)
      return
    end
    if k == 'bin' then
      local op = cond.op
      if op == 'and' then
        if truth then
          refine_condition(state, cond.left, true)
          refine_condition(state, cond.right, true)
        end
        return
      elseif op == 'or' then
        if not truth then
          refine_condition(state, cond.left, false)
          refine_condition(state, cond.right, false)
        end
        return
      end
      local left, right, cmp = cond.left, cond.right, op
      local flip = { ['<'] = '>', ['>'] = '<', ['<='] = '>=', ['>='] = '<=', ['=='] = '==', ['~='] = '~=' }
      local negate = { ['<'] = '>=', ['>'] = '<=', ['<='] = '>', ['>='] = '<', ['=='] = '~=', ['~='] = '==' }
      if not flip[cmp] then return end
      local c
      if type(left) == 'table' and left.k == 'var' and type(right) == 'table' and right.k == 'lit' then
        if type(right.value) == 'number' then c = right.value
        elseif type(right.value) == 'string' then c = js_number(right.value) end
      elseif type(right) == 'table' and right.k == 'var' and type(left) == 'table' and left.k == 'lit' then
        if type(left.value) == 'number' then c = left.value
        elseif type(left.value) == 'string' then c = js_number(left.value) end
        if c ~= nil then left, right, cmp = right, left, flip[cmp] end
      end
      if c == nil then return end
      if not truth then cmp = negate[cmp] end
      if cmp == '==' then
        refine_var_nonzero(state, left, c ~= 0)
      elseif cmp == '~=' then
        if c == 0 then refine_var_nonzero(state, left, true) end
      elseif cmp == '>' then
        if c >= 0 then refine_var_nonzero(state, left, true) end
      elseif cmp == '>=' then
        if c >= 1 then refine_var_nonzero(state, left, true) end
      elseif cmp == '<' then
        if c <= 0 then refine_var_nonzero(state, left, true) end
      elseif cmp == '<=' then
        if c <= -1 then refine_var_nonzero(state, left, true) end
      end
      return
    end
    if k == 'call' then
      local name = cond.name
      if name == 'and_' or name == 'or_' then
        local args = cond.args or {}
        if name == 'and_' then
          if truth then
            refine_condition(state, args[1], true)
            refine_condition(state, args[2], true)
          end
        elseif not truth then
          refine_condition(state, args[1], false)
          refine_condition(state, args[2], false)
        end
        return
      end
      local op = ({ gt = '>', lt = '<', ge = '>=', le = '<=', eq = '==', not_eq = '~=' })[name]
      if op and #(cond.args or {}) >= 2 then
        refine_condition(state, { k = 'bin', op = op, left = cond.args[1], right = cond.args[2] }, truth)
      end
    end
  end

  local direct_writes, direct_reads, direct_props, callees = {}, {}, {}, {}
  local global_state = initial_state()
  local function merge_props(bucket, name, props)
    local existing = bucket[name]
    if existing == nil then
      bucket[name] = { num = props.num, number = props.number,
        finite = props.finite, nonzero = props.nonzero }
    else
      existing.num = existing.num and props.num
      existing.number = existing.number and props.number
      existing.finite = existing.finite and props.finite
      existing.nonzero = existing.nonzero and props.nonzero
    end
  end
  for _, procedure in ipairs(target.parser.procedures or {}) do
    local writes = { locals = {}, globals = {} }
    local reads = { locals = {}, globals = {} }
    local props = { locals = {}, globals = {} }
    local calls = {}
    local function walk(node)
      if type(node) ~= 'table' then return end
      local k = node.k
      if k == 'var' then
        if node.owner == 'global' then reads.globals[node.name] = true
        else reads.locals[node.name] = true end
      elseif k == 'setvar' or k == 'changevar' or k == 'foreach' then
        local owner = node.owner == 'global' and 'globals' or 'locals'
        writes[owner][node.name] = true
        local p
        if k == 'setvar' then
          p = { num = expr_num(node.value, global_state),
            number = expr_number(node.value, global_state),
            finite = expr_finite(node.value, global_state),
            nonzero = expr_nonzero(node.value, global_state) }
        elseif k == 'changevar' then
          p = { num = true, number = true, finite = false, nonzero = false }
        elseif node.count_expr then
          p = { num = true, number = true, finite = true, nonzero = true }
        elseif node.list_expr and node.list_expr.k == 'list' then
          local lo, ln = node.list_expr.owner, node.list_expr.name
          p = { num = list_is_numeric(lo, ln), number = list_is_number(lo, ln),
            finite = emit_util.list_is_finite(lo, ln), nonzero = false }
        else
          p = { num = false, number = false, finite = false, nonzero = false }
        end
        merge_props(props[owner], node.name, p)
        if k == 'changevar' then
          if node.owner == 'global' then reads.globals[node.name] = true
          else reads.locals[node.name] = true end
        end
      elseif k == 'callproc' then
        calls[#calls + 1] = node.key
      end
      if k == 'if' then
        walk(node.cond)
        for _, inner in ipairs(node.body or {}) do walk(inner) end
        for _, inner in ipairs(node.orelse or {}) do walk(inner) end
      elseif k == 'repeat' then
        walk(node.count)
        for _, inner in ipairs(node.body or {}) do walk(inner) end
      elseif k == 'forever' then
        for _, inner in ipairs(node.body or {}) do walk(inner) end
      elseif k == 'repeat_until' or k == 'while' then
        walk(node.cond)
        for _, inner in ipairs(node.body or {}) do walk(inner) end
      elseif k == 'wait_until' then
        walk(node.cond)
      elseif k == 'foreach' then
        walk(node.list_expr)
        walk(node.count_expr)
        for _, inner in ipairs(node.body or {}) do walk(inner) end
      elseif k == 'setvar' or k == 'changevar' then
        walk(node.value)
      elseif k == 'assign' then
        walk(node.target)
        walk(node.value)
      elseif k == 'call' or k == 'method' or k == 'tcall' or k == 'callproc' then
        for _, arg in ipairs(node.args or {}) do walk(arg) end
      end
    end
    for _, statement in ipairs(procedure.body or {}) do walk(statement) end
    direct_writes[procedure.key] = writes
    direct_reads[procedure.key] = reads
    direct_props[procedure.key] = props
    callees[procedure.key] = calls
  end
  local proc_writes, proc_reads, proc_props = {}, {}, {}
  for key, writes in pairs(direct_writes) do
    proc_writes[key] = { locals = copy_set(writes.locals), globals = copy_set(writes.globals), all = false }
    local reads = direct_reads[key]
    proc_reads[key] = { locals = copy_set(reads.locals), globals = copy_set(reads.globals), all = false }
    local props = direct_props[key]
    local locals, globals = {}, {}
    for name, p in pairs(props.locals) do
      locals[name] = { num = p.num, number = p.number, finite = p.finite, nonzero = p.nonzero }
    end
    for name, p in pairs(props.globals) do
      globals[name] = { num = p.num, number = p.number, finite = p.finite, nonzero = p.nonzero }
    end
    proc_props[key] = { locals = locals, globals = globals }
  end
  for _ = 1, 16 do
    local changed = false
    for key, calls in pairs(callees) do
      local target_writes = proc_writes[key]
      local target_reads = proc_reads[key]
      local target_props = proc_props[key]
      for _, callee_key in ipairs(calls) do
        local callee_writes = proc_writes[callee_key]
        local callee_reads = proc_reads[callee_key]
        local callee_props = proc_props[callee_key]
        if callee_writes == nil or callee_writes.all then
          if not target_writes.all then target_writes.all = true; changed = true end
        else
          for name in pairs(callee_writes.locals) do
            if not target_writes.locals[name] then target_writes.locals[name] = true; changed = true end
          end
          for name in pairs(callee_writes.globals) do
            if not target_writes.globals[name] then target_writes.globals[name] = true; changed = true end
          end
          if callee_props then
            for name, p in pairs(callee_props.locals) do
              local existing = target_props.locals[name]
              if existing == nil then
                target_props.locals[name] = { num = p.num, number = p.number,
                  finite = p.finite, nonzero = p.nonzero }
                changed = true
              else
                if existing.num and not p.num then existing.num = false; changed = true end
                if existing.number and not p.number then existing.number = false; changed = true end
                if existing.finite and not p.finite then existing.finite = false; changed = true end
                if existing.nonzero and not p.nonzero then existing.nonzero = false; changed = true end
              end
            end
            for name, p in pairs(callee_props.globals) do
              local existing = target_props.globals[name]
              if existing == nil then
                target_props.globals[name] = { num = p.num, number = p.number,
                  finite = p.finite, nonzero = p.nonzero }
                changed = true
              else
                if existing.num and not p.num then existing.num = false; changed = true end
                if existing.number and not p.number then existing.number = false; changed = true end
                if existing.finite and not p.finite then existing.finite = false; changed = true end
                if existing.nonzero and not p.nonzero then existing.nonzero = false; changed = true end
              end
            end
          end
        end
        if callee_reads == nil or callee_reads.all then
          if not target_reads.all then target_reads.all = true; changed = true end
        else
          for name in pairs(callee_reads.locals) do
            if not target_reads.locals[name] then target_reads.locals[name] = true; changed = true end
          end
          for name in pairs(callee_reads.globals) do
            if not target_reads.globals[name] then target_reads.globals[name] = true; changed = true end
          end
        end
      end
    end
    if not changed then break end
  end
  CLASS.proc_writes = CLASS.proc_writes or {}
  CLASS.proc_reads = CLASS.proc_reads or {}
  CLASS.proc_write_props = CLASS.proc_write_props or {}
  CLASS.proc_writes[target.name] = proc_writes
  CLASS.proc_reads[target.name] = proc_reads
  CLASS.proc_write_props[target.name] = proc_props

  local analyze_stmt, analyze_body
  analyze_body = function(body, state)
    local current = state
    for _, statement in ipairs(body or {}) do
      current = analyze_stmt(statement, current)
    end
    return current
  end
  analyze_stmt = function(statement, state)
    statement._flow = state
    local k = statement.k
    if k == 'setvar' then
      local post = state_copy(state)
      state_set(post, statement.owner, statement.name,
        expr_num(statement.value, state), expr_number(statement.value, state),
        expr_finite(statement.value, state), expr_nonzero(statement.value, state))
      return post
    elseif k == 'changevar' then
      local post = state_copy(state)
      state_set(post, statement.owner, statement.name, true, true, false, false)
      return post
    elseif k == 'if' then
      local then_state = state_copy(state)
      local else_state = state_copy(state)
      refine_condition(then_state, statement.cond, true)
      refine_condition(else_state, statement.cond, false)
      local then_post = analyze_body(statement.body, then_state)
      local orelse = statement.orelse or {}
      local else_post
      if #orelse > 0 then
        else_post = analyze_body(orelse, else_state)
      else
        else_post = else_state
      end
      return state_intersect(then_post, else_post)
    elseif k == 'repeat' or k == 'while' or k == 'repeat_until' or k == 'forever' then
      local entry = state
      local body_entry = state_copy(state)
      local body_exit = body_entry
      for _ = 1, 8 do
        body_exit = analyze_body(statement.body, state_copy(body_entry))
        local next_entry = state_intersect(entry, body_exit)
        if state_equal(next_entry, body_entry) then break end
        body_entry = next_entry
      end
      analyze_body(statement.body, state_copy(body_entry))
      return body_entry
    elseif k == 'foreach' then
      local body_state = state_copy(state)
      local owner, name = statement.owner, statement.name
      if statement.count_expr then
        state_set(body_state, owner, name, true, true, true, true)
      elseif statement.list_expr then
        local list_node = statement.list_expr
        local num, number, finite = false, false, false
        if list_node.k == 'list' then
          num = list_is_numeric(list_node.owner, list_node.name)
          number = list_is_number(list_node.owner, list_node.name)
          finite = emit_util.list_is_finite(list_node.owner, list_node.name)
        end
        state_set(body_state, owner, name, num, number, finite, false)
      else
        state_set(body_state, owner, name, false, false, false, false)
      end
      local body_exit = analyze_body(statement.body, body_state)
      local result = state_intersect(state, body_exit)
      state_set(result, owner, name,
        state_get(state, owner, name, 'num'), state_get(state, owner, name, 'number'),
        state_get(state, owner, name, 'finite'), state_get(state, owner, name, 'nonzero'))
      return result
    elseif k == 'callproc' then
      local post = state_copy(state)
      local writes = proc_writes[statement.key]
      if writes == nil or writes.all then
        post.locals = { num = {}, number = {}, finite = {}, nonzero = {} }
        post.globals = { num = {}, number = {}, finite = {}, nonzero = {} }
      else
        local props = proc_props[statement.key]
        for name in pairs(writes.locals) do
          local old_num, old_number = state.locals.num[name], state.locals.number[name]
          local old_finite, old_nonzero = state.locals.finite[name], state.locals.nonzero[name]
          state_clear(post, 'local', name)
          local p = props and props.locals[name]
          if p then
            if old_num and p.num then post.locals.num[name] = true end
            if old_number and p.number then post.locals.number[name] = true end
            if old_finite and p.finite then post.locals.finite[name] = true end
            if old_nonzero and p.nonzero then post.locals.nonzero[name] = true end
          end
        end
        for name in pairs(writes.globals) do
          local old_num, old_number = state.globals.num[name], state.globals.number[name]
          local old_finite, old_nonzero = state.globals.finite[name], state.globals.nonzero[name]
          state_clear(post, 'global', name)
          local p = props and props.globals[name]
          if p then
            if old_num and p.num then post.globals.num[name] = true end
            if old_number and p.number then post.globals.number[name] = true end
            if old_finite and p.finite then post.globals.finite[name] = true end
            if old_nonzero and p.nonzero then post.globals.nonzero[name] = true end
          end
        end
      end
      return post
    else
      return state_copy(state)
    end
  end

  for _, procedure in ipairs(target.parser.procedures or {}) do
    local state = initial_state()
    procedure._flow = state
    analyze_body(procedure.body, state)
  end
  for _, script in ipairs(target.parser.scripts or {}) do
    local state = initial_state()
    script._flow = state
    analyze_body(script.body, state)
  end
end

-- A warp procedure whose own body contains no stop_this_script can be called
-- directly: its body never yields, so the warp-depth bookkeeping and the
-- protected call that call_procedure wraps around every custom block are
-- unobservable. Callees that do contain stop_this_script (or are non-warp)
-- stay non-direct and are still called through the wrapper, which catches the
-- sentinel and sets warp_depth for them. The emitter marks direct definitions
-- and the runtime exposes the raw body as the target method, removing two Lua
-- calls and a pcall per invocation.
function infer.direct_procedures(procedures)
  local by_key = {}
  for _, procedure in ipairs(procedures) do by_key[procedure.key] = procedure end
  local direct = {}
  local missing_args = {}
  local function walk(node, owner_key)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == 'call' then
      if node.name == 'stop_this_script' then
        direct[owner_key] = false
      end
      for _, arg in ipairs(node.args or {}) do walk(arg, owner_key) end
    elseif k == 'callproc' then
      local callee = by_key[node.key]
      if callee == nil then
        direct[owner_key] = false
      elseif #(node.args or {}) < #(callee.params or {}) then
        missing_args[node.key] = true
      end
      for _, arg in ipairs(node.args or {}) do walk(arg, owner_key) end
    elseif k == 'if' then
      walk(node.cond, owner_key)
      for _, inner in ipairs(node.body or {}) do walk(inner, owner_key) end
      for _, inner in ipairs(node.orelse or {}) do walk(inner, owner_key) end
    elseif k == 'repeat' then
      walk(node.count, owner_key)
      for _, inner in ipairs(node.body or {}) do walk(inner, owner_key) end
    elseif k == 'forever' then
      for _, inner in ipairs(node.body or {}) do walk(inner, owner_key) end
    elseif k == 'repeat_until' or k == 'while' then
      walk(node.cond, owner_key)
      for _, inner in ipairs(node.body or {}) do walk(inner, owner_key) end
    elseif k == 'wait_until' then
      walk(node.cond, owner_key)
    elseif k == 'foreach' then
      walk(node.list_expr, owner_key)
      walk(node.count_expr, owner_key)
      for _, inner in ipairs(node.body or {}) do walk(inner, owner_key) end
    elseif k == 'setvar' or k == 'changevar' then
      walk(node.value, owner_key)
    elseif k == 'assign' then
      walk(node.target, owner_key)
      walk(node.value, owner_key)
    elseif k == 'method' or k == 'tcall' then
      for _, arg in ipairs(node.args or {}) do walk(arg, owner_key) end
    elseif k == 'bin' or k == 'coalesce' then
      walk(node.left, owner_key)
      walk(node.right, owner_key)
    elseif k == 'un' or k == 'bool' or k == 'len' then
      walk(node.value, owner_key)
    elseif k == 'index' then
      walk(node.base, owner_key)
      walk(node.index, owner_key)
    elseif k == 'listr' then
      walk(node.idx, owner_key)
    elseif k == 'table' then
      for _, item in ipairs(node.items or {}) do walk(item, owner_key) end
    end
  end
  for _, procedure in ipairs(procedures) do
    direct[procedure.key] = procedure.warp == true
    for _, statement in ipairs(procedure.body or {}) do
      walk(statement, procedure.key)
    end
  end
  for key in pairs(missing_args) do
    direct[key] = false
  end
  return direct
end

-- Count the scratch.num(param) calls a procedure body will emit, so a
-- parameter read numerically more than once can be coerced once at entry.
function infer.count_param_coercions(procedure, procs_by_key)
  local counts = {}
  local function count(ref)
    if ref then counts[ref] = (counts[ref] or 0) + 1 end
  end
  local function walk_expr(expr, numeric)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'param' then
      if numeric and not (expr.ref and expr.ref.numeric) then count(expr.ref) end
      return
    end
    if k == 'bin' then
      local op = expr.op
      if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
        walk_expr(expr.left, true)
        walk_expr(expr.right, true)
      else
        walk_expr(expr.left, false)
        walk_expr(expr.right, false)
      end
      return
    end
    if k == 'call' then
      local args = expr.args or {}
      if expr.name == 'mathop' and args[1] and args[1].k == 'lit' and
          type(args[1].value) == 'string' then
        local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or args[1].value)
        local fold = (op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sqrt' or
                      op == 'ln' or op == 'log' or op == 'e ^' or op == '10 ^')
        walk_expr(args[1], false)
        if args[2] then walk_expr(args[2], fold) end
      else
        for _, arg in ipairs(args) do walk_expr(arg, false) end
      end
      return
    end
    if k == 'method' or k == 'tcall' then
      for _, arg in ipairs(expr.args or {}) do walk_expr(arg, false) end
      return
    end
    if k == 'coalesce' then
      walk_expr(expr.left, false)
      walk_expr(expr.right, false)
      return
    end
    if k == 'index' then
      walk_expr(expr.base, false)
      walk_expr(expr.index, false)
      return
    end
    if k == 'listr' then
      walk_expr(expr.idx, false)
      return
    end
    if k == 'len' or k == 'un' or k == 'bool' then
      walk_expr(expr.value, false)
      return
    end
    if k == 'table' then
      for _, item in ipairs(expr.items or {}) do walk_expr(item, false) end
      return
    end
  end
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' then
      walk_expr(stmt.value, false)
    elseif k == 'changevar' then
      walk_expr(stmt.value, true)
    elseif k == 'assign' then
      walk_expr(stmt.target, false)
      walk_expr(stmt.value, false)
    elseif k == 'if' then
      walk_expr(stmt.cond, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
    elseif k == 'repeat' then
      walk_expr(stmt.count, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'forever' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'repeat_until' or k == 'while' then
      walk_expr(stmt.cond, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'wait_until' then
      walk_expr(stmt.cond, false)
    elseif k == 'foreach' then
      walk_expr(stmt.list_expr, false)
      walk_expr(stmt.count_expr, false)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    elseif k == 'call' or k == 'method' or k == 'tcall' then
      for _, arg in ipairs(stmt.args or {}) do walk_expr(arg, false) end
    elseif k == 'callproc' then
      local callee = procs_by_key and procs_by_key[stmt.key]
      for index, arg in ipairs(stmt.args or {}) do
        local callee_param = callee and callee.params[index]
        if callee_param and callee_param.numeric and not callee_param.raw_used and
            not callee_param.compared then
          if type(arg) == 'table' and arg.k == 'param' then
            if not (arg.ref and arg.ref.numeric) then count(arg.ref) end
          else
            walk_expr(arg, false)
          end
        else
          walk_expr(arg, false)
        end
      end
    end
  end
  for _, statement in ipairs(procedure.body or {}) do walk_stmt(statement) end
  for _, param in ipairs(procedure.params) do
    param.coerce_uses = counts[param] or 0
  end
end

-- One fixpoint over variables, lists and procedure parameters.  A variable
-- is numeric when every value it can hold is numeric-coercible (its numeric
-- shadow is then always a number), strict-numeric when it can never hold the
-- empty string, and number-valued when it always holds an actual Lua number.
-- A list is numeric when every item is a non-empty number or numeric string,
-- and a number-list when every item is an actual Lua number.  A parameter is
-- numeric when every call site passes an actual Lua number.
local function classify_project(stage, sprites)
  local targets = { stage }
  for _, sprite in ipairs(sprites) do targets[#targets + 1] = sprite end

  local local_var_writes, global_var_writes = {}, {}
  local local_list_writes, global_list_writes = {}, {}
  local var_init_numeric, var_init_strict, var_init_number = {}, {}, {}
  local var_init_finite, var_init_nonzero = {}, {}
  local list_init_numeric, list_init_number = {}, {}
  local list_init_finite = {}
  local declared_locals, declared_globals = {}, {}
  local known_locals, known_globals = {}, {}
  local calls_by_proc = {}

  local function merge_state(previous, state, positive, negative)
    if previous == nil then return state end
    if previous == negative or state == negative then return negative end
    if previous == positive or state == positive then return positive end
    return 'empty'
  end

  for _, target in ipairs(targets) do
    local tname = target.name
    local parser = target.parser
    local_var_writes[tname] = {}
    local_list_writes[tname] = {}
    declared_locals[tname] = {}
    known_locals[tname] = {}

    local procs_by_key = {}
    for _, procedure in ipairs(parser.procedures or {}) do
      procs_by_key[procedure.key] = procedure
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      calls_by_proc[tname .. '\1' .. procedure.key] = {}
      for _, param in ipairs(procedure.params) do
        param.numeric = (param.type ~= 'boolean')
        param.number_value = (param.type ~= 'boolean')
        param.finite = true
        param.nonzero = true
        param.raw_used = false
        param.compared = false
        param.numeric_uses = 0
      end
    end
    for _ = 1, 16 do
      local prev_raw, prev_cmp = {}, {}
      for _, procedure in ipairs(parser.procedures or {}) do
        for _, param in ipairs(procedure.params) do
          prev_raw[param] = param.raw_used
          prev_cmp[param] = param.compared
          param.raw_used = false
          param.compared = false
          param.numeric_uses = 0
        end
      end
      for _, procedure in ipairs(parser.procedures or {}) do
        infer.mark_param_uses(procedure, procs_by_key, true, prev_raw, prev_cmp)
      end
      local stable = true
      for _, procedure in ipairs(parser.procedures or {}) do
        for _, param in ipairs(procedure.params) do
          if param.raw_used ~= prev_raw[param] or param.compared ~= prev_cmp[param] then
            stable = false
          end
        end
      end
      if stable then break end
    end

    for _, variable in ipairs(target.variables or {}) do
      local name = variable.lua_name or variable.name
      local key = (target.is_stage and 'global' or tname) .. '\1' .. name
      local numeric = infer.init_is_numeric(variable.value)
      local strict = infer.init_is_strict_numeric(variable.value)
      local number = type(variable.value) == 'number'
      local finite = infer.init_is_finite_value(variable.value)
      local nonzero = infer.init_is_nonzero_value(variable.value)
      if var_init_numeric[key] == nil then
        var_init_numeric[key] = numeric
        var_init_strict[key] = strict
        var_init_number[key] = number
        var_init_finite[key] = finite
        var_init_nonzero[key] = nonzero
      else
        var_init_numeric[key] = var_init_numeric[key] and numeric
        var_init_strict[key] = var_init_strict[key] and strict
        var_init_number[key] = var_init_number[key] and number
        var_init_finite[key] = var_init_finite[key] and finite
        var_init_nonzero[key] = var_init_nonzero[key] and nonzero
      end
      if target.is_stage then
        declared_globals[name] = true
        known_globals[name] = true
      else
        declared_locals[tname][name] = true
        known_locals[tname][name] = true
      end
    end

    for _, entry in ipairs(target.lists or {}) do
      local name = entry.lua_name or entry.name
      local key = (target.is_stage and 'global' or tname) .. '\1' .. name
      local items = entry.items or {}
      local numeric_state, number_state, finite_state
      if #items == 0 then
        numeric_state, number_state, finite_state = 'empty', 'empty', 'empty'
      else
        numeric_state, number_state, finite_state = 'numeric', 'number', 'finite'
        for _, item in ipairs(items) do
          if not infer.init_list_item_is_numeric(item) then numeric_state = 'nonnumeric' end
          if not infer.init_list_item_is_number(item) then number_state = 'nonnumber' end
          if not infer.init_is_cast_safe_value(item) then finite_state = 'nonfinite' end
        end
      end
      list_init_numeric[key] = merge_state(list_init_numeric[key], numeric_state,
                                           'numeric', 'nonnumeric')
      list_init_number[key] = merge_state(list_init_number[key], number_state,
                                          'number', 'nonnumber')
      list_init_finite[key] = merge_state(list_init_finite[key], finite_state,
                                          'finite', 'nonfinite')
    end

    local found = {}
    for _, script in ipairs(parser.scripts or {}) do
      for _, statement in ipairs(script.body or {}) do collect_writes(statement, found, false) end
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      for _, statement in ipairs(procedure.body or {}) do collect_writes(statement, found, false) end
    end
    for _, write in ipairs(found) do
      if write.list_name then
        local entry = { target = tname, expr = write.value, stmt = write.stmt }
        if write.list_owner == 'global' then
          local list = global_list_writes[write.list_name] or {}
          list[#list + 1] = entry
          global_list_writes[write.list_name] = list
        else
          local bucket = local_list_writes[tname]
          local list = bucket[write.list_name] or {}
          list[#list + 1] = entry
          bucket[write.list_name] = list
        end
      else
        local entry = { target = tname, expr = write.value, foreach = write.foreach,
                        list_expr = write.list_expr, count = write.count,
                        is_change = write.is_change }
        if write.owner == 'global' then
          known_globals[write.name] = true
          local list = global_var_writes[write.name] or {}
          list[#list + 1] = entry
          global_var_writes[write.name] = list
        else
          known_locals[tname][write.name] = true
          local bucket = local_var_writes[tname]
          local list = bucket[write.name] or {}
          list[#list + 1] = entry
          bucket[write.name] = list
        end
      end
    end

    local calls = {}
    for _, script in ipairs(parser.scripts or {}) do
      for _, statement in ipairs(script.body or {}) do infer.collect_calls(statement, calls) end
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      for _, statement in ipairs(procedure.body or {}) do infer.collect_calls(statement, calls) end
    end
    for _, call in ipairs(calls) do
      local list = calls_by_proc[tname .. '\1' .. call.key]
      if list then list[#list + 1] = { args = call.args or {} } end
    end
    for _, procedure in ipairs(parser.procedures or {}) do
      local proc_calls = calls_by_proc[tname .. '\1' .. procedure.key] or {}
      procedure.call_count = #proc_calls
      for index, param in ipairs(procedure.params) do
        param.call_count = procedure.call_count
        param.single_nonletter = #proc_calls > 0
        if param.single_nonletter then
          for _, call in ipairs(proc_calls) do
            local arg = call.args[index]
            if not (type(arg) == 'table' and arg.k == 'lit' and
                type(arg.value) == 'string' and #arg.value == 1) then
              param.single_nonletter = false
              break
            end
            local byte = string.byte(arg.value)
            if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) then
              param.single_nonletter = false
              break
            end
          end
        end
      end
    end
  end

  local numeric_globals, strict_globals, number_globals = {}, {}, {}
  local numeric_locals, strict_locals, number_locals = {}, {}, {}
  local numeric_global_lists, number_global_lists = {}, {}
  local numeric_local_lists, number_local_lists = {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    numeric_locals[tname] = {}
    strict_locals[tname] = {}
    number_locals[tname] = {}
    numeric_local_lists[tname] = {}
    number_local_lists[tname] = {}
  end

  for key, ok in pairs(var_init_numeric) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then numeric_globals[name] = true
      else numeric_locals[owner][name] = true end
    end
  end
  for key, ok in pairs(var_init_strict) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then strict_globals[name] = true
      else strict_locals[owner][name] = true end
    end
  end
  for key, ok in pairs(var_init_number) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then number_globals[name] = true
      else number_locals[owner][name] = true end
    end
  end
  for name in pairs(global_var_writes) do
    if var_init_numeric['global\1' .. name] == nil then numeric_globals[name] = true end
  end
  for tname, bucket in pairs(local_var_writes) do
    for name in pairs(bucket) do
      if var_init_numeric[tname .. '\1' .. name] == nil then numeric_locals[tname][name] = true end
    end
  end
  for key, state in pairs(list_init_numeric) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if state == 'numeric' then
      if owner == 'global' then numeric_global_lists[name] = true
      else numeric_local_lists[owner][name] = true end
    end
  end
  for key, state in pairs(list_init_number) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if state == 'number' then
      if owner == 'global' then number_global_lists[name] = true
      else number_local_lists[owner][name] = true end
    end
  end
  for name in pairs(global_list_writes) do
    local state = list_init_numeric['global\1' .. name]
    if state == nil or state == 'empty' then numeric_global_lists[name] = true end
    local nstate = list_init_number['global\1' .. name]
    if nstate == nil or nstate == 'empty' then number_global_lists[name] = true end
  end
  -- A list is only numeric when every value appended to it is numeric.  A
  -- single textual append (an OBJ material name, a label) means the list is
  -- read as strings elsewhere, and coercing it would store numbers in place of
  -- those strings.
  local function list_writes_are_numeric(tname, writes)
    for _, write in ipairs(writes) do
      local expr = write.expr
      if expr ~= nil and not infer.expr_is_numeric_value(expr,
          numeric_locals[tname], numeric_globals,
          strict_locals[tname], strict_globals, false) then
        return false
      end
    end
    return true
  end
  for tname, bucket in pairs(local_list_writes) do
    for name, writes in pairs(bucket) do
      local state = list_init_numeric[tname .. '\1' .. name]
      if (state == nil or state == 'empty') and list_writes_are_numeric(tname, writes) then
        numeric_local_lists[tname][name] = true
      end
      local nstate = list_init_number[tname .. '\1' .. name]
      if (nstate == nil or nstate == 'empty') and list_writes_are_numeric(tname, writes) then
        number_local_lists[tname][name] = true
      end
    end
  end

  NUMERIC_GLOBAL_LISTS = numeric_global_lists
  NUMERIC_LOCAL_LISTS = numeric_local_lists
  NUMBER_GLOBAL_LISTS = number_global_lists
  NUMBER_LOCAL_LISTS = number_local_lists

  local finite_globals, nonzero_globals = {}, {}
  local finite_locals, nonzero_locals = {}, {}
  local finite_global_lists, finite_local_lists = {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    finite_locals[tname] = {}
    nonzero_locals[tname] = {}
    finite_local_lists[tname] = {}
  end
  for key, ok in pairs(var_init_finite) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then finite_globals[name] = true
      else finite_locals[owner][name] = true end
    end
  end
  for key, ok in pairs(var_init_nonzero) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if ok then
      if owner == 'global' then nonzero_globals[name] = true
      else nonzero_locals[owner][name] = true end
    end
  end
  for name in pairs(global_var_writes) do
    if var_init_finite['global\1' .. name] == nil then finite_globals[name] = true end
  end
  for tname, bucket in pairs(local_var_writes) do
    for name in pairs(bucket) do
      if var_init_finite[tname .. '\1' .. name] == nil then finite_locals[tname][name] = true end
    end
  end
  for key, state in pairs(list_init_finite) do
    local owner, name = key:match('^(.-)\1(.*)$')
    if state == 'finite' or state == 'empty' then
      if owner == 'global' then finite_global_lists[name] = true
      else finite_local_lists[owner][name] = true end
    end
  end
  for name in pairs(global_list_writes) do
    local state = list_init_finite['global\1' .. name]
    if state == nil or state == 'empty' then finite_global_lists[name] = true end
  end
  for tname, bucket in pairs(local_list_writes) do
    for name in pairs(bucket) do
      local state = list_init_finite[tname .. '\1' .. name]
      if state == nil or state == 'empty' then finite_local_lists[tname][name] = true end
    end
  end
  emit_util.finite_globals = finite_globals
  emit_util.finite_locals = finite_locals
  emit_util.finite_global_lists = finite_global_lists
  emit_util.finite_local_lists = finite_local_lists
  emit_util.nonzero_globals = nonzero_globals
  emit_util.nonzero_locals = nonzero_locals

  local function entry_is_numeric(entry, target_name, strict)
    ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
    ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
    if entry.is_change then return true end
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return list_is_numeric(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    return infer.expr_is_numeric_value(entry.expr, numeric_locals[target_name] or {}, numeric_globals,
                                 strict_locals[target_name] or {}, strict_globals, strict)
  end

  local function entry_is_number(entry, target_name)
    ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
    ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
    if entry.is_change then return true end
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return list_is_number(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    return infer.expr_is_number_value(entry.expr, numeric_locals[target_name] or {}, numeric_globals,
                                strict_locals[target_name] or {}, strict_globals,
                                number_locals[target_name] or {}, number_globals)
  end

  local function entry_is_numeric_flow(entry, target_name, strict)
    local flow = entry.stmt and entry.stmt._flow
    if flow then
      ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
      ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
      if entry.is_change then return true end
      if entry.foreach then
        if entry.count then return true end
        if entry.list_expr then
          return list_is_numeric(entry.list_expr.owner, entry.list_expr.name)
        end
        return false
      end
      return infer.expr_is_numeric_value(entry.expr, flow.locals.num, flow.globals.num,
        flow.locals.num, flow.globals.num, strict)
    end
    return entry_is_numeric(entry, target_name, strict)
  end

  local function entry_is_number_flow(entry, target_name)
    local flow = entry.stmt and entry.stmt._flow
    if flow then
      ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
      ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
      if entry.is_change then return true end
      if entry.foreach then
        if entry.count then return true end
        if entry.list_expr then
          return list_is_number(entry.list_expr.owner, entry.list_expr.name)
        end
        return false
      end
      return infer.expr_is_number_value(entry.expr, flow.locals.num, flow.globals.num,
        flow.locals.num, flow.globals.num, flow.locals.number, flow.globals.number)
    end
    return entry_is_number(entry, target_name)
  end

  local function entry_is_finite(entry, target_name, for_list)
    ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
    ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
    emit_util.active_finite_lists = finite_local_lists[target_name] or {}
    emit_util.active_numeric_locals = numeric_locals[target_name] or {}
    emit_util.numeric_globals = numeric_globals
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return emit_util.list_is_finite(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    if for_list then
      return emit_util.expr_is_cast_safe(entry.expr, finite_locals[target_name] or {}, finite_globals,
        nonzero_locals[target_name] or {}, nonzero_globals)
    end
    return emit_util.expr_is_finite(entry.expr, finite_locals[target_name] or {}, finite_globals,
      nonzero_locals[target_name] or {}, nonzero_globals)
  end

  local function entry_is_finite_flow(entry, target_name, for_list)
    local flow = entry.stmt and entry.stmt._flow
    if flow then
      ACTIVE_LOCAL_LISTS = numeric_local_lists[target_name] or {}
      ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[target_name] or {}
      emit_util.active_finite_lists = finite_local_lists[target_name] or {}
      emit_util.active_numeric_locals = flow.locals.num
      emit_util.numeric_globals = flow.globals.num
      if entry.foreach then
        if entry.count then return true end
        if entry.list_expr then
          return emit_util.list_is_finite(entry.list_expr.owner, entry.list_expr.name)
        end
        return false
      end
      if for_list then
        return emit_util.expr_is_cast_safe(entry.expr, flow.locals.finite, flow.globals.finite,
          flow.locals.nonzero, flow.globals.nonzero)
      end
      return emit_util.expr_is_finite(entry.expr, flow.locals.finite, flow.globals.finite,
        flow.locals.nonzero, flow.globals.nonzero)
    end
    return entry_is_finite(entry, target_name, for_list)
  end

  local function entry_is_nonzero(entry, target_name)
    if entry.is_change then return false end
    if entry.foreach then
      if entry.count then return true end
      return false
    end
    return emit_util.expr_is_nonzero(entry.expr, nonzero_locals[target_name] or {}, nonzero_globals)
  end

  local list_constraints, var_constraints, numeric_list_reads = infer.collect_read_constraints(targets)
  local function compute_read_only()
    local list_ro, var_ro = {}, {}
    for key in pairs(list_constraints) do list_ro[key] = true end
    for key in pairs(var_constraints) do var_ro[key] = true end
    local function var_numeric(key)
      local tname, name = key:match('^(.-)\1(.*)$')
      if tname == 'global' then return numeric_globals[name] == true end
      local bucket = numeric_locals[tname]
      return bucket ~= nil and bucket[name] == true
    end
    local function satisfied(constraints, is_var, key)
      if not constraints then return true end
      local tname = key:match('^(.-)\1')
      local function expr_num(e)
        if type(e) ~= 'table' then return false end
        local k = e.k
        if k == 'lit' then
          if type(e.value) == 'number' then return true end
          if type(e.value) == 'string' then return js_number(e.value) ~= nil end
          return false
        end
        if k == 'hex' then return true end
        if k == 'bin' then
          local op = e.op
          return op == '+' or op == '-' or op == '*' or op == '/' or op == '%'
        end
        if k == 'len' then return true end
        if k == 'param' then
          return e.ref ~= nil and e.ref.numeric == true and not e.ref.raw_used
        end
        if k == 'var' then
          if e.owner == 'global' then return numeric_globals[e.name] == true end
          local bucket = numeric_locals[tname]
          return bucket ~= nil and bucket[e.name] == true
        end
        if k == 'listr' then
          local owner, name = e.list.owner, e.list.name
          if owner == 'global' then return numeric_global_lists[name] == true end
          local bucket = numeric_local_lists[tname]
          return bucket ~= nil and bucket[name] == true
        end
        if k == 'call' and e.name == 'list_item' and #(e.args or {}) >= 2 and
            type(e.args[1]) == 'table' and e.args[1].k == 'list' then
          local ln, idx = e.args[1], e.args[2]
          if not (emit_util.integer_shaped(idx) or static_type(idx) == 'number') then return false end
          if ln.owner == 'global' then return numeric_global_lists[ln.name] == true end
          local bucket = numeric_local_lists[tname]
          return bucket ~= nil and bucket[ln.name] == true
        end
        if k == 'call' then
          local name = e.name
          if name == 'round' or name == 'length' or name == 'list_length' or name == 'list_index_of' then
            return true
          end
          if name == 'mathop' and #(e.args or {}) == 2 and e.args[1].k == 'lit' and
              type(e.args[1].value) == 'string' then
            local op = string.lower(string.match(e.args[1].value, '^%s*(.-)%s*$') or '')
            return op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sqrt' or
              op == 'ln' or op == 'log' or op == 'e ^' or op == '10 ^' or
              op == 'sin' or op == 'cos' or op == 'tan' or op == 'asin' or
              op == 'acos' or op == 'atan'
          end
          return false
        end
        if k == 'method' then return NUMERIC_METHODS[e.name] or false end
        return false
      end
      for _, c in ipairs(constraints) do
        if c == 'raw' then return false end
        if c == 'cmp' then
          -- A comparison uses the numeric shadow once the fixpoint classifies
          -- the value numeric; the fixpoint below still prunes any value whose
          -- writes are not numeric.
        elseif type(c) == 'table' then
          if c.kind == 'var' then
            if not is_var and var_ro[c.key] == false then return false end
          elseif c.kind == 'list' then
            if list_ro[c.key] == false then return false end
          elseif c.kind == 'param' then
            if not is_var and not (c.param and c.param.numeric and not c.param.raw_used) then
              return false
            end
          elseif c.kind == 'cmpnum' then
            if not expr_num(c.expr) then return false end
          end
        end
      end
      return true
    end
    local changed_ro = true
    while changed_ro do
      changed_ro = false
      for key, constraints in pairs(var_constraints) do
        if var_ro[key] and not satisfied(constraints, true, key) then
          var_ro[key] = false
          changed_ro = true
        end
      end
      for key, constraints in pairs(list_constraints) do
        if list_ro[key] and not satisfied(constraints, false, key) then
          list_ro[key] = false
          changed_ro = true
        end
      end
    end
    return list_ro, var_ro
  end

  local flow_tables = {
    numeric_locals = numeric_locals, number_locals = number_locals,
    finite_locals = finite_locals, nonzero_locals = nonzero_locals,
    numeric_globals = numeric_globals, number_globals = number_globals,
    finite_globals = finite_globals, nonzero_globals = nonzero_globals,
    numeric_local_lists = numeric_local_lists, number_local_lists = number_local_lists,
    finite_local_lists = finite_local_lists,
  }
  local changed = true
  while changed do
    changed = false
    local list_ro = compute_read_only()
    for _, target in ipairs(targets) do
      local tname = target.name
      infer.analyze_flow(target, flow_tables)
      for name, entries in pairs(local_var_writes[tname]) do
        if numeric_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_numeric(entry, tname, false) then ok = false break end
          end
          if not ok then numeric_locals[tname][name] = nil; changed = true end
        end
        if strict_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_numeric(entry, tname, true) then ok = false break end
          end
          if not ok then strict_locals[tname][name] = nil; changed = true end
        end
        if number_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_number(entry, tname) then ok = false break end
          end
          if not ok then number_locals[tname][name] = nil; changed = true end
        end
        if finite_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_finite_flow(entry, tname) then ok = false break end
          end
          if not ok then finite_locals[tname][name] = nil; changed = true end
        end
        if nonzero_locals[tname][name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_nonzero(entry, tname) then ok = false break end
          end
          if not ok then nonzero_locals[tname][name] = nil; changed = true end
        end
      end
    end
    for name, entries in pairs(global_var_writes) do
      if numeric_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_numeric(entry, entry.target, false) then ok = false break end
        end
        if not ok then numeric_globals[name] = nil; changed = true end
      end
      if strict_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_numeric(entry, entry.target, true) then ok = false break end
        end
        if not ok then strict_globals[name] = nil; changed = true end
      end
      if number_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_number(entry, entry.target) then ok = false break end
        end
        if not ok then number_globals[name] = nil; changed = true end
      end
      if finite_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_finite_flow(entry, entry.target) then ok = false break end
        end
        if not ok then finite_globals[name] = nil; changed = true end
      end
      if nonzero_globals[name] then
        local ok = true
        for _, entry in ipairs(entries) do
          if not entry_is_nonzero(entry, entry.target) then ok = false break end
        end
        if not ok then nonzero_globals[name] = nil; changed = true end
      end
    end
    for _, target in ipairs(targets) do
      local tname = target.name
      for name, entries in pairs(local_list_writes[tname]) do
        local key = tname .. '\1' .. name
        local ro = list_ro[key]
        if ro == nil then ro = true end
        if ro and numeric_list_reads[key] then
          if not numeric_local_lists[tname][name] then
            numeric_local_lists[tname][name] = true; changed = true
          end
          local nstate = list_init_number[key]
          local want_number = nstate == nil or nstate == 'number' or nstate == 'empty'
          if want_number then
            if not number_local_lists[tname][name] then
              number_local_lists[tname][name] = true; changed = true
            end
          elseif number_local_lists[tname][name] then
            number_local_lists[tname][name] = nil; changed = true
          end
          local fstate = list_init_finite[key]
          local want_finite = fstate == nil or fstate == 'finite' or fstate == 'empty'
          if want_finite then
            if not finite_local_lists[tname][name] then
              finite_local_lists[tname][name] = true; changed = true
            end
          elseif finite_local_lists[tname][name] then
            finite_local_lists[tname][name] = nil; changed = true
          end
        else
          if numeric_local_lists[tname][name] then
            local ok = true
            for _, entry in ipairs(entries) do
              if not entry_is_numeric_flow(entry, tname, true) then ok = false break end
            end
            if not ok then numeric_local_lists[tname][name] = nil; changed = true end
          end
          if number_local_lists[tname][name] then
            local ok = true
            for _, entry in ipairs(entries) do
              if not entry_is_number_flow(entry, tname) then ok = false break end
            end
            if not ok then number_local_lists[tname][name] = nil; changed = true end
          end
          if number_local_lists[tname][name] and not numeric_local_lists[tname][name] then
            number_local_lists[tname][name] = nil; changed = true
          end
          if finite_local_lists[tname][name] then
            local ok = true
            for _, entry in ipairs(entries) do
              if not entry_is_finite_flow(entry, tname, true) then ok = false break end
            end
            if not ok then finite_local_lists[tname][name] = nil; changed = true end
          end
        end
      end
    end
    for name, entries in pairs(global_list_writes) do
      local key = 'global\1' .. name
      local ro = list_ro[key]
      if ro == nil then ro = true end
      if ro and numeric_list_reads[key] then
        if not numeric_global_lists[name] then
          numeric_global_lists[name] = true; changed = true
        end
        local nstate = list_init_number[key]
        local want_number = nstate == nil or nstate == 'number' or nstate == 'empty'
        if want_number then
          if not number_global_lists[name] then
            number_global_lists[name] = true; changed = true
          end
        elseif number_global_lists[name] then
          number_global_lists[name] = nil; changed = true
        end
        local fstate = list_init_finite[key]
        local want_finite = fstate == nil or fstate == 'finite' or fstate == 'empty'
        if want_finite then
          if not finite_global_lists[name] then
            finite_global_lists[name] = true; changed = true
          end
        elseif finite_global_lists[name] then
          finite_global_lists[name] = nil; changed = true
        end
      else
        if numeric_global_lists[name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_numeric_flow(entry, entry.target, true) then ok = false break end
          end
          if not ok then numeric_global_lists[name] = nil; changed = true end
        end
        if number_global_lists[name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_number_flow(entry, entry.target) then ok = false break end
          end
          if not ok then number_global_lists[name] = nil; changed = true end
        end
        if number_global_lists[name] and not numeric_global_lists[name] then
          number_global_lists[name] = nil; changed = true
        end
        if finite_global_lists[name] then
          local ok = true
          for _, entry in ipairs(entries) do
            if not entry_is_finite_flow(entry, entry.target, true) then ok = false break end
          end
          if not ok then finite_global_lists[name] = nil; changed = true end
        end
      end
    end
    for _, target in ipairs(targets) do
      local tname = target.name
      ACTIVE_LOCAL_LISTS = numeric_local_lists[tname]
      ACTIVE_LOCAL_NUMBER_LISTS = number_local_lists[tname]
      emit_util.active_finite_lists = finite_local_lists[tname] or {}
      for _, procedure in ipairs(target.parser.procedures or {}) do
        local call_list = calls_by_proc[tname .. '\1' .. procedure.key] or {}
        for index, param in ipairs(procedure.params) do
          if param.numeric then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not infer.arg_can_be_number(arg, param,
                  numeric_locals[tname], numeric_globals,
                  strict_locals[tname], strict_globals,
                  number_locals[tname], number_globals,
                  known_locals[tname], known_globals) then
                ok = false
                break
              end
            end
            if not ok then param.numeric = false; changed = true end
          end
          if param.number_value then
            if not param.numeric then
              param.number_value = false; changed = true
            else
              local ok = true
              for _, call in ipairs(call_list) do
                local arg = call.args[index]
                if not arg or not infer.arg_is_number_value(arg, param,
                    numeric_locals[tname], numeric_globals,
                    strict_locals[tname], strict_globals,
                    number_locals[tname], number_globals) then
                  ok = false
                  break
                end
              end
              if not ok then param.number_value = false; changed = true end
            end
          end
          if param.finite then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not emit_util.expr_is_finite(arg,
                  finite_locals[tname] or {}, finite_globals,
                  nonzero_locals[tname] or {}, nonzero_globals) then
                ok = false
                break
              end
            end
            if not ok then param.finite = false; changed = true end
          end
          if param.nonzero then
            local ok = true
            for _, call in ipairs(call_list) do
              local arg = call.args[index]
              if not arg or not emit_util.expr_is_nonzero(arg,
                  nonzero_locals[tname] or {}, nonzero_globals) then
                ok = false
                break
              end
            end
            if not ok then param.nonzero = false; changed = true end
          end
        end
      end
    end
  end

  for _, target in ipairs(targets) do
    local procs_by_key = {}
    for _, procedure in ipairs(target.parser.procedures or {}) do
      procs_by_key[procedure.key] = procedure
    end
    for _, procedure in ipairs(target.parser.procedures or {}) do
      infer.count_param_coercions(procedure, procs_by_key)
      local used = {}
      for _, param in ipairs(procedure.params) do used[param.lua_name] = true end
      local counter = 0
      for _, param in ipairs(procedure.params) do
        if not param.numeric and (param.coerce_uses or 0) >= 2 then
          if not param.raw_used and not param.compared then
            param.hoist_name = param.lua_name
            param.hoist_overwrite = true
          else
            local name
            repeat
              counter = counter + 1
              name = '_num' .. counter
            until not used[name]
            used[name] = true
            param.hoist_name = name
            param.hoist_overwrite = false
          end
        end
      end
    end
  end

  local coerced_global, coerced_local = {}, {}
  for _, target in ipairs(targets) do
    local tname = target.name
    local bucket = {}
    for _, entry in ipairs(target.lists or {}) do
      local name = entry.lua_name or entry.name
      local numeric = target.is_stage and numeric_global_lists[name] or numeric_local_lists[tname][name]
      if numeric then
        if target.is_stage then coerced_global[name] = true else bucket[name] = true end
      end
    end
    if not target.is_stage then coerced_local[tname] = bucket end
  end
  COERCED_GLOBAL_LISTS = coerced_global
  COERCED_LOCAL_LISTS = coerced_local

  local num_read_locals, num_read_globals = infer.collect_numeric_reads(targets)
  CLASS.num_read_locals = num_read_locals
  CLASS.num_read_globals = num_read_globals

  local flow_tables = {
    numeric_locals = numeric_locals, number_locals = number_locals,
    finite_locals = finite_locals, nonzero_locals = nonzero_locals,
    numeric_globals = numeric_globals, number_globals = number_globals,
    finite_globals = finite_globals, nonzero_globals = nonzero_globals,
    numeric_local_lists = numeric_local_lists, number_local_lists = number_local_lists,
    finite_local_lists = finite_local_lists,
    numeric_global_lists = numeric_global_lists, number_global_lists = number_global_lists,
    finite_global_lists = finite_global_lists,
  }
  for _, target in ipairs(targets) do
    infer.analyze_flow(target, flow_tables)
  end

  ACTIVE_LOCAL_LISTS = {}
  ACTIVE_LOCAL_NUMBER_LISTS = {}
  ACTIVE_LOCAL_COERCED_LISTS = {}
  CLASS.number = number_locals
  CLASS.strict = strict_locals
  CLASS.global_number = number_globals
  CLASS.global_strict = strict_globals
  emit_util.active_finite_lists = {}
  return numeric_locals, numeric_globals
end

local function emit_loop_body(body, depth, ctx)
  local lines = emit_body(body, depth, ctx)
  -- Inside a "run without screen refresh" procedure the runtime elides loop
  -- yields, so clean output omits them entirely.
  if not ctx.in_warp then
    lines[#lines + 1] = pad(depth) .. 'scratch.yield()'
  end
  return lines
end

local function repeat_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      if expr.value == math.floor(expr.value) then return tostring(math.floor(expr.value)) end
      return tostring(scratch_round(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr, ctx) then
    return num_operand_text(expr, ctx, 0)
  end
  return 'math.floor(' .. num_operand_text(expr, ctx, 0) .. ' + 0.5)'
end

-- scratch-vm's control_for_each counts index = 0, 1, ... while index <
-- Number(VALUE), so a fractional count runs ceil(VALUE) iterations.
local function foreach_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      return tostring(math.ceil(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr, ctx) then
    if static_type(expr) == 'number' then return emit_expr(expr, ctx) end
    return 'scratch.num(' .. emit_expr(expr, ctx) .. ')'
  end
  if static_type(expr) == 'number' then
    return 'math.ceil(' .. emit_expr(expr, ctx) .. ')'
  end
  return 'math.ceil(scratch.num(' .. emit_expr(expr, ctx) .. '))'
end

local function emit_if(statement, depth, ctx)
  if ctx.opt >= 2 then
    local condition = fold_expr(statement.cond)
    if condition.k == 'lit' then
      local branch = truthy(condition.value) and statement.body or statement.orelse
      return emit_body(branch, depth, ctx)
    end
  end
  local p = pad(depth)
  local branches = { { cond = statement.cond, body = statement.body } }
  local orelse = statement.orelse or {}
  while #orelse == 1 and type(orelse[1]) == 'table' and orelse[1].k == 'if' do
    local nested = orelse[1]
    branches[#branches + 1] = { cond = nested.cond, body = nested.body, comments = nested.comments }
    orelse = nested.orelse or {}
  end
  local lines = { p .. 'if ' .. emit_expr(branches[1].cond, ctx) .. ' then' }
  for _, line in ipairs(emit_body(branches[1].body, depth + 1, ctx)) do lines[#lines + 1] = line end
  for i = 2, #branches do
    for _, line in ipairs(emit_util.comment_list_lines(branches[i].comments, depth)) do
      lines[#lines + 1] = line
    end
    lines[#lines + 1] = p .. 'elseif ' .. emit_expr(branches[i].cond, ctx) .. ' then'
    for _, line in ipairs(emit_body(branches[i].body, depth + 1, ctx)) do lines[#lines + 1] = line end
  end
  if #orelse > 0 then
    lines[#lines + 1] = p .. 'else'
    for _, line in ipairs(emit_body(orelse, depth + 1, ctx)) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. 'end'
  return lines
end

-- -- string-builder loops ----------------------------------------------------
--
-- Scratch has no mutable strings, so a script that builds one character at a
-- time (`set text to join(text, letter)`) emits a join per character. Lua's
-- `..` copies both operands, which makes that loop quadratic: Mast 3D's
-- texture decoder spends seconds copying a 100 KB string one byte at a time.
-- A loop whose only writes to a variable are appends and string resets is
-- rewritten to collect the pieces in a table and `table.concat` them at the
-- reads and at loop exit. The rewrite is limited to warp loops (no injected
-- yield) and syncs the variable around calls, stops and explicit yields, so
-- the variable's value is unchanged at every point another script can see it.

SB.yielding = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
}

function SB.key(owner, name)
  return owner .. '\0' .. name
end

function SB.append_rhs(value, owner, name)
  if type(value) == 'table' and value.k == 'bin' and value.op == '..' and
      type(value.left) == 'table' and value.left.k == 'var' and
      value.left.owner == owner and value.left.name == name then
    return value.right
  end
  return nil
end

function SB.value_expr(expr, ctx)
  if static_type(expr) == 'string' then
    return emit_expr(expr, ctx)
  end
  return 'scratch.join("", ' .. emit_expr(expr, ctx) .. ')'
end

function SB.empty_setvar(stmt, owner, name)
  return type(stmt) == 'table' and stmt.k == 'setvar' and stmt.owner == owner and
    stmt.name == name and type(stmt.value) == 'table' and stmt.value.k == 'lit' and
    stmt.value.value == ''
end

function SB.walk_expr(expr, fn)
  if type(expr) ~= 'table' then return end
  fn(expr)
  local k = expr.k
  if k == 'bin' then
    SB.walk_expr(expr.left, fn)
    SB.walk_expr(expr.right, fn)
  elseif k == 'un' or k == 'len' or k == 'bool' then
    SB.walk_expr(expr.value, fn)
  elseif k == 'call' or k == 'method' or k == 'tcall' then
    for _, arg in ipairs(expr.args or {}) do SB.walk_expr(arg, fn) end
  elseif k == 'index' then
    SB.walk_expr(expr.base, fn)
    SB.walk_expr(expr.index, fn)
  elseif k == 'listr' then
    SB.walk_expr(expr.list, fn)
    SB.walk_expr(expr.idx, fn)
  elseif k == 'coalesce' then
    SB.walk_expr(expr.left, fn)
    SB.walk_expr(expr.right, fn)
  elseif k == 'table' then
    for _, item in ipairs(expr.items or {}) do SB.walk_expr(item, fn) end
  end
end

function SB.analyze(body, ctx, existing)
  local state, order = {}, {}
  local function entry_for(owner, name)
    local key = SB.key(owner, name)
    if existing and existing[key] then return nil end
    local entry = state[key]
    if not entry then
      entry = { owner = owner, name = name, key = key, appends = 0, bad = false }
      state[key] = entry
      order[#order + 1] = entry
    end
    return entry
  end
  local function mark_expr(expr, bad)
    SB.walk_expr(expr, function(node)
      if node.k == 'var' then
        local entry = entry_for(node.owner, node.name)
        if entry and bad then entry.bad = true end
      end
    end)
  end
  local function visit_list(list)
    for _, stmt in ipairs(list or {}) do
      local k = stmt.k
      if k == 'setvar' then
        local entry = entry_for(stmt.owner, stmt.name)
        local rhs = SB.append_rhs(stmt.value, stmt.owner, stmt.name)
        if entry and rhs ~= nil then
          entry.appends = entry.appends + 1
          mark_expr(rhs, false)
        else
          if entry and static_type(stmt.value) ~= 'string' then entry.bad = true end
          mark_expr(stmt.value, false)
        end
      elseif k == 'changevar' then
        local entry = entry_for(stmt.owner, stmt.name)
        if entry then entry.bad = true end
        mark_expr(stmt.value, false)
      elseif k == 'if' then
        mark_expr(stmt.cond, false)
        visit_list(stmt.body)
        visit_list(stmt.orelse)
      elseif k == 'repeat' then
        mark_expr(stmt.count, false)
        visit_list(stmt.body)
      elseif k == 'forever' then
        visit_list(stmt.body)
      elseif k == 'repeat_until' or k == 'while' then
        mark_expr(stmt.cond, false)
        visit_list(stmt.body)
      elseif k == 'foreach' then
        local entry = entry_for(stmt.owner, stmt.name)
        if entry then entry.bad = true end
        if stmt.list_expr then mark_expr(stmt.list_expr, false) end
        if stmt.count_expr then mark_expr(stmt.count_expr, false) end
        visit_list(stmt.body)
      elseif k == 'wait_until' then
        mark_expr(stmt.cond, true)
      elseif k == 'call' or k == 'method' then
        local yielding = SB.yielding[stmt.name] == true
        for _, arg in ipairs(stmt.args or {}) do mark_expr(arg, yielding) end
      elseif k == 'tcall' or k == 'callproc' then
        for _, arg in ipairs(stmt.args or {}) do mark_expr(arg, false) end
      elseif k == 'assign' then
        mark_expr(stmt.target, false)
        mark_expr(stmt.value, false)
      end
    end
  end
  visit_list(body)
  local candidates = {}
  for _, entry in ipairs(order) do
    if entry.appends > 0 and not entry.bad and
        not var_is_numeric({ owner = entry.owner, name = entry.name }, ctx) then
      candidates[#candidates + 1] = entry
    end
  end
  return candidates
end

function SB.local_name(ctx)
  if not ctx.builder_names then ctx.builder_names = {} end
  local used = ctx.builder_names
  local n = 1
  while true do
    local name = n == 1 and '_sb' or ('_sb' .. n)
    local clash = used[name] or (ctx.param_names and ctx.param_names[name])
    if not clash then
      used[name] = true
      return name
    end
    n = n + 1
  end
end

SB.unsafe_calls = {
  broadcast = true, broadcast_and_wait = true, create_clone = true,
  create_clone_of = true, delete_clone = true, wait = true, wait_until = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  ask_and_wait = true, play_sound_until_done = true, of = true, get_var = true,
  get = true, change = true, set_var = true, show_variable = true,
  hide_variable = true,
}

SB.cse_pure = {
  letter_of = true, length = true, join = true, contains = true, num = true,
}

function SB.cse_arg_key(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then
    return 'l' .. type(expr.value) .. ':' .. tostring(expr.value)
  elseif k == 'var' then
    return 'v' .. expr.owner .. ':' .. expr.name
  elseif k == 'param' then
    return 'p' .. expr.name
  end
  return nil
end

function SB.cse_key(expr)
  if type(expr) ~= 'table' or expr.k ~= 'call' then return nil end
  if not SB.cse_pure[expr.name] then return nil end
  local key = expr.name
  for _, arg in ipairs(expr.args or {}) do
    local ak = SB.cse_arg_key(arg)
    if ak == nil then return nil end
    key = key .. '\1' .. ak
  end
  return key
end

function SB.cse_collect(node, counts, order, ctx)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'call' then
    local key = SB.cse_key(node)
    if key ~= nil then
      local folded = ctx.opt >= 1 and fold_expr(node) or node
      if type(folded) == 'table' and folded.k == 'call' and folded.name == node.name then
        if counts[key] == nil then
          counts[key] = 1
          order[#order + 1] = { key = key, node = node }
        else
          counts[key] = counts[key] + 1
        end
      end
    end
    for _, arg in ipairs(node.args or {}) do SB.cse_collect(arg, counts, order, ctx) end
  elseif k == 'if' then
    SB.cse_collect(node.cond, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
    for _, inner in ipairs(node.orelse or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'repeat' then
    SB.cse_collect(node.count, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'forever' then
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'repeat_until' or k == 'while' then
    SB.cse_collect(node.cond, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'wait_until' then
    SB.cse_collect(node.cond, counts, order, ctx)
  elseif k == 'foreach' then
    SB.cse_collect(node.list_expr, counts, order, ctx)
    SB.cse_collect(node.count_expr, counts, order, ctx)
    for _, inner in ipairs(node.body or {}) do SB.cse_collect(inner, counts, order, ctx) end
  elseif k == 'setvar' or k == 'changevar' then
    SB.cse_collect(node.value, counts, order, ctx)
  elseif k == 'assign' then
    SB.cse_collect(node.target, counts, order, ctx)
    SB.cse_collect(node.value, counts, order, ctx)
  elseif k == 'method' or k == 'tcall' or k == 'callproc' then
    for _, arg in ipairs(node.args or {}) do SB.cse_collect(arg, counts, order, ctx) end
  elseif k == 'bin' or k == 'coalesce' then
    SB.cse_collect(node.left, counts, order, ctx)
    SB.cse_collect(node.right, counts, order, ctx)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    SB.cse_collect(node.value, counts, order, ctx)
  elseif k == 'index' then
    SB.cse_collect(node.base, counts, order, ctx)
    SB.cse_collect(node.index, counts, order, ctx)
  elseif k == 'listr' then
    SB.cse_collect(node.list, counts, order, ctx)
    SB.cse_collect(node.idx, counts, order, ctx)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do SB.cse_collect(item, counts, order, ctx) end
  end
end

function SB.cse_writes(node, writes, state)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'setvar' or k == 'changevar' then
    writes[node.owner .. '\0' .. node.name] = true
    SB.cse_writes(node.value, writes, state)
  elseif k == 'assign' then
    if type(node.target) == 'table' and node.target.k == 'var' then
      writes[node.target.owner .. '\0' .. node.target.name] = true
    end
    SB.cse_writes(node.value, writes, state)
  elseif k == 'foreach' then
    writes[node.owner .. '\0' .. node.name] = true
    SB.cse_writes(node.list_expr, writes, state)
    SB.cse_writes(node.count_expr, writes, state)
    for _, inner in ipairs(node.body or {}) do SB.cse_writes(inner, writes, state) end
  elseif k == 'callproc' or k == 'wait_until' then
    state.unsafe = true
  elseif k == 'call' or k == 'method' then
    if SB.yielding[node.name] or node.name == 'stop_this_script' or
        node.name == 'stop_all' then
      state.unsafe = true
    end
    for _, arg in ipairs(node.args or {}) do SB.cse_writes(arg, writes, state) end
  elseif k == 'tcall' then
    for _, arg in ipairs(node.args or {}) do SB.cse_writes(arg, writes, state) end
  elseif k == 'if' then
    SB.cse_writes(node.cond, writes, state)
    for _, inner in ipairs(node.body or {}) do SB.cse_writes(inner, writes, state) end
    for _, inner in ipairs(node.orelse or {}) do SB.cse_writes(inner, writes, state) end
  elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' then
    state.unsafe = true
    SB.cse_writes(node.count, writes, state)
    SB.cse_writes(node.cond, writes, state)
    for _, inner in ipairs(node.body or {}) do SB.cse_writes(inner, writes, state) end
  elseif k == 'bin' or k == 'coalesce' then
    SB.cse_writes(node.left, writes, state)
    SB.cse_writes(node.right, writes, state)
  elseif k == 'un' or k == 'bool' or k == 'len' then
    SB.cse_writes(node.value, writes, state)
  elseif k == 'index' then
    SB.cse_writes(node.base, writes, state)
    SB.cse_writes(node.index, writes, state)
  elseif k == 'listr' then
    SB.cse_writes(node.list, writes, state)
    SB.cse_writes(node.idx, writes, state)
  elseif k == 'table' then
    for _, item in ipairs(node.items or {}) do SB.cse_writes(item, writes, state) end
  end
end

function SB.cse_local_name(ctx)
  if not ctx.cse_names then ctx.cse_names = {} end
  local used = ctx.cse_names
  local n = ctx.cse_count or 0
  while true do
    n = n + 1
    local name = '_cse' .. n
    if not used[name] and not (ctx.param_names and ctx.param_names[name]) then
      used[name] = true
      ctx.cse_count = n
      return name
    end
  end
end

function SB.cse_prepare(statement, depth, ctx)
  local saved = ctx.cse
  if ctx.opt < 1 then return {}, saved end
  local counts, order = {}, {}
  SB.cse_collect(statement, counts, order, ctx)
  local candidates = {}
  for _, entry in ipairs(order) do
    if counts[entry.key] >= 2 then candidates[#candidates + 1] = entry end
  end
  if #candidates == 0 then return {}, saved end
  local writes, state = {}, {}
  SB.cse_writes(statement, writes, state)
  if state.unsafe then return {}, saved end
  local chosen = {}
  for _, entry in ipairs(candidates) do
    if #chosen >= 4 then break end
    if saved == nil or saved[entry.key] == nil then
      local ok = true
      for _, arg in ipairs(entry.node.args or {}) do
        if arg.k == 'var' then
          if writes[arg.owner .. '\0' .. arg.name] then ok = false break end
          if ctx.builders and ctx.builders[SB.key(arg.owner, arg.name)] then ok = false break end
        end
      end
      if ok then chosen[#chosen + 1] = entry end
    end
  end
  if #chosen == 0 then return {}, saved end
  local p = pad(depth)
  local lines = {}
  local map = {}
  if saved ~= nil then
    for k, v in pairs(saved) do map[k] = v end
  end
  for _, entry in ipairs(chosen) do
    local name = SB.cse_local_name(ctx)
    lines[#lines + 1] = p .. 'local ' .. name .. ' = ' .. emit_expr(entry.node, ctx)
    map[entry.key] = name
  end
  ctx.cse = map
  return lines, saved
end

function SB.sync_lines(ctx, p)
  local lines = {}
  for _, b in ipairs(ctx.builders_list or {}) do
    lines[#lines + 1] = p .. var_owner_text(ctx, b.owner) .. ':set_var(' ..
      lua_string(b.name) .. ', table.concat(' .. b.local_name .. '))'
  end
  return lines
end

function SB.reload_lines(ctx, p)
  local lines = {}
  for _, b in ipairs(ctx.builders_list or {}) do
    lines[#lines + 1] = p .. b.local_name .. ' = { scratch.join("", ' ..
      var_text(ctx, b.owner, b.name) .. ') }'
  end
  return lines
end

function SB.emit_loop(statement, depth, ctx, header, close_line)
  local p = pad(depth)
  local added = {}
  local saved_map, saved_list = ctx.builders, ctx.builders_list
  if ctx.in_warp then
    local loop_var_key = statement.k == 'foreach' and
      SB.key(statement.owner, statement.name) or nil
    for _, entry in ipairs(SB.analyze(statement.body, ctx, saved_map)) do
      if entry.key ~= loop_var_key then
        added[#added + 1] = {
          key = entry.key, owner = entry.owner, name = entry.name,
          local_name = SB.local_name(ctx),
        }
      end
    end
  end
  local pre, post = {}, {}
  if #added > 0 then
    local map, list = {}, {}
    for _, b in ipairs(saved_list or {}) do list[#list + 1] = b end
    if saved_map then
      for k, b in pairs(saved_map) do map[k] = b end
    end
    for _, b in ipairs(added) do
      map[b.key] = b
      list[#list + 1] = b
    end
    ctx.builders, ctx.builders_list = map, list
    for _, b in ipairs(added) do
      if SB.empty_setvar(ctx.prev_stmt, b.owner, b.name) then
        pre[#pre + 1] = p .. 'local ' .. b.local_name .. ' = {}'
      else
        pre[#pre + 1] = p .. 'local ' .. b.local_name .. ' = { scratch.join("", ' ..
          var_text(ctx, b.owner, b.name) .. ') }'
      end
      post[#post + 1] = p .. var_owner_text(ctx, b.owner) .. ':set_var(' ..
        lua_string(b.name) .. ', table.concat(' .. b.local_name .. '))'
    end
  end
  local header_lines
  if type(header) == 'function' then
    header_lines = header(ctx)
  elseif type(header) == 'table' then
    header_lines = header
  else
    header_lines = { header }
  end
  local lines = {}
  for _, line in ipairs(pre) do lines[#lines + 1] = line end
  for _, line in ipairs(header_lines) do lines[#lines + 1] = line end
  for _, line in ipairs(emit_loop_body(statement.body, depth + 1, ctx)) do lines[#lines + 1] = line end
  lines[#lines + 1] = close_line
  for _, line in ipairs(post) do lines[#lines + 1] = line end
  ctx.builders, ctx.builders_list = saved_map, saved_list
  return lines
end

function emit_util.expr_repeatable(expr)
  if type(expr) ~= 'table' then return true end
  local k = expr.k
  if k == 'lit' or k == 'hex' or k == 'var' or k == 'list' or k == 'prop' or k == 'param' then
    return true
  end
  if k == 'bin' or k == 'coalesce' then
    return emit_util.expr_repeatable(expr.left) and emit_util.expr_repeatable(expr.right)
  end
  if k == 'un' or k == 'bool' or k == 'len' then return emit_util.expr_repeatable(expr.value) end
  if k == 'listr' then return emit_util.expr_repeatable(expr.idx) end
  if k == 'index' then
    return emit_util.expr_repeatable(expr.base) and emit_util.expr_repeatable(expr.index)
  end
  if k == 'call' or k == 'tcall' then
    local name = expr.name
    if name == 'random' or name == 'timer' or name == 'current' or
        name == 'days_since_2000' or name == 'mouse_x' or name == 'mouse_y' or
        name == 'loudness' then
      return false
    end
    for _, arg in ipairs(expr.args or {}) do
      if not emit_util.expr_repeatable(arg) then return false end
    end
    return true
  end
  return false
end

function emit_util.fresh_ctx_name(ctx, base)
  ctx.used_names = ctx.used_names or {}
  local index = ctx.name_counter or 0
  local name
  repeat
    index = index + 1
    name = base .. index
  until not ctx.used_names[name]
  ctx.name_counter = index
  ctx.used_names[name] = true
  return name
end

function emit_util.list_clear_lines(list_node, depth, ctx)
  if type(list_node) ~= 'table' or list_node.k ~= 'list' then return nil end
  local p = pad(depth)
  local text = emit_expr(list_node, ctx)
  -- Clears in place, so a hoisted alias of the list keeps pointing at the same
  -- table, and stays a form the reverse direction maps back to "delete all".
  return { p .. 'scratch.list_delete_all(' .. text .. ')' }
end

function emit_util.comment_lines(text, depth)
  if type(text) ~= 'string' or text == '' then return {} end
  local p = pad(depth)
  local normalized = text:gsub('\r\n', '\n'):gsub('\r', '\n'):gsub('\n+$', '')
  local lines = {}
  for line in (normalized .. '\n'):gmatch('(.-)\n') do
    if line == '' then
      lines[#lines + 1] = p .. '--'
    else
      lines[#lines + 1] = p .. '-- ' .. line
    end
  end
  return lines
end

function emit_util.comment_list_lines(comments, depth)
  local lines = {}
  for _, comment in ipairs(comments or {}) do
    for _, line in ipairs(emit_util.comment_lines(comment.text, depth)) do
      lines[#lines + 1] = line
    end
  end
  return lines
end

function emit_util.node_comment_lines(node, depth)
  if type(node) ~= 'table' then return {} end
  return emit_util.comment_list_lines(node.comments, depth)
end

emit_util.while_condition_text = function(cond, ctx)
  if type(cond) == 'table' and cond.k == 'un' and cond.op == 'not' and
      static_type(cond.value) == 'boolean' then
    return emit_expr(cond.value, ctx)
  end
  return 'not (' .. emit_expr(cond, ctx) .. ')'
end

local function emit_stmt(statement, depth, ctx)
  if statement._flow then ctx.flow = statement._flow end
  if statement._range then ctx.range = statement._range end
  local p = pad(depth)
  local k = statement.k
  if k == 'call' then
    if statement.name == 'unknown_procedure' then
      local pure = true
      for _, arg in ipairs(statement.args or {}) do
        if not emit_util.expr_without_random(arg) then pure = false break end
      end
      if pure then return {} end
    end
    if statement.name == 'list_delete_all' then
      local lines = emit_util.list_clear_lines((statement.args or {})[1], depth, ctx)
      if lines then return lines end
    end
    if statement.name == 'list_set' and #(statement.args or {}) >= 3 then
      local list_node, idx, value = statement.args[1], statement.args[2], statement.args[3]
      if type(list_node) == 'table' and list_node.k == 'list' and
          emit_util.expr_without_random(idx) and emit_util.expr_without_random(value) then
        local index_text
        if emit_util.integer_shaped(idx) then
          index_text = emit_expr(idx, ctx, 0, 'num')
        elseif static_type(idx) == 'number' then
          if type(idx) == 'table' and idx.k == 'param' and idx.ref and idx.ref.hoist_index then
            index_text = idx.ref.hoist_index
          elseif emit_util.expr_is_integer(idx, ctx) then
            index_text = emit_expr(idx, ctx, 0, 'num')
          else
            index_text = 'math.floor(' .. emit_expr(idx, ctx, 0, 'num') .. ')'
          end
        end
        if index_text then
          local list_text_value = emit_expr(list_node, ctx)
          local saved_range = ctx.range
          if statement._range_checked then ctx.range = statement._range_checked end
          local value_text = list_is_coerced(list_node.owner, list_node.name)
            and num_operand_text(value, ctx, 0) or emit_expr(value, ctx)
          ctx.range = saved_range
          local in_range, lo_ok, hi_ok = emit_util.index_bounds(list_node.owner, list_node.name, idx, ctx)
          local literal_index = emit_util.integer_literal(idx)
          if literal_index ~= nil and literal_index >= 1 then
            local k_text = tostring(literal_index)
            if in_range then
              return { p .. list_text_value .. '[' .. k_text .. '] = ' .. value_text }
            end
            return { p .. 'if ' .. k_text .. ' <= #' .. list_text_value .. ' then ' ..
              list_text_value .. '[' .. k_text .. '] = ' .. value_text .. ' end' }
          end
          local function cond_text(expr_text)
            if lo_ok and hi_ok then return nil end
            if lo_ok then return expr_text .. ' <= #' .. list_text_value end
            if hi_ok then return expr_text .. ' >= 1' end
            return expr_text .. ' >= 1 and ' .. expr_text .. ' <= #' .. list_text_value
          end
          if emit_util.expr_repeatable(idx) then
            local cond = cond_text(index_text)
            if cond == nil then
              return { p .. list_text_value .. '[' .. index_text .. '] = ' .. value_text }
            end
            return { p .. 'if ' .. cond .. ' then ' .. list_text_value .. '[' ..
              index_text .. '] = ' .. value_text .. ' end' }
          end
          local temp = emit_util.fresh_ctx_name(ctx, '_s2l_idx')
          local cond = cond_text(temp)
          if cond == nil then
            return {
              p .. 'do',
              p .. '  local ' .. temp .. ' = ' .. index_text,
              p .. '  ' .. list_text_value .. '[' .. temp .. '] = ' .. value_text,
              p .. 'end',
            }
          end
          return {
            p .. 'do',
            p .. '  local ' .. temp .. ' = ' .. index_text,
            p .. '  if ' .. cond .. ' then ' .. list_text_value .. '[' .. temp .. '] = ' .. value_text .. ' end',
            p .. 'end',
          }
        end
      end
    end
    if (statement.name == 'list_add' or statement.name == 'list_insert' or
        statement.name == 'list_set' or statement.name == 'list_replace') and
        type((statement.args or {})[1]) == 'table' and statement.args[1].k == 'list' and
        list_is_coerced(statement.args[1].owner, statement.args[1].name) then
      local value_index = statement.name == 'list_add' and 2 or 3
      local parts = {}
      for index, arg in ipairs(statement.args) do
        if index == value_index then
          parts[#parts + 1] = num_operand_text(arg, ctx, 0)
        else
          parts[#parts + 1] = emit_expr(arg, ctx)
        end
      end
      return { p .. 'scratch.' .. statement.name .. '(' .. table.concat(parts, ', ') .. ')' }
    end
    if statement.name == 'stop_this_script' and ctx.in_procedure then
      return emit_util.cache_boundary_lines(ctx, depth, { p .. 'return' }, 'flush_exit')
    end
    local parts = {}
    for _, arg in ipairs(statement.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    local line = p .. 'scratch.' .. statement.name .. '(' .. table.concat(parts, ', ') .. ')'
    local lines
    if statement.name == 'stop_this_script' or statement.name == 'stop_all' then
      local sync = SB.sync_lines(ctx, p)
      if #sync > 0 then
        sync[#sync + 1] = line
        lines = sync
      end
    elseif SB.yielding[statement.name] then
      local sync = SB.sync_lines(ctx, p)
      if #sync > 0 then
        sync[#sync + 1] = line
        for _, l in ipairs(SB.reload_lines(ctx, p)) do sync[#sync + 1] = l end
        lines = sync
      end
    end
    if lines == nil then lines = { line } end
    return emit_util.cache_boundary_lines(ctx, depth, lines, emit_util.cache_call_mode(statement.name))
  end
  if k == 'method' then
    local parts = {}
    for _, arg in ipairs(statement.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    local line = p .. method_text(ctx.receiver, statement.name, parts)
    local lines
    if SB.yielding[statement.name] then
      local sync = SB.sync_lines(ctx, p)
      if #sync > 0 then
        sync[#sync + 1] = line
        for _, l in ipairs(SB.reload_lines(ctx, p)) do sync[#sync + 1] = l end
        lines = sync
      end
    end
    if lines == nil then lines = { line } end
    return emit_util.cache_boundary_lines(ctx, depth, lines, emit_util.cache_method_mode(statement.name))
  end
  if k == 'tcall' then
    if statement.name == 'list_delete_all' then
      local lines = emit_util.list_clear_lines((statement.args or {})[1], depth, ctx)
      if lines then return lines end
    end
    if statement.name == 'insert' and type((statement.args or {})[1]) == 'table' and
        statement.args[1].k == 'list' and
        list_is_coerced(statement.args[1].owner, statement.args[1].name) then
      local list_text = emit_expr(statement.args[1], ctx)
      return { p .. 'if #' .. list_text .. ' < 200000 then table.insert(' .. list_text .. ', ' ..
        num_operand_text(statement.args[2], ctx, 0) .. ') end' }
    end
    local parts = {}
    for _, arg in ipairs(statement.args) do parts[#parts + 1] = emit_expr(arg, ctx) end
    if statement.name == 'list_delete_all' then
      return { p .. 'scratch.list_delete_all(' .. table.concat(parts, ', ') .. ')' }
    end
    if statement.name == 'insert' and #parts == 2 then
      return { p .. 'if #' .. parts[1] .. ' < 200000 then ' .. parts[1] ..
        '[#' .. parts[1] .. ' + 1] = ' .. parts[2] .. ' end' }
    end
    return { p .. 'table.' .. statement.name .. '(' .. table.concat(parts, ', ') .. ')' }
  end
  if k == 'setvar' or k == 'changevar' then
    if k == 'setvar' then
      local builder = ctx.builders and ctx.builders[SB.key(statement.owner, statement.name)]
      if builder then
        local rhs = SB.append_rhs(statement.value, statement.owner, statement.name)
        if rhs ~= nil then
          return { p .. builder.local_name .. '[#' .. builder.local_name .. ' + 1] = ' ..
            SB.value_expr(rhs, ctx) }
        end
        if type(statement.value) == 'table' and statement.value.k == 'lit' and
            statement.value.value == '' then
          return { p .. builder.local_name .. ' = {}' }
        end
        return { p .. builder.local_name .. ' = { ' .. emit_expr(statement.value, ctx) .. ' }' }
      end
    end
    local owner = var_owner_text(ctx, statement.owner)
    local name = lua_string(statement.name)
    local source = statement.value
    if k == 'changevar' then
      source = bin('+', var(statement.owner, statement.name), statement.value)
    end
    local target_numeric
    if statement.owner == 'local' then
      target_numeric = ctx.numeric_locals ~= nil and ctx.numeric_locals[statement.name] == true
    else
      target_numeric = ctx.numeric_globals ~= nil and ctx.numeric_globals[statement.name] == true
    end
    local list_read = type(source) == 'table' and (source.k == 'listr' or
      (source.k == 'call' and source.name == 'list_item'))
    local value = emit_expr(source, ctx, 0,
      (k == 'changevar' or (target_numeric and list_read)) and 'num' or 'auto')
    local flow = ctx.flow
    local local_number = flow and flow.locals.number or CLASS.active_number
    local global_number = flow and flow.globals.number or CLASS.global_number
    if statement.owner == "local" and ctx.cached_vars and ctx.cached_vars[statement.name] then
      local entry = ctx.cached_vars[statement.name]
      if entry.written and (target_numeric or not list_read) and infer.expr_is_number_value(source,
          flow and flow.locals.num or ctx.numeric_locals or {},
          flow and flow.globals.num or ctx.numeric_globals or {},
          CLASS.active_strict, CLASS.global_strict, local_number, global_number) then
        local lines = { p .. entry.raw_local .. ' = ' .. value }
        if CLASS.may_be_nan(source) then
          lines[#lines + 1] = p .. entry.num_local .. ' = ' .. entry.raw_local ..
            ' ~= ' .. entry.raw_local .. ' and 0 or ' .. entry.raw_local
        else
          lines[#lines + 1] = p .. entry.num_local .. ' = ' .. entry.raw_local
        end
        return lines
      end
      ctx.cache_invalid = true
    end
    local num_read
    if statement.owner == 'local' then
      num_read = (CLASS.active_num_read_locals or {})[statement.name] == true
    else
      num_read = (CLASS.active_num_read_globals or {})[statement.name] == true
    end
    -- A variable that only ever holds a number needs no coercion and no scope
    -- lookup, so writing both tables directly is the same state change as
    -- set_var without the call. The canonical value takes the expression once
    -- and the numeric shadow follows it, and the expression itself has to be a
    -- number: a numeric string would leave the canonical value a string where
    -- set_var would have coerced it. set_var also stores a NaN as 0 in the
    -- numeric shadow, which the guard below reproduces -- Mast 3D's
    -- interpolations divide by a zero span and depend on it.
    if (target_numeric or not list_read) and infer.expr_is_number_value(source,
        flow and flow.locals.num or ctx.numeric_locals or {},
        flow and flow.globals.num or ctx.numeric_globals or {},
        CLASS.active_strict, CLASS.global_strict, local_number, global_number) then
      local canonical = field_access(owner .. ".vars_raw", statement.name)
      local written = { p .. "local _v = " .. value, p .. canonical .. " = _v" }
      if num_read then
        local shadow = field_access(owner .. ".n", statement.name)
        if CLASS.may_be_nan(source) then
          written[#written + 1] = p .. shadow .. " = _v ~= _v and 0 or _v"
        else
          written[#written + 1] = p .. shadow .. " = _v"
        end
      end
      return written
    end
    local canonical = field_access(owner .. '.vars_raw', statement.name)
    local written = { p .. 'local _v = ' .. value, p .. canonical .. ' = _v' }
    if num_read then
      written[#written + 1] = p .. field_access(owner .. '.n', statement.name) .. ' = scratch.num(_v)'
    end
    return written
  end
  if k == 'assign' then
    return { p .. emit_expr(statement.target, ctx) .. ' = ' .. emit_expr(statement.value, ctx) }
  end
  if k == 'unsupported' then
    return { p .. 'scratch.unsupported(' .. lua_string(statement.opcode) .. ')' }
  end
  if k == 'if' then return emit_if(statement, depth, ctx) end
  if k == 'repeat' then
    return SB.emit_loop(statement, depth, ctx, function(c)
      return { p .. 'for _ = 1, ' .. repeat_limit(statement.count, c) .. ' do' }
    end, p .. 'end')
  end
  if k == 'forever' then
    return SB.emit_loop(statement, depth, ctx, function()
      return { p .. 'while true do' }
    end, p .. 'end')
  end
  if k == 'repeat_until' then
    return SB.emit_loop(statement, depth, ctx, function()
      return { p .. 'while ' .. emit_util.while_condition_text(statement.cond, ctx) .. ' do' }
    end, p .. 'end')
  end
  if k == 'while' then
    return SB.emit_loop(statement, depth, ctx, function(c)
      return { p .. 'while ' .. emit_expr(statement.cond, c) .. ' do' }
    end, p .. 'end')
  end
  if k == 'wait_until' then
    if ctx.cached_vars then ctx.cache_invalid = true end
    local lines = {}
    for _, line in ipairs(SB.sync_lines(ctx, p)) do lines[#lines + 1] = line end
    lines[#lines + 1] = p .. 'while ' .. emit_util.while_condition_text(statement.cond, ctx) .. ' do'
    lines[#lines + 1] = p .. '  scratch.yield()'
    lines[#lines + 1] = p .. 'end'
    for _, line in ipairs(SB.reload_lines(ctx, p)) do lines[#lines + 1] = line end
    return lines
  end
  if k == 'foreach' then
    if ctx.cached_vars and ctx.cached_vars[statement.name] then ctx.cache_invalid = true end
    local owner = var_owner_text(ctx, statement.owner)
    local canonical = field_access(owner .. '.vars_raw', statement.name)
    local num_read
    if statement.owner == 'local' then
      num_read = (CLASS.active_num_read_locals or {})[statement.name] == true
    else
      num_read = (CLASS.active_num_read_globals or {})[statement.name] == true
    end
    local shadow = num_read and field_access(owner .. '.n', statement.name) or nil
    local list_node = statement.list_expr
    local number_list = list_node ~= nil and list_node.k == 'list' and
      (list_is_number(list_node.owner, list_node.name) or
       emit_util.list_is_finite(list_node.owner, list_node.name))
    return SB.emit_loop(statement, depth, ctx, function(c)
      local lines
      if list_node then
        local list_value = emit_expr(list_node, c)
        lines = { p .. 'for i = 1, #' .. list_value .. ' do',
                  p .. '  local _v = ' .. list_value .. '[i]',
                  p .. '  ' .. canonical .. ' = _v' }
        if shadow then
          if number_list then
            lines[#lines + 1] = p .. '  ' .. shadow .. ' = _v'
          else
            lines[#lines + 1] = p .. '  ' .. shadow .. ' = scratch.num(_v)'
          end
        end
      else
        lines = { p .. 'for i = 1, ' .. foreach_limit(statement.count_expr or lit(0), c) .. ' do',
                  p .. '  ' .. canonical .. ' = i' }
        if shadow then lines[#lines + 1] = p .. '  ' .. shadow .. ' = i' end
      end
      return lines
    end, p .. 'end')
  end
  if k == 'callproc' then
    local parts = {}
    local callee = ctx.procedures_by_key and ctx.procedures_by_key[statement.key]
    if callee and #(callee.body or {}) == 0 then
      local pure = true
      for _, arg in ipairs(statement.args or {}) do
        if not emit_util.expr_without_random(arg) then pure = false break end
      end
      if pure then return {} end
    end
    for index, arg in ipairs(statement.args) do
      local callee_param = callee and callee.params[index]
      if callee_param and callee_param.numeric and not callee_param.raw_used and
          not callee_param.compared then
        parts[#parts + 1] = num_operand_text(arg, ctx, 0)
      else
        parts[#parts + 1] = emit_expr(arg, ctx)
      end
    end
    local line = p .. method_text(ctx.receiver, statement.key, parts)
    local sync = SB.sync_lines(ctx, p)
    local lines
    if #sync > 0 then
      sync[#sync + 1] = line
      for _, l in ipairs(SB.reload_lines(ctx, p)) do sync[#sync + 1] = l end
      lines = sync
    else
      lines = { line }
    end
    return emit_util.cache_callee_lines(ctx, depth, lines, statement.key)
  end
  return { p .. 'scratch.unsupported(' .. lua_string(k) .. ')' }
end

function emit_body(body, depth, ctx, in_warp)
  if in_warp ~= nil then ctx.in_warp = in_warp end
  local lines = {}
  for index, statement in ipairs(body or {}) do
    local saved_prev = ctx.prev_stmt
    ctx.prev_stmt = index > 1 and body[index - 1] or nil
    for _, line in ipairs(emit_util.node_comment_lines(statement, depth)) do lines[#lines + 1] = line end
    local cse_lines, saved_cse = SB.cse_prepare(statement, depth, ctx)
    for _, line in ipairs(cse_lines) do lines[#lines + 1] = line end
    for _, line in ipairs(emit_stmt(statement, depth, ctx)) do lines[#lines + 1] = line end
    ctx.cse = saved_cse
    ctx.prev_stmt = saved_prev
    if ctx.opt >= 2 and statement.k == 'call' and
        (statement.name == 'stop_this_script' or statement.name == 'stop_all') then
      break
    end
  end
  return lines
end

-- One script as a self-contained expression, `scratch.hat(args, function(self)
-- ... end)`, emitted at `depth`.  A module file holds these at depth 1.
local function emit_script(script, depth, ctx)
  if script._flow then ctx.flow = script._flow end
  if script._range_entry then ctx.range = script._range_entry end
  local p = pad(depth)
  ctx.builder_names = {}
  ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
  local args = {}
  for _, arg in ipairs(script.args) do args[#args + 1] = emit_expr(arg, ctx) end
  local prefix = ''
  for _, arg in ipairs(args) do prefix = prefix .. arg .. ', ' end
  if ctx.prelude then
    ctx.prelude_count = (ctx.prelude_count or 0) + 1
    local name = '_script' .. ctx.prelude_count
    if #ctx.prelude > 0 then ctx.prelude[#ctx.prelude + 1] = '' end
    ctx.prelude[#ctx.prelude + 1] = 'local function ' .. name .. '(' .. ctx.receiver .. ')'
    for _, line in ipairs(hoist_stage_lists(emit_body(script.body, 1, ctx))) do ctx.prelude[#ctx.prelude + 1] = line end
    ctx.prelude[#ctx.prelude + 1] = 'end'
    local lines = emit_util.node_comment_lines(script, depth)
    lines[#lines + 1] = p .. 'scratch.' .. script.hat .. '(' .. prefix .. name .. '),'
    return lines
  end
  local lines = emit_util.node_comment_lines(script, depth)
  lines[#lines + 1] = p .. 'scratch.' .. script.hat .. '(' .. prefix ..
    'function(' .. ctx.receiver .. ')'
  for _, line in ipairs(hoist_stage_lists(emit_body(script.body, depth + 1, ctx))) do lines[#lines + 1] = line end
  lines[#lines + 1] = p .. 'end),'
  return lines
end

function emit_util.emit_scripts(scripts, depth, ctx)
  local p = pad(depth)
  if #scripts == 0 then return { p .. 'scripts = {},' } end
  local lines = { p .. 'scripts = {' }
  for _, script in ipairs(scripts) do
    for _, line in ipairs(emit_script(script, depth + 1, ctx)) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- -- script splitting --------------------------------------------------------

-- Group key for a hat.  Broadcasts get a module each, because a broadcast is
-- the unit a reader looks for; every other hat groups by kind, so a sprite with
-- twenty `when key pressed` scripts gets one `keys.lua` rather than twenty
-- five-line files.
local HAT_GROUP = {
  when_green_flag = 'green_flag',
  when_key_pressed = 'keys',
  when_this_sprite_clicked = 'clicked',
  when_stage_clicked = 'stage_clicked',
  when_backdrop_switches_to = 'backdrop',
  when_greater_than = 'greater_than',
  when_cloned = 'cloned',
}

local function group_name(script)
  if script.hat == 'when_broadcast' then
    local name = script.args[1]
    local text = name and name.k == 'lit' and type(name.value) == 'string' and name.value or ''
    return sanitize_identifier('broadcast_' .. text, 'broadcast')
  end
  return HAT_GROUP[script.hat] or sanitize_identifier(script.hat, 'script')
end

-- Scripts grouped by hat, in first-appearance order so the file set and the
-- order inside each file depend only on the project.
local function group_scripts(scripts)
  local groups, order = {}, {}
  for _, script in ipairs(scripts) do
    local name = group_name(script)
    local group = groups[name]
    if not group then
      group = { name = name, scripts = {} }
      groups[name] = group
      order[#order + 1] = group
    end
    group.scripts[#group.scripts + 1] = script
  end
  return order
end

-- Body statements as one line group each, so a script can be cut between
-- statements without splitting a loop or an if.
local function emit_body_groups(body, depth, ctx)
  local groups = {}
  for index, statement in ipairs(body or {}) do
    local saved_prev = ctx.prev_stmt
    ctx.prev_stmt = index > 1 and body[index - 1] or nil
    local group = emit_util.node_comment_lines(statement, depth)
    local cse_lines, saved_cse = SB.cse_prepare(statement, depth, ctx)
    for _, line in ipairs(cse_lines) do group[#group + 1] = line end
    for _, line in ipairs(emit_stmt(statement, depth, ctx)) do group[#group + 1] = line end
    ctx.cse = saved_cse
    groups[#groups + 1] = group
    ctx.prev_stmt = saved_prev
    if ctx.opt >= 2 and statement.k == 'call' and
        (statement.name == 'stop_this_script' or statement.name == 'stop_all') then
      break
    end
  end
  return groups
end

-- A script too long for one file on its own: the hat goes in one file and its
-- body is cut at statement boundaries into part modules, each returning a
-- function.  A plain Lua call neither yields nor starts a new Scratch thread,
-- so the thread, the yield points and the statement order are preserved, and
-- every file stays under the cap.
local function split_script_files(script, cap, ctx, module_path, prefix, used_stems, group_name)
  local receiver = ctx.receiver
  local budget = cap - 12
  local parts, current, count = {}, {}, 0
  for _, lines in ipairs(emit_body_groups(script.body, 1, ctx)) do
    if count > 0 and count + #lines > budget then
      parts[#parts + 1] = current
      current, count = {}, 0
    end
    for _, line in ipairs(lines) do current[#current + 1] = line end
    count = count + #lines
  end
  if #current > 0 then parts[#parts + 1] = current end

  local files, names, part_names = {}, {}, {}
  for index, part in ipairs(parts) do
    local stem = unique_filename(group_name .. '_part_' .. index, used_stems)
    local lines = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")', '', 'return function(' .. receiver .. ')' }
    for _, line in ipairs(part) do lines[#lines + 1] = line end
    lines[#lines + 1] = 'end'
    files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = lines }
    part_names[#part_names + 1] = prefix .. '.' .. stem
  end

  local stem = unique_filename(group_name, used_stems)
  local lines = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")' }
  for index, name in ipairs(part_names) do
    lines[#lines + 1] = 'local part_' .. index .. ' = require("' .. name .. '")'
  end
  lines[#lines + 1] = ''
  local args = {}
  for _, arg in ipairs(script.args) do args[#args + 1] = emit_expr(arg, ctx) end
  local arg_prefix = ''
  for _, arg in ipairs(args) do arg_prefix = arg_prefix .. arg .. ', ' end
  lines[#lines + 1] = 'return {'
  for _, line in ipairs(emit_util.node_comment_lines(script, 1)) do lines[#lines + 1] = line end
  lines[#lines + 1] = '  scratch.' .. script.hat .. '(' .. arg_prefix .. 'function(' .. receiver .. ')'
  for index = 1, #part_names do
    lines[#lines + 1] = '    part_' .. index .. '(' .. receiver .. ')'
  end
  lines[#lines + 1] = '  end),'
  lines[#lines + 1] = '}'
  files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = lines }
  names[#names + 1] = prefix .. '.' .. stem
  return files, names
end

local MODULE_HEADER = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")', '', 'return {' }

local function module_lines(body)
  local lines = {}
  for _, line in ipairs(MODULE_HEADER) do lines[#lines + 1] = line end
  for _, line in ipairs(body) do lines[#lines + 1] = line end
  lines[#lines + 1] = '}'
  return lines
end

-- Pack one group's scripts into complete module files of at most `cap` lines.
-- A script is never cut across files unless it is itself over the cap.
local function pack_scripts(scripts, cap, ctx, module_path, prefix, used_stems, group_name)
  local files, names, current, count = {}, {}, {}, 0
  local function flush()
    if #current > 0 then
      local stem = unique_filename(group_name, used_stems)
      files[#files + 1] = { path = module_path .. '/' .. stem .. '.lua', lines = module_lines(current) }
      names[#names + 1] = prefix .. '.' .. stem
      current, count = {}, 0
    end
  end
  for _, script in ipairs(scripts) do
    local lines = emit_script(script, 1, ctx)
    if #lines > cap then
      flush()
      local part_files, part_names =
        split_script_files(script, cap, ctx, module_path, prefix, used_stems, group_name)
      for _, file in ipairs(part_files) do files[#files + 1] = file end
      for _, name in ipairs(part_names) do names[#names + 1] = name end
    elseif count > 0 and count + #lines > cap then
      flush()
      current = lines
      count = #lines
    else
      for _, line in ipairs(lines) do current[#current + 1] = line end
      count = count + #lines
    end
  end
  flush()
  return files, names
end

-- Pack line groups (one procedure, one script) into files of at most `cap`
-- lines, never cutting a group.  A group that is itself over the cap gets a
-- file of its own.
local function pack_groups(groups, cap)
  local files, current, count = {}, {}, 0
  for _, lines in ipairs(groups) do
    if count > 0 and count + #lines > cap then
      files[#files + 1] = current
      current, count = {}, 0
    end
    for _, line in ipairs(lines) do current[#current + 1] = line end
    count = count + #lines
  end
  if #current > 0 then files[#files + 1] = current end
  return files
end

local function emit_params(params, depth)
  local p = pad(depth)
  if #params == 0 then return { p .. 'params = {},' } end
  local entries = {}
  for _, item in ipairs(params) do
    entries[#entries + 1] = '{ name = ' .. lua_string(item.name) .. ', type = ' ..
      lua_string(item.type) .. ', default = ' .. lua_string(item.default) .. ' }'
  end
  local inline = p .. 'params = { ' .. table.concat(entries, ', ') .. ' },'
  if #inline <= 100 then return { inline } end
  local lines = { p .. 'params = {' }
  for _, entry in ipairs(entries) do lines[#lines + 1] = p .. '  ' .. entry .. ',' end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- A non-warp procedure reached only from warp procedures runs without screen
-- refresh in every call, so its loops never yield either.
function infer.mark_effective_warp(procedures, scripts)
  local callers = {}
  for _, procedure in ipairs(procedures or {}) do
    callers[procedure.key] = {}
    procedure.effective_warp = false
  end
  local function record(caller_key, body)
    for _, statement in ipairs(body or {}) do
      local calls = {}
      infer.collect_calls(statement, calls)
      for _, call in ipairs(calls) do
        local list = callers[call.key]
        if list then list[#list + 1] = caller_key end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do record(procedure.key, procedure.body) end
  for _, script in ipairs(scripts or {}) do record(nil, script.body) end
  local effective, candidate = {}, {}
  for _, procedure in ipairs(procedures or {}) do
    local key = procedure.key
    if procedure.warp then
      effective[key] = true
    elseif #callers[key] > 0 then
      candidate[key] = true
    end
  end
  local changed = true
  while changed do
    changed = false
    for key in pairs(candidate) do
      if not effective[key] then
        local ok = true
        for _, caller in ipairs(callers[key]) do
          if caller == nil or not (effective[caller] or candidate[caller]) then
            ok = false
            break
          end
        end
        if ok then
          effective[key] = true
          changed = true
        end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    procedure.effective_warp = effective[procedure.key] or false
  end
end

-- Per-procedure facts for loop-local promotion: whether a call can yield,
-- stop the thread or read variables dynamically, and which variables it
-- touches, propagated through the call graph.
-- Procedure entries at `depth`, one line group per procedure, without the
-- surrounding `procedures = { }`, so the same lines serve the inline table and
-- a standalone module.
infer.stop_flags = function(procedures)
  local direct, callees = {}, {}
  local function scan(node, state)
    if type(node) ~= 'table' then return end
    if node.k == 'callproc' and type(node.key) == 'string' then state.calls[node.key] = true end
    for _, value in pairs(node) do scan(value, state) end
  end
  for _, procedure in ipairs(procedures) do
    local state = { stop = false, calls = {} }
    scan(procedure.body or {}, state)
    direct[procedure.key] = state.stop
    callees[procedure.key] = state.calls
  end
  local stops = {}
  for key, value in pairs(direct) do stops[key] = value end
  local changed = true
  while changed do
    changed = false
    for key, calls in pairs(callees) do
      if not stops[key] then
        for callee in pairs(calls) do
          if stops[callee] then
            stops[key] = true
            changed = true
            break
          end
        end
      end
    end
  end
  return stops
end

emit_util.build_cache_plan = function(procedure, ctx)
  if not (procedure.warp or procedure.effective_warp) then return nil end
  local reads, writes, write_nodes, foreach_writes = {}, {}, {}, {}
  local has_wait_until = false
  local function scan(node)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == 'wait_until' then has_wait_until = true end
    if k == 'var' and node.owner == 'local' then
      reads[node.name] = (reads[node.name] or 0) + 1
    elseif (k == 'setvar' or k == 'changevar') and node.owner == 'local' then
      writes[node.name] = (writes[node.name] or 0) + 1
      local list = write_nodes[node.name]
      if not list then list = {}; write_nodes[node.name] = list end
      list[#list + 1] = node
    elseif k == 'foreach' and node.owner == 'local' then
      foreach_writes[node.name] = true
    end
    for key, value in pairs(node) do
      if key ~= 'comments' and type(value) == 'table' then scan(value) end
    end
  end
  scan(procedure.body or {})
  if has_wait_until then return nil end
  local function writes_are_number(name)
    for _, node in ipairs(write_nodes[name] or {}) do
      if node.k == 'setvar' then
        local flow = node._flow
        if flow then
          if not infer.expr_is_number_value(node.value, flow.locals.num, flow.globals.num,
              flow.locals.num, flow.globals.num, flow.locals.number, flow.globals.number) then
            return false
          end
        elseif not CLASS.active_number[name] then
          return false
        end
      end
    end
    return true
  end
  local names = {}
  for name in pairs(reads) do names[name] = true end
  for name in pairs(writes) do names[name] = true end
  local candidates = {}
  for name in pairs(names) do
    if not foreach_writes[name] then
      local written = writes[name] ~= nil
      if not written or writes_are_number(name) then
        candidates[#candidates + 1] = {
          name = name,
          written = written,
          score = (reads[name] or 0) + (writes[name] or 0) * 2,
        }
      end
    end
  end
  table.sort(candidates, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.name < b.name
  end)
  local plan, order = {}, {}
  local used = { self = true, scratch = true }
  for _, item in ipairs(procedure.params or {}) do used[item.lua_name] = true end
  for _, candidate in ipairs(candidates) do
    if #order >= 32 then break end
    local base = sanitize_identifier(candidate.name, 'var')
    local entry = {
      name = candidate.name,
      written = candidate.written,
      read_any = (reads[candidate.name] or 0) > 0,
      raw_local = unique_identifier('_v_' .. base, used),
      num_local = unique_identifier('_n_' .. base, used),
      used_raw = false,
      used_num = false,
    }
    plan[candidate.name] = entry
    order[#order + 1] = entry
  end
  if #order == 0 then return nil end
  return plan, order
end

emit_util.param_index_hoists = function(procedure, used)
  local counts, params = {}, {}
  for _, param in ipairs(procedure.params or {}) do params[param.name] = param end
  local function note(expr)
    if type(expr) == 'table' and expr.k == 'param' and expr.ref then
      counts[expr.ref.name] = (counts[expr.ref.name] or 0) + 1
    end
  end
  local function scan(node)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == 'listr' then
      note(node.idx)
    elseif k == 'call' then
      local name = node.name
      local args = node.args or {}
      if name == 'list_item' or name == 'list_delete' or name == 'list_remove' or
          name == 'list_set' or name == 'list_replace' or name == 'list_insert' then
        note(args[2])
      end
    end
    for key, value in pairs(node) do
      if key ~= 'comments' and type(value) == 'table' then scan(value) end
    end
  end
  scan(procedure.body or {})
  local lines = {}
  for name, count in pairs(counts) do
    local param = params[name]
    if param and count >= 2 and param.numeric then
      local hoist = unique_identifier('_i_' .. param.lua_name, used)
      param.hoist_index = hoist
      lines[#lines + 1] = 'local ' .. hoist .. ' = math.floor(' .. param.lua_name .. ')'
    end
  end
  table.sort(lines)
  return lines
end

local function emit_procedure_groups(procedures, depth, numeric_locals, numeric_globals, prelude)
  local p = pad(depth)
  local procedures_by_key = {}
  for _, procedure in ipairs(procedures) do procedures_by_key[procedure.key] = procedure end
  local direct_procedures = infer.direct_procedures(procedures)
  local stop_flags = infer.stop_flags(procedures)
  local used_names = { self = true, scratch = true }
  for _, procedure in ipairs(procedures) do
    for _, item in ipairs(procedure.params) do used_names[item.lua_name] = true end
  end
  local ctx = { receiver = 'self', stage_script = false, opt = S2L_OPT or 3, vectorize = false,
                in_warp = false, in_procedure = true,
                numeric_locals = numeric_locals, numeric_globals = numeric_globals,
                procedures_by_key = procedures_by_key, used_names = used_names }
  local groups = {}
  local count = 0
  for _, procedure in ipairs(procedures) do
    local lines = {}
    if not prelude then
      for _, line in ipairs(emit_util.node_comment_lines(procedure, depth)) do lines[#lines + 1] = line end
    end
    lines[#lines + 1] = p .. procedure.key .. ' = {'
    lines[#lines + 1] = p .. '  proccode = ' .. lua_string(procedure.proccode) .. ','
    for _, line in ipairs(emit_params(procedure.params, depth + 1)) do lines[#lines + 1] = line end
    lines[#lines + 1] = p .. '  warp = ' .. (procedure.warp and 'true' or 'false') .. ','
    if direct_procedures[procedure.key] then
      lines[#lines + 1] = p .. '  direct = true,'
    end
    if not stop_flags[procedure.key] then
      lines[#lines + 1] = p .. '  stops = false,'
    end
    local signature = { 'self' }
    for _, item in ipairs(procedure.params) do signature[#signature + 1] = item.lua_name end
    local body_depth = prelude and 1 or depth + 2
    if procedure._flow then ctx.flow = procedure._flow end
    local index_hoists = emit_util.param_index_hoists(procedure, used_names)
    if procedure._range_entry then ctx.range = procedure._range_entry end
    ctx.builder_names = {}
    ctx.param_names = {}
    for _, item in ipairs(procedure.params) do ctx.param_names[item.lua_name] = true end
    ctx.builders, ctx.builders_list = nil, nil
    ctx.prev_stmt = nil
    ctx.cse, ctx.cse_names, ctx.cse_count = nil, nil, nil
    local warp_body = procedure.warp or procedure.effective_warp
    local cache_plan, cache_order = emit_util.build_cache_plan(procedure, ctx)
    local body_lines
    if cache_plan then
      ctx.cached_vars = cache_plan
      ctx.cache_order = cache_order
      ctx.cache_invalid = false
      body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
      if ctx.cache_invalid then
        ctx.cached_vars = nil
        ctx.cache_order = nil
        ctx.cache_invalid = false
        if procedure._flow then ctx.flow = procedure._flow end
        if procedure._range_entry then ctx.range = procedure._range_entry end
        body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
      else
        local declarations = emit_util.cache_declaration_lines(ctx, body_depth)
        local ending = emit_util.cache_flush_lines(ctx, body_depth)
        local combined = {}
        for _, line in ipairs(declarations) do combined[#combined + 1] = line end
        for _, line in ipairs(body_lines) do combined[#combined + 1] = line end
        for _, line in ipairs(ending) do combined[#combined + 1] = line end
        body_lines = combined
      end
      ctx.cached_vars = nil
      ctx.cache_order = nil
      ctx.cache_invalid = false
    else
      body_lines = emit_body(procedure.body, body_depth, ctx, warp_body)
    end
    local hoist_lines = {}
    for _, line in ipairs(index_hoists) do
      hoist_lines[#hoist_lines + 1] = pad(body_depth) .. line
    end
    for _, param in ipairs(procedure.params) do
      if param.hoist_name then
        if param.hoist_overwrite then
          -- A custom block parameter is a writable local in Scratch, so the
          -- numeric form lives in a local shadow rather than being assigned
          -- back to the argument.
          hoist_lines[#hoist_lines + 1] = pad(body_depth) .. 'local ' .. param.lua_name ..
            ' = scratch.num(' .. param.lua_name .. ')'
        else
          hoist_lines[#hoist_lines + 1] = pad(body_depth) .. 'local ' .. param.hoist_name ..
            ' = scratch.num(' .. param.lua_name .. ')'
        end
      end
    end
    if #hoist_lines > 0 then
      local combined = {}
      for _, line in ipairs(hoist_lines) do combined[#combined + 1] = line end
      for _, line in ipairs(body_lines) do combined[#combined + 1] = line end
      body_lines = combined
    end
    local reserved = { self = true, stage = true, scratch = true }
    for _, param in ipairs(procedure.params) do
      reserved[param.lua_name] = true
      if param.hoist_name then reserved[param.hoist_name] = true end
    end
    body_lines = hoist_stage_lists(body_lines, reserved)
    if prelude then
      count = count + 1
      local name = '_proc' .. count
      if #prelude > 0 then prelude[#prelude + 1] = '' end
      for _, line in ipairs(emit_util.node_comment_lines(procedure, 0)) do prelude[#prelude + 1] = line end
      prelude[#prelude + 1] = 'local function ' .. name .. '(' .. table.concat(signature, ', ') .. ')'
      for _, line in ipairs(body_lines) do prelude[#prelude + 1] = line end
      prelude[#prelude + 1] = 'end'
      lines[#lines + 1] = p .. '  body = ' .. name .. ','
    else
      lines[#lines + 1] = p .. '  body = function(' .. table.concat(signature, ', ') .. ')'
      for _, line in ipairs(body_lines) do lines[#lines + 1] = line end
      lines[#lines + 1] = p .. '  end,'
    end
    lines[#lines + 1] = p .. '},'
    groups[#groups + 1] = lines
  end
  return groups
end

local function emit_procedures(procedures, depth, numeric_locals, numeric_globals, prelude)
  local p = pad(depth)
  if #procedures == 0 then return { p .. 'procedures = {},' } end
  local lines = { p .. 'procedures = {' }
  for _, group in ipairs(emit_procedure_groups(procedures, depth + 1, numeric_locals, numeric_globals, prelude)) do
    for _, line in ipairs(group) do lines[#lines + 1] = line end
  end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- -- parser -----------------------------------------------------------------

local MENU_FIELDS = {
  motion_goto_menu = 'TO',
  motion_glideto_menu = 'TO',
  motion_pointtowards_menu = 'TOWARDS',
  looks_costume = 'COSTUME',
  looks_backdrop = 'BACKDROP',
  looks_backdrops = 'BACKDROP',
  sound_sounds_menu = 'SOUND_MENU',
  sound_effects_menu = 'EFFECT',
  sound_beats_menu = 'BEATS',
  sensing_touchingobjectmenu = 'TOUCHINGOBJECTMENU',
  sensing_distancetomenu = 'DISTANCETOMENU',
  sensing_keyoptions = 'KEY_OPTION',
  sensing_of_object_menu = 'OBJECT',
  control_create_clone_of_menu = 'CLONE_OPTION',
  event_broadcast_menu = 'BROADCAST_OPTION',
  pen_menu_colorParam = 'colorParam',
}

local PRIMITIVE_SHADOWS = {
  math_number = { 'NUM', 'number' },
  math_positive_number = { 'NUM', 'number' },
  math_whole_number = { 'NUM', 'number' },
  math_integer = { 'NUM', 'number' },
  math_angle = { 'NUM', 'number' },
  text = { 'TEXT', 'string' },
  colour_picker = { 'COLOUR', 'color' },
}

local BOOLEAN_OPCODES = {
  operator_and = true, operator_or = true, operator_not = true,
  operator_lt = true, operator_gt = true, operator_equals = true,
  operator_contains = true, data_listcontainsitem = true,
  sensing_touchingobject = true, sensing_touchingcolor = true,
  sensing_coloristouchingcolor = true, sensing_keypressed = true,
  sensing_mousedown = true, argument_reporter_boolean = true,
}

local NOOP_OPCODES = {
  motion_scroll_right = true, motion_scroll_up = true, motion_align_scene = true,
  motion_xscroll = true, motion_yscroll = true, looks_hideallsprites = true,
  looks_changestretchby = true, looks_setstretchto = true, data_showlist = true,
  data_hidelist = true, data_showvariable = true, data_hidevariable = true,
  sensing_userid = true,
}

local UNMAPPED_OPCODES = { sound_changeeffectby = true, sensing_loud = true }

local PROPERTY_READERS = {
  motion_xposition = 'x', motion_yposition = 'y', motion_direction = 'direction',
  looks_size = 'size', sound_volume = 'volume',
}

local PROPERTY_WRITERS = {
  motion_setx = { 'x', 'X' }, motion_sety = { 'y', 'Y' },
  motion_pointindirection = { 'direction', 'DIRECTION' },
  looks_setsizeto = { 'size', 'SIZE' }, looks_setsize = { 'size', 'SIZE' },
}

local STMT_MAP = {
  motion_movesteps = { 'method', 'move', { { 'input', 'STEPS' } } },
  motion_turnright = { 'method', 'turn_right', { { 'input', 'DEGREES' } } },
  motion_turnleft = { 'method', 'turn_left', { { 'input', 'DEGREES' } } },
  motion_goto = { 'method', 'goto', { { 'input', 'TO' } } },
  motion_gotoxy = { 'method', 'goto_xy', { { 'input', 'X' }, { 'input', 'Y' } } },
  motion_glideto = { 'method', 'glide_to', { { 'input', 'SECS' }, { 'input', 'TO' } } },
  motion_glidesecstoxy = { 'method', 'glide_to_xy', { { 'input', 'SECS' }, { 'input', 'X' }, { 'input', 'Y' } } },
  motion_pointtowards = { 'method', 'point_towards', { { 'input', 'TOWARDS' } } },
  motion_changexby = { 'method', 'change_x', { { 'input', 'DX' } } },
  motion_changeyby = { 'method', 'change_y', { { 'input', 'DY' } } },
  motion_ifonedgebounce = { 'method', 'bounce_on_edge', {} },
  motion_setrotationstyle = { 'method', 'set_rotation_style', { { 'field', 'STYLE', lower = true } } },
  looks_say = { 'method', 'say', { { 'input', 'MESSAGE' } } },
  looks_sayforsecs = { 'method', 'say_for', { { 'input', 'MESSAGE' }, { 'input', 'SECS' } } },
  looks_think = { 'method', 'think', { { 'input', 'MESSAGE' } } },
  looks_thinkforsecs = { 'method', 'think_for', { { 'input', 'MESSAGE' }, { 'input', 'SECS' } } },
  looks_nextcostume = { 'method', 'next_costume', {} },
  looks_switchcostumeto = { 'method', 'switch_costume', { { 'input', 'COSTUME' } } },
  looks_switchbackdropto = { 'method', 'switch_backdrop', { { 'input', 'BACKDROP' } } },
  looks_switchbackdroptoandwait = { 'method', 'switch_backdrop_and_wait', { { 'input', 'BACKDROP' } } },
  looks_nextbackdrop = { 'method', 'next_backdrop', {} },
  looks_changesizeby = { 'method', 'change_size', { { 'input', 'CHANGE' } } },
  looks_changesize = { 'method', 'change_size', { { 'input', 'CHANGE' } } },
  looks_changeeffectby = { 'method', 'change_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'CHANGE' } } },
  looks_seteffectto = { 'method', 'set_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'VALUE' } } },
  looks_cleargraphiceffects = { 'method', 'clear_graphic_effects', {} },
  looks_gotofrontback = { 'method', 'go_to_front_back', { { 'field', 'FRONT_BACK', lower = true } } },
  sound_play = { 'method', 'play_sound', { { 'input', 'SOUND_MENU' } } },
  sound_playuntildone = { 'method', 'play_sound_until_done', { { 'input', 'SOUND_MENU' } } },
  sound_stopallsounds = { 'method', 'stop_all_sounds', {} },
  sound_setvolumeto = { 'method', 'set_volume', { { 'input', 'VOLUME' } } },
  sound_changevolumeby = { 'method', 'change_volume', { { 'input', 'VOLUME' } } },
  sound_seteffectto = { 'method', 'set_sound_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'VALUE' } } },
  sound_cleareffects = { 'method', 'clear_sound_effects', {} },
  event_broadcast = { 'call', 'broadcast', { { 'input', 'BROADCAST_INPUT' } } },
  event_broadcastandwait = { 'call', 'broadcast_and_wait', { { 'input', 'BROADCAST_INPUT' } } },
  control_wait = { 'call', 'wait', { { 'input', 'DURATION' } } },
  control_create_clone_of = { 'method', 'create_clone', { { 'input', 'CLONE_OPTION' } } },
  control_delete_this_clone = { 'method', 'delete_clone', {} },
  sensing_touchingobject = { 'method', 'touching', { { 'input', 'TOUCHINGOBJECTMENU' } } },
  sensing_touchingcolor = { 'method', 'touching_color', { { 'input', 'COLOR' } } },
  sensing_coloristouchingcolor = { 'method', 'color_touching_color', { { 'input', 'COLOR' }, { 'input', 'COLOR2' } } },
  sensing_distanceto = { 'method', 'distance_to', { { 'input', 'DISTANCETOMENU' } } },
  sensing_askandwait = { 'method', 'ask_and_wait', { { 'input', 'QUESTION' } } },
  sensing_setdragmode = { 'method', 'set_drag_mode', { { 'field', 'DRAG_MODE', lower = true } } },
  sensing_resettimer = { 'call', 'reset_timer', {} },
  pen_clear = { 'method', 'pen_clear', {} },
  pen_stamp = { 'method', 'stamp', {} },
  pen_penDown = { 'method', 'pen_down', {} },
  pen_penUp = { 'method', 'pen_up', {} },
  pen_setPenColorToColor = { 'method', 'set_pen_color', { { 'input', 'COLOR' } } },
  pen_changePenColorParamBy = { 'method', 'change_pen_color_param', { { 'field', 'COLOR_PARAM', lower = true }, { 'input', 'VALUE' } } },
  pen_setPenColorParamTo = { 'method', 'set_pen_color_param', { { 'field', 'COLOR_PARAM', lower = true }, { 'input', 'VALUE' } } },
  pen_changePenSizeBy = { 'method', 'change_pen_size', { { 'input', 'SIZE' } } },
  pen_setPenSizeTo = { 'method', 'set_pen_size', { { 'input', 'SIZE' } } },
  pen_setPenShadeToNumber = { 'method', 'set_pen_shade', { { 'input', 'SHADE' } } },
  pen_changePenShadeBy = { 'method', 'change_pen_shade', { { 'input', 'SHADE' } } },
  pen_setPenHueToNumber = { 'method', 'set_pen_hue', { { 'input', 'HUE' } } },
  pen_changePenHueBy = { 'method', 'change_pen_hue', { { 'input', 'HUE' } } },
}

local EXPR_MAP = {
  sensing_answer = { 'call', 'answer', {} },
  sensing_keypressed = { 'call', 'key_pressed', { { 'input', 'KEY_OPTION' } } },
  sensing_mousedown = { 'call', 'mouse_down', {} },
  sensing_mousex = { 'call', 'mouse_x', {} },
  sensing_mousey = { 'call', 'mouse_y', {} },
  sensing_loudness = { 'call', 'loudness', {} },
  sensing_timer = { 'call', 'timer', {} },
  sensing_of = { 'method', 'of', { { 'field', 'PROPERTY' }, { 'input', 'OBJECT' } } },
  sensing_current = { 'call', 'current', { { 'field', 'CURRENTMENU' } } },
  sensing_dayssince2000 = { 'call', 'days_since_2000', {} },
  sensing_username = { 'call', 'username', {} },
  sensing_touchingobject = { 'method', 'touching', { { 'input', 'TOUCHINGOBJECTMENU' } } },
  sensing_touchingcolor = { 'method', 'touching_color', { { 'input', 'COLOR' } } },
  sensing_coloristouchingcolor = { 'method', 'color_touching_color', { { 'input', 'COLOR' }, { 'input', 'COLOR2' } } },
  sensing_distanceto = { 'method', 'distance_to', { { 'input', 'DISTANCETOMENU' } } },
  operator_random = { 'call', 'random', { { 'input', 'FROM' }, { 'input', 'TO' } } },
  operator_letter_of = { 'call', 'letter_of', { { 'input', 'LETTER' }, { 'input', 'STRING' } } },
  operator_length = { 'call', 'length', { { 'input', 'STRING' } } },
  operator_contains = { 'call', 'contains', { { 'input', 'STRING1' }, { 'input', 'STRING2' } } },
  operator_round = { 'call', 'round', { { 'input', 'NUM' } } },
  operator_mathop = { 'call', 'mathop', { { 'field', 'OPERATOR' }, { 'input', 'NUM' } } },
}

local HAT_MAP = {
  event_whenflagclicked = { 'when_green_flag', {} },
  event_whenkeypressed = { 'when_key_pressed', { { 'field', 'KEY_OPTION' } } },
  event_whenthisspriteclicked = { 'when_this_sprite_clicked', {} },
  event_whenstageclicked = { 'when_stage_clicked', {} },
  event_whenbroadcastreceived = { 'when_broadcast', { { 'broadcast' } } },
  event_whenbackdropswitchesto = { 'when_backdrop_switches_to', { { 'field', 'BACKDROP' } } },
  event_whengreaterthan = { 'when_greater_than', { { 'field', 'WHENGREATERTHANMENU', lower = true }, { 'input', 'VALUE' } } },
  control_start_as_clone = { 'when_cloned', {} },
}

local function json_list(value)
  if type(value) == 'table' then return value end
  if type(value) == 'string' and value ~= '' then
    local ok, decoded = pcall(s2l.json_decode, value)
    if ok and type(decoded) == 'table' then return decoded end
  end
  return {}
end

function scratch_round(value)
  local number = tonumber(value)
  if not number or number ~= number or number == math.huge or number == -math.huge then return 0 end
  return math.floor(number + 0.5)
end

local function scratch_string(value)
  if type(value) == 'boolean' then return value and 'true' or 'false' end
  if type(value) == 'string' then return value end
  if type(value) == 'number' then
    if math.type(value) == 'integer' then return tostring(value) end
    if value == math.floor(value) and math.abs(value) < 1e16 then return string.format('%d', value) end
    return lua_number(value)
  end
  return tostring(value)
end

function truthy(value)
  if type(value) == 'boolean' then return value end
  if type(value) == 'number' then return value ~= 0 and value == value end
  if type(value) == 'string' then
    return value ~= '' and value ~= '0' and string.lower(value) ~= 'false'
  end
  return not not value
end

local function clean_number(value)
  if type(value) == 'number' and value == math.floor(value) and math.abs(value) < 1e16 then
    return math.floor(value)
  end
  return value
end

local function numeric_literal(value)
  if type(value) == 'boolean' then return lit(value) end
  if type(value) == 'number' then return lit(clean_number(value)) end
  if type(value) == 'string' then
    local text = string.match(value, '^%s*(.-)%s*$') or ''
    if text == '' then return lit(0) end
    if string.match(text, '^[%+%-]?%d+$') then return lit(tonumber(text)) end
    local number = tonumber(text)
    if number then return lit(clean_number(number)) end
    return lit(value)
  end
  return lit(tostring(value))
end

local function color_literal(value)
  if type(value) == 'string' then
    local text = string.match(value, '^%s*(.-)%s*$') or ''
    local digits = string.match(text, '^#(%x%x%x%x%x%x)$')
    if digits then return hex(tonumber(digits, 16)) end
    digits = string.match(text, '^#(%x%x%x)$')
    if digits then
      local expanded = string.gsub(digits, '(.)', '%1%1')
      return hex(tonumber(expanded, 16))
    end
    digits = string.match(text, '^0x(%x%x%x%x%x%x)$')
    if digits then return hex(tonumber(digits, 16)) end
  end
  return lit(value)
end

local function literal_index(expr)
  if type(expr) ~= 'table' or expr.k ~= 'lit' then return nil end
  local value = expr.value
  if type(value) == 'boolean' then return nil end
  if type(value) == 'number' then
    if value == math.floor(value) then return math.floor(value) end
    return nil
  end
  if type(value) == 'string' then
    local text = string.lower(string.match(value, '^%s*(.-)%s*$') or '')
    if text == 'last' or text == 'all' or text == 'random' then return text end
    if string.match(text, '^[%+%-]?%d+$') then return tonumber(text) end
  end
  return nil
end

local function field_pair(block, name)
  local field = (block.fields or {})[name]
  if type(field) == 'table' then return field[1], field[2] end
  return nil, nil
end

local function field(block, name, default)
  local value = field_pair(block, name)
  if value == nil or value == '' then
    if default ~= nil and default ~= '' then return default end
    return ''
  end
  return value
end

local function input_block_id(raw)
  if type(raw) ~= 'table' then return nil end
  if raw[1] == 2 or raw[1] == 1 then
    if type(raw[2]) == 'string' then return raw[2] end
  elseif raw[1] == 3 then
    if type(raw[2]) == 'string' then return raw[2] end
    if type(raw[3]) == 'string' then return raw[3] end
  end
  return nil
end

local function negate(expr)
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'number' then
    return lit(-expr.value)
  end
  return bin('-', lit(0), expr)
end

local Parser = {}
Parser.__index = Parser

local function new_parser(raw, target, stage, register_broadcast)
  local self = setmetatable({}, Parser)
  self.raw = raw
  self.target = target
  self.name = target.name
  self.blocks = raw.blocks or {}
  if type(self.blocks) ~= 'table' then self.blocks = {} end
  self.stage = stage
  self.register_broadcast = register_broadcast
  self.local_vars_by_id = {}
  self.local_vars_by_name = {}
  for _, variable in ipairs(target.variables or {}) do
    self.local_vars_by_id[variable.id] = variable
    if self.local_vars_by_name[variable.name] == nil then
      self.local_vars_by_name[variable.name] = variable
    end
  end
  self.local_lists_by_id = {}
  self.local_lists_by_name = {}
  for _, item in ipairs(target.lists or {}) do
    self.local_lists_by_id[item.id] = item
    if self.local_lists_by_name[item.name] == nil then
      self.local_lists_by_name[item.name] = item
    end
  end
  self.scripts = {}
  self.procedures = {}
  self.block_nodes = {}
  self.workspace_comments = {}
  self.proc_by_proccode = {}
  self.proc_by_def_id = {}
  self.used_proc_keys = {}
  self.param_map = {}
  self.param_types = {}
  self.param_refs = {}
  self.expr_depth = 0
  self.stack_depth = 0
  self.active_blocks = {}
  return self
end

function Parser:top_level_blocks()
  local result = {}
  for id, block in pairs(self.blocks) do
    if type(block) == 'table' and (block.topLevel or (block.parent == nil and not block.shadow)) then
      result[#result + 1] = { id = id, block = block }
    end
  end
  table.sort(result, function(a, b)
    local ay = as_number(a.block.y, 0)
    local by = as_number(b.block.y, 0)
    if ay ~= by then return ay < by end
    local ax = as_number(a.block.x, 0)
    local bx = as_number(b.block.x, 0)
    if ax ~= bx then return ax < bx end
    return a.id < b.id
  end)
  return result
end

function Parser:prototype_block(block_id, block)
  local raw = (block.inputs or {}).custom_block
  local prototype_id = input_block_id(raw)
  if prototype_id and self.blocks[prototype_id] then
    local candidate = self.blocks[prototype_id]
    if type(candidate) == 'table' then return candidate end
  end
  for _, other in pairs(self.blocks) do
    if type(other) == 'table' and other.opcode == 'procedures_prototype' and
        other.parent == block_id then
      return other
    end
  end
  return nil
end

function Parser:prototype_arg_name(prototype, ident)
  local raw = (prototype.inputs or {})[ident]
  local block_id = input_block_id(raw)
  if not block_id then return '' end
  local block = self.blocks[block_id]
  if type(block) ~= 'table' then return '' end
  return as_string(field_pair(block, 'VALUE'), '')
end

function Parser:parse_params(mutation, prototype)
  local ids = json_list(mutation.argumentids)
  local names = json_list(mutation.argumentnames)
  local defaults = json_list(mutation.argumentdefaults)
  local types = json_list(mutation.argumenttypes)
  local inferred_types = {}
  do
    local proccode = tostring(mutation.proccode or '')
    local index = 1
    while true do
      local start_position = string.find(proccode, '%', index, true)
      if start_position == nil then break end
      local kind = string.sub(proccode, start_position + 1, start_position + 1)
      if kind == 'n' then
        inferred_types[#inferred_types + 1] = 'number'
      elseif kind == 's' then
        inferred_types[#inferred_types + 1] = 'string'
      elseif kind == 'b' then
        inferred_types[#inferred_types + 1] = 'boolean'
      end
      index = start_position + 1
    end
  end
  if #ids == 0 and mutation.argumentids == nil and mutation.argumentnames == nil then
    ids = {}
    for _, ident in ipairs(ordered_keys(prototype.inputs or {})) do
      ids[#ids + 1] = tostring(ident)
    end
  end
  if #names == 0 then
    for _, ident in ipairs(ids) do
      names[#names + 1] = self:prototype_arg_name(prototype, ident)
    end
  end
  while #names < #ids do names[#names + 1] = 'arg' .. (#names + 1) end
  while #defaults < #ids do defaults[#defaults + 1] = '' end
  while #types < #ids do types[#types + 1] = inferred_types[#types + 1] or 'number' end
  local used = {}
  local params = {}
  for index, ident in ipairs(ids) do
    local name = names[index] or ('arg' .. index)
    local raw_type = string.lower(tostring(types[index] or 'number'))
    local ptype = (raw_type == 'boolean' or raw_type == 'string') and raw_type or 'number'
    local default = defaults[index]
    if type(default) == 'boolean' then
      default = default and 'true' or 'false'
    elseif default == nil then
      default = ''
    else
      default = tostring(default)
    end
    local lua_name = unique_identifier(sanitize_identifier(name, 'arg' .. index), used)
    params[#params + 1] = {
      name = tostring(name), type = ptype, default = default,
      lua_name = lua_name, id = tostring(ident),
    }
  end
  return params
end

function Parser:discover_procedures(top)
  for _, entry in ipairs(top) do
    local block = entry.block
    if block.opcode == 'procedures_definition' then
      local prototype = self:prototype_block(entry.id, block)
      if prototype then
        local mutation = prototype.mutation or {}
        local proccode = tostring(mutation.proccode or '')
        local params = self:parse_params(mutation, prototype)
        local key = unique_identifier(sanitize_identifier(proccode, 'proc'), self.used_proc_keys)
        local procedure = {
          key = key, proccode = proccode, params = params,
          warp = as_bool(mutation.warp, false), body = {},
        }
        self.procedures[#self.procedures + 1] = procedure
        self.proc_by_def_id[entry.id] = procedure
        if self.proc_by_proccode[proccode] == nil then
          self.proc_by_proccode[proccode] = procedure
        end
      end
    end
  end
end

function Parser:parse_stack(first_id)
  local result = {}
  local seen = {}
  self.stack_depth = (self.stack_depth or 0) + 1
  if self.stack_depth > 200 then
    self.stack_depth = self.stack_depth - 1
    return result
  end
  local block_id = type(first_id) == 'string' and first_id or nil
  while block_id do
    if seen[block_id] then break end
    seen[block_id] = true
    if self.active_blocks[block_id] then
      break
    end
    self.active_blocks[block_id] = true
    local block = self.blocks[block_id]
    if type(block) ~= 'table' then break end
    local statement = self:parse_stmt(block, block_id)
    if type(statement) == 'table' then
      statement.block_id = block_id
      self.block_nodes[block_id] = statement
    end
    if type(statement) == 'table' and statement.k == 'list' then
      for _, item in ipairs(statement.items) do result[#result + 1] = item end
    elseif statement ~= nil then
      result[#result + 1] = statement
    end
    self.active_blocks[block_id] = nil
    block_id = type(block.next) == 'string' and block.next or nil
  end
  self.stack_depth = self.stack_depth - 1
  return result
end

function Parser:parse_substack(block, name)
  local raw = (block.inputs or {})[name]
  local block_id = input_block_id(raw)
  if not block_id then return {} end
  return self:parse_stack(block_id)
end

function Parser:parse()
  local top = self:top_level_blocks()
  self:discover_procedures(top)
  for _, entry in ipairs(top) do
    local block = entry.block
    local opcode = block.opcode
    if opcode == 'procedures_definition' then
      local procedure = self.proc_by_def_id[entry.id]
      if procedure then
        procedure.block_id = entry.id
        self.block_nodes[entry.id] = procedure
        self.param_map = {}
        self.param_types = {}
        self.param_refs = {}
        for _, item in ipairs(procedure.params) do
          self.param_map[item.name] = item.lua_name
          self.param_types[item.name] = item.type
          self.param_refs[item.name] = item
        end
        procedure.body = self:parse_stack(block.next)
        self.param_map = {}
        self.param_types = {}
        self.param_refs = {}
      end
    elseif not block.shadow then
      local hat = HAT_MAP[opcode]
      if hat then
        self.param_map = {}
        self.param_refs = {}
        local args = self:expand_args(hat[2], block)
        local body = self:parse_stack(block.next)
        local script = { hat = hat[1], args = args, body = body, block_id = entry.id }
        self.block_nodes[entry.id] = script
        self.scripts[#self.scripts + 1] = script
      end
    end
  end
  self:attach_comments()
end

function Parser:parse_comments()
  local raw = self.raw and self.raw.comments
  local result = {}
  if type(raw) ~= 'table' then return result end
  local function normalize(value)
    if type(value) ~= 'number' or value ~= value or value == math.huge or value == -math.huge then
      return 0
    end
    return value
  end
  local function add(id, entry)
    if type(entry) ~= 'table' then return end
    local text = entry.text
    if type(text) ~= 'string' then text = '' end
    local block_id = type(entry.blockId) == 'string' and entry.blockId or nil
    result[#result + 1] = {
      id = tostring(id),
      block_id = block_id,
      text = text,
      x = normalize(entry.x),
      y = normalize(entry.y),
    }
  end
  if #raw > 0 then
    for index, entry in ipairs(raw) do
      add(type(entry) == 'table' and entry.id or index, entry)
    end
  else
    for id, entry in pairs(raw) do add(id, entry) end
  end
  table.sort(result, function(a, b)
    if a.y ~= b.y then return a.y < b.y end
    if a.x ~= b.x then return a.x < b.x end
    return a.id < b.id
  end)
  return result
end

function Parser:attach_comments()
  local comments = self:parse_comments()
  if #comments == 0 then
    self.workspace_comments = {}
    return
  end
  local workspace = {}
  local function attach(node, comment)
    if type(node) ~= 'table' then return end
    node.comments = node.comments or {}
    node.comments[#node.comments + 1] = comment
  end
  for _, comment in ipairs(comments) do
    local node = nil
    if comment.block_id ~= nil then
      local id = comment.block_id
      local seen = {}
      while type(id) == 'string' and not seen[id] do
        seen[id] = true
        node = self.block_nodes[id]
        if node ~= nil then break end
        local block = self.blocks[id]
        if type(block) ~= 'table' then break end
        id = type(block.parent) == 'string' and block.parent or nil
      end
    end
    if node ~= nil then
      attach(node, comment)
    else
      workspace[#workspace + 1] = comment
    end
  end
  self.workspace_comments = workspace
end

function Parser:expand_args(args, block)
  local result = {}
  for _, arg in ipairs(args) do
    if arg[1] == 'input' then
      result[#result + 1] = self:input(block, arg[2], arg.boolean)
    elseif arg[1] == 'field' then
      local value = field(block, arg[2], '')
      local text = tostring(value)
      if string.match(text, '^%s*$') then
        -- Some projects serialize the menu as a shadow input instead of a
        -- block field; read the menu's own field in that shape rather than
        -- guessing a parameter name.
        local menu_id = input_block_id((block.inputs or {})[arg[2]])
        local menu_block = menu_id and self.blocks[menu_id] or nil
        local menu_field = menu_block and MENU_FIELDS[menu_block.opcode] or nil
        local menu_value = menu_block and menu_field
            and field(menu_block, menu_field, '') or nil
        if menu_value ~= nil and not string.match(tostring(menu_value), '^%s*$') then
          text = tostring(menu_value)
        elseif arg[2] == 'COLOR_PARAM' then
          text = 'color'
        end
      end
      if arg.lower then text = string.lower(string.match(text, '^%s*(.-)%s*$') or '') end
      result[#result + 1] = lit(text)
    elseif arg[1] == 'broadcast' then
      local name, ident = field_pair(block, 'BROADCAST_OPTION')
      self.register_broadcast(name, ident)
      result[#result + 1] = lit(as_string(name, ''))
    elseif arg[1] == 'str' then
      result[#result + 1] = lit(tostring(arg[2]))
    elseif arg[1] == 'num' then
      result[#result + 1] = lit(arg[2])
    else
      result[#result + 1] = lit('')
    end
  end
  return result
end

function Parser:input(block, name, boolean, default)
  local raw = (block.inputs or {})[name]
  if raw == nil then
    local fallback = default or lit('')
    if not boolean then return fallback end
    if fallback.k == 'bool' or (fallback.k == 'lit' and type(fallback.value) == 'boolean') then
      return fallback
    end
    return bool(fallback)
  end
  local expr = self:parse_input_raw(raw, block, name)
  if not boolean then return expr end
  return self:as_bool(expr, raw)
end

function Parser:as_bool(expr, raw)
  if expr.k == 'bool' or (expr.k == 'lit' and type(expr.value) == 'boolean') then return expr end
  if expr.k == 'param' and expr.ptype == 'boolean' then return bool(expr) end
  local opcode = self:input_opcode(raw)
  if opcode and BOOLEAN_OPCODES[opcode] then return expr end
  return bool(expr)
end

function Parser:input_opcode(raw)
  local block_id = input_block_id(raw)
  if not block_id then return nil end
  local block = self.blocks[block_id]
  if type(block) ~= 'table' then return nil end
  return block.opcode
end

function Parser:parse_input_raw(raw, block, name)
  if type(raw) ~= 'table' or #raw == 0 then return lit('') end
  local kind = raw[1]
  if kind == 1 then
    local value = raw[2]
    if type(value) == 'string' and self.blocks[value] then
      return self:block_expr(value)
    end
    return self:parse_primitive(value)
  end
  if kind == 2 or kind == 3 then
    for i = 2, #raw do
      local value = raw[i]
      if type(value) == 'string' then
        if value ~= '' then return self:block_expr(value) end
      elseif type(value) == 'table' then
        if #value > 0 then return self:parse_primitive(value) end
      elseif value ~= nil then
        return self:parse_primitive(value)
      end
    end
    return lit('')
  end
  return lit('')
end

function Parser:parse_primitive(value)
  if value == nil then return lit('') end
  if type(value) ~= 'table' then return lit(value) end
  if #value == 0 then return lit('') end
  local code = value[1]
  local payload = value[2] or ''
  if code == 4 or code == 5 or code == 6 or code == 7 or code == 8 then
    return numeric_literal(payload)
  end
  if code == 9 then return color_literal(payload) end
  if code == 10 then return lit(as_string(payload, '')) end
  if code == 11 or code == 14 then
    self.register_broadcast(payload, value[3])
    return lit(as_string(payload, ''))
  end
  if code == 12 then return self:var_expr(payload, value[3]) end
  if code == 13 then
    return call('list_contents', { self:list_expr(payload, value[3]) })
  end
  if code == 1 then return lit(as_string(payload, '')) end
  return lit(as_string(payload, ''))
end

function Parser:menu_expr(block, opcode)
  local field_name = MENU_FIELDS[opcode]
  if not field_name then
    local fields = block.fields or {}
    local keys = ordered_keys(fields)
    if #keys ~= 1 then return lit('') end
    field_name = keys[1]
  end
  local value, ident = field_pair(block, field_name)
  if opcode == 'event_broadcast_menu' then
    self.register_broadcast(value, ident)
    return lit(as_string(value, ''))
  end
  local primitive = PRIMITIVE_SHADOWS[opcode]
  if primitive then
    local kind = primitive[2]
    if kind == 'number' then return numeric_literal(value) end
    if kind == 'color' then return color_literal(value) end
    return lit(as_string(value, ''))
  end
  if type(value) == 'boolean' then return lit(value) end
  if type(value) == 'number' then return lit(clean_number(value)) end
  return lit(as_string(value, ''))
end

function Parser:number_name(block, kind)
  local value = string.lower(string.match(as_string(field(block, 'NUMBER_NAME', 'number'), 'number'), '^%s*(.-)%s*$') or '')
  if value == 'name' then return kind .. '_name' end
  return kind .. '_number'
end

function Parser:resolve_variable(block)
  local value, ident = field_pair(block, 'VARIABLE')
  return self:resolve_var_inline(value, ident)
end

function Parser:resolve_var_inline(value, ident)
  local name = value ~= nil and tostring(value) or ''
  ident = type(ident) == 'string' and ident ~= '' and ident or nil
  if ident and self.stage.vars_by_id[ident] then local v = self.stage.vars_by_id[ident]; return v.lua_name or v.name, 'global' end
  if ident and self.local_vars_by_id[ident] then local v = self.local_vars_by_id[ident]; return v.lua_name or v.name, 'local' end
  if self.local_vars_by_name[name] then local v = self.local_vars_by_name[name]; return v.lua_name or v.name, 'local' end
  if self.stage.vars_by_name[name] then local v = self.stage.vars_by_name[name]; return v.lua_name or v.name, 'global' end
  return name, 'local'
end

function Parser:resolve_list(block)
  local value, ident = field_pair(block, 'LIST')
  return self:resolve_list_inline(value, ident)
end

function Parser:resolve_list_inline(value, ident)
  local name = value ~= nil and tostring(value) or ''
  ident = type(ident) == 'string' and ident ~= '' and ident or nil
  if ident and self.stage.lists_by_id[ident] then local v = self.stage.lists_by_id[ident]; return v.lua_name or v.name, 'global' end
  if ident and self.local_lists_by_id[ident] then local v = self.local_lists_by_id[ident]; return v.lua_name or v.name, 'local' end
  if self.local_lists_by_name[name] then local v = self.local_lists_by_name[name]; return v.lua_name or v.name, 'local' end
  if self.stage.lists_by_name[name] then local v = self.stage.lists_by_name[name]; return v.lua_name or v.name, 'global' end
  return name, 'local'
end

function Parser:var_ref(block)
  local name, owner = self:resolve_variable(block)
  return var(owner, name)
end

function Parser:list_ref(block)
  local name, owner = self:resolve_list(block)
  return list(owner, name)
end

function Parser:var_expr(value, ident)
  local name, owner = self:resolve_var_inline(value, ident)
  return var(owner, name)
end

function Parser:list_expr(value, ident)
  local name, owner = self:resolve_list_inline(value, ident)
  return list(owner, name)
end

-- An index that can only be a whole number: a positive integer, a variable
-- whose value Scratch keeps numeric, a whole-number reporter, or one of those
-- combined with integer constants.
function emit_util.integer_literal(expr)
  if type(expr) ~= 'table' or expr.k ~= 'lit' then return nil end
  local value = expr.value
  if type(value) == 'number' then
    if value == math.floor(value) then return value end
    return nil
  end
  if type(value) == 'string' then
    local number = js_number(value)
    if number ~= nil and number == math.floor(number) then return number end
  end
  return nil
end

function emit_util.integer_shaped(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'lit' then
    local value = emit_util.integer_literal(expr)
    return value ~= nil and value >= 1
  end
  if expr.k == 'var' then return true end
  if expr.k == 'len' then return true end
  if expr.k == 'call' then
    if expr.name == 'list_index_of' or expr.name == 'list_length' or
        expr.name == 'length' or expr.name == 'round' then
      return true
    end
    if expr.name == 'mathop' and #expr.args == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
      if op == 'floor' or op == 'ceiling' then return true end
      if op == 'abs' and emit_util.integer_shaped(expr.args[2]) then return true end
    end
    return false
  end
  if expr.k == 'bin' and (expr.op == '+' or expr.op == '-' or expr.op == '*') then
    if emit_util.integer_shaped(expr.left) and emit_util.integer_shaped(expr.right) then return true end
    if emit_util.integer_shaped(expr.left) and emit_util.integer_literal(expr.right) ~= nil then return true end
    if emit_util.integer_shaped(expr.right) and emit_util.integer_literal(expr.left) ~= nil then return true end
  end
  return false
end

function Parser:item_of_list(list_expr, idx)
  local literal = literal_index(idx)
  if type(literal) == 'number' and literal > 0 then
    -- A missing item reads as the empty string in scratch-vm, and the
    -- direct index would surface nil instead.
    return { k = 'listr', list = list_expr, idx = lit(literal) }
  end
  if literal == 'last' then return { k = 'listr', list = list_expr, idx = len(list_expr) } end
  if emit_util.integer_shaped(idx) then return { k = 'listr', list = list_expr, idx = idx } end
  if static_type(idx) == 'number' then
    return { k = 'listr', list = list_expr, idx = idx, floor = true }
  end
  return call('list_item', { list_expr, idx })
end

function Parser:delete_list(list_expr, idx)
  local literal = literal_index(idx)
  if literal == 'all' then return stmt_call('list_delete_all', { list_expr }) end
  if literal == 'last' then return stmt_tcall('remove', { list_expr }) end
  return stmt_call('list_remove', { list_expr, idx })
end

function Parser:insert_list(list_expr, idx, item)
  local literal = literal_index(idx)
  if literal == 'last' then return stmt_tcall('insert', { list_expr, item }) end
  return stmt_call('list_insert', { list_expr, idx, item })
end

function Parser:replace_list(list_expr, idx, item)
  return stmt_call('list_set', { list_expr, idx, item })
end

function Parser:default_argument(param)
  if param == nil then return lit('') end
  if param.type == 'boolean' then
    return lit(string.lower(string.match(param.default, '^%s*(.-)%s*$') or '') == 'true')
  end
  return lit(param.default)
end

function Parser:list_value(raw, block, name)
  if raw == nil then return nil end
  if type(raw) ~= 'table' or #raw == 0 then return nil end
  local candidates = {}
  local kind = raw[1]
  if kind == 1 then
    candidates[1] = raw[2]
  elseif kind == 2 or kind == 3 then
    candidates[1] = raw[2]
    candidates[2] = raw[3]
  end
  for _, candidate in ipairs(candidates) do
    if type(candidate) == 'table' and #candidate > 0 then
      local primitive = candidate
      if primitive[1] == 13 then
        return self:list_expr(primitive[2], primitive[3])
      end
      if primitive[1] == 10 then
        -- [10, name, id]: the id decides local vs global, not the name.
        return self:list_expr(as_string(primitive[2], ''), as_string(primitive[3], ''))
      end
    elseif type(candidate) == 'string' and candidate ~= '' then
      local candidate_block = self.blocks[candidate]
      if type(candidate_block) == 'table' and candidate_block.opcode == 'data_listcontents' then
        local list_name, ident = field_pair(candidate_block, 'LIST')
        local resolved, owner = self:resolve_list_inline(list_name, ident)
        return list(owner, resolved)
      end
    end
  end
  return nil
end

function Parser:parse_for_each(block)
  local variable, owner = self:resolve_variable(block)
  local raw = (block.inputs or {}).VALUE
  local list_expr = self:list_value(raw, block, 'VALUE')
  local body = self:parse_substack(block, 'SUBSTACK')
  if list_expr ~= nil then
    return stmt_foreach(owner, variable, list_expr, nil, body)
  end
  local count = self:input(block, 'VALUE', false, lit(0))
  return stmt_foreach(owner, variable, nil, count, body)
end

function Parser:parse_procedure_call(block)
  local mutation = block.mutation or {}
  local proccode = tostring(mutation.proccode or '')
  local argument_ids = json_list(mutation.argumentids)
  local procedure = self.proc_by_proccode[proccode]
  local inputs = block.inputs or {}
  if procedure == nil then
    local args = { lit(proccode) }
    for _, argument_id in ipairs(argument_ids) do
      local raw = inputs[argument_id]
      if raw == nil then args[#args + 1] = lit('') else args[#args + 1] = self:parse_input_raw(raw, block, argument_id) end
    end
    return stmt_call('unknown_procedure', args)
  end
  if #argument_ids == 0 then
    for _, item in ipairs(procedure.params) do argument_ids[#argument_ids + 1] = item.id end
  end
  local args = {}
  for index, argument_id in ipairs(argument_ids) do
    local raw = inputs[argument_id]
    if raw ~= nil then
      args[#args + 1] = self:parse_input_raw(raw, block, argument_id)
    else
      args[#args + 1] = self:default_argument(procedure.params[index])
    end
  end
  return stmt_callproc(procedure.key, args)
end

function Parser:parse_stmt(block, block_id)
  local opcode = block.opcode
  if type(opcode) ~= 'string' then return nil end
  if opcode == 'control_if' then
    return stmt_if(self:input(block, 'CONDITION', true, lit(false)), self:parse_substack(block, 'SUBSTACK'), {})
  end
  if opcode == 'control_if_else' then
    return stmt_if(self:input(block, 'CONDITION', true, lit(false)),
      self:parse_substack(block, 'SUBSTACK'), self:parse_substack(block, 'SUBSTACK2'))
  end
  if opcode == 'control_repeat' then
    return stmt_repeat(self:input(block, 'TIMES', false, lit(0)), self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_forever' then
    return stmt_forever(self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_repeat_until' then
    return stmt_repeat_until(self:input(block, 'CONDITION', true, lit(false)), self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_while' then
    return stmt_while(self:input(block, 'CONDITION', true, lit(false)), self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_wait_until' then
    return stmt_wait_until(self:input(block, 'CONDITION', true, lit(false)))
  end
  if opcode == 'control_for_each' then
    return self:parse_for_each(block)
  end
  if opcode == 'control_stop' then
    local option = string.lower(string.match(as_string(field(block, 'STOP_OPTION', 'all'), 'all'), '^%s*(.-)%s*$') or '')
    if option == 'all' then return stmt_call('stop_all', {}) end
    if option == 'this script' then return stmt_call('stop_this_script', {}) end
    if string.match(option, '^other scripts') then return stmt_call('stop_other_scripts', {}) end
    return stmt_unsupported(opcode)
  end
  if opcode == 'procedures_call' then return self:parse_procedure_call(block) end
  if opcode == 'procedures_definition' or opcode == 'procedures_prototype' then return nil end
  if opcode == 'looks_goforwardbackwardlayers' or opcode == 'looks_goforwardbackward' then
    local direction = string.lower(string.match(as_string(field(block, 'FORWARD_BACKWARD', 'forward'), 'forward'), '^%s*(.-)%s*$') or '')
    local amount = self:input(block, 'NUM', false, lit(0))
    if direction == 'backward' then amount = negate(amount) end
    return stmt_method('go_forward_backward', { amount })
  end
  if opcode == 'data_setvariableto' then
    local name, owner = self:resolve_variable(block)
    return stmt_setvar(owner, name, self:input(block, 'VALUE'))
  end
  if opcode == 'data_changevariableby' then
    local name, owner = self:resolve_variable(block)
    return stmt_changevar(owner, name, self:input(block, 'VALUE'))
  end
  if opcode == 'data_addtolist' then
    local lr = self:list_ref(block)
    local it = self:input(block, 'ITEM')
    return stmt_tcall('insert', { lr, it })
  end
  if opcode == 'data_deleteoflist' then
    return self:delete_list(self:list_ref(block), self:input(block, 'INDEX'))
  end
  if opcode == 'data_deletealloflist' then
    return stmt_tcall('list_delete_all', { self:list_ref(block) })
  end
  if opcode == 'data_insertatlist' then
    return self:insert_list(self:list_ref(block), self:input(block, 'INDEX'), self:input(block, 'ITEM'))
  end
  if opcode == 'data_replaceitemoflist' then
    return self:replace_list(self:list_ref(block), self:input(block, 'INDEX'), self:input(block, 'ITEM'))
  end
  local writer = PROPERTY_WRITERS[opcode]
  if writer then
    return stmt_assign(prop(writer[1]), self:input(block, writer[2]))
  end
  if opcode == 'looks_show' then return stmt_assign(prop('visible'), lit(true)) end
  if opcode == 'looks_hide' then return stmt_assign(prop('visible'), lit(false)) end
  if NOOP_OPCODES[opcode] then return nil end
  if UNMAPPED_OPCODES[opcode] then return stmt_unsupported(opcode) end
  local spec = STMT_MAP[opcode]
  if spec then
    local args = self:expand_args(spec[3], block)
    if spec[1] == 'method' then return stmt_method(spec[2], args) end
    return stmt_call(spec[2], args)
  end
  if EXPR_MAP[opcode] or BOOLEAN_OPCODES[opcode] or opcode == 'data_variable' or
      opcode == 'data_listcontents' or opcode == 'data_itemoflist' or
      opcode == 'data_itemnumoflist' or opcode == 'data_lengthoflist' or
      opcode == 'data_listcontainsitem' or opcode == 'argument_reporter_string_number' or
      opcode == 'argument_reporter_boolean' or opcode == 'operator_add' or
      opcode == 'operator_subtract' or opcode == 'operator_multiply' or
      opcode == 'operator_divide' or opcode == 'operator_mod' or
      opcode == 'operator_join' or opcode == 'looks_costumenumbername' or
      opcode == 'looks_backdropnumbername' then
    return nil
  end
  return stmt_unsupported(opcode)
end

function Parser:block_expr(block_id)
  if self.expr_depth > 200 then return lit('') end
  self.expr_depth = self.expr_depth + 1
  local block = self.blocks[block_id]
  if type(block) ~= 'table' then
    self.expr_depth = self.expr_depth - 1
    return lit('')
  end
  local opcode = block.opcode
  local result
  if type(opcode) ~= 'string' then
    result = lit('')
  elseif MENU_FIELDS[opcode] or PRIMITIVE_SHADOWS[opcode] then
    result = self:menu_expr(block, opcode)
  elseif opcode == 'argument_reporter_string_number' or opcode == 'argument_reporter_boolean' then
    local value = field_pair(block, 'VALUE')
    local name = tostring(value)
    local lua_name = self.param_map[name]
    if lua_name == nil then
      if opcode == 'argument_reporter_boolean' and string.lower(name) == 'is turbowarp?' then
        result = lit(true)
      elseif opcode == 'argument_reporter_boolean' and string.lower(name) == 'is compiled?' then
        result = lit(false)
      else
        result = lit('')
      end
    else result = param(lua_name, self.param_types[name] or '', self.param_refs[name]) end
  elseif PROPERTY_READERS[opcode] then
    result = prop(PROPERTY_READERS[opcode])
  elseif opcode == 'looks_costumenumbername' then
    result = prop(self:number_name(block, 'costume'))
  elseif opcode == 'looks_backdropnumbername' then
    result = prop(self:number_name(block, 'backdrop'))
  elseif opcode == 'data_variable' then
    result = self:var_ref(block)
  elseif opcode == 'data_listcontents' then
    result = call('list_contents', { self:list_ref(block) })
  elseif opcode == 'data_itemoflist' then
    result = self:item_of_list(self:list_ref(block), self:input(block, 'INDEX'))
  elseif opcode == 'data_itemnumoflist' then
    result = call('list_index_of', { self:list_ref(block), self:input(block, 'ITEM') })
  elseif opcode == 'data_lengthoflist' then
    result = len(self:list_ref(block))
  elseif opcode == 'data_listcontainsitem' then
    result = call('list_contains', { self:list_ref(block), self:input(block, 'ITEM') })
  elseif opcode == 'operator_add' or opcode == 'operator_subtract' or
      opcode == 'operator_multiply' or opcode == 'operator_divide' or opcode == 'operator_mod' then
    local op = ({ operator_add = '+', operator_subtract = '-', operator_multiply = '*',
                  operator_divide = '/', operator_mod = '%' })[opcode]
    result = bin(op, numeric_operand(self:input(block, 'NUM1')), numeric_operand(self:input(block, 'NUM2')))
  elseif opcode == 'operator_lt' or opcode == 'operator_gt' or opcode == 'operator_equals' then
    local left = self:input(block, 'OPERAND1')
    local right = self:input(block, 'OPERAND2')
    if opcode == 'operator_lt' or opcode == 'operator_gt' then
      left = numeric_operand(left)
      right = numeric_operand(right)
    end
    local op = ({ operator_lt = '<', operator_gt = '>', operator_equals = '==' })[opcode]
    if static_type(left) == 'number' and static_type(right) == 'number' then
      result = bin(op, left, right)
    else
      local helper = ({ operator_lt = 'lt', operator_gt = 'gt', operator_equals = 'eq' })[opcode]
      result = call(helper, { left, right })
    end
  elseif opcode == 'operator_and' or opcode == 'operator_or' then
    result = bin(opcode == 'operator_and' and 'and' or 'or',
      self:input(block, 'OPERAND1', true), self:input(block, 'OPERAND2', true))
  elseif opcode == 'operator_not' then
    result = un('not', self:input(block, 'OPERAND', true))
  elseif opcode == 'operator_join' then
    result = bin('..', self:input(block, 'STRING1'), self:input(block, 'STRING2'))
  else
    local spec = EXPR_MAP[opcode]
    if spec then
      local args = self:expand_args(spec[3], block)
      if spec[1] == 'method' then result = method(spec[2], args) else result = call(spec[2], args) end
    elseif STMT_MAP[opcode] then
      result = unsupported(opcode)
    elseif NOOP_OPCODES[opcode] then
      result = lit('')
    else
      result = unsupported(opcode)
    end
  end
  self.expr_depth = self.expr_depth - 1
  return result
end

function numeric_operand(expr)
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' and
      string.match(expr.value, '^%s*$') then
    return lit(0)
  end
  return expr
end

-- -- constant folding (O3) --------------------------------------------------

local function fold_binary(op, left, right)
  if left.k ~= 'lit' or right.k ~= 'lit' then return nil end
  local a, b = left.value, right.value
  if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
    if type(a) ~= 'number' or type(b) ~= 'number' then return nil end
    if (op == '/' or op == '%') and b == 0 then return nil end
    local value
    if op == '+' then value = a + b
    elseif op == '-' then value = a - b
    elseif op == '*' then value = a * b
    elseif op == '/' then value = a / b
    else value = a - math.floor(a / b) * b end
    return lit(clean_number(value))
  end
  if op == '<' or op == '>' or op == '==' then
    if type(a) ~= 'number' or type(b) ~= 'number' then return nil end
    if op == '<' then return lit(a < b) end
    if op == '>' then return lit(a > b) end
    return lit(a == b)
  end
  if op == '..' then
    if (type(a) == 'string' or type(a) == 'number') and
        (type(b) == 'string' or type(b) == 'number') then
      return lit(scratch_string(a) .. scratch_string(b))
    end
    return nil
  end
  if op == 'and' or op == 'or' then
    if type(a) == 'boolean' and type(b) == 'boolean' then
      if op == 'and' then return lit(a and b) end
      return lit(a or b)
    end
  end
  return nil
end

local function fold_mathop(operator, value)
  if type(value) ~= 'number' then return nil end
  local result
  if operator == 'abs' then result = math.abs(value)
  elseif operator == 'floor' then result = math.floor(value)
  elseif operator == 'ceiling' then result = math.ceil(value)
  elseif operator == 'sqrt' then
    if value < 0 then return nil end
    result = math.sqrt(value)
  elseif operator == 'sin' then result = math.sin(value * math.pi / 180)
  elseif operator == 'cos' then result = math.cos(value * math.pi / 180)
  elseif operator == 'tan' then result = math.tan(value * math.pi / 180)
  elseif operator == 'asin' then
    if value < -1 or value > 1 then return nil end
    result = math.asin(value) * 180 / math.pi
  elseif operator == 'acos' then
    if value < -1 or value > 1 then return nil end
    result = math.acos(value) * 180 / math.pi
  elseif operator == 'atan' then result = math.atan(value) * 180 / math.pi
  elseif operator == 'ln' then
    if value <= 0 then return nil end
    result = math.log(value)
  elseif operator == 'log' then
    if value <= 0 then return nil end
    result = math.log(value, 10)
  elseif operator == 'e ^' then result = math.exp(value)
  elseif operator == '10 ^' then result = 10 ^ value
  else return nil end
  if result ~= result or result == math.huge or result == -math.huge then return nil end
  return clean_number(result)
end

local function fold_call(name, args)
  if name == 'round' and #args == 1 and args[1].k == 'lit' and type(args[1].value) == 'number' then
    return lit(scratch_round(args[1].value))
  end
  if name == 'length' and #args == 1 and args[1].k == 'lit' and type(args[1].value) == 'string' then
    return lit(#args[1].value)
  end
  if name == 'letter_of' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' then
    local idx, text = args[1].value, args[2].value
    if type(idx) == 'number' and type(text) == 'string' then
      local position = math.floor(idx)
      if position >= 1 and position <= #text then return lit(string.sub(text, position, position)) end
      return lit('')
    end
  end
  if name == 'join' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' then
    local a, b = args[1].value, args[2].value
    if (type(a) == 'string' or type(a) == 'number') and
        (type(b) == 'string' or type(b) == 'number') then
      return lit(scratch_string(a) .. scratch_string(b))
    end
  end
  if name == 'mathop' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' and
      type(args[1].value) == 'string' then
    local value = fold_mathop(args[1].value, args[2].value)
    if value ~= nil then return lit(value) end
  end
  if name == 'bool' and #args == 1 and args[1].k == 'lit' then
    return lit(truthy(args[1].value))
  end
  return nil
end

function fold_expr(expr)
  if type(expr) ~= 'table' then return expr end
  local k = expr.k
  if k == 'bin' then
    local left = fold_expr(expr.left)
    local right = fold_expr(expr.right)
    local folded = fold_binary(expr.op, left, right)
    if folded then return folded end
    return bin(expr.op, left, right)
  end
  if k == 'un' then
    local value = fold_expr(expr.value)
    if expr.op == 'not' and value.k == 'lit' and type(value.value) == 'boolean' then
      return lit(not value.value)
    end
    return un(expr.op, value)
  end
  if k == 'bool' then
    local value = fold_expr(expr.value)
    if value.k == 'lit' then return lit(truthy(value.value)) end
    return bool(value)
  end
  if k == 'call' then
    local args = {}
    for _, arg in ipairs(expr.args) do args[#args + 1] = fold_expr(arg) end
    local folded = fold_call(expr.name, args)
    if folded then return folded end
    return call(expr.name, args)
  end
  if k == 'method' then
    local args = {}
    for _, arg in ipairs(expr.args) do args[#args + 1] = fold_expr(arg) end
    return method(expr.name, args)
  end
  if k == 'tcall' then
    local args = {}
    for _, arg in ipairs(expr.args) do args[#args + 1] = fold_expr(arg) end
    return tcall(expr.name, args)
  end
  if k == 'index' then return index(fold_expr(expr.base), fold_expr(expr.index)) end
  if k == 'len' then
    local value = fold_expr(expr.value)
    if value.k == 'table' then return lit(#value.items) end
    if value.k == 'lit' and type(value.value) == 'string' then return lit(#value.value) end
    return len(value)
  end
  if k == 'table' then
    local items = {}
    for _, item in ipairs(expr.items) do items[#items + 1] = fold_expr(item) end
    return table_expr(items)
  end
  return expr
end

local function emit_broadcasts(broadcasts, depth)
  local p = pad(depth)
  if #broadcasts == 0 then return { p .. 'broadcasts = {},' } end
  local entries = {}
  for _, broadcast in ipairs(broadcasts) do entries[#entries + 1] = lua_string(broadcast.name) end
  local inline = p .. 'broadcasts = { ' .. table.concat(entries, ', ') .. ' },'
  if #inline <= 100 then return { inline } end
  local lines = { p .. 'broadcasts = {' }
  for _, entry in ipairs(entries) do lines[#lines + 1] = p .. '  ' .. entry .. ',' end
  lines[#lines + 1] = p .. '},'
  return lines
end

-- -- target files ------------------------------------------------------------

-- The target's scalar fields, without the surrounding braces.
local function emit_target_scalars(target, depth)
  local p = pad(depth)
  local lines = {}
  if target.is_stage then
    lines[#lines + 1] = p .. 'current_costume = ' .. lua_number(target.current_costume) .. ','
    lines[#lines + 1] = p .. 'volume = ' .. lua_number(target.volume) .. ','
    lines[#lines + 1] = p .. 'tempo = ' .. lua_number(target.tempo) .. ','
  else
    lines[#lines + 1] = p .. 'name = ' .. lua_string(target.name) .. ','
    lines[#lines + 1] = p .. 'x = ' .. lua_number(target.x) ..
      ', y = ' .. lua_number(target.y) .. ', direction = ' .. lua_number(target.direction) ..
      ', size = ' .. lua_number(target.size) .. ','
    lines[#lines + 1] = p .. 'visible = ' .. (target.visible and 'true' or 'false') ..
      ', draggable = ' .. (target.draggable and 'true' or 'false') .. ','
    lines[#lines + 1] = p .. 'rotation_style = ' .. lua_string(target.rotation_style) .. ','
    lines[#lines + 1] = p .. 'layer_order = ' .. lua_number(target.layer_order) .. ','
    lines[#lines + 1] = p .. 'current_costume = ' .. lua_number(target.current_costume) .. ','
    lines[#lines + 1] = p .. 'volume = ' .. lua_number(target.volume) .. ','
  end
  return lines
end

local function emit_target_assets(target, depth)
  local lines = {}
  for _, line in ipairs(emit_costumes(target.costumes, depth, target.asset_dir)) do
    lines[#lines + 1] = line
  end
  for _, line in ipairs(emit_sounds(target.sounds, depth, target.asset_dir)) do
    lines[#lines + 1] = line
  end
  return lines
end

local function module_name(module_path)
  return (string.gsub(module_path, '/', '.'))
end

-- `field = require("a")` for one module, `field = scratch.<helper>{...}` for
-- several, `field = {}` for none.
local function require_field(field, helper, names, depth)
  local p = pad(depth)
  if #names == 0 then return { p .. field .. ' = {},' } end
  if #names == 1 then return { p .. field .. ' = require("' .. names[1] .. '"),' } end
  local lines = { p .. field .. ' = scratch.' .. helper .. '{' }
  for _, name in ipairs(names) do lines[#lines + 1] = p .. '  "' .. name .. '",' end
  lines[#lines + 1] = p .. '},'
  return lines
end

local function append(target, lines)
  for _, line in ipairs(lines) do target[#target + 1] = line end
end

-- Emit one target as `<module_path>.lua`, plus modules under `<module_path>/`
-- when a single file would exceed the cap.  Returns { { path, lines }, ... }.
-- Repeated table lookups (stage lists, the target's own lists, and the
-- vars/n/s shadow tables) are hoisted into locals at the top of each function
-- body: the receiver tables are stable for the life of a target, so one lookup
-- per call replaces a hash lookup at every use. A list that is reassigned as a
-- whole (`self.lists["x"] = {}` from delete-all) is left inline so a hoisted
-- local cannot go stale.
hoist_stage_lists = function(lines, reserved)
  local indent = (lines[1] or ''):match('^(%s*)') or ''
  -- Mask string literals and comments that are not list-name literals, so
  -- identifier rewrites cannot touch them. Returns the masked line and a table
  -- to restore the originals.
  local function mask_strings(line)
    local saved = {}
    local out = {}
    local i, n = 1, #line
    local function mask(text)
      saved[#saved + 1] = text
      return string.char(1) .. #saved .. string.char(2)
    end
    while i <= n do
      local list_prefix = nil
      if line:sub(i, i + 18) == 'scratch.stage.lists' then
        list_prefix = 'scratch.stage.lists'
      elseif line:sub(i, i + 9) == 'self.lists' then
        list_prefix = 'self.lists'
      elseif line:sub(i, i + 10) == 'stage.lists' and
          not line:sub(i - 1, i - 1):match('[%w_]') then
        list_prefix = 'stage.lists'
      end
      if list_prefix ~= nil then
        local j = i + #list_prefix
        if line:sub(j, j) == '[' and line:sub(j + 1, j + 1) == '"' then
          local k = j + 2
          while k <= n do
            local c = line:sub(k, k)
            if c == '\\' then
              k = k + 2
            elseif c == '"' then
              break
            else
              k = k + 1
            end
          end
          if k <= n and line:sub(k + 1, k + 1) == ']' then
            out[#out + 1] = line:sub(i, k + 1)
            i = k + 2
          else
            out[#out + 1] = line:sub(i, i)
            i = i + 1
          end
        else
          out[#out + 1] = line:sub(i, i)
          i = i + 1
        end
      elseif line:sub(i, i) == '"' or line:sub(i, i) == "'" then
        local quote = line:sub(i, i)
        local j = i + 1
        while j <= n do
          local c = line:sub(j, j)
          if c == '\\' then
            j = j + 2
          elseif c == quote then
            j = j + 1
            break
          else
            j = j + 1
          end
        end
        out[#out + 1] = mask(line:sub(i, j - 1))
        i = j
      elseif line:sub(i, i + 1) == '--' then
        out[#out + 1] = mask(line:sub(i))
        break
      else
        out[#out + 1] = line:sub(i, i)
        i = i + 1
      end
    end
    return table.concat(out), saved
  end
  local function unmask_strings(line, saved)
    if #saved == 0 then return line end
    return (line:gsub(string.char(1) .. '(%d+)' .. string.char(2), function(index)
      return saved[tonumber(index)]
    end))
  end
  local counts = {}
  local assigned = {}
  local function bump(key)
    counts[key] = (counts[key] or 0) + 1
  end
  local function scan_code(text)
    for name in text:gmatch('self%.lists%["(.-)"%]') do bump('self_list:' .. name) end
    for name in text:gmatch('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('self_list:' .. name) end
    for name in text:gmatch('scratch%.stage%.lists%["(.-)"%]') do bump('stage_list:' .. name) end
    for name in text:gmatch('scratch%.stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('stage_list:' .. name) end
    for name in text:gmatch('([^%w_%.])stage%.lists%["(.-)"%]') do bump('own_list:' .. name) end
    for name in text:gmatch('^stage%.lists%["(.-)"%]') do bump('own_list:' .. name) end
    for name in text:gmatch('([^%w_%.])stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('own_list:' .. name) end
    for name in text:gmatch('^stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)') do bump('own_list:' .. name) end
    for name in text:gmatch('self%.lists%["(.-)"%]%s*=[^=]') do assigned['self_list:' .. name] = true end
    for name in text:gmatch('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)%s*=[^=]') do assigned['self_list:' .. name] = true end
    for name in text:gmatch('scratch%.stage%.lists%["(.-)"%]%s*=[^=]') do assigned['stage_list:' .. name] = true end
    for name in text:gmatch('([^%w_%.])stage%.lists%["(.-)"%]%s*=[^=]') do assigned['own_list:' .. name] = true end
    for _ in text:gmatch('self%.vars_raw') do bump('self_vars') end
    for _ in text:gmatch('self%.n[%[%.]') do bump('self_n') end
    for _ in text:gmatch('self%.s[%[%.]') do bump('self_s') end
    for _ in text:gmatch('scratch%.stage%.vars_raw') do bump('stage_vars') end
    for _ in text:gmatch('scratch%.stage%.vars[%[%.]') do bump('stage_vars') end
    for _ in text:gmatch('scratch%.stage%.n[%[%.]') do bump('stage_n') end
    for _ in text:gmatch('scratch%.stage%.s[%[%.]') do bump('stage_s') end
    for _ in text:gmatch('scratch%.stage[^%w_%.%[]') do bump('stage') end
    for _ in text:gmatch('([^%w_%.])stage%.vars_raw') do bump('own_vars') end
    for _ in text:gmatch('^stage%.vars_raw') do bump('own_vars') end
    for _ in text:gmatch('([^%w_%.])stage%.vars[%[%.]') do bump('own_vars') end
    for _ in text:gmatch('^stage%.vars[%[%.]') do bump('own_vars') end
    for _ in text:gmatch('([^%w_%.])stage%.n[%[%.]') do bump('own_n') end
    for _ in text:gmatch('^stage%.n[%[%.]') do bump('own_n') end
    for _ in text:gmatch('([^%w_%.])stage%.s[%[%.]') do bump('own_s') end
    for _ in text:gmatch('^stage%.s[%[%.]') do bump('own_s') end
  end
  local taken = {}
  if reserved then
    for name in pairs(reserved) do taken[name] = true end
  end
  for _, line in ipairs(lines) do
    local masked = mask_strings(line)
    for name in masked:gmatch('[A-Za-z_][A-Za-z0-9_]*') do taken[name] = true end
    scan_code(masked)
  end
  local function fresh(base)
    if not taken[base] then taken[base] = true; return base end
    local suffix = 2
    while taken[base .. '_' .. suffix] do suffix = suffix + 1 end
    local name = base .. '_' .. suffix
    taken[name] = true
    return name
  end
  local order = {}
  for key, count in pairs(counts) do
    if not assigned[key] then
      local threshold = (key:match('^stage_list:') or key == 'stage_vars' or key == 'stage_n' or
        key == 'stage_s' or key == 'own_vars' or key == 'own_n' or key == 'own_s') and 1 or 2
      if count >= threshold then order[#order + 1] = { key = key, count = count } end
    end
  end
  table.sort(order, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.key < b.key
  end)
  local ids = {}
  local declarations = {}
  local list_index, stage_list_index, own_list_index = 0, 0, 0
  for _, entry in ipairs(order) do
    if #declarations >= 120 then break end
    local key = entry.key
    local id, expr
    if key:match('^self_list:') then
      local name = key:sub(11)
      list_index = list_index + 1
      id = fresh('_list' .. list_index)
      expr = 'self.lists["' .. name .. '"]'
    elseif key:match('^stage_list:') then
      local name = key:sub(12)
      stage_list_index = stage_list_index + 1
      id = fresh('_stage_list' .. stage_list_index)
      expr = 'scratch.stage.lists["' .. name .. '"]'
    elseif key:match('^own_list:') then
      local name = key:sub(10)
      own_list_index = own_list_index + 1
      id = fresh('_slist' .. own_list_index)
      expr = 'stage.lists["' .. name .. '"]'
    elseif key == 'self_vars' then id, expr = fresh('_vars'), 'self.vars_raw'
    elseif key == 'self_n' then id, expr = fresh('_n'), 'self.n'
    elseif key == 'self_s' then id, expr = fresh('_s'), 'self.s'
    elseif key == 'stage_vars' then id, expr = fresh('_stage_vars'), 'scratch.stage.vars_raw'
    elseif key == 'stage_n' then id, expr = fresh('_stage_n'), 'scratch.stage.n'
    elseif key == 'stage_s' then id, expr = fresh('_stage_s'), 'scratch.stage.s'
    elseif key == 'stage' then id, expr = fresh('_stage'), 'scratch.stage'
    elseif key == 'own_vars' then id, expr = fresh('_svars'), 'stage.vars_raw'
    elseif key == 'own_n' then id, expr = fresh('_sn'), 'stage.n'
    elseif key == 'own_s' then id, expr = fresh('_ss'), 'stage.s'
    end
    if id ~= nil then
      ids[key] = id
      declarations[#declarations + 1] = indent .. 'local ' .. id .. ' = ' .. expr
    end
  end
  if #declarations == 0 then return lines end
  local function rewrite(text)
    text = text:gsub('scratch%.stage%.lists%["(.-)"%]', function(name)
      local id = ids['stage_list:' .. name]
      if id then return id end
      return 'scratch.stage.lists["' .. name .. '"]'
    end)
    text = text:gsub('scratch%.stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
      local id = ids['stage_list:' .. name]
      if id then return id end
      return 'scratch.stage.lists.' .. name
    end)
    text = text:gsub('scratch%.stage%.vars_raw', function()
      return ids['stage_vars'] or 'scratch.stage.vars_raw'
    end)
    text = text:gsub('scratch%.stage%.vars([%[%.])', function(nextc)
      local id = ids['stage_vars']
      if id then return id .. nextc end
      return 'scratch.stage.vars' .. nextc
    end)
    text = text:gsub('scratch%.stage%.n([%[%.])', function(nextc)
      local id = ids['stage_n']
      if id then return id .. nextc end
      return 'scratch.stage.n' .. nextc
    end)
    text = text:gsub('scratch%.stage%.s([%[%.])', function(nextc)
      local id = ids['stage_s']
      if id then return id .. nextc end
      return 'scratch.stage.s' .. nextc
    end)
    text = text:gsub('scratch%.stage([^%w_%.%[])', function(nextc)
      local id = ids['stage']
      if id then return id .. nextc end
      return 'scratch.stage' .. nextc
    end)
    text = text:gsub('scratch%.stage$', function()
      return ids['stage'] or 'scratch.stage'
    end)
    text = text:gsub('self%.lists%["(.-)"%]', function(name)
      local id = ids['self_list:' .. name]
      if id then return id end
      return 'self.lists["' .. name .. '"]'
    end)
    text = text:gsub('self%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
      local id = ids['self_list:' .. name]
      if id then return id end
      return 'self.lists.' .. name
    end)
    text = text:gsub('self%.vars_raw', function()
      return ids['self_vars'] or 'self.vars_raw'
    end)
    text = text:gsub('self%.n([%[%.])', function(nextc)
      local id = ids['self_n']
      if id then return id .. nextc end
      return 'self.n' .. nextc
    end)
    text = text:gsub('self%.s([%[%.])', function(nextc)
      local id = ids['self_s']
      if id then return id .. nextc end
      return 'self.s' .. nextc
    end)
    text = text:gsub('([^%w_%.])stage%.lists%["(.-)"%]', function(prefix, name)
      local id = ids['own_list:' .. name]
      if id then return prefix .. id end
      return prefix .. 'stage.lists["' .. name .. '"]'
    end)
    text = text:gsub('^stage%.lists%["(.-)"%]', function(name)
      local id = ids['own_list:' .. name]
      if id then return id end
      return 'stage.lists["' .. name .. '"]'
    end)
    text = text:gsub('([^%w_%.])stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(prefix, name)
      local id = ids['own_list:' .. name]
      if id then return prefix .. id end
      return prefix .. 'stage.lists.' .. name
    end)
    text = text:gsub('^stage%.lists%.([A-Za-z_][A-Za-z0-9_]*)', function(name)
      local id = ids['own_list:' .. name]
      if id then return id end
      return 'stage.lists.' .. name
    end)
    text = text:gsub('([^%w_%.])stage%.vars_raw', function(prefix)
      local id = ids['own_vars']
      if id then return prefix .. id end
      return prefix .. 'stage.vars_raw'
    end)
    text = text:gsub('^stage%.vars_raw', function()
      return ids['own_vars'] or 'stage.vars_raw'
    end)
    text = text:gsub('([^%w_%.])stage%.vars([%[%.])', function(prefix, nextc)
      local id = ids['own_vars']
      if id then return prefix .. id .. nextc end
      return prefix .. 'stage.vars' .. nextc
    end)
    text = text:gsub('^stage%.vars([%[%.])', function(nextc)
      local id = ids['own_vars']
      if id then return id .. nextc end
      return 'stage.vars' .. nextc
    end)
    text = text:gsub('([^%w_%.])stage%.n([%[%.])', function(prefix, nextc)
      local id = ids['own_n']
      if id then return prefix .. id .. nextc end
      return prefix .. 'stage.n' .. nextc
    end)
    text = text:gsub('^stage%.n([%[%.])', function(nextc)
      local id = ids['own_n']
      if id then return id .. nextc end
      return 'stage.n' .. nextc
    end)
    text = text:gsub('([^%w_%.])stage%.s([%[%.])', function(prefix, nextc)
      local id = ids['own_s']
      if id then return prefix .. id .. nextc end
      return prefix .. 'stage.s' .. nextc
    end)
    text = text:gsub('^stage%.s([%[%.])', function(nextc)
      local id = ids['own_s']
      if id then return id .. nextc end
      return 'stage.s' .. nextc
    end)
    return text
  end
  local out = {}
  for _, declaration in ipairs(declarations) do out[#out + 1] = declaration end
  for _, line in ipairs(lines) do
    local masked, saved = mask_strings(line)
    out[#out + 1] = unmask_strings(rewrite(masked), saved)
  end
  return out
end

-- -- list length groups and index ranges --------------------------------------
-- Lists that start at the same length and are mutated identically in every
-- basic block keep equal lengths for the life of the target, so a loop over
-- one list bounds an index into its siblings. The range pass tracks integer
-- and list-length bounds for variables and procedure parameters; the emitter
-- uses them to drop redundant bounds checks, missing-item fallbacks and index
-- floors.

emit_util.range_expr_key = function(expr)
  if type(expr) ~= 'table' then return tostring(expr) end
  local k = expr.k
  if k == 'lit' then return 'L' .. type(expr.value) .. ':' .. tostring(expr.value) end
  if k == 'hex' then return 'H' .. tostring(expr.value) end
  if k == 'var' then return 'V' .. tostring(expr.owner) .. ':' .. tostring(expr.name) end
  if k == 'list' then return 'A' .. tostring(expr.owner) .. ':' .. tostring(expr.name) end
  if k == 'param' then return 'P' .. tostring(expr.name) end
  if k == 'prop' then return 'R' .. tostring(expr.name) end
  local key = emit_util.range_expr_key
  if k == 'bin' then
    return 'B' .. tostring(expr.op) .. '(' .. key(expr.left) .. ',' .. key(expr.right) .. ')'
  end
  if k == 'un' then return 'U' .. tostring(expr.op) .. '(' .. key(expr.value) .. ')' end
  if k == 'call' or k == 'tcall' or k == 'method' then
    local parts = {}
    for _, arg in ipairs(expr.args or {}) do parts[#parts + 1] = key(arg) end
    return k .. ':' .. tostring(expr.name) .. '(' .. table.concat(parts, ',') .. ')'
  end
  if k == 'len' then return '#' .. key(expr.value) end
  if k == 'coalesce' then return 'C(' .. key(expr.left) .. ',' .. key(expr.right) .. ')' end
  if k == 'index' then return 'I(' .. key(expr.base) .. ',' .. key(expr.index) .. ')' end
  if k == 'bool' then return 'Q(' .. key(expr.value) .. ')' end
  if k == 'listr' then return 'X(' .. key(expr.list) .. ',' .. key(expr.idx) .. ')' end
  return tostring(k)
end

emit_util.analyze_list_groups = function(target)
  local range_expr_key = emit_util.range_expr_key
  local RANGE_LIST_CALLS = {
    list_item = true, list_set = true, list_replace = true, list_index_of = true,
    list_length = true, list_contains = true, list_contents = true,
    list_add = true, list_insert = true, list_delete = true, list_remove = true,
    list_delete_all = true, insert = true, remove = true,
  }
  local lists = target.lists or {}
  local init_len, local_keys = {}, {}
  for _, entry in ipairs(lists) do
    local name = entry.lua_name or entry.name
    local key = 'local\0' .. name
    init_len[key] = #(entry.items or {})
    local_keys[#local_keys + 1] = key
  end
  local blocks, unknown, proc_mut, proc_calls = {}, {}, {}, {}
  local function mark_unknown(key)
    if key then unknown[key] = true
    else for _, k in ipairs(local_keys) do unknown[k] = true end end
  end
  local function list_key_of(node)
    if type(node) == 'table' and node.k == 'list' then return node.owner .. '\0' .. node.name end
    return nil
  end
  local function mutation_sig(stmt)
    local k, name, args = stmt.k, stmt.name, stmt.args or {}
    if k == 'tcall' then
      if name == 'insert' then return 'grow:append', list_key_of(args[1]) end
      if name == 'remove' then
        return 'shrink:' .. (args[2] and range_expr_key(args[2]) or 'last'), list_key_of(args[1])
      end
      if name == 'list_delete_all' then return 'clear', list_key_of(args[1]) end
      return nil
    end
    if k == 'call' then
      if name == 'list_add' then return 'grow:append', list_key_of(args[1]) end
      if name == 'list_insert' then
        local idx = args[2]
        if idx and idx.k == 'lit' and idx.value == 'last' then return 'grow:append', list_key_of(args[1]) end
        return 'grow:' .. (idx and range_expr_key(idx) or '?'), list_key_of(args[1])
      end
      if name == 'list_delete' or name == 'list_remove' then
        return 'shrink:' .. (args[2] and range_expr_key(args[2]) or '?'), list_key_of(args[1])
      end
      if name == 'list_delete_all' then return 'clear', list_key_of(args[1]) end
    end
    return nil
  end
  local walk_body
  walk_body = function(body, proc_key)
    local block = { seq = {} }
    blocks[#blocks + 1] = block
    for _, stmt in ipairs(body or {}) do
      if type(stmt) == 'table' then
        local sig, lkey = mutation_sig(stmt)
        if sig then
          if lkey then
            local seq = block.seq[lkey]
            if not seq then seq = {}; block.seq[lkey] = seq end
            seq[#seq + 1] = sig
            local pm = proc_mut[proc_key]
            if pm then pm.lists[lkey] = true end
          else
            mark_unknown(nil)
            local pm = proc_mut[proc_key]
            if pm then pm.unknown = true end
          end
        end
        if (stmt.k == 'call' or stmt.k == 'tcall' or stmt.k == 'method') and not RANGE_LIST_CALLS[stmt.name] then
          for _, arg in ipairs(stmt.args or {}) do
            if type(arg) == 'table' and arg.k == 'list' then
              mark_unknown(list_key_of(arg))
              local pm = proc_mut[proc_key]
              if pm then pm.unknown = true end
            end
          end
        end
        if stmt.k == 'callproc' and proc_calls[proc_key] then
          local pc = proc_calls[proc_key]
          pc[#pc + 1] = stmt.key
        end
        if stmt.k == 'if' then
          walk_body(stmt.body, proc_key)
          walk_body(stmt.orelse, proc_key)
        elseif stmt.k == 'repeat' or stmt.k == 'forever' or stmt.k == 'repeat_until' or
            stmt.k == 'while' or stmt.k == 'foreach' then
          walk_body(stmt.body, proc_key)
        end
      end
    end
  end
  for _, proc in ipairs(target.parser.procedures or {}) do
    proc_mut[proc.key] = { lists = {}, unknown = false }
    proc_calls[proc.key] = {}
    walk_body(proc.body, proc.key)
  end
  for _, script in ipairs(target.parser.scripts or {}) do walk_body(script.body, nil) end
  local changed = true
  while changed do
    changed = false
    for key, calls in pairs(proc_calls) do
      local pm = proc_mut[key]
      for _, callee in ipairs(calls) do
        local cm = proc_mut[callee]
        if cm then
          if cm.unknown and not pm.unknown then pm.unknown = true; changed = true end
          for lkey in pairs(cm.lists) do
            if not pm.lists[lkey] then pm.lists[lkey] = true; changed = true end
          end
        elseif not pm.unknown then
          pm.unknown = true; changed = true
        end
      end
    end
  end
  local mutated, can_shrink = {}, {}
  for _, block in ipairs(blocks) do
    for lkey, seq in pairs(block.seq) do
      mutated[lkey] = true
      for _, sig in ipairs(seq) do
        if string.sub(sig, 1, 6) == 'shrink' or sig == 'clear' then can_shrink[lkey] = true end
      end
    end
  end
  for _, key in ipairs(local_keys) do
    if unknown[key] then mutated[key] = true; can_shrink[key] = true end
  end
  local sigs = {}
  for _, key in ipairs(local_keys) do
    if not unknown[key] then
      local parts = { tostring(init_len[key]) }
      for bi, block in ipairs(blocks) do
        local seq = block.seq[key]
        if seq then parts[#parts + 1] = bi .. '=' .. table.concat(seq, '|') end
      end
      sigs[key] = table.concat(parts, ';')
    end
  end
  local by_sig, group_of = {}, {}
  for _, key in ipairs(local_keys) do
    local sig = sigs[key]
    if sig then
      local group = by_sig[sig]
      if not group then group = {}; by_sig[sig] = group end
      group[#group + 1] = key
    end
  end
  for _, group in pairs(by_sig) do
    if #group >= 2 then
      for _, key in ipairs(group) do group_of[key] = group end
    end
  end
  return group_of, proc_mut, local_keys, init_len, can_shrink, mutated
end

emit_util.analyze_ranges = function(target, group_of, proc_mut, local_keys, init_len, can_shrink, mutated)
  local range_expr_key = emit_util.range_expr_key
  emit_util.active_list_groups = group_of
  local function copy_fact(f)
    if f == nil then return nil end
    local out = { lo = f.lo, hi = f.hi, int = f.int }
    if f.hi_list then
      out.hi_list = { key = f.hi_list.key, offset = f.hi_list.offset, epoch = f.hi_list.epoch }
    end
    return out
  end
  local function copy_state(s)
    local out = { vars = {}, epochs = {}, len_min = {}, len_exact = {}, params = {}, exprs = {} }
    for k, f in pairs(s.vars) do out.vars[k] = copy_fact(f) end
    for k, v in pairs(s.epochs) do out.epochs[k] = v end
    for k, v in pairs(s.len_min) do out.len_min[k] = v end
    for k, v in pairs(s.len_exact) do out.len_exact[k] = v end
    for k, f in pairs(s.params) do out.params[k] = copy_fact(f) end
    for k, e in pairs(s.exprs) do out.exprs[k] = e end
    return out
  end
  local function join_fact(a, b)
    if a == nil or b == nil then return nil end
    local out = { int = a.int and b.int }
    if a.lo and b.lo then out.lo = math.min(a.lo, b.lo) end
    if a.hi and b.hi then out.hi = math.max(a.hi, b.hi) end
    if a.hi_list and b.hi_list then
      local ka, kb = a.hi_list.key, b.hi_list.key
      local same = ka == kb or (group_of[ka] ~= nil and group_of[ka] == group_of[kb])
      if same and a.hi_list.epoch == b.hi_list.epoch then
        out.hi_list = { key = ka, offset = math.max(a.hi_list.offset, b.hi_list.offset), epoch = a.hi_list.epoch }
      end
    end
    return out
  end
  local function join_state(a, b)
    local out = { vars = {}, epochs = {}, len_min = {}, len_exact = {}, params = {}, exprs = {} }
    for k, fa in pairs(a.vars) do
      local fb = b.vars[k]
      if fb then
        local f = join_fact(fa, fb)
        if f then out.vars[k] = f end
      end
    end
    for k, va in pairs(a.epochs) do out.epochs[k] = math.max(va, b.epochs[k] or 0) end
    for k, vb in pairs(b.epochs) do if out.epochs[k] == nil then out.epochs[k] = vb end end
    for k, va in pairs(a.len_min) do out.len_min[k] = math.min(va, b.len_min[k] or 0) end
    for k, va in pairs(a.len_exact) do
      if b.len_exact[k] == va then out.len_exact[k] = va end
    end
    for k, fa in pairs(a.params) do
      local fb = b.params[k]
      if fb then
        local f = join_fact(fa, fb)
        if f then out.params[k] = f end
      end
    end
    for k, ea in pairs(a.exprs) do
      local eb = b.exprs[k]
      if eb and range_expr_key(ea) == range_expr_key(eb) then out.exprs[k] = ea end
    end
    return out
  end
  local function bump_list(state, key)
    local group = group_of[key]
    if group then
      for _, k in ipairs(group) do state.epochs[k] = (state.epochs[k] or 0) + 1 end
    else
      state.epochs[key] = (state.epochs[key] or 0) + 1
    end
  end
  local function bump_all(state)
    for _, k in ipairs(local_keys) do state.epochs[k] = (state.epochs[k] or 0) + 1 end
  end
  local function set_len_min(state, key, value)
    local group = group_of[key]
    if group then
      for _, k in ipairs(group) do state.len_min[k] = value end
    else
      state.len_min[key] = value
    end
  end
  local function grow_len_min(state, key)
    local group = group_of[key]
    if group then
      for _, k in ipairs(group) do
        local m = state.len_min[k] or 0
        state.len_min[k] = math.min(200000, m + 1)
      end
    else
      state.len_min[key] = math.min(200000, (state.len_min[key] or 0) + 1)
    end
  end
  local function list_key(node)
    if type(node) == 'table' and node.k == 'list' then return node.owner .. '\0' .. node.name end
    return nil
  end
  local function fact_num(v)
    if type(v) ~= 'number' or v ~= v or v == math.huge or v == -math.huge then return nil end
    return { lo = v, hi = v, int = (v == math.floor(v)) }
  end
  local function expr_int(expr, state)
    if type(expr) ~= 'table' then return false end
    local k = expr.k
    if k == 'lit' then
      if type(expr.value) == 'number' then
        return expr.value == math.floor(expr.value) and expr.value ~= math.huge and expr.value ~= -math.huge
      end
      if type(expr.value) == 'string' then
        local n = js_number(expr.value)
        return n ~= nil and n == math.floor(n) and n ~= math.huge and n ~= -math.huge
      end
      return false
    end
    if k == 'hex' or k == 'len' then return true end
    if k == 'var' then
      local f = state.vars[expr.owner .. '\0' .. expr.name]
      return f ~= nil and f.int == true
    end
    if k == 'param' then
      local f = state.params[expr.name]
      return f ~= nil and f.int == true
    end
    if k == 'bin' then
      if expr.op == '+' or expr.op == '-' or expr.op == '*' then
        return expr_int(expr.left, state) and expr_int(expr.right, state)
      end
      return false
    end
    if k == 'call' then
      local name = expr.name
      if name == 'round' or name == 'length' or name == 'list_length' or name == 'list_index_of' then
        return true
      end
      if name == 'mathop' and #(expr.args or {}) == 2 and expr.args[1].k == 'lit' and
          type(expr.args[1].value) == 'string' then
        local op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
        if op == 'floor' or op == 'ceiling' then return true end
        if op == 'abs' then return expr_int(expr.args[2], state) end
      end
      return false
    end
    return false
  end
  local function expr_fact(expr, state)
    if type(expr) ~= 'table' then return nil end
    local k = expr.k
    local int = expr_int(expr, state)
    if k == 'lit' then
      if type(expr.value) == 'number' then
        local f = fact_num(expr.value)
        if f then f.int = int end
        return f
      end
      if type(expr.value) == 'string' then
        local n = js_number(expr.value)
        if n ~= nil then
          local f = fact_num(n)
          if f then f.int = int end
          return f
        end
      end
      return nil
    end
    if k == 'hex' then
      local f = fact_num(expr.value)
      if f then f.int = true end
      return f
    end
    if k == 'var' then
      local f = state.vars[expr.owner .. '\0' .. expr.name]
      if f then
        local out = copy_fact(f)
        out.int = int
        return out
      end
      return nil
    end
    if k == 'param' then
      local f = state.params[expr.name]
      if f then
        local out = copy_fact(f)
        out.int = int
        return out
      end
      return nil
    end
    if k == 'len' then
      local lkey = list_key(expr.value)
      if lkey then
        local exact = state.len_exact[lkey]
        if exact ~= nil then return { lo = exact, hi = exact, int = true } end
        return { lo = state.len_min[lkey] or 0,
                 hi_list = { key = lkey, offset = 0, epoch = state.epochs[lkey] or 0 }, int = true }
      end
      return { lo = 0, int = true }
    end
    if k == 'bin' then
      local op = expr.op
      if op == '+' or op == '-' or op == '*' then
        local a = expr_fact(expr.left, state)
        local b = expr_fact(expr.right, state)
        local out = { int = int }
        if a and b then
          if op == '+' then
            if a.lo and b.lo then out.lo = a.lo + b.lo end
            if a.hi and b.hi then out.hi = a.hi + b.hi end
            if a.hi_list and b.hi then
              out.hi_list = { key = a.hi_list.key, offset = a.hi_list.offset + b.hi, epoch = a.hi_list.epoch }
            elseif b.hi_list and a.hi then
              out.hi_list = { key = b.hi_list.key, offset = b.hi_list.offset + a.hi, epoch = b.hi_list.epoch }
            end
          elseif op == '-' then
            if a.lo and b.hi then out.lo = a.lo - b.hi end
            if a.hi and b.lo then out.hi = a.hi - b.lo end
            if a.hi_list and b.lo then
              out.hi_list = { key = a.hi_list.key, offset = a.hi_list.offset - b.lo, epoch = a.hi_list.epoch }
            end
          else
            local function scale(c, f)
              if c == 0 then return { lo = 0, hi = 0, int = true } end
              local r = { int = int }
              if c > 0 then
                if f.lo then r.lo = f.lo * c end
                if f.hi then r.hi = f.hi * c end
                if f.hi_list and c == 1 then r.hi_list = copy_fact(f).hi_list end
              else
                if f.hi then r.lo = f.hi * c end
                if f.lo then r.hi = f.lo * c end
              end
              return r
            end
            if a.lo and a.hi and a.lo == a.hi then return scale(a.lo, b) end
            if b.lo and b.hi and b.lo == b.hi then return scale(b.lo, a) end
          end
        end
        if out.lo or out.hi or out.hi_list then return out end
        return nil
      end
      return nil
    end
    if k == 'call' then
      local name = expr.name
      local args = expr.args or {}
      if name == 'round' and #args == 1 then
        local a = expr_fact(args[1], state)
        local out = { int = true }
        if a then
          if a.lo then out.lo = math.floor(a.lo + 0.5) end
          if a.hi then out.hi = math.floor(a.hi + 0.5) end
          if a.hi_list then
            out.hi_list = { key = a.hi_list.key, offset = math.floor(a.hi_list.offset + 0.5),
                            epoch = a.hi_list.epoch }
          end
        end
        return out
      end
      if name == 'mathop' and #args == 2 and args[1].k == 'lit' and type(args[1].value) == 'string' then
        local op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or '')
        if op == 'floor' or op == 'ceiling' then
          local a = expr_fact(args[2], state)
          local out = { int = true }
          if a then
            if a.lo then out.lo = (op == 'floor') and math.floor(a.lo) or math.ceil(a.lo) end
            if a.hi then out.hi = (op == 'floor') and math.floor(a.hi) or math.ceil(a.hi) end
            if a.hi_list then
              local offset = (op == 'floor') and math.floor(a.hi_list.offset) or math.ceil(a.hi_list.offset)
              out.hi_list = { key = a.hi_list.key, offset = offset, epoch = a.hi_list.epoch }
            end
          end
          return out
        end
        if op == 'abs' then
          local a = expr_fact(args[2], state)
          local out = { int = int }
          if a then
            if a.lo and a.lo >= 0 then
              out.lo = a.lo; out.hi = a.hi; out.hi_list = a.hi_list
            elseif a.hi and a.hi <= 0 then
              out.lo = a.hi and -a.hi; out.hi = a.lo and -a.lo
            else
              out.lo = 0
            end
          end
          return out
        end
        return nil
      end
      if name == 'list_length' or name == 'length' then
        local lkey = name == 'list_length' and list_key(args[1]) or nil
        if lkey then
          local exact = state.len_exact[lkey]
          if exact ~= nil then return { lo = exact, hi = exact, int = true } end
          return { lo = state.len_min[lkey] or 0,
                   hi_list = { key = lkey, offset = 0, epoch = state.epochs[lkey] or 0 }, int = true }
        end
        return { lo = 0, int = true }
      end
      if name == 'list_index_of' then
        local lkey = list_key(args[1])
        if lkey then
          return { lo = 0, hi_list = { key = lkey, offset = 0, epoch = state.epochs[lkey] or 0 }, int = true }
        end
        return { lo = 0, int = true }
      end
      return nil
    end
    return nil
  end
  emit_util.range_expr_fact = expr_fact
  emit_util.range_expr_int = expr_int

  local function refine_cond(cond, state)
    if type(cond) ~= 'table' then return copy_state(state), copy_state(state) end
    local k = cond.k
    if k == 'bool' then return refine_cond(cond.value, state) end
    if k == 'un' and cond.op == 'not' then
      local t, e = refine_cond(cond.value, state)
      return e, t
    end
    if k == 'bin' and cond.op == 'and' then
      local t1, e1 = refine_cond(cond.left, state)
      local t2 = refine_cond(cond.right, t1)
      local _, e2 = refine_cond(cond.right, copy_state(state))
      return t2, join_state(e1, e2)
    end
    if k == 'bin' and cond.op == 'or' then
      local t1, e1 = refine_cond(cond.left, state)
      local _, t2 = refine_cond(cond.right, copy_state(state))
      local _, e2 = refine_cond(cond.right, e1)
      return join_state(t1, t2), e2
    end
    local op, left, right
    if k == 'bin' and (cond.op == '>' or cond.op == '<' or cond.op == '==' or
        cond.op == '~=' or cond.op == '<=' or cond.op == '>=') then
      op, left, right = cond.op, cond.left, cond.right
    elseif k == 'call' and #(cond.args or {}) == 2 then
      local map = { gt = '>', lt = '<', eq = '==', not_eq = '~=', le = '<=', ge = '>=' }
      op = map[cond.name]
      if op then left, right = cond.args[1], cond.args[2] end
    end
    if not op then return copy_state(state), copy_state(state) end
    local then_state = copy_state(state)
    local else_state = copy_state(state)
    local function flip(o)
      if o == '>' then return '<' elseif o == '<' then return '>' end
      if o == '>=' then return '<=' elseif o == '<=' then return '>=' end
      return o
    end
    local function negate(o)
      if o == '>' then return '<=' elseif o == '>=' then return '<' end
      if o == '<' then return '>=' elseif o == '<=' then return '>' end
      if o == '==' then return '~=' elseif o == '~=' then return '==' end
      return o
    end
    local function apply(target_state, var_expr, cmp_op, bound_expr)
      if type(var_expr) ~= 'table' or var_expr.k ~= 'var' then return end
      local key = var_expr.owner .. '\0' .. var_expr.name
      local fact = target_state.vars[key]
      if fact == nil then fact = { int = false }; target_state.vars[key] = fact end
      local is_int = fact.int == true
      local bound_num = constant_number(bound_expr)
      local bound_list = nil
      if type(bound_expr) == 'table' and bound_expr.k == 'len' and bound_expr.value.k == 'list' then
        bound_list = bound_expr.value.owner .. '\0' .. bound_expr.value.name
      end
      local function set_lo(v)
        if fact.lo == nil or v > fact.lo then fact.lo = v end
      end
      local function set_hi(v)
        if fact.hi == nil or v < fact.hi then fact.hi = v end
      end
      local function set_hi_list(offset)
        local epoch = target_state.epochs[bound_list] or 0
        local existing = fact.hi_list
        if existing == nil or existing.epoch ~= epoch or existing.key ~= bound_list then
          fact.hi_list = { key = bound_list, offset = offset, epoch = epoch }
        elseif offset < existing.offset then
          existing.offset = offset
        end
      end
      if bound_num ~= nil then
        if cmp_op == '>' then
          if is_int then set_lo(math.floor(bound_num) + 1) end
        elseif cmp_op == '>=' then
          set_lo(is_int and math.ceil(bound_num) or bound_num)
        elseif cmp_op == '<' then
          if is_int then set_hi(math.ceil(bound_num) - 1) end
        elseif cmp_op == '<=' then
          set_hi(is_int and math.floor(bound_num) or bound_num)
        elseif cmp_op == '==' then
          if is_int then set_lo(math.ceil(bound_num)); set_hi(math.floor(bound_num)) end
        end
      elseif bound_list ~= nil then
        if cmp_op == '<=' then
          set_hi_list(0)
        elseif cmp_op == '<' and is_int then
          set_hi_list(-1)
        end
      end
    end
    apply(then_state, left, op, right)
    apply(then_state, right, flip(op), left)
    apply(else_state, left, negate(op), right)
    apply(else_state, right, flip(negate(op)), left)
    return then_state, else_state
  end

  local SAFE_CALLS = {
    num = true, gt = true, lt = true, eq = true, not_eq = true, le = true, ge = true,
    join = true, contains = true, list_item = true, list_set = true, list_replace = true,
    list_index_of = true, list_length = true, list_contains = true, list_contents = true,
    length = true, letter_of = true, random = true, sin = true, cos = true, tan = true,
    asin = true, acos = true, atan = true, abs = true, floor = true, ceiling = true,
    sqrt = true, ln = true, log = true, mathop = true, round = true, key_pressed = true,
    mouse_down = true, mouse_x = true, mouse_y = true, timer = true, loudness = true,
    current = true, days_since_2000 = true, answer = true, username = true,
    distance_to = true, touching = true, touching_color = true, color_touching_color = true,
    bool = true, and_ = true, or_ = true, not_ = true, add = true, sub = true, mul = true,
    div = true, mod = true, reset_timer = true, pen_clear = true, pen_down = true,
    pen_up = true, set_pen_color = true, set_pen_size = true, change_pen_size = true,
    set_pen_color_param = true, change_pen_color_param = true, set_pen_shade = true,
    change_pen_shade = true, set_pen_hue = true, change_pen_hue = true, stamp = true,
    show = true, hide = true, say = true, think = true, switch_costume = true,
    next_costume = true, switch_backdrop = true, next_backdrop = true, set_size = true,
    change_size = true, set_effect = true, change_effect = true, clear_graphic_effects = true,
    go_to_front_back = true, go_forward_backward = true, play_sound = true,
    stop_all_sounds = true, set_volume = true, change_volume = true, set_sound_effect = true,
    clear_sound_effects = true, set_rotation_style = true, point_in_direction = true,
    point_towards = true, move = true, turn_right = true, turn_left = true,
    bounce_on_edge = true, glide_to = true, glide_to_xy = true, set_x = true, set_y = true,
    change_x = true, change_y = true, goto_xy = true, goto_ = true,
  }
  local THREAD_CALLS = {
    broadcast = true, broadcast_and_wait = true, wait = true, wait_until = true,
    yield = true, create_clone = true, delete_clone = true, stop_other_scripts = true,
    stop_all = true, stop_this_script = true, ask_and_wait = true,
  }
  local call_sites = {}
  local function record_call(callee_key, args, state)
    local sites = call_sites[callee_key]
    if not sites then sites = {}; call_sites[callee_key] = sites end
    for i, arg in ipairs(args or {}) do
      local list = sites[i]
      if not list then list = {}; sites[i] = list end
      local fact = expr_fact(arg, state)
      if fact and fact.hi_list then
        fact = copy_fact(fact)
        fact.hi_list.epoch = 0
      end
      list[#list + 1] = fact
    end
  end
  local function invalidate_writes(state, writes)
    if writes == nil or writes.all then
      state.vars = {}
      state.exprs = {}
    else
      for name in pairs(writes.locals or {}) do
        state.vars['local\0' .. name] = nil
        state.exprs['local\0' .. name] = nil
      end
      for name in pairs(writes.globals or {}) do
        state.vars['global\0' .. name] = nil
        state.exprs['global\0' .. name] = nil
      end
    end
  end
  local function invalidate_mutations(state, mut)
    if mut == nil or mut.unknown then
      bump_all(state)
      for _, k in ipairs(local_keys) do state.len_min[k] = 0; state.len_exact[k] = nil end
    else
      for lkey in pairs(mut.lists or {}) do
        bump_list(state, lkey)
        set_len_min(state, lkey, 0)
        local group = group_of[lkey]
        if group then
          for _, k in ipairs(group) do state.len_exact[k] = nil end
        else
          state.len_exact[lkey] = nil
        end
      end
    end
  end
  local function refine_index_state(state, idx, owner, name)
    local out = copy_state(state)
    local lkey = owner .. '\0' .. name
    local epoch = out.epochs[lkey] or 0
    local function apply(fact)
      if fact == nil then fact = { int = false } end
      if fact.lo == nil or fact.lo < 1 then fact.lo = 1 end
      if fact.hi_list == nil or fact.hi_list.epoch ~= epoch or fact.hi_list.key ~= lkey then
        fact.hi_list = { key = lkey, offset = 0, epoch = epoch }
      elseif fact.hi_list.offset > 0 then
        fact.hi_list.offset = 0
      end
      return fact
    end
    if type(idx) == 'table' and idx.k == 'var' then
      local key = idx.owner .. '\0' .. idx.name
      out.vars[key] = apply(out.vars[key])
    elseif type(idx) == 'table' and idx.k == 'param' then
      out.params[idx.name] = apply(out.params[idx.name])
    elseif type(idx) == 'table' and idx.k == 'lit' then
      local k = emit_util.integer_literal(idx)
      if k ~= nil and k >= 1 then
        local group = group_of[lkey]
        if group then
          for _, gk in ipairs(group) do
            out.len_min[gk] = math.max(out.len_min[gk] or 0, k)
          end
        else
          out.len_min[lkey] = math.max(out.len_min[lkey] or 0, k)
        end
      end
    end
    return out
  end

  local analyze_body, analyze_stmt
  local function loop_counter_upper(init_expr, init_fact, count_expr, state)
    local hi, hi_list
    local count_fact = expr_fact(count_expr, state)
    local count_hi = count_fact and count_fact.hi
    local count_hi_list = count_fact and count_fact.hi_list
    local init_hi = init_fact.hi
    local init_hi_list = init_fact.hi_list
    if init_hi and count_hi then hi = init_hi + count_hi - 1 end
    if init_hi_list and count_hi then
      hi_list = { key = init_hi_list.key, offset = init_hi_list.offset + count_hi - 1, epoch = init_hi_list.epoch }
    elseif count_hi_list and init_hi then
      hi_list = { key = count_hi_list.key, offset = count_hi_list.offset + init_hi - 1, epoch = count_hi_list.epoch }
    end
    local function var_plus(e)
      if type(e) ~= 'table' then return nil end
      if e.k == 'var' then return e.owner .. '\0' .. e.name, 0 end
      if e.k == 'bin' and (e.op == '+' or e.op == '-') then
        if type(e.left) == 'table' and e.left.k == 'var' then
          local c = constant_number(e.right)
          if c ~= nil then return e.left.owner .. '\0' .. e.left.name, (e.op == '+' and c or -c) end
        elseif e.op == '+' and type(e.right) == 'table' and e.right.k == 'var' then
          local c = constant_number(e.left)
          if c ~= nil then return e.right.owner .. '\0' .. e.right.name, c end
        end
      end
      return nil
    end
    local function len_minus(e)
      if type(e) ~= 'table' then return nil end
      local function len_of(x)
        if type(x) == 'table' and x.k == 'len' and type(x.value) == 'table' and x.value.k == 'list' then
          return x.value.owner .. '\0' .. x.value.name
        end
        return nil
      end
      if e.k == 'len' then
        local lk = len_of(e)
        if lk then return lk, nil, 0 end
        return nil
      end
      if e.k ~= 'bin' then return nil end
      if e.op == '-' then
        local lk = len_of(e.left)
        if lk then
          local vk, k2 = var_plus(e.right)
          if vk then return lk, vk, -k2 end
          local c = constant_number(e.right)
          if c ~= nil then return lk, nil, -c end
        end
      elseif e.op == '+' then
        local lk = len_of(e.left)
        if lk then
          local c = constant_number(e.right)
          if c ~= nil then return lk, nil, c end
        end
        local lk2 = len_of(e.right)
        if lk2 then
          local c = constant_number(e.left)
          if c ~= nil then return lk2, nil, c end
        end
      end
      return nil
    end
    local lk, vk, k2 = len_minus(count_expr)
    if lk then
      local epoch = state.epochs[lk] or 0
      local init_vk, init_k = var_plus(init_expr)
      if init_vk and vk and init_vk == vk then
        hi_list = { key = lk, offset = init_k + k2 - 1, epoch = epoch }
      elseif vk == nil and init_fact.lo and init_fact.lo == init_fact.hi then
        hi_list = { key = lk, offset = init_fact.lo + k2 - 1, epoch = epoch }
      elseif vk ~= nil and init_fact.lo and init_fact.lo == init_fact.hi then
        local xf = state.vars[vk]
        if xf and xf.lo then
          hi_list = { key = lk, offset = init_fact.lo - xf.lo + k2 - 1, epoch = epoch }
        end
      elseif init_vk and vk == nil then
        local xf = state.vars[init_vk]
        if xf and xf.hi then
          hi_list = { key = lk, offset = xf.hi + init_k + k2 - 1, epoch = epoch }
        end
      end
    end
    return hi, hi_list
  end

  local function fact_equal(a, b)
    if a == nil or b == nil then return a == b end
    if a.lo ~= b.lo or a.hi ~= b.hi or a.int ~= b.int then return false end
    local ha, hb = a.hi_list, b.hi_list
    if (ha == nil) ~= (hb == nil) then return false end
    if ha then
      if ha.key ~= hb.key or ha.offset ~= hb.offset or ha.epoch ~= hb.epoch then return false end
    end
    return true
  end

  local function state_equal(a, b)
    for k, f in pairs(a.vars) do if not fact_equal(f, b.vars[k]) then return false end end
    for k in pairs(b.vars) do if a.vars[k] == nil then return false end end
    for k, f in pairs(a.params) do if not fact_equal(f, b.params[k]) then return false end end
    for k in pairs(b.params) do if a.params[k] == nil then return false end end
    for k, v in pairs(a.len_min) do if b.len_min[k] ~= v then return false end end
    for k in pairs(b.len_min) do if a.len_min[k] == nil then return false end end
    for k, v in pairs(a.len_exact) do if b.len_exact[k] ~= v then return false end end
    for k in pairs(b.len_exact) do if a.len_exact[k] == nil then return false end end
    for k, v in pairs(a.epochs) do if b.epochs[k] ~= v then return false end end
    for k in pairs(b.epochs) do if a.epochs[k] == nil then return false end end
    for k, e in pairs(a.exprs) do
      local eb = b.exprs[k]
      if eb == nil or range_expr_key(e) ~= range_expr_key(eb) then return false end
    end
    for k in pairs(b.exprs) do if a.exprs[k] == nil then return false end end
    return true
  end

  local function body_mutations(body)
    local mut = { lists = {}, unknown = false }
    local function add_list(node)
      local lkey = list_key(node)
      if lkey then mut.lists[lkey] = true else mut.unknown = true end
    end
    local walk
    local function walk_body(list)
      for _, stmt in ipairs(list or {}) do walk(stmt) end
    end
    walk = function(node)
      if type(node) ~= 'table' then return end
      local k = node.k
      if k == 'call' or k == 'tcall' or k == 'method' then
        local name = node.name
        local args = node.args or {}
        if name == 'list_add' or name == 'list_insert' or name == 'list_delete' or
            name == 'list_remove' or name == 'list_delete_all' or
            (k == 'tcall' and (name == 'insert' or name == 'remove')) then
          add_list(args[1])
        elseif not SAFE_CALLS[name] then
          mut.unknown = true
        end
      elseif k == 'callproc' then
        local pm = proc_mut[node.key]
        if pm == nil or pm.unknown then
          mut.unknown = true
        else
          for lkey in pairs(pm.lists or {}) do mut.lists[lkey] = true end
        end
      end
      if k == 'if' then
        walk_body(node.body)
        walk_body(node.orelse)
      elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or k == 'foreach' then
        walk_body(node.body)
      end
    end
    walk_body(body)
    return mut
  end

  local function loop_fixpoint(state, body, cond, mode, setup)
    local mut = body_mutations(body)
    local entry = copy_state(state)
    local max_epochs = {}
    local converged = false
    local function note_epochs(st)
      if mut.unknown then
        for _, k in ipairs(local_keys) do
          local e = st.epochs[k] or 0
          if e > (max_epochs[k] or 0) then max_epochs[k] = e end
        end
      else
        for k in pairs(mut.lists) do
          local e = st.epochs[k] or 0
          if e > (max_epochs[k] or 0) then max_epochs[k] = e end
        end
      end
    end
    local function normalize_epochs(st)
      if mut.unknown then
        for _, k in ipairs(local_keys) do st.epochs[k] = entry.epochs[k] or state.epochs[k] end
      else
        for k in pairs(mut.lists) do st.epochs[k] = entry.epochs[k] or state.epochs[k] end
      end
    end
    for _ = 1, 8 do
      local body_in = copy_state(entry)
      if setup then setup(body_in) end
      if mode == 'while' then
        body_in = refine_cond(cond, body_in)
      elseif mode == 'repeat_until' then
        local _, else_state = refine_cond(cond, body_in)
        body_in = else_state
      end
      local body_out = analyze_body(body, body_in)
      note_epochs(body_out)
      local next_entry = join_state(state, body_out)
      normalize_epochs(next_entry)
      if state_equal(next_entry, entry) then
        converged = true
        entry = next_entry
        break
      end
      entry = next_entry
    end
    if not converged then
      entry.vars = {}
      entry.params = {}
      entry.exprs = {}
    end
    local function bump(k)
      local e = entry.epochs[k] or state.epochs[k] or 0
      local m = max_epochs[k] or e
      if m < e then m = e end
      entry.epochs[k] = m + 1
      entry.len_exact[k] = nil
    end
    if mut.unknown then
      for _, k in ipairs(local_keys) do bump(k) end
    else
      for k in pairs(mut.lists) do bump(k) end
    end
    return entry
  end

  local function index_within(state, lkey, idx, slack)
    local fact = expr_fact(idx, state)
    if not fact then return false end
    if fact.lo == nil or fact.lo < 1 then return false end
    local hl = fact.hi_list
    if hl and hl.offset <= slack and hl.epoch == (state.epochs[hl.key] or 0) then
      if hl.key == lkey or (group_of[hl.key] ~= nil and group_of[hl.key] == group_of[lkey]) then
        return true
      end
    end
    if fact.hi ~= nil then
      local exact = state.len_exact[lkey]
      if exact ~= nil and fact.hi <= exact + slack then return true end
      local minlen = state.len_min[lkey]
      if minlen ~= nil and fact.hi <= minlen + slack then return true end
    end
    return false
  end

  analyze_stmt = function(stmt, state)
    stmt._range = state
    local k = stmt.k
    if k == 'call' and stmt.name == 'list_set' and #(stmt.args or {}) >= 3 then
      local list_node, idx = stmt.args[1], stmt.args[2]
      if type(list_node) == 'table' and list_node.k == 'list' then
        stmt._range_checked = refine_index_state(state, idx, list_node.owner, list_node.name)
      end
    end
    if k == 'setvar' then
      local key = stmt.owner .. '\0' .. stmt.name
      local value = stmt.value
      local fact = expr_fact(value, state)
      if type(value) == 'table' and value.k == 'bin' and (value.op == '+' or value.op == '-') then
        local function is_self(e)
          return type(e) == 'table' and e.k == 'var' and e.owner == stmt.owner and e.name == stmt.name
        end
        local other, sign
        if is_self(value.left) then other = value.right; sign = value.op == '+' and 1 or -1
        elseif is_self(value.right) and value.op == '+' then other = value.left; sign = 1 end
        if other then
          local c = constant_number(other)
          if c ~= nil then
            local old = state.vars[key]
            if old then
              local nf = copy_fact(old)
              local d = c * sign
              if nf.lo then nf.lo = nf.lo + d end
              if nf.hi then nf.hi = nf.hi + d end
              if nf.hi_list then nf.hi_list.offset = nf.hi_list.offset + d end
              if d ~= math.floor(d) then nf.int = false end
              fact = nf
            end
          end
        end
      end
      if fact then state.vars[key] = fact else state.vars[key] = nil end
      state.exprs[key] = value
      return copy_state(state)
    elseif k == 'changevar' then
      local key = stmt.owner .. '\0' .. stmt.name
      local c = constant_number(stmt.value)
      local old = state.vars[key]
      if c ~= nil and old then
        local nf = copy_fact(old)
        if nf.lo then nf.lo = nf.lo + c end
        if nf.hi then nf.hi = nf.hi + c end
        if nf.hi_list then nf.hi_list.offset = nf.hi_list.offset + c end
        if c ~= math.floor(c) then nf.int = false end
        state.vars[key] = nf
      else
        state.vars[key] = nil
      end
      state.exprs[key] = nil
      return copy_state(state)
    elseif k == 'if' then
      local then_state, else_state = refine_cond(stmt.cond, state)
      local then_out = analyze_body(stmt.body, then_state)
      local else_out = analyze_body(stmt.orelse or {}, else_state)
      return join_state(then_out, else_out)
    elseif k == 'repeat' then
      local body = stmt.body or {}
      local last = body[#body]
      local vkey, init_expr, init_fact
      if last and (last.k == 'setvar' or last.k == 'changevar') then
        local candidate = last.owner .. '\0' .. last.name
        local is_inc = false
        if last.k == 'changevar' then
          is_inc = constant_number(last.value) == 1
        else
          local val = last.value
          if type(val) == 'table' and val.k == 'bin' and val.op == '+' then
            if type(val.left) == 'table' and val.left.k == 'var' and
                val.left.owner == last.owner and val.left.name == last.name and
                constant_number(val.right) == 1 then is_inc = true end
            if type(val.right) == 'table' and val.right.k == 'var' and
                val.right.owner == last.owner and val.right.name == last.name and
                constant_number(val.left) == 1 then is_inc = true end
          end
        end
        if is_inc then
          local other_write = false
          local function scan(node)
            if type(node) ~= 'table' then return end
            if node ~= last then
              if (node.k == 'setvar' or node.k == 'changevar') and
                  (node.owner .. '\0' .. node.name) == candidate then other_write = true end
              if node.k == 'foreach' and (node.owner .. '\0' .. node.name) == candidate then other_write = true end
              if node.k == 'callproc' then
                local w = CLASS.active_proc_writes and CLASS.active_proc_writes[node.key]
                if w == nil or w.all then other_write = true
                else
                  local owner, name = candidate:match('^(.-)\0(.*)$')
                  if owner == 'local' and w.locals[name] then other_write = true end
                  if owner == 'global' and w.globals[name] then other_write = true end
                end
              end
            end
            for key, value in pairs(node) do
              if key ~= 'comments' and type(value) == 'table' then scan(value) end
            end
          end
          for i = 1, #body - 1 do scan(body[i]) end
          if not other_write then
            vkey = candidate
            init_fact = state.vars[vkey]
            init_expr = state.exprs[vkey]
          end
        end
      end
      local setup
      if vkey and init_fact then
        local hi, hi_list = loop_counter_upper(init_expr, init_fact, stmt.count, state)
        local fact = { lo = init_fact.lo, hi = hi, hi_list = hi_list, int = init_fact.int }
        if fact.lo or fact.hi or fact.hi_list then
          setup = function(body_in)
            body_in.vars[vkey] = copy_fact(fact)
            body_in.exprs[vkey] = nil
          end
        end
      end
      return loop_fixpoint(state, body, nil, 'repeat', setup)
    elseif k == 'while' then
      local entry = loop_fixpoint(state, stmt.body, stmt.cond, 'while')
      local _, result = refine_cond(stmt.cond, entry)
      return result
    elseif k == 'repeat_until' then
      local entry = loop_fixpoint(state, stmt.body, stmt.cond, 'repeat_until')
      local result = refine_cond(stmt.cond, entry)
      return result
    elseif k == 'forever' then
      analyze_body(stmt.body, copy_state(state))
      return copy_state(state)
    elseif k == 'foreach' then
      local body_state = copy_state(state)
      local key = stmt.owner .. '\0' .. stmt.name
      if stmt.count_expr then
        local cf = expr_fact(stmt.count_expr, state)
        local f = { lo = 1, int = true }
        if cf and cf.hi then f.hi = cf.hi end
        if cf and cf.hi_list then
          f.hi_list = { key = cf.hi_list.key, offset = cf.hi_list.offset, epoch = cf.hi_list.epoch }
        end
        body_state.vars[key] = f
      else
        body_state.vars[key] = nil
      end
      body_state.exprs[key] = nil
      local body_out = analyze_body(stmt.body, body_state)
      local result = join_state(state, body_out)
      result.vars[key] = nil
      result.exprs[key] = nil
      return result
    elseif k == 'callproc' then
      record_call(stmt.key, stmt.args, state)
      local next_state = copy_state(state)
      invalidate_writes(next_state, CLASS.active_proc_writes and CLASS.active_proc_writes[stmt.key])
      invalidate_mutations(next_state, proc_mut[stmt.key])
      return next_state
    elseif k == 'call' or k == 'tcall' or k == 'method' then
      local next_state = copy_state(state)
      local name = stmt.name
      local args = stmt.args or {}
      if k == 'tcall' and name == 'insert' then
        local lkey = list_key(args[1])
        if lkey then bump_list(next_state, lkey); grow_len_min(next_state, lkey)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'tcall' and name == 'remove' then
        local lkey = list_key(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'tcall' and name == 'list_delete_all' then
        local lkey = list_key(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and name == 'list_add' then
        local lkey = list_key(args[1])
        if lkey then bump_list(next_state, lkey); grow_len_min(next_state, lkey)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and name == 'list_insert' then
        local lkey = list_key(args[1])
        if lkey then
          bump_list(next_state, lkey)
          if index_within(state, lkey, args[2], 1) then
            grow_len_min(next_state, lkey)
          else
            set_len_min(next_state, lkey, 0)
            next_state.len_exact[lkey] = nil
          end
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and (name == 'list_delete' or name == 'list_remove') then
        local lkey = list_key(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and name == 'list_delete_all' then
        local lkey = list_key(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif THREAD_CALLS[name] then
        next_state.vars = {}
        next_state.exprs = {}
        invalidate_mutations(next_state, nil)
      elseif not SAFE_CALLS[name] then
        next_state.vars = {}
        next_state.exprs = {}
        invalidate_mutations(next_state, nil)
      end
      return next_state
    end
    return copy_state(state)
  end
  analyze_body = function(body, state)
    local current = state
    for _, stmt in ipairs(body or {}) do
      if type(stmt) == 'table' then current = analyze_stmt(stmt, current) end
    end
    return current
  end

  local procedures = target.parser.procedures or {}
  local scripts = target.parser.scripts or {}
  local proc_params = {}
  local function initial_state(procedure)
    local state = { vars = {}, epochs = {}, len_min = {}, len_exact = {}, params = {}, exprs = {} }
    for _, key in ipairs(local_keys) do
      if not can_shrink[key] then state.len_min[key] = init_len[key] or 0 end
      if not mutated[key] then state.len_exact[key] = init_len[key] or 0 end
    end
    if procedure then
      local pf = proc_params[procedure.key]
      if pf then
        for name, fact in pairs(pf) do state.params[name] = copy_fact(fact) end
      end
    end
    return state
  end
  for _ = 1, 6 do
    call_sites = {}
    for _, procedure in ipairs(procedures) do
      local state = initial_state(procedure)
      procedure._range_entry = state
      analyze_body(procedure.body, state)
    end
    for _, script in ipairs(scripts) do
      local state = initial_state(nil)
      script._range_entry = state
      analyze_body(script.body, state)
    end
    local changed = false
    local new_params = {}
    for _, procedure in ipairs(procedures) do
      local sites = call_sites[procedure.key]
      local pf = {}
      if sites then
        for index, param in ipairs(procedure.params or {}) do
          local facts = sites[index]
          if facts and #facts > 0 then
            local acc = facts[1]
            for i = 2, #facts do acc = join_fact(acc, facts[i]) end
            if acc then pf[param.lua_name] = acc end
          end
        end
      end
      new_params[procedure.key] = pf
      local old = proc_params[procedure.key] or {}
      for name, fact in pairs(pf) do
        if not fact_equal(fact, old[name]) then changed = true end
      end
      for name, fact in pairs(old) do
        if pf[name] == nil then changed = true end
      end
    end
    proc_params = new_params
    if not changed then break end
  end
end

function emit_util.expr_is_integer(expr, ctx)
  local state = ctx and ctx.range
  if state and emit_util.range_expr_int then
    return emit_util.range_expr_int(expr, state)
  end
  return emit_util.integer_shaped(expr)
end

function emit_util.index_bounds(owner, name, idx, ctx)
  local state = ctx and ctx.range
  if not state or not emit_util.range_expr_fact then return false, false, false end
  local fact = emit_util.range_expr_fact(idx, state)
  if not fact then return false, false, false end
  local listkey = owner .. '\0' .. name
  local lo_ok = fact.lo ~= nil and fact.lo >= 1
  local hi_ok = false
  local hl = fact.hi_list
  if hl and hl.offset <= 0 and hl.epoch == (state.epochs[hl.key] or 0) then
    local groups = emit_util.active_list_groups
    if hl.key == listkey or (groups and groups[hl.key] ~= nil and groups[hl.key] == groups[listkey]) then
      hi_ok = true
    end
  end
  if not hi_ok and fact.hi ~= nil then
    local exact = state.len_exact[listkey]
    if exact ~= nil and fact.hi <= exact then hi_ok = true end
    local minlen = state.len_min[listkey]
    if minlen ~= nil and fact.hi <= minlen then hi_ok = true end
  end
  return lo_ok and hi_ok, lo_ok, hi_ok
end

local function emit_target_files(target, module_path, numeric_locals, numeric_globals)
  local parser = target.parser
  local procedures_by_key = {}
  for _, procedure in ipairs(parser.procedures or {}) do procedures_by_key[procedure.key] = procedure end
  local ctx = {
    receiver = target.is_stage and 'stage' or 'self',
    stage_script = target.is_stage and true or false,
    opt = S2L_OPT or 3,
    vectorize = false,
    numeric_locals = numeric_locals or {},
    numeric_globals = numeric_globals or {},
    procedures_by_key = procedures_by_key,
    used_names = { self = true, stage = true, scratch = true },
  }
  ACTIVE_LOCAL_LISTS = NUMERIC_LOCAL_LISTS[target.name] or {}
  ACTIVE_LOCAL_NUMBER_LISTS = NUMBER_LOCAL_LISTS[target.name] or {}
  ACTIVE_LOCAL_COERCED_LISTS = COERCED_LOCAL_LISTS[target.name] or {}
  CLASS.active_number = CLASS.number[target.name] or {}
  CLASS.active_proc_writes = (CLASS.proc_writes or {})[target.name] or {}
  CLASS.active_proc_reads = (CLASS.proc_reads or {})[target.name] or {}
  CLASS.active_strict = CLASS.strict[target.name] or {}
  CLASS.active_num_read_locals = (CLASS.num_read_locals or {})[target.name] or {}
  CLASS.active_num_read_globals = CLASS.num_read_globals or {}
  emit_util.active_finite_locals = (emit_util.finite_locals or {})[target.name] or {}
  emit_util.active_finite_lists = (emit_util.finite_local_lists or {})[target.name] or {}
  emit_util.active_nonzero_locals = (emit_util.nonzero_locals or {})[target.name] or {}
  emit_util.active_numeric_locals = numeric_locals or {}
  emit_util.numeric_globals = numeric_globals or {}
  local group_of, proc_mut, local_keys, init_len, can_shrink, mutated = emit_util.analyze_list_groups(target)
  emit_util.analyze_ranges(target, group_of, proc_mut, local_keys, init_len, can_shrink, mutated)
  local prefix = module_name(module_path)
  local files = {}
  local function add(path, lines) files[#files + 1] = { path = path, lines = lines } end

  local scalars = emit_target_scalars(target, 1)
  local assets = emit_target_assets(target, 1)
  local variables = emit_variables(target.variables, 1)
  local lists = emit_lists(target.lists, 1)
  local prelude = {}
  ctx.prelude = prelude
  infer.mark_effective_warp(parser.procedures, parser.scripts)
  local procedures = emit_procedures(parser.procedures, 1, numeric_locals, numeric_globals, prelude)
  local scripts = emit_util.emit_scripts(parser.scripts, 1, ctx)
  ctx.prelude = nil

  local inline = {}
  append(inline, scalars)
  append(inline, assets)
  append(inline, variables)
  append(inline, lists)
  append(inline, procedures)
  append(inline, scripts)
  local workspace_lines = emit_util.comment_list_lines(parser.workspace_comments, 0)
  if 4 + #inline + #prelude + #workspace_lines + 2 <= SCRIPT_LINE_CAP then
    local lines = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")' }
    for _, line in ipairs(workspace_lines) do
      lines[#lines + 1] = line
    end
    if #prelude > 0 then
      lines[#lines + 1] = ''
      append(lines, prelude)
    end
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'return {'
    append(lines, inline)
    lines[#lines + 1] = '}'
    add(module_path .. '.lua', lines)
    return files
  end

  -- Procedures: one module, or several merged by the runtime when one is not
  -- enough.
  local procedure_names = {}
  local used_stems = {}
  local packed_procedures = pack_groups(emit_procedure_groups(parser.procedures, 1,
                                        numeric_locals, numeric_globals),
                                        SCRIPT_LINE_CAP - 5)
  for index, body in ipairs(packed_procedures) do
    local base = #packed_procedures == 1 and 'procedures' or ('procedures_' .. index)
    local stem = unique_filename(base, used_stems)
    add(module_path .. '/' .. stem .. '.lua', module_lines(body))
    procedure_names[#procedure_names + 1] = prefix .. '.' .. stem
  end

  -- Scripts: one module per hat group, split further when a group is too big.
  local script_names = {}
  for _, group in ipairs(group_scripts(parser.scripts)) do
    local packed, names = pack_scripts(group.scripts, SCRIPT_LINE_CAP - 5, ctx,
                                       module_path, prefix, used_stems, group.name)
    for _, file in ipairs(packed) do add(file.path, file.lines) end
    for _, name in ipairs(names) do script_names[#script_names + 1] = name end
  end

  local header = {}
  append(header, scalars)
  append(header, assets)
  append(header, variables)
  append(header, lists)
  local refs = {}
  append(refs, require_field('procedures', 'merge', procedure_names, 1))
  append(refs, require_field('scripts', 'scripts', script_names, 1))

  -- Variables and lists only move out when the metadata alone would not fit.
  -- They are keyed tables, so several modules merge through `scratch.merge`.
  if 4 + #header + #refs + #workspace_lines + 1 > SCRIPT_LINE_CAP then
    local variable_names = {}
    local packed_variables = pack_groups(variable_groups(target.variables, 1),
                                         SCRIPT_LINE_CAP - 5)
    for index, body in ipairs(packed_variables) do
      local base = #packed_variables == 1 and 'variables' or ('variables_' .. index)
      local stem = unique_filename(base, used_stems)
      add(module_path .. '/' .. stem .. '.lua', module_lines(body))
      variable_names[#variable_names + 1] = prefix .. '.' .. stem
    end
    local list_names = {}
    local packed_lists = pack_groups(list_groups(target.lists, 1), SCRIPT_LINE_CAP - 5)
    for index, body in ipairs(packed_lists) do
      local base = #packed_lists == 1 and 'lists' or ('lists_' .. index)
      local stem = unique_filename(base, used_stems)
      add(module_path .. '/' .. stem .. '.lua', module_lines(body))
      list_names[#list_names + 1] = prefix .. '.' .. stem
    end
    header = {}
    append(header, scalars)
    append(header, assets)
    append(header, require_field('variables', 'merge', variable_names, 1))
    append(header, require_field('lists', 'merge', list_names, 1))
  end

  local lines = { '-- Generated by scratch2lua.', 'local scratch = require("scratch")' }
  for _, line in ipairs(workspace_lines) do
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'return {'
  append(lines, header)
  append(lines, refs)
  lines[#lines + 1] = '}'
  add(module_path .. '.lua', lines)
  return files
end

local function emit_project(project, stage, sprites, broadcasts)
  local lines = {
    '-- Generated by scratch2lua.',
    'local scratch = require("scratch")',
    '',
    'return scratch.project{',
    '  name = ' .. lua_string(project_name()) .. ',',
    '  fps = ' .. lua_number(S2L_FPS or 30) .. ',',
  }
  for _, line in ipairs(emit_broadcasts(broadcasts, 1)) do lines[#lines + 1] = line end
  lines[#lines + 1] = '  stage = require("stage"),'
  if #sprites > 0 then
    lines[#lines + 1] = '  sprites = {'
    for _, sprite in ipairs(sprites) do
      -- Parenthesised: `require` returns the module and the loader path, and a
      -- call in the last position of a table constructor would expand both.
      lines[#lines + 1] = '    (require("sprites.' .. sprite.module .. '")),'
    end
    lines[#lines + 1] = '  },'
  else
    lines[#lines + 1] = '  sprites = {},'
  end
  lines[#lines + 1] = '}'
  return table.concat(lines, '\n') .. '\n'
end

-- -- driver -----------------------------------------------------------------

local function fail(message)
  io.stderr:write('s2l: ' .. message .. '\n')
  os.exit(1)
end

local function main()
  pcall(s2l.gc_stop)
  if type(PROJECT) ~= 'table' then fail('no project data') end
  local targets = PROJECT.targets
  if type(targets) ~= 'table' or #targets == 0 then fail('project.json has no targets') end
  local stage_raw
  for _, target in ipairs(targets) do
    if target.isStage then stage_raw = target break end
  end
  if not stage_raw then fail('project.json has no stage target') end

  local broadcasts = {}
  local broadcast_by_key = {}
  local function register_broadcast(name, ident)
    if type(name) ~= 'string' or name == '' then return end
    local key = string.lower(name)
    local existing = broadcast_by_key[key]
    if existing == nil then
      existing = { name = name, id = type(ident) == 'string' and ident or '' }
      broadcast_by_key[key] = existing
      broadcasts[#broadcasts + 1] = existing
    elseif type(ident) == 'string' and ident ~= '' and existing.id == '' then
      existing.id = ident
    end
  end
  for _, ident in ipairs(ordered_keys(stage_raw.broadcasts or {})) do
    register_broadcast((stage_raw.broadcasts or {})[ident], ident)
  end

  local stage = parse_target(stage_raw, true, 0)
  stage.raw = stage_raw
  stage.blocks = stage_raw.blocks or {}
  stage.vars_by_name, stage.vars_by_id = {}, {}
  for _, variable in ipairs(stage.variables) do
    variable.owner = 'global'
    stage.vars_by_name[variable.name] = stage.vars_by_name[variable.name] or variable
    stage.vars_by_id[variable.id] = variable
  end
  assign_unique_names(stage.variables)
  assign_unique_names(stage.lists)
  stage.lists_by_name, stage.lists_by_id = {}, {}
  for _, item in ipairs(stage.lists) do
    item.owner = 'global'
    stage.lists_by_name[item.name] = stage.lists_by_name[item.name] or item
    stage.lists_by_id[item.id] = item
  end
  local sprites = {}
  for index, raw in ipairs(targets) do
    if not raw.isStage then
      local sprite = parse_target(raw, false, index)
      sprite.raw = raw
      sprite.blocks = raw.blocks or {}
      sprite.vars_by_name, sprite.vars_by_id = {}, {}
      for _, variable in ipairs(sprite.variables) do
        variable.owner = 'local'
        sprite.vars_by_name[variable.name] = sprite.vars_by_name[variable.name] or variable
        sprite.vars_by_id[variable.id] = variable
      end
      assign_unique_names(sprite.variables)
      assign_unique_names(sprite.lists)
      sprite.lists_by_name, sprite.lists_by_id = {}, {}
      for _, item in ipairs(sprite.lists) do
        item.owner = 'local'
        sprite.lists_by_name[item.name] = sprite.lists_by_name[item.name] or item
        sprite.lists_by_id[item.id] = item
      end
      sprites[#sprites + 1] = sprite
    end
  end
  table.sort(sprites, function(a, b) return a.layer_order < b.layer_order end)

  stage.parser = new_parser(stage_raw, stage, stage, register_broadcast)
  stage.parser:parse()
  for _, sprite in ipairs(sprites) do
    sprite.parser = new_parser(sprite.raw, sprite, stage, register_broadcast)
    sprite.parser:parse()
  end

  -- One module per target.  The file name is a sanitised, unique identifier so
  -- it is safe on every filesystem and usable as a `require` path; the real
  -- Scratch name stays in the target's `name` field.
  local used_modules = {}
  stage.module = 'stage'
  stage.asset_dir = 'stage'
  for _, sprite in ipairs(sprites) do
    sprite.module = unique_filename(sanitize_identifier(sprite.name, 'sprite'), used_modules)
    sprite.asset_dir = sprite.module
  end

  s2l.mkdir(OUT)
  s2l.mkdir(OUT .. '/assets')
  s2l.mkdir(OUT .. '/sprites')
  s2l.mkdir(OUT .. '/data')

  local function write_module(files)
    for _, file in ipairs(files) do
      s2l.write_file(OUT .. '/' .. file.path, table.concat(file.lines, '\n') .. '\n')
    end
  end

  s2l.write_file(OUT .. '/project.lua', emit_project(PROJECT, stage, sprites, broadcasts))
  local locals_by_target, numeric_globals = classify_project(stage, sprites)
  write_module(emit_target_files(stage, 'stage', {}, numeric_globals))
  for _, sprite in ipairs(sprites) do
    write_module(emit_target_files(sprite, 'sprites/' .. sprite.module,
      locals_by_target[sprite.name] or {}, numeric_globals))
  end
  for _, data in ipairs(data_files) do
    s2l.write_file(OUT .. '/data/' .. data.name .. '.lua', table.concat(data.lines, '\n') .. '\n')
  end

  s2l.write_file(OUT .. '/main.lua', [[local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local scratch = require("scratch")
local project = require("project")

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"

local ok, input_table = pcall(dofile, base .. "inputs.lua")
local opts = { frames = frames, seed = seed, trace = trace }
if ok and type(input_table) == "table" then
  opts.inputs = function(frame) return input_table[frame] or {} end
end
scratch.run(project, opts)
]])

  local name = project_name()
  local source = S2L_SOURCE_FILE or (S2L_SOURCE_STEM .. '.sb3')
  local description, credits, author = project_metadata()
  local version = S2L_VERSION or 'unknown'
  local intro = description and (description .. '\n\n') or ''
  local credit_text = ''
  if credits or author then
    local parts = { '## Credits' }
    if author then parts[#parts + 1] = 'By ' .. author .. '.' end
    if credits then parts[#parts + 1] = credits end
    credit_text = '\n' .. table.concat(parts, '\n\n') .. '\n'
  end
  local readme = string.format([[
# %s

%sGenerated from `%s` by scratch2lua %s (`s2l decompile`).

Run the project:

    lua main.lua

`main.lua` locates `project.lua` and the runtime relative to its own path, so it
works from any working directory. Place the scratch2lua runtime at
`stdlib/scratch.lua` next to `main.lua`; the decompiler does not copy it.

Every loop iteration yields once so headless frame timing matches Scratch.
`--vectorize` may elide those yields in provably pure computation loops; that
changes timing and is off by default.

Environment variables:

- `S2L_FRAMES` — run exactly this many frames, then exit.
- `S2L_TRACE=1` — print one JSON trace line per frame.
- `S2L_SEED` — seed for the deterministic PRNG.

Optional `inputs.lua`, when present next to `main.lua`, supplies per-frame
harness inputs to `scratch.run` (frame number → `{ keys, mouse_x, mouse_y,
mouse_down, click }`).

Files:

- `project.lua` — assembles the project from the stage and sprite modules.
- `stage.lua` — the stage target.
- `sprites/<name>.lua` — one file per sprite.
- `sprites/<name>/` — script modules, when a sprite has more than %d lines.
- `data/` — list and string literals too large to read inside a script.
- `main.lua` — entry point.
- `assets/<target>/` — costume and sound assets, original bytes.
%s]], name, intro, source, version, SCRIPT_LINE_CAP, credit_text)
  s2l.write_file(OUT .. '/README.md', readme)

  local written = {}
  local function write_asset(dir, md5ext)
    if not md5ext or md5ext == '' then return end
    local key = dir .. '/' .. md5ext
    if written[key] then return end
    written[key] = true
    local data = asset_data(md5ext)
    if data == nil then return end
    local filename = string.match(md5ext, '([^/\\]+)$') or md5ext
    s2l.write_file(OUT .. '/assets/' .. dir .. '/' .. filename, data)
  end
  for _, costume in ipairs(stage.costumes) do write_asset(stage.asset_dir, costume.md5ext) end
  for _, sound in ipairs(stage.sounds) do write_asset(stage.asset_dir, sound.md5ext) end
  for _, sprite in ipairs(sprites) do
    for _, costume in ipairs(sprite.costumes) do write_asset(sprite.asset_dir, costume.md5ext) end
    for _, sound in ipairs(sprite.sounds) do write_asset(sprite.asset_dir, sound.md5ext) end
  end
end

main()
