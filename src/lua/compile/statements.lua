return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local unparen = core.unparen
local numstr = core.numstr
local null = core.null
local array = core.array
local project_mod = deps.project
local project = project_mod.project
local const = project_mod.const
local const_str = project_mod.const_str
local find_var = project_mod.find_var
local find_list = project_mod.find_list
local ensure_var = project_mod.ensure_var
local ensure_hidden_var = project_mod.ensure_hidden_var
local ensure_list = project_mod.ensure_list
local ensure_broadcast = project_mod.ensure_broadcast
local canonical_broadcast = project_mod.canonical_broadcast
local builder_mod = deps.builder
local ref_prim = builder_mod.ref_prim
local ref_input = builder_mod.ref_input
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler
local METHOD_NAMES = compiler_mod.METHOD_NAMES
local same_path = compiler_mod.same_path
local strip_last_yield = compiler_mod.strip_last_yield
local list_may_break = compiler_mod.list_may_break

local M = {}

function Compiler:allocate_table_bindings(expr, ctx, base_name, depth)
  if depth > 2 then fail(expr, "nested tables deeper than depth 2 are not supported") end
  local fields = expr.fields or {}
  local all_pos, all_key = true, true
  for _, f in ipairs(fields) do
    if f.fkind == 0 then all_key = false
    elseif f.fkind == 1 then all_pos = false
    else fail(expr, "unsupported table field") end
  end
  if not all_pos and not all_key then
    fail(expr, "mixed array/keyed table initializers are not supported")
  end
  local l = ensure_list(ctx.target, base_name, {})
  local field_map, children = nil, nil
  local slot = 0
  for _, f in ipairs(fields) do
    local key_name, child_base
    if f.fkind == 0 then
      slot = slot + 1
      key_name = slot
      child_base = base_name .. "[" .. slot .. "]"
    else
      local key = const_str(f.key, self.env, "table field key")
      if field_map and field_map[key] then fail(expr, "duplicate table field '" .. key .. "'") end
      slot = slot + 1
      key_name = key
      child_base = base_name .. "." .. key
      field_map = field_map or {}
      field_map[key] = slot
    end
    local value = f.value
    if is_node(value) and value.kind == "table" then
      if depth >= 2 then fail(value, "nested tables deeper than depth 2 are not supported") end
      local child = self:allocate_table_bindings(value, ctx, child_base, depth + 1)
      children = children or {}
      children[key_name] = child
    end
  end
  return { kind = "listobj", name = l.name, id = l.id, binding = l,
    fields = field_map, children = children, is_table = true }
end

