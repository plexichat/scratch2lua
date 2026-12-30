-- Expression emission, numeric/string operand text, comparisons, mathops,
-- finiteness/nonzero/cast-safety predicates, repeatability, and expression CSE
-- keys.
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local CLASS = S.CLASS
local emit_util = S.emit_util
local list_is_number = S.list_is_number
local list_is_numeric = S.list_is_numeric
local util = require("s2l_util")
local field_access = util.field_access
local lua_string = util.lua_string
local lua_value = util.lua_value
local method_text = util.method_text
local numeric_method_arg = util.numeric_method_arg
local types = require("s2l_types")
local static_type = types.static_type
local of_is_number = types.of_is_number
local cmp_class = types.cmp_class
local constant_number = types.constant_number
local num_form_is_number = types.num_form_is_number
local NUMERIC_CALLS = types.NUMERIC_CALLS
local BOOLEAN_CALLS = types.BOOLEAN_CALLS
local NUMERIC_METHODS = types.NUMERIC_METHODS
local emit_cache = require("s2l_emit_cache")
local var_text = emit_cache.var_text
local var_num_text = emit_cache.var_num_text
local var_str_text = emit_cache.var_str_text
local list_text = emit_cache.list_text
local var_key = emit_cache.var_key
local fold = require("s2l_fold")
local fold_expr = fold.fold_expr
local infer = require("s2l_infer").infer
local range_facts = require("s2l_range_facts")
local emit_nan = require("s2l_emit_nan")
local M = {}
local ARITHMETIC_HELPERS = { ['+'] = 'add', ['-'] = 'sub', ['*'] = 'mul', ['/'] = 'div', ['%'] = 'mod' }
local COMPARISON_HELPERS = { ['=='] = 'eq', ['~='] = 'neq', ['<'] = 'lt', ['>'] = 'gt', ['<='] = 'le', ['>='] = 'ge' }
local BINARY_PRECEDENCE = {
  ['or'] = 1, ['and'] = 2, ['=='] = 3, ['~='] = 3, ['<'] = 3, ['>'] = 3,
  ['<='] = 3, ['>='] = 3, ['..'] = 4, ['+'] = 5, ['-'] = 5, ['*'] = 6,
  ['/'] = 6, ['%'] = 6,
}
local RIGHT_ASSOCIATIVE = { ['..'] = true }
local NON_ASSOCIATIVE_RIGHT = { ['-'] = true, ['/'] = true, ['%'] = true }
local COMPARISON_CALL_OPS = { eq = '==', not_eq = '~=', lt = '<', gt = '>', le = '<=', ge = '>=' }

local HELPER_CALLS = {
  join = 'join', letter_of = 'letter_of', length = 'length', contains = 'contains',
  list_index_of = 'list_index_of', list_item = 'list_item',
  list_contains = 'list_contains', list_contents = 'list_contents',
  list_add = 'list_add', list_delete = 'list_delete', list_insert = 'list_insert',
  list_remove = 'list_remove', list_set = 'list_set', list_delete_all = 'list_delete_all',
}

local RECEIVER_METHODS = {
  random = true, answer = true, key_pressed = true, mouse_down = true,
  mouse_x = true, mouse_y = true, loudness = true, timer = true,
  current = true, days_since_2000 = true, username = true,
}

local FOLDABLE = {
  bin = true, un = true, bool = true, call = true, method = true, tcall = true,
  index = true, len = true, table = true,
}

local SB = {}

require("s2l_emit_predicates")
local expr_is_string = emit_util.expr_is_string
local expr_is_non_numeric_string = emit_util.expr_is_non_numeric_string
local expr_is_integer = emit_util.expr_is_integer
local mathop_name = emit_util.mathop_name
local literal_number = emit_util.literal_number
local expr_is_nan_free = emit_util.expr_is_nan_free

function SB.single_nonletter_operand(expr)
  if type(expr) ~= 'table' then return false end
  if expr.k == 'lit' then
    if type(expr.value) ~= 'string' or #expr.value ~= 1 then return false end
    local byte = string.byte(expr.value)
    return not ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
  end
  if expr.k == 'param' then
    return expr.ref ~= nil and expr.ref.single_nonletter == true
  end
  return false
end

SB.cse_pure = { letter_of = true, length = true, join = true, contains = true, num = true, list_index_of = true }

function SB.cse_arg_key(expr)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then return 'l' .. type(expr.value) .. ':' .. tostring(expr.value) end
  if k == 'var' then return 'v' .. expr.owner .. ':' .. expr.name end
  if k == 'param' then return 'p' .. expr.name end
  if k == 'list' then return 'L' .. expr.owner .. ':' .. expr.name end
  if k == 'listr' then local lk, ik = SB.cse_arg_key(expr.list), SB.cse_arg_key(expr.idx); if lk and ik then return 'R' .. lk .. ':' .. ik end
  elseif k == 'bin' then
    local lk, rk = SB.cse_arg_key(expr.left), SB.cse_arg_key(expr.right)
    if lk and rk then return 'b' .. expr.op .. ':' .. lk .. ':' .. rk end
  elseif k == 'un' or k == 'len' then
    local vk = SB.cse_arg_key(expr.value)
    if vk then return k .. ':' .. vk end
  end
  return nil
end

