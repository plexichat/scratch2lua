-- Range facts for expressions: the numeric/interval knowledge the list range
-- analysis proves about a variable, parameter or arithmetic expression at one
-- point in a target, plus the index-bounds queries the emitter asks.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local js_number = util.js_number
local types = require("s2l_types")
local constant_number = types.constant_number

local M = {}

-- Group table of the target currently being analysed or emitted: a list key
-- maps to the group of lists that always share its length.
M.active_list_groups = {}

local groups_by_target = {}

function M.set_groups(target_name, group_of)
  groups_by_target[target_name] = group_of
  M.active_list_groups = group_of
end

function M.activate(target_name)
  M.active_list_groups = groups_by_target[target_name] or {}
end

local key_buckets = {}
local function var_key(owner, name)
  local bucket = key_buckets[owner]
  if bucket == nil then
    bucket = {}
    key_buckets[owner] = bucket
  end
  local key = bucket[name]
  if key == nil then
    key = owner .. '\0' .. name
    bucket[name] = key
  end
  return key
end
M.var_key = var_key

local list_key_cache = setmetatable({}, { __mode = 'k' })
function M.list_key_of(node)
  if type(node) == 'table' and node.k == 'list' then
    local key = list_key_cache[node]
    if key == nil then
      key = var_key(node.owner, node.name)
      list_key_cache[node] = key
    end
    return key
  end
  return nil
end

local list_key_of = M.list_key_of

-- A structural key for an expression, so two states can be compared.
local key_cache = setmetatable({}, { __mode = 'k' })
local mathop_op_cache = setmetatable({}, { __mode = 'k' })

local function range_expr_key(expr)
  if type(expr) ~= 'table' then return tostring(expr) end
  local cached = key_cache[expr]
  if cached then return cached end
  local k = expr.k
  local key
  if k == 'var' then
    key = 'V' .. expr.owner .. ':' .. expr.name
  elseif k == 'lit' then
    local value = expr.value
    local vt = type(value)
    if vt == 'string' then key = 'Lstring:' .. value
    elseif vt == 'number' then key = 'Lnumber:' .. value
    else key = 'L' .. vt .. ':' .. tostring(value) end
  elseif k == 'bin' then
    key = 'B' .. expr.op .. '(' .. range_expr_key(expr.left) .. ',' ..
      range_expr_key(expr.right) .. ')'
  elseif k == 'call' or k == 'tcall' or k == 'method' then
    local args = expr.args
    local name = expr.name
    if args == nil then
      key = k .. ':' .. name .. '()'
    else
      local n = #args
      if n == 0 then
        key = k .. ':' .. name .. '()'
      elseif n == 1 then
        key = k .. ':' .. name .. '(' .. range_expr_key(args[1]) .. ')'
      elseif n == 2 then
        key = k .. ':' .. name .. '(' .. range_expr_key(args[1]) .. ',' ..
          range_expr_key(args[2]) .. ')'
      else
        local parts = {}
        for i = 1, n do parts[i] = range_expr_key(args[i]) end
        key = k .. ':' .. name .. '(' .. table.concat(parts, ',') .. ')'
      end
    end
  elseif k == 'param' then
    key = 'P' .. expr.name
  elseif k == 'prop' then
    key = 'R' .. expr.name
  elseif k == 'hex' then
    key = 'H' .. expr.value
  elseif k == 'list' then
    key = 'A' .. expr.owner .. ':' .. expr.name
  elseif k == 'un' then
    key = 'U' .. expr.op .. '(' .. range_expr_key(expr.value) .. ')'
  elseif k == 'len' then key = '#' .. range_expr_key(expr.value)
  elseif k == 'coalesce' then
    key = 'C(' .. range_expr_key(expr.left) .. ',' .. range_expr_key(expr.right) .. ')'
  elseif k == 'index' then
    key = 'I(' .. range_expr_key(expr.base) .. ',' .. range_expr_key(expr.index) .. ')'
  elseif k == 'bool' then key = 'Q(' .. range_expr_key(expr.value) .. ')'
  elseif k == 'listr' then
    key = 'X(' .. range_expr_key(expr.list) .. ',' .. range_expr_key(expr.idx) .. ')'
  else
    key = tostring(k)
  end
  key_cache[expr] = key
  return key
end

M.range_expr_key = range_expr_key

