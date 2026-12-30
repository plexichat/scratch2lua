-- Statement and loop flow for the list range analysis: condition refinement,
-- loop fixpoints, and the state transition of every statement kind.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local emit_util = S.emit_util
local types = require("s2l_types")
local constant_number = types.constant_number
local facts = require("s2l_range_facts")
local range_cond = require("s2l_range_cond")
local copy_fact = facts.copy_fact
local list_key_of = facts.list_key_of
local range_expr_key = facts.range_expr_key
local fact_equal = facts.fact_equal
local var_key = facts.var_key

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

local EMPTY_ARGS = {}
M.SAFE_CALLS = SAFE_CALLS
local function var_plus(e)
  if type(e) ~= 'table' then return nil end
  if e.k == 'var' then return var_key(e.owner, e.name), 0 end
  if e.k == 'bin' and (e.op == '+' or e.op == '-') then
    if type(e.left) == 'table' and e.left.k == 'var' then
      local c = constant_number(e.right)
      if c ~= nil then return var_key(e.left.owner, e.left.name), (e.op == '+' and c or -c) end
    elseif e.op == '+' and type(e.right) == 'table' and e.right.k == 'var' then
      local c = constant_number(e.left)
      if c ~= nil then return var_key(e.right.owner, e.right.name), c end
    end
  end
  return nil
end
local function len_of(x)
  if type(x) == 'table' and x.k == 'len' and type(x.value) == 'table' and
      x.value.k == 'list' then
    return var_key(x.value.owner, x.value.name)
  end
  return nil
