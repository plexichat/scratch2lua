-- Compare two scratch2lua trace files (JSON Lines, SPEC 4.1).
--
--   lua tests/harness/compare_traces.lua a.jsonl b.jsonl
--   lua tests/harness/compare_traces.lua a.jsonl b.jsonl --ignore 'targets[*].say'
--   lua tests/harness/compare_traces.lua a.jsonl b.jsonl --tolerance 1e-6
--
-- Policy matches the previous comparator: numbers compare with an absolute
-- tolerance; booleans and strings compare exactly, except a numeric string and
-- a number compare numerically by default; targets align by (name, clone,
-- occurrence); target order is observable unless --ignore-target-order.
-- Exit status is 0 when equal, 1 on a mismatch, 2 on a usage/read error.

local REQUIRED_TARGET_FIELDS = {
  name = true, clone = true, x = true, y = true, direction = true,
  size = true, visible = true, costume = true, variables = true, lists = true,
}
local OPTIONAL_TARGET_FIELDS = {
  volume = true, effects = true, say = true, pen_down = true,
}
local OPTIONAL_TOP_FIELDS = {
  pen = true, pen_count = true, pen_hash = true, timer = true, answer = true,
  mouse = true, clones = true, monitors = true, question = true,
  question_in_bubble = true,
}

local array_mt = { __array = true }

local function is_array(value)
  local mt = getmetatable(value)
  return mt ~= nil and mt.__array == true
end

