-- Metadata sidecars for renamed variables and lists.  The decompiler can
-- preserve original Scratch display names and ordering while emitting safe Lua
-- keys; the compiler maps those keys back to display names and ids.

return function(deps)
local core = deps.core
local fail = core.fail

local M = {}

function M.parse_names(node, const_fn, env, kind)
  if not node then return nil end
  local value = const_fn(node, env)
  if type(value) ~= "table" then
    fail(node, kind .. "_names must be a table mapping Lua keys to display names")
  end
  local names = {}
  for key, display in pairs(value) do
    if type(key) ~= "string" then
      fail(node, kind .. "_names keys must be strings")
    end
    if type(display) ~= "string" then
      fail(node, kind .. "_names['" .. key .. "'] must be a string")
    end
    names[key] = display
  end
  return names
end

function M.parse_order(node, const_fn, env, kind)
  if not node then return nil end
  local value = const_fn(node, env)
  if type(value) ~= "table" then
    fail(node, kind .. "_order must be a list of " .. kind .. " keys")
  end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
      fail(node, kind .. "_order must be a list of " .. kind .. " keys")
    end
    count = count + 1
  end
  local order = {}
  for i = 1, count do
    local name = value[i]
    if type(name) ~= "string" then
      fail(node, kind .. "_order[" .. i .. "] must be a string")
    end
    order[i] = name
  end
  return order
end

function M.apply(out, display_names, order, names_node, order_node, kind)
  if display_names then
    local known = {}
    for _, v in ipairs(out) do known[v.lua_name] = true end
    for key in pairs(display_names) do
      if not known[key] then
        fail(names_node, kind .. "_names names unknown " .. kind .. " '" .. key .. "'")
      end
    end
  end
  if order then
    local by_key = {}
    for _, v in ipairs(out) do by_key[v.lua_name] = v end
    local ordered, seen = {}, {}
    for i, key in ipairs(order) do
      local v = by_key[key]
      if not v then
        fail(order_node, kind .. "_order[" .. i .. "] names unknown " .. kind .. " '" .. key .. "'")
      end
      if seen[key] then
        fail(order_node, kind .. "_order lists " .. kind .. " '" .. key .. "' more than once")
      end
      seen[key] = true
      ordered[#ordered + 1] = v
    end
    for _, v in ipairs(out) do
      if not seen[v.lua_name] then ordered[#ordered + 1] = v end
    end
    out = ordered
  end
  return out
end

return M
end
