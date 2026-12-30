-- Procedure-level inference: parameter uses, call collection, coercion
-- counting, yield/warp propagation, and per-procedure facts.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local util = require("s2l_util")
local numeric_method_arg = util.numeric_method_arg

local P = {}

local NUMERIC_CALL_ARGS = {
  wait = { [1] = true },
  letter_of = { [1] = true },
  to_number = { [1] = true },
  list_insert = { [2] = true },
  list_set = { [2] = true },
  list_replace = { [2] = true },
  list_remove = { [2] = true },
}

-- Mark how each parameter is read: raw reads observe the exact value, numeric
-- reads coerce it, and comparisons need a real number to stay native.
local function mark_param_expr(expr, numeric, compared)
  if type(expr) ~= 'table' then return end
  local k = expr.k
  if k == 'param' then
    local ref = expr.ref
    if ref then
      if numeric then
        ref.numeric_uses = (ref.numeric_uses or 0) + 1
        if compared then ref.compared = true end
      else
        ref.raw_used = true
      end
    end
    return
  end
  if k == 'bin' then
    local op = expr.op
    if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
      mark_param_expr(expr.left, true, compared)
      mark_param_expr(expr.right, true, compared)
    elseif op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
      mark_param_expr(expr.left, true, true)
      mark_param_expr(expr.right, true, true)
    else
      mark_param_expr(expr.left, false, false)
      mark_param_expr(expr.right, false, false)
    end
    return
  end
  if k == 'un' or k == 'bool' or k == 'len' then
    mark_param_expr(expr.value, false, false)
    return
  end
  if k == 'coalesce' then
    mark_param_expr(expr.left, false, false)
    mark_param_expr(expr.right, false, false)
    return
  end
  if k == 'index' then
    mark_param_expr(expr.base, false, false)
    mark_param_expr(expr.index, false, false)
    return
  end
  if k == 'listr' then
    mark_param_expr(expr.idx, false, false)
    return
  end
  if k == 'table' then
    local items = expr.items or {}
    for i = 1, #items do mark_param_expr(items[i], false, false) end
    return
  end
  if k == 'call' then
    local name = expr.name
    local args = expr.args or {}
    local nargs = #args
    if name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or name == 'mod' then
      for i = 1, nargs do mark_param_expr(args[i], true, compared) end
    elseif name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
        name == 'le' or name == 'ge' then
      for i = 1, nargs do mark_param_expr(args[i], true, true) end
    elseif name == 'round' then
      for i = 1, nargs do mark_param_expr(args[i], true, compared) end
    elseif name == 'mathop' then
      if args[1] then mark_param_expr(args[1], false, false) end
      if args[2] then mark_param_expr(args[2], true, compared) end
    elseif name == 'random' then
      for i = 1, nargs do mark_param_expr(args[i], true, compared) end
    elseif name == 'list_item' then
      if args[1] then mark_param_expr(args[1], false, false) end
      if args[2] then mark_param_expr(args[2], true, compared) end
    else
      local numeric_args = NUMERIC_CALL_ARGS[name]
      if numeric_args ~= nil then
        for index = 1, nargs do
          mark_param_expr(args[index], numeric_args[index] == true, false)
        end
      else
        for i = 1, nargs do mark_param_expr(args[i], false, false) end
      end
    end
    return
  end
  if k == 'method' then
    local args = expr.args
    if args then
      for index = 1, #args do
        mark_param_expr(args[index], numeric_method_arg(expr.name, index), false)
      end
    end
    return
  end
  if k == 'tcall' then
    local args = expr.args
    if args then
      for i = 1, #args do mark_param_expr(args[i], false, false) end
    end
    return
  end
end

