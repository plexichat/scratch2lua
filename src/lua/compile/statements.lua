return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local unparen = core.unparen
local null = core.null
local array = core.array
local project_mod = deps.project
local strip_case_fold = deps.idiomatic_expr.strip_case_fold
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
local shallow_copy = deps.project_inline.shallow_copy
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler
local METHOD_NAMES = compiler_mod.METHOD_NAMES
local same_path = compiler_mod.same_path
local numeric_only_name = compiler_mod.numeric_only_name
local strip_last_yield = compiler_mod.strip_last_yield
local list_may_break = compiler_mod.list_may_break

local M = {}

local PROP_SET_OPCODES = {
  x = "motion_setx", y = "motion_sety",
  direction = "motion_pointindirection", size = "looks_setsizeto",
}
local PROP_SET_INPUTS = { x = "X", y = "Y", direction = "DIRECTION", size = "SIZE" }
local STOP_OPTIONS = {
  stop_all = "all", stop_this_script = "this script",
  stop_other_scripts = "other scripts in sprite",
}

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

function Compiler:assign_list_table(binding, value, ctx, parent)
  local root = binding
  if not root.binding then
    root = { kind = "listobj", name = binding.name, id = binding.id, binding = binding }
  end
  local state = { first = nil, last = nil, parent = parent }
  self:emit_table_into(value, ctx, state, binding.name, 1, root)
  return state.first, state.last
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
  local rhs_var = value and value.kind == "binop" and (value.op == "+" or value.op == "-")
      and self:resolve_var(value.a, ctx, true) or nil
  if rhs_var and rhs_var.kind == "var" and rhs_var.id == var.id then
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
  -- project must see only the one variable set. The exception is a variable the
  -- target declares numeric-only, which the decompiler never writes through the
  -- canonical table: for those the numeric shadow is the variable.
  local shadow_path = self:path_of_ctx(target, ctx)
  if shadow_path and shadow_path[1] ~= nil then
    local at = shadow_path[1] == "self" and 2
        or (shadow_path[1] == "scratch" and shadow_path[2] == "stage") and 3
        or (shadow_path[1] == "stage") and 2
        or 0
    if at > 0 and shadow_path[at] ~= nil and
        (shadow_path[at] == "n" or shadow_path[at] == "s") then
      local shadow_target = self:target_for_path(shadow_path, ctx)
      if shadow_path[at] ~= "n" or not numeric_only_name(shadow_target, shadow_path[at + 1]) then
        return nil, nil
      end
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
    if binding and binding.kind == "casefold" then
      fail(stmt, "cannot assign to case-folded local '" .. target.name .. "'")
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
      if value.kind == "table" then
        return self:assign_list_table(binding, value, ctx, parent)
      end
      fail(value, "a Scratch list can only be assigned a table literal")
    end
    if binding and binding.kind == "var" then
      return self:assign_var(binding, value, target, ctx, parent)
    end
    local v = find_var(ctx.target, target.name) or find_var(project.stage, target.name)
    if v then return self:assign_var({ kind = "var", name = v.name, id = v.id }, value, target, ctx, parent) end
    local l = find_list(ctx.target, target.name) or find_list(project.stage, target.name)
    if l then
      if value.kind == "table" then
        return self:assign_list_table(l, value, ctx, parent)
      end
      fail(value, "a Scratch list can only be assigned a table literal")
    end
    fail(target, "unknown variable '" .. target.name .. "'")
  end
  local var = self:resolve_var(target, ctx)
  if var then
    if var.kind == "listobj" or var.kind == "list" then
      if value.kind == "table" then
        return self:assign_list_table(var, value, ctx, parent)
      end
      fail(value, "a Scratch list can only be assigned a table literal")
    end
    if var.kind == "var" then
      return self:assign_var(var, value, target, ctx, parent)
    end
  end

  local path = shadow_path
  if path and path[1] == "self" and #path == 2 then
    local prop = path[2]
    if prop == "x" or prop == "y" or prop == "direction" or prop == "size" then
      local opcode = PROP_SET_OPCODES[prop]
      local input = PROP_SET_INPUTS[prop]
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
      if value.kind == "nil" then
        fail(target, "assigning nil to a list item is not supported; use table.remove or list_delete_all")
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
    local proc = self:find_procedure(ctx, call.name)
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
  local idiom = self:idiomatic_stmt(call, ctx, parent)
  if idiom then return idiom.first, idiom.last end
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
      local proc = self:find_procedure(ctx, key)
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
      local option = STOP_OPTIONS[name]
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
