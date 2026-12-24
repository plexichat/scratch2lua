-- Statement and loop flow for the list range analysis: condition refinement,
-- loop fixpoints, and the state transition of every statement kind.

local S = require("s2l_state")
local emit_util = S.emit_util
local types = require("s2l_types")
local constant_number = types.constant_number
local facts = require("s2l_range_facts")
local copy_fact = facts.copy_fact
local list_key_of = facts.list_key_of
local range_expr_key = facts.range_expr_key
local fact_equal = facts.fact_equal

local M = {}

local SAFE_CALLS = {
  num = true, gt = true, lt = true, eq = true, not_eq = true, le = true, ge = true,
  join = true, contains = true, list_item = true, list_set = true, list_replace = true,
  list_index_of = true, list_length = true, list_contains = true, list_contents = true,
  length = true, letter_of = true, random = true, sin = true, cos = true, tan = true,
  asin = true, acos = true, atan = true, abs = true, floor = true, ceiling = true,
  sqrt = true, ln = true, log = true, mathop = true, round = true, key_pressed = true,
  mouse_down = true, mouse_x = true, mouse_y = true, timer = true, loudness = true,
  current = true, days_since_2000 = true, answer = true, username = true,
  distance_to = true, touching = true, touching_color = true, color_touching_color = true,
  bool = true, and_ = true, or_ = true, not_ = true, add = true, sub = true, mul = true,
  div = true, mod = true, reset_timer = true, pen_clear = true, pen_down = true,
  pen_up = true, set_pen_color = true, set_pen_size = true, change_pen_size = true,
  set_pen_color_param = true, change_pen_color_param = true, set_pen_shade = true,
  change_pen_shade = true, set_pen_hue = true, change_pen_hue = true, stamp = true,
  show = true, hide = true, say = true, think = true, switch_costume = true,
  next_costume = true, switch_backdrop = true, next_backdrop = true, set_size = true,
  change_size = true, set_effect = true, change_effect = true, clear_graphic_effects = true,
  go_to_front_back = true, go_forward_backward = true, play_sound = true,
  stop_all_sounds = true, set_volume = true, change_volume = true, set_sound_effect = true,
  clear_sound_effects = true, set_rotation_style = true, point_in_direction = true,
  point_towards = true, move = true, turn_right = true, turn_left = true,
  bounce_on_edge = true, glide_to = true, glide_to_xy = true, set_x = true, set_y = true,
  change_x = true, change_y = true, goto_xy = true, goto_ = true,
}

local THREAD_CALLS = {
  broadcast = true, broadcast_and_wait = true, wait = true, wait_until = true,
  yield = true, create_clone = true, delete_clone = true, stop_other_scripts = true,
  stop_all = true, stop_this_script = true, ask_and_wait = true,
}

