-- String-builder loops rewritten by the decompiler collect pieces in a local
-- `_sb` table and sync the built string with `set_var(name, table.concat(sb))`.
-- Recognize those builder locals and put the string back into the variable at
-- every append (the original Scratch program), keeping the loop shape and cost.
-- Any other empty-separator `table.concat` is lowered to a hidden accumulator
-- loop at the statement that reads it.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local is_node = core.is_node
local unparen = core.unparen

local M = {}
local FALLBACK = {}

local function copy(node)
  local out = {}
  for key, value in pairs(node) do out[key] = value end
  return out
end

local function builder_fail()
  error(FALLBACK, 0)
end

local function index_key_str(node)
  local key = unparen(node.key)
  if is_node(key) and key.kind == "str" then return key.value end
  return nil
end

local function normalize_base(name)
  if name == "self" or name == "stage" then return name end
  return nil
end

local function table_concat_call(expr)
  local node = unparen(expr)
  if not (is_node(node) and node.kind == "call") then return nil end
  local fn = unparen(node.fn)
  if not (is_node(fn) and fn.kind == "index") then return nil end
  local obj = unparen(fn.obj)
  local key = unparen(fn.key)
  if not (is_node(obj) and obj.kind == "name" and obj.name == "table") then return nil end
  if not (is_node(key) and key.kind == "str" and key.value == "concat") then return nil end
  local args = node.args or {}
  if #args == 0 then return nil end
  if #args == 1 then return node end
  if #args == 2 then
    local sep = unparen(args[2])
    if is_node(sep) and sep.kind == "str" and sep.value == "" then return node end
  end
  return nil
end

local function concat_arg_name(expr)
  local call = table_concat_call(expr)
  if not call then return nil end
  local arg = unparen((call.args or {})[1])
  if is_node(arg) and arg.kind == "name" then return arg.name end
  return nil
end

local function join_cast_inner(expr)
  local node = unparen(expr)
  if not (is_node(node) and node.kind == "call") then return nil end
  local fn = unparen(node.fn)
  local is_join = false
  if is_node(fn) then
    if fn.kind == "name" and fn.name == "join" then
      is_join = true
    elseif fn.kind == "function" and fn.origin_name == "join" then
      is_join = true
    elseif fn.kind == "index" then
      local obj = unparen(fn.obj)
      local key = unparen(fn.key)
      if is_node(obj) and obj.kind == "name" and obj.name == "scratch"
          and is_node(key) and key.kind == "str" and key.value == "join" then
        is_join = true
      end
    end
  end
  if not is_join then return nil end
  local args = node.args or {}
  if #args ~= 2 then return nil end
  local a = unparen(args[1])
  local b = unparen(args[2])
  if is_node(a) and a.kind == "str" and a.value == "" then return b end
  if is_node(b) and b.kind == "str" and b.value == "" then return a end
  return nil
end

local function unwrap_join_cast(expr)
  local inner = join_cast_inner(expr)
  if inner ~= nil then return inner end
  return expr
end

local function var_path_info(expr, aliases)
  local node = unparen(expr)
  if not (is_node(node) and node.kind == "index") then return nil end
  local name = index_key_str(node)
  if not name then return nil end
  local obj = unparen(node.obj)
  if is_node(obj) and obj.kind == "name" then
    local base = normalize_base(obj.name) or (aliases and aliases[obj.name])
    if base then return base, name end
    return nil
  end
  if is_node(obj) and obj.kind == "index" then
    local field = index_key_str(obj)
    if field == "vars" or field == "vars_raw" then
      local inner = unparen(obj.obj)
      if is_node(inner) and inner.kind == "name" then
        local base = normalize_base(inner.name) or (aliases and aliases[inner.name])
        if base then return base, name end
      end
    end
  end
  return nil
end

local function make_var_path(base, variable, line)
  return {
    kind = "index", line = line,
    obj = {
      kind = "index", line = line,
      obj = { kind = "name", name = base, line = line },
      key = { kind = "str", value = "vars", line = line },
    },
    key = { kind = "str", value = variable, line = line },
  }
