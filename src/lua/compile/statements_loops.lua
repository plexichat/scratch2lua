-- ---------------------------------------------------------------------------
-- Loop and control-flow statement emission
-- ---------------------------------------------------------------------------

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local unparen = core.unparen
local numstr = core.numstr
local project_mod = deps.project
local strip_case_fold = deps.idiomatic_expr.strip_case_fold
local const = project_mod.const
local ensure_hidden_var = project_mod.ensure_hidden_var
local builder_mod = deps.builder
local ref_prim = builder_mod.ref_prim
local ref_input = builder_mod.ref_input
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler
local strip_last_yield = compiler_mod.strip_last_yield
local list_may_break = compiler_mod.list_may_break

local M = {}

function Compiler:count_expr(stmt, ctx, parent)
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
  if ok_start and start == 1 and (not stmt.step or (ok_step and step == 1)) then
    return self:expr(stmt.limit, ctx, parent)
  end
  local diff = { kind = "binop", op = "-", a = stmt.limit, b = stmt.start, line = stmt.line }
  local quotient = { kind = "binop", op = "/", a = diff, b = { kind = "num", value = step }, line = stmt.line }
  local mathop = {
    kind = "call",
    fn = { kind = "index", obj = { kind = "name", name = "scratch" }, key = { kind = "str", value = "mathop" } },
    args = { { kind = "str", value = "floor" }, quotient },
    line = stmt.line,
  }
  local plus = { kind = "binop", op = "+", a = mathop, b = { kind = "int", value = 1 }, line = stmt.line }
  return self:expr(plus, ctx, parent)
end

function Compiler:build_numfor_condition(v, limit_ref, step_const, step_ref, flag, parent)
  local var_ref = { kind = "var", name = v.name, id = v.id }
  local function compare(opcode, a_ref, b_ref)
    local id = self.builder:add(opcode, parent)
    self.builder:set_inputs(id, {
      OPERAND1 = ref_input(a_ref, 10, false),
      OPERAND2 = ref_input(b_ref, 10, false),
    })
    return id
  end
  local function negate(id)
    local nid = self.builder:add("operator_not", parent)
    self.builder:set_inputs(nid, { OPERAND = { 2, id } })
    return nid
  end
  local function and_ids(a, b)
    local id = self.builder:add("operator_and", parent)
    self.builder:set_inputs(id, { OPERAND1 = { 2, a }, OPERAND2 = { 2, b } })
    return id
  end
  local cond
  if step_const then
    if step_const > 0 then
      cond = negate(compare("operator_gt", var_ref, limit_ref))
    else
      cond = negate(compare("operator_lt", var_ref, limit_ref))
    end
  else
    local step_gt0 = compare("operator_gt", step_ref, ref_prim(0, 4))
    local le = negate(compare("operator_gt", var_ref, limit_ref))
    local and1 = and_ids(step_gt0, le)
    local step_lt0 = compare("operator_lt", step_ref, ref_prim(0, 4))
    local ge = negate(compare("operator_lt", var_ref, limit_ref))
    local and2 = and_ids(step_lt0, ge)
    local orid = self.builder:add("operator_or", parent)
    self.builder:set_inputs(orid, { OPERAND1 = { 2, and1 }, OPERAND2 = { 2, and2 } })
    cond = orid
  end
  if flag then
    local fz = self:flag_zero_block(flag, parent)
    cond = and_ids(cond, fz.id)
  end
  return cond
end

