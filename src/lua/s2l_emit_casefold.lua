-- Hoists repeated case-folded comparison operands in if/elseif chains into
-- locals so each branch compares the same lowered text once.

local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier
local emit_expr = require("s2l_emit_expr").emit_expr

local M = {}

local COMPARISON_CALL_NAMES = {
  eq = true, not_eq = true, lt = true, gt = true, le = true, ge = true,
}

local function collect_comparison_operands(cond, out)
  if type(cond) ~= 'table' then return end
  local k = cond.k
  if k == 'bin' then
    local op = cond.op
    if op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
      out[#out + 1] = cond.left
      out[#out + 1] = cond.right
    elseif op == 'and' or op == 'or' then
      collect_comparison_operands(cond.left, out)
      collect_comparison_operands(cond.right, out)
    end
  elseif k == 'un' and cond.op == 'not' then
    collect_comparison_operands(cond.value, out)
  elseif k == 'call' then
    if COMPARISON_CALL_NAMES[cond.name] then
      for _, arg in ipairs(cond.args or {}) do out[#out + 1] = arg end
    elseif cond.name == 'and_' or cond.name == 'or_' then
      for _, arg in ipairs(cond.args or {}) do collect_comparison_operands(arg, out) end
    end
  end
end

local function case_fold_operand_text(operand, ctx)
  if type(operand) ~= 'table' then return nil end
  if operand.k == 'var' then return nil end
  if operand.k == 'lit' and type(operand.value) == 'string' then return nil end
  local inner = emit_expr(operand, ctx)
  if emit_util.expr_is_string(operand, ctx) then
    return 'string.lower(' .. inner .. ')'
  end
  return 'string.lower(tostring(' .. inner .. '))'
end

local function case_fold_pure(text)
  if text:find(':', 1, true) then return false end
  for _, name in ipairs({ 'random(', 'timer(', 'current(', 'days_since_2000(',
      'mouse_x(', 'mouse_y(', 'loudness(', 'answer(', 'username(' }) do
    if text:find(name, 1, true) then return false end
  end
  return true
end

local function count_occurrences(text, needle)
  local count, pos = 0, 1
  while true do
    local found = string.find(text, needle, pos, true)
    if not found then return count end
    count = count + 1
    pos = found + #needle
  end
end

function M.hoist(branches, cond_texts, ctx, p)
  local candidate_counts, candidate_order = {}, {}
  for i = 1, #branches do
    local operands = {}
    collect_comparison_operands(branches[i].cond, operands)
    for _, operand in ipairs(operands) do
      local text = case_fold_operand_text(operand, ctx)
      if text and string.find(cond_texts[i], text, 1, true) then
        if candidate_counts[text] == nil then
          candidate_counts[text] = 0
          candidate_order[#candidate_order + 1] = text
        end
        candidate_counts[text] = candidate_counts[text] + 1
      end
    end
  end
  local hoisted = {}
  for _, text in ipairs(candidate_order) do
    local occurrences = 0
    for i = 1, #cond_texts do occurrences = occurrences + count_occurrences(cond_texts[i], text) end
    if candidate_counts[text] >= 2 and occurrences == candidate_counts[text] and
        case_fold_pure(text) then
      local base = text:match('%[([%a_][%w_%.]*)%]') or text:match('([%a_][%w_]*)%[') or
        text:match('%.([%a_][%w_]*)') or text:match('([%a_][%w_]*)')
      if base then base = base:match('([%a_][%w_]*)$') or base end
      local name = sanitize_identifier((base or 'case') .. '_text', 'case_text')
      ctx.used_names = ctx.used_names or {}
      name = unique_identifier(name, ctx.used_names)
      ctx.used_names[name] = true
      hoisted[#hoisted + 1] = { text = text, name = name }
    end
  end
  table.sort(hoisted, function(a, b) return #a.text > #b.text end)
  local lines = {}
  for _, item in ipairs(hoisted) do
    local pattern = item.text:gsub('([^%w_])', '%%%1')
    for i = 1, #cond_texts do
      cond_texts[i] = cond_texts[i]:gsub(pattern, item.name)
    end
    lines[#lines + 1] = p .. 'local ' .. item.name .. ' = ' .. item.text
  end
  return lines
end

return M
