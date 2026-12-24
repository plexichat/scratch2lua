-- Constant-expression folding for the compiler's expression path.

return function(deps)
local core = deps.core
local is_node = core.is_node
local const = deps.project.const

local function is_const_candidate(expr, env)
  local k = expr.kind
  if k == "nil" or k == "true" or k == "false" or k == "int" or k == "num" or k == "str"
      or k == "table" then
    return true
  end
  if k == "name" then return env[expr.name] ~= nil end
  if k == "paren" then return is_const_candidate(expr.e, env) end
  if k == "unop" then return is_const_candidate(expr.a, env) end
  if k == "binop" then
    if expr.op == "and" or expr.op == "or" then return false end
    return is_const_candidate(expr.a, env) and is_const_candidate(expr.b, env)
  end
  if k == "index" then
    return is_const_candidate(expr.obj, env) and is_const_candidate(expr.key, env)
  end
  if k == "call" then
    local fn = expr.fn
    return is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
      and fn.obj.name == "scratch" and fn.key and fn.key.value == "warp_tick"
  end
  if k == "methodcall" then
    if expr.name ~= "warp_tick" or #(expr.args or {}) ~= 0 then return false end
    local obj = expr.obj
    return is_node(obj) and obj.kind == "name"
      and (obj.name == "self" or obj.name == "stage" or obj.name == "runtime")
  end
  return false
end

local function fold_expr(expr, env)
  local k = expr.kind
  if k == "name" or k == "index" or k == "call" or k == "methodcall"
      or k == "table" or k == "function" then
    return nil, false
  end
  if k == "binop" and (expr.op == "and" or expr.op == "or") then
    return nil, false
  end
  if not is_const_candidate(expr, env) then return nil, false end
  local ok, value = pcall(const, expr, env)
  if not ok then return nil, false end
  if value == nil then return "", true end
  -- Booleans stay unfolded: a Scratch boolean is a block, not a text literal.
  if type(value) == "string" then return value, true end
  if type(value) == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      return nil, false
    end
    return value, true
  end
  return nil, false
end

return { fold_expr = fold_expr }
end
