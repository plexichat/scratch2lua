-- ---------------------------------------------------------------------------
-- Idiomatic Lua forms emitted by the decompiler
-- ---------------------------------------------------------------------------
--
-- The decompiler emits plain local helper functions and ordinary Lua spellings
-- for Scratch operations instead of scratch.* calls.  This module connects the
-- compiler hooks to the expression and helper lowering tables.

return function(deps)
local core = deps.core
local is_node = core.is_node
local unparen = core.unparen
local Compiler = deps.compiler.Compiler
local expr_forms = deps.idiomatic_expr
local helpers = deps.idiomatic_helpers

local function helper_info(fn_expr, ctx)
  local fn = unparen(fn_expr)
  if not is_node(fn) then return nil end
  if fn.kind == "function" and fn.origin_name then return fn.origin_name, fn end
  if fn.kind == "name" then
    local binding = ctx:lookup(fn.name)
    if binding and binding.kind == "function" and binding.origin_name then
      return binding.origin_name, binding
    end
  end
  return nil
end

function Compiler:idiomatic_expr(expr, ctx, parent)
  if not is_node(expr) then return nil end
  if expr.kind == "call" then
    local name, fn = helper_info(expr.fn, ctx)
    if name then
      local ref = helpers.try_expr(self, name, expr, fn, ctx, parent)
      if ref then return ref end
    end
  elseif expr.kind ~= "methodcall" then
    return nil
  end
  return expr_forms.try_expr(self, expr, ctx, parent)
end

function Compiler:idiomatic_stmt(call, ctx, parent)
  if not is_node(call) or call.kind ~= "call" then return nil end
  local name, fn = helper_info(call.fn, ctx)
  if not name then return nil end
  return helpers.try_stmt(self, name, call, fn, ctx, parent)
end

function Compiler:idiomatic_bool_input(expr, ctx, owner)
  local raw = unparen(expr)
  if not (is_node(raw) and raw.kind == "call") then return nil end
  local name, fn = helper_info(raw.fn, ctx)
  if not name then return nil end
  return helpers.bool_input(self, name, raw, fn, ctx, owner)
end

function Compiler:idiomatic_case_fold_operand(expr, ctx)
  if not expr then return nil end
  local kind = expr.kind
  if kind ~= "call" and kind ~= "name" and kind ~= "paren" then return nil end
  local current = expr
  local changed = false
  local seen = {}
  while true do
    local stripped = expr_forms.strip_case_fold(current)
    if stripped then
      current = stripped
      changed = true
    else
      local raw = unparen(current)
      local binding = ctx and is_node(raw) and raw.kind == "name" and ctx:lookup(raw.name) or nil
      if binding and binding.kind == "casefold" and not seen[binding] then
        seen[binding] = true
        current = binding.expr
        changed = true
      else
        break
      end
    end
  end
  if changed then return current end
  return nil
end

return {}
end
