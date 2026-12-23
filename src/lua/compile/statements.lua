return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local numstr = core.numstr
local null = core.null
local array = core.array
local project_mod = deps.project
local const = project_mod.const
local const_str = project_mod.const_str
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
local same_path = compiler_mod.same_path
local strip_last_yield = compiler_mod.strip_last_yield

local M = {}

function Compiler:stmt(stmt, ctx, parent)
  local k = stmt.kind
  if k == "expr" then
    return self:call_stmt(stmt.e, ctx, parent)
  elseif k == "assign" then
    return self:assign(stmt, ctx, parent)
  elseif k == "local" then
    local first, last = nil, nil
    for i, name in ipairs(stmt.names or {}) do
      local rhs = (stmt.rhs or {})[i]
      -- A local that names an existing variable or list is an alias, which is
      -- what the decompiler emits when a script touches a stage list: the
      -- alias has to resolve to the list, not become one of its own.
      local alias = rhs and self:resolve_var(rhs, ctx) or nil
      if alias and (alias.kind == "listobj" or alias.kind == "var") then
        ctx:bind(name, alias)
      elseif rhs and rhs.kind == "table" then
        local l = ensure_list(ctx.target, name, {})
        local fields = nil
        local values = {}
        local all_pos = true
        for _, f in ipairs(rhs.fields or {}) do if f.fkind ~= 0 then all_pos = false end end
        if all_pos then
          for _, f in ipairs(rhs.fields or {}) do values[#values + 1] = f.value end
        else
          fields = {}
          for _, f in ipairs(rhs.fields or {}) do
            if f.fkind == 0 then fail(rhs, "mixed array/keyed table initializers are not supported") end
            local key = f.fkind == 1 and f.key.value or const_str(f.key, self.env, "table field key")
            if fields[key] then fail(rhs, "duplicate table field '" .. key .. "'") end
            fields[key] = #values + 1
            values[#values + 1] = f.value
          end
        end
        local del = self.builder:add("data_deletealloflist", last or parent, {
          fields = { LIST = { l.name, l.id } },
        })
        if last then self.builder:link(last, del) else first = del end
        last = del
        for _, value in ipairs(values) do
          local add = self.builder:add("data_addtolist", last, {
            fields = { LIST = { l.name, l.id } },
          })
          self.builder:set_inputs(add, { ITEM = self:value_input(value, ctx, add, 10) })
          self.builder:link(last, add)
          last = add
        end
        ctx:bind(name, { kind = "listobj", name = l.name, id = l.id, binding = l, fields = fields })
      else
        local alias = rhs and self:resolve_var(rhs, ctx)
        if alias and alias.kind == "listobj" then
          ctx:bind(name, alias)
        else
          local v = ensure_hidden_var(ctx.target, name, "")
          ctx:bind(name, { kind = "var", name = v.name, id = v.id })
          local id = self.builder:add("data_setvariableto", last or parent, {
            fields = { VARIABLE = { v.name, v.id } },
          })
          self.builder:set_inputs(id, { VALUE = self:value_input(rhs, ctx, id, 10) })
          if last then self.builder:link(last, id) else first = id end
          last = id
        end
      end
    end
    return first, last
  elseif k == "numfor" then
    return self:numfor(stmt, ctx, parent)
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
    fail(stmt, "break is not supported")
  elseif k == "do" then
    return self:sequence(stmt.body or {}, ctx, parent)
  end
  fail(stmt, "unsupported statement '" .. tostring(k) .. "'")
end

local function numeric_only_name(target, name)
  local list = target and target.numeric_only
  if list == nil or name == nil then return false end
  for i = 1, #list do
    if list[i] == name then return true end
  end
  return false
end

function Compiler:assign(stmt, ctx, parent)
  if #(stmt.lhs or {}) ~= 1 then fail(stmt, "one assignment target at a time") end
  local target = stmt.lhs[1]
  local value = (stmt.rhs or {})[1]
  -- Writes into the runtime's numeric and string shadows maintain a cache of
  -- the variable, not Scratch state, so they compile to nothing: the
  -- decompiler's fast variable write sets both shadows and the compiled
  -- project must see only the one variable set. The exception is a variable the
  -- target declares numeric-only, which the decompiler never writes through the
  -- canonical table: for those the numeric shadow is the variable.
  local shadow_path = self:path_of(target)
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
    if binding and binding.kind == "var" then
      local id = self.builder:add("data_setvariableto", parent, {
        fields = { VARIABLE = { binding.name, binding.id } },
      })
      self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
      return id, id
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
  end
  local var = self:resolve_var(target, ctx)
  if not var and target.kind == "name" then
    local binding = ctx:lookup(target.name)
    if binding and (binding.kind == "var" or binding.kind == "listobj") then var = binding end
  end
  if var and var.kind == "listobj" then
    if value and value.kind == "table" and #(value.fields or {}) == 0 then
      local id = self.builder:add("data_deletealloflist", parent, {
        fields = { LIST = { var.name, var.id } },
      })
      return id, id
    end
    fail(value, "a Scratch list can only be assigned an empty table literal")
  end
  if var then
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

  local path = self:path_of(target)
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

  -- list item or whole-list clear
  local var_target = self:resolve_var(target, ctx)
  if not var_target then
    local obj = target.kind == "index" and self:expr(target.obj, ctx, parent) or nil
    if obj and (obj.kind == "listobj" or obj.kind == "list") then
      if value and value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { obj.name, obj.id } },
        })
        return id, id
      end
      local key = target.key
      if obj.fields and key and key.kind == "str" then
        local index = obj.fields[key.value]
        if not index then fail(target, "unknown table field '" .. key.value .. "'") end
        key = { kind = "int", value = index }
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