function Compiler:emit_table_into(expr, ctx, state, base_name, depth, preallocated)
  local tree = preallocated or self:allocate_table_bindings(expr, ctx, base_name, depth)
  local l = tree.binding
  local function emit(opcode, opts)
    local id = self.builder:add(opcode, state.last or state.parent, opts)
    if state.last then self.builder:link(state.last, id) else state.first = id end
    state.last = id
    return id
  end
  emit("data_deletealloflist", { fields = { LIST = { l.name, l.id } } })
  local slot = 0
  for _, f in ipairs(expr.fields or {}) do
    local key_name, child_base
    if f.fkind == 0 then
      slot = slot + 1
      key_name = slot
      child_base = base_name .. "[" .. slot .. "]"
    else
      local key = const_str(f.key, self.env, "table field key")
      slot = slot + 1
      key_name = key
      child_base = base_name .. "." .. key
    end
    local value = f.value
    if is_node(value) and value.kind == "table" then
      local child = tree.children and tree.children[key_name]
      if not child then child = self:allocate_table_bindings(value, ctx, child_base, depth + 1) end
      self:emit_table_into(value, ctx, state, child_base, depth + 1, child)
      local add = emit("data_addtolist", { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(add, { ITEM = { 1, { 10, "" } } })
    else
      if value and self:resolve_list(value, ctx) then
        fail(value, "table field values must be table literals or scalars, not lists")
      end
      local add = emit("data_addtolist", { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(add, { ITEM = self:value_input(value, ctx, add, 10) })
    end
  end
  return tree
end

function Compiler:stmt(stmt, ctx, parent)
  local k = stmt.kind
  if k == "expr" then
    return self:call_stmt(stmt.e, ctx, parent)
  elseif k == "assign" then
    return self:assign(stmt, ctx, parent)
  elseif k == "local" then
    local names = stmt.names or {}
    local rhs_list = stmt.rhs or {}
    local pending = {}
    local first, last = nil, nil
    local predeclared = ctx.predeclared_stack and ctx.predeclared_stack[#ctx.predeclared_stack]
    local pre_bindings = predeclared and predeclared[stmt]
    for i, name in ipairs(names) do
      local rhs = rhs_list[i]
      if rhs == nil then rhs = { kind = "nil", line = stmt.line } end
      local binding = pre_bindings and pre_bindings[i]
      if binding then
        if binding.kind == "var" then
          local id = self.builder:add("data_setvariableto", last or parent, {
            fields = { VARIABLE = { binding.name, binding.id } },
          })
          self.builder:set_inputs(id, { VALUE = self:value_input(rhs, ctx, id, 10) })
          if last then self.builder:link(last, id) else first = id end
          last = id
        elseif binding.is_table then
          local state = { first = first, last = last, parent = parent }
          binding = self:emit_table_into(rhs, ctx, state, name, 1, binding)
          first, last = state.first, state.last
        end
      else
        if rhs.kind == "function" then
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
        if not binding then
          if rhs.kind == "table" then
            local state = { first = first, last = last, parent = parent }
            binding = self:emit_table_into(rhs, ctx, state, name, 1)
            first, last = state.first, state.last
          else
            local v = ensure_hidden_var(ctx.target, name, "")
            local id = self.builder:add("data_setvariableto", last or parent, {
              fields = { VARIABLE = { v.name, v.id } },
            })
            self.builder:set_inputs(id, { VALUE = self:value_input(rhs, ctx, id, 10) })
            if last then self.builder:link(last, id) else first = id end
            last = id
            binding = { kind = "var", name = v.name, id = v.id }
          end
        end
      end
      pending[#pending + 1] = { name = name, binding = binding }
    end
    for _, p in ipairs(pending) do ctx:bind(p.name, p.binding) end
    return first, last
  elseif k == "localfunc" then
    local name = stmt.names and stmt.names[1]
    if not name then fail(stmt, "local function needs a name") end
    if stmt.proto and stmt.proto.is_vararg then fail(stmt, "vararg functions are not supported") end
    local predeclared = ctx.predeclared_stack and ctx.predeclared_stack[#ctx.predeclared_stack]
    local binding = predeclared and predeclared[stmt]
    if not binding then
      binding = { kind = "function", proto = stmt.proto, name = name, line = stmt.line }
    end
    ctx:bind(name, binding)
    return nil, nil
  elseif k == "numfor" then
    return self:numfor(stmt, ctx, parent)
  elseif k == "genfor" then
    return self:genfor(stmt, ctx, parent)
  elseif k == "if" then
    return self:if_stmt(stmt, ctx, parent)
  elseif k == "while" then
    return self:while_stmt(stmt, ctx, parent)
  elseif k == "repeat" then
    return self:repeat_stmt(stmt, ctx, parent)
  elseif k == "return" then
    if stmt.rhs and #stmt.rhs > 0 then fail(stmt, "returning a value is not supported") end
    return nil, nil
  elseif k == "break" then
    local loop = ctx.loops[#ctx.loops]
    if not loop then fail(stmt, "break outside a loop") end
    if not loop.flag then fail(stmt, "break is not supported in this loop") end
    local id = self.builder:add("data_setvariableto", parent, {
      fields = { VARIABLE = { loop.flag.name, loop.flag.id } },
    })
    self.builder:set_inputs(id, { VALUE = { 1, { 10, "1" } } })
    return id, id
  elseif k == "do" then
    ctx:push()
    local f, l = self:sequence(stmt.body or {}, ctx, parent)
    ctx:pop()
    return f, l
  end
  fail(stmt, "unsupported statement '" .. tostring(k) .. "'")
end

function Compiler:assign_var(var, value, target, ctx, parent)
  local path = self:path_of(target)
  local rhs_path = value and value.kind == "binop" and self:path_of(value.a)
  if value and value.kind == "binop" and (value.op == "+" or value.op == "-")
      and same_path(path, rhs_path) then
    local id = self.builder:add("data_changevariableby", parent, {
      fields = { VARIABLE = { var.name, var.id } },
    })
    local change = value.b
    if value.op == "-" then
      local minus = self.builder:add("operator_subtract", id)
      self.builder:set_inputs(minus, { NUM1 = { 1, { 4, "0" } }, NUM2 = self:value_input(change, ctx, minus, 4) })
      self.builder:set_inputs(id, { VALUE = { 3, minus, { 4, "" } } })
    else
      self.builder:set_inputs(id, { VALUE = self:value_input(change, ctx, id, 4) })
    end
    return id, id
  end
  local id = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { var.name, var.id } },
  })
  self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
  return id, id
end

function Compiler:assign(stmt, ctx, parent)
  if #(stmt.lhs or {}) ~= 1 then fail(stmt, "one assignment target at a time") end
  local target = stmt.lhs[1]
  local value = (stmt.rhs or {})[1]
  if value == nil then value = { kind = "nil", line = stmt.line } end
  -- Writes into the runtime's numeric and string shadows maintain a cache of
  -- the variable, not Scratch state, so they compile to nothing: the
  -- decompiler's fast variable write sets both shadows and the compiled
  -- project must see only the one variable set.
  local shadow_path = self:path_of_ctx(target, ctx)
  if shadow_path and shadow_path[1] ~= nil then
    local at = shadow_path[1] == "self" and 2
        or (shadow_path[1] == "scratch" and shadow_path[2] == "stage") and 3
        or (shadow_path[1] == "stage") and 2
        or 0
    if at > 0 and shadow_path[at] ~= nil and
        (shadow_path[at] == "n" or shadow_path[at] == "s") then
      return nil, nil
    end
  end
  if target.kind == "name" then
    local binding = ctx:lookup(target.name)
    if value.kind == "function" then
      ctx:bind(target.name, { kind = "function", proto = value.proto, name = target.name, line = value.line })
      return nil, nil
    end
    if value.kind == "name" then
      local vb = ctx:lookup(value.name)
      if vb and vb.kind == "function" then
        ctx:bind(target.name, vb)
        return nil, nil
      end
    end
    if binding and binding.kind == "function" then
      fail(stmt, "cannot assign a value to function '" .. target.name .. "'")
    end
    if binding and binding.kind == "target" then
      fail(stmt, "cannot assign to target alias '" .. target.name .. "'")
    end
    if binding and binding.kind == "param" then
      -- Scratch parameters are reporters and cannot be written. A decompiled
      -- procedure that overwrites one (the hoisted `flag = scratch.num(flag)`)
      -- shadows it with a hidden variable initialised from the parameter.
      local v = ensure_hidden_var(ctx.target, target.name, "")
      local id = self.builder:add("data_setvariableto", parent, {
        fields = { VARIABLE = { v.name, v.id } },
      })
      self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
      ctx:bind(target.name, { kind = "var", name = v.name, id = v.id })
      return id, id
    end
    if binding and (binding.kind == "listobj" or binding.kind == "list") then
      if binding.param then fail(stmt, "assigning to a table parameter is not supported") end
      if value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { binding.name, binding.id } },
        })
        return id, id
      end
      fail(value, "a Scratch list can only be assigned an empty table literal")
    end
    if binding and binding.kind == "var" then
      return self:assign_var(binding, value, target, ctx, parent)
    end
    local v = find_var(ctx.target, target.name) or find_var(project.stage, target.name)
    if v then return self:assign_var({ kind = "var", name = v.name, id = v.id }, value, target, ctx, parent) end
    local l = find_list(ctx.target, target.name) or find_list(project.stage, target.name)
    if l then
      if value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { l.name, l.id } },
        })
        return id, id
      end
      fail(value, "a Scratch list can only be assigned an empty table literal")
    end
    fail(target, "unknown variable '" .. target.name .. "'")
  end
  local var = self:resolve_var(target, ctx)
  if var then
    if var.kind == "listobj" or var.kind == "list" then
      if value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { var.name, var.id } },
        })
        return id, id
      end
      fail(value, "a Scratch list can only be assigned an empty table literal")
    end
    if var.kind == "var" then
      return self:assign_var(var, value, target, ctx, parent)
    end
  end

  local path = self:path_of_ctx(target, ctx)
  if path and path[1] == "self" and #path == 2 then
    local prop = path[2]
    if prop == "x" or prop == "y" or prop == "direction" or prop == "size" then
      local opcode = ({ x = "motion_setx", y = "motion_sety", direction = "motion_pointindirection", size = "looks_setsizeto" })[prop]
      local input = ({ x = "X", y = "Y", direction = "DIRECTION", size = "SIZE" })[prop]
      local id = self.builder:add(opcode, parent)
      self.builder:set_inputs(id, { [input] = self:value_input(value, ctx, id, 4) })
      return id, id
    end
    if prop == "visible" then
      local v = const(value, self.env)
      local id = self.builder:add(v and "looks_show" or "looks_hide", parent)
      return id, id
    end
  end

  if target.kind == "index" then
    local obj = self:expr(target.obj, ctx, parent)
    if obj and (obj.kind == "listobj" or obj.kind == "list") then
      local key = target.key
      local key_name = nil
      if key and key.kind == "str" then key_name = key.value
      elseif key and key.kind == "int" then key_name = key.value end
      if key_name ~= nil and obj.children and obj.children[key_name] then
        local child = obj.children[key_name]
        if value.kind == "table" and #(value.fields or {}) == 0 then
          local id = self.builder:add("data_deletealloflist", parent, {
            fields = { LIST = { child.name, child.id } },
          })
          return id, id
        end
        if value.kind == "table" then
          fail(target, "assigning a non-empty table to nested table field '" .. tostring(key_name) .. "' is not supported")
        end
        fail(target, "cannot assign a scalar to nested table field '" .. tostring(key_name) .. "'")
      end
      if value.kind == "table" then
        fail(target, "a Scratch list item can only be assigned a scalar value")
      end
      if obj.fields and key and key.kind == "str" then
        local index = obj.fields[key.value]
        if not index then fail(target, "unknown table field '" .. key.value .. "'") end
        key = { kind = "int", value = index }
      elseif key and key.kind == "str" and not obj.fields then
        fail(target, "unknown table field '" .. key.value .. "'")
      end
      local append = false
      if key and key.kind == "binop" and key.op == "+" then
        local right = key.b
        append = right.kind == "int" and right.value == 1
      end
      if append then
        local id = self.builder:add("data_addtolist", parent, {
          fields = { LIST = { obj.name, obj.id } },
        })
        self.builder:set_inputs(id, { ITEM = self:value_input(value, ctx, id, 10) })
        return id, id
      end
      local id = self.builder:add("data_replaceitemoflist", parent, {
        fields = { LIST = { obj.name, obj.id } },
      })
      self.builder:set_inputs(id, {
        INDEX = self:value_input(key, ctx, id, 4),
        ITEM = self:value_input(value, ctx, id, 10),
      })
      return id, id
    end
  end
  fail(target, "unsupported assignment target")