function Compiler:numfor_break(stmt, ctx, parent)
  local var = stmt.var
  local first, last = nil, nil
  local function emit(opcode, opts, inputs)
    local id = self.builder:add(opcode, last or parent, opts)
    if inputs then self.builder:set_inputs(id, inputs) end
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  local function emit_set(v, expr, default_type)
    local id = self.builder:add("data_setvariableto", last or parent, {
      fields = { VARIABLE = { v.name, v.id } },
    })
    self.builder:set_inputs(id, { VALUE = self:value_input(expr, ctx, id, default_type or 10) })
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  local flag = ensure_hidden_var(ctx.target, "break", "")
  emit_set(flag, { kind = "int", value = 0, line = stmt.line }, 10)
  local v = ensure_hidden_var(ctx.target, var == "_" and "i" or var, "")
  emit_set(v, stmt.start, 4)
  local ok_limit, limit_val = pcall(const, stmt.limit, self.env)
  local limit_ref
  if ok_limit and (type(limit_val) == "number" or type(limit_val) == "string") then
    limit_ref = ref_prim(limit_val, type(limit_val) == "number" and 4 or 10)
  else
    local lv = ensure_hidden_var(ctx.target, "limit", "")
    emit_set(lv, stmt.limit, 4)
    limit_ref = { kind = "var", name = lv.name, id = lv.id }
  end
  local step_const, step_ref = nil, nil
  if stmt.step then
    local ok_step, sv = pcall(const, stmt.step, self.env)
    if ok_step and type(sv) == "number" then step_const = sv end
  else
    step_const = 1
  end
  if step_const then
    if step_const == 0 then fail(stmt, "numeric for step must not be zero") end
    step_ref = ref_prim(step_const, 4)
  else
    local sv = ensure_hidden_var(ctx.target, "step", "")
    emit_set(sv, stmt.step, 4)
    step_ref = { kind = "var", name = sv.name, id = sv.id }
  end
  local loopid = self.builder:add("control_while", last)
  self.builder:link(last, loopid)
  last = loopid
  local cond_id = self:build_numfor_condition(v, limit_ref, step_const, step_ref, flag, loopid)
  local inputs = { CONDITION = { 2, cond_id } }
  ctx:push()
  if var ~= "_" then ctx:bind(var, { kind = "var", name = v.name, id = v.id }) end
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  local sub, sublast = self:sequence(stmt.body or {}, ctx, loopid, { break_flag = flag, strip_yield = true })
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  local inc = self.builder:add("data_changevariableby", sublast or loopid, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(inc, { VALUE = ref_input(step_ref, 4) })
  if sublast then self.builder:link(sublast, inc) else sub = inc end
  inputs.SUBSTACK = { 2, sub or inc }
  self.builder:set_inputs(loopid, inputs)
  ctx:pop()
  return first, loopid
end

local function delete_all_loop_list(compiler, stmt, ctx)
  local start = unparen(stmt.start)
  if not (is_node(start) and start.kind == "unop" and start.op == "#") then return nil end
  local list = compiler:resolve_list(start.a, ctx)
  if not list then return nil end
  local ok_step, step = pcall(const, stmt.step, compiler.env)
  if not ok_step or step ~= -1 then return nil end
  local body = stmt.body or {}
  if #body ~= 1 then return nil end
  local only = body[1]
  if not (is_node(only) and only.kind == "assign") then return nil end
  local lhs = only.lhs or {}
  local rhs = only.rhs or {}
  if #lhs ~= 1 or #rhs ~= 1 then return nil end
  local target = unparen(lhs[1])
  if not (is_node(target) and target.kind == "index") then return nil end
  local target_list = compiler:resolve_list(target.obj, ctx)
  if not target_list or target_list.id ~= list.id then return nil end
  local key = unparen(target.key)
  if not (is_node(key) and key.kind == "name" and key.name == stmt.var) then return nil end
  local value = unparen(rhs[1])
  if not (is_node(value) and value.kind == "nil") then return nil end
  return list, stmt.limit
end

function Compiler:numfor(stmt, ctx, parent)
  local delete_list, delete_limit = delete_all_loop_list(self, stmt, ctx)
  if delete_list then
    local ok_limit, limit = pcall(const, delete_limit, self.env)
    if ok_limit and limit == 1 then
      local id = self.builder:add("data_deletealloflist", parent, {
        fields = { LIST = { delete_list.name, delete_list.id } },
      })
      return id, id
    end
    local id = self.builder:add("control_repeat", parent)
    local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { delete_list.name, delete_list.id } } })
    local sub = self.builder:add("operator_subtract", id)
    self.builder:set_inputs(sub, {
      NUM1 = { 3, len, { 4, "" } },
      NUM2 = self:value_input(delete_limit, ctx, sub, 4),
    })
    local plus = self.builder:add("operator_add", id)
    self.builder:set_inputs(plus, {
      NUM1 = { 3, sub, { 4, "" } },
      NUM2 = { 1, { 4, "1" } },
    })
    local del = self.builder:add("data_deleteoflist", id, { fields = { LIST = { delete_list.name, delete_list.id } } })
    local dlen = self.builder:add("data_lengthoflist", del, { fields = { LIST = { delete_list.name, delete_list.id } } })
    self.builder:set_inputs(del, { INDEX = { 3, dlen, { 4, "" } } })
    self.builder:set_inputs(id, { TIMES = { 3, plus, { 4, "" } }, SUBSTACK = { 2, del } })
    return id, id
  end
  if list_may_break(stmt.body or {}) then return self:numfor_break(stmt, ctx, parent) end
  local var = stmt.var
  local times = nil
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_limit, limit = pcall(const, stmt.limit, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
  if ok_step and type(step) == "number" and step == 0 then
    fail(stmt, "numeric for step must not be zero")
  end
  if ok_start and ok_limit and ok_step and type(start) == "number"
      and type(limit) == "number" and type(step) == "number" then
    times = math.floor((limit - start) / step) + 1
  end
  if var == "_" then
    local id = self.builder:add("control_repeat", parent)
    local times_ref
    if times then
      times_ref = ref_prim(times, 4)
    elseif ok_start and start == 1 and (not stmt.step or (ok_step and step == 1)) then
      times_ref = self:expr(stmt.limit, ctx, id)
    else
      fail(stmt, "dynamic numeric for needs a constant start/step")
    end
    self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4) })
    ctx:push()
    local sub = self:sequence(stmt.body or {}, ctx, id, { strip_yield = true })
    ctx:pop()
    if sub then self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub } }) end
    return id, id
  end
  local v = ensure_hidden_var(ctx.target, var, "")
  local setid = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(setid, { VALUE = self:value_input(stmt.start, ctx, setid, 4) })
  local rid = self.builder:add("control_repeat", setid)
  self.builder:link(setid, rid)
  local times_ref = times and ref_prim(times, 4) or self:count_expr(stmt, ctx, rid)
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4) })
  ctx:push()
  ctx:bind(var, { kind = "var", name = v.name, id = v.id })
  local sub, sublast = self:sequence(stmt.body or {}, ctx, rid, { strip_yield = true })
  ctx:pop()
  local change = self.builder:add("data_changevariableby", sublast or rid, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(change, { VALUE = { 1, { 4, numstr(step) } } })
  if sublast then self.builder:link(sublast, change) else sub = change end
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub or change } })
  return setid, rid
