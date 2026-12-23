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
local input_path = core.input_path
local copy_scope = core.copy_scope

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
    if op == "+" then return a + b end
    if op == "-" then return a - b end
    if op == "*" then return a * b end
    if op == "/" then return a / b end
    if op == "//" then return math.floor(a / b) end
    if op == "^" then return a ^ b end
    if op == "%" then return a % b end
    if op == ".." then return tostring(a) .. tostring(b) end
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
      elseif f.fkind == 1 then all_pos = false; items[f.key.value] = const(f.value, env)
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

local function parse_variables(tbl)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "variable " .. entry.name; out[#out + 1] = { name = entry.name, value = const(entry.value, project.env), id = nil }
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
      local bools = infer_boolean_params(fn.proto, params)
      for _, p in ipairs(params) do
        if bools[p.name] then p.type = "boolean"; p.default = "false" end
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

-- -- project modules ---------------------------------------------------------

-- A decompiled project is split across stage.lua, sprites/<name>.lua and
-- sprites/<name>/<group>.lua; project.lua assembles them with require, and a
-- split target assembles its scripts with scratch.scripts{...} or
-- scratch.merge{...}.  Resolve all of that here so the rest of the compiler
-- sees one table, exactly as it did for the single-file layout.

local function module_dir()
  return input_path:match("^(.*[/\\])") or ""
end

local function module_file(name)
  return module_dir() .. (name:gsub("%.", "/")) .. ".lua"
end

local function module_name(node)
  if not is_node(node) then return nil end
  if node.kind == "paren" then return module_name(node.e) end
  if node.kind ~= "call" then return nil end
  local fn = node.fn
  if not (is_node(fn) and fn.kind == "name" and fn.name == "require") then return nil end
  local arg = (node.args or {})[1]
  if not (is_node(arg) and arg.kind == "str") then return nil end
  return arg.value
end

local resolve
local load_module
local resolve_top_file
local resolve_expr
local resolve_block
local resolve_stmt
local resolve_function_proto

local function literal_node(value, line)
  if value == nil then return { kind = "nil", line = line } end
  if value == true then return { kind = "true", line = line } end
  if value == false then return { kind = "false", line = line } end
  if type(value) == "number" then
    if value == math.floor(value) and value >= -9007199254740992 and value <= 9007199254740992 then
      return { kind = "int", value = value, line = line }
    end
    return { kind = "num", value = value, line = line }
  end
  return { kind = "str", value = tostring(value), line = line }
end

local function shallow_copy(node)
  local out = {}
  for k, v in pairs(node) do out[k] = v end
  return out
end

resolve_function_proto = function(proto, defs, stack, outer_scope)
  if not proto then return nil end
  local scope = copy_scope(outer_scope)
  for _, pname in ipairs(proto.params or {}) do scope[pname] = true end
  local body = resolve_block(proto.body or {}, defs, stack, scope)
  return {
    line = proto.line, nparams = proto.nparams, params = proto.params,
    is_vararg = proto.is_vararg, body = body,
  }
end

local function resolve_lhs(expr, defs, stack, scope)
  if is_node(expr) and expr.kind == "name" then
    if not (scope and scope[expr.name]) and defs[expr.name] then
      fail(expr, "top-level definition '" .. expr.name .. "' cannot be assigned inside a script")
    end
    return expr
  end
  return resolve_expr(expr, defs, stack, scope)
end

resolve_stmt = function(stmt, defs, stack, scope)
  if not is_node(stmt) then return stmt end
  local k = stmt.kind
  if k == "local" then
    local rhs = {}
    for i, e in ipairs(stmt.rhs or {}) do rhs[i] = resolve_expr(e, defs, stack, scope) end
    for _, name in ipairs(stmt.names or {}) do scope[name] = true end
    local out = shallow_copy(stmt)
    out.rhs = rhs
    return out
  elseif k == "localfunc" then
    local name = stmt.names and stmt.names[1]
    if name then scope[name] = true end
    local out = shallow_copy(stmt)
    out.proto = resolve_function_proto(stmt.proto, defs, stack, scope)
    return out
  elseif k == "assign" then
    local lhs, rhs = {}, {}
    for i, e in ipairs(stmt.lhs or {}) do lhs[i] = resolve_lhs(e, defs, stack, scope) end
    for i, e in ipairs(stmt.rhs or {}) do rhs[i] = resolve_expr(e, defs, stack, scope) end
    local out = shallow_copy(stmt)
    out.lhs, out.rhs = lhs, rhs
    return out
  elseif k == "expr" then
    local out = shallow_copy(stmt)
    out.e = resolve_expr(stmt.e, defs, stack, scope)
    return out
  elseif k == "do" then
    local out = shallow_copy(stmt)
    out.body = resolve_block(stmt.body or {}, defs, stack, copy_scope(scope))
    return out
  elseif k == "while" then
    local out = shallow_copy(stmt)
    out.e = resolve_expr(stmt.e, defs, stack, scope)
    out.body = resolve_block(stmt.body or {}, defs, stack, copy_scope(scope))
    return out
  elseif k == "repeat" then
    local body_scope = copy_scope(scope)
    local body = resolve_block(stmt.body or {}, defs, stack, body_scope)
    local out = shallow_copy(stmt)
    out.body = body
    out.e = resolve_expr(stmt.e, defs, stack, body_scope)
    return out
  elseif k == "if" then
    local conds, blocks = {}, {}
    for i, c in ipairs(stmt.conds or {}) do conds[i] = resolve_expr(c, defs, stack, scope) end
    for i, b in ipairs(stmt.blocks or {}) do
      blocks[i] = resolve_block(b, defs, stack, copy_scope(scope))
    end
    local out = shallow_copy(stmt)
    out.conds, out.blocks = conds, blocks
    out.elsebody = resolve_block(stmt.elsebody or {}, defs, stack, copy_scope(scope))
    return out
  elseif k == "numfor" then
    local out = shallow_copy(stmt)
    out.start = resolve_expr(stmt.start, defs, stack, scope)
    out.limit = resolve_expr(stmt.limit, defs, stack, scope)
    out.step = stmt.step and resolve_expr(stmt.step, defs, stack, scope) or nil
    local body_scope = copy_scope(scope)
    if stmt.var then body_scope[stmt.var] = true end
    out.body = resolve_block(stmt.body or {}, defs, stack, body_scope)
    return out
  elseif k == "genfor" then
    local exprs = {}
    for i, e in ipairs(stmt.exprs or {}) do exprs[i] = resolve_expr(e, defs, stack, scope) end
    local body_scope = copy_scope(scope)
    for _, v in ipairs(stmt.vars or {}) do body_scope[v] = true end
    local out = shallow_copy(stmt)
    out.exprs = exprs
    out.body = resolve_block(stmt.body or {}, defs, stack, body_scope)
    return out
  elseif k == "return" then
    local rhs = {}
    for i, e in ipairs(stmt.rhs or {}) do rhs[i] = resolve_expr(e, defs, stack, scope) end
    local out = shallow_copy(stmt)
    out.rhs = rhs
    return out
  end
  return stmt
end

resolve_block = function(stmts, defs, stack, scope)
  local out = {}
  for i, stmt in ipairs(stmts or {}) do
    out[i] = resolve_stmt(stmt, defs, stack, scope)
  end
  return out
end

local function table_field_node(tbl, key)
  if not (is_node(tbl) and tbl.kind == "table") then return nil end
  if not (is_node(key) and (key.kind == "str" or key.kind == "int" or key.kind == "num")) then return nil end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 0 and key.kind ~= "str" then
      local idx = key.value
      if type(idx) == "number" and idx % 1 == 0 and idx >= 1 then
        local n = 0
        for _, g in ipairs(tbl.fields or {}) do
          if g.fkind == 0 then
            n = n + 1
            if n == idx then return g.value end
          end
        end
      end
    elseif f.fkind == 1 and is_node(f.key) and f.key.kind == "str" and key.kind == "str"
        and f.key.value == key.value then
      return f.value
    end
  end
  return nil
end

resolve_expr = function(node, defs, stack, scope)
  if not is_node(node) then return node end
  local k = node.kind
  if k == "name" then
    if scope and scope[node.name] then return node end
    local def = defs[node.name]
    if def == nil then return node end
    if def.kind == "scratch_module" then
      return { kind = "name", name = "scratch", line = node.line }
    end
    local key = "@" .. node.name
    if stack[key] then
      if is_node(def) and def.kind == "function" then
        fail(node, "recursive top-level function '" .. node.name .. "' is not supported")
      end
      fail(node, "cyclic top-level definition involving '" .. node.name .. "'")
    end
    stack[key] = true
    local resolved
    local mod = module_name(def)
    if mod and mod ~= "scratch" then
      resolved = load_module(mod, def, stack)
    else
      resolved = resolve_expr(def, defs, stack, nil)
    end
    stack[key] = nil
    if is_node(resolved) and resolved.kind == "function" and not resolved.origin_name then
      resolved = shallow_copy(resolved)
      resolved.origin_name = node.name
    end
    return resolved
  end
  if k == "function" then
    return {
      kind = "function", line = node.line,
      proto = resolve_function_proto(node.proto, defs, stack, scope),
    }
  end
  if k == "table" then
    local fields = {}
    for i, f in ipairs(node.fields or {}) do
      fields[i] = {
        fkind = f.fkind,
        key = f.key and resolve_expr(f.key, defs, stack, scope) or nil,
        value = resolve_expr(f.value, defs, stack, scope),
      }
    end
    return { kind = "table", fields = fields, line = node.line }
  end
  if k == "index" then
    local obj = resolve_expr(node.obj, defs, stack, scope)
    local key = resolve_expr(node.key, defs, stack, scope)
    local field = table_field_node(obj, key)
    if field ~= nil then return field end
    return { kind = "index", line = node.line, obj = obj, key = key }
  end
  if k == "call" then
    local mod = module_name(node)
    if mod then
      if mod == "scratch" then return node end
      return load_module(mod, node, stack)
    end
    local fn = resolve_expr(node.fn, defs, stack, scope)
    local args = {}
    for i, a in ipairs(node.args or {}) do args[i] = resolve_expr(a, defs, stack, scope) end
    if is_node(fn) and fn.kind == "name" and fn.name == "print" and not (scope and scope["print"]) then
      fail(node, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
    end
    return { kind = "call", fn = fn, args = args, line = node.line }
  end
  if k == "methodcall" then
    local args = {}
    for i, a in ipairs(node.args or {}) do args[i] = resolve_expr(a, defs, stack, scope) end
    return {
      kind = "methodcall", line = node.line,
      obj = resolve_expr(node.obj, defs, stack, scope),
      name = node.name, args = args,
    }
  end
  if k == "binop" then
    return {
      kind = "binop", op = node.op, line = node.line,
      a = resolve_expr(node.a, defs, stack, scope),
      b = resolve_expr(node.b, defs, stack, scope),
    }
  end
  if k == "unop" then
    return {
      kind = "unop", op = node.op, line = node.line,
      a = resolve_expr(node.a, defs, stack, scope),
    }
  end
  if k == "paren" then
    local inner = resolve_expr(node.e, defs, stack, scope)
    if is_node(inner) and (inner.kind == "table" or inner.kind == "function") then
      return inner
    end
    return { kind = "paren", e = inner, line = node.line }
  end
  return node
end

resolve_top_file = function(ast, stack)
  local defs = {}
  local env = {}
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "local" then
      for i, name in ipairs(stmt.names or {}) do
        local rhs = (stmt.rhs or {})[i]
        if rhs and module_name(rhs) == "scratch" then
          defs[name] = { kind = "scratch_module", line = stmt.line }
        elseif rhs == nil then
          defs[name] = { kind = "nil", line = stmt.line }
          env[name] = nil
        else
          local ok, val = pcall(const, rhs, env)
          if ok and (type(val) == "number" or type(val) == "string" or type(val) == "boolean") then
            defs[name] = literal_node(val, stmt.line)
            env[name] = val
          else
            defs[name] = rhs
            if ok then env[name] = val end
          end
        end
      end
    elseif stmt.kind == "localfunc" then
      local name = stmt.names and stmt.names[1]
      if name then
        defs[name] = { kind = "function", proto = stmt.proto, line = stmt.line }
      end
    elseif stmt.kind == "assign" then
      local lhs = (stmt.lhs or {})[1]
      local rhs = (stmt.rhs or {})[1]
      if lhs and lhs.kind == "name" and rhs then
        local ok, val = pcall(const, rhs, env)
        if ok and (type(val) == "number" or type(val) == "string" or type(val) == "boolean") then
          defs[lhs.name] = literal_node(val, stmt.line)
          env[lhs.name] = val
        else
          defs[lhs.name] = rhs
          if ok then env[lhs.name] = val end
        end
      end
    end
  end
  local ret = nil
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "return" then ret = (stmt.rhs or {})[1] end
  end
  if not ret then return nil, env end
  return resolve_expr(ret, defs, stack, {}), env
end

load_module = function(name, node, stack)
  if stack[name] then fail(node, "circular require of '" .. name .. "'") end
  local path = module_file(name)
  local ok, ast = pcall(s2l_parse, path)
  if not ok or type(ast) ~= "table" or ast.body == nil then
    fail(node, "cannot read module '" .. name .. "' (" .. path .. ")")
  end
  stack[name] = true
  local resolved = resolve_top_file(ast, stack)
  stack[name] = nil
  if not resolved then fail(node, "module '" .. name .. "' must end with a return value") end
  return resolved
end

local function combine_modules(kind, tbl, node, stack)
  local fields = {}
  for _, f in ipairs(tbl.fields or {}) do
    local resolved = nil
    local name = nil
    if f.fkind ~= 1 then
      if is_node(f.value) and f.value.kind == "table" then
        resolved = f.value
      else
        if is_node(f.value) and f.value.kind == "str" then
          name = f.value.value
        else
          name = module_name(f.value)
        end
        if not name then fail(node, "scratch." .. kind .. " takes a list of module names") end
        resolved = load_module(name, node, stack)
      end
    end
    if not resolved then fail(node, "scratch." .. kind .. " takes a list of module names") end
    if not (is_node(resolved) and resolved.kind == "table") then
      fail(node, "module '" .. tostring(name or "?") .. "' must return a table")
    end
    for _, inner in ipairs(resolved.fields or {}) do
      if kind == "scripts" then
        if inner.fkind == 1 then
          fail(node, "script module '" .. tostring(name or "?") .. "' must return a list of scripts")
        end
      elseif inner.fkind ~= 1 then
        fail(node, "merge module '" .. tostring(name or "?") .. "' must return a keyed table")
      end
      fields[#fields + 1] = inner
    end
  end
  return { kind = "table", fields = fields, line = node.line }
end

resolve = function(node, stack)
  if not is_node(node) then return node end
  local name = module_name(node)
  if name then return load_module(name, node, stack) end
  if node.kind == "call" then
    local fn = node.fn
    if is_node(fn) and fn.kind == "index" and is_node(fn.obj) and fn.obj.kind == "name" and
        fn.obj.name == "scratch" and is_node(fn.key) and
        (fn.key.value == "scripts" or fn.key.value == "merge") then
      local arg = (node.args or {})[1]
      if is_node(arg) and arg.kind == "table" then
        return combine_modules(fn.key.value, arg, node, stack)
      end
    end
  end
  if node.kind == "table" then
    local fields = {}
    for _, f in ipairs(node.fields or {}) do
      fields[#fields + 1] = { fkind = f.fkind, key = f.key, value = resolve(f.value, stack) }
    end
    return { kind = "table", fields = fields, line = node.line }
  end
  return node
end

-- A script too long for one file is emitted as a hat that calls `part_N`, with
-- each part a module returning a function.  Inline them here so the compiler
-- sees one ordinary script body instead of unknown function calls.
local function inline_block(body, helpers)
  local out = {}
  for _, stmt in ipairs(body or {}) do
    local helper = nil
    if stmt.kind == "expr" and is_node(stmt.e) and stmt.e.kind == "call" then
      local fn = stmt.e.fn
      if is_node(fn) and fn.kind == "name" then helper = helpers[fn.name] end
    end
    if helper then
      for _, inner in ipairs(inline_block(helper.proto and helper.proto.body or {}, helpers)) do
        out[#out + 1] = inner
      end
    else
      out[#out + 1] = stmt
    end
  end
  return out
end

local inline_helpers = function(node, helpers)
  if not is_node(node) then return node end
  if node.kind == "name" and helpers[node.name] then return helpers[node.name] end
  if node.kind == "function" and node.proto then
    node.proto.body = inline_block(node.proto.body, helpers)
    return node
  end
  if node.kind == "table" then
    for _, f in ipairs(node.fields or {}) do
      f.value = inline_helpers(f.value, helpers)
    end
    return node
  end
  if node.kind == "call" then
    for index, arg in ipairs(node.args or {}) do
      node.args[index] = inline_helpers(arg, helpers)
    end
    return node
  end
  return node
end

local collect_helpers = function(ast, stack)
  local helpers = {}
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "local" and #(stmt.names or {}) == 1 and #(stmt.rhs or {}) == 1 then
      local module = module_name(stmt.rhs[1])
      if module and module ~= "scratch" then
        local resolved = load_module(module, stmt, stack)
        if is_node(resolved) and resolved.kind == "function" then
          helpers[stmt.names[1]] = resolved
        end
      elseif is_node(stmt.rhs[1]) and stmt.rhs[1].kind == "function" then
        helpers[stmt.names[1]] = stmt.rhs[1]
      end
    end
    if (stmt.kind == "localfunc" or stmt.kind == "function") and type(stmt.proto) == "table"
        and stmt.names and stmt.names[1] then
      helpers[stmt.names[1]] = { kind = "function", proto = stmt.proto, line = stmt.line }
    end
  end
  return helpers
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
  local v = get_field(tbl, "variables"); if v then t.variables = parse_variables(v) end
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
    for _, v in ipairs(t.variables) do
      v.id = "var_" .. project.next_var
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

local function find_var(target, name)
  local found = nil
  for _, v in ipairs(target.variables) do
    if found == nil and v.name == name then found = v end
  end
  return found
end

local function find_list(target, name)
  local found = nil
  for _, l in ipairs(target.lists) do
    if found == nil and l.name == name then found = l end
  end
  return found
end

local function ensure_var(target, name, initial)
  local v = find_var(target, name)
  if v then return v end
  v = { name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  return v
end

local function hidden_name(target, base)
  target.hidden_counter = (target.hidden_counter or 0) + 1
  local candidate = base .. "$" .. target.hidden_counter
  while find_var(target, candidate) or find_list(target, candidate) do
    target.hidden_counter = target.hidden_counter + 1
    candidate = base .. "$" .. target.hidden_counter
  end
  return candidate
end

local function ensure_hidden_var(target, base, initial)
  local name = hidden_name(target, base)
  local v = { name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  return v
end

local function ensure_list(target, base, items)
  local name = hidden_name(target, base)
  local l = { name = name, items = items or {}, id = "list_" .. project.next_list }
  project.next_list = project.next_list + 1
  target.lists[#target.lists + 1] = l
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
