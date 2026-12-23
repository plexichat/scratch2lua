-- Idiomatic expression forms (math, string, list operations) lowered to
-- Scratch operator blocks.  Implemented by the expression-forms lane.

return function(deps)
local core = deps.core
local M = {}

function M.try_expr(compiler, expr, ctx, parent)
  return nil
end

return M
end