end

function Compiler:genfor(stmt, ctx, parent)
  local vars = stmt.vars or {}
  local exprs = stmt.exprs or {}
  if #vars == 0 then fail(stmt, "generic for needs at least one loop variable") end
  if #vars > 2 then fail(stmt, "generic for with more than 2 loop variables is not supported") end
  if #exprs ~= 1 then fail(stmt, "generic for supports only a single ipairs(list) iterator") end
  local iter = unparen(exprs[1])
  if not (is_node(iter) and iter.kind == "call" and is_node(iter.fn) and iter.fn.kind == "name") then
    fail(stmt, "generic for iterator is not supported; only ipairs(list) can be lowered to Scratch list blocks")
  end
  local fname = iter.fn.name
  if fname == "pairs" then
    fail(stmt, "pairs(...) is not supported in generic for; only ipairs(list) can be lowered to Scratch list blocks")
  end
  if fname ~= "ipairs" then
    fail(stmt, "generic for iterator '" .. tostring(fname) .. "' is not supported; only ipairs(list) can be lowered to Scratch list blocks")
  end
  local args = iter.args or {}
  if #args ~= 1 then fail(stmt, "ipairs(...) expects exactly one list argument") end
  local l = self:resolve_list(args[1], ctx)
  if not l then fail(stmt, "ipairs(...) requires a Scratch list") end
  if l.table_binding then l.table_binding.array_used = true end
  local body = strip_last_yield(stmt.body or {}, ctx)
  local has_break = list_may_break(stmt.body or {})
  local first, last = nil, nil
  local function emit(opcode, opts, inputs)
    local id = self.builder:add(opcode, last or parent, opts)
    if inputs then self.builder:set_inputs(id, inputs) end
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  local flag = nil
  if has_break then
    flag = ensure_hidden_var(ctx.target, "break", "")
    emit("data_setvariableto", { fields = { VARIABLE = { flag.name, flag.id } } }, { VALUE = { 1, { 10, "0" } } })
  end
  local idx = ensure_hidden_var(ctx.target, vars[1], "")
  emit("data_setvariableto", { fields = { VARIABLE = { idx.name, idx.id } } }, { VALUE = { 1, { 4, "1" } } })
  local val = nil
  if vars[2] then val = ensure_hidden_var(ctx.target, vars[2], "") end
  local loopid = self.builder:add("control_while", last)
  self.builder:link(last, loopid)
  last = loopid
  local len = self.builder:add("data_lengthoflist", loopid, { fields = { LIST = { l.name, l.id } } })
  local gt = self.builder:add("operator_gt", loopid)
  self.builder:set_inputs(gt, {
    OPERAND1 = ref_input({ kind = "var", name = idx.name, id = idx.id }, 10, false),
    OPERAND2 = { 3, len, { 4, "" } },
  })
  local le = self.builder:add("operator_not", loopid)
  self.builder:set_inputs(le, { OPERAND = { 2, gt } })
  local cond_id = le
  if flag then
    local fz = self:flag_zero_block(flag, loopid)
    local andid = self.builder:add("operator_and", loopid)
    self.builder:set_inputs(andid, { OPERAND1 = { 2, le }, OPERAND2 = { 2, fz.id } })
    cond_id = andid
  end
  local inputs = { CONDITION = { 2, cond_id } }
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  ctx:bind(vars[1], { kind = "var", name = idx.name, id = idx.id })
  if vars[2] then ctx:bind(vars[2], { kind = "var", name = val.name, id = val.id }) end
  local sub_first, sub_last = nil, nil
  if val then
    local setv = self.builder:add("data_setvariableto", loopid, {
      fields = { VARIABLE = { val.name, val.id } },
    })
    local item = self.builder:add("data_itemoflist", setv, { fields = { LIST = { l.name, l.id } } })
    self.builder:set_inputs(item, { INDEX = ref_input({ kind = "var", name = idx.name, id = idx.id }, 4, false) })
    self.builder:set_inputs(setv, { VALUE = { 3, item, { 10, "" } } })
    sub_first, sub_last = setv, setv
  end
  local bf, bl = self:sequence(body, ctx, sub_last or loopid, { break_flag = flag })
  if bf then
    if sub_last then self.builder:link(sub_last, bf) else sub_first = bf end
    sub_last = bl
  end
  local inc = self.builder:add("data_changevariableby", sub_last or loopid, {
    fields = { VARIABLE = { idx.name, idx.id } },
  })
  self.builder:set_inputs(inc, { VALUE = { 1, { 4, "1" } } })
  if sub_last then self.builder:link(sub_last, inc) else sub_first = inc end
  sub_last = inc
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  inputs.SUBSTACK = { 2, sub_first }
  self.builder:set_inputs(loopid, inputs)
  return first, loopid
