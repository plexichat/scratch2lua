-- String-builder loops rewritten by the decompiler collect pieces in a local
-- table and call `table.concat(pieces)` with the default empty separator.  A
-- Scratch list-contents block joins with spaces, so lower each such call to a
-- hidden accumulator loop at the statement that reads it.

return function(deps)
local core = deps.core
local is_node = core.is_node
local unparen = core.unparen

local M = {}

local function copy(node)
  local out = {}
  for key, value in pairs(node) do out[key] = value end
  return out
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

function M.rewrite_project(project)
  local counter = 0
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
      local inner_pre = {}
      local list_expr = rewrite_expr(concat.args[1], inner_pre)
      for _, stmt in ipairs(inner_pre) do pre[#pre + 1] = stmt end
      local temp, statements = make_concat_pre(list_expr, line)
      for _, stmt in ipairs(statements) do pre[#pre + 1] = stmt end
      return { kind = "name", name = temp, line = line }
    end
    local kind = expr.kind
    if kind == "call" then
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
    local out = copy(proto)
    out.body = rewrite_block(proto.body or {})
    return out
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
    }
    return with_pre(pre, node)
  end

  rewrite_stmt = function(stmt)
    if not is_node(stmt) then return { stmt } end
    local kind = stmt.kind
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
      local line = stmt.line or 0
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
