-- Header and leading-comment detection for helper definition placement in
-- generated modules.

local M = {}

local HEADER_PATTERN = [=[^local%s+[A-Za-z_][A-Za-z0-9_]*%s*=%s*require%s*%(%s*["']scratch["']%s*%)(.*)$]=]

local function is_header_line(line)
  local trimmed = string.match(line, "^%s*(.-)%s*$")
  if trimmed == "" then
    return true
  end
  if string.sub(trimmed, 1, 2) == "--" then
    return true
  end
  local rest = string.match(trimmed, HEADER_PATTERN)
  if rest ~= nil then
    if string.match(rest, "^%s*$") ~= nil or string.match(rest, "^%s*%-%-") ~= nil then
      return true
    end
  end
  return false
end

function M.leading_insert_index(lines)
  local index = 1
  local long_close = nil
  while index <= #lines do
    local line = lines[index]
    if long_close ~= nil then
      local found = string.find(line, long_close, 1, true)
      if found == nil then
        index = index + 1
      else
        local rest = string.sub(line, found + #long_close)
        if string.match(rest, "^%s*$") ~= nil or string.match(rest, "^%s*%-%-") ~= nil then
          long_close = nil
          index = index + 1
        else
          break
        end
      end
    else
      local trimmed = string.match(line, "^%s*(.-)%s*$")
      if trimmed == "" then
        index = index + 1
      elseif string.sub(trimmed, 1, 2) == "--" then
        local after = string.sub(trimmed, 3)
        local equals, body = string.match(after, "^%[(=*)%[(.*)$")
        if equals ~= nil then
          local close = "]" .. equals .. "]"
          local found = string.find(body, close, 1, true)
          if found == nil then
            long_close = close
            index = index + 1
          else
            local tail = string.sub(body, found + #close)
            if string.match(tail, "^%s*$") ~= nil or string.match(tail, "^%s*%-%-") ~= nil then
              index = index + 1
            else
              break
            end
          end
        else
          index = index + 1
        end
      elseif is_header_line(line) then
        index = index + 1
      else
        break
      end
    end
  end
  return index
end

return M
