-- Condition refinement for the list range analysis: bound application and
-- branch-state refinement for comparisons and boolean conditions.

local types = require("s2l_types")
local constant_number = types.constant_number
local facts = require("s2l_range_facts")
local copy_fact = facts.copy_fact

local M = {}

local COMPARE_OP = { gt = '>', lt = '<', eq = '==', not_eq = '~=', le = '<=', ge = '>=' }
local FLIP_OP = { ['>'] = '<', ['<'] = '>', ['>='] = '<=', ['<='] = '>=' }
local NEGATE_OP = { ['>'] = '<=', ['>='] = '<', ['<'] = '>=', ['<='] = '>',
                    ['=='] = '~=', ['~='] = '==' }

local function flip_op(o) return FLIP_OP[o] or o end
local function negate_op(o) return NEGATE_OP[o] or o end

function M.new(env)
  local copy_state = env.copy_state
  local join_state = env.join_state
  local own_vars = env.own_vars

  local function apply_bound(target_state, var_expr, cmp_op, bound_expr)
    if type(var_expr) ~= 'table' or var_expr.k ~= 'var' then return end
    local key = var_expr.owner .. '\0' .. var_expr.name
    local fact = target_state.vars[key]
    local is_int = fact ~= nil and fact.int == true
    local bound_num = constant_number(bound_expr)
    local bound_list = nil
    if type(bound_expr) == 'table' and bound_expr.k == 'len' and bound_expr.value.k == 'list' then
      bound_list = bound_expr.value.owner .. '\0' .. bound_expr.value.name
    end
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
      own_vars(target_state)[key] = fact
    elseif mutate then
      fact = copy_fact(fact)
      own_vars(target_state)[key] = fact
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
      if want == 'then' then return copy_state(state), nil end
      if want == 'else' then return nil, copy_state(state) end
      return copy_state(state), copy_state(state)
    end
    local k = cond.k
    if k == 'bool' then return refine_cond(cond.value, state, want) end
    if k == 'un' and cond.op == 'not' then
      if want == 'then' then
        local _, e = refine_cond(cond.value, state, 'else')
        return e, nil
      elseif want == 'else' then
        local t = refine_cond(cond.value, state, 'then')
        return nil, t
      end
      local t, e = refine_cond(cond.value, state)
      return e, t
    end
    if k == 'bin' and cond.op == 'and' then
      if want == 'then' then
        local t1 = refine_cond(cond.left, state, 'then')
        local t2 = refine_cond(cond.right, t1, 'then')
        return t2, nil
      elseif want == 'else' then
        local _, e1 = refine_cond(cond.left, state, 'else')
        local _, e2 = refine_cond(cond.right, state, 'else')
        return nil, join_state(e1, e2)
      end
      local t1, e1 = refine_cond(cond.left, state)
      local t2, e2 = refine_cond(cond.right, t1)
      if t1 ~= state then
        local _, e2b = refine_cond(cond.right, state)
        e2 = e2b
      end
      return t2, join_state(e1, e2)
    end
    if k == 'bin' and cond.op == 'or' then
      if want == 'then' then
        local t1 = refine_cond(cond.left, state, 'then')
        local _, t2 = refine_cond(cond.right, state, 'else')
        return join_state(t1, t2), nil
      elseif want == 'else' then
        local _, e1 = refine_cond(cond.left, state, 'else')
        local _, e2 = refine_cond(cond.right, e1, 'else')
        return nil, e2
      end
      local t1, e1 = refine_cond(cond.left, state)
      local _, t2_else = refine_cond(cond.right, state)
      local t2 = t2_else
      local e2
      if e1 == state then
        e2 = t2_else
      else
        local _, e2b = refine_cond(cond.right, e1)
        e2 = e2b
      end
      return join_state(t1, t2), e2
    end
    local op, left, right
    if k == 'bin' and (cond.op == '>' or cond.op == '<' or cond.op == '==' or
        cond.op == '~=' or cond.op == '<=' or cond.op == '>=') then
      op, left, right = cond.op, cond.left, cond.right
    elseif k == 'call' and #(cond.args or {}) == 2 then
      op = COMPARE_OP[cond.name]
      if op then left, right = cond.args[1], cond.args[2] end
    end
    if not op then
      if want == 'then' then return copy_state(state), nil end
      if want == 'else' then return nil, copy_state(state) end
      return copy_state(state), copy_state(state)
    end
    local left_is_var = type(left) == 'table' and left.k == 'var'
    local right_is_var = type(right) == 'table' and right.k == 'var'
    if not left_is_var and not right_is_var then
      if want == 'then' then return copy_state(state), nil end
      if want == 'else' then return nil, copy_state(state) end
      return copy_state(state), copy_state(state)
    end
    if want == 'then' then
      local then_state = copy_state(state)
      if left_is_var then apply_bound(then_state, left, op, right) end
      if right_is_var then apply_bound(then_state, right, flip_op(op), left) end
      return then_state, nil
    elseif want == 'else' then
      local else_state = copy_state(state)
      if left_is_var then apply_bound(else_state, left, negate_op(op), right) end
      if right_is_var then apply_bound(else_state, right, flip_op(negate_op(op)), left) end
      return nil, else_state
    end
    local then_state = copy_state(state)
    local else_state = copy_state(state)
    if left_is_var then
      apply_bound(then_state, left, op, right)
      apply_bound(else_state, left, negate_op(op), right)
    end
    if right_is_var then
      apply_bound(then_state, right, flip_op(op), left)
      apply_bound(else_state, right, flip_op(negate_op(op)), left)
    end
    return then_state, else_state
  end

  return refine_cond
end

return M