end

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

function Compiler:numfor(stmt, ctx, parent)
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
  local body = strip_last_yield(stmt.body or {})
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

function Compiler:choose_if_branch(stmt)
  local conds = stmt.conds or {}
  local i = 1
  while i <= #conds do
    local ok, value = pcall(const, conds[i], self.env)
    if not ok then return nil, false end
    if value ~= nil and value ~= false then
      return (stmt.blocks or {})[i] or {}, true
    end
    i = i + 1
  end
  return stmt.elsebody or {}, true
end

function Compiler:if_clause(stmt, index, ctx, parent)
  local conds, blocks = stmt.conds or {}, stmt.blocks or {}
  local last = index == #conds
  local has_else = (not last) or (stmt.elsebody and #stmt.elsebody > 0)
  local id = self.builder:add(has_else and "control_if_else" or "control_if", parent)
  local inputs = { CONDITION = self:bool_input(conds[index], ctx, id) }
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
  return id
end

function Compiler:if_stmt(stmt, ctx, parent)
  local chosen, folded = self:choose_if_branch(stmt)
  if folded then
    if not chosen or #chosen == 0 then return nil, nil end
    ctx:push()
    local f, l = self:sequence(chosen, ctx, parent)
    ctx:pop()
    return f, l
  end
  local id = self:if_clause(stmt, 1, ctx, parent)
  return id, id
end

function Compiler:while_stmt(stmt, ctx, parent)
  local body = strip_last_yield(stmt.body or {})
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
      self.builder:set_inputs(id, { CONDITION = self:bool_input(stmt.e.a, ctx, id) })
      return id, id
    end
    local id = self.builder:add("control_while", parent)
    local inputs = { CONDITION = self:bool_input(stmt.e, ctx, id) }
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
      OPERAND1 = self:bool_input(stmt.e, ctx, andid),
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
        if rhs.kind == "function" then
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
        if not binding then
          if rhs.kind == "table" then
            binding = self:allocate_table_bindings(rhs, ctx, name, 1)
          else
            local v = ensure_hidden_var(ctx.target, name, "")
            binding = { kind = "var", name = v.name, id = v.id }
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
  local body = strip_last_yield(raw_body)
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
      OPERAND1 = self:bool_input(negated, ctx, andid),
      OPERAND2 = { 2, fz.id },
    })
    inputs.CONDITION = { 2, andid }
  else
    inputs.CONDITION = self:bool_input(negated, ctx, id)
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