function P.mark_param_uses(procedure)
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' then
      mark_param_expr(stmt.value, false, false)
    elseif k == 'changevar' then
      mark_param_expr(stmt.value, true, false)
    elseif k == 'assign' then
      mark_param_expr(stmt.target, false, false)
      mark_param_expr(stmt.value, false, false)
    elseif k == 'if' then
      mark_param_expr(stmt.cond, false, false)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
      local orelse = stmt.orelse or {}
      for i = 1, #orelse do walk_stmt(orelse[i]) end
    elseif k == 'repeat' then
      mark_param_expr(stmt.count, true, false)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'forever' then
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'repeat_until' or k == 'while' then
      mark_param_expr(stmt.cond, false, false)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'wait_until' then
      mark_param_expr(stmt.cond, false, false)
    elseif k == 'foreach' then
      mark_param_expr(stmt.list_expr, false, false)
      mark_param_expr(stmt.count_expr, true, false)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'call' then
      local args = stmt.args
      if args then
        local numeric_args = NUMERIC_CALL_ARGS[stmt.name]
        if numeric_args ~= nil then
          for index = 1, #args do
            mark_param_expr(args[index], numeric_args[index] == true, false)
          end
        else
          for i = 1, #args do mark_param_expr(args[i], false, false) end
        end
      end
    elseif k == 'method' then
      local args = stmt.args
      if args then
        for index = 1, #args do
          mark_param_expr(args[index], numeric_method_arg(stmt.name, index), false)
        end
      end
    elseif k == 'tcall' then
      local args = stmt.args
      if args then
        for i = 1, #args do mark_param_expr(args[i], false, false) end
      end
    end
  end
  local body = procedure.body or {}
  for i = 1, #body do walk_stmt(body[i]) end
  for _, param in ipairs(procedure.params) do
    param.base_raw_used = param.raw_used
    param.base_numeric_uses = param.numeric_uses
    param.base_compared = param.compared
  end
end

-- A parameter passed to a custom block is only observed raw when the callee
-- parameter is not numeric (or is itself read raw).  Recompute those uses from
-- the current callee classification each fixpoint round.
function P.mark_callproc_param_uses(procedure, procs_by_key)
  local params = procedure.params
  local before_raw, before_uses, before_cmp = {}, {}, {}
  for i = 1, #params do
    local param = params[i]
    before_raw[i] = param.raw_used
    before_uses[i] = param.numeric_uses
    before_cmp[i] = param.compared
    param.raw_used = param.base_raw_used == true
    param.numeric_uses = param.base_numeric_uses or 0
    param.compared = param.base_compared == true
  end
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'callproc' then
      local callee = procs_by_key and procs_by_key[stmt.key]
      local args = stmt.args or {}
      for index = 1, #args do
        local arg = args[index]
        local callee_param = callee and callee.params[index]
        if callee_param and callee_param.numeric and not callee_param.raw_used and
            not callee_param.compared then
          mark_param_expr(arg, true, false)
        else
          mark_param_expr(arg, false, false)
        end
      end
    elseif k == 'if' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner) end
    elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or k == 'foreach' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner) end
    end
  end
  local body = procedure.body or {}
  for i = 1, #body do walk_stmt(body[i]) end
  local changed = false
  for i = 1, #params do
    local param = params[i]
    if param.raw_used ~= before_raw[i] or param.numeric_uses ~= before_uses[i] or
        param.compared ~= before_cmp[i] then
      changed = true
    end
  end
  return changed
end

local calls_cache = setmetatable({}, { __mode = 'k' })
local collect_calls_raw
local function collect_calls_in_list(list, out)
  local n = #out
  for i = 1, #(list or {}) do
    local inner = list[i]
    local k = inner.k
    if k == 'callproc' then
      n = n + 1
      out[n] = inner
    elseif k == 'if' or k == 'repeat' or k == 'forever' or k == 'repeat_until' or
        k == 'while' or k == 'foreach' then
      collect_calls_raw(inner, out)
      n = #out
    end
  end
