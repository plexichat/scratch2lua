-- Variable NaN-free classification helpers for the decompiler classifier.

local S = require("s2l_state")
local emit_util = S.emit_util

local M = {}

function M.make_helpers(nan_free_locals, nan_free_globals, finite_locals, finite_globals,
    nonzero_locals, nonzero_globals)
  local function raw_expr_nan_free(expr, target_name)
    if type(expr) ~= 'table' then return true end
    local k = expr.k
    if k == 'var' then
      if expr.owner == 'local' then
        local bucket = nan_free_locals[target_name]
        return bucket ~= nil and bucket[expr.name] == true
      end
      return nan_free_globals[expr.name] == true
    elseif k == 'coalesce' then
      return raw_expr_nan_free(expr.left, target_name) and
        raw_expr_nan_free(expr.right, target_name)
    elseif k == 'listr' then
      return emit_util.list_is_finite(expr.list.owner, expr.list.name)
    elseif k == 'index' then
      if type(expr.base) == 'table' and expr.base.k == 'list' then
        return emit_util.list_is_finite(expr.base.owner, expr.base.name)
      end
      return false
    elseif k == 'call' and expr.name == 'list_item' then
      local args = expr.args or {}
      if #args >= 1 and type(args[1]) == 'table' and args[1].k == 'list' then
        return emit_util.list_is_finite(args[1].owner, args[1].name)
      end
      return false
    end
    return emit_util.expr_is_nan_free(expr, finite_locals[target_name] or {}, finite_globals,
      nonzero_locals[target_name] or {}, nonzero_globals)
  end

  local function entry_is_nan_free(entry, target_name)
    if entry.foreach then
      if entry.count then return true end
      if entry.list_expr then
        return emit_util.list_is_finite(entry.list_expr.owner, entry.list_expr.name)
      end
      return false
    end
    if entry.is_change then
      return emit_util.expr_is_finite(entry.expr, finite_locals[target_name] or {}, finite_globals,
        nonzero_locals[target_name] or {}, nonzero_globals)
    end
    return raw_expr_nan_free(entry.expr, target_name)
  end

  return raw_expr_nan_free, entry_is_nan_free
end

return M
