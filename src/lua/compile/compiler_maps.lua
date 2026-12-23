-- Dynamic-key map tables backed by hidden key/value lists.

return function(deps)
local core = deps.core
local fail = core.fail
local project_mod = deps.project
local ensure_hidden_var = project_mod.ensure_hidden_var
local ensure_list = project_mod.ensure_list
local builder_mod = deps.builder
local ref_input = builder_mod.ref_input
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler

function Compiler:mapify_table(binding, ctx, node)
  if not binding then return nil end
  if binding.kind == "map" then return binding end
  if not (binding.kind == "listobj" or binding.kind == "list") then return nil end
  if not binding.is_table then return nil end
  if binding.fields and next(binding.fields) then return nil end
  if binding.children and next(binding.children) then return nil end
  if binding.array_used or binding.has_data then return nil end
  local base = binding.lua_name or binding.name or "map"
  local keys = ensure_list(ctx.target, base .. "_keys", {})
  local vals = ensure_list(ctx.target, base .. "_values", {})
  binding.kind = "map"
  binding.keys = keys
  binding.values = vals
  binding.mapified = true
  return binding
end

function Compiler:map_read(obj, key, ctx, parent)
  local id = self.builder:add("data_itemoflist", parent, {
    fields = { LIST = { obj.values.name, obj.values.id } },
  })
  local idx = self.builder:add("data_itemnumoflist", id, {
    fields = { LIST = { obj.keys.name, obj.keys.id } },
  })
  self.builder:set_inputs(idx, { ITEM = self:value_input(key, ctx, idx, 10) })
  self.builder:set_inputs(id, { INDEX = { 3, idx, { 4, "" } } })
  return { kind = "block", id = id }
end

function Compiler:map_write(obj, key, value, ctx, parent)
  if value.kind == "nil" then
    fail(value, "assigning nil to a map item is not supported")
  end
  if not ctx.pre then fail(value, "map assignment cannot be used here") end
  local keyvar = ensure_hidden_var(ctx.target, "map_key", "")
  local valvar = ensure_hidden_var(ctx.target, "map_value", "")
  self:pre_set_var(ctx, keyvar, key, 10)
  self:pre_set_var(ctx, valvar, value, 10)
  local ifid = self.builder:add("control_if_else", parent)
  local idx = self.builder:add("data_itemnumoflist", ifid, {
    fields = { LIST = { obj.keys.name, obj.keys.id } },
  })
  self.builder:set_inputs(idx, {
    ITEM = ref_input({ kind = "var", name = keyvar.name, id = keyvar.id }, 10, false),
  })
  local gt = self.builder:add("operator_gt", ifid)
  self.builder:set_inputs(gt, {
    OPERAND1 = { 3, idx, { 4, "" } },
    OPERAND2 = { 1, { 4, "0" } },
  })
  local rep = self.builder:add("data_replaceitemoflist", ifid, {
    fields = { LIST = { obj.values.name, obj.values.id } },
  })
  local idx2 = self.builder:add("data_itemnumoflist", rep, {
    fields = { LIST = { obj.keys.name, obj.keys.id } },
  })
  self.builder:set_inputs(idx2, {
    ITEM = ref_input({ kind = "var", name = keyvar.name, id = keyvar.id }, 10, false),
  })
  self.builder:set_inputs(rep, {
    INDEX = { 3, idx2, { 4, "" } },
    ITEM = ref_input({ kind = "var", name = valvar.name, id = valvar.id }, 10, false),
  })
  local addk = self.builder:add("data_addtolist", ifid, {
    fields = { LIST = { obj.keys.name, obj.keys.id } },
  })
  self.builder:set_inputs(addk, {
    ITEM = ref_input({ kind = "var", name = keyvar.name, id = keyvar.id }, 10, false),
  })
  local addv = self.builder:add("data_addtolist", addk, {
    fields = { LIST = { obj.values.name, obj.values.id } },
  })
  self.builder:set_inputs(addv, {
    ITEM = ref_input({ kind = "var", name = valvar.name, id = valvar.id }, 10, false),
  })
  self.builder:link(addk, addv)
  self.builder:set_inputs(ifid, {
    CONDITION = { 2, gt },
    SUBSTACK = { 2, rep },
    SUBSTACK2 = { 2, addk },
  })
  return ifid, ifid
end

return {}
end