function M.copy_fact(f)
  if f == nil then return nil end
  local out = { lo = f.lo, hi = f.hi, int = f.int }
  if f.hi_list then
    out.hi_list = { key = f.hi_list.key, offset = f.hi_list.offset, epoch = f.hi_list.epoch }
  end
  return out
end

local copy_fact = M.copy_fact

-- The join of two facts, nil when either side knows nothing.
function M.join_fact(a, b, group_of)
  if a == nil or b == nil then return nil end
  if a == b then return a end
  local out = { int = a.int == true and b.int == true }
  if a.lo and b.lo then out.lo = math.min(a.lo, b.lo) end
  if a.hi and b.hi then out.hi = math.max(a.hi, b.hi) end
  if a.hi_list and b.hi_list then
    local ka, kb = a.hi_list.key, b.hi_list.key
    local same = ka == kb or (group_of ~= nil and group_of[ka] ~= nil and group_of[ka] == group_of[kb])
    if same and a.hi_list.epoch == b.hi_list.epoch then
      out.hi_list = { key = ka, offset = math.max(a.hi_list.offset, b.hi_list.offset),
                      epoch = a.hi_list.epoch }
    end
  end
  return out
end

function M.fact_equal(a, b)
  if a == nil or b == nil then return a == b end
  if a == b then return true end
  if a.lo ~= b.lo or a.hi ~= b.hi or a.int ~= b.int then return false end
  local ha, hb = a.hi_list, b.hi_list
  if (ha == nil) ~= (hb == nil) then return false end
  if ha then
    if ha.key ~= hb.key or ha.offset ~= hb.offset or ha.epoch ~= hb.epoch then return false end
  end
  return true
end

local fact_equal = M.fact_equal

local function fact_num(v)
  if type(v) ~= 'number' or v ~= v or v == math.huge or v == -math.huge then return nil end
  return { lo = v, hi = v, int = (v == math.floor(v)) }
end

-- Whether an expression can only be a whole number at this point.
local function expr_int(expr, state)
  if type(expr) ~= 'table' then return false end
  local k = expr.k
  if k == 'lit' then
    if type(expr.value) == 'number' then
      return expr.value == math.floor(expr.value) and expr.value ~= math.huge and
        expr.value ~= -math.huge
    end
    if type(expr.value) == 'string' then
      local n = js_number(expr.value)
      return n ~= nil and n == math.floor(n) and n ~= math.huge and n ~= -math.huge
    end
    return false
  end
  if k == 'hex' or k == 'len' then return true end
  if k == 'var' then
    local f = state.vars[var_key(expr.owner, expr.name)]
    return f ~= nil and f.int == true
  end
  if k == 'param' then
    local f = state.params[expr.name]
    return f ~= nil and f.int == true
  end
  if k == 'bin' then
    if expr.op == '+' or expr.op == '-' or expr.op == '*' then
      return expr_int(expr.left, state) and expr_int(expr.right, state)
    end
    return false
  end
  if k == 'call' then
    local name = expr.name
    if name == 'round' or name == 'length' or name == 'list_length' or
        name == 'list_index_of' then
      return true
    end
    if name == 'mathop' and #(expr.args or {}) == 2 and expr.args[1].k == 'lit' and
        type(expr.args[1].value) == 'string' then
      local op = mathop_op_cache[expr]
      if op == nil then
        op = string.lower(string.match(expr.args[1].value, '^%s*(.-)%s*$') or '')
        mathop_op_cache[expr] = op
      end
      if op == 'floor' or op == 'ceiling' then return true end
      if op == 'abs' then return expr_int(expr.args[2], state) end
    end
    return false
  end
  return false
end

local function scale_fact(c, f, int)
  if c == 0 then return { lo = 0, hi = 0, int = true } end
  local lo, hi, hi_list
  if c > 0 then
    if f.lo then lo = f.lo * c end
    if f.hi then hi = f.hi * c end
    if f.hi_list and c == 1 then
      hi_list = { key = f.hi_list.key, offset = f.hi_list.offset, epoch = f.hi_list.epoch }
    end
  else
    if f.hi then lo = f.hi * c end
    if f.lo then hi = f.lo * c end
  end
  if lo or hi or hi_list then
    return { lo = lo, hi = hi, hi_list = hi_list, int = int }
  end
  return nil
end

