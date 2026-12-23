-- ---------------------------------------------------------------------------
-- Constant evaluation used by the project specification
-- ---------------------------------------------------------------------------

return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local get_field = core.get_field
local positional = core.positional
local keyed = core.keyed
local scratch_string = core.scratch_string
local copy_scope = core.copy_scope
local project_inline = deps.project_inline
local resolve_top_file = project_inline.resolve_top_file
local resolve = project_inline.resolve

local M = {}

local const_where = "?"
local function const(expr, env)
  if expr == nil then return nil end
  if type(expr) ~= "table" then
    error("constant expression is not a node", 0)
  end
  local k = expr.kind
  if k == "nil" then return nil end
  if k == "true" then return true end
  if k == "false" then return false end
  if k == "int" or k == "num" then return expr.value end
  if k == "str" then return expr.value end
  if k == "call" then
    -- The decompiler guards a warp loop's trace-only yield with
    -- `if scratch.warp_tick() then ... end`. Real Scratch has no warp budget
    -- reporter, so the guard is constant false and folds away.
    local fn = expr.fn
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "scratch" and fn.key and fn.key.value == "warp_tick" then
      return false
    end
  end
  if k == "methodcall" and expr.name == "warp_tick" and #(expr.args or {}) == 0 then
    local obj = expr.obj
    if is_node(obj) and obj.kind == "name" and (obj.name == "self" or obj.name == "stage" or obj.name == "runtime") then
      return false
    end
  end
  if k == "paren" then return const(expr.e, env) end
  if k == "name" then
    local v = env[expr.name]
    if v == nil then fail(expr, "unknown constant '" .. tostring(expr.name) .. "'") end
    return v
  end
  if k == "unop" then
    if expr.op == "-" then return -const(expr.a, env) end
    if expr.op == "not" then return not const(expr.a, env) end
    if expr.op == "#" then
      local value = const(expr.a, env)
      if type(value) == "string" then return #value end
      fail(expr, "'#' needs a string constant")
    end
    fail(expr, "unsupported constant operator '" .. tostring(expr.op) .. "'")
  end
  if k == "binop" then
    local a, b = const(expr.a, env), const(expr.b, env)
    local op = expr.op
    local function number(value)
      if type(value) == "number" then return value + 0.0 end
      if type(value) == "string" then
        local n = tonumber(value)
        if n ~= nil then return n + 0.0 end
      end
      return nil
    end
    if op == "+" or op == "-" or op == "*" or op == "/" or op == "//" or op == "^" or op == "%" then
      local na, nb = number(a), number(b)
      if na == nil or nb == nil then
        fail(expr, "arithmetic constant needs numbers")
      end
      if op == "+" then return na + nb end
      if op == "-" then return na - nb end
      if op == "*" then return na * nb end
      if op == "/" then return na / nb end
      if op == "//" then return math.floor(na / nb) end
      if op == "^" then return na ^ nb end
      if nb == 0 then return 0 / 0 end
      local result = math.fmod(na, nb)
      if result / nb < 0 then result = result + nb end
      return result
    end
    if op == ".." then return scratch_string(a) .. scratch_string(b) end
    if op == "==" then return a == b end
    if op == "~=" then return a ~= b end
    if op == "<" then return a < b end
    if op == "<=" then return a <= b end
    if op == ">" then return a > b end
    if op == ">=" then return a >= b end
    if op == "and" then
      if not a then return a end
      return b
    end
    if op == "or" then
      if a then return a end
      return b
    end
    fail(expr, "unsupported constant operator '" .. tostring(op) .. "'")
  end
  if k == "table" then
    local all_pos, all_key = true, true
    local items = {}
    for _, f in ipairs(expr.fields or {}) do
      if f.fkind == 0 then all_key = false; items[#items + 1] = const(f.value, env)
      elseif f.fkind == 1 then
        all_pos = false
        local key = const(f.key, env)
        if key == nil then fail(f.key or f, "table key cannot be nil") end
        items[key] = const(f.value, env)
      else fail(f, "unsupported table field") end
    end
    if all_pos then return items end
    if all_key then return items end
    fail(expr, "mixed array/keyed table constants are not supported")
  end
  if k == "index" then
    local obj = const(expr.obj, env)
    local key = const(expr.key, env)
    if type(obj) ~= "table" then fail(expr, "indexing a non-table constant") end
    return obj[key]
  end
  fail(expr, "expression is not a constant")
end

local function const_str(expr, env, what)
  const_where = "string " .. tostring(what or "value")
  local v = const(expr, env)
  if type(v) ~= "string" then fail(expr, (what or "value") .. " must be a string") end
  return v
end

local function const_num(expr, env, what)
  const_where = "number " .. tostring(what or "value")
  local v = const(expr, env)
  if type(v) ~= "number" then fail(expr, (what or "value") .. " must be a number") end
  return v
end

-- ---------------------------------------------------------------------------
-- Project specification
-- ---------------------------------------------------------------------------

local project = {
  name = "Scratch project", fps = 30, broadcasts = {}, env = {},
  stage = nil, sprites = {}, next_var = 1, next_list = 1, next_broadcast = 1,
  assets = {}, asset_set = {},
}

local function parse_variable_names(node)
  if not node then return nil end
  local value = const(node, project.env)
  if type(value) ~= "table" then
    fail(node, "variable_names must be a table mapping Lua keys to display names")
  end
  local names = {}
  for key, display in pairs(value) do
    if type(key) ~= "string" then
      fail(node, "variable_names keys must be strings")
    end
    if type(display) ~= "string" then
      fail(node, "variable_names['" .. key .. "'] must be a string")
    end
    names[key] = display
  end
  return names
end

local function parse_variable_order(node)
  if not node then return nil end
  local value = const(node, project.env)
  if type(value) ~= "table" then
    fail(node, "variable_order must be a list of variable keys")
  end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
      fail(node, "variable_order must be a list of variable keys")
    end
    count = count + 1
  end
  local order = {}
  for i = 1, count do
    local name = value[i]
    if type(name) ~= "string" then
      fail(node, "variable_order[" .. i .. "] must be a string")
    end
    order[i] = name
  end
  return order
end

local function parse_variables(tbl, names_node, order_node)
  local display_names = parse_variable_names(names_node)
  local order = parse_variable_order(order_node)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "variable " .. entry.name
    local display = entry.name
    if display_names and display_names[entry.name] ~= nil then
      display = display_names[entry.name]
    end
    out[#out + 1] = {
      name = display, lua_name = entry.name,
      value = const(entry.value, project.env), id = nil,
    }
  end
  if display_names then
    local known = {}
    for _, v in ipairs(out) do known[v.lua_name] = true end
    for key in pairs(display_names) do
      if not known[key] then
        fail(names_node, "variable_names names unknown variable '" .. key .. "'")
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
        fail(order_node, "variable_order[" .. i .. "] names unknown variable '" .. key .. "'")
      end
      if seen[key] then
        fail(order_node, "variable_order lists variable '" .. key .. "' more than once")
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

local function parse_lists(tbl)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "list " .. entry.name; local items = const(entry.value, project.env)
    if type(items) ~= "table" then fail(entry.value, "list '" .. entry.name .. "' must be a table") end
    out[#out + 1] = { name = entry.name, items = items, id = nil }
  end
  return out
end

-- The decompiler's declaration of the variables it writes through the numeric
-- shadow alone. Those have no canonical write in the emitted Lua, so the
-- shadow assignment is the variable set when the project is compiled back.
local function parse_numeric_only(tbl)
  local value = const(tbl, project.env)
  if type(value) ~= "table" then
    fail(tbl, "numeric_only must be a list of variable names")
  end
  local out = {}
  for i, name in ipairs(value) do
    if type(name) ~= "string" then fail(tbl, "numeric_only[" .. i .. "] must be a string") end
    out[i] = name
  end
  return out
end

local function parse_params(tbl)
  local out = {}
  for _, p in ipairs(positional(tbl)) do
    local name = const_str(get_field(p, "name"), project.env, "parameter name")
    local ptype = const_str(get_field(p, "type") or { kind = "str", value = "number" }, project.env, "parameter type")
    local default = get_field(p, "default")
    const_where = "param default " .. name; local d = default and const(default, project.env) or ""
    out[#out + 1] = { name = name, type = ptype, default = d }
  end
  return out
end

local function scratch_call_name(expr)
  if is_node(expr) and expr.kind == "call" and is_node(expr.fn) and expr.fn.kind == "index"
      and is_node(expr.fn.obj) and expr.fn.obj.kind == "name" and expr.fn.obj.name == "scratch"
      and is_node(expr.fn.key) and expr.fn.key.kind == "str" then
    return expr.fn.key.value
  end
  return nil
end

local function expr_uses_target(expr, name)
  if not is_node(expr) then return false end
  local k = expr.kind
  if k == "index" then
    if is_node(expr.obj) and expr.obj.kind == "name" and expr.obj.name == name then return true end
    return expr_uses_target(expr.obj, name) or expr_uses_target(expr.key, name)
  end
  if k == "methodcall" then
    if is_node(expr.obj) and expr.obj.kind == "name" and expr.obj.name == name then return true end
    if expr_uses_target(expr.obj, name) then return true end
    for _, a in ipairs(expr.args or {}) do if expr_uses_target(a, name) then return true end end
    return false
  end
  if k == "paren" then return expr_uses_target(expr.e, name) end
  if k == "binop" then return expr_uses_target(expr.a, name) or expr_uses_target(expr.b, name) end
  if k == "unop" then return expr_uses_target(expr.a, name) end
  if k == "call" then
    if expr_uses_target(expr.fn, name) then return true end
    for _, a in ipairs(expr.args or {}) do if expr_uses_target(a, name) then return true end end
    return false
  end
  if k == "table" then
    for _, f in ipairs(expr.fields or {}) do
      if expr_uses_target(f.key, name) or expr_uses_target(f.value, name) then return true end
    end
    return false
  end
  return false
end

local function stmt_uses_target(stmt, name)
  if not is_node(stmt) then return false end
  local k = stmt.kind
  if k == "assign" then
    for _, lhs in ipairs(stmt.lhs or {}) do
      if is_node(lhs) and lhs.kind == "name" and lhs.name == name then return true end
      if is_node(lhs) and lhs.kind == "index" and is_node(lhs.obj) and lhs.obj.kind == "name"
          and lhs.obj.name == name then return true end
      if expr_uses_target(lhs, name) then return true end
    end
    for _, rhs in ipairs(stmt.rhs or {}) do if expr_uses_target(rhs, name) then return true end end
    return false
  end
  if k == "expr" then return expr_uses_target(stmt.e, name) end
  if k == "local" then
    for _, rhs in ipairs(stmt.rhs or {}) do if expr_uses_target(rhs, name) then return true end end
    return false
  end
  if k == "do" or k == "while" or k == "repeat" or k == "numfor" or k == "genfor" then
    if (k == "while" or k == "repeat") and expr_uses_target(stmt.e, name) then return true end
    if k == "numfor" then
      if expr_uses_target(stmt.start, name) or expr_uses_target(stmt.limit, name)
          or expr_uses_target(stmt.step, name) then return true end
    end
    if k == "genfor" then
      for _, e in ipairs(stmt.exprs or {}) do if expr_uses_target(e, name) then return true end end
    end
    for _, s in ipairs(stmt.body or {}) do if stmt_uses_target(s, name) then return true end end
    return false
  end
  if k == "if" then
    for _, c in ipairs(stmt.conds or {}) do if expr_uses_target(c, name) then return true end end
    for _, b in ipairs(stmt.blocks or {}) do
      for _, s in ipairs(b) do if stmt_uses_target(s, name) then return true end end
    end
    for _, s in ipairs(stmt.elsebody or {}) do if stmt_uses_target(s, name) then return true end end
    return false
  end
  if k == "return" then
    for _, rhs in ipairs(stmt.rhs or {}) do if expr_uses_target(rhs, name) then return true end end
    return false
  end
  return false
end

local function collect_target_aliases(stmts, name, aliases)
  for _, stmt in ipairs(stmts or {}) do
    if stmt.kind == "local" then
      for i, n in ipairs(stmt.names or {}) do
        local rhs = (stmt.rhs or {})[i]
        if is_node(rhs) and rhs.kind == "name" and aliases[rhs.name] then
          aliases[n] = true
        end
      end
    elseif stmt.kind == "assign" then
      for i, lhs in ipairs(stmt.lhs or {}) do
        local rhs = (stmt.rhs or {})[i]
        if is_node(lhs) and lhs.kind == "name" and is_node(rhs) and rhs.kind == "name"
            and aliases[rhs.name] then
          aliases[lhs.name] = true
        end
      end
    end
    if stmt.kind == "do" or stmt.kind == "while" or stmt.kind == "repeat"
        or stmt.kind == "numfor" or stmt.kind == "genfor" then
      collect_target_aliases(stmt.body, name, aliases)
    elseif stmt.kind == "if" then
      for _, b in ipairs(stmt.blocks or {}) do collect_target_aliases(b, name, aliases) end
      collect_target_aliases(stmt.elsebody, name, aliases)
    end
  end
end

local function param_used_as_target(proto, name)
  local aliases = { [name] = true }
  collect_target_aliases(proto and proto.body or {}, name, aliases)
  for _, s in ipairs(proto and proto.body or {}) do
    for alias in pairs(aliases) do
      if stmt_uses_target(s, alias) then return true end
    end
  end
  return false
end

local function infer_boolean_params(proto, params)
  local param_set = {}
  for _, p in ipairs(params) do param_set[p.name] = true end
  local found = {}
  local mark_bool_expr, scan_expr, scan_block, scan_stmt
  mark_bool_expr = function(expr, shadowed)
    if not is_node(expr) then return end
    local k = expr.kind
    if k == "paren" then
      mark_bool_expr(expr.e, shadowed)
    elseif k == "name" then
      if param_set[expr.name] and not (shadowed and shadowed[expr.name]) then
        found[expr.name] = true
      end
    elseif k == "unop" and expr.op == "not" then
      mark_bool_expr(expr.a, shadowed)
    elseif k == "binop" and (expr.op == "and" or expr.op == "or") then
      mark_bool_expr(expr.a, shadowed)
      mark_bool_expr(expr.b, shadowed)
    elseif k == "call" then
      local name = scratch_call_name(expr)
      if name == "bool" or name == "not_" or name == "and_" or name == "or_" then
        for _, a in ipairs(expr.args or {}) do mark_bool_expr(a, shadowed) end
      end
    end
  end
  scan_expr = function(expr, shadowed)
    if not is_node(expr) then return end
    local k = expr.kind
    if k == "unop" and expr.op == "not" then mark_bool_expr(expr.a, shadowed) end
    if k == "binop" and (expr.op == "and" or expr.op == "or") then
      mark_bool_expr(expr.a, shadowed)
      mark_bool_expr(expr.b, shadowed)
    end
    if k == "call" then
      local name = scratch_call_name(expr)
      if name == "bool" or name == "not_" or name == "and_" or name == "or_" then
        for _, a in ipairs(expr.args or {}) do mark_bool_expr(a, shadowed) end
      end
      scan_expr(expr.fn, shadowed)
      for _, a in ipairs(expr.args or {}) do scan_expr(a, shadowed) end
    elseif k == "methodcall" then
      scan_expr(expr.obj, shadowed)
      for _, a in ipairs(expr.args or {}) do scan_expr(a, shadowed) end
    elseif k == "index" then
      scan_expr(expr.obj, shadowed)
      scan_expr(expr.key, shadowed)
    elseif k == "binop" then
      scan_expr(expr.a, shadowed)
      scan_expr(expr.b, shadowed)
    elseif k == "unop" then
      scan_expr(expr.a, shadowed)
    elseif k == "paren" then
      scan_expr(expr.e, shadowed)
    elseif k == "table" then
      for _, f in ipairs(expr.fields or {}) do
        scan_expr(f.key, shadowed)
        scan_expr(f.value, shadowed)
      end
    elseif k == "function" and expr.proto then
      local inner = copy_scope(shadowed)
      for _, pn in ipairs(expr.proto.params or {}) do inner[pn] = true end
      scan_block(expr.proto.body or {}, inner)
    end
  end
  scan_stmt = function(stmt, shadowed)
    if not is_node(stmt) then return end
    local k = stmt.kind
    if k == "local" then
      for _, rhs in ipairs(stmt.rhs or {}) do scan_expr(rhs, shadowed) end
      for _, name in ipairs(stmt.names or {}) do shadowed[name] = true end
    elseif k == "localfunc" then
      local name = stmt.names and stmt.names[1]
      if name then shadowed[name] = true end
      if stmt.proto then
        local inner = copy_scope(shadowed)
        for _, pn in ipairs(stmt.proto.params or {}) do inner[pn] = true end
        scan_block(stmt.proto.body or {}, inner)
      end
    elseif k == "assign" then
      for _, lhs in ipairs(stmt.lhs or {}) do scan_expr(lhs, shadowed) end
      for _, rhs in ipairs(stmt.rhs or {}) do scan_expr(rhs, shadowed) end
    elseif k == "expr" then
      scan_expr(stmt.e, shadowed)
    elseif k == "do" then
      scan_block(stmt.body or {}, copy_scope(shadowed))
    elseif k == "while" then
      mark_bool_expr(stmt.e, shadowed)
      scan_expr(stmt.e, shadowed)
      scan_block(stmt.body or {}, copy_scope(shadowed))
    elseif k == "repeat" then
      local inner = copy_scope(shadowed)
      scan_block(stmt.body or {}, inner)
      mark_bool_expr(stmt.e, inner)
      scan_expr(stmt.e, inner)
    elseif k == "if" then
      for _, c in ipairs(stmt.conds or {}) do
        mark_bool_expr(c, shadowed)
        scan_expr(c, shadowed)
      end
      for _, b in ipairs(stmt.blocks or {}) do scan_block(b, copy_scope(shadowed)) end
      scan_block(stmt.elsebody or {}, copy_scope(shadowed))
    elseif k == "numfor" then
      scan_expr(stmt.start, shadowed)
      scan_expr(stmt.limit, shadowed)
      scan_expr(stmt.step, shadowed)
      local inner = copy_scope(shadowed)
      if stmt.var then inner[stmt.var] = true end
      scan_block(stmt.body or {}, inner)
    elseif k == "genfor" then
      for _, e in ipairs(stmt.exprs or {}) do scan_expr(e, shadowed) end
      local inner = copy_scope(shadowed)
      for _, v in ipairs(stmt.vars or {}) do inner[v] = true end
      scan_block(stmt.body or {}, inner)
    elseif k == "return" then
      for _, rhs in ipairs(stmt.rhs or {}) do scan_expr(rhs, shadowed) end
    end
  end
  scan_block = function(stmts, shadowed)
    for _, stmt in ipairs(stmts or {}) do scan_stmt(stmt, shadowed) end
  end
  scan_block(proto and proto.body or {}, {})
  return found
end

local function parse_procedures(tbl)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    local spec = entry.value
    local proccode, params, warp, fn, receiver
    if is_node(spec) and spec.kind == "function" then
      fn = spec
      if not fn.proto then fail(spec, "procedure '" .. entry.name .. "' needs a function body") end
      if fn.proto.is_vararg then fail(spec, "procedure '" .. entry.name .. "' cannot be vararg") end
      local proto_params = fn.proto.params or {}
      local first = proto_params[1]
      local start_index = 1
      if first and (first == "self" or first == "stage" or param_used_as_target(fn.proto, first)) then
        receiver = first
        start_index = 2
      end
      params = {}
      local seen = {}
      for i = start_index, #proto_params do
        local pname = proto_params[i]
        if seen[pname] then fail(spec, "duplicate procedure parameter '" .. pname .. "'") end
        seen[pname] = true
        params[#params + 1] = { name = pname, type = "number", default = "" }
      end
      if #params > 0 then
        local bools = infer_boolean_params(fn.proto, params)
        for _, p in ipairs(params) do
          if bools[p.name] then p.type = "boolean"; p.default = "false" end
        end
      end
      local parts = { entry.name }
      for _, p in ipairs(params) do
        parts[#parts + 1] = p.type == "boolean" and "%b" or "%s"
      end
      proccode = table.concat(parts, " ")
      warp = false
    else
      proccode = const_str(get_field(spec, "proccode"), project.env, "proccode")
      params = parse_params(get_field(spec, "params") or { kind = "table", fields = {} })
      local w = get_field(spec, "warp")
      const_where = "warp " .. entry.name
      warp = w and const(w, project.env) or false
      fn = get_field(spec, "body")
      if not is_node(fn) or fn.kind ~= "function" then
        fail(spec, "procedure '" .. entry.name .. "' needs a function body")
      end
      local body_names = fn.proto and fn.proto.params or {}
      local first = body_names[1]
      if first and (first == "self" or first == "stage" or param_used_as_target(fn.proto, first)) then
        receiver = first
      end
    end
    project.proccode_used = project.proccode_used or {}
    if project.proccode_used[proccode] then
      local n = 2
      while project.proccode_used[proccode .. " (" .. n .. ")"] do n = n + 1 end
      proccode = proccode .. " (" .. n .. ")"
    end
    project.proccode_used[proccode] = true
    local argument_ids = {}
    for i = 1, #params do argument_ids[i] = "argid_" .. i end
    out[#out + 1] = {
      key = entry.name, proccode = proccode, params = params, warp = warp and true or false,
      proto = fn.proto, argument_ids = argument_ids, receiver = receiver,
    }
  end
  return out
end

local function parse_costumes(tbl)
  local out = {}
  for _, c in ipairs(positional(tbl)) do
    if is_node(c) and c.kind == "str" then
      out[#out + 1] = { name = c.value, asset = nil, resolution = 1, cx = 0, cy = 0 }
    elseif is_node(c) and c.kind == "table" then
      local name = get_field(c, "name")
      local asset = get_field(c, "asset")
      out[#out + 1] = {
        name = name and const_str(name, project.env, "costume name") or "costume",
        asset = asset and const_str(asset, project.env, "costume asset") or nil,
        resolution = get_field(c, "resolution") and const_num(get_field(c, "resolution"), project.env, "resolution") or 1,
        cx = get_field(c, "cx") and const_num(get_field(c, "cx"), project.env, "cx") or 0,
        cy = get_field(c, "cy") and const_num(get_field(c, "cy"), project.env, "cy") or 0,
        w = get_field(c, "w") and const_num(get_field(c, "w"), project.env, "w") or nil,
        h = get_field(c, "h") and const_num(get_field(c, "h"), project.env, "h") or nil,
      }
    else
      fail(c, "costume entries must be names or tables")
    end
  end
  return out
end

local function parse_sounds(tbl)
  local out = {}
  for _, c in ipairs(positional(tbl)) do
    if is_node(c) and c.kind == "str" then
      out[#out + 1] = { name = c.value, asset = nil, rate = 44100, samples = 0 }
    elseif is_node(c) and c.kind == "table" then
      local name = get_field(c, "name")
      local asset = get_field(c, "asset")
      out[#out + 1] = {
        name = name and const_str(name, project.env, "sound name") or "sound",
        asset = asset and const_str(asset, project.env, "sound asset") or nil,
        rate = get_field(c, "rate") and const_num(get_field(c, "rate"), project.env, "rate") or 44100,
        samples = get_field(c, "samples") and const_num(get_field(c, "samples"), project.env, "samples") or 0,
      }
    else
      fail(c, "sound entries must be names or tables")
    end
  end
  return out
end

local function parse_hat(call)
  local fn = call.fn
  if not is_node(fn) or fn.kind ~= "index" then fail(call, "script must call a scratch.when_* hat") end
  local obj = fn.obj
  local name = fn.key and fn.key.value
  if not (is_node(obj) and obj.kind == "name" and obj.name == "scratch") then
    fail(call, "script must call a scratch when_* hat")
  end
  local args = call.args or {}
  local body = args[#args]
  if not is_node(body) or body.kind ~= "function" then
    fail(call, "hat '" .. tostring(name) .. "' needs a function body")
  end
  local hat = {
    hat = name, proto = body.proto, args = {}, line = call.line,
  }
  for i = 1, #args - 1 do hat.args[i] = args[i] end
  return hat
end

local EVENT_HATS = {
  green_flag = "when_green_flag",
  key_pressed = "when_key_pressed",
  clicked = "when_this_sprite_clicked",
  stage_clicked = "when_stage_clicked",
  broadcast = "when_broadcast",
  backdrop_switches_to = "when_backdrop_switches_to",
  greater_than = "when_greater_than",
  clone = "when_cloned",
}

local function parse_event_table(tbl)
  local when_node = get_field(tbl, "when")
  if not when_node then fail(tbl, "event table needs a 'when' field") end
  local when = const_str(when_node, project.env, "event 'when'")
  local hat = EVENT_HATS[when]
  if not hat then fail(when_node, "unknown event '" .. when .. "'") end
  local run = get_field(tbl, "run")
  if not is_node(run) or run.kind ~= "function" then
    fail(run or tbl, "event '" .. when .. "' needs a 'run' function")
  end
  local args = {}
  if when == "key_pressed" then
    local key = get_field(tbl, "key")
    if not key then fail(tbl, "key_pressed event needs a 'key' field") end
    args[1] = key
  elseif when == "broadcast" then
    local message = get_field(tbl, "message")
    if not message then fail(tbl, "broadcast event needs a 'message' field") end
    args[1] = message
  elseif when == "backdrop_switches_to" then
    local name = get_field(tbl, "name")
    if not name then fail(tbl, "backdrop_switches_to event needs a 'name' field") end
    args[1] = name
  elseif when == "greater_than" then
    local what = get_field(tbl, "what")
    local value = get_field(tbl, "value")
    if not what then fail(tbl, "greater_than event needs a 'what' field") end
    if not value then fail(tbl, "greater_than event needs a 'value' field") end
    args[1] = what
    args[2] = value
  end
  return { hat = hat, proto = run.proto, args = args, line = tbl.line }
end

local function parse_scripts(tbl)
  local out = {}
  for _, value in ipairs(positional(tbl)) do
    if is_node(value) and value.kind == "call" then
      out[#out + 1] = parse_hat(value)
    elseif is_node(value) and value.kind == "function" then
      out[#out + 1] = { hat = "when_green_flag", proto = value.proto, args = {}, line = value.line }
    elseif is_node(value) and value.kind == "table" then
      out[#out + 1] = parse_event_table(value)
    else
      fail(value, "scripts must be when_* calls, event tables, or functions")
    end
  end
  return out
end

local function parse_target(tbl, is_stage)
  local t = {
    is_stage = is_stage,
    name = is_stage and "Stage" or "Sprite1",
    variables = {}, lists = {}, procedures = {}, scripts = {},
    costumes = {}, sounds = {},
    x = 0, y = 0, direction = 90, size = 100, visible = true,
    rotation_style = "all around", layer_order = is_stage and 0 or 1,
  }
  if not is_node(tbl) then return t end
  local n = get_field(tbl, "name")
  if n then t.name = const_str(n, project.env, "target name") end
  local function field_num(name, default)
    local e = get_field(tbl, name)
    if e then return const_num(e, project.env, name) end
    return default
  end
  t.x = field_num("x", t.x)
  t.y = field_num("y", t.y)
  t.direction = field_num("direction", t.direction)
  t.size = field_num("size", t.size)
  t.layer_order = field_num("layer_order", t.layer_order)
  t.current_costume = field_num("current_costume", 0)
  local vis = get_field(tbl, "visible")
  if vis then const_where = "visible " .. t.name; t.visible = const(vis, project.env) and true or false end
  local rot = get_field(tbl, "rotation_style")
  if rot then t.rotation_style = const_str(rot, project.env, "rotation_style") end
  local v = get_field(tbl, "variables")
  local vn = get_field(tbl, "variable_names")
  local vo = get_field(tbl, "variable_order")
  if v or vn or vo then
    t.variables = parse_variables(v, vn, vo)
    t.variable_order_applied = vo ~= nil
  end
  local l = get_field(tbl, "lists"); if l then t.lists = parse_lists(l) end
  local no = get_field(tbl, "numeric_only"); if no then t.numeric_only = parse_numeric_only(no) end
  local p = get_field(tbl, "procedures"); if p then t.procedures = parse_procedures(p) end
  local s = get_field(tbl, "scripts"); if s then t.scripts = parse_scripts(s) end
  local c = get_field(tbl, "costumes"); if c then t.costumes = parse_costumes(c) end
  local so = get_field(tbl, "sounds"); if so then t.sounds = parse_sounds(so) end
  return t
end

local function parse_project(ast)
  local body = ast.body or {}
  for _, stmt in ipairs(body) do
    if stmt.kind == "expr" and is_node(stmt.e) and stmt.e.kind == "call" then
      local fn = stmt.e.fn
      while is_node(fn) and fn.kind == "paren" do fn = fn.e end
      if is_node(fn) and fn.kind == "name" and fn.name == "print" then
        fail(stmt, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
      end
    end
  end
  local ret, env = resolve_top_file(ast, {})
  project.env = env or {}
  if not ret then fail(ast, "expected a project table or scratch.project{...}") end
  local tbl = nil
  if is_node(ret) and ret.kind == "table" then
    tbl = ret
  elseif is_node(ret) and ret.kind == "call" then
    local fn = ret.fn
    if not (is_node(fn) and fn.kind == "index" and fn.key and fn.key.value == "project") then
      fail(ret, "expected a project table or scratch.project{...}")
    end
    tbl = (ret.args or {})[1]
    if not is_node(tbl) or tbl.kind ~= "table" then fail(ret, "scratch.project needs a table") end
  else
    fail(ret or ast, "expected a project table or scratch.project{...}")
  end
  tbl = resolve(tbl, {})
  local n = get_field(tbl, "name")
  if n then project.name = const_str(n, env, "project name") end
  local f = get_field(tbl, "fps")
  if f then project.fps = const_num(f, env, "fps") end
  local b = get_field(tbl, "broadcasts")
  if b then
    for _, v in ipairs(positional(b)) do
      project.broadcasts[#project.broadcasts + 1] = const_str(v, env, "broadcast")
    end
  end
  project.stage = parse_target(get_field(tbl, "stage"), true)
  local sprites = get_field(tbl, "sprites")
  if sprites then
    for idx, st in ipairs(positional(sprites)) do
      local t = parse_target(st, false)
      if not get_field(st, "layer_order") then t.layer_order = idx end
      project.sprites[#project.sprites + 1] = t
    end
  end

  -- assign stable ids in source order
  local function assign_ids(t)
    local width = 0
    if t.variable_order_applied and #t.variables > 0 then
      width = #tostring(project.next_var + #t.variables - 1)
    end
    for _, v in ipairs(t.variables) do
      local text = tostring(project.next_var)
      if width > 0 and #text < width then
        text = string.rep("0", width - #text) .. text
      end
      v.id = "var_" .. text
      project.next_var = project.next_var + 1
    end
    for _, l in ipairs(t.lists) do
      l.id = "list_" .. project.next_list
      project.next_list = project.next_list + 1
    end
  end
  assign_ids(project.stage)
  for _, t in ipairs(project.sprites) do assign_ids(t) end
  project.broadcast_ids = project.broadcast_ids or {}
  project.broadcast_canon = project.broadcast_canon or {}
  local declared = {}
  for _, name in ipairs(project.broadcasts) do
    local key = name:lower()
    if not project.broadcast_canon[key] then
      project.broadcast_canon[key] = name
      project.broadcast_ids[name] = "broadcast_" .. project.next_broadcast
      project.next_broadcast = project.next_broadcast + 1
      declared[#declared + 1] = name
    end
  end
  project.broadcasts = declared
end

local function var_lookup(target)
  local map = target._var_map
  if map then return map end
  map = {}
  for _, v in ipairs(target.variables) do
    local key = v.lua_name or v.name
    if map[key] == nil then map[key] = v end
  end
  for _, v in ipairs(target.variables) do
    if map[v.name] == nil then map[v.name] = v end
  end
  target._var_map = map
  return map
end

local function list_lookup(target)
  local map = target._list_map
  if map then return map end
  map = {}
  for _, l in ipairs(target.lists) do
    if map[l.name] == nil then map[l.name] = l end
  end
  target._list_map = map
  return map
end

local function find_var(target, name)
  return var_lookup(target)[name]
end

local function find_list(target, name)
  return list_lookup(target)[name]
end

local function ensure_var(target, name, initial)
  local map = var_lookup(target)
  local v = map[name]
  if v then return v end
  v = { name = name, lua_name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  map[name] = v
  return v
end

local function hidden_name(target, base)
  local vmap = var_lookup(target)
  local lmap = list_lookup(target)
  target.hidden_counter = (target.hidden_counter or 0) + 1
  local candidate = base .. "$" .. target.hidden_counter
  while vmap[candidate] or lmap[candidate] do
    target.hidden_counter = target.hidden_counter + 1
    candidate = base .. "$" .. target.hidden_counter
  end
  return candidate
end

local function ensure_hidden_var(target, base, initial)
  local name = hidden_name(target, base)
  local v = { name = name, lua_name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  target._var_map[name] = v
  return v
end

local function ensure_list(target, base, items)
  local name = hidden_name(target, base)
  local l = { name = name, items = items or {}, id = "list_" .. project.next_list }
  project.next_list = project.next_list + 1
  target.lists[#target.lists + 1] = l
  target._list_map[name] = l
  return l
end

local function ensure_broadcast(name)
  project.broadcast_ids = project.broadcast_ids or {}
  project.broadcast_canon = project.broadcast_canon or {}
  local key = name:lower()
  local canonical = project.broadcast_canon[key]
  if not canonical then
    canonical = name
    project.broadcast_canon[key] = canonical
    local id = "broadcast_" .. project.next_broadcast
    project.next_broadcast = project.next_broadcast + 1
    project.broadcast_ids[canonical] = id
    project.broadcasts[#project.broadcasts + 1] = canonical
  end
  return project.broadcast_ids[canonical]
end

local function canonical_broadcast(name)
  return project.broadcast_canon and project.broadcast_canon[name:lower()] or name
end
M.project = project
M.const = const
M.const_str = const_str
M.const_num = const_num
M.parse_project = parse_project
M.find_var = find_var
M.find_list = find_list
M.ensure_var = ensure_var
M.hidden_name = hidden_name
M.ensure_hidden_var = ensure_hidden_var
M.ensure_list = ensure_list
M.ensure_broadcast = ensure_broadcast
M.canonical_broadcast = canonical_broadcast
return M
end
