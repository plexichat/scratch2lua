-- Bind helper and math function references used repeatedly inside one emitted
-- function to function locals, so each call is a register read instead of
-- GETUPVAL or a table field lookup.  The module-level helper aliases inserted
-- by helper_defs.decorate stay the outer bindings; these locals cache them at
-- function entry.

local helper_defs = require("s2l_helper_defs")
local HELPER_BY_LEN = helper_defs.helper_by_len
local find_spans = helper_defs.find_spans

local M = {}

local THRESHOLD = 2

local MATH_CALLS = {
  abs = true, acos = true, asin = true, atan = true, ceil = true, cos = true,
  exp = true, floor = true, log = true, max = true, min = true, sin = true,
  sqrt = true, tan = true,
}

local function identifier_set(text)
  local used = {}
  for name in string.gmatch(text, '[A-Za-z_][A-Za-z0-9_]*') do
    used[name] = true
  end
  return used
end

local function in_span(spans, index, position)
  while index <= #spans and spans[index][2] < position do
    index = index + 1
  end
  local span = spans[index]
  return span ~= nil and position >= span[1] and position <= span[2], index
end

local function math_calls(text)
  local spans = find_spans(text)
  local span_index = 1
  local matches = {}
  local counts = {}
  for position, name in string.gmatch(text, '()math%.([A-Za-z_][A-Za-z0-9_]*)%(') do
    local inside, next_index = in_span(spans, span_index, position)
    span_index = next_index
    local before = position > 1 and string.byte(text, position - 1) or 0
    local blocked = inside or (before >= 48 and before <= 57) or
      (before >= 65 and before <= 90) or (before >= 97 and before <= 122) or
      before == 95 or before == 46 or before == 58
    if not blocked and MATH_CALLS[name] then
      matches[#matches + 1] = { pos = position, name = name }
      counts[name] = (counts[name] or 0) + 1
    end
  end
  return matches, counts
end

-- `body` is the function body lines without the header and closing `end`;
-- `indent` is the body indentation string; `params` optionally names the
-- function's parameters so a parameter that shadows a helper is never cached
-- against itself.  `nan_temps` lists function-scoped temporaries allocated by
-- the expression emitter that need their declaration at function entry.
function M.insert(body, indent, params, nan_temps)
  if #body == 0 then return body end
  local text = table.concat(body, "\n")
  local counts = {}
  if string.find(text, "(", 1, true) then
    counts = helper_defs.scan_bare_call_counts(text, HELPER_BY_LEN)
  end
  local helper_names = {}
  for name, count in pairs(counts) do
    if count >= THRESHOLD and not (params and params[name]) then
      helper_names[#helper_names + 1] = name
    end
  end
  table.sort(helper_names)
  local matches, math_counts = math_calls(text)
  local used = identifier_set(text)
  if params then
    for name in pairs(params) do used[name] = true end
  end
  local math_aliases, math_lines = {}, {}
  local math_names = {}
  for name, count in pairs(math_counts) do
    if count >= THRESHOLD and not (params and params["math"]) then
      math_names[#math_names + 1] = name
    end
  end
  table.sort(math_names)
  for _, name in ipairs(math_names) do
    local base = "math_" .. name
    local alias = base
    local suffix = 2
    while used[alias] do
      alias = base .. "_" .. suffix
      suffix = suffix + 1
    end
    used[alias] = true
    math_aliases[name] = alias
    math_lines[#math_lines + 1] = indent .. "local " .. alias .. " = math." .. name
  end
  local temp_names = nan_temps and #nan_temps > 0 and nan_temps or nil
  if #helper_names == 0 and #math_lines == 0 and temp_names == nil then
    return body
  end
  local out = {}
  for _, name in ipairs(helper_names) do
    out[#out + 1] = indent .. "local " .. name .. " = " .. name
  end
  for _, line in ipairs(math_lines) do out[#out + 1] = line end
  if temp_names then
    out[#out + 1] = indent .. "local " .. table.concat(temp_names, ", ")
  end
  if #matches > 0 and next(math_aliases) ~= nil then
    local match_index = 1
    local offset = 0
    for _, line in ipairs(body) do
      local line_start = offset + 1
      local line_end = offset + #line
      local pieces = {}
      local last = line_start
      while match_index <= #matches and matches[match_index].pos <= line_end do
        local match = matches[match_index]
        local alias = math_aliases[match.name]
        if alias and match.pos >= line_start then
          pieces[#pieces + 1] = string.sub(text, last, match.pos - 1)
          pieces[#pieces + 1] = alias .. "("
          last = match.pos + 6 + #match.name
        end
        match_index = match_index + 1
      end
      pieces[#pieces + 1] = string.sub(text, last, line_end)
      out[#out + 1] = table.concat(pieces)
      offset = line_end + 1
    end
  else
    for _, line in ipairs(body) do out[#out + 1] = line end
  end
  return out
end

return M
