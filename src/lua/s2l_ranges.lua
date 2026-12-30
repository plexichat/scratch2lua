-- List length groups and index ranges.
--
-- Lists that start at the same length and are mutated identically in every
-- basic block keep equal lengths for the life of the target, so a loop over
-- one list bounds an index into its siblings.  The range pass tracks integer
-- and list-length bounds for variables and procedure parameters; the emitter
-- uses them to drop redundant bounds checks, missing-item fallbacks and index
-- floors.
--
-- This module owns the group and per-procedure summaries and drives the
-- fixpoint; the expression facts live in s2l_range_facts and the statement
-- flow in s2l_range_flow.

local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local S = require("s2l_state")
local emit_util = S.emit_util
local facts = require("s2l_range_facts")
local flow = require("s2l_range_flow")
local range_expr_key = facts.range_expr_key
local list_key_of = facts.list_key_of
local copy_fact = facts.copy_fact

local M = {}

M.range_expr_key = range_expr_key
M.expr_fact = facts.expr_fact
M.expr_int = facts.expr_int
M.expr_is_integer = facts.expr_is_integer
M.index_bounds = facts.index_bounds
M.read_is_number = facts.read_is_number

function M.activate(target_name)
  facts.activate(target_name)
end

local RANGE_LIST_CALLS = {
  list_item = true, list_set = true, list_replace = true, list_index_of = true,
  list_length = true, list_contains = true, list_contents = true,
  list_add = true, list_insert = true, list_delete = true, list_remove = true,
  list_delete_all = true, insert = true, remove = true,
}

