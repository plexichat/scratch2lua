-- Table/list allocation, literal emission and list-to-list assignment.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local unparen = core.unparen
local project_mod = deps.project
local const_str = project_mod.const_str
local ensure_hidden_var = project_mod.ensure_hidden_var
local ensure_list = project_mod.ensure_list
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler
local ref_input = deps.builder.ref_input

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
  local function emit(opcode, opts)
    local id = self.builder:add(opcode, state.last or state.parent, opts)
    if state.last then self.builder:link(state.last, id) else state.first = id end
    state.last = id
    return id
  end
  if tree.kind == "map" then
    emit("data_deletealloflist", { fields = { LIST = { tree.keys.name, tree.keys.id } } })
    emit("data_deletealloflist", { fields = { LIST = { tree.values.name, tree.values.id } } })
    local slot = 0
    for _, f in ipairs(expr.fields or {}) do
      slot = slot + 1
      local key_expr
      if f.fkind == 0 then
        key_expr = { kind = "int", value = slot, line = expr.line }
      else
        key_expr = f.key
      end
      local value = f.value
      if is_node(value) and value.kind == "table" then
        fail(value, "map values must be scalars")
      end
      local addk = emit("data_addtolist", { fields = { LIST = { tree.keys.name, tree.keys.id } } })
      self.builder:set_inputs(addk, { ITEM = self:value_input(key_expr, ctx, addk, 10) })
      local addv = emit("data_addtolist", { fields = { LIST = { tree.values.name, tree.values.id } } })
      self.builder:set_inputs(addv, { ITEM = self:value_input(value, ctx, addv, 10) })
    end
    return tree
  end
  local l = tree.binding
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
  if root.kind ~= "map" and not root.binding then
    root = { kind = "listobj", name = binding.name, id = binding.id, binding = binding }
  end
  local state = { first = nil, last = nil, parent = parent }
  self:emit_table_into(value, ctx, state, binding.name, 1, root)
  return state.first, state.last
end

function Compiler:assign_list_copy(binding, value, ctx, parent)
  local src = self:resolve_list(value, ctx)
  if not src then return nil end
  if src.id == binding.id then return "noop" end
  local first, last = nil, nil
  local function emit(opcode, opts, inputs)
    local id = self.builder:add(opcode, last or parent, opts)
    if inputs then self.builder:set_inputs(id, inputs) end
    if last then self.builder:link(last, id) else first = id end
    last = id
    return id
  end
  emit("data_deletealloflist", { fields = { LIST = { binding.name, binding.id } } })
  local idx = ensure_hidden_var(ctx.target, "copy", "")
  emit("data_setvariableto", { fields = { VARIABLE = { idx.name, idx.id } } }, { VALUE = { 1, { 4, "1" } } })
  local rid = self.builder:add("control_repeat", last)
  self.builder:link(last, rid)
  last = rid
  local len = self.builder:add("data_lengthoflist", rid, { fields = { LIST = { src.name, src.id } } })
  self.builder:set_inputs(rid, { TIMES = { 3, len, { 4, "" } } })
  local add = self.builder:add("data_addtolist", rid, { fields = { LIST = { binding.name, binding.id } } })
  local item = self.builder:add("data_itemoflist", add, { fields = { LIST = { src.name, src.id } } })
  self.builder:set_inputs(item, { INDEX = { 3, { 12, idx.name, idx.id }, { 4, "" } } })
  self.builder:set_inputs(add, { ITEM = { 3, item, { 10, "" } } })
  local inc = self.builder:add("data_changevariableby", add, { fields = { VARIABLE = { idx.name, idx.id } } })
  self.builder:set_inputs(inc, { VALUE = { 1, { 4, "1" } } })
  self.builder:link(add, inc)
  self.builder:set_inputs(rid, { TIMES = { 3, len, { 4, "" } }, SUBSTACK = { 2, add } })
  return first, rid
end

function Compiler:mark_length_alias(binding, rhs, ctx)
  if not (binding and binding.kind == "var") then return end
  local raw = unparen(rhs)
  if is_node(raw) and raw.kind == "unop" and raw.op == "#" then
    local l = self:resolve_list(raw.a, ctx)
    if l then binding.length_of = l.id end
  end
end

function Compiler:assign_list_alias_append(obj, key, value, ctx, parent)
  if not ctx.pre then fail(key, "list append cannot be used here") end
  local idx = ensure_hidden_var(ctx.target, "list_index", "")
  local val = ensure_hidden_var(ctx.target, "list_value", "")
  self:pre_set_var(ctx, idx, key, 4)
  self:pre_set_var(ctx, val, value, 10)
  local ifid = self.builder:add("control_if_else", parent)
  local len = self.builder:add("data_lengthoflist", ifid, { fields = { LIST = { obj.name, obj.id } } })
  local len1 = self.builder:add("operator_add", ifid)
  self.builder:set_inputs(len1, {
    NUM1 = ref_input({ kind = "block", id = len }, 4, false),
    NUM2 = { 1, { 4, "1" } },
  })
  local eq = self.builder:add("operator_equals", ifid)
  self.builder:set_inputs(eq, {
    OPERAND1 = ref_input({ kind = "var", name = idx.name, id = idx.id }, 4, false),
    OPERAND2 = ref_input({ kind = "block", id = len1 }, 4, false),
  })
  local add = self.builder:add("data_addtolist", ifid, { fields = { LIST = { obj.name, obj.id } } })
  self.builder:set_inputs(add, { ITEM = ref_input({ kind = "var", name = val.name, id = val.id }, 10, false) })
  local rep = self.builder:add("data_replaceitemoflist", ifid, { fields = { LIST = { obj.name, obj.id } } })
  self.builder:set_inputs(rep, {
    INDEX = ref_input({ kind = "var", name = idx.name, id = idx.id }, 4, false),
    ITEM = ref_input({ kind = "var", name = val.name, id = val.id }, 10, false),
  })
  self.builder:set_inputs(ifid, {
    CONDITION = { 2, eq },
    SUBSTACK = { 2, add },
    SUBSTACK2 = { 2, rep },
  })
  if obj.is_table then obj.array_used = true; obj.has_data = true end
  return ifid, ifid
end

return {}
end
