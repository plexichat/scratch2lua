-- ---------------------------------------------------------------------------
-- Project module resolution and inlining
-- ---------------------------------------------------------------------------
--
-- A decompiled project is split across stage.lua, sprites/<name>.lua and
-- sprites/<name>/<group>.lua; project.lua assembles them with require, and a
-- split target assembles its scripts with scratch.scripts{...} or
-- scratch.merge{...}.  Resolve all of that here so the rest of the compiler
-- sees one table, exactly as it did for the single-file layout.

return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local input_path = core.input_path
local copy_scope = core.copy_scope
local comments_mod = deps.comments

local M = {}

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
local module_cache = {}
local def_cache_key = {}
local needs_resolve = setmetatable({}, { __mode = "k" })
local proto_has_concat = setmetatable({}, { __mode = "k" })
local concat_nodes = setmetatable({}, { __mode = "k" })
local current_proto = nil
deps.proto_has_concat = proto_has_concat

local function mark_current_proto()
  if current_proto then current_proto.has = true end
end

local function mark_concat_node(node)
  if node ~= nil then concat_nodes[node] = true end
  mark_current_proto()
end

local function is_scripts_merge_call(node)
  if not (is_node(node) and node.kind == "call") then return false end
  local fn = node.fn
  if not (is_node(fn) and fn.kind == "index" and is_node(fn.obj) and fn.obj.kind == "name"
      and fn.obj.name == "scratch" and is_node(fn.key)) then
    return false
  end
  local key = fn.key.value
  return key == "scripts" or key == "merge"
end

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

local function unparen_node(node)
  while is_node(node) and node.kind == "paren" do node = node.e end
  return node
end

local function is_table_concat_fn(fn)
  fn = unparen_node(fn)
  if not (is_node(fn) and fn.kind == "index") then return false end
  local obj = unparen_node(fn.obj)
  local key = unparen_node(fn.key)
  return is_node(obj) and obj.kind == "name" and obj.name == "table"
    and is_node(key) and key.kind == "str" and key.value == "concat"
end

local function resolve_expr_list(list, defs, stack, scope)
  if list == nil then return {} end
  local out = nil
  for i = 1, #list do
    local e = list[i]
    local r = resolve_expr(e, defs, stack, scope)
    if r ~= e then
      if not out then
        out = {}
        for j = 1, i - 1 do out[j] = list[j] end
      end
      out[i] = r
    elseif out then
      out[i] = r
    end
  end
  return out or list
end

