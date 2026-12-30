-- Lua literal and number formatting, coercion helpers, identifiers, filenames,
-- field/method text, comment helpers, and Scratch value predicates.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local KEYWORDS = S.KEYWORDS
local ORDER = S.ORDER
local emit_util = S.emit_util

local M = {}

local STRING_SPECIAL = '[' .. string.char(34, 92, 0) .. '-' .. string.char(31, 127) .. '-' .. string.char(255) .. ']'
local BYTE_ESC = {}
for byte = 0, 255 do
  local esc
  if byte == 34 then esc = '\\"'
  elseif byte == 92 then esc = '\\\\'
  elseif byte == 10 then esc = '\\n'
  elseif byte == 13 then esc = '\\r'
  elseif byte == 9 then esc = '\\t'
  elseif byte < 32 or byte == 127 or byte >= 128 then esc = string.format('\\%03d', byte)
  else esc = string.char(byte) end
  BYTE_ESC[string.char(byte)] = esc
end
local string_cache = {}
local string_cache_count = 0
local STRING_CACHE_MAX = 65536
local function lua_string(value)
  local len = #value
  if len <= 40 then
    local cached = string_cache[value]
    if cached then return cached end
    local result
    if not string.find(value, STRING_SPECIAL, 1) then
      result = '"' .. value .. '"'
    else
      result = '"' .. value:gsub(STRING_SPECIAL, BYTE_ESC) .. '"'
    end
    if string_cache_count < STRING_CACHE_MAX then
      string_cache[value] = result
      string_cache_count = string_cache_count + 1
    end
    return result
  end
  if not string.find(value, STRING_SPECIAL, 1) then
    return '"' .. value .. '"'
  end
  return '"' .. value:gsub(STRING_SPECIAL, BYTE_ESC) .. '"'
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

local number_cache = {}
local function lua_number(value)
  local kind = type(value)
  if kind ~= 'number' then
    if kind == 'boolean' then return value and '1' or '0' end
    value = tonumber(value)
    if value == nil then return '0' end
  end
  if value ~= value or value == math.huge or value == -math.huge then return '0' end
  local cached = number_cache[value]
  if cached then return cached end
  local text
  if value == math.floor(value) and value > -1e16 and value < 1e16 then
    if math.type(value) == 'integer' then
      text = tostring(value)
    else
      text = string.format('%d', value)
    end
  else
    for precision = 1, 17 do
      local candidate = string.format('%.' .. precision .. 'g', value)
      if tonumber(candidate) == value then
        text = normalize_number(candidate)
        break
      end
    end
    if not text then text = normalize_number(string.format('%.17g', value)) end
  end
  number_cache[value] = text
  return text
end

local key_cache = {}
local function lua_key(name)
  local cached = key_cache[name]
  if cached then return cached end
  local result
  if string.match(name, '^[A-Za-z_][A-Za-z0-9_]*$') and not KEYWORDS[name] then
    result = name
  else
    result = '[' .. lua_string(name) .. ']'
  end
  key_cache[name] = result
  return result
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

local pad_cache = {}
local function pad(depth)
  local cached = pad_cache[depth]
  if cached then return cached end
  local result = string.rep('  ', depth)
  pad_cache[depth] = result
  return result
end

local identifier_cache = {}
local function sanitize_identifier(text, fallback)
  local raw = tostring(text or '')
  local cached = identifier_cache[raw]
  if cached ~= nil then
    if cached == false then
      local value = fallback or 'proc'
      if string.match(value, '^%d') then value = '_' .. value end
      if KEYWORDS[value] then value = value .. '_' end
      return value
    end
    return cached
  end
  local value = raw
  value = string.gsub(value, '%%[snb]', '')
  value = string.gsub(value, '[^0-9A-Za-z_]', '_')
  value = string.gsub(value, '_+', '_')
  value = string.gsub(value, '^_+', '')
  value = string.gsub(value, '_+$', '')
  if value == '' then
    identifier_cache[raw] = false
    value = fallback or 'proc'
    if string.match(value, '^%d') then value = '_' .. value end
    if KEYWORDS[value] then value = value .. '_' end
    return value
  end
  if string.match(value, '^%d') then value = '_' .. value end
  if KEYWORDS[value] then value = value .. '_' end
  identifier_cache[raw] = value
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

local field_key_cache = {}
local function field_access(base, name)
  local key = field_key_cache[name]
  if key == nil then
    if string.match(name, '^[A-Za-z_][A-Za-z0-9_]*$') and not KEYWORDS[name] then
      key = '.' .. name
    else
      key = '[' .. lua_string(name) .. ']'
    end
    field_key_cache[name] = key
  end
  return base .. key
end

local method_key_cache = {}
local function method_text(receiver, method, args)
  local key = method_key_cache[method]
  if key == nil then
    if string.match(method, '^[A-Za-z_][A-Za-z0-9_]*$') and not KEYWORDS[method] then
      key = ':' .. method
    else
      key = '[' .. lua_string(method) .. ']'
    end
    method_key_cache[method] = key
  end
  if #args == 0 then
    if string.byte(key, 1) == 58 then
      return receiver .. key .. '()'
    end
    return receiver .. key .. '(' .. receiver .. ')'
  end
  local joined = table.concat(args, ', ')
  if string.byte(key, 1) == 58 then
    return receiver .. key .. '(' .. joined .. ')'
  end
  if joined ~= '' then
    return receiver .. key .. '(' .. receiver .. ', ' .. joined .. ')'
  end
  return receiver .. key .. '(' .. receiver .. ')'
end