local function callback_body(fn, what)
  if not is_node(fn) or fn.kind ~= "function" then fail(fn, what .. " must be a function") end
  return fn.proto and fn.proto.body or {}
end

local function condition_fn(fn, what)
  local body = callback_body(fn, what)
  if #body ~= 1 or body[1].kind ~= "return" or #(body[1].rhs or {}) ~= 1 then
    fail(fn, what .. " must contain exactly 'return <condition>'")
  end
  return body[1].rhs[1]
end

function Compiler:strip_explicit_self(args, ctx)
  local out = {}
  local start = 1
  if args[1] and self:resolve_target(args[1], ctx) then start = 2 end
  for i = start, #args do out[#out + 1] = args[i] end
  return out
end

function Compiler:inline_function_call(fn, args, ctx, parent, call_node)
  local proto = fn.proto
  if not proto or not proto.body then fail(call_node, "function has no body") end
  if proto.is_vararg then fail(call_node, "vararg functions are not supported") end
  ctx.inline_stack = ctx.inline_stack or {}
  if ctx.inline_stack[proto] then
    fail(call_node, "recursive nested function call is not supported in Scratch")
  end
  local body = proto.body or {}
  local function check_returns(stmts, top_level)
    for i, stmt in ipairs(stmts or {}) do
      if stmt.kind == "return" then
        if stmt.rhs and #stmt.rhs > 0 then
          fail(stmt, "returning a value from a nested function is not supported (Scratch custom blocks cannot return values)")
        end
        if not (top_level and i == #stmts) then
          fail(stmt, "early return from a nested function is not supported")
        end
      elseif stmt.kind == "do" then
        check_returns(stmt.body, false)
      elseif stmt.kind == "while" or stmt.kind == "repeat" then
        check_returns(stmt.body, false)
      elseif stmt.kind == "if" then
        for _, b in ipairs(stmt.blocks or {}) do check_returns(b, false) end
        check_returns(stmt.elsebody, false)
      elseif stmt.kind == "numfor" or stmt.kind == "genfor" then
        check_returns(stmt.body, false)
      end
    end
  end
  check_returns(body, true)
  ctx.inline_stack[proto] = true
  local first, last = nil, nil
  local params = proto.params or {}
  local param_bindings = {}
  for i, pname in ipairs(params) do
    local arg = args[i]
    local binding = nil
    if arg then
      local target = self:resolve_target(arg, ctx)
      if target then
        binding = target
      else
        local lb = self:resolve_list(arg, ctx)
        if lb then
          binding = shallow_copy(lb)
          binding.param = true
        end
      end
    end
    if not binding then
      local v = ensure_hidden_var(ctx.target, pname, "")
      binding = { kind = "var", name = v.name, id = v.id }
      if arg then
        local id = self.builder:add("data_setvariableto", last or parent, {
          fields = { VARIABLE = { v.name, v.id } },
        })
        self.builder:set_inputs(id, { VALUE = self:value_input(arg, ctx, id, 10) })
        if last then self.builder:link(last, id) else first = id end
        last = id
      end
    end
    param_bindings[i] = binding
  end
  ctx:push()
  for i, pname in ipairs(params) do ctx:bind(pname, param_bindings[i]) end
  local bfirst, blast = self:sequence(body, ctx, last or parent, { terminal_return = true })
  ctx:pop()
  ctx.inline_stack[proto] = nil
  if bfirst then
    if last then self.builder:link(last, bfirst) else first = bfirst end
    last = blast
  end
  return first, last
end

function Compiler:call_stmt(call, ctx, parent)
  if call.kind == "methodcall" then
    local target = self:resolve_target(call.obj, ctx)
    if not target then fail(call, "method target must be self/stage") end
    local proc = nil
    for _, p in ipairs(ctx.target.procedures) do if p.key == call.name then proc = p end end
    if proc then
      local ref = self:procedure_call(call, proc, ctx, parent)
      return ref.id, ref.id
    end
    if call.name == "set_var" then
      local global = not target.is_self
      local v = self:var_from_name(call.args[1], ctx, global)
      local id = self.builder:add("data_setvariableto", parent, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    local ref = self:method_block(call, ctx, parent)
    return ref.id, ref.id
  end
  if call.kind ~= "call" then fail(call, "unsupported statement expression") end
  local fn = call.fn
  -- `self["goto"](self, "B")`: keyword-named methods reach the compiler as an
  -- index call that passes the receiver explicitly.
  if is_node(fn) and fn.kind == "index" and fn.key and fn.key.kind == "str" then
    if self:resolve_target(fn.obj, ctx) then
      local args = {}
      for i = 2, #call.args do args[#args + 1] = call.args[i] end
      return self:call_stmt({ kind = "methodcall", obj = fn.obj, name = fn.key.value,
        args = args, line = call.line }, ctx, parent)
    end
  end
  local raw_fn = unparen(fn)
  if is_node(raw_fn) and raw_fn.kind == "name" and raw_fn.name == "print" then
    fail(call, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
  end
  if is_node(raw_fn) and raw_fn.kind == "name" then
    local binding = ctx:lookup(raw_fn.name)
    if binding and binding.kind == "function" then
      return self:inline_function_call(binding, call.args or {}, ctx, parent, call)
    end
    local proc = self:find_procedure(ctx, raw_fn.name)
    if proc then
      local args = self:strip_explicit_self(call.args or {}, ctx)
      local ref = self:procedure_call({ args = args, line = call.line }, proc, ctx, parent)
      return ref.id, ref.id
    end
  end
  if is_node(raw_fn) and raw_fn.kind == "function" then
    if raw_fn.origin_name then
      local proc = self:find_procedure(ctx, raw_fn.origin_name)
      if proc then
        local args = self:strip_explicit_self(call.args or {}, ctx)
        local ref = self:procedure_call({ args = args, line = call.line }, proc, ctx, parent)
        return ref.id, ref.id
      end
    end
    return self:inline_function_call({ proto = raw_fn.proto, name = raw_fn.origin_name, line = raw_fn.line },
      call.args or {}, ctx, parent, call)
  end
  if not (is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name") then
    fail(call, "unsupported call statement")
  end
  if fn.obj.name == "scratch" then
    local name = fn.key.value
    if name == "yield" then
      local id = self.builder:add("control_wait", parent)
      self.builder:set_inputs(id, { DURATION = { 1, { 4, "0" } } })
      return id, id
    end
    if name == "wait" then
      local id = self.builder:add("control_wait", parent)
      self.builder:set_inputs(id, { DURATION = self:value_input(call.args[1], ctx, id, 4) })
      return id, id
    end
    if name == "ask_and_wait" then
      local id = self.builder:add("sensing_askandwait", parent)
      self.builder:set_inputs(id, { QUESTION = self:value_input(call.args[1], ctx, id, 10) })
      return id, id
    end
    if name == "set_drag_mode" then
      local id = self.builder:add("sensing_setdragmode", parent)
      self.builder.blocks[id].fields = { DRAG_MODE = { const_str(call.args[1], self.env, "drag mode"), null } }
      return id, id
    end
    if name == "create_clone" then
      local id = self.builder:add("control_create_clone_of", parent)
      local menu, _ = self:menu_input(call.args[1], ctx, id, "control_create_clone_of_menu", "CLONE_OPTION", "_myself_")
      self.builder:set_inputs(id, { CLONE_OPTION = menu })
      return id, id
    end
    if name == "broadcast_and_wait" then
      local bname = const_str(call.args[1], self.env, "broadcast")
      local bid = ensure_broadcast(bname)
      local id = self.builder:add("event_broadcastandwait", parent)
      local mid = self.builder:add("event_broadcast_menu", id, {
        shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
      })
      self.builder:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
      return id, id
    end
    if name == "broadcast" then
      local bname = const_str(call.args[1], self.env, "broadcast")
      local bid = ensure_broadcast(bname)
      local id = self.builder:add("event_broadcast", parent)
      local mid = self.builder:add("event_broadcast_menu", id, {
        shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
      })
      self.builder:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
      return id, id
    end
    if name == "set" or name == "change" then
      local global = #call.args >= 3 and call.args[3].kind == "str" and call.args[3].value == "global"
      local v = self:var_from_name(call.args[1], ctx, global)
      local opcode = name == "set" and "data_setvariableto" or "data_changevariableby"
      local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    if name == "unknown_procedure" then
      -- The decompiler emits this for calls to custom blocks it could not
      -- resolve: a body-less definition and no definition are both no-ops.
      return nil, nil
    end
    if name == "unsupported" or name == "noop" then
      local op = unparen(call.args[1])
      if not (is_node(op) and op.kind == "str") then
        fail(call, "scratch." .. name .. " requires a literal opcode string")
      end
      return nil, nil
    end
    if name == "debug" then return nil, nil end
    if name == "list_set" or name == "list_add" or name == "list_delete"
        or name == "list_remove" or name == "list_insert" or name == "list_replace"
        or name == "list_delete_all" then
      local l = self:list_from(call.args[1], ctx, parent)
      if name == "list_delete_all" then
        local id = self.builder:add("data_deletealloflist", parent, { fields = { LIST = { l.name, l.id } } })
        return id, id
      end
      if name == "list_add" then
        local id = self.builder:add("data_addtolist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(call.args[2], ctx, id, 10) })
        return id, id
      end
      if name == "list_delete" or name == "list_remove" then
        local id = self.builder:add("data_deleteoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { INDEX = self:value_input(call.args[2], ctx, id, 4) })
        return id, id
      end
      local opcode = name == "list_set" and "data_replaceitemoflist" or
        (name == "list_insert" and "data_insertatlist" or "data_replaceitemoflist")
      local id = self.builder:add(opcode, parent, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, {
        INDEX = self:value_input(call.args[2], ctx, id, 4),
        ITEM = self:value_input(call.args[3], ctx, id, 10),
      })
      return id, id
    end
    if name == "if_else" then
      local id = self.builder:add("control_if_else", parent)
      local inputs = { CONDITION = self:bool_input(call.args[1], ctx, id) }
      local thenf = call.args[2]
      local elsef = call.args[3]
      if thenf and thenf.kind == "function" then
        local sub = self:sequence(thenf.proto.body or {}, ctx, id, { strip_yield = true })
        if sub then inputs.SUBSTACK = { 2, sub } end
      end
      if elsef and elsef.kind == "function" then
        local sub = self:sequence(elsef.proto.body or {}, ctx, id, { strip_yield = true })
        if sub then inputs.SUBSTACK2 = { 2, sub } end
      end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "repeat_" then
      local id = self.builder:add("control_repeat", parent)
      local inputs = { TIMES = self:value_input(call.args[1], ctx, id, 4) }
      local sub = self:sequence(callback_body(call.args[2], "repeat_ body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "forever" then
      local id = self.builder:add("control_forever", parent)
      local sub = self:sequence(callback_body(call.args[1], "forever body"), ctx, id, { strip_yield = true })
      if sub then self.builder:set_inputs(id, { SUBSTACK = { 2, sub } }) end
      return id, id
    end
    if name == "repeat_until" then
      local id = self.builder:add("control_repeat_until", parent)
      local inputs = { CONDITION = self:bool_input(condition_fn(call.args[1], "repeat_until condition"), ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "repeat_until body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "wait_until" then
      local id = self.builder:add("control_wait_until", parent)
      self.builder:set_inputs(id, { CONDITION = self:bool_input(condition_fn(call.args[1], "wait_until condition"), ctx, id) })
      return id, id
    end
    if name == "while_" then
      local id = self.builder:add("control_while", parent)
      local inputs = { CONDITION = self:bool_input(condition_fn(call.args[1], "while_ condition"), ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "while_ body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "for_each" then
      local var_name = const_str(call.args[1], self.env, "for_each variable")
      local l = self:list_from(call.args[2], ctx, parent)
      local v = ensure_var(ctx.target, var_name, "")
      local id = self.builder:add("control_for_each", parent, { fields = { VARIABLE = { v.name, v.id } } })
      local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { l.name, l.id } } })
      local inputs = { VALUE = { 3, len, { 4, "" } } }
      -- control_for_each binds its variable to the 1-based index; the helper
      -- iterates list items, so overwrite it with the current item each pass.
      local item = self.builder:add("data_itemoflist", id, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(item, { INDEX = { 3, { 12, v.name, v.id }, { 4, "" } } })
      local set = self.builder:add("data_setvariableto", id, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(set, { VALUE = { 3, item, { 10, "" } } })
      local sub = self:sequence(callback_body(call.args[3], "for_each body"), ctx, set, { strip_yield = true })
      if sub then self.builder:link(set, sub) end
      inputs.SUBSTACK = { 2, set }
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "if_" then
      local id = self.builder:add("control_if", parent)
      local inputs = { CONDITION = self:bool_input(call.args[1], ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "if_ body"), ctx, id)
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "call" then
      local key = const_str(call.args[1], self.env, "procedure key")
      local proc = nil
      for _, p in ipairs(ctx.target.procedures) do if p.key == key then proc = p end end
      if not proc then fail(call, "unknown procedure '" .. key .. "'") end
      local node = { args = {} }
      for i = 2, #call.args do node.args[#node.args + 1] = call.args[i] end
      local ref = self:procedure_call(node, proc, ctx, parent)
      return ref.id, ref.id
    end
    if name == "show_variable" or name == "hide_variable" then
      local v = self:var_from_name(call.args[1], ctx, false)
      local opcode = name == "show_variable" and "data_showvariable" or "data_hidevariable"
      local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
      return id, id
    end
    if name == "stop_all" or name == "stop_this_script" or name == "stop_other_scripts" then
      local option = ({ stop_all = "all", stop_this_script = "this script", stop_other_scripts = "other scripts in sprite" })[name]
      local id = self.builder:add("control_stop", parent, { fields = { STOP_OPTION = { option, null } } })
      if option == "other scripts in sprite" then
        self.builder.blocks[id].mutation = { tagName = "mutation", children = array({}), hasnext = "true" }
      end
      return id, id
    end
    if name == "reset_timer" then
      local id = self.builder:add("sensing_resettimer", parent)
      return id, id
    end
    if name == "delete_clone" then
      local id = self.builder:add("control_delete_this_clone", parent)
      return id, id
    end
    if METHOD_NAMES[name] and call.args[1] and self:resolve_target(call.args[1], ctx) then
      local args = {}
      for i = 2, #call.args do args[#args + 1] = call.args[i] end
      local ref = self:method_block({ kind = "methodcall", obj = call.args[1], name = name,
        args = args, line = call.line }, ctx, parent)
      return ref.id, ref.id
    end
    fail(call, "unknown scratch statement '" .. name .. "'")
  end
  if fn.obj.name == "table" and fn.key.value == "remove" then
    local l = self:resolve_list(call.args[1], ctx)
    if not l then fail(call, "table.remove expects a list") end
    local id = self.builder:add("data_deleteoflist", parent, { fields = { LIST = { l.name, l.id } } })
    if #call.args >= 2 then
      self.builder:set_inputs(id, { INDEX = self:value_input(call.args[2], ctx, id, 4) })
    else
      local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, { INDEX = { 3, len, { 4, "" } } })
    end
    return id, id
  end
  if fn.obj.name == "table" and fn.key.value == "insert" then
    local l = self:resolve_list(call.args[1], ctx)
    if not l then fail(call, "table.insert expects a list") end
    if #call.args == 2 then
      local id = self.builder:add("data_addtolist", parent, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, { ITEM = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    local id = self.builder:add("data_insertatlist", parent, { fields = { LIST = { l.name, l.id } } })
    self.builder:set_inputs(id, {
      INDEX = self:value_input(call.args[2], ctx, id, 4),
      ITEM = self:value_input(call.args[3], ctx, id, 10),
    })
    return id, id
  end
  fail(call, "unsupported statement call")
end


return M
end