local function json_decode(text)
  local pos = 1
  local function skip()
    while text:sub(pos, pos):match("%s") do pos = pos + 1 end
  end
  local parse_value
  local function parse_string()
    pos = pos + 1
    local out = {}
    while true do
      local c = text:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        break
      elseif c == "\\" then
        local esc = text:sub(pos + 1, pos + 1)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/",
                      b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if esc == "u" then
          local hex = text:sub(pos + 2, pos + 5)
          out[#out + 1] = utf8.char(tonumber(hex, 16))
          pos = pos + 6
        else
          out[#out + 1] = map[esc] or esc
          pos = pos + 2
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    return table.concat(out)
  end
  local function parse_number()
    local start = pos
    while text:sub(pos, pos):match("[-+0-9.eE]") do pos = pos + 1 end
    return tonumber(text:sub(start, pos - 1))
  end
  parse_value = function()
    skip()
    local c = text:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = {}
      skip()
      if text:sub(pos, pos) == "}" then pos = pos + 1; return obj end
      while true do
        skip()
        local key = parse_string()
        skip()
        assert(text:sub(pos, pos) == ":", "expected ':'")
        pos = pos + 1
        obj[key] = parse_value()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "}" then break end
        assert(sep == ",", "expected ',' or '}'")
      end
      return obj
    elseif c == "[" then
      pos = pos + 1
      local arr = setmetatable({}, array_mt)
      skip()
      if text:sub(pos, pos) == "]" then pos = pos + 1; return arr end
      while true do
        arr[#arr + 1] = parse_value()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "]" then break end
        assert(sep == ",", "expected ',' or ']'")
      end
      return arr
    elseif c == '"' then
      return parse_string()
    elseif text:sub(pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    elseif text:sub(pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    elseif text:sub(pos, pos + 3) == "null" then
      pos = pos + 4
      return nil
    end
    return parse_number()
  end
  return parse_value()
end

local function load_trace(path)
  local handle = io.open(path, "rb")
  if not handle then
    error("cannot read " .. path)
  end
  local frames = {}
  local line_number = 0
  for line in handle:lines() do
    line_number = line_number + 1
    line = line:gsub("\r$", "")
    if line:match("%S") then
      local ok, value = pcall(json_decode, line)
      if not ok then
        handle:close()
        error(path .. ":" .. line_number .. ": invalid JSON: " .. tostring(value))
      end
      if type(value) ~= "table" or is_array(value) then
        handle:close()
        error(path .. ":" .. line_number .. ": trace line is not an object")
      end
      frames[#frames + 1] = value
    end
  end
  handle:close()
  if #frames == 0 then
    error(path .. ": no trace frames")
  end
  return frames
end

local function is_number(value)
  return type(value) == "number"
end

local function coerce_numeric_string(value)
  if type(value) ~= "string" then return value end
  local text = value:match("^%s*(.-)%s*$")
  if text == "" then return value end
  local number = tonumber(text)
  if number == nil then return value end
  if number ~= number or number == math.huge or number == -math.huge then return value end
  return number
end

local function values_equal(left, right, tolerance, coerce)
  if type(left) == "boolean" or type(right) == "boolean" then
    return type(left) == "boolean" and type(right) == "boolean" and left == right
  end
  if left == nil or right == nil then
    return left == nil and right == nil
  end
  if coerce then
    left = coerce_numeric_string(left)
    right = coerce_numeric_string(right)
  end
  if is_number(left) and is_number(right) then
    if left ~= left and right ~= right then return true end
    return math.abs(left - right) <= tolerance
  end
  if type(left) == "string" and type(right) == "string" then
    return left == right
  end
  if is_array(left) and is_array(right) then
    if #left ~= #right then return false end
    for index = 1, #left do
      if not values_equal(left[index], right[index], tolerance, coerce) then return false end
    end
    return true
  end
  if type(left) == "table" and type(right) == "table" and
      not is_array(left) and not is_array(right) then
    for key in pairs(left) do
      if right[key] == nil then return false end
    end
    for key in pairs(right) do
      if left[key] == nil then return false end
    end
    for key in pairs(left) do
      if not values_equal(left[key], right[key], tolerance, coerce) then return false end
    end
    return true
  end
  return left == right and type(left) == type(right)
end

local function path_matches(pattern, path)
  local pattern_parts = {}
  for part in pattern:gmatch("[^.]+") do pattern_parts[#pattern_parts + 1] = part end
  local path_parts = {}
  for part in path:gmatch("[^.]+") do path_parts[#path_parts + 1] = part end
  local function segment_matches(pat, part)
    if pat == "*" or pat == part then return true end
    if pat:find("*", 1, true) then
      local regex = pat:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*")
      return part:match("^" .. regex .. "$") ~= nil
    end
    return false
  end
  for start = 1, #path_parts do
    local candidate = {}
    for index = start, #path_parts do candidate[#candidate + 1] = path_parts[index] end
    if #candidate == #pattern_parts then
      local ok = true
      for index = 1, #pattern_parts do
        if not segment_matches(pattern_parts[index], candidate[index]) then
          ok = false
          break
        end
      end
      if ok then return true end
    end
  end
  return false
end

local Comparator = {}
Comparator.__index = Comparator

function Comparator.new(tolerance, ignores, coerce, ignore_target_order, ignore_hidden_vars)
  return setmetatable({
    tolerance = tolerance,
    ignores = ignores,
    coerce = coerce,
    ignore_target_order = ignore_target_order,
    ignore_hidden_vars = ignore_hidden_vars,
    differences = {},
  }, Comparator)
end

function Comparator:ignored(path)
  if self.ignore_hidden_vars then
    local name = path:match("%.variables%.([^%.]+)$") or path:match("%.lists%.([^%.]+)$")
    if name and name:find("$", 1, true) then return true end
  end
  for _, pattern in ipairs(self.ignores) do
    if path_matches(pattern, path) then return true end
  end
  return false
end

function Comparator:difference(path, left, right)
  if self:ignored(path) then return end
  self.differences[#self.differences + 1] = { path, left, right }
end

function Comparator:compare(path, left, right, optional)
  if self:ignored(path) then return end
  if type(left) == "table" and type(right) == "table" and
      not is_array(left) and not is_array(right) then
    local keys = {}
    for key in pairs(left) do keys[key] = true end
    for key in pairs(right) do keys[key] = true end
    local sorted = {}
    for key in pairs(keys) do sorted[#sorted + 1] = key end
    table.sort(sorted, function(a, b) return tostring(a) < tostring(b) end)
    for _, key in ipairs(sorted) do
      local child = path ~= "" and (path .. "." .. tostring(key)) or tostring(key)
      if left[key] == nil then
        if not optional then self:difference(child, "<missing>", right[key]) end
      elseif right[key] == nil then
        if not optional then self:difference(child, left[key], "<missing>") end
      else
        self:compare(child, left[key], right[key], optional)
      end
    end
    return
  end
  if is_array(left) and is_array(right) then
    if #left ~= #right then
      self:difference(path .. ".length", #left, #right)
      return
    end
    for index = 1, #left do
      self:compare(path .. "[" .. (index - 1) .. "]", left[index], right[index])
    end
    return
  end
  if not values_equal(left, right, self.tolerance, self.coerce) then
    self:difference(path, left, right)
  end
end

function Comparator:compare_target(base, left_entry, right_entry)
  local path = base .. ".targets[" .. left_entry.index .. "]"
  local left = left_entry.target
  local right = right_entry.target
  local keys = {}
  for key in pairs(left) do keys[key] = true end
  for key in pairs(right) do keys[key] = true end
  local sorted = {}
  for key in pairs(keys) do sorted[#sorted + 1] = key end
  table.sort(sorted, function(a, b) return tostring(a) < tostring(b) end)
  for _, key in ipairs(sorted) do
    local child = path .. "." .. tostring(key)
    local optional = OPTIONAL_TARGET_FIELDS[key] == true
    if left[key] == nil then
      if not optional then self:difference(child, "<missing>", right[key]) end
    elseif right[key] == nil then
      if not optional then self:difference(child, left[key], "<missing>") end
    else
      self:compare(child, left[key], right[key], optional)
    end
  end
end

function Comparator:compare_frame(frame_number, left, right)
  local base = "$[" .. frame_number .. "]"
  local keys = {}
  for key in pairs(left) do keys[key] = true end
  for key in pairs(right) do keys[key] = true end
  local sorted = {}
  for key in pairs(keys) do sorted[#sorted + 1] = key end
  table.sort(sorted, function(a, b) return tostring(a) < tostring(b) end)
  for _, key in ipairs(sorted) do
    if key ~= "targets" then
      local child = base .. "." .. tostring(key)
      local optional = OPTIONAL_TOP_FIELDS[key] == true
      if left[key] == nil then
        if not optional then self:difference(child, "<missing>", right[key]) end
      elseif right[key] == nil then
        if not optional then self:difference(child, left[key], "<missing>") end
      elseif key == "frame" then
        if left[key] ~= right[key] then self:difference(child, left[key], right[key]) end
      else
        self:compare(child, left[key], right[key], optional)
      end
    end
  end

  local function index_targets(targets)
    local counts = {}
    local indexed = {}
    for position, target in ipairs(targets) do
      local base_key = tostring(target.name) .. "|" .. tostring(target.clone == true)
      local occurrence = counts[base_key] or 0
      counts[base_key] = occurrence + 1
      indexed[#indexed + 1] = {
        key = base_key .. "|" .. tostring(occurrence),
        target = target,
        index = position - 1,
      }
    end
    return indexed
  end

  local left_indexed = index_targets(left.targets or {})
  local right_indexed = index_targets(right.targets or {})
  local left_by_key, right_by_key = {}, {}
  for _, entry in ipairs(left_indexed) do left_by_key[entry.key] = entry end
  for _, entry in ipairs(right_indexed) do right_by_key[entry.key] = entry end

  if not self.ignore_target_order then
    local left_order, right_order = {}, {}
    for _, entry in ipairs(left_indexed) do left_order[#left_order + 1] = entry.key end
    for _, entry in ipairs(right_indexed) do right_order[#right_order + 1] = entry.key end
    if table.concat(left_order, ",") ~= table.concat(right_order, ",") then
      self:difference(base .. ".targets.order", left_order, right_order)
    end
  end

  local left_keys = {}
  for key in pairs(left_by_key) do left_keys[#left_keys + 1] = key end
  table.sort(left_keys)
  for _, key in ipairs(left_keys) do
    if not right_by_key[key] then
      self:difference(base .. ".targets[" .. left_by_key[key].index .. "]",
                      "<present>", "<missing>")
    else
      self:compare_target(base, left_by_key[key], right_by_key[key])
    end
  end
  local right_keys = {}
  for key in pairs(right_by_key) do right_keys[#right_keys + 1] = key end
  table.sort(right_keys)
  for _, key in ipairs(right_keys) do
    if not left_by_key[key] then
      self:difference(base .. ".targets[" .. right_by_key[key].index .. "]",
                      "<missing>", "<present>")
    end
  end
end

local function json_encode(value)
  local kind = type(value)
  if value == nil then return "null" end
  if kind == "boolean" then return value and "true" or "false" end
  if kind == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      return tostring(value)
    end
    if math.type(value) == "integer" then return string.format("%d", value) end
    return string.format("%.17g", value)
  end
  if kind == "string" then return string.format("%q", value) end
  if is_array(value) then
    local parts = {}
    for index = 1, #value do parts[#parts + 1] = json_encode(value[index]) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  if kind == "table" then
    local keys = {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for _, key in ipairs(keys) do
      parts[#parts + 1] = string.format("%q", tostring(key)) .. ":" .. json_encode(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return tostring(value)
end

local function format_value(value)
  local text = json_encode(value)
  if #text > 240 then text = text:sub(1, 237) .. "..." end
  return text
end

local left_path, right_path
local tolerance = 1e-6
local ignores = {}
local coerce = true
local ignore_target_order = false
local ignore_hidden_vars = false
local max_diffs = 10
local index = 1
while index <= #arg do
  local option = arg[index]
  if option == "--tolerance" then
    index = index + 1
    tolerance = tonumber(arg[index])
    if tolerance == nil then
      io.stderr:write("compare_traces: --tolerance needs a number\n")
      os.exit(2)
    end
  elseif option == "--ignore" then
    index = index + 1
    ignores[#ignores + 1] = arg[index]
  elseif option == "--no-coerce-numbers" then
    coerce = false
  elseif option == "--ignore-target-order" then
    ignore_target_order = true
  elseif option == "--ignore-hidden-vars" then
    ignore_hidden_vars = true
  elseif option == "--max-diffs" then
    index = index + 1
    max_diffs = tonumber(arg[index]) or 10
  elseif option:sub(1, 1) == "-" then
    io.stderr:write("compare_traces: unknown option " .. option .. "\n")
    os.exit(2)
  elseif not left_path then
    left_path = option
  elseif not right_path then
    right_path = option
  else
    io.stderr:write("compare_traces: unexpected argument " .. option .. "\n")
    os.exit(2)
  end
  index = index + 1
end

if not left_path or not right_path then
  io.stderr:write("usage: compare_traces.lua LEFT RIGHT [--tolerance N] " ..
    "[--ignore PATH] [--no-coerce-numbers] [--ignore-target-order] " ..
    "[--ignore-hidden-vars] [--max-diffs N]\n")
  os.exit(2)
end
if tolerance < 0 then
  io.stderr:write("compare_traces: --tolerance must be non-negative\n")
  os.exit(2)
end

local ok, left = pcall(load_trace, left_path)
if not ok then
  io.stderr:write("compare_traces: " .. tostring(left) .. "\n")
  os.exit(2)
end
local ok_right, right = pcall(load_trace, right_path)
if not ok_right then
  io.stderr:write("compare_traces: " .. tostring(right) .. "\n")
  os.exit(2)
end

local comparator = Comparator.new(tolerance, ignores, coerce, ignore_target_order, ignore_hidden_vars)
for frame_number = 0, math.min(#left, #right) - 1 do
  comparator:compare_frame(frame_number, left[frame_number + 1], right[frame_number + 1])
  if #comparator.differences >= max_diffs then break end
end
if #left ~= #right and #comparator.differences < max_diffs then
  comparator:difference("$.frames", #left, #right)
end

if #comparator.differences == 0 then
  print(string.format("traces match (%d frames, tolerance %g)", #left, tolerance))
  os.exit(0)
end

io.stderr:write(string.format("traces differ (%d difference%s shown, tolerance %g)\n",
  #comparator.differences, #comparator.differences == 1 and "" or "s", tolerance))
for _, diff in ipairs(comparator.differences) do
  io.stderr:write("  " .. diff[1] .. ": " .. format_value(diff[2]) ..
    " != " .. format_value(diff[3]) .. "\n")
end
os.exit(1)