-- Lists that start at the same length and receive the same mutations in every
-- basic block keep equal lengths for the life of the target.
local function analyze_list_groups(target)
  local lists = target.lists or {}
  local init_len, local_keys = {}, {}
  for _, entry in ipairs(lists) do
    local name = entry.lua_name or entry.name
    local key = 'local\0' .. name
    init_len[key] = #(entry.items or {})
    local_keys[#local_keys + 1] = key
  end
  local blocks, unknown, proc_mut, proc_calls = {}, {}, {}, {}
  local function mark_unknown(key)
    if key then unknown[key] = true
    else for _, k in ipairs(local_keys) do unknown[k] = true end end
  end
  local function mutation_sig(stmt)
    local k, name, args = stmt.k, stmt.name, stmt.args or {}
    if k == 'tcall' then
      if name == 'insert' then return 'grow:append', list_key_of(args[1]) end
      if name == 'remove' then
        return 'shrink:' .. (args[2] and range_expr_key(args[2]) or 'last'), list_key_of(args[1])
      end
      if name == 'list_delete_all' then return 'clear', list_key_of(args[1]) end
      return nil
    end
    if k == 'call' then
      if name == 'list_add' then return 'grow:append', list_key_of(args[1]) end
      if name == 'list_insert' then
        local idx = args[2]
        if idx and idx.k == 'lit' and idx.value == 'last' then
          return 'grow:append', list_key_of(args[1])
        end
        return 'grow:' .. (idx and range_expr_key(idx) or '?'), list_key_of(args[1])
      end
      if name == 'list_delete' or name == 'list_remove' then
        return 'shrink:' .. (args[2] and range_expr_key(args[2]) or '?'), list_key_of(args[1])
      end
      if name == 'list_delete_all' then return 'clear', list_key_of(args[1]) end
    end
    return nil
  end
  local walk_body
  walk_body = function(body, proc_key)
    local block = { seq = {} }
    blocks[#blocks + 1] = block
    for _, stmt in ipairs(body or {}) do
      if type(stmt) == 'table' then
        local sig, lkey = mutation_sig(stmt)
        if sig then
          if lkey then
            local seq = block.seq[lkey]
            if not seq then seq = {}; block.seq[lkey] = seq end
            seq[#seq + 1] = sig
            local pm = proc_mut[proc_key]
            if pm then pm.lists[lkey] = true end
          else
            mark_unknown(nil)
            local pm = proc_mut[proc_key]
            if pm then pm.unknown = true end
          end
        end
        if (stmt.k == 'call' or stmt.k == 'tcall' or stmt.k == 'method') and
            not RANGE_LIST_CALLS[stmt.name] then
          for _, arg in ipairs(stmt.args or {}) do
            if type(arg) == 'table' and arg.k == 'list' then
              mark_unknown(list_key_of(arg))
              local pm = proc_mut[proc_key]
              if pm then pm.unknown = true end
            end
          end
        end
        if stmt.k == 'callproc' and proc_calls[proc_key] then
          local pc = proc_calls[proc_key]
          pc[#pc + 1] = stmt.key
        end
        if stmt.k == 'if' then
          walk_body(stmt.body, proc_key)
          walk_body(stmt.orelse, proc_key)
        elseif stmt.k == 'repeat' or stmt.k == 'forever' or stmt.k == 'repeat_until' or
            stmt.k == 'while' or stmt.k == 'foreach' then
          walk_body(stmt.body, proc_key)
        end
      end
    end
  end
  for _, proc in ipairs(target.parser.procedures or {}) do
    proc_mut[proc.key] = { lists = {}, unknown = false }
    proc_calls[proc.key] = {}
    walk_body(proc.body, proc.key)
  end
  for _, script in ipairs(target.parser.scripts or {}) do walk_body(script.body, nil) end
  local changed = true
  while changed do
    changed = false
    for key, calls in pairs(proc_calls) do
      local pm = proc_mut[key]
      for _, callee in ipairs(calls) do
        local cm = proc_mut[callee]
        if cm then
          if cm.unknown and not pm.unknown then pm.unknown = true; changed = true end
          for lkey in pairs(cm.lists) do
            if not pm.lists[lkey] then pm.lists[lkey] = true; changed = true end
          end
        elseif not pm.unknown then
          pm.unknown = true; changed = true
        end
      end
    end
  end
  local mutated, can_shrink = {}, {}
  for _, block in ipairs(blocks) do
    for lkey, seq in pairs(block.seq) do
      mutated[lkey] = true
      for _, sig in ipairs(seq) do
        if string.sub(sig, 1, 6) == 'shrink' or sig == 'clear' then can_shrink[lkey] = true end
      end
    end
  end
  for _, key in ipairs(local_keys) do
    if unknown[key] then mutated[key] = true; can_shrink[key] = true end
  end
  local sigs = {}
  for _, key in ipairs(local_keys) do
    if not unknown[key] then
      local parts = { tostring(init_len[key]) }
      for bi, block in ipairs(blocks) do
        local seq = block.seq[key]
        if seq then parts[#parts + 1] = bi .. '=' .. table.concat(seq, '|') end
      end
      sigs[key] = table.concat(parts, ';')
    end
  end
  local by_sig, group_of = {}, {}
  for _, key in ipairs(local_keys) do
    local sig = sigs[key]
    if sig then
      local group = by_sig[sig]
      if not group then group = {}; by_sig[sig] = group end
      group[#group + 1] = key
    end
  end
  for _, group in pairs(by_sig) do
    if #group >= 2 then
      for _, key in ipairs(group) do group_of[key] = group end
    end
  end
  return group_of, proc_mut, local_keys, init_len, can_shrink, mutated
end

local THREAD_CALLS = {
  broadcast = true, broadcast_and_wait = true, wait = true, wait_until = true,
  yield = true, create_clone = true, delete_clone = true, stop_other_scripts = true,
  stop_all = true, stop_this_script = true, ask_and_wait = true,
}

-- Transitive local/global writes of each procedure, so a custom-block call
-- invalidates only what the callee can actually touch.  A runtime call writes
-- no variable; only a custom block, a broadcast or an unsupported statement
-- can, and the last two clear the state outright.
local function analyze_proc_writes(target)
  local proc_writes = {}
  for _, proc in ipairs(target.parser.procedures or {}) do
    proc_writes[proc.key] = { locals = {}, globals = {}, all = false }
  end
  local callees = {}
  local function walk(node, bucket, calls)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == 'setvar' or k == 'changevar' or k == 'foreach' then
      if node.owner == 'global' then bucket.globals[node.name] = true
      else bucket.locals[node.name] = true end
    elseif k == 'assign' then
      if type(node.target) == 'table' and node.target.k == 'var' then
        if node.target.owner == 'global' then bucket.globals[node.target.name] = true
        else bucket.locals[node.target.name] = true end
      else
        bucket.all = true
      end
    elseif k == 'unsupported' then
      bucket.all = true
    elseif k == 'callproc' then
      calls[#calls + 1] = node.key
    elseif k == 'call' or k == 'tcall' or k == 'method' then
      if THREAD_CALLS[node.name] then bucket.all = true end
    end
    if k == 'if' then
      walk(node.cond, bucket, calls)
      for _, inner in ipairs(node.body or {}) do walk(inner, bucket, calls) end
      for _, inner in ipairs(node.orelse or {}) do walk(inner, bucket, calls) end
    elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or
        k == 'foreach' then
      for _, inner in ipairs(node.body or {}) do walk(inner, bucket, calls) end
    end
  end
  for _, proc in ipairs(target.parser.procedures or {}) do
    local calls = {}
    callees[proc.key] = calls
    for _, statement in ipairs(proc.body or {}) do walk(statement, proc_writes[proc.key], calls) end
  end
  for _ = 1, 16 do
    local changed = false
    for key, calls in pairs(callees) do
      local target_writes = proc_writes[key]
      for _, callee_key in ipairs(calls) do
        local callee_writes = proc_writes[callee_key]
        if callee_writes == nil or callee_writes.all then
          if not target_writes.all then target_writes.all = true; changed = true end
        else
          for name in pairs(callee_writes.locals) do
            if not target_writes.locals[name] then
              target_writes.locals[name] = true; changed = true
            end
          end
          for name in pairs(callee_writes.globals) do
            if not target_writes.globals[name] then
              target_writes.globals[name] = true; changed = true
            end
          end
        end
      end
    end
    if not changed then break end
  end
  return proc_writes
end

local LIST_WRITER_ARG = { list_add = 2, list_insert = 3, list_set = 3, list_replace = 3 }

-- A list is finite when no item can ever be Infinity or NaN: every value
-- written to it must be finite.  The project-wide classification gives up on
-- lists whose write values are only finite at one point, so the write sites
-- are re-checked with the range facts of the settled classification.
local function prove_finite_lists(target)
  local tname = target.name
  local current = emit_util.finite_local_lists[tname] or {}
  local init_ok = (emit_util.init_finite_local_lists or {})[tname] or {}
  local writes = {}
  local function walk(node)
    if type(node) ~= 'table' then return end
    local k = node.k
    if k == 'call' and LIST_WRITER_ARG[node.name] then
      local args = node.args or {}
      local list = args[1]
      local value = args[LIST_WRITER_ARG[node.name]]
      if type(list) == 'table' and list.k == 'list' and value ~= nil and
          list.owner ~= 'global' then
        local bucket = writes[list.name] or {}
        bucket[#bucket + 1] = { value = value, state = node._range }
        writes[list.name] = bucket
      end
    elseif k == 'tcall' and node.name == 'insert' then
      local args = node.args or {}
      local list = args[1]
      local value = args[2]
      if type(list) == 'table' and list.k == 'list' and value ~= nil and
          list.owner ~= 'global' then
        local bucket = writes[list.name] or {}
        bucket[#bucket + 1] = { value = value, state = node._range }
        writes[list.name] = bucket
      end
    end
    if k == 'if' then
      walk(node.cond)
      for _, inner in ipairs(node.body or {}) do walk(inner) end
      for _, inner in ipairs(node.orelse or {}) do walk(inner) end
    elseif k == 'repeat' or k == 'forever' or k == 'repeat_until' or k == 'while' or
        k == 'foreach' then
      for _, inner in ipairs(node.body or {}) do walk(inner) end
    end
  end
  for _, procedure in ipairs(target.parser.procedures or {}) do
    for _, statement in ipairs(procedure.body or {}) do walk(statement) end
  end
  for _, script in ipairs(target.parser.scripts or {}) do
    for _, statement in ipairs(script.body or {}) do walk(statement) end
  end
  local finite_locals = (emit_util.finite_locals or {})[tname] or {}
  local nonzero_locals = (emit_util.nonzero_locals or {})[tname] or {}
  local finite_globals = emit_util.finite_globals or {}
  local nonzero_globals = emit_util.nonzero_globals or {}
  local finite = {}
  for name in pairs(init_ok) do finite[name] = true end
  for name in pairs(current) do finite[name] = true end
  local changed = true
  while changed do
    changed = false
    emit_util.active_finite_lists = finite
    for name in pairs(finite) do
      local values = writes[name]
      if values then
        for _, write in ipairs(values) do
          local value = write.value
          if not (emit_util.expr_is_finite(value, finite_locals, finite_globals,
              nonzero_locals, nonzero_globals) or
              facts.expr_is_finite_at(value, write.state)) then
            finite[name] = nil
            changed = true
            break
          end
        end
      end
    end
  end
  emit_util.active_finite_lists = current
  return finite
end

-- Runs the whole pass for one target: attaches `_range` to every statement,
-- `_range_entry` to every body, and publishes the list groups.
function M.analyze(target)
  local group_of, proc_mut, local_keys, init_len, can_shrink, mutated = analyze_list_groups(target)
  local proc_writes = analyze_proc_writes(target)
  local proc_pure = {}
  for key, w in pairs(proc_writes) do
    local m = proc_mut[key]
    if not w.all and next(w.locals) == nil and next(w.globals) == nil and
        m ~= nil and not m.unknown and next(m.lists) == nil then
      proc_pure[key] = true
    end
  end
  local proc_param_count = {}
  for _, procedure in ipairs(target.parser.procedures or {}) do
    proc_param_count[procedure.key] = #(procedure.params or {})
  end
  facts.set_groups(target.name, group_of)
  local mutation_cache = setmetatable({}, { __mode = 'k' })
  local safe_calls = flow.SAFE_CALLS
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
        elseif not safe_calls[name] then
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
  local engine = flow.engine({
    group_of = group_of, proc_mut = proc_mut, local_keys = local_keys,
    proc_writes = proc_writes, proc_pure = proc_pure,
    proc_param_count = proc_param_count, body_mutations = body_mutations,
  })
  local procedures = target.parser.procedures or {}
  local scripts = target.parser.scripts or {}
  local proc_params = {}
  local function initial_state(procedure)
    local state = { vars = {}, epochs = {}, len_min = {}, len_exact = {}, params = {}, exprs = {} }
    for _, key in ipairs(local_keys) do
      if not can_shrink[key] then state.len_min[key] = init_len[key] or 0 end
      if not mutated[key] then state.len_exact[key] = init_len[key] or 0 end
    end
    if procedure then
      local pf = proc_params[procedure.key]
      if pf then
        for name, fact in pairs(pf) do state.params[name] = copy_fact(fact) end
      end
    end
    return state
  end
  for _ = 1, 6 do
    engine.reset_calls()
    for _, procedure in ipairs(procedures) do
      local state = initial_state(procedure)
      procedure._range_entry = state
      engine.analyze_body(procedure.body, state)
    end
    for _, script in ipairs(scripts) do
      local state = initial_state(nil)
      script._range_entry = state
      engine.analyze_body(script.body, state)
    end
    local sites = engine.call_sites()
    local changed = false
    local new_params = {}
    for _, procedure in ipairs(procedures) do
      local facts_for_proc = sites[procedure.key]
      local pf = {}
      if facts_for_proc then
        for index, param in ipairs(procedure.params or {}) do
          local collected = facts_for_proc[index]
          if collected and #collected > 0 then
            local acc = collected[1]
            for i = 2, #collected do acc = engine.join_fact(acc, collected[i]) end
            if acc then pf[param.lua_name] = acc end
          end
        end
      end
      new_params[procedure.key] = pf
      local old = proc_params[procedure.key] or {}
      for name, fact in pairs(pf) do
        if not facts.fact_equal(fact, old[name]) then changed = true end
      end
      for name in pairs(old) do
        if pf[name] == nil then changed = true end
      end
    end
    proc_params = new_params
    if not changed then break end
  end
  return prove_finite_lists(target)
end

return M
