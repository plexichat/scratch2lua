-- Initial numeric/finite/string state of list literal items.

local S = require("s2l_state")
local emit_util = S.emit_util
local trim = emit_util.trim

local M = {}

local byte = string.byte
local type = type
local tonumber = tonumber
local seen_generation = {}
local generation = 0

local function fast_trim(text)
  local n = #text
  if n == 0 then return '' end
  if byte(text, 1) > 32 and byte(text, n) > 32 then return text end
  return trim(text)
end

local function parse_js_number(stripped)
  if stripped == '' then return 0 end
  local n = #stripped
  local i = 1
  local c = byte(stripped, i)
  if c == 43 or c == 45 then i = i + 1 end
  local digits = 0
  while i <= n do
    c = byte(stripped, i)
    if c >= 48 and c <= 57 then
      digits = digits + 1
      i = i + 1
    else
      break
    end
  end
  if i <= n and byte(stripped, i) == 46 then
    i = i + 1
    while i <= n do
      c = byte(stripped, i)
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
    c = byte(stripped, i)
    if c == 101 or c == 69 then
      i = i + 1
      if i <= n then
        c = byte(stripped, i)
        if c == 43 or c == 45 then i = i + 1 end
      end
      local exp_digits = 0
      while i <= n do
        c = byte(stripped, i)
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

function M.list_states(items, list_scan, string_cache, cache_count)
  if #items == 0 then
    return 'empty', 'empty', 'empty', 'empty', 'empty', cache_count
  end
  local numeric_state, number_state, finite_state
  if list_scan then
    numeric_state, number_state, finite_state = list_scan(items)
  end
  if numeric_state then
    return numeric_state, number_state, finite_state, 'nonstring', 'nonstring', cache_count
  end
  local string_state, nonnum_string_state = 'string', 'string'
  numeric_state, number_state, finite_state = 'numeric', 'number', 'finite'
  local inf, ninf = math.huge, -math.huge
  generation = generation + 1
  local gen = generation
  local n = #items
  local seen = seen_generation
  local relaxed = false
  local last_item = {}
  for i = 1, n do
    local item = items[i]
    if item ~= last_item then
      last_item = item
      local kind = type(item)
      local changed = false
      if kind == 'string' then
        local skip = false
        if relaxed then
          local first = byte(item, 1)
          if first ~= nil and first > 32 and
              not ((first >= 48 and first <= 57) or first == 43 or first == 45 or
                first == 46 or first == 73) then
            skip = true
          end
        end
        if not skip and seen[item] ~= gen then
          seen[item] = gen
          if number_state ~= 'nonnumber' then
            number_state = 'nonnumber'
            changed = true
          end
          if nonnum_string_state ~= 'nonstring' and item ~= '' then
            local first = byte(item, 1)
            if (first >= 48 and first <= 57) or first == 73 or first == 43 or
                first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13) then
              nonnum_string_state = 'nonstring'
              changed = true
            end
          end
          if numeric_state ~= 'nonnumeric' or finite_state ~= 'nonfinite' then
            local cached = string_cache[item]
            local numeric_ok, finite_ok
            if cached ~= nil then
              numeric_ok = cached == 1 or cached == 3
              finite_ok = cached >= 2
            else
              local first = byte(item, 1)
              if first ~= nil and first > 32 and
                  not ((first >= 48 and first <= 57) or first == 43 or first == 45 or
                    first == 46 or first == 73) then
                numeric_ok = false
                finite_ok = true
              else
                local stripped = fast_trim(item)
                local number = parse_js_number(stripped)
                numeric_ok = stripped ~= '' and number ~= nil
                if number ~= nil then
                  finite_ok = number == number and number ~= inf and number ~= ninf
                else
                  finite_ok = stripped ~= 'Infinity' and stripped ~= '+Infinity' and
                    stripped ~= '-Infinity'
                end
              end
              if cache_count < 4096 then
                string_cache[item] = (numeric_ok and 1 or 0) + (finite_ok and 2 or 0)
                cache_count = cache_count + 1
              end
            end
            if numeric_state ~= 'nonnumeric' and not numeric_ok then
              numeric_state = 'nonnumeric'
              changed = true
            end
            if finite_state ~= 'nonfinite' and not finite_ok then
              finite_state = 'nonfinite'
              changed = true
            end
          end
        end
      elseif kind == 'number' then
        if string_state ~= 'nonstring' then
          string_state, nonnum_string_state = 'nonstring', 'nonstring'
          changed = true
        end
        if finite_state ~= 'nonfinite' and item - item ~= 0 then
          finite_state = 'nonfinite'
          changed = true
        end
      else
        string_state, nonnum_string_state = 'nonstring', 'nonstring'
        numeric_state = 'nonnumeric'
        number_state = 'nonnumber'
        finite_state = 'nonfinite'
        changed = true
      end
      if changed then
        if numeric_state == 'nonnumeric' and number_state == 'nonnumber' and
            finite_state == 'nonfinite' and string_state == 'nonstring' and
            nonnum_string_state == 'nonstring' then
          break
        end
        relaxed = number_state == 'nonnumber' and numeric_state == 'nonnumeric' and
          finite_state == 'finite' and string_state == 'string' and
          nonnum_string_state == 'string'
      end
    end
  end
  return numeric_state, number_state, finite_state, string_state,
    nonnum_string_state, cache_count
end

return M