end

local function append_target_name(target)
  target = unparen(target)
  if not (is_node(target) and target.kind == "index") then return nil end
  local obj = unparen(target.obj)
  if not (is_node(obj) and obj.kind == "name") then return nil end
  local key = unparen(target.key)
  if not (is_node(key) and key.kind == "binop" and key.op == "+") then return nil end
  local a = unparen(key.a)
  local b = unparen(key.b)
  if not (is_node(a) and a.kind == "unop" and a.op == "#") then return nil end
  local inner = unparen(a.a)
  if not (is_node(inner) and inner.kind == "name" and inner.name == obj.name) then return nil end
  if not (is_node(b) and b.kind == "int" and b.value == 1) then return nil end
  return obj.name
end

local function collect_aliases(body)
  local aliases = {}
  local visit
  local function scan_local(stmt)
    local names = stmt.names or {}
    local rhs = stmt.rhs or {}
    for i, name in ipairs(names) do
      local expr = unparen(rhs[i])
      if is_node(expr) and expr.kind == "index" then
        local field = index_key_str(expr)
        if field == "vars" or field == "vars_raw" then
          local obj = unparen(expr.obj)
          if is_node(obj) and obj.kind == "name" then
            local base = normalize_base(obj.name) or aliases[obj.name]
            if base then aliases[name] = base end
          end
        end
      elseif is_node(expr) and expr.kind == "name" and aliases[expr.name] then
        aliases[name] = aliases[expr.name]
      end
    end
  end
  visit = function(stmts)
    for _, stmt in ipairs(stmts or {}) do
      if is_node(stmt) then
        if stmt.kind == "local" then
          scan_local(stmt)
        elseif stmt.kind == "do" then
          visit(stmt.body)
        elseif stmt.kind == "if" then
          for _, block in ipairs(stmt.blocks or {}) do visit(block) end
          visit(stmt.elsebody)
        elseif stmt.kind == "while" or stmt.kind == "repeat" or stmt.kind == "numfor"
            or stmt.kind == "genfor" then
          visit(stmt.body)
        end
      end
    end
  end
  visit(body)
  return aliases
end