end

local function warp_tick_guard(expr)
  local e = unparen(expr)
  if not is_node(e) then return nil end
  if e.kind == "methodcall" and e.name == "warp_tick" then
    local obj = unparen(e.obj)
    if is_node(obj) and obj.kind == "name"
        and (obj.name == "self" or obj.name == "stage" or obj.name == "scratch") then
      if #(e.args or {}) == 0 then return "guard" end
      return "invalid"
    end
  elseif e.kind == "call" then
    local fn = unparen(e.fn)
    if is_node(fn) and fn.kind == "index" and fn.key and fn.key.value == "warp_tick" then
      local obj = unparen(fn.obj)
      if is_node(obj) and obj.kind == "name" and obj.name == "scratch" then
        if #(e.args or {}) == 0 then return "guard" end
        return "invalid"
      end
    end
  end
  return nil
end

function Compiler:if_cond_const(cond)
  local form = warp_tick_guard(cond)
  if form == "guard" then return true, false end
  if form == "invalid" then return false end
  local ok, value = pcall(const, cond, self.env)
  if not ok then return false end
  return true, value
end

function Compiler:choose_if_branch(stmt)
  local conds = stmt.conds or {}
  local i = 1
  while i <= #conds do
    local ok, value = self:if_cond_const(conds[i])
    if not ok then return nil, false end
    if value ~= nil and value ~= false then
      return (stmt.blocks or {})[i] or {}, true
    end
    i = i + 1
  end
  return stmt.elsebody or {}, true