local cse_key_cache = setmetatable({}, { __mode = 'k' })
local NO_CSE_KEY = {}
function SB.cse_key(expr)
  if type(expr) ~= 'table' or expr.k ~= 'call' then return nil end
  if not SB.cse_pure[expr.name] then return nil end
  local cached = cse_key_cache[expr]
  if cached ~= nil then
    if cached == NO_CSE_KEY then return nil end
    return cached
  end
  local key = expr.name
  local args = expr.args
  if args then
    for i = 1, #args do
      local ak = SB.cse_arg_key(args[i])
      if ak == nil then
        cse_key_cache[expr] = NO_CSE_KEY
        return nil
      end
      key = key .. '\1' .. ak
    end
  end
  cse_key_cache[expr] = key
  return key
end

function emit_util.list_is_finite(owner, name)
  if owner == 'global' then
    return emit_util.finite_global_lists ~= nil and emit_util.finite_global_lists[name] == true
  end
  return emit_util.active_finite_lists ~= nil and emit_util.active_finite_lists[name] == true
end

function emit_util.list_is_nan_free(owner, name)
  if owner == 'global' then
    return emit_util.nan_free_global_lists ~= nil and emit_util.nan_free_global_lists[name] == true
  end
  return emit_util.active_nan_free_lists ~= nil and emit_util.active_nan_free_lists[name] == true
end

function emit_util.list_is_string(owner, name)
  if owner == 'global' then
    return emit_util.string_global_lists ~= nil and emit_util.string_global_lists[name] == true
  end
  return emit_util.active_string_lists ~= nil and emit_util.active_string_lists[name] == true
end

function emit_util.list_is_non_numeric_string(owner, name)
  if owner == 'global' then
    return emit_util.nonnum_string_global_lists ~= nil and
      emit_util.nonnum_string_global_lists[name] == true
  end
  return emit_util.active_nonnum_string_lists ~= nil and
    emit_util.active_nonnum_string_lists[name] == true
end

emit_util.expr_is_string = expr_is_string

local expr_is_nonnegative
expr_is_nonnegative = function(expr, ctx)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'number' then return v == v and v >= 0 and v ~= math.huge end
    if type(v) == 'string' then
      local n = literal_number(expr)
      return n ~= nil and n == n and n >= 0 and n ~= math.huge
    end
    return false
  end
  if k == 'hex' then return expr.value == expr.value and expr.value >= 0 and expr.value ~= math.huge end
  if k == 'bin' then
    local value = constant_number(expr)
    if value ~= nil then return value == value and value >= 0 and value ~= math.huge end
    if ctx ~= nil and emit_util.range_is_nonnegative ~= nil and
        emit_util.range_is_nonnegative(expr, ctx) then
      return true
    end
    if expr.op == '*' and ((expr.left.k ~= 'table' and range_facts.range_expr_key(expr.left) == range_facts.range_expr_key(expr.right)) or (expr_is_nonnegative(expr.left, ctx) and expr_is_nonnegative(expr.right, ctx))) then return true end
    if expr.op == '+' and expr_is_nonnegative(expr.left, ctx) and expr_is_nonnegative(expr.right, ctx) then return true end
    return false
  end
  if ctx ~= nil and emit_util.range_is_nonnegative ~= nil and
      emit_util.range_is_nonnegative(expr, ctx) then
    return true
  end
  if k == 'len' then return true end
  if k == 'call' then
    if expr.name == 'length' or expr.name == 'list_length' or expr.name == 'list_index_of' then
      return true
    end
    if expr.name == 'mathop' and #expr.args >= 2 and expr.args[1].k == 'lit' and
        type(expr.args[1].value) == 'string' then
      local op = mathop_name(expr.args[1])
      if (op == 'floor' or op == 'ceiling') and expr_is_nonnegative(expr.args[2], ctx) then return true end
      if op == 'abs' or op == 'e ^' or op == '10 ^' then return true end
      if op == 'sqrt' then return expr_is_nonnegative(expr.args[2], ctx) end
      return false
    end
  end
  return false
end
emit_util.expr_is_nonnegative = expr_is_nonnegative

function emit_util.expr_is_positive(expr)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'number' then return v == v and v > 0 and v ~= math.huge end
    if type(v) == 'string' then
      local n = literal_number(expr)
      return n ~= nil and n == n and n > 0 and n ~= math.huge
    end
    return false
  end
  if k == 'hex' then return expr.value == expr.value and expr.value > 0 and expr.value ~= math.huge end
  if k == 'bin' then
    local value = constant_number(expr)
    if value ~= nil then return value == value and value > 0 and value ~= math.huge end
  end
  return false
end

local expr_is_nonzero
expr_is_nonzero = function(expr, local_nonzero, global_nonzero, ctx)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    local v = expr.value
    if type(v) == 'boolean' then return v end
    if type(v) == 'number' then
      return v == v and v ~= 0 and v ~= math.huge and v ~= -math.huge
    end
    if type(v) == 'string' then
      local n = literal_number(expr)
      return n ~= nil and n == n and n ~= 0 and n ~= math.huge and n ~= -math.huge
    end
    return false
  end
  if k == 'hex' then return expr.value ~= 0 end
  if k == 'bin' then
    local value = constant_number(expr)
    if value ~= nil then
      return value == value and value ~= 0 and value ~= math.huge and value ~= -math.huge
    end
    if ctx ~= nil and emit_util.range_is_nonzero ~= nil and
        emit_util.range_is_nonzero(expr, ctx) then
      return true
    end
    if expr.op == '*' or expr.op == '/' then
      return expr_is_nonzero(expr.left, local_nonzero, global_nonzero) and
        expr_is_nonzero(expr.right, local_nonzero, global_nonzero)
    end
    return false
  end
  if ctx ~= nil and emit_util.range_is_nonzero ~= nil and
      emit_util.range_is_nonzero(expr, ctx) then
    return true
  end
  if k == 'var' then
    local known = (expr.owner == 'local') and local_nonzero or global_nonzero
    return known ~= nil and known[expr.name] == true
  end
  if k == 'param' then return expr.ref ~= nil and expr.ref.nonzero == true end
  if k == 'call' and expr.name == 'mathop' and #expr.args >= 2 and
      expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
    local op = mathop_name(expr.args[1])
    if op == 'abs' then
      return expr_is_nonzero(expr.args[2], local_nonzero, global_nonzero)
    end
  end
  return false