local function analyze_builders(body, aliases)
  local local_tables = {}
  local appends = {}
  local sync = {}
  local invalid = {}

  local function record_sync(local_name, base, variable)
    if type(local_name) ~= "string" or not base or type(variable) ~= "string" then return end
    if not local_name:match("^_sb%d*$") then return end
    local current = sync[local_name]
    if current then
      if current.base ~= base or current.var ~= variable then invalid[local_name] = true end
    else
      sync[local_name] = { base = base, var = variable }
    end
  end

  local function scan_sync_expr(e)
    e = unparen(e)
    if not is_node(e) then return end
    if e.kind == "methodcall" and (e.name == "set_var" or e.name == "set") then
      local obj = unparen(e.obj)
      local base = is_node(obj) and obj.kind == "name" and normalize_base(obj.name) or nil
      local args = e.args or {}
      local arg1 = unparen(args[1])
      local variable = is_node(arg1) and arg1.kind == "str" and arg1.value or nil
      local local_name = concat_arg_name(args[2])
      if base and variable and local_name then record_sync(local_name, base, variable) end
    elseif e.kind == "call" then
      local fn = unparen(e.fn)
      local args = e.args or {}
      if is_node(fn) and fn.kind == "index" then
        local obj = unparen(fn.obj)
        local key = unparen(fn.key)
        if is_node(obj) and obj.kind == "name" and obj.name == "scratch"
            and is_node(key) and key.kind == "str"
            and (key.value == "set" or key.value == "set_var") then
          local arg1 = unparen(args[1])
          local variable = is_node(arg1) and arg1.kind == "str" and arg1.value or nil
          local local_name = concat_arg_name(args[2])
          local scope = unparen(args[3])
          local base = "self"
          if is_node(scope) and scope.kind == "str" and scope.value == "global" then
            base = "stage"
          end
          if variable and local_name then record_sync(local_name, base, variable) end
        end
      end
    end
  end

  local visit
  local function scan_rhs_list(rhs)
    for _, expr in ipairs(rhs or {}) do
      local node = unparen(expr)
      if is_node(node) and node.kind == "call" then scan_sync_expr(node) end
    end
  end

  visit = function(stmts)
    for _, stmt in ipairs(stmts or {}) do
      if is_node(stmt) then
        local kind = stmt.kind
        if kind == "local" then
          local names = stmt.names or {}
          local rhs = stmt.rhs or {}
          for i, name in ipairs(names) do
            local value = unparen(rhs[i])
            if is_node(value) and value.kind == "table" then local_tables[name] = true end
          end
          scan_rhs_list(rhs)
        elseif kind == "assign" then
          local lhs = stmt.lhs or {}
          if #lhs == 1 then
            local local_name = append_target_name(lhs[1])
            if local_name then appends[local_name] = true end
          end
          scan_rhs_list(stmt.rhs)
        elseif kind == "expr" then
          scan_sync_expr(stmt.e)
        elseif kind == "do" then
          visit(stmt.body)
        elseif kind == "if" then
          for _, block in ipairs(stmt.blocks or {}) do visit(block) end
          visit(stmt.elsebody)
        elseif kind == "while" or kind == "repeat" or kind == "numfor"
            or kind == "genfor" then
          visit(stmt.body)
        end
      end
    end
  end
  visit(body)

  local mappings = {}
  for name, target in pairs(sync) do
    if not invalid[name] and local_tables[name] and appends[name] then
      mappings[name] = target
    end
  end
  return mappings, aliases
end

local has_concat
local function has_concat_block(stmts)
  for _, stmt in ipairs(stmts or {}) do
    if has_concat(stmt) then return true end
  end
  return false
end

local function has_concat_proto(proto)
  if not proto then return false end
  return has_concat_block(proto.body)
end

has_concat = function(node)
  if not is_node(node) then return false end
  local kind = node.kind
  if kind == "int" or kind == "num" or kind == "str" or kind == "name"
      or kind == "true" or kind == "false" or kind == "nil" then
    return false
  end
  if kind == "call" then
    local fn = node.fn
    if is_node(fn) then
      local f = fn
      while f.kind == "paren" do
        f = f.e
        if not is_node(f) then break end
      end
      if is_node(f) and f.kind == "index" then
        local key = f.key
        if is_node(key) then
          local k = key
          while k.kind == "paren" do
            k = k.e
            if not is_node(k) then break end
          end
          if is_node(k) and k.kind == "str" and k.value == "concat" then
            local obj = f.obj
            if is_node(obj) then
              local o = obj
              while o.kind == "paren" do
                o = o.e
                if not is_node(o) then break end
              end
              if is_node(o) and o.kind == "name" and o.name == "table" then
                if table_concat_call(node) then return true end
              end
            end
          end
        end
      end
    end
    if has_concat(fn) then return true end
    for _, arg in ipairs(node.args or {}) do
      if has_concat(arg) then return true end
    end
    return false
  elseif kind == "paren" then
    return has_concat(node.e)
  elseif kind == "methodcall" then
    if has_concat(node.obj) then return true end
    for _, arg in ipairs(node.args or {}) do
      if has_concat(arg) then return true end
    end
    return false
  elseif kind == "index" then
    return has_concat(node.obj) or has_concat(node.key)
  elseif kind == "binop" then
    return has_concat(node.a) or has_concat(node.b)
  elseif kind == "unop" then
    return has_concat(node.a)
  elseif kind == "table" then
    for _, field in ipairs(node.fields or {}) do
      if field.key and has_concat(field.key) then return true end
      if has_concat(field.value) then return true end
    end
    return false
  elseif kind == "function" then
    return has_concat_proto(node.proto)
  elseif kind == "local" or kind == "assign" or kind == "return" then
    for _, e in ipairs(node.rhs or {}) do
      if has_concat(e) then return true end
    end
    if kind == "assign" then
      for _, e in ipairs(node.lhs or {}) do
        if has_concat(e) then return true end
      end
    end
    return false
  elseif kind == "expr" then
    return has_concat(node.e)
  elseif kind == "do" then
    return has_concat_block(node.body)
  elseif kind == "while" then
    return has_concat(node.e) or has_concat_block(node.body)
  elseif kind == "repeat" then
    return has_concat_block(node.body) or has_concat(node.e)
  elseif kind == "numfor" then
    if has_concat(node.start) or has_concat(node.limit) then return true end
    if node.step and has_concat(node.step) then return true end
    return has_concat_block(node.body)
  elseif kind == "genfor" then
    for _, e in ipairs(node.exprs or {}) do
      if has_concat(e) then return true end
    end
    return has_concat_block(node.body)
  elseif kind == "if" then
    for _, c in ipairs(node.conds or {}) do
      if has_concat(c) then return true end
    end
    for _, b in ipairs(node.blocks or {}) do
      if has_concat_block(b) then return true end
    end
    return has_concat_block(node.elsebody)
  elseif kind == "localfunc" then
    return has_concat_proto(node.proto)
  end
  return false
