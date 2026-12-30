-- Final id assignment for variables, lists and broadcasts.  Ids are numbered
-- after compilation so hidden and undeclared entries are counted when the
-- zero-padding width is chosen; the JSON writer sorts object keys, so padded
-- ids keep source declaration order in the emitted project.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local project_mod = deps.project
local project = project_mod.project

local M = {}

local function pad_number(value, width)
  local text = tostring(value)
  if width > 0 and #text < width then
    text = string.rep("0", width - #text) .. text
  end
  return text
end

local function rewrite_blocks(blocks, var_map, list_map, broadcast_map)
  for _, block in pairs(blocks or {}) do
    if type(block) == "table" then
      local fields = block.fields
      if type(fields) == "table" then
        for _, field in pairs(fields) do
          if type(field) == "table" and type(field[2]) == "string" then
            local old = field[2]
            local new = var_map[old] or list_map[old] or broadcast_map[old]
            if new then field[2] = new end
          end
        end
      end
      local inputs = block.inputs
      if type(inputs) == "table" then
        for _, input in pairs(inputs) do
          if type(input) == "table" then
            local slot = input[2]
            if type(slot) == "table" and (slot[1] == 12 or slot[1] == 13) then
              local old = slot[3]
              local new = var_map[old] or list_map[old]
              if new then slot[3] = new end
            end
          end
        end
      end
    end
  end
end

local function targets_of()
  local targets = { project.stage }
  for _, sprite in ipairs(project.sprites) do targets[#targets + 1] = sprite end
  return targets
end

local function renumber_variables(targets, var_map)
  local next_id = 1
  for _, target in ipairs(targets) do
    local numbered = {}
    for _, item in ipairs(target.variables or {}) do
      if not item.undeclared then numbered[#numbered + 1] = item end
    end
    if #numbered > 0 then
      local first = next_id
      local last = first + #numbered - 1
      local width = #tostring(last)
      for index, item in ipairs(numbered) do
        local new_id = "var_" .. pad_number(first + index - 1, width)
        if item.id ~= nil then var_map[item.id] = new_id end
        item.id = new_id
      end
      next_id = last + 1
    end
  end
end

local function renumber_lists(targets, list_map)
  local next_id = 1
  for _, target in ipairs(targets) do
    local numbered = {}
    for _, item in ipairs(target.lists or {}) do
      if not item.undeclared then numbered[#numbered + 1] = item end
    end
    if #numbered > 0 then
      local first = next_id
      local last = first + #numbered - 1
      local width = #tostring(last)
      for index, item in ipairs(numbered) do
        local new_id = "list_" .. pad_number(first + index - 1, width)
        if item.id ~= nil then list_map[item.id] = new_id end
        item.id = new_id
      end
      next_id = last + 1
    end
  end
end

local function renumber_broadcasts(broadcast_map)
  local names = project.broadcasts or {}
  local width = #tostring(#names)
  for index, name in ipairs(names) do
    local old_id = project.broadcast_ids and project.broadcast_ids[name]
    local new_id = "broadcast_" .. pad_number(index, width)
    if old_id ~= nil then broadcast_map[old_id] = new_id end
    project.broadcast_ids[name] = new_id
  end
end

function M.renumber()
  local targets = targets_of()
  local var_map, list_map, broadcast_map = {}, {}, {}
  renumber_variables(targets, var_map)
  renumber_lists(targets, list_map)
  renumber_broadcasts(broadcast_map)
  for _, target in ipairs(targets) do
    rewrite_blocks(target.blocks, var_map, list_map, broadcast_map)
  end
  for _, monitor in ipairs(project.monitors or {}) do
    local new_id = var_map[monitor.id] or list_map[monitor.id]
    if new_id then monitor.id = new_id end
  end
end

return M
end