end
emit_util.expr_is_nonzero = expr_is_nonzero

-- A comparison reads the canonical variable value, not its numeric shadow:
-- a variable that can hold NaN compares as the string "NaN" in Scratch, while
-- the shadow has already normalised it to 0.
emit_util.cmp_operand_nan_free = function(expr, ctx)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_util.expr_is_finite(expr, emit_util.active_finite_locals,
      emit_util.finite_globals, emit_util.active_nonzero_locals,
      emit_util.nonzero_globals)
  end
  if type(expr) == 'table' and expr.k == 'param' then
    return expr.ref ~= nil and (expr.ref.finite == true or expr.ref.nan_free == true)
  end
  if type(expr) == 'table' then
    local owner, name, idx
    if expr.k == 'listr' then
      if expr.floor then return false end
      owner, name, idx = expr.list.owner, expr.list.name, expr.idx
    elseif expr.k == 'index' and type(expr.base) == 'table' and expr.base.k == 'list' then
      owner, name, idx = expr.base.owner, expr.base.name, expr.index
    end
    if owner ~= nil then
      if not (emit_util.list_is_finite(owner, name) or emit_util.list_is_nan_free(owner, name)) then
        return false
      end
      if not (list_is_number(owner, name) or list_is_numeric(owner, name)) then return false end
      if ctx == nil or ctx.range == nil then return false end
      return (range_facts.index_bounds(owner, name, idx, ctx))
    end
  end
  return expr_is_nan_free(expr, nil, nil, nil, nil, ctx)
end

local num_operand_text, str_operand_text, emit_comparison, emit_mathop

local function comparison_helper_name(op, left, ctx)
  if op == '>' and infer.expr_is_number_value(left, ctx.numeric_locals or {},
      ctx.numeric_globals or {}, CLASS.active_strict, CLASS.global_strict,
      CLASS.active_number, CLASS.global_number) then
    return 'gt_num'
  end
  return COMPARISON_HELPERS[op]
end