resolve_function_proto = function(proto, defs, stack, outer_scope)
  if not proto then return nil end
  local scope = copy_scope(outer_scope)
  for _, pname in ipairs(proto.params or {}) do scope[pname] = true end
  local prev_proto = current_proto
  local marker = {}
  current_proto = marker
  local body = resolve_block(proto.body, defs, stack, scope)
  current_proto = prev_proto
  local out
  if proto.body ~= nil and body == proto.body then
    out = proto
  else
    out = {
      line = proto.line, nparams = proto.nparams, params = proto.params,
      is_vararg = proto.is_vararg, body = body,
    }
  end
  if marker.has then
    proto_has_concat[out] = true
    if prev_proto then prev_proto.has = true end
  end
  return out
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
    local rhs = resolve_expr_list(stmt.rhs, defs, stack, scope)
    for _, name in ipairs(stmt.names or {}) do scope[name] = true end
    if stmt.rhs ~= nil and rhs == stmt.rhs then return stmt end
    local out = shallow_copy(stmt)
    out.rhs = rhs
    return out
  elseif k == "localfunc" then
    local name = stmt.names and stmt.names[1]
    if name then scope[name] = true end
    local proto = resolve_function_proto(stmt.proto, defs, stack, scope)
    if proto == stmt.proto then return stmt end
    local out = shallow_copy(stmt)
    out.proto = proto
    return out
  elseif k == "assign" then
    local src_lhs = stmt.lhs
    local lhs = {}
    local lhs_changed = src_lhs == nil
    if src_lhs then
      for i = 1, #src_lhs do
        local e = src_lhs[i]
        local r = resolve_lhs(e, defs, stack, scope)
        if r ~= e then lhs_changed = true end
        lhs[i] = r
      end
    end
    local rhs = resolve_expr_list(stmt.rhs, defs, stack, scope)
    if not lhs_changed and stmt.rhs ~= nil and rhs == stmt.rhs then
      return stmt
    end
    local out = shallow_copy(stmt)
    out.lhs, out.rhs = lhs, rhs
    return out
  elseif k == "expr" then
    local e = resolve_expr(stmt.e, defs, stack, scope)
    if e == stmt.e then return stmt end
    local out = shallow_copy(stmt)
    out.e = e
    return out
  elseif k == "do" then
    local body = resolve_block(stmt.body, defs, stack, copy_scope(scope))
    if stmt.body ~= nil and body == stmt.body then return stmt end
    local out = shallow_copy(stmt)
    out.body = body
    return out
  elseif k == "while" then
    local e = resolve_expr(stmt.e, defs, stack, scope)
    local body = resolve_block(stmt.body, defs, stack, copy_scope(scope))
    if e == stmt.e and stmt.body ~= nil and body == stmt.body then return stmt end
    local out = shallow_copy(stmt)
    out.e = e
    out.body = body
    return out
  elseif k == "repeat" then
    local body_scope = copy_scope(scope)
    local body = resolve_block(stmt.body, defs, stack, body_scope)
    local e = resolve_expr(stmt.e, defs, stack, body_scope)
    if e == stmt.e and stmt.body ~= nil and body == stmt.body then return stmt end
    local out = shallow_copy(stmt)
    out.body = body
    out.e = e
    return out
  elseif k == "if" then
    local conds = resolve_expr_list(stmt.conds, defs, stack, scope)
    local src_blocks = stmt.blocks
    local blocks = {}
    local blocks_changed = src_blocks == nil
    if src_blocks then
      for i = 1, #src_blocks do
        local b = resolve_block(src_blocks[i], defs, stack, copy_scope(scope))
        if b ~= src_blocks[i] then blocks_changed = true end
        blocks[i] = b
      end
    end
    local elsebody = resolve_block(stmt.elsebody, defs, stack, copy_scope(scope))
    if not blocks_changed and conds == stmt.conds and elsebody == stmt.elsebody then
      return stmt
    end
    local out = shallow_copy(stmt)
    out.conds, out.blocks, out.elsebody = conds, blocks, elsebody
    return out
  elseif k == "numfor" then
    local start = resolve_expr(stmt.start, defs, stack, scope)
    local limit = resolve_expr(stmt.limit, defs, stack, scope)
    local step = stmt.step and resolve_expr(stmt.step, defs, stack, scope) or nil
    local body_scope = copy_scope(scope)
    if stmt.var then body_scope[stmt.var] = true end
    local body = resolve_block(stmt.body, defs, stack, body_scope)
    if start == stmt.start and limit == stmt.limit and step == stmt.step
        and stmt.body ~= nil and body == stmt.body then
      return stmt
    end
    local out = shallow_copy(stmt)
    out.start, out.limit, out.step, out.body = start, limit, step, body
    return out
  elseif k == "genfor" then
    local exprs = resolve_expr_list(stmt.exprs, defs, stack, scope)
    local body_scope = copy_scope(scope)
    for _, v in ipairs(stmt.vars or {}) do body_scope[v] = true end
    local body = resolve_block(stmt.body, defs, stack, body_scope)
    if stmt.exprs ~= nil and exprs == stmt.exprs and stmt.body ~= nil and body == stmt.body then
      return stmt
    end
    local out = shallow_copy(stmt)
    out.exprs = exprs
    out.body = body
    return out
  elseif k == "return" then
    local rhs = resolve_expr_list(stmt.rhs, defs, stack, scope)
    if stmt.rhs ~= nil and rhs == stmt.rhs then return stmt end
    local out = shallow_copy(stmt)
    out.rhs = rhs
    return out
  end
  return stmt
end