end
collect_calls_raw = function(node, out)
  if type(node) ~= 'table' then return end
  local k = node.k
  if k == 'callproc' then
    out[#out + 1] = node
  elseif k == 'if' then
    collect_calls_in_list(node.body, out)
    collect_calls_in_list(node.orelse, out)
  elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or k == 'foreach' then
    collect_calls_in_list(node.body, out)
  end
end
local function collect_calls(node, out)
  if type(node) ~= 'table' then return end
  local cached = calls_cache[node]
  if cached == nil then
    cached = {}
    collect_calls_raw(node, cached)
    calls_cache[node] = cached
  end
  local n = #out
  for i = 1, #cached do
    n = n + 1
    out[n] = cached[i]
  end
end
P.collect_calls = collect_calls

local mathop_op_cache = setmetatable({}, { __mode = 'k' })
local function mathop_op(lit)
  local op = mathop_op_cache[lit]
  if op == nil then
    op = string.lower(string.match(lit.value, '^%s*(.-)%s*$') or lit.value)
    mathop_op_cache[lit] = op
  end
  return op
end

-- Count the scratch.num(param) calls a procedure body will emit, so a
-- parameter read numerically more than once can be coerced once at entry.
function P.count_param_coercions(procedure, procs_by_key)
  local counts = {}
  local function count(ref)
    if ref then counts[ref] = (counts[ref] or 0) + 1 end
  end
  local function walk_expr(expr, numeric)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'param' then
      if numeric and expr.ref and (not expr.ref.numeric or not expr.ref.nan_free) then
        count(expr.ref)
      end
      return
    end
    if k == 'bin' then
      local op = expr.op
      if op == '+' or op == '-' or op == '*' or op == '/' or op == '%' then
        walk_expr(expr.left, true)
        walk_expr(expr.right, true)
      elseif op == '==' or op == '~=' or op == '<' or op == '>' or op == '<=' or op == '>=' then
        local left, right = expr.left, expr.right
        if type(left) == 'table' and left.k == 'param' and left.ref and
            left.ref.numeric and not left.ref.nan_free then
          count(left.ref)
        else
          walk_expr(left, false)
        end
        if type(right) == 'table' and right.k == 'param' and right.ref and
            right.ref.numeric and not right.ref.nan_free then
          count(right.ref)
        else
          walk_expr(right, false)
        end
      else
        walk_expr(expr.left, false)
        walk_expr(expr.right, false)
      end
      return
    end
    if k == 'call' then
      local args = expr.args or {}
      local name = expr.name
      if name == 'mathop' and args[1] and args[1].k == 'lit' and
          type(args[1].value) == 'string' then
        local op = mathop_op(args[1])
        local fold = (op == 'abs' or op == 'floor' or op == 'ceiling' or op == 'sqrt' or
                      op == 'ln' or op == 'log' or op == 'e ^' or op == '10 ^')
        walk_expr(args[1], false)
        if args[2] then walk_expr(args[2], fold) end
      elseif name == 'add' or name == 'sub' or name == 'mul' or name == 'div' or
          name == 'mod' or name == 'round' or name == 'random' then
        for i = 1, #args do walk_expr(args[i], true) end
      elseif name == 'eq' or name == 'not_eq' or name == 'lt' or name == 'gt' or
          name == 'le' or name == 'ge' then
        for i = 1, #args do
          local arg = args[i]
          if type(arg) == 'table' and arg.k == 'param' and arg.ref and
              arg.ref.numeric and not arg.ref.nan_free then
            count(arg.ref)
          else
            walk_expr(arg, false)
          end
        end
      elseif name == 'list_item' then
        if args[1] then walk_expr(args[1], false) end
        if args[2] then walk_expr(args[2], true) end
      else
        local numeric_args = NUMERIC_CALL_ARGS[name]
        if numeric_args ~= nil then
          for index = 1, #args do
            walk_expr(args[index], numeric_args[index] == true)
          end
        else
          for i = 1, #args do walk_expr(args[i], false) end
        end
      end
      return
    end
    if k == 'method' then
      local args = expr.args
      if args then
        for index = 1, #args do
          walk_expr(args[index], numeric_method_arg(expr.name, index))
        end
      end
      return
    end
    if k == 'tcall' then
      local args = expr.args or {}
      for i = 1, #args do walk_expr(args[i], false) end
      return
    end
    if k == 'coalesce' then
      walk_expr(expr.left, false)
      walk_expr(expr.right, false)
      return
    end
    if k == 'index' then
      walk_expr(expr.base, false)
      walk_expr(expr.index, false)
      return
    end
    if k == 'listr' then
      walk_expr(expr.idx, false)
      return
    end
    if k == 'len' or k == 'un' or k == 'bool' then
      walk_expr(expr.value, false)
      return
    end
    if k == 'table' then
      local items = expr.items or {}
      for i = 1, #items do walk_expr(items[i], false) end
      return
    end
  end
  local function walk_stmt(stmt)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' then
      walk_expr(stmt.value, false)
    elseif k == 'changevar' then
      walk_expr(stmt.value, true)
    elseif k == 'assign' then
      walk_expr(stmt.target, false)
      walk_expr(stmt.value, false)
    elseif k == 'if' then
      walk_expr(stmt.cond, false)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
      local orelse = stmt.orelse or {}
      for i = 1, #orelse do walk_stmt(orelse[i]) end
    elseif k == 'repeat' then
      walk_expr(stmt.count, true)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'forever' then
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'repeat_until' or k == 'while' then
      walk_expr(stmt.cond, false)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'wait_until' then
      walk_expr(stmt.cond, false)
    elseif k == 'foreach' then
      walk_expr(stmt.list_expr, false)
      walk_expr(stmt.count_expr, true)
      local body = stmt.body or {}
      for i = 1, #body do walk_stmt(body[i]) end
    elseif k == 'call' then
      local args = stmt.args
      if args then
        local numeric_args = NUMERIC_CALL_ARGS[stmt.name]
        if numeric_args ~= nil then
          for index = 1, #args do
            walk_expr(args[index], numeric_args[index] == true)
          end
        else
          for i = 1, #args do walk_expr(args[i], false) end
        end
      end
    elseif k == 'method' then
      local args = stmt.args
      if args then
        for index = 1, #args do
          walk_expr(args[index], numeric_method_arg(stmt.name, index))
        end
      end
    elseif k == 'tcall' then
      local args = stmt.args
      if args then
        for i = 1, #args do walk_expr(args[i], false) end
      end
    elseif k == 'callproc' then
      local callee = procs_by_key and procs_by_key[stmt.key]
      local args = stmt.args or {}
      for index = 1, #args do
        local arg = args[index]
        local callee_param = callee and callee.params[index]
        if callee_param and callee_param.numeric and not callee_param.raw_used then
          if type(arg) == 'table' and arg.k == 'param' then
            if not (arg.ref and arg.ref.numeric) then count(arg.ref) end
          else
            walk_expr(arg, false)
          end
        else
          walk_expr(arg, false)
        end
      end
    end
  end
  local body = procedure.body or {}
  for i = 1, #body do walk_stmt(body[i]) end
  local params = procedure.params
  for i = 1, #params do
    local param = params[i]
    param.coerce_uses = counts[param] or 0
  end
end

P.YIELDING = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
}

