-- Tracks the length of a list across consecutive cap-guarded pushes so each
-- push reads and increments a local instead of re-reading `#list`.

local util = require("s2l_util")
local sanitize_identifier = util.sanitize_identifier

local M = {}

local CAP = 200000

local function parse_push(line)
  if not line:find('if #', 1, true) then return nil end
  local indent, rest = line:match('^(%s*)(.*)$')
  if not rest or rest:sub(1, 4) ~= 'if #' then return nil end
  local marker = ' < ' .. CAP .. ' then '
  local at = rest:find(marker, 5, true)
  if not at then return nil end
  local list = rest:sub(5, at - 1)
  local body = rest:sub(at + #marker)
  if body:sub(-4) ~= ' end' then return nil end
  body = body:sub(1, -5)
  local prefix = list .. '[#' .. list .. ' + 1] = '
  if body:sub(1, #prefix) ~= prefix then return nil end
  return indent, list, body:sub(#prefix + 1)
end

local function collect_names(lines)
  local taken = {}
  for _, line in ipairs(lines) do
    local code = line:gsub('"[^"]*"', '""'):gsub("'[^']*'", "''")
    code = code:gsub('%-%-.*$', '')
    for name in code:gmatch('[A-Za-z_][A-Za-z0-9_]*') do taken[name] = true end
  end
  return taken
end

local function base_name(list)
  local bracket = list:match('%["([^"]+)"%]') or list:match("%['([^']+)'%]")
  local tail = bracket or list:match('([A-Za-z_][A-Za-z0-9_]*)$') or 'list'
  return sanitize_identifier(tail, 'list') .. '_len'
end

local function fresh(taken, base)
  if not taken[base] then taken[base] = true; return base end
  local suffix = 2
  while taken[base .. '_' .. suffix] do suffix = suffix + 1 end
  local name = base .. '_' .. suffix
  taken[name] = true
  return name
end

function M.hoist(lines)
  local taken
  local out = {}
  local index = 1
  while index <= #lines do
    local indent, list, expr = parse_push(lines[index])
    if not indent then
      out[#out + 1] = lines[index]
      index = index + 1
    else
      local run = { { indent = indent, list = list, expr = expr } }
      local next_index = index + 1
      while next_index <= #lines do
        local n_indent, n_list, n_expr = parse_push(lines[next_index])
        if not n_indent or n_indent ~= indent or n_list ~= list then break end
        run[#run + 1] = { indent = indent, list = list, expr = n_expr }
        next_index = next_index + 1
      end
      if #run < 2 then
        out[#out + 1] = lines[index]
      else
        if not taken then taken = collect_names(lines) end
        local name = fresh(taken, base_name(list))
        local p = indent
        out[#out + 1] = p .. 'local ' .. name .. ' = #' .. list
        for _, item in ipairs(run) do
          out[#out + 1] = p .. 'if ' .. name .. ' < ' .. CAP .. ' then'
          out[#out + 1] = p .. '  ' .. list .. '[' .. name .. ' + 1] = ' .. item.expr
          out[#out + 1] = p .. '  ' .. name .. ' = ' .. name .. ' + 1'
          out[#out + 1] = p .. 'end'
        end
      end
      index = next_index
    end
  end
  return out
end

return M