end

function Compiler:strip_warp_guards(stmt)
  local conds, blocks = stmt.conds or {}, stmt.blocks or {}
  local kept_conds, kept_blocks = {}, {}
  local dropped = false
  for i, cond in ipairs(conds) do
    if warp_tick_guard(cond) == "guard" then
      dropped = true
    else
      kept_conds[#kept_conds + 1] = cond
      kept_blocks[#kept_blocks + 1] = blocks[i]
    end
  end
  if not dropped then return stmt end
  local out = {}
  for key, value in pairs(stmt) do out[key] = value end
  out.conds, out.blocks = kept_conds, kept_blocks
  return out
end

function Compiler:if_clause(stmt, index, ctx, parent)
  local conds, blocks = stmt.conds or {}, stmt.blocks or {}
  local last = index == #conds
  local has_else = (not last) or (stmt.elsebody and #stmt.elsebody > 0)
  local pre = self:pre_new(parent)
  local saved_pre = ctx.pre
  ctx.pre = pre
  local id = self.builder:add(has_else and "control_if_else" or "control_if", parent)
  local cond_input = self:bool_input(conds[index], ctx, id)
  ctx.pre = saved_pre
  local first = id
  if pre.first then
    self.builder:link(pre.last, id)
    self.builder.blocks[id].parent = pre.last
    first = pre.first
  end
  local inputs = { CONDITION = cond_input }
  ctx:push()
  local sub = self:sequence(blocks[index] or {}, ctx, id)
  ctx:pop()
  if sub then inputs.SUBSTACK = { 2, sub } end
  if has_else then
    local nested = nil
    if not last then
      nested = self:if_clause(stmt, index + 1, ctx, id)
    elseif stmt.elsebody and #stmt.elsebody > 0 then
      ctx:push()
      nested = self:sequence(stmt.elsebody, ctx, id)
      ctx:pop()
    end
    if nested then inputs.SUBSTACK2 = { 2, nested } end
  end
  self.builder:set_inputs(id, inputs)
  return first, id
end

local function nan_zero_guard_stmt(stmt)
  local conds, blocks = stmt.conds or {}, stmt.blocks or {}
  if #conds ~= 1 or (stmt.elsebody and #stmt.elsebody > 0) then return false end
  local cond = unparen(conds[1])
  if not (is_node(cond) and cond.kind == "binop" and cond.op == "~=") then return false end
  local a, b = unparen(cond.a), unparen(cond.b)
  if not (is_node(a) and a.kind == "name" and is_node(b) and b.kind == "name" and
      a.name == b.name and a.name:match("^_nz%d+(_%d+)?$")) then
    return false
  end
  local block = blocks[1] or {}
  if #block ~= 1 then return false end
  local assignment = block[1]
  if not (is_node(assignment) and assignment.kind == "assign") then return false end
  local lhs, rhs = assignment.lhs or {}, assignment.rhs or {}
  if #lhs ~= 1 or #rhs ~= 1 then return false end
  local target = unparen(lhs[1])
  if not (is_node(target) and target.kind == "name" and target.name == a.name) then return false end
  local value = unparen(rhs[1])
  return is_node(value) and (value.kind == "int" or value.kind == "num") and value.value == 0
end

function Compiler:if_stmt(stmt, ctx, parent)
  if nan_zero_guard_stmt(stmt) then return nil, nil end
  stmt = self:strip_warp_guards(stmt)
  local chosen, folded = self:choose_if_branch(stmt)
  if folded then
    if not chosen or #chosen == 0 then return nil, nil end
    ctx:push()
    local f, l = self:sequence(chosen, ctx, parent)
    ctx:pop()
    return f, l
  end
  local first, id = self:if_clause(stmt, 1, ctx, parent)
  return first, id
end

function Compiler:while_stmt(stmt, ctx, parent)
  local body = strip_last_yield(stmt.body or {}, ctx)
  local has_break = list_may_break(stmt.body or {})
  if not has_break then
    if is_node(stmt.e) and stmt.e.kind == "true" then
      local id = self.builder:add("control_forever", parent)
      ctx:push()
      local sub = self:sequence(body, ctx, id)
      ctx:pop()
      if sub then self.builder:set_inputs(id, { SUBSTACK = { 2, sub } }) end
      return id, id
    end
    if is_node(stmt.e) and stmt.e.kind == "unop" and stmt.e.op == "not" and #body == 0 then
      local id = self.builder:add("control_wait_until", parent)
      self.builder:set_inputs(id, { CONDITION = self:bool_input_no_pre(stmt.e.a, ctx, id) })
      return id, id
    end
    local id = self.builder:add("control_while", parent)
    local inputs = { CONDITION = self:bool_input_no_pre(stmt.e, ctx, id) }
    ctx:push()
    local sub = self:sequence(body, ctx, id)
    ctx:pop()
    if sub then inputs.SUBSTACK = { 2, sub } end
    self.builder:set_inputs(id, inputs)
    return id, id
  end
  local flag = ensure_hidden_var(ctx.target, "break", "")
  local setid = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { flag.name, flag.id } },
  })
  self.builder:set_inputs(setid, { VALUE = { 1, { 10, "0" } } })
  local id = self.builder:add("control_while", setid)
  self.builder:link(setid, id)
  local inputs = {}
  if is_node(stmt.e) and stmt.e.kind == "true" then
    local fz = self:flag_zero_block(flag, id)
    inputs.CONDITION = { 2, fz.id }
  else
    local andid = self.builder:add("operator_and", id)
    local fz = self:flag_zero_block(flag, andid)
    self.builder:set_inputs(andid, {
      OPERAND1 = self:bool_input_no_pre(stmt.e, ctx, andid),
      OPERAND2 = { 2, fz.id },
    })
    inputs.CONDITION = { 2, andid }
  end
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  local sub = self:sequence(body, ctx, id, { break_flag = flag })
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  return setid, id
end