-- One analysis engine per target.  `config` carries the target's list groups,
-- local list keys and per-procedure mutation/write summaries.
function M.engine(config)
  local group_of = config.group_of
  local local_keys = config.local_keys
  local proc_mut = config.proc_mut
  local proc_writes = config.proc_writes
  local expr_fact = facts.expr_fact

  local engine = {}

  local function own_epochs(state)
    if state._own_epochs == false then
      local t = {}
      for k, v in pairs(state.epochs) do t[k] = v end
      state.epochs = t
      state._own_epochs = true
    end
    return state.epochs
  end

  local function own_len_min(state)
    if state._own_len_min == false then
      local t = {}
      for k, v in pairs(state.len_min) do t[k] = v end
      state.len_min = t
      state._own_len_min = true
    end
    return state.len_min
  end

  local function own_len_exact(state)
    if state._own_len_exact == false then
      local t = {}
      for k, v in pairs(state.len_exact) do t[k] = v end
      state.len_exact = t
      state._own_len_exact = true
    end
    return state.len_exact
  end

  local function own_vars(state)
    if state._own_vars == false then
      local t = {}
      for k, v in pairs(state.vars) do t[k] = v end
      state.vars = t
      state._own_vars = true
    end
    return state.vars
  end

  local function own_params(state)
    if state._own_params == false then
      local t = {}
      for k, v in pairs(state.params) do t[k] = v end
      state.params = t
      state._own_params = true
    end
    return state.params
  end

  local function own_exprs(state)
    if state._own_exprs == false then
      local t = {}
      for k, v in pairs(state.exprs) do t[k] = v end
      state.exprs = t
      state._own_exprs = true
    end
    return state.exprs
  end

  local function copy_state(s)
    return { vars = s.vars, params = s.params, exprs = s.exprs,
             epochs = s.epochs, len_min = s.len_min, len_exact = s.len_exact,
             _own_vars = false, _own_params = false, _own_exprs = false,
             _own_epochs = false, _own_len_min = false, _own_len_exact = false }
  end

  local function join_fact(a, b)
    return facts.join_fact(a, b, group_of)
  end

  local function join_state(a, b)
    local out = {}
    if a.vars == b.vars then
      out.vars = a.vars
      out._own_vars = false
    else
      out.vars = {}
      out._own_vars = true
      for k, fa in pairs(a.vars) do
        local fb = b.vars[k]
        if fb then
          if fa == fb or fact_equal(fa, fb) then
            out.vars[k] = fa
          else
            local f = join_fact(fa, fb)
            if f then out.vars[k] = f end
          end
        end
      end
    end
    if a.epochs == b.epochs then
      out.epochs = a.epochs
      out._own_epochs = false
    else
      out.epochs = {}
      out._own_epochs = true
      for k, va in pairs(a.epochs) do out.epochs[k] = math.max(va, b.epochs[k] or 0) end
      for k, vb in pairs(b.epochs) do if out.epochs[k] == nil then out.epochs[k] = vb end end
    end
    if a.len_min == b.len_min then
      out.len_min = a.len_min
      out._own_len_min = false
    else
      out.len_min = {}
      out._own_len_min = true
      for k, va in pairs(a.len_min) do out.len_min[k] = math.min(va, b.len_min[k] or 0) end
    end
    if a.len_exact == b.len_exact then
      out.len_exact = a.len_exact
      out._own_len_exact = false
    else
      out.len_exact = {}
      out._own_len_exact = true
      for k, va in pairs(a.len_exact) do
        if b.len_exact[k] == va then out.len_exact[k] = va end
      end
    end
    if a.params == b.params then
      out.params = a.params
      out._own_params = false
    else
      out.params = {}
      out._own_params = true
      for k, fa in pairs(a.params) do
        local fb = b.params[k]
        if fb then
          if fa == fb or fact_equal(fa, fb) then
            out.params[k] = fa
          else
            local f = join_fact(fa, fb)
            if f then out.params[k] = f end
          end
        end
      end
    end
    if a.exprs == b.exprs then
      out.exprs = a.exprs
      out._own_exprs = false
    else
      out.exprs = {}
      out._own_exprs = true
      for k, ea in pairs(a.exprs) do
        local eb = b.exprs[k]
        if eb and (ea == eb or range_expr_key(ea) == range_expr_key(eb)) then
          out.exprs[k] = ea
        end
      end
    end
    return out
  end

  local function bump_list(state, key)
    local epochs = own_epochs(state)
    local group = group_of[key]
    if group then
      for _, k in ipairs(group) do epochs[k] = (epochs[k] or 0) + 1 end
    else
      epochs[key] = (epochs[key] or 0) + 1
    end
  end

  local function set_len_min(state, key, value)
    local len_min = own_len_min(state)
    local group = group_of[key]
    if group then
      for _, k in ipairs(group) do len_min[k] = value end
    else
      len_min[key] = value
    end
  end

  local function grow_len_min(state, key)
    local len_min = own_len_min(state)
    local group = group_of[key]
    if group then
      for _, k in ipairs(group) do
        local m = len_min[k] or 0
        len_min[k] = math.min(200000, m + 1)
      end
    else
      len_min[key] = math.min(200000, (len_min[key] or 0) + 1)
    end
  end

  local COMPARE_OP = { gt = '>', lt = '<', eq = '==', not_eq = '~=', le = '<=', ge = '>=' }
  local FLIP_OP = { ['>'] = '<', ['<'] = '>', ['>='] = '<=', ['<='] = '>=' }
  local NEGATE_OP = { ['>'] = '<=', ['>='] = '<', ['<'] = '>=', ['<='] = '>',
                      ['=='] = '~=', ['~='] = '==' }

  local function flip_op(o) return FLIP_OP[o] or o end
  local function negate_op(o) return NEGATE_OP[o] or o end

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

  local call_sites = {}
  local function record_call(callee_key, args, state)
    local sites = call_sites[callee_key]
    if not sites then sites = {}; call_sites[callee_key] = sites end
    for i, arg in ipairs(args or {}) do
      local list = sites[i]
      if not list then list = {}; sites[i] = list end
      local fact = expr_fact(arg, state)
      if fact and fact.hi_list then
        fact = copy_fact(fact)
        fact.hi_list.epoch = 0
      end
      list[#list + 1] = fact
    end
  end

  local function invalidate_writes(state, writes)
    if writes == nil or writes.all then
      state.vars = {}
      state.exprs = {}
      state._own_vars = true
      state._own_exprs = true
    else
      local vars = own_vars(state)
      local exprs = own_exprs(state)
      for name in pairs(writes.locals or {}) do
        vars['local\0' .. name] = nil
        exprs['local\0' .. name] = nil
      end
      for name in pairs(writes.globals or {}) do
        vars['global\0' .. name] = nil
        exprs['global\0' .. name] = nil
      end
    end
  end

  local function invalidate_mutations(state, mut)
    if mut == nil or mut.unknown then
      local epochs = own_epochs(state)
      local len_min = own_len_min(state)
      local len_exact = state.len_exact
      local has_len_exact = next(len_exact) ~= nil
      if has_len_exact then len_exact = own_len_exact(state) end
      local n = #local_keys
      for i = 1, n do
        local k = local_keys[i]
        epochs[k] = (epochs[k] or 0) + 1
        len_min[k] = 0
        if has_len_exact then len_exact[k] = nil end
      end
    else
      local lists = mut.lists
      if lists ~= nil and next(lists) ~= nil then
        local len_exact = own_len_exact(state)
        for lkey in pairs(lists) do
          bump_list(state, lkey)
          set_len_min(state, lkey, 0)
          local group = group_of[lkey]
          if group then
            for _, k in ipairs(group) do len_exact[k] = nil end
          else
            len_exact[lkey] = nil
          end
        end
      end
    end
  end

  -- A write to index `idx` of a list proves the list reaches that far, and
  -- perhaps that the index stays at or above 1.
  local function refine_index_state(state, idx, owner, name)
    local out = copy_state(state)
    local lkey = owner .. '\0' .. name
    local epoch = out.epochs[lkey] or 0
    local function apply(fact)
      if fact == nil then
        fact = { int = false }
      else
        fact = copy_fact(fact)
      end
      if fact.lo == nil or fact.lo < 1 then fact.lo = 1 end
      if fact.hi_list == nil or fact.hi_list.epoch ~= epoch or fact.hi_list.key ~= lkey then
        fact.hi_list = { key = lkey, offset = 0, epoch = epoch }
      elseif fact.hi_list.offset > 0 then
        fact.hi_list.offset = 0
      end
      return fact
    end
    if type(idx) == 'table' and idx.k == 'var' then
      local key = idx.owner .. '\0' .. idx.name
      local vars = own_vars(out)
      vars[key] = apply(vars[key])
    elseif type(idx) == 'table' and idx.k == 'param' then
      local params = own_params(out)
      params[idx.name] = apply(params[idx.name])
    elseif type(idx) == 'table' and idx.k == 'lit' then
      local k = emit_util.integer_literal(idx)
      if k ~= nil and k >= 1 then
        local len_min = own_len_min(out)
        local group = group_of[lkey]
        if group then
          for _, gk in ipairs(group) do
            len_min[gk] = math.max(len_min[gk] or 0, k)
          end
        else
          len_min[lkey] = math.max(len_min[lkey] or 0, k)
        end
      end
    end
    return out
  end

  -- The upper bound of the counter a repeat loop drives: from the counter's
  -- start value and the loop count, in numbers and in list lengths.
  local function loop_counter_upper(init_expr, init_fact, count_expr, state)
    local hi, hi_list
    local count_fact = expr_fact(count_expr, state)
    local count_hi = count_fact and count_fact.hi
    local count_hi_list = count_fact and count_fact.hi_list
    local init_hi = init_fact.hi
    local init_hi_list = init_fact.hi_list
    if init_hi and count_hi then hi = init_hi + count_hi - 1 end
    if init_hi_list and count_hi then
      hi_list = { key = init_hi_list.key, offset = init_hi_list.offset + count_hi - 1,
                  epoch = init_hi_list.epoch }
    elseif count_hi_list and init_hi then
      hi_list = { key = count_hi_list.key, offset = count_hi_list.offset + init_hi - 1,
                  epoch = count_hi_list.epoch }
    end
    local function var_plus(e)
      if type(e) ~= 'table' then return nil end
      if e.k == 'var' then return e.owner .. '\0' .. e.name, 0 end
      if e.k == 'bin' and (e.op == '+' or e.op == '-') then
        if type(e.left) == 'table' and e.left.k == 'var' then
          local c = constant_number(e.right)
          if c ~= nil then return e.left.owner .. '\0' .. e.left.name, (e.op == '+' and c or -c) end
        elseif e.op == '+' and type(e.right) == 'table' and e.right.k == 'var' then
          local c = constant_number(e.left)
          if c ~= nil then return e.right.owner .. '\0' .. e.right.name, c end
        end
      end
      return nil
    end
    local function len_minus(e)
      if type(e) ~= 'table' then return nil end
      local function len_of(x)
        if type(x) == 'table' and x.k == 'len' and type(x.value) == 'table' and
            x.value.k == 'list' then
          return x.value.owner .. '\0' .. x.value.name
        end
        return nil
      end
      if e.k == 'len' then
        local lk = len_of(e)
        if lk then return lk, nil, 0 end
        return nil
      end
      if e.k ~= 'bin' then return nil end
      if e.op == '-' then
        local lk = len_of(e.left)
        if lk then
          local vk, k2 = var_plus(e.right)
          if vk then return lk, vk, -k2 end
          local c = constant_number(e.right)
          if c ~= nil then return lk, nil, -c end
        end
      elseif e.op == '+' then
        local lk = len_of(e.left)
        if lk then
          local c = constant_number(e.right)
          if c ~= nil then return lk, nil, c end
        end
        local lk2 = len_of(e.right)
        if lk2 then
          local c = constant_number(e.left)
          if c ~= nil then return lk2, nil, c end
        end
      end
      return nil
    end
    local lk, vk, k2 = len_minus(count_expr)
    if lk then
      local epoch = state.epochs[lk] or 0
      local init_vk, init_k = var_plus(init_expr)
      if init_vk and vk and init_vk == vk then
        hi_list = { key = lk, offset = init_k + k2 - 1, epoch = epoch }
      elseif vk == nil and init_fact.lo and init_fact.lo == init_fact.hi then
        hi_list = { key = lk, offset = init_fact.lo + k2 - 1, epoch = epoch }
      elseif vk ~= nil and init_fact.lo and init_fact.lo == init_fact.hi then
        local xf = state.vars[vk]
        if xf and xf.lo then
          hi_list = { key = lk, offset = init_fact.lo - xf.lo + k2 - 1, epoch = epoch }
        end
      elseif init_vk and vk == nil then
        local xf = state.vars[init_vk]
        if xf and xf.hi then
          hi_list = { key = lk, offset = xf.hi + init_k + k2 - 1, epoch = epoch }
        end
      end
    end
    return hi, hi_list
  end

  local function state_equal(a, b)
    if a.vars ~= b.vars then
      for k, f in pairs(a.vars) do if not fact_equal(f, b.vars[k]) then return false end end
      for k in pairs(b.vars) do if a.vars[k] == nil then return false end end
    end
    if a.params ~= b.params then
      for k, f in pairs(a.params) do if not fact_equal(f, b.params[k]) then return false end end
      for k in pairs(b.params) do if a.params[k] == nil then return false end end
    end
    if a.len_min ~= b.len_min then
      for k, v in pairs(a.len_min) do if b.len_min[k] ~= v then return false end end
      for k in pairs(b.len_min) do if a.len_min[k] == nil then return false end end
    end
    if a.len_exact ~= b.len_exact then
      for k, v in pairs(a.len_exact) do if b.len_exact[k] ~= v then return false end end
      for k in pairs(b.len_exact) do if a.len_exact[k] == nil then return false end end
    end
    if a.epochs ~= b.epochs then
      for k, v in pairs(a.epochs) do if b.epochs[k] ~= v then return false end end
      for k in pairs(b.epochs) do if a.epochs[k] == nil then return false end end
    end
    if a.exprs ~= b.exprs then
      for k, e in pairs(a.exprs) do
        local eb = b.exprs[k]
        if eb == nil or range_expr_key(e) ~= range_expr_key(eb) then return false end
      end
      for k in pairs(b.exprs) do if a.exprs[k] == nil then return false end end
    end
    return true
  end

  local mutation_cache = setmetatable({}, { __mode = 'k' })
  local repeat_counter_cache = setmetatable({}, { __mode = 'k' })

  local function body_mutations(body)
    local cached = mutation_cache[body]
    if cached then return cached end
    local mut = { lists = {}, unknown = false }
    local function add_list(node)
      local lkey = list_key_of(node)
      if lkey then mut.lists[lkey] = true else mut.unknown = true end
    end
    local walk
    local function walk_body(list)
      for _, stmt in ipairs(list or {}) do walk(stmt) end
    end
    walk = function(node)
      if type(node) ~= 'table' then return end
      local k = node.k
      if k == 'call' or k == 'tcall' or k == 'method' then
        local name = node.name
        local args = node.args or {}
        if name == 'list_add' or name == 'list_insert' or name == 'list_delete' or
            name == 'list_remove' or name == 'list_delete_all' or
            (k == 'tcall' and (name == 'insert' or name == 'remove')) then
          add_list(args[1])
        elseif not SAFE_CALLS[name] then
          mut.unknown = true
        end
      elseif k == 'callproc' then
        local pm = proc_mut[node.key]
        if pm == nil or pm.unknown then
          mut.unknown = true
        else
          for lkey in pairs(pm.lists or {}) do mut.lists[lkey] = true end
        end
      end
      if k == 'if' then
        walk_body(node.body)
        walk_body(node.orelse)
      elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or
          k == 'foreach' then
        walk_body(node.body)
      end
    end
    walk_body(body)
    mutation_cache[body] = mut
    return mut
  end

  local analyze_body, analyze_stmt

  local function loop_fixpoint(state, body, cond, mode, setup)
    local mut = body_mutations(body)
    local entry = copy_state(state)
    local has_mutations = mut.unknown or next(mut.lists) ~= nil
    local max_epochs = has_mutations and {} or nil
    local converged = false
    local note_epochs, normalize_epochs, bump
    if has_mutations then
      note_epochs = function(st)
        if mut.unknown then
          for _, k in ipairs(local_keys) do
            local e = st.epochs[k] or 0
            if e > (max_epochs[k] or 0) then max_epochs[k] = e end
          end
        else
          for k in pairs(mut.lists) do
            local e = st.epochs[k] or 0
            if e > (max_epochs[k] or 0) then max_epochs[k] = e end
          end
        end
      end
      normalize_epochs = function(st)
        local epochs = own_epochs(st)
        if mut.unknown then
          for _, k in ipairs(local_keys) do epochs[k] = entry.epochs[k] or state.epochs[k] end
        else
          for k in pairs(mut.lists) do epochs[k] = entry.epochs[k] or state.epochs[k] end
        end
      end
      bump = function(k)
        local epochs = own_epochs(entry)
        local len_exact = own_len_exact(entry)
        local e = epochs[k] or state.epochs[k] or 0
        local m = max_epochs[k] or e
        if m < e then m = e end
        epochs[k] = m + 1
        len_exact[k] = nil
      end
    end
    for _ = 1, 8 do
      local body_in = copy_state(entry)
      if setup then setup(body_in) end
      if mode == 'while' then
        body_in = refine_cond(cond, body_in, 'then')
      elseif mode == 'repeat_until' then
        local _, else_state = refine_cond(cond, body_in, 'else')
        body_in = else_state
      end
      local body_out = analyze_body(body, body_in)
      if has_mutations then note_epochs(body_out) end
      local next_entry = join_state(state, body_out)
      if has_mutations then normalize_epochs(next_entry) end
      if state_equal(next_entry, entry) then
        converged = true
        entry = next_entry
        break
      end
      entry = next_entry
    end
    if not converged then
      entry.vars = {}
      entry.params = {}
      entry.exprs = {}
      entry._own_vars = true
      entry._own_params = true
      entry._own_exprs = true
    end
    if has_mutations then
      if mut.unknown then
        for _, k in ipairs(local_keys) do bump(k) end
      else
        for k in pairs(mut.lists) do bump(k) end
      end
    end
    return entry
  end

  local function index_within(state, lkey, idx, slack)
    local fact = expr_fact(idx, state)
    if not fact then return false end
    if fact.lo == nil or fact.lo < 1 then return false end
    local hl = fact.hi_list
    if hl and hl.offset <= slack and hl.epoch == (state.epochs[hl.key] or 0) then
      if hl.key == lkey or (group_of[hl.key] ~= nil and group_of[hl.key] == group_of[lkey]) then
        return true
      end
    end
    if fact.hi ~= nil then
      local exact = state.len_exact[lkey]
      if exact ~= nil and fact.hi <= exact + slack then return true end
      local minlen = state.len_min[lkey]
      if minlen ~= nil and fact.hi <= minlen + slack then return true end
    end
    return false
  end

  analyze_stmt = function(stmt, state)
    stmt._range = state
    local k = stmt.k
    if k == 'call' and stmt.name == 'list_set' and #(stmt.args or {}) >= 3 then
      local list_node, idx = stmt.args[1], stmt.args[2]
      if type(list_node) == 'table' and list_node.k == 'list' then
        stmt._range_checked = refine_index_state(state, idx, list_node.owner, list_node.name)
      end
    end
    if k == 'setvar' then
      local key = stmt.owner .. '\0' .. stmt.name
      local value = stmt.value
      local fact = expr_fact(value, state)
      if type(value) == 'table' and value.k == 'bin' and (value.op == '+' or value.op == '-') then
        local function is_self(e)
          return type(e) == 'table' and e.k == 'var' and e.owner == stmt.owner and
            e.name == stmt.name
        end
        local other, sign
        if is_self(value.left) then other = value.right; sign = value.op == '+' and 1 or -1
        elseif is_self(value.right) and value.op == '+' then other = value.left; sign = 1 end
        if other then
          local c = constant_number(other)
          if c ~= nil then
            local old = state.vars[key]
            if old then
              local nf = copy_fact(old)
              local d = c * sign
              if nf.lo then nf.lo = nf.lo + d end
              if nf.hi then nf.hi = nf.hi + d end
              if nf.hi_list then nf.hi_list.offset = nf.hi_list.offset + d end
              if d ~= math.floor(d) then nf.int = false end
              fact = nf
            end
          end
        end
      end
      local vars = own_vars(state)
      if fact then vars[key] = fact else vars[key] = nil end
      own_exprs(state)[key] = value
      return copy_state(state)
    elseif k == 'changevar' then
      local key = stmt.owner .. '\0' .. stmt.name
      local c = constant_number(stmt.value)
      local old = state.vars[key]
      local vars = own_vars(state)
      if c ~= nil and old then
        local nf = copy_fact(old)
        if nf.lo then nf.lo = nf.lo + c end
        if nf.hi then nf.hi = nf.hi + c end
        if nf.hi_list then nf.hi_list.offset = nf.hi_list.offset + c end
        if c ~= math.floor(c) then nf.int = false end
        vars[key] = nf
      else
        vars[key] = nil
      end
      own_exprs(state)[key] = nil
      return copy_state(state)
    elseif k == 'if' then
      local then_state, else_state = refine_cond(stmt.cond, state)
      local then_out = analyze_body(stmt.body, then_state)
      local else_out = analyze_body(stmt.orelse or {}, else_state)
      return join_state(then_out, else_out)
    elseif k == 'repeat' then
      local body = stmt.body or {}
      local last = body[#body]
      local vkey, init_expr, init_fact
      local cached = repeat_counter_cache[stmt]
      if cached == nil then
        cached = false
        if last and (last.k == 'setvar' or last.k == 'changevar') then
          local candidate = last.owner .. '\0' .. last.name
          local is_inc = false
          if last.k == 'changevar' then
            is_inc = constant_number(last.value) == 1
          else
            local val = last.value
            if type(val) == 'table' and val.k == 'bin' and val.op == '+' then
              if type(val.left) == 'table' and val.left.k == 'var' and
                  val.left.owner == last.owner and val.left.name == last.name and
                  constant_number(val.right) == 1 then is_inc = true end
              if type(val.right) == 'table' and val.right.k == 'var' and
                  val.right.owner == last.owner and val.right.name == last.name and
                  constant_number(val.left) == 1 then is_inc = true end
            end
          end
          if is_inc then
            local owner, name = candidate:match('^(.-)\0(.*)$')
            local other_write = false
            local function scan(node)
              if type(node) ~= 'table' then return end
              if node ~= last then
                if (node.k == 'setvar' or node.k == 'changevar') and
                    node.owner == last.owner and node.name == last.name then
                  other_write = true
                end
                if node.k == 'foreach' and node.owner == last.owner and
                    node.name == last.name then
                  other_write = true
                end
                if node.k == 'callproc' then
                  local w = proc_writes[node.key]
                  if w == nil or w.all then other_write = true
                  else
                    if owner == 'local' and w.locals[name] then other_write = true end
                    if owner == 'global' and w.globals[name] then other_write = true end
                  end
                end
              end
              for key, value in pairs(node) do
                if key ~= 'comments' and key ~= '_range' and key ~= '_range_checked' and
                    type(value) == 'table' then
                  scan(value)
                end
              end
            end
            for i = 1, #body - 1 do scan(body[i]) end
            if not other_write then cached = candidate end
          end
        end
        repeat_counter_cache[stmt] = cached
      end
      if cached then
        vkey = cached
        init_fact = state.vars[vkey]
        init_expr = state.exprs[vkey]
      end
      local setup
      if vkey and init_fact then
        local hi, hi_list = loop_counter_upper(init_expr, init_fact, stmt.count, state)
        local fact = { lo = init_fact.lo, hi = hi, hi_list = hi_list, int = init_fact.int }
        if fact.lo or fact.hi or fact.hi_list then
          setup = function(body_in)
            own_vars(body_in)[vkey] = copy_fact(fact)
            own_exprs(body_in)[vkey] = nil
          end
        end
      end
      return loop_fixpoint(state, body, nil, 'repeat', setup)
    elseif k == 'while' then
      local entry = loop_fixpoint(state, stmt.body, stmt.cond, 'while')
      local _, result = refine_cond(stmt.cond, entry, 'else')
      return result
    elseif k == 'repeat_until' then
      local entry = loop_fixpoint(state, stmt.body, stmt.cond, 'repeat_until')
      local result = refine_cond(stmt.cond, entry, 'then')
      return result
    elseif k == 'forever' then
      analyze_body(stmt.body, copy_state(state))
      return copy_state(state)
    elseif k == 'foreach' then
      local body_state = copy_state(state)
      local key = stmt.owner .. '\0' .. stmt.name
      local body_vars = own_vars(body_state)
      if stmt.count_expr then
        local cf = expr_fact(stmt.count_expr, state)
        local f = { lo = 1, int = true }
        if cf and cf.hi then f.hi = cf.hi end
        if cf and cf.hi_list then
          f.hi_list = { key = cf.hi_list.key, offset = cf.hi_list.offset, epoch = cf.hi_list.epoch }
        end
        body_vars[key] = f
      else
        body_vars[key] = nil
      end
      own_exprs(body_state)[key] = nil
      local body_out = analyze_body(stmt.body, body_state)
      local result = join_state(state, body_out)
      own_vars(result)[key] = nil
      own_exprs(result)[key] = nil
      return result
    elseif k == 'callproc' then
      record_call(stmt.key, stmt.args, state)
      local next_state = copy_state(state)
      invalidate_writes(next_state, proc_writes[stmt.key])
      invalidate_mutations(next_state, proc_mut[stmt.key])
      return next_state
    elseif k == 'call' or k == 'tcall' or k == 'method' then
      local next_state = copy_state(state)
      local name = stmt.name
      local args = stmt.args or {}
      if k == 'tcall' and name == 'insert' then
        local lkey = list_key_of(args[1])
        if lkey then bump_list(next_state, lkey); grow_len_min(next_state, lkey)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'tcall' and name == 'remove' then
        local lkey = list_key_of(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'tcall' and name == 'list_delete_all' then
        local lkey = list_key_of(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and name == 'list_add' then
        local lkey = list_key_of(args[1])
        if lkey then bump_list(next_state, lkey); grow_len_min(next_state, lkey)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and name == 'list_insert' then
        local lkey = list_key_of(args[1])
        if lkey then
          bump_list(next_state, lkey)
          if index_within(state, lkey, args[2], 1) then
            grow_len_min(next_state, lkey)
          else
            set_len_min(next_state, lkey, 0)
            own_len_exact(next_state)[lkey] = nil
          end
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and (name == 'list_delete' or name == 'list_remove') then
        local lkey = list_key_of(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif k == 'call' and name == 'list_delete_all' then
        local lkey = list_key_of(args[1])
        if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
        else invalidate_mutations(next_state, nil) end
      elseif THREAD_CALLS[name] then
        next_state.vars = {}
        next_state.exprs = {}
        next_state._own_vars = true
        next_state._own_exprs = true
        invalidate_mutations(next_state, nil)
      elseif not SAFE_CALLS[name] then
        next_state.vars = {}
        next_state.exprs = {}
        next_state._own_vars = true
        next_state._own_exprs = true
        invalidate_mutations(next_state, nil)
      end
      return next_state
    end
    return copy_state(state)
  end

  analyze_body = function(body, state)
    local current = state
    for _, stmt in ipairs(body or {}) do
      if type(stmt) == 'table' then current = analyze_stmt(stmt, current) end
    end
    return current
  end

  engine.analyze_body = analyze_body
  engine.analyze_stmt = analyze_stmt
  engine.copy_state = copy_state
  engine.join_state = join_state
  engine.join_fact = join_fact
  engine.reset_calls = function() call_sites = {} end
  engine.call_sites = function() return call_sites end
  return engine
end

return M
