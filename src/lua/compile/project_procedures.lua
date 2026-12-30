-- Procedure specification parsing, parameter inference and sidecar metadata.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local scratch_string = core.scratch_string
local get_field = core.get_field
local positional = core.positional
local keyed = core.keyed
local copy_scope = core.copy_scope
local meta = deps.project_meta

local M = {}

local function validate_proccode(proccode, params, node)
  local kinds = {}
  local index = 1
  while index <= #proccode do
    local char = string.sub(proccode, index, index)
    if char == "%" then
      local next_char = string.sub(proccode, index + 1, index + 1)
      if next_char == "%" then
        index = index + 2
      elseif next_char == "s" or next_char == "b" or next_char == "n" then
        kinds[#kinds + 1] = next_char
        index = index + 2
      else
        index = index + 1
      end
    else
      index = index + 1
    end
  end
  if #kinds ~= #params then
    fail(node, "procedure proccode '" .. proccode .. "' has " .. #kinds ..
      " placeholder(s) for " .. #params .. " parameter(s)")
  end
  for position, kind in ipairs(kinds) do
    local param = params[position]
    local ptype = param.type
    if kind == "b" and ptype ~= "boolean" then
      fail(node, "procedure proccode '" .. proccode .. "' uses %b for non-boolean parameter '" .. param.name .. "'")
    elseif kind == "s" and ptype == "boolean" then
      fail(node, "procedure proccode '" .. proccode .. "' uses %s for boolean parameter '" .. param.name .. "'")
    elseif kind == "n" and ptype ~= "number" then
      fail(node, "procedure proccode '" .. proccode .. "' uses %n for non-number parameter '" .. param.name .. "'")
    end
  end
end

local function parse_params(tbl, ctx)
  local out = {}
  for _, p in ipairs(positional(tbl)) do
    local name = ctx.const_str(get_field(p, "name"), ctx.project.env, "parameter name")
    local ptype = ctx.const_str(get_field(p, "type") or { kind = "str", value = "number" }, ctx.project.env, "parameter type")
    local default_node = get_field(p, "default")
    local d = ""
    if default_node then
      local value = ctx.const(default_node, ctx.project.env)
      if value ~= nil then
        local value_type = type(value)
        if value_type == "string" or value_type == "number" or value_type == "boolean" then
          d = scratch_string(value)
        else
          fail(default_node, "parameter default must be a string, number or boolean")
        end
      end
    end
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

function M.parse_procedures(tbl, names_node, order_node, meta_node, ctx)
  local const = ctx.const
  local const_str = ctx.const_str
  local project = ctx.project
  local env = project.env
  local names = meta.parse_names(names_node, const, env, "procedure")
  local order = meta.parse_order(order_node, const, env, "procedure")
  local meta_map = {}
  if meta_node then
    if not is_node(meta_node) or meta_node.kind ~= "table" then
      fail(meta_node, "procedure_meta must be a table mapping procedure keys to metadata")
    end
    for _, entry in ipairs(keyed(meta_node)) do
      local spec = entry.value
      if not is_node(spec) or spec.kind ~= "table" then
        fail(spec, "procedure_meta['" .. entry.name .. "'] must be a table")
      end
      local m = {}
      local pc = get_field(spec, "proccode")
      if pc then m.proccode = const_str(pc, env, "procedure_meta proccode") end
      local ps = get_field(spec, "params")
      if ps then m.params = parse_params(ps, ctx) end
      local w = get_field(spec, "warp")
      if w then m.warp = const(w, env) and true or false end
      meta_map[entry.name] = m
    end
  end
  local out = {}
  local used = {}
  local empty_tbl = { kind = "table", fields = {} }
  for _, entry in ipairs(keyed(tbl or empty_tbl)) do
    local spec = entry.value
    local m = meta_map[entry.name]
    local display = names and names[entry.name]
    local proccode, params, warp, stops, fn, receiver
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
      if m and m.params then params = m.params end
      local parts = { entry.name }
      for _, p in ipairs(params) do
        parts[#parts + 1] = p.type == "boolean" and "%b" or "%s"
      end
      proccode = (m and m.proccode) or display or table.concat(parts, " ")
      warp = m and m.warp or false
    else
      local pc = get_field(spec, "proccode")
      if pc then
        proccode = const_str(pc, env, "proccode")
      elseif m and m.proccode then
        proccode = m.proccode
      elseif display then
        proccode = display
      else
        fail(spec, "proccode must be a string")
      end
      local ps = get_field(spec, "params")
      if ps then
        params = parse_params(ps, ctx)
      elseif m and m.params then
        params = m.params
      else
        params = {}
      end
      local w = get_field(spec, "warp")
      if w then
        warp = const(w, env) and true or false
      elseif m and m.warp ~= nil then
        warp = m.warp
      else
        warp = false
      end
      local st = get_field(spec, "stops")
      if st then
        stops = const(st, env) and true or false
      end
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
    validate_proccode(proccode, params, spec)
    if used[proccode] then
      local n = 2
      while used[proccode .. " (" .. n .. ")"] do n = n + 1 end
      proccode = proccode .. " (" .. n .. ")"
    end
    used[proccode] = true
    local argument_ids = {}
    for i = 1, #params do argument_ids[i] = "argid_" .. i end
    out[#out + 1] = {
      key = entry.name, proccode = proccode, params = params, warp = warp and true or false,
      stops = stops,
      proto = fn.proto, argument_ids = argument_ids, receiver = receiver,
      comments = fn._comments or (is_node(spec) and spec._comments) or nil,
    }
  end
  local known = {}
  for _, p in ipairs(out) do known[p.key] = true end
  if names then
    for key in pairs(names) do
      if not known[key] then
        fail(names_node, "procedure_names names unknown procedure '" .. key .. "'")
      end
    end
  end
  for key in pairs(meta_map) do
    if not known[key] then
      fail(meta_node, "procedure_meta names unknown procedure '" .. key .. "'")
    end
  end
  if order then
    local by_key = {}
    for _, p in ipairs(out) do by_key[p.key] = p end
    local ordered, seen = {}, {}
    for i, key in ipairs(order) do
      local p = by_key[key]
      if not p then
        fail(order_node, "procedure_order[" .. i .. "] names unknown procedure '" .. key .. "'")
      end
      if seen[key] then
        fail(order_node, "procedure_order lists procedure '" .. key .. "' more than once")
      end
      seen[key] = true
      ordered[#ordered + 1] = p
    end
    for _, p in ipairs(out) do
      if not seen[p.key] then ordered[#ordered + 1] = p end
    end
    out = ordered
  end
  return out
end

return M
end
