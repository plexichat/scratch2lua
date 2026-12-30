-- NaN-to-zero guard emission.  Compound operands in leaf statements are
-- evaluated once into a function-scoped temporary and guarded with a plain
-- `if`, which is cheaper than calling the nan_zero helper for every
-- arithmetic operation.  Simple operands use an inline guard expression.

local util = require("s2l_util")
local pad = util.pad
local unique_identifier = util.unique_identifier

local M = {}

local NAN_SIMPLE_ID = '^[A-Za-z_][A-Za-z0-9_]*$'
local NAN_SIMPLE_NUM = '^%-?[0-9][0-9%.eE%+%-]*$'

function M.zero_text(text, ctx)
  local simple = string.match(text, NAN_SIMPLE_ID) or string.match(text, NAN_SIMPLE_NUM)
  local prelude = ctx and ctx.nan_prelude
  if prelude ~= nil and not simple and
      not string.find(text, ':', 1, true) and
      not string.find(text, 'random', 1, true) then
    local slot = (ctx.nan_slot or 0) + 1
    ctx.nan_slot = slot
    local names = ctx.nan_temp_names
    if names == nil then
      names = {}
      ctx.nan_temp_names = names
    end
    local name = names[slot]
    if name == nil then
      local used = ctx.used_names
      if used == nil then
        used = {}
        ctx.used_names = used
      end
      name = unique_identifier('_nz' .. slot, used)
      names[slot] = name
    end
    prelude[#prelude + 1] = name .. ' = ' .. text
    prelude[#prelude + 1] = 'if ' .. name .. ' ~= ' .. name .. ' then ' .. name .. ' = 0 end'
    return name
  end
  if simple then
    if string.match(text, NAN_SIMPLE_NUM) then return text end
    return '(' .. text .. ' ~= ' .. text .. ' and 0 or ' .. text .. ')'
  end
  return 'nan_zero(' .. text .. ')'
end

local NAN_PRELUDE_KINDS = {
  setvar = true, changevar = true, assign = true, call = true, method = true,
  tcall = true,
}

local NAN_PRELUDE_SKIP = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true, stop_all = true, stop_this_script = true,
}

function M.stmt(statement, depth, ctx, emit_impl)
  if not NAN_PRELUDE_KINDS[statement.k] or NAN_PRELUDE_SKIP[statement.name] then
    local saved = ctx.nan_prelude
    ctx.nan_prelude = nil
    local lines = emit_impl(statement, depth, ctx)
    ctx.nan_prelude = saved
    return lines
  end
  local saved_prelude, saved_slot = ctx.nan_prelude, ctx.nan_slot
  local prelude = {}
  ctx.nan_prelude = prelude
  ctx.nan_slot = 0
  local lines = emit_impl(statement, depth, ctx)
  ctx.nan_prelude = saved_prelude
  ctx.nan_slot = saved_slot
  if #prelude == 0 then return lines end
  local p = pad(depth)
  local out = {}
  for i = 1, #prelude do out[#out + 1] = p .. prelude[i] end
  for i = 1, #lines do out[#out + 1] = lines[i] end
  return out
end

return M