resolve_block = function(stmts, defs, stack, scope)
  if stmts == nil then return {} end
  local out = nil
  for i = 1, #stmts do
    local stmt = stmts[i]
    local r = resolve_stmt(stmt, defs, stack, scope)
    if r ~= stmt then
      if not out then
        out = {}
        for j = 1, i - 1 do out[j] = stmts[j] end
      end
      out[i] = r
    elseif out then
      out[i] = r
    end
  end
  return out or stmts
end

local function table_field_node(tbl, key)
  if not (is_node(tbl) and tbl.kind == "table") then return nil end
  if tbl._literal_value ~= nil then
    if not (is_node(key) and (key.kind == "str" or key.kind == "int" or key.kind == "num")) then return nil end
    local value = tbl._literal_value[key.value]
    if value == nil then return nil end
    return core.literal_node(value)
  end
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
  if k == "int" or k == "num" or k == "str" or k == "true" or k == "false" or k == "nil" then
    return node
  end
  if k == "name" then
    if scope and scope[node.name] then return node end
    local def = defs[node.name]
    if def == nil then return node end
    if def.kind == "scratch_module" then
      return { kind = "name", name = "scratch", line = node.line }
    end
    local key = def
    if stack[key] then
      if is_node(def) and def.kind == "function" then
        fail(node, "recursive top-level function '" .. node.name .. "' is not supported")
      end
      fail(node, "cyclic top-level definition involving '" .. node.name .. "'")
    end
    local cache = defs[def_cache_key]
    if not cache then
      cache = {}
      defs[def_cache_key] = cache
    end
    local resolved = cache[key]
    if resolved == nil then
      stack[key] = true
      local mod = module_name(def)
      if mod and mod ~= "scratch" then
        resolved = load_module(mod, def, stack)
      else
        resolved = resolve_expr(def, defs, stack, nil)
      end
      stack[key] = nil
      cache[key] = resolved
    end
    if is_node(resolved) and resolved.kind == "function" and not resolved.origin_name then
      local copy = shallow_copy(resolved)
      copy.origin_name = node.name
      if concat_nodes[resolved] then concat_nodes[copy] = true end
      resolved = copy
    end
    if resolved ~= nil and concat_nodes[resolved] then mark_current_proto() end
    return resolved
  end
  if k == "function" then
    local proto = resolve_function_proto(node.proto, defs, stack, scope)
    local has_concat = proto ~= nil and proto_has_concat[proto]
    if proto == node.proto and node.origin_name == nil then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "function", line = node.line, proto = proto,
                  _comments = node._comments }
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "table" then
    if node._literal_value ~= nil then return node end
    local src = node.fields or {}
    local nsrc = #src
    if nsrc > 0 then
      local all_scalar = true
      for i = 1, nsrc do
        local f = src[i]
        if f.fkind ~= 0 then all_scalar = false; break end
        local fk = f.key
        if fk ~= nil and type(fk) == "table" then
          local kk = fk.kind
          if kk ~= "int" and kk ~= "num" and kk ~= "str" and kk ~= "true"
              and kk ~= "false" and kk ~= "nil" then
            all_scalar = false; break
          end
        end
        local fv = f.value
        if type(fv) == "table" then
          local vk = fv.kind
          if vk ~= "int" and vk ~= "num" and vk ~= "str" and vk ~= "true"
              and vk ~= "false" and vk ~= "nil" then
            all_scalar = false; break
          end
        end
      end
      if all_scalar then return node end
    end
    local fields = nil
    local helper_mod = deps.idiomatic_helpers
    local marked = false
    local has_concat = false
    for i = 1, #src do
      local f = src[i]
      local fk = f.key
      local rk = fk or nil
      if type(rk) == "table" then
        local kk = rk.kind
        if kk and kk ~= "int" and kk ~= "num" and kk ~= "str" and kk ~= "true"
            and kk ~= "false" and kk ~= "nil" then
          rk = resolve_expr(rk, defs, stack, scope)
        end
      end
      local fv = f.value
      local rv = fv
      if type(rv) == "table" then
        local vk = rv.kind
        if vk and vk ~= "int" and vk ~= "num" and vk ~= "str" and vk ~= "true"
            and vk ~= "false" and vk ~= "nil" then
          rv = resolve_expr(rv, defs, stack, scope)
        end
      end
      local rv_kind = type(rv) == "table" and rv.kind or nil
      if not marked and rv_kind then
        if rv_kind == "table" then
          if needs_resolve[rv] then marked = true end
        elseif rv_kind == "call" then
          if is_scripts_merge_call(rv) or module_name(rv) ~= nil then marked = true end
        elseif rv_kind == "paren" then
          if module_name(rv) ~= nil then marked = true end
        end
      end
      if f.fkind == 1 and rv_kind == "function" and not rv.origin_name
          and type(rk) == "table" and rk.kind == "str"
          and helper_mod and helper_mod.is_helper_name and helper_mod.is_helper_name(rk.value) then
        local copy = shallow_copy(rv)
        copy.origin_name = rk.value
        if concat_nodes[rv] then concat_nodes[copy] = true end
        rv = copy
      end
      if (rk ~= nil and concat_nodes[rk]) or (rv ~= nil and concat_nodes[rv]) then
        has_concat = true
      end
      if fields then
        fields[i] = { fkind = f.fkind, key = rk, value = rv }
      elseif rk ~= fk or rv ~= fv then
        fields = {}
        for j = 1, i - 1 do
          local pf = src[j]
          fields[j] = { fkind = pf.fkind, key = pf.key, value = pf.value }
        end
        fields[i] = { fkind = f.fkind, key = rk, value = rv }
      end
    end
    if not fields then
      if marked then needs_resolve[node] = true end
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "table", fields = fields, line = node.line,
      _comments = node._comments, _workspace_comments = node._workspace_comments }
    if marked then needs_resolve[out] = true end
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "index" then
    local obj = resolve_expr(node.obj, defs, stack, scope)
    local key = resolve_expr(node.key, defs, stack, scope)
    local field = table_field_node(obj, key)
    if field ~= nil then
      if concat_nodes[field] then mark_current_proto() end
      return field
    end
    local has_concat = (obj ~= nil and concat_nodes[obj]) or (key ~= nil and concat_nodes[key])
    if obj == node.obj and key == node.key then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "index", line = node.line, obj = obj, key = key }
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "call" then
    local mod = module_name(node)
    if mod then
      if mod == "scratch" then return node end
      return load_module(mod, node, stack)
    end
    local fn = resolve_expr(node.fn, defs, stack, scope)
    local has_concat = is_table_concat_fn(fn) or (fn ~= nil and concat_nodes[fn])
    if has_concat then deps.has_table_concat = true end
    local args = resolve_expr_list(node.args, defs, stack, scope)
    if not has_concat then
      for i = 1, #args do
        if concat_nodes[args[i]] then has_concat = true; break end
      end
    end
    if is_node(fn) and fn.kind == "name" and fn.name == "print" and not (scope and scope["print"]) then
      fail(node, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
    end
    if fn == node.fn and node.args ~= nil and args == node.args then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "call", fn = fn, args = args, line = node.line }
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "methodcall" then
    local obj = resolve_expr(node.obj, defs, stack, scope)
    local args = resolve_expr_list(node.args, defs, stack, scope)
    local has_concat = obj ~= nil and concat_nodes[obj]
    if not has_concat then
      for i = 1, #args do
        if concat_nodes[args[i]] then has_concat = true; break end
      end
    end
    if obj == node.obj and node.args ~= nil and args == node.args then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = {
      kind = "methodcall", line = node.line,
      obj = obj, name = node.name, args = args,
    }
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "binop" then
    local a = resolve_expr(node.a, defs, stack, scope)
    local b = resolve_expr(node.b, defs, stack, scope)
    local has_concat = (a ~= nil and concat_nodes[a]) or (b ~= nil and concat_nodes[b])
    if a == node.a and b == node.b then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "binop", op = node.op, line = node.line, a = a, b = b }
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "unop" then
    local a = resolve_expr(node.a, defs, stack, scope)
    local has_concat = a ~= nil and concat_nodes[a]
    if a == node.a then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "unop", op = node.op, line = node.line, a = a }
    if has_concat then mark_concat_node(out) end
    return out
  end
  if k == "paren" then
    local inner = resolve_expr(node.e, defs, stack, scope)
    if is_node(inner) and (inner.kind == "table" or inner.kind == "function") then
      return inner
    end
    local has_concat = inner ~= nil and concat_nodes[inner]
    if inner == node.e then
      if has_concat then mark_concat_node(node) end
      return node
    end
    local out = { kind = "paren", e = inner, line = node.line }
    if has_concat then mark_concat_node(out) end
    return out
  end
  return node
