-- Identifier and stage-list usage scanning for stage-list hoisting.

local util = require("s2l_util")
local sanitize_identifier = util.sanitize_identifier

local M = {}

local function is_word_byte(b)
  return b ~= nil and ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or
    (b >= 97 and b <= 122) or b == 95)
end

local function is_ident_start(b)
  return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95)
end

local function is_assigned_after(text, pos)
  local n = #text
  while pos <= n do
    local b = string.byte(text, pos)
    if b == 32 or (b >= 9 and b <= 13) then pos = pos + 1 else break end
  end
  if pos <= n and string.byte(text, pos) == 61 then
    local nextb = string.byte(text, pos + 1)
    return nextb ~= nil and nextb ~= 61
  end
  return false
end

local function parse_ident_at(text, pos)
  if not is_ident_start(string.byte(text, pos)) then return nil end
  local n = #text
  local e = pos + 1
  while e <= n and is_word_byte(string.byte(text, e)) do e = e + 1 end
  return string.sub(text, pos, e - 1), e
end

local function valid_stage_prev(text, at)
  if at == 1 then return true end
  local c = string.byte(text, at - 1)
  return not ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
    (c >= 97 and c <= 122) or c == 95 or c == 46)
end

local function find_token(text, token, from)
  local p = from
  while true do
    local at = string.find(text, token, p, true)
    if not at then return nil end
    if valid_stage_prev(text, at) then return at end
    p = at + #token
  end
end

local function has_own_stage(text)
  local p = 1
  while true do
    local at = string.find(text, 'stage.', p, true)
    if not at then return false end
    if at == 1 then return true end
    local c = string.byte(text, at - 1)
    if not ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
        (c >= 97 and c <= 122) or c == 95 or c == 46) then
      return true
    end
    p = at + 6
  end
end

