-- Constant folding (O3) for expressions.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local util = require("s2l_util")
local clean_number = util.clean_number
local scratch_round = util.scratch_round
local scratch_string = util.scratch_string
local truthy = util.truthy
local ast = require("s2l_ast")
local bin = ast.bin
local bool = ast.bool
local call = ast.call
local index = ast.index
local len = ast.len
local lit = ast.lit
local method = ast.method
local table_expr = ast.table_expr
local tcall = ast.tcall
local un = ast.un

local M = {}

-- -- constant folding (O3) --------------------------------------------------

local function fold_binary(op, left, right)
  if left.k ~= 'lit' or right.k ~= 'lit' then return nil end
  local a, b = left.value, right.value
  if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
    if type(a) ~= 'number' or type(b) ~= 'number' then return nil end
    if (op == '/' or op == '%') and b == 0 then return nil end
    local value
    if op == '+' then value = a + b
    elseif op == '-' then value = a - b
    elseif op == '*' then value = a * b
    elseif op == '/' then value = a / b
    else
      value = math.fmod(a + 0.0, b + 0.0)
      if value / b < 0 then value = value + b end
    end
    if value ~= value or value == math.huge or value == -math.huge then return nil end
    return lit(clean_number(value))
  end
  if op == '<' or op == '>' or op == '==' then
    if type(a) ~= 'number' or type(b) ~= 'number' then return nil end
    if op == '<' then return lit(a < b) end
    if op == '>' then return lit(a > b) end
    return lit(a == b)
  end
  if op == '..' then
    if (type(a) == 'string' or type(a) == 'number') and
        (type(b) == 'string' or type(b) == 'number') then
      return lit(scratch_string(a) .. scratch_string(b))
    end
    return nil
  end
  if op == 'and' or op == 'or' then
    if type(a) == 'boolean' and type(b) == 'boolean' then
      if op == 'and' then return lit(a and b) end
      return lit(a or b)
    end
  end
  return nil
end

local function to_fixed_10(value)
  if value ~= value then return 0 / 0 end
  if value == math.huge or value == -math.huge then return value end
  if value >= 100000 or value <= -100000 then
    return tonumber(string.format('%.10f', value))
  end
  local scaled = value * 1e10
  local frac = scaled - math.floor(scaled)
  if frac > 0.4999 and frac < 0.5001 then
    return tonumber(string.format('%.10f', value))
  end
  local rounded
  if scaled >= 0 then
    rounded = math.floor(scaled + 0.5)
  else
    rounded = -math.floor(-scaled + 0.5)
  end
  return rounded / 1e10
end

local function fold_mathop(operator, value)
  if type(value) ~= 'number' then return nil end
  local result
  if operator == 'abs' then result = math.abs(value)
  elseif operator == 'floor' then result = math.floor(value)
  elseif operator == 'ceiling' then result = math.ceil(value)
  elseif operator == 'sqrt' then
    if value < 0 then return nil end
    result = math.sqrt(value)
  elseif operator == 'sin' then result = to_fixed_10(math.sin(value * math.pi / 180))
  elseif operator == 'cos' then result = to_fixed_10(math.cos(value * math.pi / 180))
  elseif operator == 'tan' then
    local angle = math.fmod(value, 360)
    if angle == 90 or angle == -270 then result = math.huge
    elseif angle == -90 or angle == 270 then result = -math.huge
    else result = to_fixed_10(math.tan((math.pi * angle) / 180)) end
  elseif operator == 'asin' then
    if value < -1 or value > 1 then return nil end
    result = math.asin(value) * 180 / math.pi
  elseif operator == 'acos' then
    if value < -1 or value > 1 then return nil end
    result = math.acos(value) * 180 / math.pi
  elseif operator == 'atan' then result = math.atan(value) * 180 / math.pi
  elseif operator == 'ln' then
    if value <= 0 then return nil end
    result = math.log(value)
  elseif operator == 'log' then
    if value <= 0 then return nil end
    result = math.log(value) / math.log(10)
  elseif operator == 'e ^' then result = math.exp(value)
  elseif operator == '10 ^' then result = 10 ^ value
  else return nil end
  if result ~= result or result == math.huge or result == -math.huge then return nil end
  return clean_number(result)
end

