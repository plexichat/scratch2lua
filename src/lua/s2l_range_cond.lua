-- Condition refinement for the list range analysis: bound application and
-- branch-state refinement for comparisons and boolean conditions.

local types = require("s2l_types")
local constant_number = types.constant_number
local facts = require("s2l_range_facts")
local copy_fact = facts.copy_fact
local var_key = facts.var_key

local M = {}

local COMPARE_OP = { gt = '>', lt = '<', eq = '==', not_eq = '~=', le = '<=', ge = '>=' }
local FLIP_OP = { ['>'] = '<', ['<'] = '>', ['>='] = '<=', ['<='] = '>=' }
local NEGATE_OP = { ['>'] = '<=', ['>='] = '<', ['<'] = '>=', ['<='] = '>',
                    ['=='] = '~=', ['~='] = '==' }

local function flip_op(o) return FLIP_OP[o] or o end
local function negate_op(o) return NEGATE_OP[o] or o end

local function bound_info(bound_expr)
  local bound_num = constant_number(bound_expr)
  if bound_num ~= nil then return bound_num, nil end
  if type(bound_expr) == 'table' and bound_expr.k == 'len' and bound_expr.value.k == 'list' then
    return nil, var_key(bound_expr.value.owner, bound_expr.value.name)
  end
  return nil, nil
end

local function bound_changes(state, key, cmp_op, bound_num, bound_list)
  local fact = state.vars[key]
  if fact == nil then return true end
  local is_int = fact.int == true
  if bound_num ~= nil then
    if cmp_op == '>=' or cmp_op == '<=' then return true end
    return (cmp_op == '>' or cmp_op == '<' or cmp_op == '==') and is_int
  end
  if bound_list ~= nil then
    return cmp_op == '<=' or (cmp_op == '<' and is_int)
  end
  return false
end

local cond_cache = setmetatable({}, { __mode = 'k' })
local NO_REFINE = { t = 0 }

local function cond_info(cond)
  local info = cond_cache[cond]
  if info ~= nil then return info end
  local k = cond.k
  if k == 'bool' then
    info = { t = 1, v = cond.value }
  elseif k == 'un' and cond.op == 'not' then
    info = { t = 2, v = cond.value }
  elseif k == 'bin' and cond.op == 'and' then
    info = { t = 3, l = cond.left, r = cond.right }
  elseif k == 'bin' and cond.op == 'or' then
    info = { t = 4, l = cond.left, r = cond.right }
  else
    local op, left, right
    if k == 'bin' and (cond.op == '>' or cond.op == '<' or cond.op == '==' or
        cond.op == '~=' or cond.op == '<=' or cond.op == '>=') then
      op, left, right = cond.op, cond.left, cond.right
    elseif k == 'call' and #(cond.args or {}) == 2 then
      op = COMPARE_OP[cond.name]
      if op then left, right = cond.args[1], cond.args[2] end
    end
    if not op then
      info = NO_REFINE
    else
      local left_is_var = type(left) == 'table' and left.k == 'var'
      local right_is_var = type(right) == 'table' and right.k == 'var'
      if not left_is_var and not right_is_var then
        info = NO_REFINE
      else
        local left_key, right_key
        if left_is_var then left_key = var_key(left.owner, left.name) end
        if right_is_var then right_key = var_key(right.owner, right.name) end
        local left_num, left_list, right_num, right_list
        if right_is_var and not left_is_var then left_num, left_list = bound_info(left) end
        if left_is_var and not right_is_var then right_num, right_list = bound_info(right) end
        local nop = negate_op(op)
        info = { t = 5, op = op, lv = left_is_var, rv = right_is_var,
                 lk = left_key, rk = right_key,
                 ln = left_num, ll = left_list, rn = right_num, rl = right_list,
                 fop = flip_op(op), nop = nop, fnop = flip_op(nop) }
      end
    end
  end
  cond_cache[cond] = info
  return info
end

