return function(deps)
local M = {}

function M.ensure_var(target, name, var_lookup, project)
  local map = var_lookup(target)
  local v = map[name]
  if v then return v end
  v = { name = name, lua_name = name, value = 0, id = "var_undeclared_" .. project.next_var, undeclared = true }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  map[name] = v
  return v
end

function M.ensure_list(target, name, list_lookup, project)
  local map = list_lookup(target)
  local l = map[name]
  if l then return l end
  l = { name = name, lua_name = name, items = {}, id = "list_undeclared_" .. project.next_list, undeclared = true }
  project.next_list = project.next_list + 1
  target.lists[#target.lists + 1] = l
  map[name] = l
  return l
end

return M
end