function Compiler:predeclare_repeat_locals(stmts, ctx)
  local map = {}
  local cond_bindings = {}
  ctx:push()
  for _, stmt in ipairs(stmts or {}) do
    if stmt.kind == "local" then
      local names = stmt.names or {}
      local rhs_list = stmt.rhs or {}
      local bindings = {}
      for i, name in ipairs(names) do
        local rhs = rhs_list[i]
        if rhs == nil then rhs = { kind = "nil", line = stmt.line } end
        local binding = nil
        local casefold = strip_case_fold(rhs)
        if casefold then
          binding = { kind = "casefold", expr = casefold, name = name, line = rhs.line }
        elseif rhs.kind == "function" then
          binding = { kind = "function", proto = rhs.proto, name = name, line = rhs.line }
        elseif rhs.kind == "name" then
          local b = ctx:lookup(rhs.name)
          if b and b.kind == "function" then binding = b end
        end
        if not binding then
          local target = self:resolve_target(rhs, ctx)
          if target then binding = target end
        end
        if not binding and unparen(rhs).kind ~= "str" then
          local lb = self:resolve_list(rhs, ctx)
          if lb then binding = lb end
        end
        if not binding and unparen(rhs).kind ~= "str" then
          local vt = self:resolve_vartable(rhs, ctx)
          if vt then binding = vt end
        end
        if not binding then
          if rhs.kind == "table" then
            binding = self:allocate_table_bindings(rhs, ctx, name, 1)
          else
            local v = ensure_hidden_var(ctx.target, name, "")
            binding = { kind = "var", name = v.name, id = v.id }
            self:mark_length_alias(binding, rhs, ctx)
          end
        end
        bindings[i] = binding
      end
      map[stmt] = bindings
      for i, name in ipairs(names) do
        ctx:bind(name, bindings[i])
        cond_bindings[#cond_bindings + 1] = { name = name, binding = bindings[i] }
      end
    elseif stmt.kind == "localfunc" then
      local name = stmt.names and stmt.names[1]
      if name then
        local binding = { kind = "function", proto = stmt.proto, name = name, line = stmt.line }
        map[stmt] = binding
        ctx:bind(name, binding)
        cond_bindings[#cond_bindings + 1] = { name = name, binding = binding }
      end
    end
  end
  ctx:pop()
  return map, cond_bindings
end

function Compiler:repeat_stmt(stmt, ctx, parent)
  -- The duplicated first iteration is a do-while body: keep its trailing
  -- yield so it ends the frame there, matching the Lua runtime.  The while
  -- body can drop it because a Scratch loop yields at the end of each branch.
  local raw_body = stmt.body or {}
  local body = strip_last_yield(raw_body, ctx)
  local has_break = list_may_break(raw_body)
  local flag = nil
  local first, last = nil, nil
  if has_break then
    flag = ensure_hidden_var(ctx.target, "break", "")
    local setid = self.builder:add("data_setvariableto", parent, {
      fields = { VARIABLE = { flag.name, flag.id } },
    })
    self.builder:set_inputs(setid, { VALUE = { 1, { 10, "0" } } })
    first, last = setid, setid
  end
  local predeclared, cond_bindings = self:predeclare_repeat_locals(raw_body, ctx)
  ctx.predeclared_stack = ctx.predeclared_stack or {}
  ctx.predeclared_stack[#ctx.predeclared_stack + 1] = predeclared
  ctx.loops[#ctx.loops + 1] = { flag = flag }
  ctx:push()
  local bf, bl = self:sequence(raw_body, ctx, last or parent, { break_flag = flag })
  ctx:pop()
  if bf then
    if last then self.builder:link(last, bf) else first = bf end
    last = bl
  end
  local id = self.builder:add("control_while", last or parent)
  local negated = { kind = "unop", op = "not", a = stmt.e, line = stmt.line }
  local inputs = {}
  ctx:push()
  for _, b in ipairs(cond_bindings) do ctx:bind(b.name, b.binding) end
  if flag then
    local andid = self.builder:add("operator_and", id)
    local fz = self:flag_zero_block(flag, andid)
    self.builder:set_inputs(andid, {
      OPERAND1 = self:bool_input_no_pre(negated, ctx, andid),
      OPERAND2 = { 2, fz.id },
    })
    inputs.CONDITION = { 2, andid }
  else
    inputs.CONDITION = self:bool_input_no_pre(negated, ctx, id)
  end
  ctx:pop()
  ctx:push()
  local sub = self:sequence(body, ctx, id, { break_flag = flag })
  ctx:pop()
  ctx.loops[#ctx.loops] = nil
  ctx.predeclared_stack[#ctx.predeclared_stack] = nil
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  if last then
    self.builder:link(last, id)
    return first, id
  end
  return id, id
end

return M
end
