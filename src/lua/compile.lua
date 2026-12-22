-- Lua -> Scratch 3 compiler for the C s2l host.
--
-- The C side exports the engine's parsed AST as Lua tables (s2l_parse); this
-- module turns that AST into a project.json block graph and writes a store-only
-- .sb3. It is deliberately self-contained: no Python, no external Lua modules.

local base = (arg[0]:match("^(.*/)") or "")
local json = dofile(base .. "json.lua")
local null = json.null
local array = json.array

local input_path = arg[1] or "<input>"
local output_path = arg[2] or "out.sb3"
local assets_dir = arg[3] and arg[3] ~= "--stats" and arg[3] or nil
local want_stats = false
for i = 1, #arg do if arg[i] == "--stats" then want_stats = true end end

local function fail(node, message)
  local line = node and node.line or 0
  error(string.format("%s:%d: %s", input_path, line, message), 0)
end

local function is_node(v) return type(v) == "table" and v.kind ~= nil end

local function unparen(expr)
  while is_node(expr) and expr.kind == "paren" do expr = expr.e end
  return expr
end

local function copy_scope(scope)
  local out = {}
  for k, v in pairs(scope or {}) do out[k] = v end
  return out
end

local function get_field(tbl, name)
  if not is_node(tbl) or tbl.kind ~= "table" then return nil end
  local found = nil
  for _, f in ipairs(tbl.fields or {}) do
    if found == nil and f.fkind == 1 and f.key and f.key.kind == "str" and f.key.value == name then
      found = f.value
    end
  end
  return found
end