function Compiler:numfor(stmt, ctx, parent)
  local first, last = nil, nil
  local var = stmt.var
  local times = nil
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_limit, limit = pcall(const, stmt.limit, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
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
    local sub = self:sequence(stmt.body or {}, ctx, id, { strip_yield = true })
    if sub then self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub } }) end
    return id, id
  end
  local v = ensure_hidden_var(ctx.target, var, "")
  ctx:bind(var, { kind = "var", name = v.name, id = v.id })
  local setid = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(setid, { VALUE = self:value_input(stmt.start, ctx, setid, 4) })
  local rid = self.builder:add("control_repeat", setid)
  self.builder:link(setid, rid)
  local times_ref = times and ref_prim(times, 4) or self:count_expr(stmt, ctx, rid)
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4) })
  local sub, sublast = self:sequence(stmt.body or {}, ctx, rid, { strip_yield = true })
  local change = self.builder:add("data_changevariableby", sublast or rid, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(change, { VALUE = { 1, { 4, numstr(step) } } })
  if sublast then self.builder:link(sublast, change) else sub = change end
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub or change } })
  return setid, rid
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
  local sub = self:sequence(blocks[index] or {}, ctx, id)
  if sub then inputs.SUBSTACK = { 2, sub } end
  if has_else then
    local nested = nil
    if not last then
      nested = self:if_clause(stmt, index + 1, ctx, id)
    elseif stmt.elsebody and #stmt.elsebody > 0 then
      nested = self:sequence(stmt.elsebody, ctx, id)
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
    return self:sequence(chosen, ctx, parent)
  end
  local id = self:if_clause(stmt, 1, ctx, parent)
  return id, id
end

function Compiler:while_stmt(stmt, ctx, parent)
  local body = strip_last_yield(stmt.body or {})
  if is_node(stmt.e) and stmt.e.kind == "true" then
    local id = self.builder:add("control_forever", parent)
    local sub = self:sequence(body, ctx, id)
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
  local sub = self:sequence(body, ctx, id)
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  return id, id
end

function Compiler:repeat_stmt(stmt, ctx, parent)
  -- The duplicated first iteration is a do-while body: keep its trailing
  -- yield so it ends the frame there, matching the Lua runtime.  The while
  -- body can drop it because a Scratch loop yields at the end of each branch.
  local raw_body = stmt.body or {}
  local body = strip_last_yield(raw_body)
  local first, last = self:sequence(raw_body, ctx, parent)
  local id = self.builder:add("control_while", parent)
  local negated = { kind = "unop", op = "not", a = stmt.e, line = stmt.line }
  local inputs = { CONDITION = self:bool_input(negated, ctx, id) }
  local sub = self:sequence(body, ctx, id)
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  if first then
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
      local sub = self:sequence(callback_body(call.args[3], "for_each body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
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
    fail(call, "unknown scratch statement '" .. name .. "'")
  end
  if fn.obj.name == "table" and fn.key.value == "remove" then
    local l = self:expr(call.args[1], ctx, parent)
    if not l or (l.kind ~= "listobj" and l.kind ~= "list") then fail(call, "table.remove expects a list") end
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
    local l = self:expr(call.args[1], ctx, parent)
    if not l or (l.kind ~= "listobj" and l.kind ~= "list") then fail(call, "table.insert expects a list") end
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