end

local function valid_builder_init(table_expr, mapping, aliases)
  local fields = table_expr.fields or {}
  if #fields == 0 then return true end
  if #fields ~= 1 then return false end
  local field = fields[1]
  if field.fkind ~= 0 then return false end
  local function matches(expr)
    local base, variable = var_path_info(expr, aliases)
    return base == mapping.base and variable == mapping.var
  end
  local value = unparen(field.value)
  if matches(value) then return true end
  local inner = join_cast_inner(value)
  if inner and matches(inner) then return true end
  return false
end

function M.rewrite_project(project)
  if not deps.has_table_concat then return end
  local counter = 0
  local current_map = {}
  local current_aliases = {}
  local rewrite_expr, rewrite_block, rewrite_proto

  local function next_names()
    counter = counter + 1
    return "__s2l_concat$" .. counter, "__s2l_concat_i$" .. counter
  end

  local function make_concat_pre(list_expr, line)
    local temp, index = next_names()
    local pre = {
      {
        kind = "local", names = { temp },
        rhs = { { kind = "str", value = "", line = line } },
        line = line,
      },
      {
        kind = "numfor", var = index,
        start = { kind = "int", value = 1, line = line },
        limit = { kind = "unop", op = "#", a = list_expr, line = line },
        step = { kind = "int", value = 1, line = line },
        body = {
          {
            kind = "assign",
            lhs = { { kind = "name", name = temp, line = line } },
            rhs = {
              {
                kind = "binop", op = "..",
                a = { kind = "name", name = temp, line = line },
                b = {
                  kind = "index", obj = list_expr,
                  key = { kind = "name", name = index, line = line }, line = line,
                },
                line = line,
              },
            },
            line = line,
          },
        },
        line = line,
      },
    }
    return temp, pre
  end

  rewrite_expr = function(expr, pre)
    if not is_node(expr) then return expr end
    local concat = table_concat_call(expr)
    if concat then
      local line = expr.line or 0
      local local_name = concat_arg_name(concat)
      local mapping = local_name and current_map[local_name]
      if mapping then
        return make_var_path(mapping.base, mapping.var, line)
      end
      local inner_pre = {}
      local list_expr = rewrite_expr(concat.args[1], inner_pre)
      for _, stmt in ipairs(inner_pre) do pre[#pre + 1] = stmt end
      local temp, statements = make_concat_pre(list_expr, line)
      for _, stmt in ipairs(statements) do pre[#pre + 1] = stmt end
      return { kind = "name", name = temp, line = line }
    end
    local kind = expr.kind
    if kind == "name" then
      if current_map[expr.name] then builder_fail() end
      return expr
    elseif kind == "call" then
      local out = copy(expr)
      out.fn = rewrite_expr(expr.fn, pre)
      out.args = {}
      for index, arg in ipairs(expr.args or {}) do
        out.args[index] = rewrite_expr(arg, pre)
      end
      return out
    elseif kind == "methodcall" then
      local out = copy(expr)
      out.obj = rewrite_expr(expr.obj, pre)
      out.args = {}
      for index, arg in ipairs(expr.args or {}) do
        out.args[index] = rewrite_expr(arg, pre)
      end
      return out
    elseif kind == "index" then
      local out = copy(expr)
      out.obj = rewrite_expr(expr.obj, pre)
      out.key = rewrite_expr(expr.key, pre)
      return out
    elseif kind == "binop" then
      local out = copy(expr)
      out.a = rewrite_expr(expr.a, pre)
      out.b = rewrite_expr(expr.b, pre)
      return out
    elseif kind == "unop" or kind == "paren" then
      local out = copy(expr)
      if kind == "unop" then out.a = rewrite_expr(expr.a, pre)
      else out.e = rewrite_expr(expr.e, pre) end
      return out
    elseif kind == "table" then
      local out = copy(expr)
      out.fields = {}
      for index, field in ipairs(expr.fields or {}) do
        local item = copy(field)
        if item.key then item.key = rewrite_expr(item.key, pre) end
        item.value = rewrite_expr(item.value, pre)
        out.fields[index] = item
      end
      return out
    elseif kind == "function" then
      local out = copy(expr)
      out.proto = rewrite_proto(expr.proto)
      return out
    end
    return expr
  end

  rewrite_proto = function(proto)
    if not proto then return proto end
    local body = proto.body
    if not body then
      local out = copy(proto)
      out.body = {}
      return out
    end
    local marked = deps.proto_has_concat
    if marked and not marked[proto] then return proto end
    if not has_concat_block(body) then return proto end
    local saved_map = current_map
    local saved_aliases = current_aliases
    local aliases = collect_aliases(body)
    local mappings = analyze_builders(body, aliases)
    local function attempt(map)
      current_map = map
      current_aliases = aliases
      local ok, result = pcall(rewrite_block, body)
      if ok then
        local out = copy(proto)
        out.body = result
        return out
      end
      if result == FALLBACK then return nil end
      error(result, 0)
    end
    local result = nil
    if next(mappings) ~= nil then result = attempt(mappings) end
    if not result then result = attempt({}) end
    current_map = saved_map
    current_aliases = saved_aliases
    return result
  end

  local function with_pre(pre, stmt)
    local out = {}
    for _, item in ipairs(pre) do out[#out + 1] = item end
    if stmt then out[#out + 1] = stmt end
    return out
  end

  local function rewrite_condition(expr)
    local pre = {}
    local rewritten = rewrite_expr(expr, pre)
    return pre, rewritten
  end

  local rewrite_stmt

  local function rewrite_if_chain(stmt, conds, blocks, elsebody, index)
    local line = stmt.line or 0
    local pre, cond = rewrite_condition(conds[index])
    local body = rewrite_block(blocks[index] or {})
    local rest
    if index < #conds then
      rest = rewrite_if_chain(stmt, conds, blocks, elsebody, index + 1)
    else
      rest = rewrite_block(elsebody or {})
    end
    local node = {
      kind = "if", conds = { cond }, blocks = { body }, elsebody = rest, line = line,
      _comments = index == 1 and stmt._comments or nil,
    }
    return with_pre(pre, node)
  end

  local function sync_statement(e, base, variable, local_name)
    local mapping = current_map[local_name]
    if not mapping then return false end
    if base == mapping.base and variable == mapping.var then return true end
    builder_fail()
  end

  rewrite_stmt = function(stmt)
    if not is_node(stmt) then return { stmt } end
    local kind = stmt.kind
    local line = stmt.line or 0
    if kind == "local" then
      local names = stmt.names or {}
      local mapped = 0
      for _, name in ipairs(names) do
        if current_map[name] then mapped = mapped + 1 end
      end
      if mapped > 0 then
        if #names ~= 1 or mapped ~= 1 then builder_fail() end
        local mapping = current_map[names[1]]
        local value = unparen((stmt.rhs or {})[1])
        if not (is_node(value) and value.kind == "table")
            or not valid_builder_init(value, mapping, current_aliases) then
          builder_fail()
        end
        if #(value.fields or {}) == 0 then
          return {
            {
              kind = "assign",
              lhs = { make_var_path(mapping.base, mapping.var, line) },
              rhs = { { kind = "str", value = "", line = line } },
              line = line,
            },
          }
        end
        return {}
      end
    elseif kind == "assign" then
      local lhs = stmt.lhs or {}
      local rhs = stmt.rhs or {}
      if #lhs == 1 then
        local target = unparen(lhs[1])
        if is_node(target) and target.kind == "name" and current_map[target.name] then
          local mapping = current_map[target.name]
          local value = unparen(rhs[1])
          if not (is_node(value) and value.kind == "table") then builder_fail() end
          if #(value.fields or {}) == 0 then
            return {
              {
                kind = "assign",
                lhs = { make_var_path(mapping.base, mapping.var, line) },
                rhs = { { kind = "str", value = "", line = line } },
                line = line,
              },
            }
          end
          if valid_builder_init(value, mapping, current_aliases) then return {} end
          builder_fail()
        end
        local append_local = append_target_name(target)
        if append_local and current_map[append_local] then
          local mapping = current_map[append_local]
          local pre = {}
          local value = unwrap_join_cast(rewrite_expr(rhs[1], pre))
          local var_ref = make_var_path(mapping.base, mapping.var, line)
          local join_expr = {
            kind = "binop", op = "..", a = var_ref, b = value, line = line,
          }
          local new_stmt = {
            kind = "assign",
            lhs = { make_var_path(mapping.base, mapping.var, line) },
            rhs = { join_expr },
            line = line,
          }
          pre[#pre + 1] = new_stmt
          return pre
        end
        local local_name = concat_arg_name(rhs[1])
        if local_name and current_map[local_name] then
          local mapping = current_map[local_name]
          local base, variable = var_path_info(target, current_aliases)
          if base == mapping.base and variable == mapping.var then return {} end
        end
      end
    elseif kind == "expr" then
      local e = unparen(stmt.e)
      if is_node(e) and e.kind == "methodcall"
          and (e.name == "set_var" or e.name == "set") then
        local obj = unparen(e.obj)
        local base = is_node(obj) and obj.kind == "name" and normalize_base(obj.name) or nil
        local args = e.args or {}
        local arg1 = unparen(args[1])
        local variable = is_node(arg1) and arg1.kind == "str" and arg1.value or nil
        local local_name = concat_arg_name(args[2])
        if base and variable and local_name
            and sync_statement(e, base, variable, local_name) then
          return {}
        end
      elseif is_node(e) and e.kind == "call" then
        local fn = unparen(e.fn)
        local args = e.args or {}
        if is_node(fn) and fn.kind == "index" then
          local obj = unparen(fn.obj)
          local key = unparen(fn.key)
          if is_node(obj) and obj.kind == "name" and obj.name == "scratch"
              and is_node(key) and key.kind == "str"
              and (key.value == "set" or key.value == "set_var") then
            local arg1 = unparen(args[1])
            local variable = is_node(arg1) and arg1.kind == "str" and arg1.value or nil
            local local_name = concat_arg_name(args[2])
            local scope = unparen(args[3])
            local base = "self"
            if is_node(scope) and scope.kind == "str" and scope.value == "global" then
              base = "stage"
            end
            if variable and local_name
                and sync_statement(e, base, variable, local_name) then
              return {}
            end
          end
        end
      end
    end
    local pre = {}
    if kind == "expr" then
      local out = copy(stmt)
      out.e = rewrite_expr(stmt.e, pre)
      return with_pre(pre, out)
    elseif kind == "assign" then
      local out = copy(stmt)
      out.lhs = {}
      for index, target in ipairs(stmt.lhs or {}) do
        out.lhs[index] = rewrite_expr(target, pre)
      end
      out.rhs = {}
      for index, value in ipairs(stmt.rhs or {}) do
        out.rhs[index] = rewrite_expr(value, pre)
      end
      return with_pre(pre, out)
    elseif kind == "local" then
      local out = copy(stmt)
      out.rhs = {}
      for index, value in ipairs(stmt.rhs or {}) do
        out.rhs[index] = rewrite_expr(value, pre)
      end
      return with_pre(pre, out)
    elseif kind == "localfunc" then
      local out = copy(stmt)
      out.proto = rewrite_proto(stmt.proto)
      return { out }
    elseif kind == "return" then
      local out = copy(stmt)
      out.rhs = {}
      for index, value in ipairs(stmt.rhs or {}) do
        out.rhs[index] = rewrite_expr(value, pre)
      end
      return with_pre(pre, out)
    elseif kind == "do" then
      local out = copy(stmt)
      out.body = rewrite_block(stmt.body or {})
      return { out }
    elseif kind == "if" then
      local conds = stmt.conds or {}
      if #conds == 0 then return { stmt } end
      return rewrite_if_chain(stmt, conds, stmt.blocks or {}, stmt.elsebody or {}, 1)
    elseif kind == "while" then
      local pre_cond, cond = rewrite_condition(stmt.e)
      local body = rewrite_block(stmt.body or {})
      if #pre_cond == 0 then
        local out = copy(stmt)
        out.e = cond
        out.body = body
        return { out }
      end
      local stop = {
        kind = "if",
        conds = { { kind = "unop", op = "not", a = cond, line = line } },
        blocks = { { { kind = "break", line = line } } },
        elsebody = {},
        line = line,
      }
      local new_body = {}
      for _, item in ipairs(pre_cond) do new_body[#new_body + 1] = item end
      new_body[#new_body + 1] = stop
      for _, item in ipairs(body) do new_body[#new_body + 1] = item end
      return {
        { kind = "while", e = { kind = "true", line = line }, body = new_body, line = line },
      }
    elseif kind == "repeat" then
      local body = rewrite_block(stmt.body or {})
      local pre_cond, cond = rewrite_condition(stmt.e)
      for _, item in ipairs(pre_cond) do body[#body + 1] = item end
      local out = copy(stmt)
      out.body = body
      out.e = cond
      return { out }
    elseif kind == "numfor" then
      local out = copy(stmt)
      out.start = rewrite_expr(stmt.start, pre)
      out.limit = rewrite_expr(stmt.limit, pre)
      if stmt.step then out.step = rewrite_expr(stmt.step, pre) end
      out.body = rewrite_block(stmt.body or {})
      return with_pre(pre, out)
    elseif kind == "genfor" then
      local out = copy(stmt)
      out.exprs = {}
      for index, value in ipairs(stmt.exprs or {}) do
        out.exprs[index] = rewrite_expr(value, pre)
      end
      out.body = rewrite_block(stmt.body or {})
      return with_pre(pre, out)
    end
    return { stmt }
  end

  rewrite_block = function(stmts)
    local out = {}
    for _, stmt in ipairs(stmts or {}) do
      for _, item in ipairs(rewrite_stmt(stmt)) do out[#out + 1] = item end
    end
    return out
  end

  local function rewrite_target(target)
    for _, procedure in ipairs(target.procedures or {}) do
      if procedure.proto then
        procedure.proto = rewrite_proto(procedure.proto)
      end
    end
    for _, script in ipairs(target.scripts or {}) do
      if script.proto then
        script.proto = rewrite_proto(script.proto)
      end
    end
  end

  rewrite_target(project.stage)
  for _, target in ipairs(project.sprites or {}) do rewrite_target(target) end
end

return M
end