local function positional(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 0 then out[#out + 1] = f.value end
  end
  return out
end

local function keyed(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 1 and f.key and f.key.kind == "str" then
      out[#out + 1] = { name = f.key.value, value = f.value }
    end
  end
  return out
end

local function numstr(v)
  if type(v) ~= "number" then return tostring(v) end
  if v ~= v then return "" end
  if v == math.floor(v) and v >= -9007199254740992 and v <= 9007199254740992 then
    return string.format("%d", v)
  end
  return tostring(v)
end

local function scratch_string(v)
  if v == nil or v == null then return "" end
  if v == true then return "true" end
  if v == false then return "false" end
  if type(v) == "number" then return numstr(v) end
  return tostring(v)
end

-- ---------------------------------------------------------------------------
-- Constant evaluation used by the project specification
-- ---------------------------------------------------------------------------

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

local PLACEHOLDER_SVG = '<svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="1" height="1" viewBox="0 0 1 1"><rect width="1" height="1" fill="#ffffff"/></svg>'
local PLACEHOLDER_MD5 = "8eb1b6c33e8df4193b7480a1900e9ff6"
local PLACEHOLDER_WAV = "RIFF" .. string.char(36, 0, 0, 0) .. "WAVEfmt " ..
  string.char(16, 0, 0, 0, 1, 0, 1, 0, 68, 172, 0, 0, 136, 88, 1, 0, 2, 0, 16, 0) ..
  "data" .. string.char(0, 0, 0, 0)

local project = {
  name = "Scratch project", fps = 30, broadcasts = {}, env = {},
  stage = nil, sprites = {}, next_var = 1, next_list = 1, next_broadcast = 1,
  assets = {}, asset_set = {},
}

local function add_asset(name, data)
  if project.asset_set[name] then return end
  project.asset_set[name] = true
  project.assets[#project.assets + 1] = { name = name, data = data }
end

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

-- ---------------------------------------------------------------------------
-- Block builder and input encoding
-- ---------------------------------------------------------------------------

local Builder = {}
Builder.__index = Builder

function Builder.new()
  return setmetatable({ blocks = {}, n = 0 }, Builder)
end

function Builder:add(opcode, parent, opts)
  self.n = self.n + 1
  local id = string.format("b%08d", self.n)
  opts = opts or {}
  local b = {
    opcode = opcode, next = null, parent = parent or null,
    inputs = {}, fields = {}, shadow = opts.shadow and true or false,
    topLevel = opts.topLevel and true or false,
  }
  if opts.topLevel then b.x = opts.x or 0; b.y = opts.y or 0 end
  if opts.mutation then b.mutation = opts.mutation end
  if opts.fields then b.fields = opts.fields end
  if opts.inputs then b.inputs = opts.inputs end
  self.blocks[id] = b
  return id
end

function Builder:link(prev, nxt)
  if prev and self.blocks[prev] then self.blocks[prev].next = nxt end
end

function Builder:set_inputs(id, inputs)
  self.blocks[id].inputs = inputs or {}
end

local function ref_prim(value, typ)
  return { kind = "prim", value = value, typ = typ or 4 }
end

local function ref_input(ref, default_type, boolean)
  if ref.kind == "listobj" then ref = { kind = "list", name = ref.name, id = ref.id } end
  if ref.kind == "prim" then
    local typ = (ref.typ == 4 or ref.typ == 10) and ref.typ or default_type
    return { 1, { typ, scratch_string(ref.value) } }
  end
  if boolean then
    if ref.kind == "block" then return { 2, ref.id } end
    if ref.kind == "var" then return { 2, { 12, ref.name, ref.id } } end
    if ref.kind == "list" then return { 2, { 13, ref.name, ref.id } } end
    if ref.kind == "target" then return { 1, { 10, ref.value or "" } } end
    return { 1, { 10, "" } }
  end
  if ref.kind == "block" then return { 3, ref.id, { default_type, "" } } end
  if ref.kind == "var" then return { 3, { 12, ref.name, ref.id }, { default_type, "" } } end
  if ref.kind == "list" then return { 3, { 13, ref.name, ref.id }, { default_type, "" } } end
  if ref.kind == "target" then return { 1, { 10, ref.value or "" } } end
  return { 1, { default_type, "" } }
end

-- ---------------------------------------------------------------------------
-- Compiler
-- ---------------------------------------------------------------------------

local Ctx = {}
Ctx.__index = Ctx

function Ctx.new(compiler, target)
  return setmetatable({
    compiler = compiler, target = target, scopes = {}, env = project.env,
    builder = compiler.builder, current_proc = nil, loops = {}, inline_stack = {},
    predeclared_stack = {},
  }, Ctx)
end

function Ctx:push() self.scopes[#self.scopes + 1] = {} end
function Ctx:pop() self.scopes[#self.scopes] = nil end
function Ctx:bind(name, value) self.scopes[#self.scopes][name] = value end
function Ctx:lookup(name)
  local found = nil
  for i = #self.scopes, 1, -1 do
    if found == nil and self.scopes[i][name] ~= nil then found = self.scopes[i][name] end
  end
  return found
end

local Compiler = {}
Compiler.__index = Compiler

function Compiler.new()
  return setmetatable({ builder = nil, target = nil, hidden = 0, env = project.env }, Compiler)
end

local METHODS = {
  move = { "motion_movesteps", { STEPS = "value" } },
  turn_right = { "motion_turnright", { DEGREES = "value" } },
  turn_left = { "motion_turnleft", { DEGREES = "value" } },
  goto_xy = { "motion_gotoxy", { X = "value", Y = "value" } },
  set_x = { "motion_setx", { X = "value" } },
  set_y = { "motion_sety", { Y = "value" } },
  change_x = { "motion_changexby", { DX = "value" } },
  change_y = { "motion_changeyby", { DY = "value" } },
  say = { "looks_say", { MESSAGE = "value" } },
  say_for = { "looks_sayforsecs", { MESSAGE = "value", SECS = "value" } },
  think = { "looks_think", { MESSAGE = "value" } },
  show = { "looks_show", {} },
  hide = { "looks_hide", {} },
  set_size = { "looks_setsizeto", { SIZE = "value" } },
  change_size = { "looks_changesizeby", { CHANGE = "value" } },
  delete_clone = { "control_delete_this_clone", {} },
  wait = { "control_wait", { DURATION = "value" } },
}

local METHOD_NAMES = {
  create_clone = true, ["goto"] = true, goto_ = true, go_to = true,
  pen_clear = true, stamp = true, pen_down = true, pen_up = true,
  set_pen_color = true, set_pen_size = true, set_pen_shade = true, set_pen_hue = true,
  change_pen_size = true, change_pen_shade = true, change_pen_hue = true,
  set_pen_color_param = true, change_pen_color_param = true,
  next_costume = true, set_rotation_style = true, point_towards = true,
  glide_to_xy = true, glide_to = true, bounce_on_edge = true, next_backdrop = true,
  think_for = true, of = true, change_volume = true, set_sound_effect = true,
  change_sound_effect = true, clear_sound_effects = true, stop_all_sounds = true,
  switch_costume = true, switch_backdrop = true, switch_backdrop_and_wait = true,
  go_to_front_back = true, go_forward_backward = true, change_effect = true,
  set_effect = true, touching = true, touching_color = true,
  color_touching_color = true, distance_to = true, ask_and_wait = true,
  set_drag_mode = true, play_sound = true, play_sound_until_done = true,
  set_volume = true, clear_graphic_effects = true, broadcast = true,
  broadcast_and_wait = true,
}
for name in pairs(METHODS) do METHOD_NAMES[name] = true end

local function method_args(spec)
  local keys = {}
  for k in pairs(spec[2]) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

function Compiler:set_inputs(id, inputs) self.builder:set_inputs(id, inputs) end

function Compiler:path_of(expr)
  if not is_node(expr) then return nil end
  if expr.kind == "name" then return { expr.name } end
  if expr.kind == "index" then
    local p = self:path_of(expr.obj)
    if not p then return nil end
    local key = expr.key
    if key.kind == "str" then p[#p + 1] = key.value
    elseif key.kind == "int" then p[#p + 1] = key.value
    else return nil end
    return p
  end
  return nil
end

local function same_path(a, b)
  if not a or not b or #a ~= #b then return false end
  local same = true
  for i = 1, #a do if a[i] ~= b[i] then same = false end end
  return same
end

local TARGET_PROPERTIES = {
  x = true, y = true, direction = true, size = true, visible = true,
  volume = true, costume_number = true, costume_name = true,
  backdrop_number = true, backdrop_name = true,
}

function Compiler:path_of_ctx(expr, ctx)
  local path = self:path_of(expr)
  if not path then return nil end
  local first = path[1]
  if first ~= "self" and first ~= "stage" and first ~= "scratch" then
    local b = ctx:lookup(first)
    if b and b.kind == "target" then
      path[1] = b.is_self and "self" or "stage"
    end
  end
  return path
end

function Compiler:target_for_path(path, ctx)
  if path[1] == "self" then return ctx.target, 2 end
  if path[1] == "stage" then return project.stage, 2 end
  if path[1] == "scratch" and path[2] == "stage" then return project.stage, 3 end
  return nil, 0
end

function Compiler:resolve_var(expr, ctx, quiet)
  local path = self:path_of_ctx(expr, ctx)
  if not path then return nil end
  local target, at = self:target_for_path(path, ctx)
  if not target then return nil end
  if #path == at + 1 and (path[at] == "vars" or path[at] == "n" or path[at] == "s") then
    local v = find_var(target, path[at + 1])
    if not v then
      if quiet then return nil end
      fail(expr, "unknown variable '" .. tostring(path[at + 1]) .. "'")
    end
    return { kind = "var", name = v.name, id = v.id, target = target }
  end
  if #path == at + 1 and path[at] == "lists" then
    local l = find_list(target, path[at + 1])
    if not l then
      if quiet then return nil end
      fail(expr, "unknown list '" .. tostring(path[at + 1]) .. "'")
    end
    return { kind = "listobj", name = l.name, id = l.id, binding = l, target = target }
  end
  if #path == at then
    local name = path[at]
    if name and not TARGET_PROPERTIES[name] then
      local v = find_var(target, name)
      if v then return { kind = "var", name = v.name, id = v.id, target = target } end
      local l = find_list(target, name)
      if l then return { kind = "listobj", name = l.name, id = l.id, binding = l, target = target } end
      if quiet then return nil end
      fail(expr, "unknown variable or list '" .. tostring(name) .. "'")
    end
  end
  return nil
end

function Compiler:resolve_target(expr, ctx)
  if not is_node(expr) then return nil end
  if expr.kind == "paren" then return self:resolve_target(expr.e, ctx) end
  if expr.kind == "name" then
    local b = ctx:lookup(expr.name)
    if b then
      if b.kind == "target" then return b end
      return nil
    end
  end
  local path = self:path_of_ctx(expr, ctx)
  if not path then return nil end
  if path[1] == "self" and #path == 1 then
    return { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  end
  if path[1] == "stage" and #path == 1 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  if path[1] == "scratch" and path[2] == "stage" and #path == 2 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  return nil
end

local function list_alias_ref(lb)
  return { kind = "listobj", name = lb.name, id = lb.id, binding = lb.binding,
    fields = lb.fields, children = lb.children }
end

function Compiler:resolve_list(expr, ctx)
  if not is_node(expr) then return nil end
  if expr.kind == "paren" then return self:resolve_list(expr.e, ctx) end
  if expr.kind == "str" then
    local l = find_list(ctx.target, expr.value) or find_list(project.stage, expr.value)
    if l then return { kind = "listobj", name = l.name, id = l.id, binding = l } end
    return nil
  end
  if expr.kind == "name" then
    local b = ctx:lookup(expr.name)
    if b then
      if b.kind == "listobj" or b.kind == "list" then return list_alias_ref(b) end
      return nil
    end
    local l = find_list(ctx.target, expr.name) or find_list(project.stage, expr.name)
    if l then return { kind = "listobj", name = l.name, id = l.id, binding = l } end
    return nil
  end
  if expr.kind == "index" then
    local var = self:resolve_var(expr, ctx, true)
    if var then
      if var.kind == "listobj" or var.kind == "list" then return list_alias_ref(var) end
      return nil
    end
    local obj = self:resolve_list(expr.obj, ctx)
    if obj then
      local key = expr.key
      local key_name = nil
      if key and key.kind == "str" then key_name = key.value
      elseif key and key.kind == "int" then key_name = key.value end
      if key_name ~= nil and obj.children and obj.children[key_name] then
        return list_alias_ref(obj.children[key_name])
      end
    end
    return nil
  end
  return nil
end

function Compiler:find_procedure(ctx, name)
  for _, p in ipairs(ctx.target.procedures) do
    if p.key == name then return p end
  end
  return nil
end

function Compiler:read_property(expr, ctx, parent)
  local path = self:path_of_ctx(expr, ctx)
  if not path then return nil end
  local target, prop = nil, nil
  if path[1] == "self" and #path == 2 then target = ctx.target; prop = path[2]
  elseif path[1] == "stage" and #path == 2 then target = project.stage; prop = path[2]
  elseif path[1] == "scratch" and path[2] == "stage" and #path == 3 then target = project.stage; prop = path[3]
  end
  if not target then return nil end
  local opcode = ({ x = "motion_xposition", y = "motion_yposition",
    direction = "motion_direction", size = "looks_size", volume = "sound_volume",
    costume_number = "looks_costumenumbername", costume_name = "looks_costumenumbername",
    backdrop_number = "looks_backdropnumbername", backdrop_name = "looks_backdropnumbername" })[prop]
  if not opcode then
    if TARGET_PROPERTIES[prop] then
      fail(expr, "property '" .. tostring(prop) .. "' cannot be read in Scratch")
    end
    return nil
  end
  local id = self.builder:add(opcode, parent)
  if prop == "costume_number" or prop == "costume_name" then
    self.builder.blocks[id].fields = { NUMBER_NAME = { prop == "costume_number" and "number" or "name", null } }
  elseif prop == "backdrop_number" or prop == "backdrop_name" then
    self.builder.blocks[id].fields = { NUMBER_NAME = { prop == "backdrop_number" and "number" or "name", null } }
  end
  return { kind = "block", id = id }
end

function Compiler:value_input(expr, ctx, owner, default_type)
  local ref = self:expr(expr, ctx, owner)
  return ref_input(ref, default_type or 4, false)
end

function Compiler:bool_input(expr, ctx, owner)
  if is_node(expr) and expr.kind == "call" and expr.fn and expr.fn.kind == "index"
      and expr.fn.obj and expr.fn.obj.kind == "name" and expr.fn.obj.name == "scratch"
      and expr.fn.key.value == "bool" then
    expr = expr.args[1]
  end
  if is_node(expr) and (expr.kind == "true" or expr.kind == "false" or expr.kind == "int"
      or expr.kind == "num" or expr.kind == "str") then
    return { 1, { 10, scratch_string(const(expr, self.env)) } }
  end
  local ref = self:expr(expr, ctx, owner)
  return ref_input(ref, 10, true)
end

function Compiler:menu_input(expr, ctx, owner, menu_opcode, field_name, default)
  local literal = nil
  local literal_kinds = { str = true, int = true, num = true, ["true"] = true, ["false"] = true }
  if type(expr) == "table" and expr.kind and literal_kinds[expr.kind] then
    literal = const(expr, self.env)
  end
  if literal ~= nil then
    local id = self.builder:add(menu_opcode, owner, {
      shadow = true, fields = { [field_name] = { scratch_string(literal), null } },
    })
    return { 1, id }, id
  end
  local ref = self:expr(expr, ctx, owner)
  if ref.kind == "target" then
    local value = ref.value or ""
    if ref.is_self then value = ref.spec and ref.spec.is_stage and "_stage_" or "_myself_" end
    local id = self.builder:add(menu_opcode, owner, {
      shadow = true, fields = { [field_name] = { value, null } },
    })
    return { 1, id }, id
  end
  local id = self.builder:add(menu_opcode, owner, {
    shadow = true, fields = { [field_name] = { "", null } },
  })
  local slot
  if ref.kind == "block" then slot = ref.id
  elseif ref.kind == "var" then slot = { 12, ref.name, ref.id }
  elseif ref.kind == "list" or ref.kind == "listobj" then slot = { 13, ref.name, ref.id }
  else slot = { 10, scratch_string(ref.value) } end
  return { 3, slot, id }, id
end

function Compiler:operator(opcode, parent, inputs)
  local id = self.builder:add(opcode, parent)
  self.builder:set_inputs(id, inputs or {})
  return { kind = "block", id = id }
end

function Compiler:list_from(expr, ctx, parent)
  if is_node(expr) and expr.kind == "str" then
    local name = expr.value
    local l = find_list(ctx.target, name) or find_list(project.stage, name)
    if not l then fail(expr, "unknown list '" .. name .. "'") end
    return { kind = "listobj", name = l.name, id = l.id }
  end
  local ref = self:expr(expr, ctx, parent)
  if ref.kind == "listobj" or ref.kind == "list" then return ref end
  fail(expr, "expected a list")
end

function Compiler:var_from_name(expr, ctx, global_default)
  if not (is_node(expr) and expr.kind == "str") then fail(expr, "variable name must be a string") end
  local name = expr.value
  local v = nil
  if global_default then
    v = find_var(project.stage, name)
  else
    v = find_var(ctx.target, name)
    if not v then v = find_var(project.stage, name) end
  end
  if not v then fail(expr, "unknown variable '" .. name .. "'") end
  return v
end

function Compiler:color_input(expr, ctx, owner)
  local ok, value = pcall(const, expr, self.env)
  if ok then
    local hex = nil
    if type(value) == "number" and value % 1 == 0 and value >= 0 and value <= 0xFFFFFF then
      hex = string.format("#%06x", value)
    elseif type(value) == "string" then
      local text = value:match("^%s*(.-)%s*$")
      if text:match("^#%x%x%x%x%x%x$") then
        hex = text:lower()
      elseif text:match("^#%x%x%x$") then
        hex = "#" .. text:sub(2,2):rep(2) .. text:sub(3,3):rep(2) .. text:sub(4,4):rep(2)
        hex = hex:lower()
      else
        local n = tonumber(text)
        if n and n % 1 == 0 and n >= 0 and n <= 0xFFFFFF then hex = string.format("#%06x", n) end
      end
    end
    if hex then return { 1, { 9, hex } } end
  end
  local ref = self:expr(expr, ctx, owner)
  local slot
  if ref.kind == "block" then slot = ref.id
  elseif ref.kind == "var" then slot = { 12, ref.name, ref.id }
  elseif ref.kind == "list" or ref.kind == "listobj" then slot = { 13, ref.name, ref.id }
  else slot = { 10, scratch_string(ref.value) } end
  return { 3, slot, { 9, "#000000" } }
end

function Compiler:method_block(call, ctx, parent)
  local name = call.name
  local b = self.builder
  if name == "broadcast" or name == "broadcast_and_wait" then
    local bname = const_str(call.args[1], self.env, "broadcast")
    local bid = ensure_broadcast(bname)
    local opcode = name == "broadcast" and "event_broadcast" or "event_broadcastandwait"
    local id = b:add(opcode, parent)
    local mid = b:add("event_broadcast_menu", id, {
      shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
    })
    b:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
    return { kind = "block", id = id }
  end
  if name == "create_clone" then
    local id = b:add("control_create_clone_of", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "control_create_clone_of_menu", "CLONE_OPTION", "_myself_")
    b:set_inputs(id, { CLONE_OPTION = menu })
    return { kind = "block", id = id }
  end
  if name == "goto" or name == "goto_" or name == "go_to" then
    local id = b:add("motion_goto", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "motion_goto_menu", "TO", "")
    b:set_inputs(id, { TO = menu })
    return { kind = "block", id = id }
  end
  if name == "pen_clear" then
    return { kind = "block", id = b:add("pen_clear", parent) }
  end
  if name == "stamp" then
    return { kind = "block", id = b:add("pen_stamp", parent) }
  end
  if name == "pen_down" then
    return { kind = "block", id = b:add("pen_penDown", parent) }
  end
  if name == "pen_up" then
    return { kind = "block", id = b:add("pen_penUp", parent) }
  end
  if name == "set_pen_color" then
    local id = b:add("pen_setPenColorToColor", parent)
    b:set_inputs(id, { COLOR = self:color_input(call.args[1], ctx, id) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_size" then
    local id = b:add("pen_setPenSizeTo", parent)
    b:set_inputs(id, { SIZE = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_shade" then
    local id = b:add("pen_setPenShadeToNumber", parent)
    b:set_inputs(id, { SHADE = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_hue" then
    local id = b:add("pen_setPenHueToNumber", parent)
    b:set_inputs(id, { HUE = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "change_pen_size" or name == "change_pen_shade" or name == "change_pen_hue" then
    local spec = ({
      change_pen_size = { "pen_changePenSizeBy", "SIZE" },
      change_pen_shade = { "pen_changePenShadeBy", "SHADE" },
      change_pen_hue = { "pen_changePenHueBy", "HUE" },
    })[name]
    local id = b:add(spec[1], parent)
    b:set_inputs(id, { [spec[2]] = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_color_param" or name == "change_pen_color_param" then
    local opcode = name == "set_pen_color_param" and "pen_setPenColorParamTo" or "pen_changePenColorParamBy"
    local id = b:add(opcode, parent)
    b.blocks[id].fields = { COLOR_PARAM = { const_str(call.args[1], self.env, "pen color parameter"), null } }
    b:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "next_costume" then
    return { kind = "block", id = b:add("looks_nextcostume", parent) }
  end
  if name == "set_rotation_style" then
    local id = b:add("motion_setrotationstyle", parent)
    b.blocks[id].fields = { STYLE = { const_str(call.args[1], self.env, "rotation style"), null } }
    return { kind = "block", id = id }
  end
  if name == "point_towards" then
    local id = b:add("motion_pointtowards", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "motion_pointtowards_menu", "TOWARDS", "_mouse_")
    b:set_inputs(id, { TOWARDS = menu })
    return { kind = "block", id = id }
  end
  if name == "glide_to_xy" then
    local id = b:add("motion_glidesecstoxy", parent)
    b:set_inputs(id, {
      SECS = self:value_input(call.args[1], ctx, id, 4),
      X = self:value_input(call.args[2], ctx, id, 4),
      Y = self:value_input(call.args[3], ctx, id, 4),
    })
    return { kind = "block", id = id }
  end
  if name == "glide_to" then
    local id = b:add("motion_glideto", parent)
    local menu = self:menu_input(call.args[2], ctx, id, "motion_glideto_menu", "TO", "_mouse_")
    b:set_inputs(id, { SECS = self:value_input(call.args[1], ctx, id, 4), TO = menu })
    return { kind = "block", id = id }
  end
  if name == "bounce_on_edge" then
    return { kind = "block", id = b:add("motion_ifonedgebounce", parent) }
  end
  if name == "next_backdrop" then
    return { kind = "block", id = b:add("looks_nextbackdrop", parent) }
  end
  if name == "think_for" then
    local id = b:add("looks_thinkforsecs", parent)
    b:set_inputs(id, {
      MESSAGE = self:value_input(call.args[1], ctx, id, 10),
      SECS = self:value_input(call.args[2], ctx, id, 4),
    })
    return { kind = "block", id = id }
  end
  if name == "of" then
    local id = b:add("sensing_of", parent)
    b.blocks[id].fields = { PROPERTY = { const_str(call.args[1], self.env, "sensed property"), null } }
    local menu = self:menu_input(call.args[2], ctx, id, "sensing_of_object_menu", "OBJECT", "_stage_")
    b:set_inputs(id, { OBJECT = menu })
    return { kind = "block", id = id }
  end
  if name == "change_volume" then
    local id = b:add("sound_changevolumeby", parent)
    b:set_inputs(id, { VOLUME = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_sound_effect" or name == "change_sound_effect" then
    local opcode = name == "set_sound_effect" and "sound_seteffectto" or "sound_changeeffectby"
    local id = b:add(opcode, parent)
    b.blocks[id].fields = { EFFECT = { const_str(call.args[1], self.env, "sound effect"), null } }
    b:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "clear_sound_effects" then
    return { kind = "block", id = b:add("sound_cleareffects", parent) }
  end
  if name == "stop_all_sounds" then
    return { kind = "block", id = b:add("sound_stopallsounds", parent) }
  end
  if name == "switch_costume" then
    local id = b:add("looks_switchcostumeto", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "looks_costume", "COSTUME", "costume1")
    b:set_inputs(id, { COSTUME = menu })
    return { kind = "block", id = id }
  end
  if name == "switch_backdrop" or name == "switch_backdrop_and_wait" then
    local opcode = name == "switch_backdrop" and "looks_switchbackdropto" or "looks_switchbackdroptoandwait"
    local id = b:add(opcode, parent)
    local menu = self:menu_input(call.args[1], ctx, id, "looks_backdrops", "BACKDROP", "backdrop1")
    b:set_inputs(id, { BACKDROP = menu })
    return { kind = "block", id = id }
  end
  if name == "go_to_front_back" then
    local id = b:add("looks_gotofrontback", parent)
    local v = const_str(call.args[1], self.env, "layer position")
    b.blocks[id].fields = { FRONT_BACK = { v, null } }
    return { kind = "block", id = id }
  end
  if name == "go_forward_backward" then
    local id = b:add("looks_goforwardbackwardlayers", parent)
    local amount = call.args[1]
    local direction = "forward"
    local folded_ok, folded = pcall(const, amount, self.env)
    if not folded_ok then folded = nil end
    if type(folded) == "number" and folded < 0 then
      direction = "backward"
      amount = { kind = "num", value = -folded, line = amount and amount.line }
    end
    b.blocks[id].fields = { FORWARD_BACKWARD = { direction, null } }
    b:set_inputs(id, { NUM = self:value_input(amount, ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "change_effect" or name == "set_effect" then
    local opcode = name == "change_effect" and "looks_changeeffectby" or "looks_seteffectto"
    local id = b:add(opcode, parent)
    local v = const_str(call.args[1], self.env, "effect")
    b.blocks[id].fields = { EFFECT = { v, null } }
    local input = name == "change_effect" and "CHANGE" or "VALUE"
    b:set_inputs(id, { [input] = self:value_input(call.args[2], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "touching" then
    local id = b:add("sensing_touchingobject", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "sensing_touchingobjectmenu", "TOUCHINGOBJECTMENU", "_mouse_")
    b:set_inputs(id, { TOUCHINGOBJECTMENU = menu })
    return { kind = "block", id = id }
  end
  if name == "touching_color" then
    local id = b:add("sensing_touchingcolor", parent)
    b:set_inputs(id, { COLOR = self:color_input(call.args[1], ctx, id) })
    return { kind = "block", id = id }
  end
  if name == "color_touching_color" then
    local id = b:add("sensing_coloristouchingcolor", parent)
    b:set_inputs(id, {
      COLOR = self:color_input(call.args[1], ctx, id),
      COLOR2 = self:color_input(call.args[2], ctx, id),
    })
    return { kind = "block", id = id }
  end
  if name == "distance_to" then
    local id = b:add("sensing_distanceto", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "sensing_distancetomenu", "DISTANCETOMENU", "_mouse_")
    b:set_inputs(id, { DISTANCETOMENU = menu })
    return { kind = "block", id = id }
  end
  if name == "ask_and_wait" then
    local id = b:add("sensing_askandwait", parent)
    b:set_inputs(id, { QUESTION = self:value_input(call.args[1], ctx, id, 10) })
    return { kind = "block", id = id }
  end
  if name == "set_drag_mode" then
    local id = b:add("sensing_setdragmode", parent)
    b.blocks[id].fields = { DRAG_MODE = { const_str(call.args[1], self.env, "drag mode"), null } }
    return { kind = "block", id = id }
  end
  if name == "play_sound" or name == "play_sound_until_done" then
    local opcode = name == "play_sound" and "sound_play" or "sound_playuntildone"
    local id = b:add(opcode, parent)
    local menu = self:menu_input(call.args[1], ctx, id, "sound_sounds_menu", "SOUND_MENU", "sound1")
    b:set_inputs(id, { SOUND_MENU = menu })
    return { kind = "block", id = id }
  end
  if name == "set_volume" then
    local id = b:add("sound_setvolumeto", parent)
    b:set_inputs(id, { VOLUME = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "clear_graphic_effects" then
    return { kind = "block", id = b:add("looks_cleargraphiceffects", parent) }
  end
  local spec = METHODS[name]
  if not spec then fail(call, "unknown method '" .. name .. "'") end
  local id = b:add(spec[1], parent)
  local inputs = {}
  for i, key in ipairs(method_args(spec)) do
    local kind = spec[2][key]
    inputs[key] = self:value_input(call.args[i], ctx, id, kind == "value10" and 10 or 4)
  end
  b:set_inputs(id, inputs)
  return { kind = "block", id = id }
end

local function fold_expr(expr, env)
  local k = expr.kind
  if k == "name" or k == "index" or k == "call" or k == "methodcall"
      or k == "table" or k == "function" then
    return nil, false
  end
  local ok, value = pcall(const, expr, env)
  if not ok then return nil, false end
  if value == nil then return "", true end
  -- Booleans stay unfolded: a Scratch boolean is a block, not a text literal.
  if type(value) == "string" or type(value) == "number" then
    return value, true
  end
  return nil, false
end

function Compiler:expr(expr, ctx, parent)
  if not is_node(expr) then fail(expr, "expected expression") end
  local k = expr.kind
  local folded, did_fold = fold_expr(expr, self.env)
  if did_fold then
    if type(folded) == "number" then return ref_prim(folded, 4) end
    return ref_prim(folded, 10)
  end
  if k == "nil" then return ref_prim("", 10) end
  if k == "true" or k == "false" then
    local id = self.builder:add("operator_equals", parent)
    self.builder:set_inputs(id, {
      OPERAND1 = { 1, { 10, "1" } },
      OPERAND2 = { 1, { 10, k == "true" and "1" or "0" } },
    })
    return { kind = "block", id = id }
  end
  if k == "int" or k == "num" then return ref_prim(expr.value, 4) end
  if k == "str" then return ref_prim(expr.value, 10) end
  if k == "paren" then return self:expr(expr.e, ctx, parent) end
  if k == "name" then
    local binding = ctx:lookup(expr.name)
    if binding then
      if binding.kind == "param" then
        local opcode = binding.typ == "boolean" and "argument_reporter_boolean" or "argument_reporter_string_number"
        local id = self.builder:add(opcode, parent, { fields = { VALUE = { binding.name, null } } })
        return { kind = "block", id = id }
      end
      if binding.kind == "function" then
        fail(expr, "function '" .. expr.name .. "' is not a Scratch value (call it as a statement)")
      end
      return binding
    end
    local v = self.env[expr.name]
    if v ~= nil then
      if type(v) == "number" then return ref_prim(v, 4) end
      if type(v) == "string" or type(v) == "boolean" then return ref_prim(v, 10) end
      fail(expr, "constant '" .. expr.name .. "' is not a Scratch value")
    end
    if expr.name == "self" then return self:resolve_target(expr, ctx) end
    if expr.name == "stage" then return self:resolve_target(expr, ctx) end
    local t = self:resolve_target(expr, ctx); if t then return t end
    local v2 = find_var(ctx.target, expr.name)
    if v2 then return { kind = "var", name = v2.name, id = v2.id } end
    v2 = find_var(project.stage, expr.name)
    if v2 then return { kind = "var", name = v2.name, id = v2.id } end
    local l = find_list(ctx.target, expr.name) or find_list(project.stage, expr.name)
    if l then return { kind = "listobj", name = l.name, id = l.id, binding = l } end
    fail(expr, "unknown identifier '" .. expr.name .. "'")
  end
  if k == "index" then
    local var = self:resolve_var(expr, ctx); if var then return var end
    local target = self:resolve_target(expr, ctx); if target then return target end
    local prop = self:read_property(expr, ctx, parent); if prop then return prop end
    if is_node(expr.obj) and expr.obj.kind == "name" and expr.obj.name == "math"
        and expr.key and expr.key.kind == "str" and expr.key.value == "pi" then
      return ref_prim(math.pi, 4)
    end
    local lb = self:resolve_list(expr, ctx); if lb then return lb end
    local obj = self:expr(expr.obj, ctx, parent)
    if obj.kind == "listobj" or obj.kind == "list" then
      local key = expr.key
      local key_name = nil
      if key and key.kind == "str" then key_name = key.value
      elseif key and key.kind == "int" then key_name = key.value end
      if key_name ~= nil and obj.children and obj.children[key_name] then
        return obj.children[key_name]
      end
      if obj.fields and key and key.kind == "str" then
        local index = obj.fields[key.value]
        if not index then fail(expr, "unknown table field '" .. key.value .. "'") end
        key = { kind = "int", value = index }
      elseif key and key.kind == "str" and not obj.fields then
        fail(expr, "unknown table field '" .. key.value .. "'")
      end
      local id = self.builder:add("data_itemoflist", parent, {
        fields = { LIST = { obj.name, obj.id } },
      })
      self.builder:set_inputs(id, { INDEX = self:value_input(key, ctx, id, 4) })
      return { kind = "block", id = id }
    end
    fail(expr, "unsupported index expression")
  end
  if k == "call" then
    local fn = expr.fn
    local raw_fn = unparen(fn)
    if is_node(raw_fn) and raw_fn.kind == "name" and raw_fn.name == "print" then
      fail(expr, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
    end
    if is_node(raw_fn) and raw_fn.kind == "name" then
      local b = ctx:lookup(raw_fn.name)
      if b and b.kind == "function" then
        fail(expr, "nested function '" .. raw_fn.name .. "' cannot be called in an expression: Scratch custom blocks cannot return values")
      end
      if self:find_procedure(ctx, raw_fn.name) then
        fail(expr, "procedure '" .. raw_fn.name .. "' cannot be called in an expression: Scratch custom blocks cannot return values")
      end
    end
    if is_node(raw_fn) and raw_fn.kind == "function" then
      if raw_fn.origin_name and self:find_procedure(ctx, raw_fn.origin_name) then
        fail(expr, "procedure '" .. raw_fn.origin_name .. "' cannot be called in an expression: Scratch custom blocks cannot return values")
      end
      local label = raw_fn.origin_name and ("'" .. raw_fn.origin_name .. "'") or "function"
      fail(expr, "nested " .. label .. " cannot be called in an expression: Scratch custom blocks cannot return values")
    end
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "scratch" then
      local name = fn.key.value
      if name == "not_" then
        if #expr.args ~= 1 then fail(expr, "scratch.not_ expects one argument") end
        local id = self.builder:add("operator_not", parent)
        self.builder:set_inputs(id, { OPERAND = self:bool_input(expr.args[1], ctx, id) })
        return { kind = "block", id = id }
      end
      if name == "and_" or name == "or_" then
        if #expr.args ~= 2 then fail(expr, "scratch." .. name .. " expects two arguments") end
        local id = self.builder:add(name == "and_" and "operator_and" or "operator_or", parent)
        self.builder:set_inputs(id, {
          OPERAND1 = self:bool_input(expr.args[1], ctx, id),
          OPERAND2 = self:bool_input(expr.args[2], ctx, id),
        })
        return { kind = "block", id = id }
      end
      if name == "not_eq" then
        if #expr.args ~= 2 then fail(expr, "scratch.not_eq expects two arguments") end
        local eq = self.builder:add("operator_equals", parent)
        self.builder:set_inputs(eq, {
          OPERAND1 = self:value_input(expr.args[1], ctx, eq, 10),
          OPERAND2 = self:value_input(expr.args[2], ctx, eq, 10),
        })
        local id = self.builder:add("operator_not", parent)
        self.builder:set_inputs(id, { OPERAND = { 2, eq } })
        return { kind = "block", id = id }
      end
      if name == "unsupported" or name == "noop" then
        local op = unparen(expr.args[1])
        if not (is_node(op) and op.kind == "str") then
          fail(expr, "scratch." .. name .. " requires a literal opcode string")
        end
        return ref_prim("", 10)
      end
      if name == "debug" then return ref_prim("", 10) end
      if name == "random" then
        local id = self.builder:add("operator_random", parent)
        self.builder:set_inputs(id, {
          FROM = self:value_input(expr.args[1], ctx, id, 4),
          TO = self:value_input(expr.args[2], ctx, id, 4),
        })
        return { kind = "block", id = id }
      end
      if name == "eq" or name == "lt" or name == "gt" or name == "le" or name == "ge" then
        local opcode = ({ eq = "operator_equals", lt = "operator_lt", gt = "operator_gt" })[name]
        if not opcode then
          local inv = name == "le" and "operator_gt" or "operator_lt"
          local id = self.builder:add(inv, parent)
          self.builder:set_inputs(id, {
            OPERAND1 = self:value_input(expr.args[1], ctx, id, 10),
            OPERAND2 = self:value_input(expr.args[2], ctx, id, 10),
          })
          local notid = self.builder:add("operator_not", parent)
          self.builder:set_inputs(notid, { OPERAND = { 2, id } })
          return { kind = "block", id = notid }
        end
        local id = self.builder:add(opcode, parent)
        self.builder:set_inputs(id, {
          OPERAND1 = self:value_input(expr.args[1], ctx, id, 10),
          OPERAND2 = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      if name == "add" or name == "sub" or name == "mul" or name == "div" then
        local opcode = ({ add = "operator_add", sub = "operator_subtract",
          mul = "operator_multiply", div = "operator_divide" })[name]
        local id = self.builder:add(opcode, parent)
        self.builder:set_inputs(id, {
          NUM1 = self:value_input(expr.args[1], ctx, id, 4),
          NUM2 = self:value_input(expr.args[2], ctx, id, 4),
        })
        return { kind = "block", id = id }
      end
      if name == "list_length" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_lengthoflist", parent, { fields = { LIST = { l.name, l.id } } })
        return { kind = "block", id = id }
      end
      if name == "list_item" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_itemoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { INDEX = self:value_input(expr.args[2], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if name == "list_contains" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_listcontainsitem", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(expr.args[2], ctx, id, 10) })
        return { kind = "block", id = id }
      end
      if name == "contains" then
        local id = self.builder:add("operator_contains", parent)
        self.builder:set_inputs(id, {
          STRING1 = self:value_input(expr.args[1], ctx, id, 10),
          STRING2 = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      if name == "num" then return self:expr(expr.args[1], ctx, parent) end
      if name == "days_since_2000" then
        local id = self.builder:add("sensing_dayssince2000", parent)
        return { kind = "block", id = id }
      end
      if name == "list_index_of" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_itemnumoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(expr.args[2], ctx, id, 10) })
        return { kind = "block", id = id }
      end
      if name == "list_contents" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_listcontents", parent, { fields = { LIST = { l.name, l.id } } })
        return { kind = "block", id = id }
      end
      if name == "get" then
        local global = false
        if #expr.args >= 3 and expr.args[3].kind == "str" and expr.args[3].value == "global" then global = true end
        local v = self:var_from_name(expr.args[1], ctx, global)
        return { kind = "var", name = v.name, id = v.id }
      end
      if name == "round" then
        local id = self.builder:add("operator_round", parent)
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if name == "length" then
        local id = self.builder:add("operator_length", parent)
        self.builder:set_inputs(id, { STRING = self:value_input(expr.args[1], ctx, id, 10) })
        return { kind = "block", id = id }
      end
      if name == "letter_of" then
        local id = self.builder:add("operator_letter_of", parent)
        self.builder:set_inputs(id, {
          LETTER = self:value_input(expr.args[1], ctx, id, 4),
          STRING = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      if name == "mathop" then
        local op = const_str(expr.args[1], self.env, "mathop")
        local id = self.builder:add("operator_mathop", parent)
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[2], ctx, id, 4) })
        self.builder.blocks[id].fields = { OPERATOR = { op, null } }
        return { kind = "block", id = id }
      end
      if name == "current" then
        local unit = const_str(expr.args[1], self.env, "current unit")
        local id = self.builder:add("sensing_current", parent)
        self.builder.blocks[id].fields = { CURRENTMENU = { unit, null } }
        return { kind = "block", id = id }
      end
      if name == "key_pressed" then
        local id = self.builder:add("sensing_keypressed", parent)
        local menu = self:menu_input(expr.args[1], ctx, id, "sensing_keyoptions", "KEY_OPTION", "space")
        self.builder:set_inputs(id, { KEY_OPTION = menu })
        return { kind = "block", id = id }
      end
      if name == "mouse_down" then
        return { kind = "block", id = self.builder:add("sensing_mousedown", parent) }
      end
      if name == "mouse_x" then
        return { kind = "block", id = self.builder:add("sensing_mousex", parent) }
      end
      if name == "mouse_y" then
        return { kind = "block", id = self.builder:add("sensing_mousey", parent) }
      end
      if name == "answer" then
        return { kind = "block", id = self.builder:add("sensing_answer", parent) }
      end
      if name == "username" then
        return { kind = "block", id = self.builder:add("sensing_username", parent) }
      end
      if name == "loudness" then
        return { kind = "block", id = self.builder:add("sensing_loudness", parent) }
      end
      if name == "timer" then
        return { kind = "block", id = self.builder:add("sensing_timer", parent) }
      end
      if name == "join" then
        local id = self.builder:add("operator_join", parent)
        self.builder:set_inputs(id, {
          STRING1 = self:value_input(expr.args[1], ctx, id, 10),
          STRING2 = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      local mathop_alias = ({
        abs = "abs", floor = "floor", ceil = "ceiling", sqrt = "sqrt",
        sin = "sin", cos = "cos", tan = "tan", asin = "asin", acos = "acos",
        atan = "atan", ln = "ln", log = "log", exp = "e ^", pow10 = "10 ^",
      })[name]
      if mathop_alias then
        if #expr.args ~= 1 then fail(expr, "scratch." .. name .. " expects one argument") end
        local id = self.builder:add("operator_mathop", parent)
        self.builder.blocks[id].fields = { OPERATOR = { mathop_alias, null } }
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if name == "bool" then return self:expr(expr.args[1], ctx, parent) end
      if METHOD_NAMES[name] and expr.args[1] and self:resolve_target(expr.args[1], ctx) then
        local args = {}
        for i = 2, #expr.args do args[#args + 1] = expr.args[i] end
        return self:method_block({ kind = "methodcall", obj = expr.args[1], name = name,
          args = args, line = expr.line }, ctx, parent)
      end
      fail(expr, "unknown scratch function '" .. name .. "'")
    end
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "math" then
      local fname = fn.key and fn.key.value
      if fname == "random" then
        local id = self.builder:add("operator_random", parent)
        local from, to
        if #expr.args == 0 then
          fail(expr, "math.random() with no arguments is not supported: Scratch's random block returns an integer; use math.random(a, b)")
        elseif #expr.args == 1 then
          from = { kind = "int", value = 1, line = expr.line }
          to = expr.args[1]
        elseif #expr.args == 2 then
          from = expr.args[1]
          to = expr.args[2]
        else
          fail(expr, "math.random expects 1 or 2 arguments")
        end
        self.builder:set_inputs(id, {
          FROM = self:value_input(from, ctx, id, 4),
          TO = self:value_input(to, ctx, id, 4),
        })
        return { kind = "block", id = id }
      end
      if fname == "log" then
        if #expr.args == 1 then
          local id = self.builder:add("operator_mathop", parent)
          self.builder.blocks[id].fields = { OPERATOR = { "ln", null } }
          self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
          return { kind = "block", id = id }
        elseif #expr.args == 2 then
          local ok_base, base = pcall(const, expr.args[2], self.env)
          if not ok_base or base ~= 10 then
            fail(expr, "math.log with a base other than 10 is not supported (Scratch has ln and log base 10)")
          end
          local id = self.builder:add("operator_mathop", parent)
          self.builder.blocks[id].fields = { OPERATOR = { "log", null } }
          self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
          return { kind = "block", id = id }
        else
          fail(expr, "math.log expects one or two arguments")
        end
      end
      local op = ({
        floor = "floor", ceil = "ceiling", abs = "abs", sqrt = "sqrt",
        sin = "sin", cos = "cos", tan = "tan", asin = "asin", acos = "acos",
        atan = "atan", log10 = "log", exp = "e ^",
      })[fname]
      if op then
        if #expr.args ~= 1 then fail(expr, "math." .. tostring(fname) .. " expects one argument") end
        local id = self.builder:add("operator_mathop", parent)
        self.builder.blocks[id].fields = { OPERATOR = { op, null } }
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if fname == "min" or fname == "max" then
        fail(expr, "unsupported math function '" .. fname .. "': Scratch has no block for math." .. fname .. " (use an if/else comparison)")
      end
      fail(expr, "unsupported math function '" .. tostring(fname) .. "' (Scratch has no equivalent block)")
    end
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "table" and fn.key.value == "concat" then
      local l = self:list_from(expr.args[1], ctx, parent)
      if #expr.args < 2 then
        fail(expr, "table.concat needs a separator of ' ' (Scratch joins list items with spaces)")
      end
      local sep = const(expr.args[2], self.env)
      if sep ~= " " then fail(expr, "table.concat separator must be a single space") end
      return { kind = "block", id = self.builder:add("data_listcontents", parent, { fields = { LIST = { l.name, l.id } } }) }
    end
    fail(expr, "unsupported call expression")
  end
  if k == "methodcall" then
    local target = self:resolve_target(expr.obj, ctx)
    if not target then fail(expr, "method target must be self/stage") end
    local proc = self:find_procedure(ctx, expr.name)
    if proc then
      fail(expr, "procedure '" .. expr.name .. "' cannot be called in an expression: Scratch custom blocks cannot return values")
    end
    if expr.name == "get_var" then
      local v = self:var_from_name(expr.args[1], ctx, not target.is_self)
      return { kind = "var", name = v.name, id = v.id }
    end
    return self:method_block(expr, ctx, parent)
  end
  if k == "binop" then
    local op = expr.op
    if op == "^" then
      local ok_base, base = pcall(const, expr.a, self.env)
      if ok_base and base == 10 then
        local id = self.builder:add("operator_mathop", parent)
        self.builder.blocks[id].fields = { OPERATOR = { "10 ^", null } }
        self.builder:set_inputs(id, { NUM = self:value_input(expr.b, ctx, id, 4) })
        return { kind = "block", id = id }
      end
      fail(expr, "operator '^' is only supported as 10 ^ x (Scratch has no general power block)")
    end
    if op == "//" then
      local id = self.builder:add("operator_mathop", parent)
      self.builder.blocks[id].fields = { OPERATOR = { "floor", null } }
      local division = { kind = "binop", op = "/", a = expr.a, b = expr.b, line = expr.line }
      self.builder:set_inputs(id, { NUM = self:value_input(division, ctx, id, 4) })
      return { kind = "block", id = id }
    end
    local map = { ["+"] = "operator_add", ["-"] = "operator_subtract",
      ["*"] = "operator_multiply", ["/"] = "operator_divide",
      ["%"] = "operator_mod" }
    if map[op] then
      local id = self.builder:add(map[op], parent)
      self.builder:set_inputs(id, {
        NUM1 = self:value_input(expr.a, ctx, id, 4),
        NUM2 = self:value_input(expr.b, ctx, id, 4),
      })
      return { kind = "block", id = id }
    end
    if op == ".." then
      local id = self.builder:add("operator_join", parent)
      self.builder:set_inputs(id, {
        STRING1 = self:value_input(expr.a, ctx, id, 10),
        STRING2 = self:value_input(expr.b, ctx, id, 10),
      })
      return { kind = "block", id = id }
    end
    if op == "or" then
      -- `(item of list or "")`: a Scratch list already yields "" past the end, so
      -- the decompiler's fallback is redundant and compiles to the value alone.
      local fallback = fold_expr(expr.b, self.env)
      local value = self:expr(expr.a, ctx, parent)
      if fallback == "" and value and (value.kind == "block" or value.kind == "var") then
        return value
      end
    end
    if op == "and" or op == "or" then
      local id = self.builder:add(op == "and" and "operator_and" or "operator_or", parent)
      self.builder:set_inputs(id, {
        OPERAND1 = self:bool_input(expr.a, ctx, id),
        OPERAND2 = self:bool_input(expr.b, ctx, id),
      })
      return { kind = "block", id = id }
    end
    if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
      local opcode = ({ ["=="] = "operator_equals", ["<"] = "operator_lt", [">"] = "operator_gt" })[op]
      if opcode then
        local id = self.builder:add(opcode, parent)
        self.builder:set_inputs(id, {
          OPERAND1 = self:value_input(expr.a, ctx, id, 10),
          OPERAND2 = self:value_input(expr.b, ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      local inv = (op == "~=" and "operator_equals") or (op == "<=" and "operator_gt") or "operator_lt"
      local id = self.builder:add(inv, parent)
      self.builder:set_inputs(id, {
        OPERAND1 = self:value_input(expr.a, ctx, id, 10),
        OPERAND2 = self:value_input(expr.b, ctx, id, 10),
      })
      local notid = self.builder:add("operator_not", parent)
      self.builder:set_inputs(notid, { OPERAND = { 2, id } })
      return { kind = "block", id = notid }
    end
    fail(expr, "unsupported operator '" .. tostring(op) .. "'")
  end
  if k == "unop" then
    if expr.op == "-" then
      local id = self.builder:add("operator_subtract", parent)
      self.builder:set_inputs(id, {
        NUM1 = { 1, { 4, "0" } }, NUM2 = self:value_input(expr.a, ctx, id, 4),
      })
      return { kind = "block", id = id }
    end
    if expr.op == "not" then
      local id = self.builder:add("operator_not", parent)
      self.builder:set_inputs(id, { OPERAND = self:bool_input(expr.a, ctx, id) })
      return { kind = "block", id = id }
    end
    if expr.op == "#" then
      local l = self:expr(expr.a, ctx, parent)
      if l.kind == "listobj" or l.kind == "list" then
        local id = self.builder:add("data_lengthoflist", parent, { fields = { LIST = { l.name, l.id } } })
        return { kind = "block", id = id }
      end
      local id = self.builder:add("operator_length", parent)
      self.builder:set_inputs(id, { STRING = ref_input(l, 10) })
      return { kind = "block", id = id }
    end
    fail(expr, "unsupported unary operator '" .. tostring(expr.op) .. "'")
  end
  if k == "table" then
    fail(expr, "table literals are only supported in local variable declarations")
  end
  fail(expr, "unsupported expression '" .. tostring(k) .. "'")
end

function Compiler:procedure_call(node, proc, ctx, parent)
  local id = self.builder:add("procedures_call", parent, {
    mutation = {
      tagName = "mutation", children = array({}),
      proccode = proc.proccode,
      argumentids = json.encode(array(proc.argument_ids or {})),
      warp = "false",
    },
  })
  local inputs = {}
  for i, argid in ipairs(proc.argument_ids or {}) do
    if node.args[i] then inputs[argid] = self:value_input(node.args[i], ctx, id, 4) end
  end
  self.builder:set_inputs(id, inputs)
  return { kind = "block", id = id }
end

local function strip_last_yield(stmts)
  local copy = {}
  for i, s in ipairs(stmts) do copy[i] = s end
  local last = copy[#copy]
  if last and last.kind == "expr" and last.e and last.e.kind == "call"
      and last.e.fn and last.e.fn.kind == "index" and last.e.fn.obj
      and last.e.fn.obj.kind == "name" and last.e.fn.obj.name == "scratch"
      and last.e.fn.key.value == "yield" then
    copy[#copy] = nil
  end
  return copy
end

local list_may_break
local function stmt_may_break(stmt)
  if not is_node(stmt) then return false end
  local k = stmt.kind
  if k == "break" then return true end
  if k == "do" then return list_may_break(stmt.body) end
  if k == "if" then
    for _, b in ipairs(stmt.blocks or {}) do
      if list_may_break(b) then return true end
    end
    return list_may_break(stmt.elsebody)
  end
  return false
end
list_may_break = function(stmts)
  for _, s in ipairs(stmts or {}) do
    if stmt_may_break(s) then return true end
  end
  return false
end

function Compiler:flag_zero_block(flag, parent)
  local id = self.builder:add("operator_equals", parent)
  self.builder:set_inputs(id, {
    OPERAND1 = ref_input({ kind = "var", name = flag.name, id = flag.id }, 10, false),
    OPERAND2 = { 1, { 10, "0" } },
  })
  return { kind = "block", id = id }
end

function Compiler:sequence(stmts, ctx, parent, opts)
  opts = opts or {}
  local list = opts.strip_yield and strip_last_yield(stmts) or stmts
  local first, last = nil, nil
  local i = 1
  while i <= #list do
    local stmt = list[i]
    local f, l = nil, nil
    if stmt.kind == "return" then
      if stmt.rhs and #stmt.rhs > 0 then fail(stmt, "returning a value is not supported") end
      if not (opts.terminal_return and i == #list) then
        local id = self.builder:add("control_stop", last or parent, {
          fields = { STOP_OPTION = { "this script", null } },
          mutation = { tagName = "mutation", children = array({}), hasnext = "false" },
        })
        f, l = id, id
      end
    else
      f, l = self:stmt(stmt, ctx, last or parent)
    end
    if f then
      if last then self.builder:link(last, f) else first = f end
      last = l
    end
    if opts.break_flag and i < #list and stmt_may_break(stmt) then
      local rest = {}
      for j = i + 1, #list do rest[#rest + 1] = list[j] end
      local ifid = self.builder:add("control_if", last or parent)
      local cond = self:flag_zero_block(opts.break_flag, ifid)
      local rest_first = self:sequence(rest, ctx, ifid, opts)
      local inputs = { CONDITION = { 2, cond.id } }
      if rest_first then inputs.SUBSTACK = { 2, rest_first } end
      self.builder:set_inputs(ifid, inputs)
      if last then self.builder:link(last, ifid) else first = ifid end
      last = ifid
      break
    end
    i = i + 1
  end
  return first, last
end

function Compiler:allocate_table_bindings(expr, ctx, base_name, depth)
  if depth > 2 then fail(expr, "nested tables deeper than depth 2 are not supported") end
  local fields = expr.fields or {}
  local all_pos, all_key = true, true
  for _, f in ipairs(fields) do
    if f.fkind == 0 then all_key = false
    elseif f.fkind == 1 then all_pos = false
    else fail(expr, "unsupported table field") end
  end
  if not all_pos and not all_key then
    fail(expr, "mixed array/keyed table initializers are not supported")
  end
  local l = ensure_list(ctx.target, base_name, {})
  local field_map, children = nil, nil
  local slot = 0
  for _, f in ipairs(fields) do
    local key_name, child_base
    if f.fkind == 0 then
      slot = slot + 1
      key_name = slot
      child_base = base_name .. "[" .. slot .. "]"
    else
      local key = const_str(f.key, self.env, "table field key")
      if field_map and field_map[key] then fail(expr, "duplicate table field '" .. key .. "'") end
      slot = slot + 1
      key_name = key
      child_base = base_name .. "." .. key
      field_map = field_map or {}
      field_map[key] = slot
    end
    local value = f.value
    if is_node(value) and value.kind == "table" then
      if depth >= 2 then fail(value, "nested tables deeper than depth 2 are not supported") end
      local child = self:allocate_table_bindings(value, ctx, child_base, depth + 1)
      children = children or {}
      children[key_name] = child
    end
  end
  return { kind = "listobj", name = l.name, id = l.id, binding = l,
    fields = field_map, children = children, is_table = true }
end

function Compiler:emit_table_into(expr, ctx, state, base_name, depth, preallocated)
  local tree = preallocated or self:allocate_table_bindings(expr, ctx, base_name, depth)
  local l = tree.binding
  local function emit(opcode, opts)
    local id = self.builder:add(opcode, state.last or state.parent, opts)
    if state.last then self.builder:link(state.last, id) else state.first = id end
    state.last = id
    return id
  end
  emit("data_deletealloflist", { fields = { LIST = { l.name, l.id } } })
  local slot = 0
  for _, f in ipairs(expr.fields or {}) do
    local key_name, child_base
    if f.fkind == 0 then
      slot = slot + 1
      key_name = slot
      child_base = base_name .. "[" .. slot .. "]"
    else
      local key = const_str(f.key, self.env, "table field key")
      slot = slot + 1
      key_name = key
      child_base = base_name .. "." .. key
    end
    local value = f.value
    if is_node(value) and value.kind == "table" then
      local child = tree.children and tree.children[key_name]
      if not child then child = self:allocate_table_bindings(value, ctx, child_base, depth + 1) end
      self:emit_table_into(value, ctx, state, child_base, depth + 1, child)
      local add = emit("data_addtolist", { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(add, { ITEM = { 1, { 10, "" } } })
    else
      if value and self:resolve_list(value, ctx) then
        fail(value, "table field values must be table literals or scalars, not lists")
      end
      local add = emit("data_addtolist", { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(add, { ITEM = self:value_input(value, ctx, add, 10) })
    end
  end
  return tree
end

function Compiler:stmt(stmt, ctx, parent)
  local k = stmt.kind
  if k == "expr" then
    return self:call_stmt(stmt.e, ctx, parent)
  elseif k == "assign" then
    return self:assign(stmt, ctx, parent)
  elseif k == "local" then
    local names = stmt.names or {}
    local rhs_list = stmt.rhs or {}
    local pending = {}
    local first, last = nil, nil
    local predeclared = ctx.predeclared_stack and ctx.predeclared_stack[#ctx.predeclared_stack]
    local pre_bindings = predeclared and predeclared[stmt]
    for i, name in ipairs(names) do
      local rhs = rhs_list[i]
      if rhs == nil then rhs = { kind = "nil", line = stmt.line } end
      local binding = pre_bindings and pre_bindings[i]
      if binding then
        if binding.kind == "var" then
          local id = self.builder:add("data_setvariableto", last or parent, {
            fields = { VARIABLE = { binding.name, binding.id } },
          })
          self.builder:set_inputs(id, { VALUE = self:value_input(rhs, ctx, id, 10) })
          if last then self.builder:link(last, id) else first = id end
          last = id
        elseif binding.is_table then
          local state = { first = first, last = last, parent = parent }
          binding = self:emit_table_into(rhs, ctx, state, name, 1, binding)
          first, last = state.first, state.last
        end
      else
        if rhs.kind == "function" then
          binding = { kind = "function", proto = rhs.proto, name = name, line = rhs.line }
        elseif rhs.kind == "name" then
          local b = ctx:lookup(rhs.name)
          if b and b.kind == "function" then binding = b end
        end
        if not binding then
          local target = self:resolve_target(rhs, ctx)
          if target then binding = target end
        end
        if not binding and unparen(rhs).kind ~= "str" then
          local lb = self:resolve_list(rhs, ctx)
          if lb then binding = lb end
        end
        if not binding then
          if rhs.kind == "table" then
            local state = { first = first, last = last, parent = parent }
            binding = self:emit_table_into(rhs, ctx, state, name, 1)
            first, last = state.first, state.last
          else
            local v = ensure_hidden_var(ctx.target, name, "")
            local id = self.builder:add("data_setvariableto", last or parent, {
              fields = { VARIABLE = { v.name, v.id } },
            })
            self.builder:set_inputs(id, { VALUE = self:value_input(rhs, ctx, id, 10) })
            if last then self.builder:link(last, id) else first = id end
            last = id
            binding = { kind = "var", name = v.name, id = v.id }
          end
        end
      end
      pending[#pending + 1] = { name = name, binding = binding }
    end
    for _, p in ipairs(pending) do ctx:bind(p.name, p.binding) end
    return first, last
  elseif k == "localfunc" then
    local name = stmt.names and stmt.names[1]
    if not name then fail(stmt, "local function needs a name") end
    if stmt.proto and stmt.proto.is_vararg then fail(stmt, "vararg functions are not supported") end
    local predeclared = ctx.predeclared_stack and ctx.predeclared_stack[#ctx.predeclared_stack]
    local binding = predeclared and predeclared[stmt]
    if not binding then
      binding = { kind = "function", proto = stmt.proto, name = name, line = stmt.line }
    end
    ctx:bind(name, binding)
    return nil, nil
  elseif k == "numfor" then
    return self:numfor(stmt, ctx, parent)
  elseif k == "genfor" then
    return self:genfor(stmt, ctx, parent)
  elseif k == "if" then
    return self:if_stmt(stmt, ctx, parent)
  elseif k == "while" then
    return self:while_stmt(stmt, ctx, parent)
  elseif k == "repeat" then
    return self:repeat_stmt(stmt, ctx, parent)
  elseif k == "return" then
    if stmt.rhs and #stmt.rhs > 0 then fail(stmt, "returning a value is not supported") end
    return nil, nil
  elseif k == "break" then
    local loop = ctx.loops[#ctx.loops]
    if not loop then fail(stmt, "break outside a loop") end
    if not loop.flag then fail(stmt, "break is not supported in this loop") end
    local id = self.builder:add("data_setvariableto", parent, {
      fields = { VARIABLE = { loop.flag.name, loop.flag.id } },
    })
    self.builder:set_inputs(id, { VALUE = { 1, { 10, "1" } } })
    return id, id
  elseif k == "do" then
    ctx:push()
    local f, l = self:sequence(stmt.body or {}, ctx, parent)
    ctx:pop()
    return f, l
  end
  fail(stmt, "unsupported statement '" .. tostring(k) .. "'")
end

function Compiler:assign_var(var, value, target, ctx, parent)
  local path = self:path_of(target)
  local rhs_path = value and value.kind == "binop" and self:path_of(value.a)
  if value and value.kind == "binop" and (value.op == "+" or value.op == "-")
      and same_path(path, rhs_path) then
    local id = self.builder:add("data_changevariableby", parent, {
      fields = { VARIABLE = { var.name, var.id } },
    })
    local change = value.b
    if value.op == "-" then
      local minus = self.builder:add("operator_subtract", id)
      self.builder:set_inputs(minus, { NUM1 = { 1, { 4, "0" } }, NUM2 = self:value_input(change, ctx, minus, 4) })
      self.builder:set_inputs(id, { VALUE = { 3, minus, { 4, "" } } })
    else
      self.builder:set_inputs(id, { VALUE = self:value_input(change, ctx, id, 4) })
    end
    return id, id
  end
  local id = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { var.name, var.id } },
  })
  self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
  return id, id
end

function Compiler:assign(stmt, ctx, parent)
  if #(stmt.lhs or {}) ~= 1 then fail(stmt, "one assignment target at a time") end
  local target = stmt.lhs[1]
  local value = (stmt.rhs or {})[1]
  if value == nil then value = { kind = "nil", line = stmt.line } end
  -- Writes into the runtime's numeric and string shadows maintain a cache of
  -- the variable, not Scratch state, so they compile to nothing: the
  -- decompiler's fast variable write sets both shadows and the compiled
  -- project must see only the one variable set.
  local shadow_path = self:path_of_ctx(target, ctx)
  if shadow_path and shadow_path[1] ~= nil then
    local at = shadow_path[1] == "self" and 2
        or (shadow_path[1] == "scratch" and shadow_path[2] == "stage") and 3
        or (shadow_path[1] == "stage") and 2
        or 0
    if at > 0 and shadow_path[at] ~= nil and
        (shadow_path[at] == "n" or shadow_path[at] == "s") then
      return nil, nil
    end
  end
  if target.kind == "name" then
    local binding = ctx:lookup(target.name)
    if value.kind == "function" then
      ctx:bind(target.name, { kind = "function", proto = value.proto, name = target.name, line = value.line })
      return nil, nil
    end
    if value.kind == "name" then
      local vb = ctx:lookup(value.name)
      if vb and vb.kind == "function" then
        ctx:bind(target.name, vb)
        return nil, nil
      end
    end
    if binding and binding.kind == "function" then
      fail(stmt, "cannot assign a value to function '" .. target.name .. "'")
    end
    if binding and binding.kind == "target" then
      fail(stmt, "cannot assign to target alias '" .. target.name .. "'")
    end
    if binding and binding.kind == "param" then
      fail(stmt, "cannot assign to procedure parameter '" .. target.name .. "'")
    end
    if binding and (binding.kind == "listobj" or binding.kind == "list") then
      if binding.param then fail(stmt, "assigning to a table parameter is not supported") end
      if value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { binding.name, binding.id } },
        })
        return id, id
      end
      fail(value, "a Scratch list can only be assigned an empty table literal")
    end
    if binding and binding.kind == "var" then
      return self:assign_var(binding, value, target, ctx, parent)
    end
    local v = find_var(ctx.target, target.name) or find_var(project.stage, target.name)
    if v then return self:assign_var({ kind = "var", name = v.name, id = v.id }, value, target, ctx, parent) end
    local l = find_list(ctx.target, target.name) or find_list(project.stage, target.name)
    if l then
      if value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { l.name, l.id } },
        })
        return id, id
      end
      fail(value, "a Scratch list can only be assigned an empty table literal")
    end
    fail(target, "unknown variable '" .. target.name .. "'")
  end
  local var = self:resolve_var(target, ctx)
  if var then
    if var.kind == "listobj" or var.kind == "list" then
      if value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { var.name, var.id } },
        })
        return id, id
      end
      fail(value, "a Scratch list can only be assigned an empty table literal")
    end
    if var.kind == "var" then
      return self:assign_var(var, value, target, ctx, parent)
    end
  end

  local path = self:path_of_ctx(target, ctx)
  if path and path[1] == "self" and #path == 2 then
    local prop = path[2]
    if prop == "x" or prop == "y" or prop == "direction" or prop == "size" then
      local opcode = ({ x = "motion_setx", y = "motion_sety", direction = "motion_pointindirection", size = "looks_setsizeto" })[prop]
      local input = ({ x = "X", y = "Y", direction = "DIRECTION", size = "SIZE" })[prop]
      local id = self.builder:add(opcode, parent)
      self.builder:set_inputs(id, { [input] = self:value_input(value, ctx, id, 4) })
      return id, id
    end
    if prop == "visible" then
      local v = const(value, self.env)
      local id = self.builder:add(v and "looks_show" or "looks_hide", parent)
      return id, id
    end
  end

  if target.kind == "index" then
    local obj = self:expr(target.obj, ctx, parent)
    if obj and (obj.kind == "listobj" or obj.kind == "list") then
      local key = target.key
      local key_name = nil
      if key and key.kind == "str" then key_name = key.value
      elseif key and key.kind == "int" then key_name = key.value end
      if key_name ~= nil and obj.children and obj.children[key_name] then
        local child = obj.children[key_name]
        if value.kind == "table" and #(value.fields or {}) == 0 then
          local id = self.builder:add("data_deletealloflist", parent, {
            fields = { LIST = { child.name, child.id } },
          })
          return id, id
        end
        if value.kind == "table" then
          fail(target, "assigning a non-empty table to nested table field '" .. tostring(key_name) .. "' is not supported")
        end
        fail(target, "cannot assign a scalar to nested table field '" .. tostring(key_name) .. "'")
      end
      if value.kind == "table" then
        fail(target, "a Scratch list item can only be assigned a scalar value")
      end
      if obj.fields and key and key.kind == "str" then
        local index = obj.fields[key.value]
        if not index then fail(target, "unknown table field '" .. key.value .. "'") end
        key = { kind = "int", value = index }
      elseif key and key.kind == "str" and not obj.fields then
        fail(target, "unknown table field '" .. key.value .. "'")
      end
      local append = false
      if key and key.kind == "binop" and key.op == "+" then
        local right = key.b
        append = right.kind == "int" and right.value == 1
      end
      if append then
        local id = self.builder:add("data_addtolist", parent, {
          fields = { LIST = { obj.name, obj.id } },
        })
        self.builder:set_inputs(id, { ITEM = self:value_input(value, ctx, id, 10) })
        return id, id
      end
      local id = self.builder:add("data_replaceitemoflist", parent, {
        fields = { LIST = { obj.name, obj.id } },
      })
      self.builder:set_inputs(id, {
        INDEX = self:value_input(key, ctx, id, 4),
        ITEM = self:value_input(value, ctx, id, 10),
      })
      return id, id
    end
  end
  fail(target, "unsupported assignment target")
end

function Compiler:count_expr(stmt, ctx, parent)
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
  if ok_start and start == 1 and (not stmt.step or (ok_step and step == 1)) then
    return self:expr(stmt.limit, ctx, parent)
  end
  local diff = { kind = "binop", op = "-", a = stmt.limit, b = stmt.start, line = stmt.line }
  local quotient = { kind = "binop", op = "/", a = diff, b = { kind = "num", value = step }, line = stmt.line }
  local mathop = {
    kind = "call",
    fn = { kind = "index", obj = { kind = "name", name = "scratch" }, key = { kind = "str", value = "mathop" } },
    args = { { kind = "str", value = "floor" }, quotient },
    line = stmt.line,
  }
  local plus = { kind = "binop", op = "+", a = mathop, b = { kind = "int", value = 1 }, line = stmt.line }
  return self:expr(plus, ctx, parent)
end

function Compiler:build_numfor_condition(v, limit_ref, step_const, step_ref, flag, parent)
  local var_ref = { kind = "var", name = v.name, id = v.id }
  local function compare(opcode, a_ref, b_ref)
    local id = self.builder:add(opcode, parent)
    self.builder:set_inputs(id, {
      OPERAND1 = ref_input(a_ref, 10, false),
      OPERAND2 = ref_input(b_ref, 10, false),
    })
    return id
  end
  local function negate(id)
    local nid = self.builder:add("operator_not", parent)
    self.builder:set_inputs(nid, { OPERAND = { 2, id } })
    return nid
  end
  local function and_ids(a, b)
    local id = self.builder:add("operator_and", parent)
    self.builder:set_inputs(id, { OPERAND1 = { 2, a }, OPERAND2 = { 2, b } })
    return id
  end
  local cond
  if step_const then
    if step_const > 0 then
      cond = negate(compare("operator_gt", var_ref, limit_ref))
    else
      cond = negate(compare("operator_lt", var_ref, limit_ref))
    end
  else
    local step_gt0 = compare("operator_gt", step_ref, ref_prim(0, 4))
    local le = negate(compare("operator_gt", var_ref, limit_ref))
    local and1 = and_ids(step_gt0, le)
    local step_lt0 = compare("operator_lt", step_ref, ref_prim(0, 4))
    local ge = negate(compare("operator_lt", var_ref, limit_ref))
    local and2 = and_ids(step_lt0, ge)
    local orid = self.builder:add("operator_or", parent)
    self.builder:set_inputs(orid, { OPERAND1 = { 2, and1 }, OPERAND2 = { 2, and2 } })
    cond = orid
  end
  if flag then
    local fz = self:flag_zero_block(flag, parent)
    cond = and_ids(cond, fz.id)
  end
  return cond
end

function Compiler:numfor_break(stmt, ctx, parent)
  local var = stmt.var
  local first, last = nil, nil
  local function emit(opcode, opts, inputs)
    local id = self.builder:add(opcode, last or parent, opts)
    if inputs then self.builder:set_inputs(id, inputs) end
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  local function emit_set(v, expr, default_type)
    local id = self.builder:add("data_setvariableto", last or parent, {
      fields = { VARIABLE = { v.name, v.id } },
    })
    self.builder:set_inputs(id, { VALUE = self:value_input(expr, ctx, id, default_type or 10) })
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  local flag = ensure_hidden_var(ctx.target, "break", "")
  emit_set(flag, { kind = "int", value = 0, line = stmt.line }, 10)
  local v = ensure_hidden_var(ctx.target, var == "_" and "i" or var, "")
  emit_set(v, stmt.start, 4)
  local ok_limit, limit_val = pcall(const, stmt.limit, self.env)
  local limit_ref
  if ok_limit and (type(limit_val) == "number" or type(limit_val) == "string") then
    limit_ref = ref_prim(limit_val, type(limit_val) == "number" and 4 or 10)
  else
    local lv = ensure_hidden_var(ctx.target, "limit", "")
    emit_set(lv, stmt.limit, 4)
    limit_ref = { kind = "var", name = lv.name, id = lv.id }
  end
  local step_const, step_ref = nil, nil
  if stmt.step then
    local ok_step, sv = pcall(const, stmt.step, self.env)
    if ok_step and type(sv) == "number" then step_const = sv end
  else
    step_const = 1
  end
  if step_const then
    if step_const == 0 then fail(stmt, "numeric for step must not be zero") end
    step_ref = ref_prim(step_const, 4)
  else
    local sv = ensure_hidden_var(ctx.target, "step", "")
    emit_set(sv, stmt.step, 4)
    step_ref = { kind = "var", name = sv.name, id = sv.id }
  end
  local loopid = self.builder:add("control_while", last)
  self.builder:link(last, loopid)
  last = loopid
  local cond_id = self:build_numfor_condition(v, limit_ref, step_const, step_ref, flag, loopid)
  local inputs = { CONDITION = { 2, cond_id } }
  ctx:push()
  if var ~= "_" then ctx:bind(var, { kind = "var", name = v.name, id = v.id }) end
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  local sub, sublast = self:sequence(stmt.body or {}, ctx, loopid, { break_flag = flag, strip_yield = true })
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  local inc = self.builder:add("data_changevariableby", sublast or loopid, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(inc, { VALUE = ref_input(step_ref, 4) })
  if sublast then self.builder:link(sublast, inc) else sub = inc end
  inputs.SUBSTACK = { 2, sub or inc }
  self.builder:set_inputs(loopid, inputs)
  ctx:pop()
  return first, loopid
end

function Compiler:numfor(stmt, ctx, parent)
  if list_may_break(stmt.body or {}) then return self:numfor_break(stmt, ctx, parent) end
  local var = stmt.var
  local times = nil
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_limit, limit = pcall(const, stmt.limit, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
  if ok_step and type(step) == "number" and step == 0 then
    fail(stmt, "numeric for step must not be zero")
  end
  if ok_start and ok_limit and ok_step and type(start) == "number"
      and type(limit) == "number" and type(step) == "number" then
    times = math.floor((limit - start) / step) + 1
  end
  if var == "_" then
    local id = self.builder:add("control_repeat", parent)
    local times_ref
    if times then
      times_ref = ref_prim(times, 4)
    elseif ok_start and start == 1 and (not stmt.step or (ok_step and step == 1)) then
      times_ref = self:expr(stmt.limit, ctx, id)
    else
      fail(stmt, "dynamic numeric for needs a constant start/step")
    end
    self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4) })
    ctx:push()
    local sub = self:sequence(stmt.body or {}, ctx, id, { strip_yield = true })
    ctx:pop()
    if sub then self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub } }) end
    return id, id
  end
  local v = ensure_hidden_var(ctx.target, var, "")
  local setid = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(setid, { VALUE = self:value_input(stmt.start, ctx, setid, 4) })
  local rid = self.builder:add("control_repeat", setid)
  self.builder:link(setid, rid)
  local times_ref = times and ref_prim(times, 4) or self:count_expr(stmt, ctx, rid)
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4) })
  ctx:push()
  ctx:bind(var, { kind = "var", name = v.name, id = v.id })
  local sub, sublast = self:sequence(stmt.body or {}, ctx, rid, { strip_yield = true })
  ctx:pop()
  local change = self.builder:add("data_changevariableby", sublast or rid, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(change, { VALUE = { 1, { 4, numstr(step) } } })
  if sublast then self.builder:link(sublast, change) else sub = change end
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub or change } })
  return setid, rid
end

function Compiler:genfor(stmt, ctx, parent)
  local vars = stmt.vars or {}
  local exprs = stmt.exprs or {}
  if #vars == 0 then fail(stmt, "generic for needs at least one loop variable") end
  if #vars > 2 then fail(stmt, "generic for with more than 2 loop variables is not supported") end
  if #exprs ~= 1 then fail(stmt, "generic for supports only a single ipairs(list) iterator") end
  local iter = unparen(exprs[1])
  if not (is_node(iter) and iter.kind == "call" and is_node(iter.fn) and iter.fn.kind == "name") then
    fail(stmt, "generic for iterator is not supported; only ipairs(list) can be lowered to Scratch list blocks")
  end
  local fname = iter.fn.name
  if fname == "pairs" then
    fail(stmt, "pairs(...) is not supported in generic for; only ipairs(list) can be lowered to Scratch list blocks")
  end
  if fname ~= "ipairs" then
    fail(stmt, "generic for iterator '" .. tostring(fname) .. "' is not supported; only ipairs(list) can be lowered to Scratch list blocks")
  end
  local args = iter.args or {}
  if #args ~= 1 then fail(stmt, "ipairs(...) expects exactly one list argument") end
  local l = self:resolve_list(args[1], ctx)
  if not l then fail(stmt, "ipairs(...) requires a Scratch list") end
  local body = strip_last_yield(stmt.body or {})
  local has_break = list_may_break(stmt.body or {})
  local first, last = nil, nil
  local function emit(opcode, opts, inputs)
    local id = self.builder:add(opcode, last or parent, opts)
    if inputs then self.builder:set_inputs(id, inputs) end
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  local flag = nil
  if has_break then
    flag = ensure_hidden_var(ctx.target, "break", "")
    emit("data_setvariableto", { fields = { VARIABLE = { flag.name, flag.id } } }, { VALUE = { 1, { 10, "0" } } })
  end
  local idx = ensure_hidden_var(ctx.target, vars[1], "")
  emit("data_setvariableto", { fields = { VARIABLE = { idx.name, idx.id } } }, { VALUE = { 1, { 4, "1" } } })
  local val = nil
  if vars[2] then val = ensure_hidden_var(ctx.target, vars[2], "") end
  local loopid = self.builder:add("control_while", last)
  self.builder:link(last, loopid)
  last = loopid
  local len = self.builder:add("data_lengthoflist", loopid, { fields = { LIST = { l.name, l.id } } })
  local gt = self.builder:add("operator_gt", loopid)
  self.builder:set_inputs(gt, {
    OPERAND1 = ref_input({ kind = "var", name = idx.name, id = idx.id }, 10, false),
    OPERAND2 = { 3, len, { 4, "" } },
  })
  local le = self.builder:add("operator_not", loopid)
  self.builder:set_inputs(le, { OPERAND = { 2, gt } })
  local cond_id = le
  if flag then
    local fz = self:flag_zero_block(flag, loopid)
    local andid = self.builder:add("operator_and", loopid)
    self.builder:set_inputs(andid, { OPERAND1 = { 2, le }, OPERAND2 = { 2, fz.id } })
    cond_id = andid
  end
  local inputs = { CONDITION = { 2, cond_id } }
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  ctx:bind(vars[1], { kind = "var", name = idx.name, id = idx.id })
  if vars[2] then ctx:bind(vars[2], { kind = "var", name = val.name, id = val.id }) end
  local sub_first, sub_last = nil, nil
  if val then
    local setv = self.builder:add("data_setvariableto", loopid, {
      fields = { VARIABLE = { val.name, val.id } },
    })
    local item = self.builder:add("data_itemoflist", setv, { fields = { LIST = { l.name, l.id } } })
    self.builder:set_inputs(item, { INDEX = ref_input({ kind = "var", name = idx.name, id = idx.id }, 4, false) })
    self.builder:set_inputs(setv, { VALUE = { 3, item, { 10, "" } } })
    sub_first, sub_last = setv, setv
  end
  local bf, bl = self:sequence(body, ctx, sub_last or loopid, { break_flag = flag })
  if bf then
    if sub_last then self.builder:link(sub_last, bf) else sub_first = bf end
    sub_last = bl
  end
  local inc = self.builder:add("data_changevariableby", sub_last or loopid, {
    fields = { VARIABLE = { idx.name, idx.id } },
  })
  self.builder:set_inputs(inc, { VALUE = { 1, { 4, "1" } } })
  if sub_last then self.builder:link(sub_last, inc) else sub_first = inc end
  sub_last = inc
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  inputs.SUBSTACK = { 2, sub_first }
  self.builder:set_inputs(loopid, inputs)
  return first, loopid
end

function Compiler:choose_if_branch(stmt)
  local conds = stmt.conds or {}
  local i = 1
  while i <= #conds do
    local ok, value = pcall(const, conds[i], self.env)
    if not ok then return nil, false end
    if value ~= nil and value ~= false then
      return (stmt.blocks or {})[i] or {}, true
    end
    i = i + 1
  end
  return stmt.elsebody or {}, true
end

function Compiler:if_clause(stmt, index, ctx, parent)
  local conds, blocks = stmt.conds or {}, stmt.blocks or {}
  local last = index == #conds
  local has_else = (not last) or (stmt.elsebody and #stmt.elsebody > 0)
  local id = self.builder:add(has_else and "control_if_else" or "control_if", parent)
  local inputs = { CONDITION = self:bool_input(conds[index], ctx, id) }
  ctx:push()
  local sub = self:sequence(blocks[index] or {}, ctx, id)
  ctx:pop()
  if sub then inputs.SUBSTACK = { 2, sub } end
  if has_else then
    local nested = nil
    if not last then
      nested = self:if_clause(stmt, index + 1, ctx, id)
    elseif stmt.elsebody and #stmt.elsebody > 0 then
      ctx:push()
      nested = self:sequence(stmt.elsebody, ctx, id)
      ctx:pop()
    end
    if nested then inputs.SUBSTACK2 = { 2, nested } end
  end
  self.builder:set_inputs(id, inputs)
  return id
end

function Compiler:if_stmt(stmt, ctx, parent)
  local chosen, folded = self:choose_if_branch(stmt)
  if folded then
    if not chosen or #chosen == 0 then return nil, nil end
    ctx:push()
    local f, l = self:sequence(chosen, ctx, parent)
    ctx:pop()
    return f, l
  end
  local id = self:if_clause(stmt, 1, ctx, parent)
  return id, id
end

function Compiler:while_stmt(stmt, ctx, parent)
  local body = strip_last_yield(stmt.body or {})
  local has_break = list_may_break(stmt.body or {})
  if not has_break then
    if is_node(stmt.e) and stmt.e.kind == "true" then
      local id = self.builder:add("control_forever", parent)
      ctx:push()
      local sub = self:sequence(body, ctx, id)
      ctx:pop()
      if sub then self.builder:set_inputs(id, { SUBSTACK = { 2, sub } }) end
      return id, id
    end
    if is_node(stmt.e) and stmt.e.kind == "unop" and stmt.e.op == "not" and #body == 0 then
      local id = self.builder:add("control_wait_until", parent)
      self.builder:set_inputs(id, { CONDITION = self:bool_input(stmt.e.a, ctx, id) })
      return id, id
    end
    local id = self.builder:add("control_while", parent)
    local inputs = { CONDITION = self:bool_input(stmt.e, ctx, id) }
    ctx:push()
    local sub = self:sequence(body, ctx, id)
    ctx:pop()
    if sub then inputs.SUBSTACK = { 2, sub } end
    self.builder:set_inputs(id, inputs)
    return id, id
  end
  local flag = ensure_hidden_var(ctx.target, "break", "")
  local setid = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { flag.name, flag.id } },
  })
  self.builder:set_inputs(setid, { VALUE = { 1, { 10, "0" } } })
  local id = self.builder:add("control_while", setid)
  self.builder:link(setid, id)
  local inputs = {}
  if is_node(stmt.e) and stmt.e.kind == "true" then
    local fz = self:flag_zero_block(flag, id)
    inputs.CONDITION = { 2, fz.id }
  else
    local andid = self.builder:add("operator_and", id)
    local fz = self:flag_zero_block(flag, andid)
    self.builder:set_inputs(andid, {
      OPERAND1 = self:bool_input(stmt.e, ctx, andid),
      OPERAND2 = { 2, fz.id },
    })
    inputs.CONDITION = { 2, andid }
  end
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  local sub = self:sequence(body, ctx, id, { break_flag = flag })
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  return setid, id
end

function Compiler:predeclare_repeat_locals(stmts, ctx)
  local map = {}
  local cond_bindings = {}
  ctx:push()
  for _, stmt in ipairs(stmts or {}) do
    if stmt.kind == "local" then
      local names = stmt.names or {}
      local rhs_list = stmt.rhs or {}
      local bindings = {}
      for i, name in ipairs(names) do
        local rhs = rhs_list[i]
        if rhs == nil then rhs = { kind = "nil", line = stmt.line } end
        local binding = nil
        if rhs.kind == "function" then
          binding = { kind = "function", proto = rhs.proto, name = name, line = rhs.line }
        elseif rhs.kind == "name" then
          local b = ctx:lookup(rhs.name)
          if b and b.kind == "function" then binding = b end
        end
        if not binding then
          local target = self:resolve_target(rhs, ctx)
          if target then binding = target end
        end
        if not binding and unparen(rhs).kind ~= "str" then
          local lb = self:resolve_list(rhs, ctx)
          if lb then binding = lb end
        end
        if not binding then
          if rhs.kind == "table" then
            binding = self:allocate_table_bindings(rhs, ctx, name, 1)
          else
            local v = ensure_hidden_var(ctx.target, name, "")
            binding = { kind = "var", name = v.name, id = v.id }
          end
        end
        bindings[i] = binding
      end
      map[stmt] = bindings
      for i, name in ipairs(names) do
        ctx:bind(name, bindings[i])
        cond_bindings[#cond_bindings + 1] = { name = name, binding = bindings[i] }
      end
    elseif stmt.kind == "localfunc" then
      local name = stmt.names and stmt.names[1]
      if name then
        local binding = { kind = "function", proto = stmt.proto, name = name, line = stmt.line }
        map[stmt] = binding
        ctx:bind(name, binding)
        cond_bindings[#cond_bindings + 1] = { name = name, binding = binding }
      end
    end
  end
  ctx:pop()
  return map, cond_bindings
end

function Compiler:repeat_stmt(stmt, ctx, parent)
  -- The duplicated first iteration is a do-while body: keep its trailing
  -- yield so it ends the frame there, matching the Lua runtime.  The while
  -- body can drop it because a Scratch loop yields at the end of each branch.
  local raw_body = stmt.body or {}
  local body = strip_last_yield(raw_body)
  local has_break = list_may_break(raw_body)
  local flag = nil
  local first, last = nil, nil
  if has_break then
    flag = ensure_hidden_var(ctx.target, "break", "")
    local setid = self.builder:add("data_setvariableto", parent, {
      fields = { VARIABLE = { flag.name, flag.id } },
    })
    self.builder:set_inputs(setid, { VALUE = { 1, { 10, "0" } } })
    first, last = setid, setid
  end
  local predeclared, cond_bindings = self:predeclare_repeat_locals(raw_body, ctx)
  ctx.predeclared_stack = ctx.predeclared_stack or {}
  ctx.predeclared_stack[#ctx.predeclared_stack + 1] = predeclared
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  local bf, bl = self:sequence(raw_body, ctx, last or parent, { break_flag = flag })
  ctx:pop()
  if bf then
    if last then self.builder:link(last, bf) else first = bf end
    last = bl
  end
  local id = self.builder:add("control_while", last or parent)
  local negated = { kind = "unop", op = "not", a = stmt.e, line = stmt.line }
  local inputs = {}
  ctx:push()
  for _, b in ipairs(cond_bindings) do ctx:bind(b.name, b.binding) end
  if flag then
    local andid = self.builder:add("operator_and", id)
    local fz = self:flag_zero_block(flag, andid)
    self.builder:set_inputs(andid, {
      OPERAND1 = self:bool_input(negated, ctx, andid),
      OPERAND2 = { 2, fz.id },
    })
    inputs.CONDITION = { 2, andid }
  else
    inputs.CONDITION = self:bool_input(negated, ctx, id)
  end
  ctx:pop()
  ctx:push()
  local sub = self:sequence(body, ctx, id, { break_flag = flag })
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  ctx.predeclared_stack[#ctx.predeclared_stack] = nil
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  if last then
    self.builder:link(last, id)
    return first, id
  end
  return id, id
end

local function callback_body(fn, what)
  if not is_node(fn) or fn.kind ~= "function" then fail(fn, what .. " must be a function") end
  return fn.proto and fn.proto.body or {}
end

local function condition_fn(fn, what)
  local body = callback_body(fn, what)
  if #body ~= 1 or body[1].kind ~= "return" or #(body[1].rhs or {}) ~= 1 then
    fail(fn, what .. " must contain exactly 'return <condition>'")
  end
  return body[1].rhs[1]
end

function Compiler:strip_explicit_self(args, ctx)
  local out = {}
  local start = 1
  if args[1] and self:resolve_target(args[1], ctx) then start = 2 end
  for i = start, #args do out[#out + 1] = args[i] end
  return out
end

function Compiler:inline_function_call(fn, args, ctx, parent, call_node)
  local proto = fn.proto
  if not proto or not proto.body then fail(call_node, "function has no body") end
  if proto.is_vararg then fail(call_node, "vararg functions are not supported") end
  ctx.inline_stack = ctx.inline_stack or {}
  if ctx.inline_stack[proto] then
    fail(call_node, "recursive nested function call is not supported in Scratch")
  end
  local body = proto.body or {}
  local function check_returns(stmts, top_level)
    for i, stmt in ipairs(stmts or {}) do
      if stmt.kind == "return" then
        if stmt.rhs and #stmt.rhs > 0 then
          fail(stmt, "returning a value from a nested function is not supported (Scratch custom blocks cannot return values)")
        end
        if not (top_level and i == #stmts) then
          fail(stmt, "early return from a nested function is not supported")
        end
      elseif stmt.kind == "do" then
        check_returns(stmt.body, false)
      elseif stmt.kind == "while" or stmt.kind == "repeat" then
        check_returns(stmt.body, false)
      elseif stmt.kind == "if" then
        for _, b in ipairs(stmt.blocks or {}) do check_returns(b, false) end
        check_returns(stmt.elsebody, false)
      elseif stmt.kind == "numfor" or stmt.kind == "genfor" then
        check_returns(stmt.body, false)
      end
    end
  end
  check_returns(body, true)
  ctx.inline_stack[proto] = true
  local first, last = nil, nil
  local params = proto.params or {}
  local param_bindings = {}
  for i, pname in ipairs(params) do
    local arg = args[i]
    local binding = nil
    if arg then
      local target = self:resolve_target(arg, ctx)
      if target then
        binding = target
      else
        local lb = self:resolve_list(arg, ctx)
        if lb then
          binding = shallow_copy(lb)
          binding.param = true
        end
      end
    end
    if not binding then
      local v = ensure_hidden_var(ctx.target, pname, "")
      binding = { kind = "var", name = v.name, id = v.id }
      if arg then
        local id = self.builder:add("data_setvariableto", last or parent, {
          fields = { VARIABLE = { v.name, v.id } },
        })
        self.builder:set_inputs(id, { VALUE = self:value_input(arg, ctx, id, 10) })
        if last then self.builder:link(last, id) else first = id end
        last = id
      end
    end
    param_bindings[i] = binding
  end
  ctx:push()
  for i, pname in ipairs(params) do ctx:bind(pname, param_bindings[i]) end
  local bfirst, blast = self:sequence(body, ctx, last or parent, { terminal_return = true })
  ctx:pop()
  ctx.inline_stack[proto] = nil
  if bfirst then
    if last then self.builder:link(last, bfirst) else first = bfirst end
    last = blast
  end
  return first, last
end

function Compiler:call_stmt(call, ctx, parent)
  if call.kind == "methodcall" then
    local target = self:resolve_target(call.obj, ctx)
    if not target then fail(call, "method target must be self/stage") end
    local proc = nil
    for _, p in ipairs(ctx.target.procedures) do if p.key == call.name then proc = p end end
    if proc then
      local ref = self:procedure_call(call, proc, ctx, parent)
      return ref.id, ref.id
    end
    if call.name == "set_var" then
      local global = not target.is_self
      local v = self:var_from_name(call.args[1], ctx, global)
      local id = self.builder:add("data_setvariableto", parent, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    local ref = self:method_block(call, ctx, parent)
    return ref.id, ref.id
  end
  if call.kind ~= "call" then fail(call, "unsupported statement expression") end
  local fn = call.fn
  -- `self["goto"](self, "B")`: keyword-named methods reach the compiler as an
  -- index call that passes the receiver explicitly.
  if is_node(fn) and fn.kind == "index" and fn.key and fn.key.kind == "str" then
    if self:resolve_target(fn.obj, ctx) then
      local args = {}
      for i = 2, #call.args do args[#args + 1] = call.args[i] end
      return self:call_stmt({ kind = "methodcall", obj = fn.obj, name = fn.key.value,
        args = args, line = call.line }, ctx, parent)
    end
  end
  local raw_fn = unparen(fn)
  if is_node(raw_fn) and raw_fn.kind == "name" and raw_fn.name == "print" then
    fail(call, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
  end
  if is_node(raw_fn) and raw_fn.kind == "name" then
    local binding = ctx:lookup(raw_fn.name)
    if binding and binding.kind == "function" then
      return self:inline_function_call(binding, call.args or {}, ctx, parent, call)
    end
    local proc = self:find_procedure(ctx, raw_fn.name)
    if proc then
      local args = self:strip_explicit_self(call.args or {}, ctx)
      local ref = self:procedure_call({ args = args, line = call.line }, proc, ctx, parent)
      return ref.id, ref.id
    end
  end
  if is_node(raw_fn) and raw_fn.kind == "function" then
    if raw_fn.origin_name then
      local proc = self:find_procedure(ctx, raw_fn.origin_name)
      if proc then
        local args = self:strip_explicit_self(call.args or {}, ctx)
        local ref = self:procedure_call({ args = args, line = call.line }, proc, ctx, parent)
        return ref.id, ref.id
      end
    end
    return self:inline_function_call({ proto = raw_fn.proto, name = raw_fn.origin_name, line = raw_fn.line },
      call.args or {}, ctx, parent, call)
  end
  if not (is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name") then
    fail(call, "unsupported call statement")
  end
  if fn.obj.name == "scratch" then
    local name = fn.key.value
    if name == "yield" then
      local id = self.builder:add("control_wait", parent)
      self.builder:set_inputs(id, { DURATION = { 1, { 4, "0" } } })
      return id, id
    end
    if name == "wait" then
      local id = self.builder:add("control_wait", parent)
      self.builder:set_inputs(id, { DURATION = self:value_input(call.args[1], ctx, id, 4) })
      return id, id
    end
    if name == "ask_and_wait" then
      local id = self.builder:add("sensing_askandwait", parent)
      self.builder:set_inputs(id, { QUESTION = self:value_input(call.args[1], ctx, id, 10) })
      return id, id
    end
    if name == "set_drag_mode" then
      local id = self.builder:add("sensing_setdragmode", parent)
      self.builder.blocks[id].fields = { DRAG_MODE = { const_str(call.args[1], self.env, "drag mode"), null } }
      return id, id
    end
    if name == "create_clone" then
      local id = self.builder:add("control_create_clone_of", parent)
      local menu, _ = self:menu_input(call.args[1], ctx, id, "control_create_clone_of_menu", "CLONE_OPTION", "_myself_")
      self.builder:set_inputs(id, { CLONE_OPTION = menu })
      return id, id
    end
    if name == "broadcast_and_wait" then
      local bname = const_str(call.args[1], self.env, "broadcast")
      local bid = ensure_broadcast(bname)
      local id = self.builder:add("event_broadcastandwait", parent)
      local mid = self.builder:add("event_broadcast_menu", id, {
        shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
      })
      self.builder:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
      return id, id
    end
    if name == "broadcast" then
      local bname = const_str(call.args[1], self.env, "broadcast")
      local bid = ensure_broadcast(bname)
      local id = self.builder:add("event_broadcast", parent)
      local mid = self.builder:add("event_broadcast_menu", id, {
        shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
      })
      self.builder:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
      return id, id
    end
    if name == "set" or name == "change" then
      local global = #call.args >= 3 and call.args[3].kind == "str" and call.args[3].value == "global"
      local v = self:var_from_name(call.args[1], ctx, global)
      local opcode = name == "set" and "data_setvariableto" or "data_changevariableby"
      local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    if name == "unknown_procedure" then
      -- The decompiler emits this for calls to custom blocks it could not
      -- resolve: a body-less definition and no definition are both no-ops.
      return nil, nil
    end
    if name == "unsupported" or name == "noop" then
      local op = unparen(call.args[1])
      if not (is_node(op) and op.kind == "str") then
        fail(call, "scratch." .. name .. " requires a literal opcode string")
      end
      return nil, nil
    end
    if name == "debug" then return nil, nil end
    if name == "list_set" or name == "list_add" or name == "list_delete"
        or name == "list_remove" or name == "list_insert" or name == "list_replace"
        or name == "list_delete_all" then
      local l = self:list_from(call.args[1], ctx, parent)
      if name == "list_delete_all" then
        local id = self.builder:add("data_deletealloflist", parent, { fields = { LIST = { l.name, l.id } } })
        return id, id
      end
      if name == "list_add" then
        local id = self.builder:add("data_addtolist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(call.args[2], ctx, id, 10) })
        return id, id
      end
      if name == "list_delete" or name == "list_remove" then
        local id = self.builder:add("data_deleteoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { INDEX = self:value_input(call.args[2], ctx, id, 4) })
        return id, id
      end
      local opcode = name == "list_set" and "data_replaceitemoflist" or
        (name == "list_insert" and "data_insertatlist" or "data_replaceitemoflist")
      local id = self.builder:add(opcode, parent, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, {
        INDEX = self:value_input(call.args[2], ctx, id, 4),
        ITEM = self:value_input(call.args[3], ctx, id, 10),
      })
      return id, id
    end
    if name == "if_else" then
      local id = self.builder:add("control_if_else", parent)
      local inputs = { CONDITION = self:bool_input(call.args[1], ctx, id) }
      local thenf = call.args[2]
      local elsef = call.args[3]
      if thenf and thenf.kind == "function" then
        local sub = self:sequence(thenf.proto.body or {}, ctx, id, { strip_yield = true })
        if sub then inputs.SUBSTACK = { 2, sub } end
      end
      if elsef and elsef.kind == "function" then
        local sub = self:sequence(elsef.proto.body or {}, ctx, id, { strip_yield = true })
        if sub then inputs.SUBSTACK2 = { 2, sub } end
      end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "repeat_" then
      local id = self.builder:add("control_repeat", parent)
      local inputs = { TIMES = self:value_input(call.args[1], ctx, id, 4) }
      local sub = self:sequence(callback_body(call.args[2], "repeat_ body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "forever" then
      local id = self.builder:add("control_forever", parent)
      local sub = self:sequence(callback_body(call.args[1], "forever body"), ctx, id, { strip_yield = true })
      if sub then self.builder:set_inputs(id, { SUBSTACK = { 2, sub } }) end
      return id, id
    end
    if name == "repeat_until" then
      local id = self.builder:add("control_repeat_until", parent)
      local inputs = { CONDITION = self:bool_input(condition_fn(call.args[1], "repeat_until condition"), ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "repeat_until body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "wait_until" then
      local id = self.builder:add("control_wait_until", parent)
      self.builder:set_inputs(id, { CONDITION = self:bool_input(condition_fn(call.args[1], "wait_until condition"), ctx, id) })
      return id, id
    end
    if name == "while_" then
      local id = self.builder:add("control_while", parent)
      local inputs = { CONDITION = self:bool_input(condition_fn(call.args[1], "while_ condition"), ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "while_ body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "for_each" then
      local var_name = const_str(call.args[1], self.env, "for_each variable")
      local l = self:list_from(call.args[2], ctx, parent)
      local v = ensure_var(ctx.target, var_name, "")
      local id = self.builder:add("control_for_each", parent, { fields = { VARIABLE = { v.name, v.id } } })
      local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { l.name, l.id } } })
      local inputs = { VALUE = { 3, len, { 4, "" } } }
      local sub = self:sequence(callback_body(call.args[3], "for_each body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "if_" then
      local id = self.builder:add("control_if", parent)
      local inputs = { CONDITION = self:bool_input(call.args[1], ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "if_ body"), ctx, id)
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "call" then
      local key = const_str(call.args[1], self.env, "procedure key")
      local proc = nil
      for _, p in ipairs(ctx.target.procedures) do if p.key == key then proc = p end end
      if not proc then fail(call, "unknown procedure '" .. key .. "'") end
      local node = { args = {} }
      for i = 2, #call.args do node.args[#node.args + 1] = call.args[i] end
      local ref = self:procedure_call(node, proc, ctx, parent)
      return ref.id, ref.id
    end
    if name == "show_variable" or name == "hide_variable" then
      local v = self:var_from_name(call.args[1], ctx, false)
      local opcode = name == "show_variable" and "data_showvariable" or "data_hidevariable"
      local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
      return id, id
    end
    if name == "stop_all" or name == "stop_this_script" or name == "stop_other_scripts" then
      local option = ({ stop_all = "all", stop_this_script = "this script", stop_other_scripts = "other scripts in sprite" })[name]
      local id = self.builder:add("control_stop", parent, { fields = { STOP_OPTION = { option, null } } })
      if option == "other scripts in sprite" then
        self.builder.blocks[id].mutation = { tagName = "mutation", children = array({}), hasnext = "true" }
      end
      return id, id
    end
    if name == "reset_timer" then
      local id = self.builder:add("sensing_resettimer", parent)
      return id, id
    end
    if name == "delete_clone" then
      local id = self.builder:add("control_delete_this_clone", parent)
      return id, id
    end
    if METHOD_NAMES[name] and call.args[1] and self:resolve_target(call.args[1], ctx) then
      local args = {}
      for i = 2, #call.args do args[#args + 1] = call.args[i] end
      local ref = self:method_block({ kind = "methodcall", obj = call.args[1], name = name,
        args = args, line = call.line }, ctx, parent)
      return ref.id, ref.id
    end
    fail(call, "unknown scratch statement '" .. name .. "'")
  end
  if fn.obj.name == "table" and fn.key.value == "remove" then
    local l = self:resolve_list(call.args[1], ctx)
    if not l then fail(call, "table.remove expects a list") end
    local id = self.builder:add("data_deleteoflist", parent, { fields = { LIST = { l.name, l.id } } })
    if #call.args >= 2 then
      self.builder:set_inputs(id, { INDEX = self:value_input(call.args[2], ctx, id, 4) })
    else
      local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, { INDEX = { 3, len, { 4, "" } } })
    end
    return id, id
  end
  if fn.obj.name == "table" and fn.key.value == "insert" then
    local l = self:resolve_list(call.args[1], ctx)
    if not l then fail(call, "table.insert expects a list") end
    if #call.args == 2 then
      local id = self.builder:add("data_addtolist", parent, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, { ITEM = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    local id = self.builder:add("data_insertatlist", parent, { fields = { LIST = { l.name, l.id } } })
    self.builder:set_inputs(id, {
      INDEX = self:value_input(call.args[2], ctx, id, 4),
      ITEM = self:value_input(call.args[3], ctx, id, 10),
    })
    return id, id
  end
  fail(call, "unsupported statement call")
end

function Compiler:compile_procedure(proc, ctx, index)
  local b = self.builder
  local def = b:add("procedures_definition", nil, { topLevel = true, x = 0, y = index * 400 })
  local shadows = {}
  proc.argument_ids = {}
  for i, param in ipairs(proc.params) do
    local argid = "argid_" .. i
    proc.argument_ids[i] = argid
    local opcode = param.type == "boolean" and "argument_reporter_boolean" or "argument_reporter_string_number"
    local sid = b:add(opcode, nil, { shadow = true, fields = { VALUE = { param.name, null } } })
    shadows[#shadows + 1] = sid
  end
  local mutation = {
    tagName = "mutation", children = array({}), proccode = proc.proccode,
    argumentids = json.encode(array(proc.argument_ids)),
    argumentnames = json.encode(array((function()
      local n = {}; for i, p in ipairs(proc.params) do n[i] = p.name end; return n
    end)())),
    argumentdefaults = json.encode(array((function()
      local n = {}; for i, p in ipairs(proc.params) do n[i] = p.default or "" end; return n
    end)())),
    argumenttypes = json.encode(array((function()
      local n = {}; for i, p in ipairs(proc.params) do n[i] = p.type end; return n
    end)())),
    warp = proc.warp and "true" or "false",
  }
  local proto = b:add("procedures_prototype", def, { shadow = true, mutation = mutation })
  for _, sid in ipairs(shadows) do b.blocks[sid].parent = proto end
  local proto_inputs = {}
  for i, sid in ipairs(shadows) do proto_inputs[proc.argument_ids[i]] = { 1, sid } end
  b:set_inputs(proto, proto_inputs)
  b:set_inputs(def, { custom_block = { 1, proto } })

  ctx:push()
  ctx.current_proc = proc
  local self_ref = { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  local stage_ref = { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  ctx:bind("self", self_ref)
  ctx:bind("stage", stage_ref)
  local body_names = proc.proto and proc.proto.params or {}
  local offset = 0
  if proc.receiver and body_names[1] == proc.receiver then offset = 1
  elseif body_names[1] == "self" or body_names[1] == "stage" then offset = 1 end
  if offset == 1 and body_names[1] then
    ctx:bind(body_names[1], body_names[1] == "stage" and stage_ref or self_ref)
  end
  for i, param in ipairs(proc.params) do
    local binding = { kind = "param", name = param.name, typ = param.type }
    ctx:bind(param.name, binding)
    local body_name = body_names[offset + i]
    if body_name and body_name ~= param.name then ctx:bind(body_name, binding) end
  end
  local first = self:sequence(proc.proto.body or {}, ctx, def, { terminal_return = true })
  ctx:pop()
  ctx.current_proc = nil
  if first then b:link(def, first) end
  return def
end

function Compiler:compile_script(script, ctx, index)
  local b = self.builder
  local hat = script.hat
  local opcode = ({
    when_green_flag = "event_whenflagclicked",
    when_key_pressed = "event_whenkeypressed",
    when_this_sprite_clicked = "event_whenthisspriteclicked",
    when_stage_clicked = "event_whenstageclicked",
    when_broadcast = "event_whenbroadcastreceived",
    when_backdrop_switches_to = "event_whenbackdropswitchesto",
    when_greater_than = "event_whengreaterthan",
    when_cloned = "control_start_as_clone",
  })[hat]
  if not opcode then fail(script, "unknown hat '" .. tostring(hat) .. "'") end
  local id = b:add(opcode, nil, { topLevel = true, x = 0, y = index * 400 })
  local fields, inputs = {}, {}
  if hat == "when_key_pressed" then
    fields.KEY_OPTION = { const_str(script.args[1], self.env, "key"), null }
  elseif hat == "when_broadcast" then
    local name = const_str(script.args[1], self.env, "broadcast")
    local bid = ensure_broadcast(name)
    fields.BROADCAST_OPTION = { canonical_broadcast(name), bid }
  elseif hat == "when_backdrop_switches_to" then
    fields.BACKDROP = { const_str(script.args[1], self.env, "backdrop"), null }
  elseif hat == "when_greater_than" then
    fields.WHENGREATERTHANMENU = { const_str(script.args[1], self.env, "greater-than option"), null }
    inputs.VALUE = self:value_input(script.args[2], ctx, id, 4)
  end
  b.blocks[id].fields = fields
  b:set_inputs(id, inputs)

  local params = script.proto and script.proto.params or {}
  if #params > 1 then
    fail(script, "script functions may take at most one parameter (the target), got " .. #params)
  end
  if script.proto and script.proto.is_vararg then
    fail(script, "vararg script functions are not supported")
  end
  ctx:push()
  ctx.current_proc = nil
  local self_ref = { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  local stage_ref = { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  ctx:bind("self", self_ref)
  ctx:bind("stage", stage_ref)
  if params[1] then ctx:bind(params[1], params[1] == "stage" and stage_ref or self_ref) end
  local first = self:sequence(script.proto.body or {}, ctx, id, { terminal_return = true })
  ctx:pop()
  if first then b:link(id, first) end
  return id
end

function Compiler:compile_target(target)
  self.builder = Builder.new()
  self.target = target
  local ctx = Ctx.new(self, target)
  for i, proc in ipairs(target.procedures) do
    self:compile_procedure(proc, ctx, i - 1)
  end
  for i, script in ipairs(target.scripts) do
    self:compile_script(script, ctx, #target.procedures + i - 1)
  end
  target.blocks = self.builder.blocks
  target._block_count = self.builder.n
end

-- ---------------------------------------------------------------------------
-- JSON project construction
-- ---------------------------------------------------------------------------

local function variable_map(target)
  local out = {}
  for _, v in ipairs(target.variables) do
    out[v.id] = array({ v.name, v.value == nil and "" or v.value })
  end
  return out
end

local function list_map(target)
  local out = {}
  for _, l in ipairs(target.lists) do
    out[l.id] = array({ l.name, array(l.items or {}) })
  end
  return out
end

-- Assets are content addressed: the file name is the md5 of the bytes plus the
-- format extension. Decompiled projects reference them under an owner folder, so
-- the archive entry (and the assetId) is the base name only.
local function asset_entry(name)
  local base = name:match("([^/\\]+)$") or name
  local ext = base:match("%.([%a%d]+)$") or ""
  local id = base:gsub("%.[^.]*$", "")
  return base, ext, id
end

local function costume_json(costume)
  local asset = costume.asset or (PLACEHOLDER_MD5 .. ".svg")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "svg"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "costume asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not costume.asset then
    add_asset(PLACEHOLDER_MD5 .. ".svg", PLACEHOLDER_SVG)
  else
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = io.open(path, "rb")
    if not f then fail(nil, "cannot read asset '" .. path .. "'") end
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  -- The runtime bounds drop to a centred 1x1 box when w/h are absent, while
  -- scratch-vm's headless bounds fall back to 8x8 around rotationCenter.  Emit
  -- the same 1x1 box so touching and edge bounce agree between the two.
  local w, h = costume.w, costume.h
  local cx, cy = costume.cx, costume.cy
  if w == nil or h == nil then
    w, h, cx, cy = 1, 1, 0.5, 0.5
  end
  return {
    name = costume.name, bitmapResolution = 1, dataFormat = ext,
    assetId = id, md5ext = base,
    rotationCenterX = cx or 0, rotationCenterY = cy or 0,
    w = w, h = h,
  }
end

local function sound_json(sound)
  local asset = sound.asset or (PLACEHOLDER_MD5 .. ".wav")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "wav"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "sound asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not sound.asset then add_asset(PLACEHOLDER_MD5 .. ".wav", PLACEHOLDER_WAV)
  else
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = assert(io.open(path, "rb"))
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  return {
    name = sound.name, assetId = id, dataFormat = ext, md5ext = base,
    rate = sound.rate or 44100, sampleCount = sound.samples or 0,
  }
end

local function target_json(target, layer)
  local costumes = {}
  for _, c in ipairs(target.costumes) do costumes[#costumes + 1] = costume_json(c) end
  if #costumes == 0 then costumes[1] = costume_json({ name = "backdrop1" }) end
  local sounds = {}
  for _, s in ipairs(target.sounds) do sounds[#sounds + 1] = sound_json(s) end
  local out = {
    isStage = target.is_stage, name = target.name,
    variables = variable_map(target), lists = list_map(target), broadcasts = {},
    blocks = target.blocks or {}, comments = {}, currentCostume = target.current_costume or 0,
    costumes = array(costumes), sounds = array(sounds), volume = 100,
    layerOrder = layer,
  }
  if target.is_stage then
    out.tempo = 60; out.videoTransparency = 50; out.videoState = "off"
    out.textToSpeechLanguage = null
    local b = {}
    for name, id in pairs(project.broadcast_ids or {}) do b[id] = name end
    out.broadcasts = b
  else
    out.visible = target.visible and true or false
    out.x = target.x + 0.0; out.y = target.y + 0.0
    out.size = target.size + 0.0; out.direction = target.direction + 0.0
    out.draggable = false
    out.rotationStyle = target.rotation_style or "all around"
  end
  return out
end

local function project_json()
  local targets = { target_json(project.stage, 0) }
  for i, t in ipairs(project.sprites) do targets[#targets + 1] = target_json(t, t.layer_order or i) end
  local extensions = {}
  local function scan(blocks)
    for _, b in pairs(blocks) do
      if type(b) == "table" and b.opcode and b.opcode:match("^pen_") then extensions[1] = "pen" end
    end
  end
  for _, t in ipairs(targets) do scan(t.blocks) end
  return {
    targets = array(targets), monitors = array({}), extensions = array(extensions),
    meta = { semver = "3.0.0", vm = "0.2.0", agent = "s2l-lua-to-sb3" },
  }
end

-- ---------------------------------------------------------------------------
-- Store-only ZIP writer
-- ---------------------------------------------------------------------------

local CRC_TABLE = nil
local function crc32(s)
  if not CRC_TABLE then
    CRC_TABLE = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if c % 2 == 1 then c = ((c // 2) ~ 0xedb88320) & 0xffffffff
        else c = math.floor(c / 2) end
      end
      CRC_TABLE[i] = c
    end
  end
  local c = 0xffffffff
  for i = 1, #s do
    local b = s:byte(i)
    c = CRC_TABLE[(c ~ b) & 0xff] ~ (c // 256)
    c = c & 0xffffffff
  end
  return (c ~ 0xffffffff) & 0xffffffff
end

local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
local function u32(n)
  n = n % 4294967296
  return string.char(n % 256, math.floor(n / 256) % 256,
    math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function write_sb3(path, text, assets)
  s2l_write_sb3(path, text, assets)
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------

local ast = s2l_parse(input_path)
parse_project(ast)

-- Attach body parameter names to procedure ASTs so positional parameters can
-- be bound under their source names.
local function scan_functions(node, procs)
  if type(node) ~= "table" then return end
  if node.kind == "function" and node.proto then
    local body = node.proto.body or {}
    -- Names are not exported for proto parameters; rely on spec parameter order.
  end
  for _, v in pairs(node) do scan_functions(v, procs) end
end

local compiler = Compiler.new()
compiler:compile_target(project.stage)
for _, target in ipairs(project.sprites) do
  compiler:compile_target(target)
end

local p = project_json()
local text = json.encode(p, true)
write_sb3(output_path, text, project.assets)

if want_stats then
  local blocks = 0
  local vars, lists, procs, scripts = 0, 0, 0, 0
  for _, t in ipairs(p.targets) do
    for _ in pairs(t.blocks) do blocks = blocks + 1 end
    for _ in pairs(t.variables) do vars = vars + 1 end
    for _ in pairs(t.lists) do lists = lists + 1 end
  end
  for _, t in ipairs({ project.stage, table.unpack(project.sprites) }) do
    procs = procs + #t.procedures
    scripts = scripts + #t.scripts
  end
  print(json.encode({
    targets = #p.targets, blocks = blocks, assets = #project.assets,
    variables = vars, lists = lists, procedures = procs, scripts = scripts,
  }, true))
else
  print(output_path)
end