local function emit_expr(expr, ctx, parent, form, outer_coerced)
  parent = parent or 0
  form = form or 'auto'
  if type(expr) ~= 'table' then return '""' end
  local k = expr.k
  if ctx.opt >= 1 and FOLDABLE[k] then
    expr = fold_expr(expr)
    if type(expr) ~= 'table' then return '""' end
    k = expr.k
  end
  if ctx.cse ~= nil and k == 'call' and SB.cse_pure[expr.name] then
    local key = cse_key_cache[expr]
    if key == nil then key = SB.cse_key(expr) end
    if key ~= nil and key ~= NO_CSE_KEY then
      local name = ctx.cse[key]
      if name ~= nil then return name end
    end
  end
  if k == 'lit' then
    if form == 'num' and type(expr.value) == 'string' then
      local number = literal_number(expr)
      if number ~= nil then return lua_value(number) end
    end
    return lua_value(expr.value)
  end
  if k == 'hex' then return string.format('0x%06X', expr.value) end
  if k == 'var' then
    local builder = ctx.builders and ctx.builders[var_key(expr.owner, expr.name)]
    if builder then
      local text = 'table.concat(' .. builder.local_name .. ')'
      if form == 'num' then return 'to_number(' .. text .. ')' end
      if form == 'str' then return 'string.lower(' .. text .. ')' end
      return text
    end
    if form == 'num' then return var_num_text(ctx, expr.owner, expr.name) end
    if form == 'str' then return var_str_text(ctx, expr.owner, expr.name) end
    return var_text(ctx, expr.owner, expr.name)
  end
  if k == 'list' then return list_text(ctx, expr.owner, expr.name) end
  if k == 'prop' then return field_access(ctx.receiver, expr.name) end
  if k == 'index' then
    return emit_expr(expr.base, ctx, 8) .. '[' .. emit_expr(expr.index, ctx) .. ']'
  end
  if k == 'coalesce' then
    return '(' .. emit_expr(expr.left, ctx) .. ' or ' .. emit_expr(expr.right, ctx) .. ')'
  end
  if k == 'listr' then
    -- Raw reads see the empty string Scratch returns for a missing item; a
    -- numeric read may read a missing item as 0 when every item is numeric.
    local owner, name = expr.list.owner, expr.list.name
    -- scratch-vm coerces the index to a number, so `item ("1") of list` is
    -- item 1. A variable index has to be read through the numeric shadow:
    -- a Lua table indexed with the string "1" is nil, and a project that
    -- stores a string index (Mast 3D's TextImage decoder seeds `i` with "1")
    -- would silently read nothing and desync its whole decode.
    local idx_text = emit_expr(expr.idx, ctx, 8, 'num')
    if expr.floor and not range_facts.expr_is_integer(expr.idx, ctx) then
      idx_text = 'math.floor(' .. idx_text .. ')'
    end
    local list_expr_text = list_text(ctx, expr.list.owner, expr.list.name)
    local read = list_expr_text .. '[' .. idx_text .. ']'
    -- An index proven to be at least 1 and at most the list length always
    -- finds an item, so the read needs no missing-item fallback.
    local in_range = ctx.range ~= nil and
      range_facts.index_bounds(owner, name, expr.idx, ctx) and not expr.floor
    if form == 'num' then
      if list_is_number(owner, name) then
        if in_range then return read end
        local value = '(' .. read .. ' or 0)'
        if emit_util.list_is_finite(owner, name) or emit_util.list_is_nan_free(owner, name) then return value end
        return emit_nan.zero_text(value, ctx)
      elseif list_is_numeric(owner, name) then
        if in_range then return '(' .. read .. ' + 0)' end
        local value = '(' .. read .. ' or 0)'
        if emit_util.list_is_finite(owner, name) or emit_util.list_is_nan_free(owner, name) then return '(' .. value .. ' + 0)' end
        return emit_nan.zero_text(value .. ' + 0', ctx)
      end
      -- A numeric list holds numbers and numeric strings, so a proven index
      -- still needs the numeric coercion here: the item itself may be a string.
      -- A list item is a string or a number, and every other Scratch input
      -- coerces it the same way: a missing item and a non-numeric string both
      -- read as 0.  tonumber already does exactly that, so the numeric read
      -- needs no runtime coercion call at all.
      return '(tonumber(' .. read .. ' or "") or 0)'
    end
    -- A raw read of an existing item is the item itself; only a missing one
    -- needs the empty-string fallback.
    if in_range then return read end
    return '(' .. read .. ' or "")'
  end
  if k == 'len' then
    local value = expr.value
    if type(value) == 'table' and value.k == 'list' and ctx.list_len_locals then
      local local_name = ctx.list_len_locals[emit_cache.list_key(value.owner, value.name)]
      if local_name then return local_name end
    end
    return '#' .. emit_expr(value, ctx, 8)
  end
  if k == 'table' then
    if #expr.items == 0 then return '{}' end
    local parts = {}
    for _, item in ipairs(expr.items) do parts[#parts + 1] = emit_expr(item, ctx) end
    return '{ ' .. table.concat(parts, ', ') .. ' }'
  end
  if k == 'bin' then
    local op = expr.op
    if op == '-' and type(expr.left) == 'table' and expr.left.k == 'lit' then
      local lv = expr.left.value
      local ln = type(lv) == 'number' and lv or
        (type(lv) == 'string' and literal_number(expr.left) or nil)
      if ln == 0 then
        local right = num_operand_text(expr.right, ctx, 7)
        if string.sub(right, 1, 1) == '-' then right = '(' .. right .. ')' end
        local text = '-' .. right
        if 7 < parent then return '(' .. text .. ')' end
        return text
      end
    end
    if op == '*' then
      local left_const = constant_number(expr.left)
      local right_const = constant_number(expr.right)
      if left_const == 1 then
        return num_operand_text(expr.right, ctx, parent)
      end
      if right_const == 1 then
        return num_operand_text(expr.left, ctx, parent)
      end
      if left_const == -1 or right_const == -1 then
        local other = left_const == -1 and expr.right or expr.left
        local text = num_operand_text(other, ctx, 7)
        if string.sub(text, 1, 1) == '-' then text = '(' .. text .. ')' end
        text = '-' .. text
        if 7 < parent then return '(' .. text .. ')' end
        return text
      end
    end
    if ARITHMETIC_HELPERS[op] then
      local precedence = BINARY_PRECEDENCE[op] or 0
      local adjust = NON_ASSOCIATIVE_RIGHT[op] and 1 or 0
      local skip_left = outer_coerced and (op == '*' or op == '/' or op == '%')
      local skip_right = outer_coerced and (op == '*' or op == '%')
      local left = num_operand_text(expr.left, ctx, precedence + adjust, skip_left)
      local right
      if op == '%' then
        -- Lua raises on an integer modulo zero while JavaScript (and
        -- Scratch) yield NaN. A floating divisor selects Lua's float modulo
        -- path; a nonzero literal keeps the native integer form.
        local literal
        if type(expr.right) == 'table' and expr.right.k == 'lit' then
          if type(expr.right.value) == 'number' then
            literal = expr.right.value
          elseif type(expr.right.value) == 'string' then
            literal = literal_number(expr.right)
          end
        end
        if literal ~= nil then
          if literal ~= literal then
            right = lua_value(literal)
          elseif literal ~= 0 then
            right = num_operand_text(expr.right, ctx, precedence + adjust, skip_right)
          else
            right = '0.0'
          end
        else
          right = '(' .. num_operand_text(expr.right, ctx, 0, skip_right) .. ' + 0.0)'
        end
      else
        right = num_operand_text(expr.right, ctx, precedence + adjust, skip_right)
      end
      local text = left .. ' ' .. op .. ' ' .. right
      if precedence < parent then return '(' .. text .. ')' end
      return text
    elseif COMPARISON_HELPERS[op] then
      local left_type = static_type(expr.left)
      local right_type = static_type(expr.right)
      if not (left_type == 'number' and right_type == 'number')
          or not emit_util.cmp_operand_nan_free(expr.left, ctx) or not emit_util.cmp_operand_nan_free(expr.right, ctx) then
        return comparison_helper_name(op, expr.left, ctx) .. '(' ..
          emit_expr(expr.left, ctx) .. ', ' .. emit_expr(expr.right, ctx) .. ')'
      end
    elseif op == 'and' or op == 'or' then
      if op == 'or' and type(expr.left) == 'table' and type(expr.right) == 'table' and
          expr.left.k == 'call' and expr.left.name == 'gt' and
          expr.right.k == 'un' and expr.right.op == 'not' and
          type(expr.right.value) == 'table' and expr.right.value.k == 'call' and
          (expr.right.value.name == 'eq' or expr.right.value.name == 'not_eq') and
          emit_util.expr_repeatable(expr.left) and emit_util.expr_repeatable(expr.right) then
        expr = { k = 'bin', op = 'or', left = expr.right, right = expr.left }
      end
      local left_type = static_type(expr.left)
      local right_type = static_type(expr.right)
      if not (left_type == 'boolean' and right_type == 'boolean') then
        local text = 'truthy(' .. emit_expr(expr.left, ctx) .. ') ' .. op .. ' truthy(' ..
          emit_expr(expr.right, ctx) .. ')'
        local precedence = BINARY_PRECEDENCE[op] or 0
        if precedence < parent then return '(' .. text .. ')' end
        return text
      end
    elseif op == '..' then
      local left_bool = static_type(expr.left) == 'boolean'
      local right_bool = static_type(expr.right) == 'boolean'
      local left_str = expr_is_string(expr.left, ctx)
      local right_str = expr_is_string(expr.right, ctx)
      if (left_bool or left_str) and (right_bool or right_str) and (left_bool or right_bool) then
        local precedence = BINARY_PRECEDENCE['..'] or 4
        local lhs = left_bool and ('tostring(' .. emit_expr(expr.left, ctx) .. ')') or
          emit_expr(expr.left, ctx, precedence + 1)
        local rhs = right_bool and ('tostring(' .. emit_expr(expr.right, ctx) .. ')') or
          emit_expr(expr.right, ctx, precedence)
        local text = lhs .. ' .. ' .. rhs
        if precedence < parent then return '(' .. text .. ')' end
        return text
      end
      if not (left_str and right_str) then
        return 'join(' .. emit_expr(expr.left, ctx) .. ', ' ..
          emit_expr(expr.right, ctx) .. ')'
      end
    end
    local precedence = BINARY_PRECEDENCE[op] or 0
    local left = emit_expr(expr.left, ctx, precedence + (RIGHT_ASSOCIATIVE[op] and 1 or 0))
    local right = emit_expr(expr.right, ctx, precedence + (NON_ASSOCIATIVE_RIGHT[op] and 1 or 0))
    local text = left .. ' ' .. op .. ' ' .. right
    if precedence < parent then return '(' .. text .. ')' end
    return text
  end
  if k == 'un' then
    if expr.op == 'not' and static_type(expr.value) ~= 'boolean' then
      local text = 'not truthy(' .. emit_expr(expr.value, ctx) .. ')'
      if 7 < parent then return '(' .. text .. ')' end
      return text
    end
    local text = expr.op .. ' ' .. emit_expr(expr.value, ctx, 7)
    if 7 < parent then return '(' .. text .. ')' end
    return text
  end
  if k == 'call' then
    if COMPARISON_CALL_OPS[expr.name] and #expr.args == 2 then
      return emit_comparison(COMPARISON_CALL_OPS[expr.name], expr.args[1], expr.args[2], ctx, parent)
    end
    -- Scratch rounds half up, which is exactly floor(x + 0.5) for negatives too.
    if expr.name == 'round' and #expr.args == 1 then
      return 'math.floor(' .. num_operand_text(expr.args[1], ctx, 0, outer_coerced) .. ' + 0.5)'
    end
    if expr.name == 'mathop' and #expr.args == 2 and
        expr.args[1].k == 'lit' and type(expr.args[1].value) == 'string' then
      local folded = emit_mathop(expr.args[1].value, expr.args[2], ctx, parent, outer_coerced)
      if folded ~= nil then return folded end
    end
    if expr.name == 'length' and #expr.args == 1 and expr_is_string(expr.args[1], ctx) then
      return '#' .. emit_expr(expr.args[1], ctx, 8)
    end
    if expr.name == 'to_string' and #expr.args == 1 and expr_is_string(expr.args[1], ctx) then
      return emit_expr(expr.args[1], ctx, parent)
    end
    if expr.name == 'join' and #expr.args == 2 then
      local left_arg, right_arg = expr.args[1], expr.args[2]
      local left_bool = static_type(left_arg) == 'boolean'
      local right_bool = static_type(right_arg) == 'boolean'
      local left_str = expr_is_string(left_arg, ctx)
      local right_str = expr_is_string(right_arg, ctx)
      if (left_bool or left_str) and (right_bool or right_str) and (left_bool or right_bool) then
        local precedence = BINARY_PRECEDENCE['..'] or 4
        local lhs = left_bool and ('tostring(' .. emit_expr(left_arg, ctx) .. ')') or
          emit_expr(left_arg, ctx, precedence + 1)
        local rhs = right_bool and ('tostring(' .. emit_expr(right_arg, ctx) .. ')') or
          emit_expr(right_arg, ctx, precedence)
        local text = lhs .. ' .. ' .. rhs
        if precedence < parent then return '(' .. text .. ')' end
        return text
      end
      if left_str and right_str then
        if type(left_arg) == 'table' and left_arg.k == 'lit' and left_arg.value == '' then
          return emit_expr(right_arg, ctx, parent)
        end
        if type(right_arg) == 'table' and right_arg.k == 'lit' and right_arg.value == '' then
          return emit_expr(left_arg, ctx, parent)
        end
        local precedence = BINARY_PRECEDENCE['..'] or 4
        local lhs = emit_expr(left_arg, ctx, precedence + 1)
        local rhs = emit_expr(right_arg, ctx, precedence)
        local text = lhs .. ' .. ' .. rhs
        if precedence < parent then return '(' .. text .. ')' end
        return text
      end
    end
    if expr.name == 'list_item' and #expr.args == 2 then
      local list_arg, index_arg = expr.args[1], expr.args[2]
      if type(list_arg) == 'table' and list_arg.k == 'list' and
          num_form_is_number(index_arg) then
        local owner, name = list_arg.owner, list_arg.name
        if list_is_numeric(owner, name) or list_is_number(owner, name) or
            emit_util.list_is_finite(owner, name) then
          local list_value = emit_expr(list_arg, ctx, 8)
          local index_value = emit_expr(index_arg, ctx, 0, 'num')
          return '(' .. list_value .. '[math.floor(' .. index_value .. ')] or "")'
        end
      end
    end
    if expr.name == 'letter_of' and #expr.args == 2 then
      local index = expr.args[1]
      local text = expr.args[2]
      local position
      if type(index) == 'table' and index.k == 'lit' then
        if type(index.value) == 'number' then position = index.value
        elseif type(index.value) == 'string' then position = literal_number(index) end
      end
      if position ~= nil and position == math.floor(position) and
          position >= 1 and position < 9007199254740992 then
        local target
        if expr_is_string(text, ctx) then
          target = emit_expr(text, ctx, 8)
        else
          target = 'to_string(' .. emit_expr(text, ctx) .. ')'
        end
        return 'string.sub(' .. target .. ', ' .. string.format('%.0f', position) .. ', ' ..
          string.format('%.0f', position) .. ')'
      end
    end
    local args = expr.args
    local name = expr.name
    if RECEIVER_METHODS[name] then
      local parts = {}
      for i = 1, #args do parts[i] = emit_expr(args[i], ctx) end
      return method_text(ctx.receiver or 'self', name, parts)
    end
    local prefix = HELPER_CALLS[name] or name
    local n = #args
    if n == 0 then return prefix .. '()' end
    if n == 1 then return prefix .. '(' .. emit_expr(args[1], ctx) .. ')' end
    local parts = {}
    for i = 1, n do parts[i] = emit_expr(args[i], ctx) end
    return prefix .. '(' .. table.concat(parts, ', ') .. ')'
  end
  if k == 'method' then
    local parts = {}
    for index, arg in ipairs(expr.args) do
      local form = numeric_method_arg(expr.name, index) and 'num' or nil
      parts[#parts + 1] = emit_expr(arg, ctx, 0, form)
    end
    return method_text(ctx.receiver, expr.name, parts)
  end
  if k == 'tcall' then
    local args = expr.args
    local n = #args
    local prefix = expr.name == 'list_delete_all' and 'list_delete_all' or
      ('table.' .. expr.name)
    if n == 0 then return prefix .. '()' end
    if n == 1 then return prefix .. '(' .. emit_expr(args[1], ctx) .. ')' end
    local parts = {}
    for i = 1, n do parts[i] = emit_expr(args[i], ctx) end
    return prefix .. '(' .. table.concat(parts, ', ') .. ')'
  end
  if k == 'bool' then
    if static_type(expr.value) == 'boolean' then return emit_expr(expr.value, ctx) end
    return 'truthy(' .. emit_expr(expr.value, ctx) .. ')'
  end
  if k == 'param' then
    if form == 'num' then
      if expr.ref and expr.ref.hoist_name then return expr.ref.hoist_name end
      if expr.ref and expr.ref.numeric then return expr.name end
      return 'to_number(' .. expr.name .. ')'
    end
    return expr.name
  end
  if k == 'unsupported' then return 'nil' end
  return '""'
end

local function strip_outer_parens(text)
  while #text >= 2 and string.sub(text, 1, 1) == '(' and string.sub(text, -1) == ')' do
    local depth = 0
    local wraps = true
    for i = 1, #text do
      local c = string.sub(text, i, i)
      if c == '(' then
        depth = depth + 1
      elseif c == ')' then
        depth = depth - 1
        if depth == 0 and i < #text then
          wraps = false
          break
        end
      end
    end
    if not wraps then break end
    text = string.sub(text, 2, -2)
  end
  return text
end
emit_util.num_wrap = function(text, helper)
  local wrap = (helper or 'to_number') .. '('
  text = strip_outer_parens(text)
  if string.sub(text, 1, #wrap) == wrap and string.sub(text, -1) == ')' then
    local depth = 0
    for i = #wrap, #text do
      local c = string.sub(text, i, i)
      if c == '(' then
        depth = depth + 1
      elseif c == ')' then
        depth = depth - 1
        if depth == 0 then
          if i == #text then return text end
          break
        end
      end
    end
  end
  return wrap .. text .. ')'
end

local MATHOP_FOLDS = { abs = 'math.abs', floor = 'math.floor', ceiling = 'math.ceil', sqrt = 'math.sqrt', ln = 'math.log' }

local TRIG_WRAPPERS = { sin = true, cos = true, tan = true, asin = true, acos = true, atan = true }

function num_operand_text(expr, ctx, parent, skip_wrap)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent, 'num')
  end
  if type(expr) == 'table' and expr.k == 'param' and expr.ref and expr.ref.hoist_name then
    return expr.ref.hoist_name
  end
  if type(expr) == 'table' and expr.k == 'lit' then
    local value = expr.value
    local value_kind = type(value)
    if value_kind == 'number' and value == value then return lua_value(value) end
    if value_kind == 'string' then
      local number = literal_number(expr)
      if number ~= nil then return lua_value(number) end
      return emit_util.num_wrap(lua_value(value))
    end
    if value_kind == 'boolean' then return '(' .. lua_value(value) .. ' and 1 or 0)' end
  end
  if type(expr) == 'table' and expr.k == 'bin' and ARITHMETIC_HELPERS[expr.op] then
    if skip_wrap then return emit_expr(expr, ctx, parent, 'num', true) end
    if expr_is_nan_free(expr, nil, nil, nil, nil, ctx) then
      return emit_expr(expr, ctx, parent, 'num', skip_wrap)
    end
    return emit_nan.zero_text(emit_expr(expr, ctx, 0, 'num', true), ctx)
  end
  local kind = static_type(expr)
  if kind == 'boolean' then
    if type(expr) == 'table' and expr.k == 'param' then
      return emit_util.num_wrap(emit_expr(expr, ctx))
    end
    return '(' .. emit_expr(expr, ctx) .. ' and 1 or 0)'
  end
  if type(expr) == 'table' and expr.k == 'listr' then
    local owner, name = expr.list.owner, expr.list.name
    if list_is_numeric(owner, name) or emit_util.list_is_finite(owner, name) or
        emit_util.list_is_nan_free(owner, name) then
      return emit_expr(expr, ctx, parent, 'num')
    end
  end
  if type(expr) == 'table' and expr.k == 'call' and expr.name == 'list_item' and
      #(expr.args or {}) == 2 then
    local list_arg = expr.args[1]
    if type(list_arg) == 'table' and list_arg.k == 'list' then
      local owner, name = list_arg.owner, list_arg.name
      if (list_is_number(owner, name) or list_is_numeric(owner, name)) and
          (emit_util.list_is_finite(owner, name) or emit_util.list_is_nan_free(owner, name)) then
        return '(tonumber(' .. emit_expr(expr, ctx, 0) .. ') or 0)'
      end
    end
  end
  local num_form
  if kind == 'number' then
    num_form = true
  elseif type(expr) == 'table' then
    local k = expr.k
    if k == 'param' then
      num_form = (expr.ref ~= nil and (expr.ref.numeric or expr.ref.hoist_name ~= nil)) or
        expr.ptype == 'number'
    elseif k == 'method' then
      num_form = NUMERIC_METHODS[expr.name] or false
    elseif k == 'listr' then
      num_form = list_is_numeric(expr.list.owner, expr.list.name)
    else
      num_form = false
    end
  else
    num_form = false
  end
  if num_form then
    if skip_wrap then return emit_expr(expr, ctx, parent, 'num', true) end
    if expr_is_nan_free(expr, nil, nil, nil, nil, ctx) then
      return emit_expr(expr, ctx, parent, 'num', skip_wrap)
    end
    if type(expr) == 'table' and expr.k == 'bin' and ARITHMETIC_HELPERS[expr.op] then
      return emit_nan.zero_text(emit_expr(expr, ctx, 0, 'num', true), ctx)
    end
    return emit_nan.zero_text(emit_expr(expr, ctx, 0, 'num'), ctx)
  end
  return emit_util.num_wrap(emit_expr(expr, ctx))
end

function str_operand_text(expr, ctx, parent)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent, 'str')
  end
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' then
    return lua_string(string.lower(expr.value))
  end
  if expr_is_string(expr, ctx) then
    return 'string.lower(' .. emit_expr(expr, ctx) .. ')'
  end
  return 'string.lower(tostring(' .. emit_expr(expr, ctx) .. '))'
end

local function raw_operand_text(expr, ctx, parent)
  if type(expr) == 'table' and expr.k == 'var' then
    return emit_expr(expr, ctx, parent)
  end
  return num_operand_text(expr, ctx, parent, true)
end

function emit_comparison(op, left, right, ctx, parent)
  local left_type = static_type(left)
  local right_type = static_type(right)
  if (op == '==' or op == '~=') and left_type == 'boolean' and
      right_type == 'boolean' then
    local precedence = BINARY_PRECEDENCE[op] or 0
    local lhs = emit_expr(left, ctx, precedence + 1)
    local rhs = emit_expr(right, ctx, precedence + 1)
    local text = lhs .. ' ' .. op .. ' ' .. rhs
    if precedence < parent then return '(' .. text .. ')' end
    return text
  end
  if op == '==' or op == '~=' then
    local other, target
    if type(left) == 'table' and left.k == 'call' and left.name == 'letter_of' and
        SB.single_nonletter_operand(right) then
      other, target = left, right
    elseif type(right) == 'table' and right.k == 'call' and right.name == 'letter_of' and
        SB.single_nonletter_operand(left) then
      other, target = right, left
    end
    if other ~= nil then
      -- letter_of yields "" or one character, so against a single non-letter
      -- character case folding and numeric coercion cannot change equality.
      local precedence = BINARY_PRECEDENCE[op] or 0
      local lhs = other == left and emit_expr(left, ctx, precedence + 1) or
        emit_expr(right, ctx, precedence + 1)
      local rhs = other == left and emit_expr(right, ctx, precedence + 1) or
        emit_expr(left, ctx, precedence + 1)
      local text = lhs .. ' ' .. op .. ' ' .. rhs
      if precedence < parent then return '(' .. text .. ')' end
      return text
    end
  end
  local left_class = cmp_class(left, ctx, left_type)
  local right_class = cmp_class(right, ctx, right_type)
  if left_class == 'dyn' and expr_is_non_numeric_string(left, ctx) then left_class = 'str' end
  if right_class == 'dyn' and expr_is_non_numeric_string(right, ctx) then right_class = 'str' end
  local precedence = BINARY_PRECEDENCE[op] or 0
  local mixed_number_text = (left_class == 'num' and right_class == 'str') or
      (left_class == 'str' and right_class == 'num')
  local left_nf = left_class == 'num' and emit_util.cmp_operand_nan_free(left, ctx)
  local right_nf = right_class == 'num' and emit_util.cmp_operand_nan_free(right, ctx)
  local raw_left, raw_right = false, false
  local native = true
  if (left_class ~= 'num' and right_class ~= 'num' and left_class ~= 'str' and right_class ~= 'str')
      or ((left_class == 'num') ~= (right_class == 'num') and not
      (left_class == 'str' or right_class == 'str'))
      or mixed_number_text then
    native = false
  elseif left_class == 'num' and right_class == 'num' then
    if left_nf and right_nf then
      -- both operands are already NaN-free
    elseif (op == '<' or op == '<=') and right_nf and emit_util.raw_numeric_operand(left, ctx) then
      raw_left = true
    elseif (op == '>' or op == '>=') and left_nf and emit_util.raw_numeric_operand(right, ctx) then
      raw_right = true
    elseif (op == '==' or op == '~=') and left_nf and not right_nf and
        type(right) == 'table' and right.k == 'var' and
        emit_util.expr_is_nonzero(left, emit_util.active_nonzero_locals,
          emit_util.nonzero_globals, ctx) then
      -- the numeric shadow maps NaN to 0, which differs from NaN only at zero
    elseif (op == '==' or op == '~=') and right_nf and not left_nf and
        type(left) == 'table' and left.k == 'var' and
        emit_util.expr_is_nonzero(right, emit_util.active_nonzero_locals,
          emit_util.nonzero_globals, ctx) then
      -- the numeric shadow maps NaN to 0, which differs from NaN only at zero
    else
      native = false
    end
  elseif (left_class == 'num' and not left_nf) or (right_class == 'num' and not right_nf) then
    native = false
  end
  if not native then
    -- Scratch compares both operands as numbers first and only falls back to
    -- a case-insensitive string compare when one is NaN, so any operand whose
    -- type is not provable keeps the helper: a native < would sort strings
    -- lexicographically, and "-0.65" < "-inf" is true that way.
    return comparison_helper_name(op, left, ctx) .. '(' .. emit_expr(left, ctx) .. ', ' .. emit_expr(right, ctx) .. ')'
  end
  local lhs, rhs
  if left_class == 'str' or right_class == 'str' or (left_class ~= 'num' and right_class ~= 'num') then
    lhs = str_operand_text(left, ctx, precedence + 1)
    rhs = str_operand_text(right, ctx, precedence + 1)
  else
    lhs = raw_left and raw_operand_text(left, ctx, precedence + 1) or
      num_operand_text(left, ctx, precedence + 1)
    rhs = raw_right and raw_operand_text(right, ctx, precedence + 1) or
      num_operand_text(right, ctx, precedence + 1)
  end
  local text = lhs .. ' ' .. op .. ' ' .. rhs
  if precedence < parent then return '(' .. text .. ')' end
  return text
end

local mathop_op_cache = {}
function emit_mathop(operator, operand, ctx, parent, outer_coerced)
  local op = mathop_op_cache[operator]
  if op == nil then
    op = string.lower(string.match(operator, '^%s*(.-)%s*$') or operator)
    mathop_op_cache[operator] = op
  end
  if (op == 'floor' or op == 'ceiling') and expr_is_integer(operand) then return num_operand_text(operand, ctx, parent, outer_coerced) end
  if op == 'abs' and emit_util.expr_is_nonnegative(operand) then return num_operand_text(operand, ctx, parent, outer_coerced) end
  if MATHOP_FOLDS[op] then
    return MATHOP_FOLDS[op] .. '(' .. num_operand_text(operand, ctx, 0,
      outer_coerced and (op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sqrt')) .. ')'
  end
  if op == 'log' then
    -- scratch-vm computes Math.log(n) / Math.LN10; Lua's math.log(n, 10)
    -- uses log10 and can differ in the last bit (log(1000) is 3, not
    -- 2.9999999999999996).
    local text = 'math.log(' .. num_operand_text(operand, ctx, 0) .. ') / math.log(10)'
    if 6 < (parent or 0) then return '(' .. text .. ')' end
    return text
  end
  if op == 'e ^' then
    return 'math.exp(' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if op == '10 ^' then
    return '10 ^ (' .. num_operand_text(operand, ctx, 0) .. ')'
  end
  if TRIG_WRAPPERS[op] then
    local arg
    if type(operand) == 'table' and operand.k == 'var' then
      arg = emit_expr(operand, ctx, 0, 'num')
    else
      arg = emit_expr(operand, ctx)
    end
    return op .. '(' .. arg .. ')'
  end
  return nil
end

function emit_util.numeric_call_arg_text(arg, ctx)
  if type(arg) == 'table' and arg.k == 'method' and
      (static_type(arg) == 'number' or (arg.name == 'of' and of_is_number(arg))) and
      emit_util.expr_is_nan_free(arg, nil, nil, nil, nil, ctx) then
    return emit_expr(arg, ctx)
  end
  return 'to_number(' .. emit_expr(arg, ctx) .. ')'
end

M.emit_expr = emit_expr
M.num_operand_text = num_operand_text
M.cse_key = SB.cse_key

return M
