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
      resolved = shallow_copy(resolved)
      resolved.origin_name = node.name
    end
    return resolved
  end
  if k == "function" then
    return {
      kind = "function", line = node.line,
      proto = resolve_function_proto(node.proto, defs, stack, scope),
      _comments = node._comments,
    }
  end
  if k == "table" then
    local src = node.fields or {}
    local fields = nil
    local helper_mod = deps.idiomatic_helpers
    local marked = false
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
        rv = shallow_copy(rv)
        rv.origin_name = rk.value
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
      return node
    end
    local out = { kind = "table", fields = fields, line = node.line,
      _comments = node._comments, _workspace_comments = node._workspace_comments }
    if marked then needs_resolve[out] = true end
    return out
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

load_module = function(name, node, stack)
  if stack[name] then fail(node, "circular require of '" .. name .. "'") end
  local cached = module_cache[name]
  if cached ~= nil then return cached end
  local path = module_file(name)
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
