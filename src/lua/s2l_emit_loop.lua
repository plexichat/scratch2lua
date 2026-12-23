-- Scratch loop count limit emission for repeat and for-each blocks.

local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local scratch_round = util.scratch_round
local types = require("s2l_types")
local static_type = types.static_type
local emit_expr_mod = require("s2l_emit_expr")
local emit_expr = emit_expr_mod.emit_expr
local num_operand_text = emit_expr_mod.num_operand_text
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr

local M = {}

function M.repeat_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      if expr.value == math.floor(expr.value) then return tostring(math.floor(expr.value)) end
      return tostring(scratch_round(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr) then
    return emit_expr(expr, ctx)
  end
  return 'math.floor(' .. num_operand_text(expr, ctx, 0) .. ' + 0.5)'
end

-- scratch-vm's control_for_each counts index = 0, 1, ... while index <
-- Number(VALUE), so a fractional count runs ceil(VALUE) iterations.
function M.foreach_limit(expr, ctx)
  if ctx.opt >= 1 then expr = fold_expr(expr) end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) ~= 'boolean' then
    if type(expr.value) == 'number' then
      return tostring(math.ceil(expr.value))
    end
  end
  if emit_util.expr_is_integer(expr) then
    return emit_expr(expr, ctx)
  end
  if static_type(expr) == 'number' then
    return 'math.ceil(' .. emit_expr(expr, ctx) .. ')'
  end
  return 'math.ceil(to_number(' .. emit_expr(expr, ctx) .. '))'
end

return M