local function scan_self(text, counts, assigned)
  local p = 1
  while true do
    local at = string.find(text, 'self.', p, true)
    if not at then break end
    if valid_stage_prev(text, at) then
      local j = at + 5
      local b = string.byte(text, j)
      if b == 108 then
        if string.byte(text, j + 1) == 105 and string.byte(text, j + 2) == 115 and
            string.byte(text, j + 3) == 116 and string.byte(text, j + 4) == 115 then
          local k = j + 5
          local c = string.byte(text, k)
          if c == 91 and string.byte(text, k + 1) == 34 then
            local q = string.find(text, '"', k + 2, true)
            if q and string.byte(text, q + 1) == 93 then
              local key = 'self_list:' .. string.sub(text, k + 2, q - 1)
              counts[key] = (counts[key] or 0) + 1
              if is_assigned_after(text, q + 2) then assigned[key] = true end
              p = q + 2
            else
              p = at + 5
            end
          elseif c == 46 then
            local name, k2 = parse_ident_at(text, k + 1)
            if name then
              local key = 'self_list:' .. name
              counts[key] = (counts[key] or 0) + 1
              if is_assigned_after(text, k2) then assigned[key] = true end
              p = k2
            else
              p = at + 5
            end
          else
            p = at + 5
          end
        else
          p = at + 5
        end
      elseif b == 118 then
        if string.byte(text, j + 1) == 97 and string.byte(text, j + 2) == 114 and
            string.byte(text, j + 3) == 115 then
          local k = j + 4
          local c = string.byte(text, k)
          if c == 95 and string.byte(text, k + 1) == 114 and
              string.byte(text, k + 2) == 97 and string.byte(text, k + 3) == 119 then
            counts.self_vars = (counts.self_vars or 0) + 1
            local jr = k + 4
            local br = string.byte(text, jr)
            if br == 91 then
              local close = string.find(text, ']', jr + 1, true)
              if close and is_assigned_after(text, close + 1) then assigned.self_vars_raw = true end
            elseif br == 46 then
              local name, k2 = parse_ident_at(text, jr + 1)
              if name and is_assigned_after(text, k2) then assigned.self_vars_raw = true end
            end
            p = jr
          elseif c == 91 then
            counts.self_vars = (counts.self_vars or 0) + 1
            local close = string.find(text, ']', k + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned.self_vars = true end
            p = k
          elseif c == 46 then
            counts.self_vars = (counts.self_vars or 0) + 1
            local name, k2 = parse_ident_at(text, k + 1)
            if name and is_assigned_after(text, k2) then assigned.self_vars = true end
            p = k
          else
            p = k
          end
        else
          p = at + 5
        end
      elseif b == 110 then
        local c = string.byte(text, j + 1)
        if c == 91 then
          counts.self_n = (counts.self_n or 0) + 1
          local close = string.find(text, ']', j + 2, true)
          if close and is_assigned_after(text, close + 1) then assigned.self_n = true end
        elseif c == 46 then
          counts.self_n = (counts.self_n or 0) + 1
          local name, k2 = parse_ident_at(text, j + 2)
          if name and is_assigned_after(text, k2) then assigned.self_n = true end
        end
        p = j + 1
      elseif b == 115 then
        local c = string.byte(text, j + 1)
        if c == 91 or c == 46 then counts.self_s = (counts.self_s or 0) + 1 end
        p = j + 1
      else
        p = at + 5
      end
    else
      p = at + 5
    end
  end
end

local function scan_scratch_stage(text, counts, assigned)
  local p = 1
  while true do
    local at = string.find(text, 'scratch.stage', p, true)
    if not at then break end
    if valid_stage_prev(text, at) then
      local j = at + 13
      local b = string.byte(text, j)
      if b == 46 then
        local k = j + 1
        local c = string.byte(text, k)
        if c == 108 and string.byte(text, k + 1) == 105 and string.byte(text, k + 2) == 115 and
            string.byte(text, k + 3) == 116 and string.byte(text, k + 4) == 115 then
          counts.stage_lists = (counts.stage_lists or 0) + 1
          local m = k + 5
          local d = string.byte(text, m)
          if d == 91 and string.byte(text, m + 1) == 34 then
            local q = string.find(text, '"', m + 2, true)
            if q and string.byte(text, q + 1) == 93 then
              local key = 'stage_list:' .. string.sub(text, m + 2, q - 1)
              counts[key] = (counts[key] or 0) + 1
              if is_assigned_after(text, q + 2) then assigned[key] = true end
              p = q + 2
            else
              p = at + 13
            end
          elseif d == 46 then
            local name, k2 = parse_ident_at(text, m + 1)
            if name then
              local key = 'stage_list:' .. name
              counts[key] = (counts[key] or 0) + 1
              if is_assigned_after(text, k2) then assigned[key] = true end
              p = k2
            else
              p = at + 13
            end
          else
            p = at + 13
          end
        elseif c == 118 and string.byte(text, k + 1) == 97 and
            string.byte(text, k + 2) == 114 and string.byte(text, k + 3) == 115 then
          local m = k + 4
          local d = string.byte(text, m)
          if d == 95 and string.byte(text, m + 1) == 114 and
              string.byte(text, m + 2) == 97 and string.byte(text, m + 3) == 119 then
            counts.stage_vars = (counts.stage_vars or 0) + 1
            local jr = m + 4
            local br = string.byte(text, jr)
            if br == 91 then
              local close = string.find(text, ']', jr + 1, true)
              if close and is_assigned_after(text, close + 1) then assigned.stage_vars_raw = true end
            elseif br == 46 then
              local name, k2 = parse_ident_at(text, jr + 1)
              if name and is_assigned_after(text, k2) then assigned.stage_vars_raw = true end
            end
            p = jr
          elseif d == 91 then
            counts.stage_vars = (counts.stage_vars or 0) + 1
            local close = string.find(text, ']', m + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned.stage_vars = true end
            p = m
          elseif d == 46 then
            counts.stage_vars = (counts.stage_vars or 0) + 1
            local name, k2 = parse_ident_at(text, m + 1)
            if name and is_assigned_after(text, k2) then assigned.stage_vars = true end
            p = m
          else
            p = m
          end
        elseif c == 110 then
          local d = string.byte(text, k + 1)
          if d == 91 then
            counts.stage_n = (counts.stage_n or 0) + 1
            local close = string.find(text, ']', k + 2, true)
            if close and is_assigned_after(text, close + 1) then assigned.stage_n = true end
          elseif d == 46 then
            counts.stage_n = (counts.stage_n or 0) + 1
            local name, k2 = parse_ident_at(text, k + 2)
            if name and is_assigned_after(text, k2) then assigned.stage_n = true end
          else
            local m = k + 1
            while m <= #text do
              local cc = string.byte(text, m)
              if cc == 32 or (cc >= 9 and cc <= 13) then m = m + 1 else break end
            end
            if m <= #text and string.byte(text, m) == 61 then assigned.stage_n = true end
          end
          p = k + 1
        elseif c == 115 then
          local d = string.byte(text, k + 1)
          if d == 91 then
            counts.stage_s = (counts.stage_s or 0) + 1
            local close = string.find(text, ']', k + 2, true)
            if close and is_assigned_after(text, close + 1) then assigned.stage_s = true end
          elseif d == 46 then
            counts.stage_s = (counts.stage_s or 0) + 1
            local name, k2 = parse_ident_at(text, k + 2)
            if name and is_assigned_after(text, k2) then assigned.stage_s = true end
          end
          p = k + 1
        else
          p = at + 13
        end
      else
        if b ~= nil and not ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or
            (b >= 97 and b <= 122) or b == 95 or b == 46 or b == 91) then
          counts.stage = (counts.stage or 0) + 1
        end
        p = at + 13
      end
    else
      p = at + 13
    end
  end
end

local function scan_own_stage(text, counts, assigned)
  local p = 1
  while true do
    local at = string.find(text, 'stage.', p, true)
    if not at then break end
    if valid_stage_prev(text, at) then
      local j = at + 6
      local b = string.byte(text, j)
      if b == 108 and string.byte(text, j + 1) == 105 and string.byte(text, j + 2) == 115 and
          string.byte(text, j + 3) == 116 and string.byte(text, j + 4) == 115 then
        counts.own_lists = (counts.own_lists or 0) + 1
        local k = j + 5
        local c = string.byte(text, k)
        if c == 91 and string.byte(text, k + 1) == 34 then
          local q = string.find(text, '"', k + 2, true)
          if q and string.byte(text, q + 1) == 93 then
            local key = 'own_list:' .. string.sub(text, k + 2, q - 1)
            counts[key] = (counts[key] or 0) + 1
            if is_assigned_after(text, q + 2) then assigned[key] = true end
            p = q + 2
          else
            p = at + 6
          end
        elseif c == 46 then
          local name, k2 = parse_ident_at(text, k + 1)
          if name then
            local key = 'own_list:' .. name
            counts[key] = (counts[key] or 0) + 1
            if is_assigned_after(text, k2) then assigned[key] = true end
            p = k2
          else
            p = at + 6
          end
        else
          p = at + 6
        end
      elseif b == 118 and string.byte(text, j + 1) == 97 and
          string.byte(text, j + 2) == 114 and string.byte(text, j + 3) == 115 then
        local k = j + 4
        local c = string.byte(text, k)
        if c == 95 and string.byte(text, k + 1) == 114 and
            string.byte(text, k + 2) == 97 and string.byte(text, k + 3) == 119 then
          counts.own_vars = (counts.own_vars or 0) + 1
          local jr = k + 4
          local br = string.byte(text, jr)
          if br == 91 then
            local close = string.find(text, ']', jr + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned.own_vars_raw = true end
          elseif br == 46 then
            local name, k2 = parse_ident_at(text, jr + 1)
            if name and is_assigned_after(text, k2) then assigned.own_vars_raw = true end
          end
          p = jr
        elseif c == 91 then
          counts.own_vars = (counts.own_vars or 0) + 1
          local close = string.find(text, ']', k + 1, true)
          if close and is_assigned_after(text, close + 1) then assigned.own_vars = true end
          p = k
        elseif c == 46 then
          counts.own_vars = (counts.own_vars or 0) + 1
          local name, k2 = parse_ident_at(text, k + 1)
          if name and is_assigned_after(text, k2) then assigned.own_vars = true end
          p = k
        else
          p = k
        end
      elseif b == 110 then
        local c = string.byte(text, j + 1)
        if c == 91 or c == 46 then counts.own_n = (counts.own_n or 0) + 1 end
        p = j + 1
      elseif b == 115 then
        local c = string.byte(text, j + 1)
        if c == 91 or c == 46 then counts.own_s = (counts.own_s or 0) + 1 end
        p = j + 1
      else
        p = at + 6
      end
    else
      p = at + 6
    end
  end
end

local function scan_code(text, counts, assigned, uses_stage)
  local has_self = string.find(text, 'self', 1, true)
  local has_stage = string.find(text, 'stage', 1, true)
  if not has_self and not has_stage then
    return uses_stage
  end
  if has_self and string.find(text, 'self.', 1, true) then
    scan_self(text, counts, assigned)
  end
  if has_stage then
    if string.find(text, 'scratch.stage', 1, true) then
      scan_scratch_stage(text, counts, assigned)
    end
    if has_own_stage(text) then
      scan_own_stage(text, counts, assigned)
    end
  end
  if not uses_stage and has_stage then
    local p = 1
    while true do
      local at = find_token(text, 'stage', p)
      if not at then break end
      local nextb = string.byte(text, at + 5)
      if nextb == nil then
        uses_stage = true
        break
      end
      local next_ok = not ((nextb >= 48 and nextb <= 57) or (nextb >= 65 and nextb <= 90) or
        (nextb >= 97 and nextb <= 122) or nextb == 95)
      if next_ok then
        if at == 1 then
          uses_stage = true
          break
        end
        local prev = string.byte(text, at - 1)
        local prev_ok = not ((prev >= 48 and prev <= 57) or (prev >= 65 and prev <= 90) or
          (prev >= 97 and prev <= 122) or prev == 95 or prev == 46 or prev == 58)
        if prev_ok then
          uses_stage = true
          break
        end
      end
      p = at + 5
    end
  end
  return uses_stage
end

M.scan_code = scan_code

-- -- taken identifier collection ---------------------------------------------

local function list_spans(line)
  local spans = {}
  local fallback = false
  local n = #line
  local pos = 1
  while true do
    local s = string.find(line, '.lists["', pos, true)
    if not s then break end
    local e = string.find(line, '"]', s + 8, true)
    if not e then break end
    local after = e + 2
    if after <= n then
      local c = string.byte(line, after)
      if (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
          (c >= 97 and c <= 122) or c == 95 then
        fallback = true
        break
      end
    end
    spans[#spans + 1] = { s, e + 1 }
    pos = e + 2
  end
  return spans, fallback
end

local function in_spans(spans, at)
  for i = 1, #spans do
    local span = spans[i]
    if at >= span[1] and at <= span[2] then return true end
  end
  return false
end

local function mark_name(name, taken, wanted)
  if wanted[name] then
    taken[name] = true
    return
  end
  local n = #name
  local i = n
  while i > 0 do
    local b = string.byte(name, i)
    if b >= 48 and b <= 57 then i = i - 1 else break end
  end
  if i < n and i >= 1 and string.byte(name, i) == 95 and
      wanted[string.sub(name, 1, i - 1)] then
    taken[name] = true
  end
end

local function process_fallback_line(line, taken, wanted)
  local idents = line:gsub('%.lists%["[^"]*"%]', '')
  for name in idents:gmatch('[%.:]?[A-Za-z_][A-Za-z0-9_]*') do
    local first = string.byte(name)
    if first ~= 46 and first ~= 58 then mark_name(name, taken, wanted) end
  end
end

function M.collect_taken_names(lines, masked_lines, taken, bases)
  local wanted = {}
  local wanted_list = {}
  for i = 1, #bases do
    local base = bases[i]
    if not wanted[base] then
      wanted[base] = true
      wanted_list[#wanted_list + 1] = base
    end
  end
  if #wanted_list == 0 then return end
  local blob = table.concat(masked_lines, '\n')
  local n = #blob
  local offsets, line_info
  local function locate(at)
    if not offsets then
      offsets = { 1 }
      local count = #lines
      for i = 1, count do
        offsets[i + 1] = offsets[i] + #masked_lines[i] + 1
      end
    end
    local lo, hi = 1, #lines
    while lo < hi do
      local mid = (lo + hi + 1) // 2
      if offsets[mid] <= at then lo = mid else hi = mid - 1 end
    end
    return lo, offsets[lo]
  end
  for wi = 1, #wanted_list do
    local base = wanted_list[wi]
    local blen = #base
    local pos = 1
    while true do
      local at = string.find(blob, base, pos, true)
      if not at then break end
      pos = at + blen
      local prev = at > 1 and string.byte(blob, at - 1) or nil
      if not (prev and ((prev >= 65 and prev <= 90) or (prev >= 97 and prev <= 122) or
          prev == 95 or prev == 46 or prev == 58)) then
        local after = at + blen
        local rb = after <= n and string.byte(blob, after) or nil
        local tok_end
        if rb == nil or not is_word_byte(rb) then
          tok_end = after - 1
        elseif rb == 95 then
          local j = after + 1
          local d = j <= n and string.byte(blob, j) or nil
          if d and d >= 48 and d <= 57 then
            j = j + 1
            while j <= n do
              local b = string.byte(blob, j)
              if b >= 48 and b <= 57 then j = j + 1 else break end
            end
            local eb = j <= n and string.byte(blob, j) or nil
            if eb == nil or not is_word_byte(eb) then tok_end = j - 1 end
          end
        end
        if tok_end then
          local index, line_start = locate(at)
          local line = masked_lines[index]
          local info = line_info and line_info[index]
          if info == nil then
            if string.find(line, '.lists["', 1, true) then
              local spans, fallback = list_spans(line)
              if fallback then
                process_fallback_line(line, taken, wanted)
                info = true
              else
                info = spans
              end
            else
              info = false
            end
            line_info = line_info or {}
            line_info[index] = info
          end
          if info ~= true then
            local ok = info == false or not in_spans(info, at - line_start + 1)
            if ok then
              if tok_end == after - 1 then
                taken[base] = true
              else
                taken[string.sub(blob, at, tok_end)] = true
              end
            end
          end
        end
      end
    end
  end
end

-- -- stage-list hoisting ------------------------------------------------------

local function is_own_boundary(text, at)
  if at == 1 then return true end
  local c = string.byte(text, at - 1)
  return not ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
    (c >= 97 and c <= 122) or c == 95 or c == 46)
end

local function replace_plain(text, needle, replacement)
  local at = string.find(text, needle, 1, true)
  if not at then return text end
  local out, last, n = {}, 1, #text
  local nlen = #needle
  while at do
    if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
    out[#out + 1] = replacement
    last = at + nlen
    at = string.find(text, needle, last, true)
  end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

local function replace_delim(text, needle, replacement)
  local at = string.find(text, needle, 1, true)
  if not at then return text end
  local out, last, n, nlen = {}, 1, #text, #needle
  local changed = false
  while at do
    local dpos = at + nlen
    local d = string.byte(text, dpos)
    if d == 91 or d == 46 then
      if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
      out[#out + 1] = replacement
      out[#out + 1] = string.sub(text, dpos, dpos)
      last = dpos + 1
      changed = true
      at = string.find(text, needle, last, true)
    else
      at = string.find(text, needle, at + 1, true)
    end
  end
  if not changed then return text end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

local function replace_own_plain(text, needle, replacement)
  local at = string.find(text, needle, 1, true)
  if not at then return text end
  local out, last, n, nlen = {}, 1, #text, #needle
  local changed = false
  while at do
    if is_own_boundary(text, at) then
      if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
      out[#out + 1] = replacement
      last = at + nlen
      changed = true
      at = string.find(text, needle, last, true)
    else
      at = string.find(text, needle, at + 1, true)
    end
  end
  if not changed then return text end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

local function replace_own_delim(text, needle, replacement)
  local at = string.find(text, needle, 1, true)
  if not at then return text end
  local out, last, n, nlen = {}, 1, #text, #needle
  local changed = false
  while at do
    local dpos = at + nlen
    local d = string.byte(text, dpos)
    if (d == 91 or d == 46) and is_own_boundary(text, at) then
      if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
      out[#out + 1] = replacement
      out[#out + 1] = string.sub(text, dpos, dpos)
      last = dpos + 1
      changed = true
      at = string.find(text, needle, last, true)
    else
      at = string.find(text, needle, at + 1, true)
    end
  end
  if not changed then return text end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

local function replace_list_quoted(text, prefix, ids, key_prefix, boundary)
  local plen = #prefix
  local at = string.find(text, prefix, 1, true)
  if not at then return text end
  local out, last, n = {}, 1, #text
  local changed = false
  local pos = 1
  while at do
    local ok = not boundary or is_own_boundary(text, at)
    local q = string.find(text, '"]', at + plen, true)
    if ok and q then
      local name = string.sub(text, at + plen, q - 1)
      local id = ids[key_prefix .. name]
      if id then
        if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
        out[#out + 1] = id
        last = q + 2
        changed = true
      end
      pos = q + 2
      at = string.find(text, prefix, pos, true)
    else
      pos = at + 1
      at = string.find(text, prefix, pos, true)
    end
  end
  if not changed then return text end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

local function replace_list_dotted(text, prefix, ids, key_prefix, boundary)
  local plen = #prefix
  local at = string.find(text, prefix, 1, true)
  if not at then return text end
  local out, last, n = {}, 1, #text
  local changed = false
  while at do
    local ok = not boundary or is_own_boundary(text, at)
    local name, k2 = parse_ident_at(text, at + plen)
    if ok and name then
      local id = ids[key_prefix .. name]
      if id then
        if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
        out[#out + 1] = id
        last = k2
        changed = true
      end
      at = string.find(text, prefix, k2, true)
    else
      at = string.find(text, prefix, at + 1, true)
    end
  end
  if not changed then return text end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

local function replace_scratch_stage(text, replacement)
  local needle = 'scratch.stage'
  local nlen = #needle
  local at = string.find(text, needle, 1, true)
  if not at then return text end
  local out, last, n = {}, 1, #text
  local changed = false
  while at do
    local j = at + nlen
    local b = j <= n and string.byte(text, j) or nil
    if b == nil or not (is_word_byte(b) or b == 46 or b == 91) then
      if at > last then out[#out + 1] = string.sub(text, last, at - 1) end
      out[#out + 1] = replacement
      last = j
      changed = true
    end
    at = string.find(text, needle, j, true)
  end
  if not changed then return text end
  if last <= n then out[#out + 1] = string.sub(text, last) end
  return table.concat(out)
end

M.has_own_stage = has_own_stage
M.replace_plain = replace_plain
M.replace_delim = replace_delim
M.replace_own_plain = replace_own_plain
M.replace_own_delim = replace_own_delim
M.replace_list_quoted = replace_list_quoted
M.replace_list_dotted = replace_list_dotted
M.replace_scratch_stage = replace_scratch_stage

return M
