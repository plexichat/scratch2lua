-- Identifier and stage-list usage scanning for stage-list hoisting.

local M = {}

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
  local s, e = string.find(text, '[A-Za-z_][A-Za-z0-9_]*', pos)
  if s ~= pos then return nil end
  return string.sub(text, pos, e), e + 1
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

local function scan_self(text, counts, assigned)
  local p = 1
  while true do
    local at = string.find(text, 'self.', p, true)
    if not at then break end
    if valid_stage_prev(text, at) then
      local j = at + 5
      local b = string.byte(text, j)
      if b == 108 then
        if string.sub(text, j, j + 4) == 'lists' then
          local k = j + 5
          local c = string.byte(text, k)
          if c == 91 and string.byte(text, k + 1) == 34 then
            local q = string.find(text, '"', k + 2, true)
            if q and string.byte(text, q + 1) == 93 then
              local name = string.sub(text, k + 2, q - 1)
              counts['self_list:' .. name] = (counts['self_list:' .. name] or 0) + 1
              if is_assigned_after(text, q + 2) then assigned['self_list:' .. name] = true end
              p = q + 2
            else
              p = at + 5
            end
          elseif c == 46 then
            local name, k2 = parse_ident_at(text, k + 1)
            if name then
              counts['self_list:' .. name] = (counts['self_list:' .. name] or 0) + 1
              if is_assigned_after(text, k2) then assigned['self_list:' .. name] = true end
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
        if string.sub(text, j, j + 3) == 'vars' then
          local k = j + 4
          local c = string.byte(text, k)
          if c == 95 and string.sub(text, k, k + 3) == '_raw' then
            counts['self_vars'] = (counts['self_vars'] or 0) + 1
            local jr = k + 4
            local br = string.byte(text, jr)
            if br == 91 then
              local close = string.find(text, ']', jr + 1, true)
              if close and is_assigned_after(text, close + 1) then assigned['self_vars_raw'] = true end
            elseif br == 46 then
              local name, k2 = parse_ident_at(text, jr + 1)
              if name and is_assigned_after(text, k2) then assigned['self_vars_raw'] = true end
            end
            p = jr
          elseif c == 91 then
            counts['self_vars'] = (counts['self_vars'] or 0) + 1
            local close = string.find(text, ']', k + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned['self_vars'] = true end
            p = k
          elseif c == 46 then
            counts['self_vars'] = (counts['self_vars'] or 0) + 1
            local name, k2 = parse_ident_at(text, k + 1)
            if name and is_assigned_after(text, k2) then assigned['self_vars'] = true end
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
          counts['self_n'] = (counts['self_n'] or 0) + 1
          local close = string.find(text, ']', j + 2, true)
          if close and is_assigned_after(text, close + 1) then assigned['self_n'] = true end
        elseif c == 46 then
          counts['self_n'] = (counts['self_n'] or 0) + 1
          local name, k2 = parse_ident_at(text, j + 2)
          if name and is_assigned_after(text, k2) then assigned['self_n'] = true end
        end
        p = j + 1
      elseif b == 115 then
        local c = string.byte(text, j + 1)
        if c == 91 or c == 46 then counts['self_s'] = (counts['self_s'] or 0) + 1 end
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
        if c == 108 and string.sub(text, k, k + 4) == 'lists' then
          counts['stage_lists'] = (counts['stage_lists'] or 0) + 1
          local m = k + 5
          local d = string.byte(text, m)
          if d == 91 and string.byte(text, m + 1) == 34 then
            local q = string.find(text, '"', m + 2, true)
            if q and string.byte(text, q + 1) == 93 then
              local name = string.sub(text, m + 2, q - 1)
              counts['stage_list:' .. name] = (counts['stage_list:' .. name] or 0) + 1
              if is_assigned_after(text, q + 2) then assigned['stage_list:' .. name] = true end
              p = q + 2
            else
              p = at + 13
            end
          elseif d == 46 then
            local name, k2 = parse_ident_at(text, m + 1)
            if name then
              counts['stage_list:' .. name] = (counts['stage_list:' .. name] or 0) + 1
              if is_assigned_after(text, k2) then assigned['stage_list:' .. name] = true end
              p = k2
            else
              p = at + 13
            end
          else
            p = at + 13
          end
        elseif c == 118 and string.sub(text, k, k + 3) == 'vars' then
          local m = k + 4
          local d = string.byte(text, m)
          if d == 95 and string.sub(text, m, m + 3) == '_raw' then
            counts['stage_vars'] = (counts['stage_vars'] or 0) + 1
            local jr = m + 4
            local br = string.byte(text, jr)
            if br == 91 then
              local close = string.find(text, ']', jr + 1, true)
              if close and is_assigned_after(text, close + 1) then assigned['stage_vars_raw'] = true end
            elseif br == 46 then
              local name, k2 = parse_ident_at(text, jr + 1)
              if name and is_assigned_after(text, k2) then assigned['stage_vars_raw'] = true end
            end
            p = jr
          elseif d == 91 then
            counts['stage_vars'] = (counts['stage_vars'] or 0) + 1
            local close = string.find(text, ']', m + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned['stage_vars'] = true end
            p = m
          elseif d == 46 then
            counts['stage_vars'] = (counts['stage_vars'] or 0) + 1
            local name, k2 = parse_ident_at(text, m + 1)
            if name and is_assigned_after(text, k2) then assigned['stage_vars'] = true end
            p = m
          else
            p = m
          end
        elseif c == 110 then
          local d = string.byte(text, k + 1)
          if d == 91 then
            counts['stage_n'] = (counts['stage_n'] or 0) + 1
            local close = string.find(text, ']', k + 2, true)
            if close and is_assigned_after(text, close + 1) then assigned['stage_n'] = true end
          elseif d == 46 then
            counts['stage_n'] = (counts['stage_n'] or 0) + 1
            local name, k2 = parse_ident_at(text, k + 2)
            if name and is_assigned_after(text, k2) then assigned['stage_n'] = true end
          else
            local m = k + 1
            while m <= #text do
              local cc = string.byte(text, m)
              if cc == 32 or (cc >= 9 and cc <= 13) then m = m + 1 else break end
            end
            if m <= #text and string.byte(text, m) == 61 then assigned['stage_n'] = true end
          end
          p = k + 1
        elseif c == 115 then
          local d = string.byte(text, k + 1)
          if d == 91 then
            counts['stage_s'] = (counts['stage_s'] or 0) + 1
            local close = string.find(text, ']', k + 2, true)
            if close and is_assigned_after(text, close + 1) then assigned['stage_s'] = true end
          elseif d == 46 then
            counts['stage_s'] = (counts['stage_s'] or 0) + 1
            local name, k2 = parse_ident_at(text, k + 2)
            if name and is_assigned_after(text, k2) then assigned['stage_s'] = true end
          end
          p = k + 1
        else
          p = at + 13
        end
      else
        if b ~= nil and not ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or
            (b >= 97 and b <= 122) or b == 95 or b == 46 or b == 91) then
          counts['stage'] = (counts['stage'] or 0) + 1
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
      if b == 108 and string.sub(text, j, j + 4) == 'lists' then
        counts['own_lists'] = (counts['own_lists'] or 0) + 1
        local k = j + 5
        local c = string.byte(text, k)
        if c == 91 and string.byte(text, k + 1) == 34 then
          local q = string.find(text, '"', k + 2, true)
          if q and string.byte(text, q + 1) == 93 then
            local name = string.sub(text, k + 2, q - 1)
            counts['own_list:' .. name] = (counts['own_list:' .. name] or 0) + 1
            if is_assigned_after(text, q + 2) then assigned['own_list:' .. name] = true end
            p = q + 2
          else
            p = at + 6
          end
        elseif c == 46 then
          local name, k2 = parse_ident_at(text, k + 1)
          if name then
            counts['own_list:' .. name] = (counts['own_list:' .. name] or 0) + 1
            if is_assigned_after(text, k2) then assigned['own_list:' .. name] = true end
            p = k2
          else
            p = at + 6
          end
        else
          p = at + 6
        end
      elseif b == 118 and string.sub(text, j, j + 3) == 'vars' then
        local k = j + 4
        local c = string.byte(text, k)
        if c == 95 and string.sub(text, k, k + 3) == '_raw' then
          counts['own_vars'] = (counts['own_vars'] or 0) + 1
          local jr = k + 4
          local br = string.byte(text, jr)
          if br == 91 then
            local close = string.find(text, ']', jr + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned['own_vars_raw'] = true end
          elseif br == 46 then
            local name, k2 = parse_ident_at(text, jr + 1)
            if name and is_assigned_after(text, k2) then assigned['own_vars_raw'] = true end
          end
          p = jr
        elseif c == 91 then
          counts['own_vars'] = (counts['own_vars'] or 0) + 1
          local close = string.find(text, ']', k + 1, true)
          if close and is_assigned_after(text, close + 1) then assigned['own_vars'] = true end
          p = k
        elseif c == 46 then
          counts['own_vars'] = (counts['own_vars'] or 0) + 1
          local name, k2 = parse_ident_at(text, k + 1)
          if name and is_assigned_after(text, k2) then assigned['own_vars'] = true end
          p = k
        else
          p = k
        end
      elseif b == 110 then
        local c = string.byte(text, j + 1)
        if c == 91 or c == 46 then counts['own_n'] = (counts['own_n'] or 0) + 1 end
        p = j + 1
      elseif b == 115 then
        local c = string.byte(text, j + 1)
        if c == 91 or c == 46 then counts['own_s'] = (counts['own_s'] or 0) + 1 end
        p = j + 1
      else
        p = at + 6
      end
    else
      p = at + 6
    end
  end
end

function M.scan_code(text, counts, assigned, uses_stage)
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
    if string.find(text, '[^%w_%.]stage%.') or string.find(text, '^stage%.') then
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

return M