local NUMERIC_METHOD_ARGS = {
  move = { [1] = true },
  turn_right = { [1] = true },
  turn_left = { [1] = true },
  glide_to = { [1] = true },
  glide_to_xy = { [1] = true, [2] = true, [3] = true },
  goto_xy = { [1] = true, [2] = true },
  change_x = { [1] = true },
  change_y = { [1] = true },
  change_size = { [1] = true },
  change_effect = { [2] = true },
  set_effect = { [2] = true },
  change_volume = { [1] = true },
  set_volume = { [1] = true },
  set_sound_effect = { [2] = true },
  change_pen_color_param = { [2] = true },
  set_pen_color_param = { [2] = true },
  change_pen_size = { [1] = true },
  set_pen_size = { [1] = true },
  change_pen_shade = { [1] = true },
  set_pen_shade = { [1] = true },
  change_pen_hue = { [1] = true },
  set_pen_hue = { [1] = true },
  say_for = { [2] = true },
  think_for = { [2] = true },
  go_forward_backward = { [1] = true },
}

local function numeric_method_arg(method, index)
  local args = NUMERIC_METHOD_ARGS[method]
  return args ~= nil and args[index] == true
end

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

function emit_util.comment_lines(text, depth)
  if type(text) ~= 'string' then return {} end
  local p = pad(depth)
  local normalized = text:gsub('\r\n', '\n'):gsub('\r', '\n'):gsub('\n+$', '')
  if normalized == '' then return { p .. '--' } end
  if normalized:find('\n', 1, true) then
    local equals = 0
    while true do
      local close = ']' .. string.rep('=', equals) .. ']'
      if (normalized .. close):find(close, 1, true) == #normalized + 1 then
        return { p .. '--[' .. string.rep('=', equals) .. '[' .. normalized .. close }
      end
      equals = equals + 1
    end
  end
  return { p .. '-- ' .. normalized }
end

function emit_util.comment_list_lines(comments, depth)
  local lines = {}
  for _, comment in ipairs(comments or {}) do
    if type(comment) == 'table' then comment._emitted = true end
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

local function scratch_round(value)
  local number = tonumber(value)
  if not number or number ~= number or number == math.huge or number == -math.huge then return 0 end
  return math.floor(number + 0.5)
end

emit_util.js_number_string = function(value)
  if value ~= value then return 'NaN' end
  if value == math.huge then return 'Infinity' end
  if value == -math.huge then return '-Infinity' end
  if value == 0 then return '0' end
  local negative = value < 0
  local magnitude = math.abs(value)
  local text
  if magnitude < 1e16 and magnitude == math.floor(magnitude) then
    local integer = math.tointeger and math.tointeger(magnitude)
    text = integer ~= nil and tostring(integer) or string.format('%.0f', magnitude)
  else
    local low, high = 1, 17
    while low <= high do
      local mid = (low + high) // 2
      local candidate = string.format('%.' .. mid .. 'g', magnitude)
      if tonumber(candidate) == magnitude then
        text = candidate
        high = mid - 1
      else
        low = mid + 1
      end
    end
    if text == nil then text = string.format('%.17g', magnitude) end
    local mantissa, exponent = text:match('^(.-)[eE]([-+]?%d+)$')
    if mantissa ~= nil then
      local exponent_number = tonumber(exponent)
      if exponent_number >= -6 and exponent_number <= 20 then
        local integer_part, fraction_part = mantissa:match('^(%d+)%.?(%d*)$')
        if integer_part == nil then integer_part, fraction_part = '0', mantissa end
        local digits = integer_part .. fraction_part
        local point = #integer_part + exponent_number
        if point <= 0 then
          text = '0.' .. string.rep('0', -point) .. digits
        elseif point >= #digits then
          text = digits .. string.rep('0', point - #digits)
        else
          text = digits:sub(1, point) .. '.' .. digits:sub(point + 1)
        end
        text = text:gsub('(%..-)0+$', '%1')
        text = text:gsub('%.$', '')
      else
        local sign = exponent_number >= 0 and '+' or '-'
        text = mantissa .. 'e' .. sign .. tostring(math.abs(exponent_number))
      end
    end
  end
  if negative then return '-' .. text end
  return text
end

local function scratch_string(value)
  if value == nil then return '' end
  if type(value) == 'boolean' then return value and 'true' or 'false' end
  if type(value) == 'string' then return value end
  if type(value) == 'number' then return emit_util.js_number_string(value + 0.0) end
  return tostring(value)
end

local function truthy(value)
  if type(value) == 'boolean' then return value end
  if type(value) == 'number' then return value ~= 0 and value == value end
  if type(value) == 'string' then
    return value ~= '' and value ~= '0' and string.lower(value) ~= 'false'
  end
  return not not value
end

local FIELD_EXTRA = { scratch = true, runtime = true, opcode = true, blocks = true }

local function is_field_name(name)
  return type(name) == 'string' and name:match('^[A-Za-z_][A-Za-z0-9_]*$') ~= nil and
    not KEYWORDS[name] and not FIELD_EXTRA[name]
end

local function field_key(name)
  if is_field_name(name) then return name end
  return '[' .. lua_string(name) .. ']'
end

M.STRING_SPECIAL = STRING_SPECIAL
M.lua_string = lua_string
M.lua_number = lua_number
M.lua_key = lua_key
M.lua_value = lua_value
M.as_number = as_number
M.as_bool = as_bool
M.as_string = as_string
M.clean_number = clean_number
M.ordered_keys = ordered_keys
M.ordered_values = ordered_values
M.pad = pad
M.sanitize_identifier = sanitize_identifier
M.unique_identifier = unique_identifier
M.unique_filename = unique_filename
M.is_field_name = is_field_name
M.field_key = field_key
M.field_access = field_access
M.method_text = method_text
M.numeric_method_arg = numeric_method_arg
M.js_number = js_number
M.scratch_round = scratch_round
M.scratch_string = scratch_string
M.truthy = truthy

return M