function M.new(env)
  local copy_state_vars = env.copy_state_vars
  local join_state = env.join_state

  local function join_same(a, b)
    if a == b then return a end
    return join_state(a, b)
  end

  local function apply_bound(target_state, key, cmp_op, bound_num, bound_list)
    local vars = target_state.vars
    local fact = vars[key]
    local is_int = fact ~= nil and fact.int == true
    local mutate = false
    if bound_num ~= nil then
      if cmp_op == '>=' or cmp_op == '<=' then
        mutate = true
      elseif (cmp_op == '>' or cmp_op == '<' or cmp_op == '==') and is_int then
        mutate = true
      end
    elseif bound_list ~= nil then
      if cmp_op == '<=' or (cmp_op == '<' and is_int) then mutate = true end
    end
    if fact == nil then
      fact = { int = false }
      vars[key] = fact
    elseif mutate then
      fact = copy_fact(fact)
      vars[key] = fact
    end
    if not mutate then return end
    if bound_num ~= nil then
      if cmp_op == '>' then
        local v = math.floor(bound_num) + 1
        if fact.lo == nil or v > fact.lo then fact.lo = v end
      elseif cmp_op == '>=' then
        local v = is_int and math.ceil(bound_num) or bound_num
        if fact.lo == nil or v > fact.lo then fact.lo = v end
      elseif cmp_op == '<' then
        local v = math.ceil(bound_num) - 1
        if fact.hi == nil or v < fact.hi then fact.hi = v end
      elseif cmp_op == '<=' then
        local v = is_int and math.floor(bound_num) or bound_num
        if fact.hi == nil or v < fact.hi then fact.hi = v end
      elseif cmp_op == '==' then
        local lo = math.ceil(bound_num)
        if fact.lo == nil or lo > fact.lo then fact.lo = lo end
        local hi = math.floor(bound_num)
        if fact.hi == nil or hi < fact.hi then fact.hi = hi end
      end
    else
      local offset = cmp_op == '<=' and 0 or -1
      local epoch = target_state.epochs[bound_list] or 0
      local existing = fact.hi_list
      if existing == nil or existing.epoch ~= epoch or existing.key ~= bound_list then
        fact.hi_list = { key = bound_list, offset = offset, epoch = epoch }
      elseif offset < existing.offset then
        existing.offset = offset
      end
    end
  end

  local function refine_cond(cond, state, want)
    want = want or 'both'
    if type(cond) ~= 'table' then
      if want == 'then' then return state, nil end
      if want == 'else' then return nil, state end
      return state, state
    end
    local info = cond_cache[cond]
    if info == nil then info = cond_info(cond) end
    local t = info.t
    if t == 0 then
      if want == 'then' then return state, nil end
      if want == 'else' then return nil, state end
      return state, state
    end
    if t == 1 then return refine_cond(info.v, state, want) end
    if t == 2 then
      if want == 'then' then
        local _, e = refine_cond(info.v, state, 'else')
        return e, nil
      elseif want == 'else' then
        local t = refine_cond(info.v, state, 'then')
        return nil, t
      end
      local t, e = refine_cond(info.v, state)
      return e, t
    end
    if t == 3 then
      local left, right = info.l, info.r
      if want == 'then' then
        local t1 = refine_cond(left, state, 'then')
        local t2 = refine_cond(right, t1, 'then')
        return t2, nil
      elseif want == 'else' then
        local _, e1 = refine_cond(left, state, 'else')
        local _, e2 = refine_cond(right, state, 'else')
        return nil, join_same(e1, e2)
      end
      local t1, e1 = refine_cond(left, state)
      local t2, e2 = refine_cond(right, t1)
      if t1 ~= state then
        local _, e2b = refine_cond(right, state)
        e2 = e2b
      end
      return t2, join_same(e1, e2)
    end
    if t == 4 then
      local left, right = info.l, info.r
      if want == 'then' then
        local t1 = refine_cond(left, state, 'then')
        local _, t2 = refine_cond(right, state, 'else')
        return join_same(t1, t2), nil
      elseif want == 'else' then
        local _, e1 = refine_cond(left, state, 'else')
        local _, e2 = refine_cond(right, e1, 'else')
        return nil, e2
      end
      local t1, e1 = refine_cond(left, state)
      local _, t2 = refine_cond(right, state)
      local e2
      if e1 == state then
        e2 = t2
      else
        local _, e2b = refine_cond(right, e1)
        e2 = e2b
      end
      return join_same(t1, t2), e2
    end
    local op = info.op
    local left_is_var, right_is_var = info.lv, info.rv
    local left_key, right_key = info.lk, info.rk
    local left_num, left_list = info.ln, info.ll
    local right_num, right_list = info.rn, info.rl
    local fop, nop, fnop = info.fop, info.nop, info.fnop
    if want == 'then' then
      if not ((left_is_var and bound_changes(state, left_key, op, right_num, right_list)) or
          (right_is_var and bound_changes(state, right_key, fop, left_num, left_list))) then
        return state, nil
      end
      local then_state = copy_state_vars(state)
      if left_is_var then apply_bound(then_state, left_key, op, right_num, right_list) end
      if right_is_var then apply_bound(then_state, right_key, fop, left_num, left_list) end
      return then_state, nil
    elseif want == 'else' then
      if not ((left_is_var and bound_changes(state, left_key, nop, right_num, right_list)) or
          (right_is_var and bound_changes(state, right_key, fnop, left_num, left_list))) then
        return nil, state
      end
      local else_state = copy_state_vars(state)
      if left_is_var then apply_bound(else_state, left_key, nop, right_num, right_list) end
      if right_is_var then apply_bound(else_state, right_key, fnop, left_num, left_list) end
      return nil, else_state
    end
    local then_changes = (left_is_var and bound_changes(state, left_key, op, right_num, right_list)) or
      (right_is_var and bound_changes(state, right_key, fop, left_num, left_list))
    local else_changes = (left_is_var and bound_changes(state, left_key, nop, right_num, right_list)) or
      (right_is_var and bound_changes(state, right_key, fnop, left_num, left_list))
    if not then_changes and not else_changes then return state, state end
    local then_state = then_changes and copy_state_vars(state) or state
    local else_state = else_changes and copy_state_vars(state) or state
    if then_changes then
      if left_is_var then apply_bound(then_state, left_key, op, right_num, right_list) end
      if right_is_var then apply_bound(then_state, right_key, fop, left_num, left_list) end
    end
    if else_changes then
      if left_is_var then apply_bound(else_state, left_key, nop, right_num, right_list) end
      if right_is_var then apply_bound(else_state, right_key, fnop, left_num, left_list) end
    end
    return then_state, else_state
  end

  return refine_cond
end

return M