local function fold_call(name, args)
  if name == 'round' and #args == 1 and args[1].k == 'lit' and type(args[1].value) == 'number' then
    return lit(scratch_round(args[1].value))
  end
  if name == 'length' and #args == 1 and args[1].k == 'lit' and type(args[1].value) == 'string' then
    return lit(#args[1].value)
  end
  if name == 'letter_of' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' then
    local idx, text = args[1].value, args[2].value
    if type(idx) == 'number' and type(text) == 'string' then
      local position = math.floor(idx)
      if position >= 1 and position <= #text then return lit(string.sub(text, position, position)) end
      return lit('')
    end
  end
  if name == 'join' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' then
    local a, b = args[1].value, args[2].value
    if (type(a) == 'string' or type(a) == 'number') and
        (type(b) == 'string' or type(b) == 'number') then
      return lit(scratch_string(a) .. scratch_string(b))
    end
  end
  if name == 'mathop' and #args == 2 and args[1].k == 'lit' and args[2].k == 'lit' and
      type(args[1].value) == 'string' then
    local value = fold_mathop(args[1].value, args[2].value)
    if value ~= nil then return lit(value) end
  end
  if name == 'bool' and #args == 1 and args[1].k == 'lit' then
    return lit(truthy(args[1].value))
  end
  return nil
end

local FOLDABLE = {
  bin = true, un = true, bool = true, call = true, method = true, tcall = true,
  index = true, len = true, table = true,
}

local FOLDABLE_CALLS = {
  round = true, length = true, letter_of = true, join = true, mathop = true, bool = true,
}

local fold_cache = {}
local function fold_expr(expr)
  if type(expr) ~= 'table' then return expr end
  local k = expr.k
  if not FOLDABLE[k] then return expr end
  local cached = fold_cache[expr]
  if cached ~= nil then return cached end
  local result
  if k == 'bin' then
    local left, right = expr.left, expr.right
    local lf, rf = FOLDABLE[left.k], FOLDABLE[right.k]
    if lf == nil and rf == nil then
      if left.k == 'lit' and right.k == 'lit' then
        result = fold_binary(expr.op, left, right) or expr
      else
        result = expr
      end
    else
      if lf ~= nil then left = fold_expr(left) end
      if rf ~= nil then right = fold_expr(right) end
      local folded = fold_binary(expr.op, left, right)
      if folded then result = folded
      elseif left == expr.left and right == expr.right then result = expr
      else result = bin(expr.op, left, right) end
    end
  elseif k == 'un' then
    local value = expr.value
    if FOLDABLE[value.k] then value = fold_expr(value) end
    if expr.op == 'not' and value.k == 'lit' and type(value.value) == 'boolean' then
      result = lit(not value.value)
    elseif value == expr.value then result = expr
    else result = un(expr.op, value) end
  elseif k == 'bool' then
    local value = expr.value
    if FOLDABLE[value.k] then value = fold_expr(value) end
    if value.k == 'lit' then result = lit(truthy(value.value))
    elseif value == expr.value then result = expr
    else result = bool(value) end
  elseif k == 'call' then
    local args = expr.args
    local folded_args
    for i = 1, #args do
      local arg = args[i]
      if FOLDABLE[arg.k] then
        local folded = fold_expr(arg)
        if folded ~= arg then
          if not folded_args then
            folded_args = {}
            for j = 1, i - 1 do folded_args[j] = args[j] end
          end
          folded_args[i] = folded
        elseif folded_args then
          folded_args[i] = arg
        end
      elseif folded_args then
        folded_args[i] = arg
      end
    end
    if folded_args == nil and not FOLDABLE_CALLS[expr.name] then
      result = expr
    else
      local folded = fold_call(expr.name, folded_args or args)
      if folded then result = folded
      elseif not folded_args then result = expr
      else result = call(expr.name, folded_args) end
    end
  elseif k == 'method' or k == 'tcall' then
    local args = expr.args
    local folded_args
    for i = 1, #args do
      local arg = args[i]
      if FOLDABLE[arg.k] then
        local folded = fold_expr(arg)
        if folded ~= arg then
          if not folded_args then
            folded_args = {}
            for j = 1, i - 1 do folded_args[j] = args[j] end
          end
          folded_args[i] = folded
        elseif folded_args then
          folded_args[i] = arg
        end
      elseif folded_args then
        folded_args[i] = arg
      end
    end
    if not folded_args then result = expr
    elseif k == 'method' then result = method(expr.name, folded_args)
    else result = tcall(expr.name, folded_args) end
  elseif k == 'index' then
    local base, idx = expr.base, expr.index
    if FOLDABLE[base.k] then base = fold_expr(base) end
    if FOLDABLE[idx.k] then idx = fold_expr(idx) end
    if base == expr.base and idx == expr.index then result = expr
    else result = index(base, idx) end
  elseif k == 'len' then
    local value = expr.value
    if FOLDABLE[value.k] then value = fold_expr(value) end
    if value.k == 'table' then result = lit(#value.items)
    elseif value.k == 'lit' and type(value.value) == 'string' then result = lit(#value.value)
    elseif value == expr.value then result = expr
    else result = len(value) end
  elseif k == 'table' then
    local items = expr.items
    local folded_items
    for i = 1, #items do
      local item = items[i]
      if FOLDABLE[item.k] then
        local folded = fold_expr(item)
        if folded ~= item then
          if not folded_items then
            folded_items = {}
            for j = 1, i - 1 do folded_items[j] = items[j] end
          end
          folded_items[i] = folded
        elseif folded_items then
          folded_items[i] = item
        end
      elseif folded_items then
        folded_items[i] = item
      end
    end
    if not folded_items then result = expr else result = table_expr(folded_items) end
  end
  fold_cache[expr] = result
  if result ~= expr then fold_cache[result] = result end
  return result
end

M.fold_expr = fold_expr

return M