-- The numeric interval and list-length relation an expression has here, or
-- nil when nothing is known about it.
local literal_fact_cache = setmetatable({}, { __mode = 'k' })
local NO_FACT = {}
local function expr_fact(expr, state)
  if type(expr) ~= 'table' then return nil end
  local k = expr.k
  if k == 'lit' then
    local cached = literal_fact_cache[expr]
    if cached ~= nil then
      if cached == NO_FACT then return nil end
      return cached
    end
    local result
    local value = expr.value
    if type(value) == 'number' then
      result = fact_num(value)
    elseif type(value) == 'string' then
      local n = js_number(value)
      if n ~= nil then result = fact_num(n) end
    end
    literal_fact_cache[expr] = result == nil and NO_FACT or result
    return result
  end
  if k == 'hex' then
    local cached = literal_fact_cache[expr]
    if cached ~= nil then return cached end
    local f = fact_num(expr.value)
    if f then f.int = true end
    literal_fact_cache[expr] = f or NO_FACT
    return f
  end
  if k == 'var' then
    return state.vars[var_key(expr.owner, expr.name)]
  end
  if k == 'param' then
    return state.params[expr.name]
  end
  local memo = state._facts
  if memo ~= nil then
    local cached = memo[expr]
    if cached ~= nil then
      if cached == NO_FACT then return nil end
      return cached
    end
  else
    memo = {}
    state._facts = memo
  end
  local result
  if k == 'len' then
    local lkey = list_key_of(expr.value)
    if lkey then
      local exact = state.len_exact[lkey]
      if exact ~= nil then result = { lo = exact, hi = exact, int = true }
      else
        result = { lo = state.len_min[lkey] or 0,
                   hi_list = { key = lkey, offset = 0, epoch = state.epochs[lkey] or 0 }, int = true }
      end
    else
      result = { lo = 0, int = true }
    end
  elseif k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' then
      local a = expr_fact(expr.left, state)
      local b = expr_fact(expr.right, state)
      if a and b then
        local int = a.int == true and b.int == true
        if op == '+' then
          local lo, hi, hi_list
          if a.lo and b.lo then lo = a.lo + b.lo end
          if a.hi and b.hi then hi = a.hi + b.hi end
          if a.hi_list and b.hi then
            hi_list = { key = a.hi_list.key, offset = a.hi_list.offset + b.hi,
                        epoch = a.hi_list.epoch }
          elseif b.hi_list and a.hi then
            hi_list = { key = b.hi_list.key, offset = b.hi_list.offset + a.hi,
                        epoch = b.hi_list.epoch }
          end
          if lo or hi or hi_list then
            result = { lo = lo, hi = hi, hi_list = hi_list, int = int }
          end
        elseif op == '-' then
          local lo, hi, hi_list
          if a.lo and b.hi then lo = a.lo - b.hi end
          if a.hi and b.lo then hi = a.hi - b.lo end
          if a.hi_list and b.lo then
            hi_list = { key = a.hi_list.key, offset = a.hi_list.offset - b.lo,
                        epoch = a.hi_list.epoch }
          end
          if lo or hi or hi_list then
            result = { lo = lo, hi = hi, hi_list = hi_list, int = int }
          end
        else
          if a.lo and a.hi and a.lo == a.hi then result = scale_fact(a.lo, b, int)
          elseif b.lo and b.hi and b.lo == b.hi then result = scale_fact(b.lo, a, int) end
        end
      end
    end
  elseif k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    if name == 'round' and #args == 1 then
      local a = expr_fact(args[1], state)
      local out = { int = true }
      if a then
        if a.lo then out.lo = math.floor(a.lo + 0.5) end
        if a.hi then out.hi = math.floor(a.hi + 0.5) end
        if a.hi_list then
          out.hi_list = { key = a.hi_list.key, offset = math.floor(a.hi_list.offset + 0.5),
                          epoch = a.hi_list.epoch }
        end
      end
      result = out
    elseif name == 'mathop' and #args == 2 and args[1].k == 'lit' and
        type(args[1].value) == 'string' then
      local op = mathop_op_cache[expr]
      if op == nil then
        op = string.lower(string.match(args[1].value, '^%s*(.-)%s*$') or '')
        mathop_op_cache[expr] = op
      end
      if op == 'floor' or op == 'ceiling' then
        local a = expr_fact(args[2], state)
        local out = { int = true }
        if a then
          if a.lo then out.lo = (op == 'floor') and math.floor(a.lo) or math.ceil(a.lo) end
          if a.hi then out.hi = (op == 'floor') and math.floor(a.hi) or math.ceil(a.hi) end
          if a.hi_list then
            local offset = (op == 'floor') and math.floor(a.hi_list.offset) or
              math.ceil(a.hi_list.offset)
            out.hi_list = { key = a.hi_list.key, offset = offset, epoch = a.hi_list.epoch }
          end
        end
        result = out
      elseif op == 'abs' then
        local a = expr_fact(args[2], state)
        local int
        if a then int = a.int == true else int = expr_int(args[2], state) end
        local out = { int = int }
        if a then
          if a.lo and a.lo >= 0 then
            out.lo = a.lo; out.hi = a.hi; out.hi_list = a.hi_list
          elseif a.hi and a.hi <= 0 then
            out.lo = a.hi and -a.hi; out.hi = a.lo and -a.lo
          else
            out.lo = 0
          end
        end
        result = out
      end
    elseif name == 'list_length' or name == 'length' then
      local lkey = name == 'list_length' and list_key_of(args[1]) or nil
      if lkey then
        local exact = state.len_exact[lkey]
        if exact ~= nil then result = { lo = exact, hi = exact, int = true }
        else
          result = { lo = state.len_min[lkey] or 0,
                     hi_list = { key = lkey, offset = 0, epoch = state.epochs[lkey] or 0 }, int = true }
        end
      else
        result = { lo = 0, int = true }
      end
    elseif name == 'list_index_of' then
      local lkey = list_key_of(args[1])
      if lkey then
        result = { lo = 0, hi_list = { key = lkey, offset = 0, epoch = state.epochs[lkey] or 0 },
                   int = true }
      else
        result = { lo = 0, int = true }
      end
    end
  end
  memo[expr] = result == nil and NO_FACT or result
  return result