end
local function len_minus(e)
  if type(e) ~= 'table' then return nil end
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
-- One analysis engine per target.  `config` carries the target's list groups,
-- local list keys and per-procedure mutation/write summaries.
function M.engine(config)
  local group_of = config.group_of
  local local_keys = config.local_keys
  local proc_mut = config.proc_mut
  local proc_writes = config.proc_writes
  local proc_pure = config.proc_pure
  local proc_param_count = config.proc_param_count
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
  local function copy_state_assign(s)
    local vars, exprs = {}, {}
    for k, v in pairs(s.vars) do vars[k] = v end
    for k, v in pairs(s.exprs) do exprs[k] = v end
    return { vars = vars, params = s.params, exprs = exprs, epochs = s.epochs,
             len_min = s.len_min, len_exact = s.len_exact, _own_vars = true,
             _own_params = false, _own_exprs = true, _own_epochs = false,
             _own_len_min = false, _own_len_exact = false }
  end
  local function copy_state_vars(s)
    local vars = {}
    for k, v in pairs(s.vars) do vars[k] = v end
    return { vars = vars, params = s.params, exprs = s.exprs,
             epochs = s.epochs, len_min = s.len_min, len_exact = s.len_exact,
             _own_vars = true, _own_params = false, _own_exprs = false,
             _own_epochs = false, _own_len_min = false, _own_len_exact = false }
  end
  local function join_fact(a, b) return facts.join_fact(a, b, group_of) end

  local function join_fact_map(a, b)
    local built = nil
    for k, fa in pairs(a) do
      local fb = b[k]
      if fb then
        if fa == fb or fact_equal(fa, fb) then
          if built then built[k] = fa end
        else
          local f = join_fact(fa, fb)
          if not built then
            built = {}
            for kk, vv in pairs(a) do built[kk] = vv end
          end
          built[k] = f
        end
      else
        if not built then
          built = {}
          for kk, vv in pairs(a) do built[kk] = vv end
        end
        built[k] = nil
      end
    end
    return built
  end

  local function join_expr_map(a, b)
    local built = nil
    for k, ea in pairs(a) do
      local eb = b[k]
      if eb and (ea == eb or range_expr_key(ea) == range_expr_key(eb)) then
        if built then built[k] = ea end
      else
        if not built then
          built = {}
          for kk, vv in pairs(a) do built[kk] = vv end
        end
        built[k] = nil
      end
    end
    return built
  end

  local function join_state(a, b)
    local out = {}
    if a.vars == b.vars or next(a.vars) == nil then
      out.vars = a.vars
      out._own_vars = false
    elseif next(b.vars) == nil then
      out.vars = b.vars
      out._own_vars = false
    else
      local built = join_fact_map(a.vars, b.vars)
      if built then out.vars = built; out._own_vars = true
      else out.vars = a.vars; out._own_vars = false end
    end
    if a.epochs == b.epochs then
      out.epochs = a.epochs
      out._own_epochs = false
    elseif next(a.epochs) == nil then
      out.epochs = b.epochs
      out._own_epochs = false
    elseif next(b.epochs) == nil then
      out.epochs = a.epochs
      out._own_epochs = false
    else
      local same_a = true
      for k, vb in pairs(b.epochs) do
        local va = a.epochs[k]
        if va == nil or vb > va then same_a = false; break end
      end
      if same_a then
        out.epochs = a.epochs
        out._own_epochs = false
      else
        out.epochs = {}
        out._own_epochs = true
        for k, va in pairs(a.epochs) do out.epochs[k] = math.max(va, b.epochs[k] or 0) end
        for k, vb in pairs(b.epochs) do if out.epochs[k] == nil then out.epochs[k] = vb end end
      end
    end
    if a.len_min == b.len_min or next(a.len_min) == nil then
      out.len_min = a.len_min
      out._own_len_min = false
    else
      local same_a = true
      for k, va in pairs(a.len_min) do
        if (b.len_min[k] or 0) < va then same_a = false; break end
      end
      if same_a then
        out.len_min = a.len_min
        out._own_len_min = false
      else
        out.len_min = {}
        out._own_len_min = true
        for k, va in pairs(a.len_min) do out.len_min[k] = math.min(va, b.len_min[k] or 0) end
      end
    end
    if a.len_exact == b.len_exact or next(a.len_exact) == nil then
      out.len_exact = a.len_exact
      out._own_len_exact = false
    elseif next(b.len_exact) == nil then
      out.len_exact = b.len_exact
      out._own_len_exact = false
    else
      local same_a = true
      for k, va in pairs(a.len_exact) do
        if b.len_exact[k] ~= va then same_a = false; break end
      end
      if same_a then
        out.len_exact = a.len_exact
        out._own_len_exact = false
      else
        out.len_exact = {}
        out._own_len_exact = true
        for k, va in pairs(a.len_exact) do
          if b.len_exact[k] == va then out.len_exact[k] = va end
        end
      end
    end
    if a.params == b.params or next(a.params) == nil then
      out.params = a.params
      out._own_params = false
    elseif next(b.params) == nil then
      out.params = b.params
      out._own_params = false
    else
      local built = join_fact_map(a.params, b.params)
      if built then out.params = built; out._own_params = true
      else out.params = a.params; out._own_params = false end
    end
    if a.exprs == b.exprs or next(a.exprs) == nil then
      out.exprs = a.exprs
      out._own_exprs = false
    elseif next(b.exprs) == nil then
      out.exprs = b.exprs
      out._own_exprs = false
    else
      local built = join_expr_map(a.exprs, b.exprs)
      if built then out.exprs = built; out._own_exprs = true
      else out.exprs = a.exprs; out._own_exprs = false end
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

  local refine_cond = range_cond.new({
    copy_state_vars = copy_state_vars,
    join_state = join_state,
  })

  local call_sites = {}
  local active_sites = nil
  local function record_call(callee_key, args, state, limit)
    if args == nil then return end
    local n = #args
    if limit ~= nil and n > limit then n = limit end
    local sites = active_sites or call_sites
    local callee_sites = sites[callee_key]
    if not callee_sites then callee_sites = {}; sites[callee_key] = callee_sites end
    for i = 1, n do
      local list = callee_sites[i]
      if not list then list = {}; callee_sites[i] = list end
      local fact = expr_fact(args[i], state)
      if fact and fact.hi_list then
        fact = copy_fact(fact)
        fact.hi_list.epoch = 0
      end
      list[#list + 1] = fact
    end
  end

  local function merge_sites(dest, src)
    if src == nil then return end
    for callee_key, sites in pairs(src) do
      local target = dest[callee_key]
      if target == nil then target = {}; dest[callee_key] = target end
      for i, list in pairs(sites) do
        local out = target[i]
        if out == nil then out = {}; target[i] = out end
        for j = 1, #list do out[#out + 1] = list[j] end
      end
    end
  end

  local function params_equal(a, b)
    if a == b then return true end
    for k, fa in pairs(a) do
      if not fact_equal(fa, b[k]) then return false end
    end
    for k in pairs(b) do
      if a[k] == nil then return false end
    end
    return true
  end

  local function invalidate_writes(state, writes)
    if writes == nil or writes.all then
      state.vars = {}
      state.exprs = {}
      state._own_vars = true
      state._own_exprs = true
    else
      local vars = state.vars
      local exprs = state.exprs
      local need = false
      for name in pairs(writes.locals or {}) do
        local key = var_key('local', name)
        if vars[key] ~= nil or exprs[key] ~= nil then need = true; break end
      end
      if not need then
        for name in pairs(writes.globals or {}) do
          local key = var_key('global', name)
          if vars[key] ~= nil or exprs[key] ~= nil then need = true; break end
        end
      end
      if not need then return end
      vars, exprs = own_vars(state), own_exprs(state)
      for name in pairs(writes.locals or {}) do
        local key = var_key('local', name)
        vars[key], exprs[key] = nil, nil
      end
      for name in pairs(writes.globals or {}) do
        local key = var_key('global', name)
        vars[key], exprs[key] = nil, nil
      end
    end
  end

  local function invalidate_mutations(state, mut)
    if mut == nil or mut.unknown then
      if #local_keys == 0 then return end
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
        local len_exact = state.len_exact
        if next(len_exact) ~= nil then len_exact = own_len_exact(state) end
        local seen_groups
        for lkey in pairs(lists) do
          local group = group_of[lkey]
          if group then
            if seen_groups == nil then seen_groups = {} end
            if not seen_groups[group] then
              seen_groups[group] = true
              bump_list(state, lkey)
              set_len_min(state, lkey, 0)
              for _, k in ipairs(group) do len_exact[k] = nil end
            end
          else
            bump_list(state, lkey)
            set_len_min(state, lkey, 0)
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
    local lkey = var_key(owner, name)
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
    if a == b then return true end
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
        if eb == nil or (e ~= eb and range_expr_key(e) ~= range_expr_key(eb)) then
          return false
        end
      end
      for k in pairs(b.exprs) do if a.exprs[k] == nil then return false end end
    end
    return true
  end

  local function list_grow(state, lkey)
    local next_state = copy_state(state)
    if lkey then bump_list(next_state, lkey); grow_len_min(next_state, lkey)
    else invalidate_mutations(next_state, nil) end
    return next_state
  end

  local function list_shrink(state, lkey)
    local next_state = copy_state(state)
    if lkey then bump_list(next_state, lkey); set_len_min(next_state, lkey, 0)
    else invalidate_mutations(next_state, nil) end
    return next_state
  end

  local repeat_counter_cache = setmetatable({}, { __mode = 'k' })
  local body_mutations = config.body_mutations

  local analyze_body, analyze_stmt

  local function loop_fixpoint(state, body, cond, mode, setup)
    local mut = body_mutations(body)
    local entry = state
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
      local body_in = entry
      if setup then
        body_in = copy_state(entry)
        setup(body_in)
      end
      if mode == 'while' then
        body_in = refine_cond(cond, body_in, 'then')
      elseif mode == 'repeat_until' then
        local _, else_state = refine_cond(cond, body_in, 'else')
        body_in = else_state
      end
      local body_out = analyze_body(body, body_in)
      if has_mutations then note_epochs(body_out) end
      if not has_mutations and state_equal(state, body_out) then
        converged = true
        entry = state
        break
      end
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
    if k == 'setvar' then
      local key = var_key(stmt.owner, stmt.name)
      local value = stmt.value
      local fact = expr_fact(value, state)
      if type(value) == 'table' and value.k == 'bin' and (value.op == '+' or value.op == '-') then
        local left, right = value.left, value.right
        local other, sign
        if type(left) == 'table' and left.k == 'var' and left.owner == stmt.owner and
            left.name == stmt.name then
          other = right; sign = value.op == '+' and 1 or -1
        elseif value.op == '+' and type(right) == 'table' and right.k == 'var' and
            right.owner == stmt.owner and right.name == stmt.name then
          other = left; sign = 1
        end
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
      local out = copy_state_assign(state)
      local vars = out.vars
      if fact then vars[key] = fact else vars[key] = nil end
      out.exprs[key] = value
      stmt._range = out
      return out
    elseif k == 'changevar' then
      local key = var_key(stmt.owner, stmt.name)
      local c = constant_number(stmt.value)
      local old = state.vars[key]
      local out = copy_state_assign(state)
      local vars = out.vars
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
      out.exprs[key] = nil
      stmt._range = out
      return out
    elseif k == 'call' or k == 'tcall' or k == 'method' then
      local name = stmt.name
      local args = stmt.args or EMPTY_ARGS
      if k == 'call' then
        if name == 'list_set' then
          if #args >= 3 then
            local list_node = args[1]
            if type(list_node) == 'table' and list_node.k == 'list' then
              stmt._range_checked = refine_index_state(state, args[2], list_node.owner, list_node.name)
            end
          end
        elseif name == 'list_add' then return list_grow(state, list_key_of(args[1]))
        elseif name == 'list_delete' or name == 'list_remove' or name == 'list_delete_all' then
          return list_shrink(state, list_key_of(args[1]))
        elseif name == 'list_insert' then
          local lkey = list_key_of(args[1])
          local next_state = copy_state(state)
          if lkey then
            bump_list(next_state, lkey)
            if index_within(state, lkey, args[2], 1) then
              grow_len_min(next_state, lkey)
            else
              set_len_min(next_state, lkey, 0)
              own_len_exact(next_state)[lkey] = nil
            end
          else invalidate_mutations(next_state, nil) end
          return next_state
        end
      elseif k == 'tcall' then
        if name == 'insert' then return list_grow(state, list_key_of(args[1]))
        elseif name == 'remove' or name == 'list_delete_all' then
          return list_shrink(state, list_key_of(args[1]))
        end
      end
      if SAFE_CALLS[name] then return state end
      local next_state = copy_state(state)
      next_state.vars = {}
      next_state.exprs = {}
      next_state._own_vars = true
      next_state._own_exprs = true
      invalidate_mutations(next_state, nil)
      return next_state
    elseif k == 'if' then
      local then_state, else_state = refine_cond(stmt.cond, state)
      local body, orelse = stmt.body, stmt.orelse
      local then_out = (body ~= nil and #body > 0) and analyze_body(body, then_state) or then_state
      local else_out = (orelse ~= nil and #orelse > 0) and analyze_body(orelse, else_state) or else_state
      if then_out == else_out then return then_out end
      return join_state(then_out, else_out)
    elseif k == 'repeat' then
      local body = stmt.body or {}
      local last = body[#body]
      local vkey, init_expr, init_fact
      local cached = repeat_counter_cache[stmt]
      if cached == nil then
        cached = false
        if last and (last.k == 'setvar' or last.k == 'changevar') then
          local candidate = var_key(last.owner, last.name)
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
            local owner, name = last.owner, last.name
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
      analyze_body(stmt.body, state)
      return state
    elseif k == 'foreach' then
      local body_state = copy_state_assign(state)
      local key = var_key(stmt.owner, stmt.name)
      local body_vars = body_state.vars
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
      body_state.exprs[key] = nil
      local body_out = analyze_body(stmt.body, body_state)
      local result = join_state(state, body_out)
      own_vars(result)[key] = nil
      own_exprs(result)[key] = nil
      return result
    elseif k == 'callproc' then
      local limit = proc_param_count[stmt.key]
      if limit == nil or limit > 0 then
        record_call(stmt.key, stmt.args, state, limit)
      end
      if proc_pure[stmt.key] then return state end
      local next_state = copy_state(state)
      invalidate_writes(next_state, proc_writes[stmt.key])
      invalidate_mutations(next_state, proc_mut[stmt.key])
      return next_state
    end
    return state
  end

  analyze_body = function(body, state)
    local current = state
    if body ~= nil then
      for i = 1, #body do
        local stmt = body[i]
        if stmt == nil then break end
        if type(stmt) == 'table' then current = analyze_stmt(stmt, current) end
      end
    end
    return current
  end

  local body_cache = setmetatable({}, { __mode = 'k' })
  local function cached_analyze_body(body, state)
    local cached = body_cache[body]
    if cached ~= nil and (state.params == cached.params or
        params_equal(state.params, cached.params)) then
      merge_sites(call_sites, cached.sites)
      return cached.out_state
    end
    local saved_sites = active_sites
    local sites = {}
    active_sites = sites
    local out_state = analyze_body(body, state)
    active_sites = saved_sites
    body_cache[body] = { params = state.params, sites = sites, out_state = out_state }
    merge_sites(call_sites, sites)
    return out_state
  end

  engine.analyze_body = cached_analyze_body
  engine.join_fact = join_fact
  engine.reset_calls = function() call_sites = {} end
  engine.call_sites = function() return call_sites end
  return engine
end

return M