local YIELDING = P.YIELDING

-- Whether a body can yield a frame while running in warp context: explicit
-- waiting blocks always yield, and a custom-block call yields only when the
-- callee can yield. Loops inside a callee do not yield in warp context.
local function body_may_yield(body, procedures_by_key)
  for _, statement in ipairs(body or {}) do
    local k = statement.k
    if k == 'call' or k == 'method' or k == 'tcall' then
      if YIELDING[statement.name] then return true end
    elseif k == 'wait_until' then
      return true
    elseif k == 'callproc' then
      local callee = procedures_by_key and procedures_by_key[statement.key]
      if callee == nil or callee.may_yield ~= false then return true end
    elseif k == 'if' then
      if body_may_yield(statement.body, procedures_by_key) or
          body_may_yield(statement.orelse, procedures_by_key) then
        return true
      end
    elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or
        k == 'while' or k == 'foreach' then
      if body_may_yield(statement.body, procedures_by_key) then return true end
    end
  end
  return false
end
P.body_may_yield = body_may_yield

-- Propagate whether each procedure can yield through the call graph, so a
-- warp loop that only calls non-yielding procedures can omit its dead
-- warp_tick guard.
function P.mark_may_yield(procedures)
  local by_key = {}
  for _, procedure in ipairs(procedures or {}) do
    by_key[procedure.key] = procedure
    procedure.may_yield = false
  end
  local changed = true
  while changed do
    changed = false
    for _, procedure in ipairs(procedures or {}) do
      if not procedure.may_yield and body_may_yield(procedure.body, by_key) then
        procedure.may_yield = true
        changed = true
      end
    end
  end
end