end

resolve_top_file = function(ast, stack)
  local const = deps.project.const
  local defs = {}
  local env = {}
  local workspace_comments = {}
  local function add_workspace(list)
    if not list then return end
    for _, comment in ipairs(list) do
      workspace_comments[#workspace_comments + 1] = comment
    end
  end
  local function with_comments(node, comments)
    if not comments or #comments == 0 or not is_node(node) then return node end
    local out = shallow_copy(node)
    local merged = {}
    for _, comment in ipairs(comments) do merged[#merged + 1] = comment end
    for _, comment in ipairs(out._comments or {}) do merged[#merged + 1] = comment end
    out._comments = merged
    return out
  end
  add_workspace(ast._workspace_comments)
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "local" then
      local function_comments = false
      for i, name in ipairs(stmt.names or {}) do
        local rhs = (stmt.rhs or {})[i]
        if is_node(rhs) and rhs.kind == "function" then
          rhs = with_comments(rhs, stmt._comments)
          function_comments = true
        end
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
      if not function_comments then add_workspace(stmt._comments) end
    elseif stmt.kind == "localfunc" then
      local name = stmt.names and stmt.names[1]
      if name then
        defs[name] = { kind = "function", proto = stmt.proto, line = stmt.line,
          _comments = stmt._comments }
      end
    elseif stmt.kind == "assign" then
      local lhs = (stmt.lhs or {})[1]
      local rhs = (stmt.rhs or {})[1]
      if lhs and lhs.kind == "name" and rhs then
        if is_node(rhs) and rhs.kind == "function" then
          rhs = with_comments(rhs, stmt._comments)
        else
          add_workspace(stmt._comments)
        end
        local ok, val = pcall(const, rhs, env)
        if ok and (type(val) == "number" or type(val) == "string" or type(val) == "boolean") then
          defs[lhs.name] = literal_node(val, stmt.line)
          env[lhs.name] = val
        else
          defs[lhs.name] = rhs
          if ok then env[lhs.name] = val end
        end
      else
        add_workspace(stmt._comments)
      end
    else
      add_workspace(stmt._comments)
    end
  end
  local ret = nil
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "return" then ret = (stmt.rhs or {})[1] end
  end
  if not ret then return nil, env end
  local resolved = resolve_expr(ret, defs, stack, {})
  if is_node(resolved) and #workspace_comments > 0 then
    resolved = shallow_copy(resolved)
    local merged = {}
    for _, comment in ipairs(resolved._workspace_comments or {}) do merged[#merged + 1] = comment end
    for _, comment in ipairs(workspace_comments) do merged[#merged + 1] = comment end
    resolved._workspace_comments = merged
  end
  return resolved, env
end

-- Large generated data modules are flat scalar lists (`return { 243, ... }`).
-- Parsing them through the C AST exporter builds a node table per element and
-- then walks it twice; reading the literal list directly avoids that work.
local function fast_literal_module(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local src = handle:read("*a")
  handle:close()
  if not src or #src < 4096 then return nil end
  local inner = src:match("^%s*return%s*{(.*)}%s*$")
  if not inner then return nil end
  local items = {}
  local n = 0
  local tok_cache = {}
  local seg_cache = {}
  for seg in inner:gmatch("[^,]+") do
    local tok = seg_cache[seg]
    if tok == nil then
      tok = seg:match("^%s*(.-)%s*$")
      seg_cache[seg] = tok
    end
    if tok ~= "" then
      local v = tok_cache[tok]
      if v ~= nil then
        n = n + 1
        items[n] = v
      else
        local c = tok:byte(1)
        if c == 34 or c == 39 then
          if #tok < 2 or tok:byte(#tok) ~= c then return nil end
          local str = tok:sub(2, -2)
          if str:find("\\", 1, true) or str:find("[\r\n]") then return nil end
          if str:find(c == 34 and '"' or "'", 1, true) then return nil end
          tok_cache[tok] = str
          n = n + 1
          items[n] = str
        elseif c == 45 or (c >= 48 and c <= 57) then
          if c == 45 and tok:byte(2) == 45 then return nil end
          if tok:find("[xXpP]") then return nil end
          local num
          if c == 45 then
            num = tonumber(tok:sub(2))
            if num == nil then return nil end
            num = -num
          else
            num = tonumber(tok)
            if num == nil then return nil end
          end
          tok_cache[tok] = num
          n = n + 1
          items[n] = num
        elseif tok == "true" then tok_cache[tok] = true; n = n + 1; items[n] = true
        elseif tok == "false" then tok_cache[tok] = false; n = n + 1; items[n] = false
        elseif tok == "nil" then
        else return nil end
      end
    end
  end
  return items
end

load_module = function(name, node, stack)
  if stack[name] then fail(node, "circular require of '" .. name .. "'") end
  local cached = module_cache[name]
  if cached ~= nil then return cached end
  local path = module_file(name)
  local literal = fast_literal_module(path)
  if literal then
    local resolved = { kind = "table", line = 1, _literal_value = literal }
    module_cache[name] = resolved
    return resolved
  end
  local ok, ast = pcall(s2l_parse, path)
  if not ok or type(ast) ~= "table" or ast.body == nil then
    fail(node, "cannot read module '" .. name .. "' (" .. path .. ")")
  end
  if comments_mod then
    local module_comments = comments_mod.extract(path)
    comments_mod.attach(ast, module_comments)
  end
  stack[name] = true
  local resolved = resolve_top_file(ast, stack)
  stack[name] = nil
  if not resolved then fail(node, "module '" .. name .. "' must end with a return value") end
  module_cache[name] = resolved
  return resolved
end

local function combine_modules(kind, tbl, node, stack)
  local fields = {}
  local workspace_comments = {}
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
    if resolved._literal_value ~= nil then core.materialize_literal(resolved) end
    if resolved._workspace_comments then
      for _, comment in ipairs(resolved._workspace_comments) do
        workspace_comments[#workspace_comments + 1] = comment
      end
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
  local out = { kind = "table", fields = fields, line = node.line }
  if #workspace_comments > 0 then out._workspace_comments = workspace_comments end
  return out
end

resolve = function(node, stack)
  if not is_node(node) then return node end
  local k = node.kind
  if k == "table" then
    if not needs_resolve[node] then return node end
    local src = node.fields or {}
    local fields = nil
    for i = 1, #src do
      local f = src[i]
      local fv = f.value
      local rv = fv
      if is_node(fv) then
        local vk = fv.kind
        if vk == "table" or vk == "call" or vk == "paren" then
          rv = resolve(fv, stack)
        end
      end
      if fields then
        fields[i] = { fkind = f.fkind, key = f.key, value = rv }
      elseif rv ~= fv then
        fields = {}
        for j = 1, i - 1 do
          local pf = src[j]
          fields[j] = { fkind = pf.fkind, key = pf.key, value = pf.value }
        end
        fields[i] = { fkind = f.fkind, key = f.key, value = rv }
      end
    end
    if not fields then return node end
    return { kind = "table", fields = fields, line = node.line,
      _comments = node._comments, _workspace_comments = node._workspace_comments }
  end
  local name = module_name(node)
  if name then return load_module(name, node, stack) end
  if k == "call" then
    local fn = node.fn
    if is_node(fn) and fn.kind == "index" and is_node(fn.obj) and fn.obj.kind == "name" and
        fn.obj.name == "scratch" and is_node(fn.key) and
        (fn.key.value == "scripts" or fn.key.value == "merge") then
      local arg = (node.args or {})[1]
      if is_node(arg) and arg.kind == "table" then
        return combine_modules(fn.key.value, arg, node, stack)
      end
    end
    return node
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

M.resolve_top_file = resolve_top_file
M.resolve = resolve
M.shallow_copy = shallow_copy
return M
end
