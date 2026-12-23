-- Identifier and stage-list usage scanning for stage-list hoisting.

local M = {}

local function is_ident_start_byte(c)
  return c ~= nil and ((c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95)
end

local function is_ident_char_byte(c)
  return c ~= nil and ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
    (c >= 97 and c <= 122) or c == 95)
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
  if not is_ident_start_byte(string.byte(text, pos)) then return nil end
  local k = pos + 1
  while is_ident_char_byte(string.byte(text, k)) do k = k + 1 end
  return string.sub(text, pos, k - 1), k
end

local function valid_stage_prev(text, at)
  if at == 1 then return true end
  local c = string.byte(text, at - 1)
  return not ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or
    (c >= 97 and c <= 122) or c == 95 or c == 46)
end

function M.scan_code(text, bump, assigned, uses_stage)
  local has_self = string.find(text, 'self', 1, true)
  local has_stage = string.find(text, 'stage', 1, true)
  if not has_self and not has_stage then
    return uses_stage
  end
  if has_self then
    if string.find(text, 'self.lists', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'self.lists', p, true)
        if not at then break end
        local j = at + 10
        local b = string.byte(text, j)
        if b == 91 and string.byte(text, j + 1) == 34 then
          local q = string.find(text, '"', j + 2, true)
          if q and string.byte(text, q + 1) == 93 then
            local name = string.sub(text, j + 2, q - 1)
            bump('self_list:' .. name)
            if is_assigned_after(text, q + 2) then assigned['self_list:' .. name] = true end
            p = q + 2
          else
            p = at + 10
          end
        elseif b == 46 then
          local name, k = parse_ident_at(text, j + 1)
          if name then
            bump('self_list:' .. name)
            if is_assigned_after(text, k) then assigned['self_list:' .. name] = true end
            p = k
          else
            p = at + 10
          end
        else
          p = at + 10
        end
      end
    end
    if string.find(text, 'self.vars', 1, true) then
      if string.find(text, 'self.vars_raw', 1, true) then
        local p = 1
        while true do
          local at = string.find(text, 'self.vars_raw', p, true)
          if not at then break end
          bump('self_vars')
          local j = at + 13
          if string.byte(text, j) == 91 then
            local close = string.find(text, ']', j + 1, true)
            if close and is_assigned_after(text, close + 1) then
              assigned['self_vars_raw'] = true
            end
          end
          p = j
        end
      end
      local p = 1
      while true do
        local at = string.find(text, 'self.vars', p, true)
        if not at then break end
        local j = at + 9
        local b = string.byte(text, j)
        if b == 91 then
          bump('self_vars')
          local close = string.find(text, ']', j + 1, true)
          if close and is_assigned_after(text, close + 1) then
            assigned['self_vars'] = true
          end
        elseif b == 46 then
          bump('self_vars')
          local name, k = parse_ident_at(text, j + 1)
          if name and is_assigned_after(text, k) then
            assigned['self_vars'] = true
          end
        end
        p = j
      end
    end
    if string.find(text, 'self.n', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'self.n', p, true)
        if not at then break end
        local j = at + 6
        local b = string.byte(text, j)
        if b == 91 then
          bump('self_n')
          local close = string.find(text, ']', j + 1, true)
          if close and is_assigned_after(text, close + 1) then
            assigned['self_n'] = true
          end
        elseif b == 46 then
          bump('self_n')
          local name, k = parse_ident_at(text, j + 1)
          if name and is_assigned_after(text, k) then
            assigned['self_n'] = true
          end
        end
        p = j
      end
    end
    if string.find(text, 'self.s', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'self.s', p, true)
        if not at then break end
        local b = string.byte(text, at + 6)
        if b == 91 or b == 46 then bump('self_s') end
        p = at + 6
      end
    end
  end
  if string.find(text, 'scratch.stage', 1, true) then
    if string.find(text, 'scratch.stage.lists', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'scratch.stage.lists', p, true)
        if not at then break end
        bump('stage_lists')
        p = at + 19
      end
      p = 1
      while true do
        local at = string.find(text, 'scratch.stage.lists', p, true)
        if not at then break end
        local j = at + 19
        local b = string.byte(text, j)
        if b == 91 and string.byte(text, j + 1) == 34 then
          local q = string.find(text, '"', j + 2, true)
          if q and string.byte(text, q + 1) == 93 then
            local name = string.sub(text, j + 2, q - 1)
            bump('stage_list:' .. name)
            if is_assigned_after(text, q + 2) then assigned['stage_list:' .. name] = true end
            p = q + 2
          else
            p = at + 19
          end
        elseif b == 46 then
          local name, k = parse_ident_at(text, j + 1)
          if name then
            bump('stage_list:' .. name)
            p = k
          else
            p = at + 19
          end
        else
          p = at + 19
        end
      end
    end
    if string.find(text, 'scratch.stage.vars', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'scratch.stage.vars', p, true)
        if not at then break end
        local j = at + 18
        local b = string.byte(text, j)
        if b == 91 then
          local close = string.find(text, ']', j + 1, true)
          if close and is_assigned_after(text, close + 1) then assigned['stage_vars'] = true end
        elseif b == 46 then
          local name, k = parse_ident_at(text, j + 1)
          if name and is_assigned_after(text, k) then assigned['stage_vars'] = true end
        end
        p = j
      end
      if string.find(text, 'scratch.stage.vars_raw', 1, true) then
        local p = 1
        while true do
          local at = string.find(text, 'scratch.stage.vars_raw', p, true)
          if not at then break end
          bump('stage_vars')
          local j = at + 22
          local b = string.byte(text, j)
          if b == 91 then
            local close = string.find(text, ']', j + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned['stage_vars_raw'] = true end
          elseif b == 46 then
            local name, k = parse_ident_at(text, j + 1)
            if name and is_assigned_after(text, k) then assigned['stage_vars_raw'] = true end
          end
          p = j
        end
      end
      local p = 1
      while true do
        local at = string.find(text, 'scratch.stage.vars', p, true)
        if not at then break end
        local j = at + 18
        local b = string.byte(text, j)
        if b == 91 or b == 46 then bump('stage_vars') end
        p = j
      end
    end
    if string.find(text, 'scratch.stage.n', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'scratch.stage.n', p, true)
        if not at then break end
        local j = at + 15
        local b = string.byte(text, j)
        if b == 91 then
          bump('stage_n')
          local close = string.find(text, ']', j + 1, true)
          if close and is_assigned_after(text, close + 1) then assigned['stage_n'] = true end
        elseif b == 46 then
          bump('stage_n')
          local name, k = parse_ident_at(text, j + 1)
          if name and is_assigned_after(text, k) then assigned['stage_n'] = true end
        else
          local k = j
          while k <= #text do
            local c = string.byte(text, k)
            if c == 32 or (c >= 9 and c <= 13) then k = k + 1 else break end
          end
          if k <= #text and string.byte(text, k) == 61 then assigned['stage_n'] = true end
        end
        p = j
      end
    end
    if string.find(text, 'scratch.stage.s', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'scratch.stage.s', p, true)
        if not at then break end
        local j = at + 15
        local b = string.byte(text, j)
        if b == 91 then
          bump('stage_s')
          local close = string.find(text, ']', j + 1, true)
          if close and is_assigned_after(text, close + 1) then assigned['stage_s'] = true end
        elseif b == 46 then
          bump('stage_s')
          local name, k = parse_ident_at(text, j + 1)
          if name and is_assigned_after(text, k) then assigned['stage_s'] = true end
        end
        p = j
      end
    end
    local p = 1
    while true do
      local at = string.find(text, 'scratch.stage', p, true)
      if not at then break end
      local b = string.byte(text, at + 13)
      if b ~= nil and not ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or
          (b >= 97 and b <= 122) or b == 95 or b == 46 or b == 91) then
        bump('stage')
      end
      p = at + 13
    end
  end
  if string.find(text, 'stage.', 1, true) then
    if string.find(text, 'stage.lists', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'stage.lists', p, true)
        if not at then break end
        if at == 1 or valid_stage_prev(text, at) then
          bump('own_lists')
          local j = at + 11
          local b = string.byte(text, j)
          if b == 91 and string.byte(text, j + 1) == 34 then
            local q = string.find(text, '"', j + 2, true)
            if q and string.byte(text, q + 1) == 93 then
              local name = string.sub(text, j + 2, q - 1)
              bump('own_list:' .. name)
              if at > 1 and is_assigned_after(text, q + 2) then
                assigned['own_list:' .. name] = true
              end
              p = q + 2
            else
              p = at + 11
            end
          elseif b == 46 then
            local name, k = parse_ident_at(text, j + 1)
            if name then
              bump('own_list:' .. name)
              p = k
            else
              p = at + 11
            end
          else
            p = at + 11
          end
        else
          p = at + 11
        end
      end
    end
    if string.find(text, 'stage.vars', 1, true) then
      if string.find(text, 'stage.vars_raw', 1, true) then
        local p = 1
        while true do
          local at = string.find(text, 'stage.vars_raw', p, true)
          if not at then break end
          if at == 1 or valid_stage_prev(text, at) then bump('own_vars') end
          p = at + 14
        end
        local p = 1
        while true do
          local at = string.find(text, 'stage.vars_raw', p, true)
          if not at then break end
          local j = at + 14
          local b = string.byte(text, j)
          if b == 91 then
            local close = string.find(text, ']', j + 1, true)
            if close and is_assigned_after(text, close + 1) then assigned['own_vars_raw'] = true end
          elseif b == 46 then
            local name, k = parse_ident_at(text, j + 1)
            if name and is_assigned_after(text, k) then assigned['own_vars_raw'] = true end
          end
          p = j
        end
      end
      local p = 1
      while true do
        local at = string.find(text, 'stage.vars', p, true)
        if not at then break end
        local j = at + 10
        local b = string.byte(text, j)
        if (b == 91 or b == 46) and (at == 1 or valid_stage_prev(text, at)) then
          bump('own_vars')
        end
        p = j
      end
      local p = 1
      while true do
        local at = string.find(text, 'stage.vars', p, true)
        if not at then break end
        local j = at + 10
        local b = string.byte(text, j)
        if b == 91 then
          local close = string.find(text, ']', j + 1, true)
          if close and is_assigned_after(text, close + 1) then assigned['own_vars'] = true end
        elseif b == 46 then
          local name, k = parse_ident_at(text, j + 1)
          if name and is_assigned_after(text, k) then assigned['own_vars'] = true end
        end
        p = j
      end
    end
    if string.find(text, 'stage.n', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'stage.n', p, true)
        if not at then break end
        local b = string.byte(text, at + 7)
        if (b == 91 or b == 46) and (at == 1 or valid_stage_prev(text, at)) then
          bump('own_n')
        end
        p = at + 7
      end
    end
    if string.find(text, 'stage.s', 1, true) then
      local p = 1
      while true do
        local at = string.find(text, 'stage.s', p, true)
        if not at then break end
        local b = string.byte(text, at + 7)
        if (b == 91 or b == 46) and (at == 1 or valid_stage_prev(text, at)) then
          bump('own_s')
        end
        p = at + 7
      end
    end
  end
  if not uses_stage and has_stage then
    local p = 1
    while true do
      local at = string.find(text, 'stage', p, true)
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