end

M.expr_fact = expr_fact
M.expr_int = expr_int

-- Whether an index is proven to be a whole number.
function M.expr_is_integer(expr, ctx)
  local state = ctx and ctx.range
  if state then return expr_int(expr, state) end
  return emit_util.integer_shaped(expr)
end

-- Whether an index is proven to be inside the list: at or above 1 and at or
-- below its length.  Returns in_bounds, lo_ok, hi_ok so the emitter can drop
-- each half of a bounds check on its own.
function M.index_bounds(owner, name, idx, ctx)
  local state = ctx and ctx.range
  if not state then return false, false, false end
  local fact = expr_fact(idx, state)
  if not fact then return false, false, false end
  local listkey = var_key(owner, name)
  local lo_ok = fact.lo ~= nil and fact.lo >= 1
  local hi_ok = false
  local hl = fact.hi_list
  if hl and hl.offset <= 0 and hl.epoch == (state.epochs[hl.key] or 0) then
    local groups = M.active_list_groups
    if hl.key == listkey or (groups and groups[hl.key] ~= nil and groups[hl.key] == groups[listkey]) then
      hi_ok = true
    end
  end
  if not hi_ok and fact.hi ~= nil then
    local exact = state.len_exact[listkey]
    if exact ~= nil and fact.hi <= exact then hi_ok = true end
    local minlen = state.len_min[listkey]
    if minlen ~= nil and fact.hi <= minlen then hi_ok = true end
  end
  return lo_ok and hi_ok, lo_ok, hi_ok
end

-- Whether a list read is proven to land on a real item of a list whose items
-- are all numbers (or numeric strings), so the read needs no fallback and its
-- value is a number.
function M.read_is_number(expr, ctx)
  if type(expr) ~= 'table' or expr.k ~= 'listr' then return false end
  local owner, name = expr.list.owner, expr.list.name
  if not (S.list_is_number(owner, name) or S.list_is_numeric(owner, name)) then return false end
  return (M.index_bounds(owner, name, expr.idx, ctx))
end

emit_util.range_read_is_number = M.read_is_number

-- Whether a list read can only yield a finite value: every item of the list
-- is finite, and a missing item reads as 0 or the empty string.
function M.read_is_finite(expr, ctx)
  if type(expr) ~= 'table' or expr.k ~= 'listr' then return false end
  return emit_util.list_is_finite(expr.list.owner, expr.list.name)
end

emit_util.range_read_is_finite = M.read_is_finite

-- Whether an expression is a finite number at one statement of the range
-- state: its interval is bounded, or it is a read of a finite list.
function M.expr_is_finite_at(expr, state)
  if not state then return false end
  local f = expr_fact(expr, state)
  if f and f.lo and f.hi then return true end
  return M.read_is_finite(expr, { range = state })
end

return M