-- A non-warp procedure reached only from warp procedures runs without screen
-- refresh in every call, so its loops never yield either.
function P.mark_effective_warp(procedures, scripts)
  local callers = {}
  for _, procedure in ipairs(procedures or {}) do
    callers[procedure.key] = {}
    procedure.effective_warp = false
  end
  local function record(caller_key, body)
    local calls = {}
    for _, statement in ipairs(body or {}) do
      collect_calls(statement, calls)
    end
    for _, call in ipairs(calls) do
      local list = callers[call.key]
      if list then list[#list + 1] = caller_key end
    end
  end
  for _, procedure in ipairs(procedures or {}) do record(procedure.key, procedure.body) end
  for _, script in ipairs(scripts or {}) do record(nil, script.body) end
  local effective, candidate = {}, {}
  for _, procedure in ipairs(procedures or {}) do
    local key = procedure.key
    if procedure.warp then
      effective[key] = true
    elseif #callers[key] > 0 then
      candidate[key] = true
    end
  end
  local changed = true
  while changed do
    changed = false
    for key in pairs(candidate) do
      if not effective[key] then
        local ok = true
        for _, caller in ipairs(callers[key]) do
          if caller == nil or not (effective[caller] or candidate[caller]) then
            ok = false
            break
          end
        end
        if ok then
          effective[key] = true
          changed = true
        end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    procedure.effective_warp = effective[procedure.key] or false
  end
end

-- Per-procedure facts for loop-local promotion and stop-flag emission:
-- whether a procedure can yield, stop the thread or read variables
-- dynamically, and which variables it touches, propagated through the call
-- graph.
P.UNSAFE_CALLS = {
  wait = true, wait_until = true, broadcast_and_wait = true, ask_and_wait = true,
  glide_to = true, glide_to_xy = true, say_for = true, think_for = true,
  play_sound_until_done = true,
  stop_this_script = true, stop_all = true,
  broadcast = true, create_clone = true, create_clone_of = true, delete_clone = true,
  of = true, get_var = true, set_var = true, get = true, change = true,
  show_variable = true, hide_variable = true, show_list = true, hide_list = true,
  unknown_procedure = true,
}
P.DYNAMIC_CALLS = {
  of = true, get_var = true, set_var = true, get = true, change = true,
  show_variable = true, hide_variable = true, show_list = true, hide_list = true,
}
-- stop_this_script is lowered to `return` inside procedures, so only stop_all
-- can unwind a procedure body with a sentinel.
P.STOP_CALLS = { stop_all = true }

local COMPACT_VAR_FIELDS = { 'write_var', 'read_var', 'item_var', 'i_var' }

function P.mark_procedure_facts(procedures)
  local facts = {}
  local key_buckets = {}
  local function key_of(owner, name)
    local bucket = key_buckets[owner]
    if bucket == nil then bucket = {}; key_buckets[owner] = bucket end
    local key = bucket[name]
    if key == nil then key = owner .. '\0' .. name; bucket[name] = key end
    return key
  end
  local function owner_ok(owner) return owner == 'local' or owner == 'global' end
  local UNSAFE_CALLS = P.UNSAFE_CALLS
  local DYNAMIC_CALLS = P.DYNAMIC_CALLS
  local STOP_CALLS = P.STOP_CALLS
  for _, procedure in ipairs(procedures or {}) do
    facts[procedure.key] = { vars = {}, callees = {}, unsafe = false,
                             touches_all = false, stops = false }
  end
  local function walk_expr(expr, fact)
    if type(expr) ~= 'table' then return end
    local k = expr.k
    if k == 'var' then
      if owner_ok(expr.owner) then fact.vars[key_of(expr.owner, expr.name)] = true end
    elseif k == 'bin' or k == 'coalesce' then
      walk_expr(expr.left, fact)
      walk_expr(expr.right, fact)
    elseif k == 'un' or k == 'bool' or k == 'len' then
      walk_expr(expr.value, fact)
    elseif k == 'call' or k == 'method' or k == 'tcall' then
      local name = expr.name
      if UNSAFE_CALLS[name] then fact.unsafe = true end
      if DYNAMIC_CALLS[name] then fact.touches_all = true end
      if STOP_CALLS[name] then fact.stops = true end
      local args = expr.args
      if args then
        for _, arg in ipairs(args) do walk_expr(arg, fact) end
      end
    elseif k == 'index' then
      walk_expr(expr.base, fact)
      walk_expr(expr.index, fact)
    elseif k == 'listr' then
      walk_expr(expr.list, fact)
      walk_expr(expr.idx, fact)
    elseif k == 'table' then
      local items = expr.items
      if items then
        for _, item in ipairs(items) do walk_expr(item, fact) end
      end
    end
  end
  local function walk_stmt(stmt, fact)
    if type(stmt) ~= 'table' then return end
    local k = stmt.k
    if k == 'setvar' or k == 'changevar' then
      if owner_ok(stmt.owner) then fact.vars[key_of(stmt.owner, stmt.name)] = true end
      walk_expr(stmt.value, fact)
    elseif k == 'if' then
      walk_expr(stmt.cond, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
      for _, inner in ipairs(stmt.orelse or {}) do walk_stmt(inner, fact) end
    elseif k == 'repeat' then
      walk_expr(stmt.count, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'forever' then
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'repeat_until' or k == 'while' then
      walk_expr(stmt.cond, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'wait_until' then
      fact.unsafe = true
      walk_expr(stmt.cond, fact)
    elseif k == 'foreach' then
      if owner_ok(stmt.owner) then fact.vars[key_of(stmt.owner, stmt.name)] = true end
      walk_expr(stmt.list_expr, fact)
      walk_expr(stmt.count_expr, fact)
      for _, inner in ipairs(stmt.body or {}) do walk_stmt(inner, fact) end
    elseif k == 'callproc' then
      if type(stmt.key) == 'string' then fact.callees[stmt.key] = true end
      local args = stmt.args
      if args then
        for _, arg in ipairs(args) do walk_expr(arg, fact) end
      end
    elseif k == 'call' or k == 'method' then
      local name = stmt.name
      if UNSAFE_CALLS[name] then fact.unsafe = true end
      if DYNAMIC_CALLS[name] then fact.touches_all = true end
      if STOP_CALLS[name] then fact.stops = true end
      local args = stmt.args
      if args then
        for _, arg in ipairs(args) do walk_expr(arg, fact) end
      end
    elseif k == 'tcall' then
      local args = stmt.args
      if args then
        for _, arg in ipairs(args) do walk_expr(arg, fact) end
      end
    elseif k == 'assign' then
      if type(stmt.target) == 'table' and stmt.target.k == 'var' then
        if owner_ok(stmt.target.owner) then
          fact.vars[key_of(stmt.target.owner, stmt.target.name)] = true
        end
        fact.unsafe = true
      end
      walk_expr(stmt.target, fact)
      walk_expr(stmt.value, fact)
    elseif k == 'compact' then
      fact.unsafe = true
      walk_expr(stmt.cond, fact)
      for _, field in ipairs(COMPACT_VAR_FIELDS) do
        local v = stmt[field]
        if type(v) == 'table' and owner_ok(v.owner) then
          fact.vars[key_of(v.owner, v.name)] = true
        end
      end
    elseif k == 'unsupported' then
      fact.unsafe = true
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    local fact = facts[procedure.key]
    for _, stmt in ipairs(procedure.body or {}) do walk_stmt(stmt, fact) end
  end
  local changed = true
  while changed do
    changed = false
    for _, procedure in ipairs(procedures or {}) do
      local fact = facts[procedure.key]
      for callee_key in pairs(fact.callees) do
        local callee = facts[callee_key]
        if callee == nil then
          if not fact.unsafe then fact.unsafe = true; changed = true end
          if not fact.touches_all then fact.touches_all = true; changed = true end
        else
          if callee.unsafe and not fact.unsafe then fact.unsafe = true; changed = true end
          if callee.touches_all and not fact.touches_all then
            fact.touches_all = true; changed = true
          end
          if callee.stops and not fact.stops then fact.stops = true; changed = true end
          for var_key in pairs(callee.vars) do
            if not fact.vars[var_key] then fact.vars[var_key] = true; changed = true end
          end
        end
      end
    end
  end
  for _, procedure in ipairs(procedures or {}) do
    local fact = facts[procedure.key]
    procedure.promotion_unsafe = fact.unsafe
    procedure.touches_all = fact.touches_all
    procedure.touched_vars = fact.vars
    procedure.stops = fact.stops
  end
  return facts
end

function P.stop_flags(procedures)
  local need = false
  for _, procedure in ipairs(procedures or {}) do
    if procedure.stops == nil then need = true break end
  end
  if need then P.mark_procedure_facts(procedures) end
  local stops = {}
  for _, procedure in ipairs(procedures or {}) do
    stops[procedure.key] = procedure.stops == true
  end
  return stops
end

return P
