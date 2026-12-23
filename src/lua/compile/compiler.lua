-- ---------------------------------------------------------------------------
-- Compiler
-- ---------------------------------------------------------------------------

return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local scratch_string = core.scratch_string
local json = core.json
local null = core.null
local array = core.array
local project_mod = deps.project
local project = project_mod.project
local const = project_mod.const
local const_str = project_mod.const_str
local find_var = project_mod.find_var
local find_list = project_mod.find_list
local ensure_undeclared_var = project_mod.ensure_undeclared_var
local ensure_undeclared_list = project_mod.ensure_undeclared_list
local ensure_broadcast = project_mod.ensure_broadcast
local canonical_broadcast = project_mod.canonical_broadcast
local ensure_hidden_var = project_mod.ensure_hidden_var
local builder_mod = deps.builder
local Builder = builder_mod.Builder
local ref_input = builder_mod.ref_input
local recursion = deps.recursion
local comments_mod = deps.comments

local M = {}

local Ctx = {}
Ctx.__index = Ctx

function Ctx.new(compiler, target)
  return setmetatable({
    compiler = compiler, target = target, scopes = {}, env = project.env,
    builder = compiler.builder, current_proc = nil, loops = {}, inline_stack = {},
    predeclared_stack = {}, pre = nil, return_stack = {},
  }, Ctx)
end

function Ctx:push() self.scopes[#self.scopes + 1] = {} end
function Ctx:pop() self.scopes[#self.scopes] = nil end
function Ctx:bind(name, value) self.scopes[#self.scopes][name] = value end
function Ctx:lookup(name)
  local found = nil
  for i = #self.scopes, 1, -1 do
    if found == nil and self.scopes[i][name] ~= nil then found = self.scopes[i][name] end
  end
  return found
end

local Compiler = {}
Compiler.__index = Compiler

function Compiler.new()
  return setmetatable({ builder = nil, target = nil, hidden = 0, env = project.env }, Compiler)
end

local METHODS = {
  move = { "motion_movesteps", { STEPS = "value" } },
  turn_right = { "motion_turnright", { DEGREES = "value" } },
  turn_left = { "motion_turnleft", { DEGREES = "value" } },
  goto_xy = { "motion_gotoxy", { X = "value", Y = "value" } },
  set_x = { "motion_setx", { X = "value" } },
  set_y = { "motion_sety", { Y = "value" } },
  change_x = { "motion_changexby", { DX = "value" } },
  change_y = { "motion_changeyby", { DY = "value" } },
  say = { "looks_say", { MESSAGE = "value" } },
  say_for = { "looks_sayforsecs", { MESSAGE = "value", SECS = "value" } },
  think = { "looks_think", { MESSAGE = "value" } },
  show = { "looks_show", {} },
  hide = { "looks_hide", {} },
  set_size = { "looks_setsizeto", { SIZE = "value" } },
  change_size = { "looks_changesizeby", { CHANGE = "value" } },
  delete_clone = { "control_delete_this_clone", {} },
  wait = { "control_wait", { DURATION = "value" } },
}

local METHOD_NAMES = {
  create_clone = true, ["goto"] = true, goto_ = true, go_to = true,
  pen_clear = true, stamp = true, pen_down = true, pen_up = true,
  set_pen_color = true, set_pen_size = true, set_pen_shade = true, set_pen_hue = true,
  change_pen_size = true, change_pen_shade = true, change_pen_hue = true,
  set_pen_color_param = true, change_pen_color_param = true,
  next_costume = true, set_rotation_style = true, point_towards = true,
  glide_to_xy = true, glide_to = true, bounce_on_edge = true, next_backdrop = true,
  think_for = true, of = true, change_volume = true, set_sound_effect = true,
  change_sound_effect = true, clear_sound_effects = true, stop_all_sounds = true,
  switch_costume = true, switch_backdrop = true, switch_backdrop_and_wait = true,
  go_to_front_back = true, go_forward_backward = true, change_effect = true,
  set_effect = true, touching = true, touching_color = true,
  color_touching_color = true, distance_to = true, ask_and_wait = true,
  set_drag_mode = true, play_sound = true, play_sound_until_done = true,
  set_volume = true, clear_graphic_effects = true, broadcast = true,
  broadcast_and_wait = true,
}
for name in pairs(METHODS) do METHOD_NAMES[name] = true end

local method_args_cache = setmetatable({}, { __mode = "k" })
local function method_args(spec)
  local cached = method_args_cache[spec]
  if cached then return cached end
  local keys = {}
  for k in pairs(spec[2]) do keys[#keys + 1] = k end
  table.sort(keys)
  method_args_cache[spec] = keys
  return keys
end

function Compiler:set_inputs(id, inputs) self.builder:set_inputs(id, inputs) end

function Compiler:path_of(expr)
  if not is_node(expr) then return nil end
  if expr.kind == "name" then return { expr.name } end
  if expr.kind == "index" then
    local p = self:path_of(expr.obj)
    if not p then return nil end
    local key = expr.key
    if key.kind == "str" then p[#p + 1] = key.value
    elseif key.kind == "int" then p[#p + 1] = key.value
    else return nil end
    return p
  end
  return nil
end

local function same_path(a, b)
  if not a or not b or #a ~= #b then return false end
  local same = true
  for i = 1, #a do if a[i] ~= b[i] then same = false end end
  return same
end

-- Whether the target declares this variable numeric-only: the decompiler then
-- writes it through the numeric shadow alone, so that assignment is the
-- variable set rather than a cache update.
local function numeric_only_name(target, name)
  local list = target and target.numeric_only
  if list == nil or name == nil then return false end
  local map = target._numeric_only_map
  if not map then
    map = {}
    for i = 1, #list do map[list[i]] = true end
    target._numeric_only_map = map
  end
  return map[name] == true
end

local TARGET_PROPERTIES = {
  x = true, y = true, direction = true, size = true, visible = true,
  volume = true, costume_number = true, costume_name = true,
  backdrop_number = true, backdrop_name = true,
}

function Compiler:path_of_ctx(expr, ctx)
  local path = self:path_of(expr)
  if not path then return nil end
  local first = path[1]
  if first ~= "self" and first ~= "stage" and first ~= "scratch" then
    local b = ctx:lookup(first)
    if b and b.kind == "target" then
      path[1] = b.is_self and "self" or "stage"
    elseif b and b.kind == "vartable" then
      -- A local bound to a target's vars/n/s/lists table is a view of that
      -- table: the decompiler hoists `local _n = self.n` and reads `_n.name`.
      local base = b.target == project.stage and "stage" or "self"
      local out = { base, b.shadow }
      for i = 2, #path do out[#out + 1] = path[i] end
      path = out
    end
  end
  return path
end

function Compiler:target_for_path(path, ctx)
  if path[1] == "self" then return ctx.target, 2 end
  if path[1] == "stage" then return project.stage, 2 end
  if path[1] == "scratch" and path[2] == "stage" then return project.stage, 3 end
  return nil, 0
end

function Compiler:resolve_var(expr, ctx, quiet, path)
  path = path or self:path_of_ctx(expr, ctx)
  if not path then return nil end
  local target, at = self:target_for_path(path, ctx)
  if not target then return nil end
  if #path == at + 1 and (path[at] == "vars" or path[at] == "vars_raw" or
      path[at] == "n" or path[at] == "s") then
    local v = find_var(target, path[at + 1])
    if not v then
      if quiet then return nil end
      v = ensure_undeclared_var(target, path[at + 1])
    end
    return { kind = "var", name = v.name, id = v.id, target = target }
  end
  if #path == at + 1 and path[at] == "lists" then
    local l = find_list(target, path[at + 1])
    if not l then
      if quiet then return nil end
      l = ensure_undeclared_list(target, path[at + 1])
    end
    return { kind = "listobj", name = l.name, id = l.id, binding = l, target = target }
  end
  if #path == at then
    local name = path[at]
    if name and not TARGET_PROPERTIES[name] then
      local v = find_var(target, name)
      if v then return { kind = "var", name = v.name, id = v.id, target = target } end
      local l = find_list(target, name)
      if l then return { kind = "listobj", name = l.name, id = l.id, binding = l, target = target } end
      if quiet then return nil end
      fail(expr, "unknown variable or list '" .. tostring(name) .. "'")
    end
  end
  return nil
end

function Compiler:resolve_target(expr, ctx, path)
  if not is_node(expr) then return nil end
  if expr.kind == "paren" then return self:resolve_target(expr.e, ctx) end
  if expr.kind == "name" then
    local b = ctx:lookup(expr.name)
    if b then
      if b.kind == "target" then return b end
      return nil
    end
  end
  path = path or self:path_of_ctx(expr, ctx)
  if not path then return nil end
  if path[1] == "self" and #path == 1 then
    return { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  end
  if path[1] == "self" and path[2] == "stage" and #path == 2 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  if path[1] == "stage" and #path == 1 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  if path[1] == "scratch" and path[2] == "stage" and #path == 2 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  return nil
end

-- `local _vars = self.vars_raw` / `local _n = self.n` / `local _stage_s = stage.s`
-- / `local lists = self.lists` name a target's variable/list tables; the alias
-- has to resolve to the same target variables/lists instead of becoming a
-- variable of its own.
function Compiler:resolve_vartable(expr, ctx, path)
  if not is_node(expr) then return nil end
  if expr.kind == "paren" then return self:resolve_vartable(expr.e, ctx) end
  path = path or self:path_of_ctx(expr, ctx)
  if not path then return nil end
  local target, at = self:target_for_path(path, ctx)
  if not target or #path ~= at then return nil end
  local field = path[at]
  if field ~= "vars" and field ~= "vars_raw" and field ~= "n" and field ~= "s" and
      field ~= "lists" then
    return nil
  end
  return { kind = "vartable", target = target, shadow = field }
end

local function list_alias_ref(lb)
  return { kind = "listobj", name = lb.name, id = lb.id, binding = lb.binding,
    fields = lb.fields, children = lb.children,
    table_binding = lb.is_table and lb or nil }
end

function Compiler:resolve_list(expr, ctx, path)
  if not is_node(expr) then return nil end
  if expr.kind == "paren" then return self:resolve_list(expr.e, ctx) end
  if expr.kind == "str" then
    local l = find_list(ctx.target, expr.value) or find_list(project.stage, expr.value)
    if l then return { kind = "listobj", name = l.name, id = l.id, binding = l } end
    return nil
  end
  if expr.kind == "name" then
    local b = ctx:lookup(expr.name)
    if b then
      if b.kind == "listobj" or b.kind == "list" then return list_alias_ref(b) end
      return nil
    end
    local l = find_list(ctx.target, expr.name) or find_list(project.stage, expr.name)
    if l then return { kind = "listobj", name = l.name, id = l.id, binding = l } end
    return nil
  end
  if expr.kind == "index" then
    local var = self:resolve_var(expr, ctx, true, path)
    if var then
      if var.kind == "listobj" or var.kind == "list" then return list_alias_ref(var) end
      return nil
    end
    local obj = self:resolve_list(expr.obj, ctx)
    if obj then
      local key = expr.key
      local key_name = nil
      if key and key.kind == "str" then key_name = key.value
      elseif key and key.kind == "int" then key_name = key.value end
      if key_name ~= nil and obj.children and obj.children[key_name] then
        return list_alias_ref(obj.children[key_name])
      end
    end
    return nil
  end
  return nil
end

function Compiler:find_procedure(ctx, name)
  local map = ctx.target._proc_map
  if not map then
    map = {}
    for _, p in ipairs(ctx.target.procedures) do map[p.key] = p end
    ctx.target._proc_map = map
  end
  return map[name]
end

local PROPERTY_OPCODES = {
  x = "motion_xposition", y = "motion_yposition",
  direction = "motion_direction", size = "looks_size", volume = "sound_volume",
  costume_number = "looks_costumenumbername", costume_name = "looks_costumenumbername",
  backdrop_number = "looks_backdropnumbername", backdrop_name = "looks_backdropnumbername",
}

function Compiler:read_property(expr, ctx, parent, path)
  path = path or self:path_of_ctx(expr, ctx)
  if not path then return nil end
  local target, prop = nil, nil
  if path[1] == "self" and #path == 2 then target = ctx.target; prop = path[2]
  elseif path[1] == "stage" and #path == 2 then target = project.stage; prop = path[2]
  elseif path[1] == "scratch" and path[2] == "stage" and #path == 3 then target = project.stage; prop = path[3]
  end
  if not target then return nil end
  local opcode = PROPERTY_OPCODES[prop]
  if not opcode then
    if TARGET_PROPERTIES[prop] then
      fail(expr, "property '" .. tostring(prop) .. "' cannot be read in Scratch")
    end
    return nil
  end
  local id = self.builder:add(opcode, parent)
  if prop == "costume_number" or prop == "costume_name" then
    self.builder.blocks[id].fields = { NUMBER_NAME = { prop == "costume_number" and "number" or "name", null } }
  elseif prop == "backdrop_number" or prop == "backdrop_name" then
    self.builder.blocks[id].fields = { NUMBER_NAME = { prop == "backdrop_number" and "number" or "name", null } }
  end
  return { kind = "block", id = id }
end

function Compiler:value_input(expr, ctx, owner, default_type)
  if is_node(expr) and expr.kind == "var" and expr.id then
    return ref_input(expr, default_type or 4, false)
  end
  local prev = self.bool_context
  self.bool_context = false
  local ref = self:expr(expr, ctx, owner)
  self.bool_context = prev
  if ref.kind == "map" then fail(expr, "map table cannot be used as a value") end
  return ref_input(ref, default_type or 4, false)
end

function Compiler:bool_input(expr, ctx, owner)
  if is_node(expr) and expr.kind == "call" and expr.fn and expr.fn.kind == "index"
      and expr.fn.obj and expr.fn.obj.kind == "name" and expr.fn.obj.name == "scratch"
      and expr.fn.key.value == "bool" then
    expr = expr.args[1]
  end
  local idiom_bool = self:idiomatic_bool_input(expr, ctx, owner)
  if idiom_bool then return idiom_bool end
  if is_node(expr) and (expr.kind == "true" or expr.kind == "false" or expr.kind == "int"
      or expr.kind == "num" or expr.kind == "str") then
    return { 1, { 10, scratch_string(const(expr, self.env)) } }
  end
  local prev = self.bool_context
  self.bool_context = true
  local ref = self:expr(expr, ctx, owner)
  self.bool_context = prev
  if ref.kind == "map" then fail(expr, "map table cannot be used as a condition") end
  return ref_input(ref, 10, true)
end

function Compiler:bool_input_no_pre(expr, ctx, owner)
  local saved = ctx.pre
  ctx.pre = nil
  local out = self:bool_input(expr, ctx, owner)
  ctx.pre = saved
  return out
end

local LITERAL_KINDS = { str = true, int = true, num = true, ["true"] = true, ["false"] = true }

function Compiler:menu_input(expr, ctx, owner, menu_opcode, field_name, default)
  local literal = nil
  if type(expr) == "table" and expr.kind and LITERAL_KINDS[expr.kind] then
    literal = const(expr, self.env)
  end
  if literal ~= nil then
    local id = self.builder:add(menu_opcode, owner, {
      shadow = true, fields = { [field_name] = { scratch_string(literal), null } },
    })
    return { 1, id }, id
  end
  local ref = self:expr(expr, ctx, owner)
  if ref.kind == "target" then
    local value = ref.value or ""
    if ref.is_self then value = ref.spec and ref.spec.is_stage and "_stage_" or "_myself_" end
    local id = self.builder:add(menu_opcode, owner, {
      shadow = true, fields = { [field_name] = { value, null } },
    })
    return { 1, id }, id
  end
  local id = self.builder:add(menu_opcode, owner, {
    shadow = true, fields = { [field_name] = { "", null } },
  })
  local slot
  if ref.kind == "block" then slot = ref.id
  elseif ref.kind == "var" then slot = { 12, ref.name, ref.id }
  elseif ref.kind == "list" or ref.kind == "listobj" then slot = { 13, ref.name, ref.id }
  else slot = { 10, scratch_string(ref.value) } end
  return { 3, slot, id }, id
end

function Compiler:operator(opcode, parent, inputs)
  local id = self.builder:add(opcode, parent)
  self.builder:set_inputs(id, inputs or {})
  return { kind = "block", id = id }
end

function Compiler:list_from(expr, ctx, parent)
  if is_node(expr) and expr.kind == "str" then
    local name = expr.value
    local l = find_list(ctx.target, name) or find_list(project.stage, name)
    if not l then fail(expr, "unknown list '" .. name .. "'") end
    return { kind = "listobj", name = l.name, id = l.id }
  end
  local ref = self:expr(expr, ctx, parent)
  if ref.kind == "map" then fail(expr, "map table cannot be used as a list") end
  if ref.kind == "listobj" or ref.kind == "list" then
    if ref.is_table then ref.array_used = true end
    return ref
  end
  fail(expr, "expected a list")
end

function Compiler:var_from_name(expr, ctx, global_default)
  if not (is_node(expr) and expr.kind == "str") then fail(expr, "variable name must be a string") end
  local name = expr.value
  local v = nil
  if global_default then
    v = find_var(project.stage, name)
  else
    v = find_var(ctx.target, name)
    if not v then v = find_var(project.stage, name) end
  end
  if not v then fail(expr, "unknown variable '" .. name .. "'") end
  return v
end

function Compiler:color_input(expr, ctx, owner)
  local ok, value = pcall(const, expr, self.env)
  if ok then
    local hex = nil
    if type(value) == "number" and value % 1 == 0 and value >= 0 and value <= 0xFFFFFF then
      hex = string.format("#%06x", value)
    elseif type(value) == "string" then
      local text = value:match("^%s*(.-)%s*$")
      if text:match("^#%x%x%x%x%x%x$") then
        hex = text:lower()
      elseif text:match("^#%x%x%x$") then
        hex = "#" .. text:sub(2,2):rep(2) .. text:sub(3,3):rep(2) .. text:sub(4,4):rep(2)
        hex = hex:lower()
      else
        local n = tonumber(text)
        if n and n % 1 == 0 and n >= 0 and n <= 0xFFFFFF then hex = string.format("#%06x", n) end
      end
    end
    if hex then return { 1, { 9, hex } } end
  end
  local ref = self:expr(expr, ctx, owner)
  local slot
  if ref.kind == "block" then slot = ref.id
  elseif ref.kind == "var" then slot = { 12, ref.name, ref.id }
  elseif ref.kind == "list" or ref.kind == "listobj" then slot = { 13, ref.name, ref.id }
  else slot = { 10, scratch_string(ref.value) } end
  return { 3, slot, { 9, "#000000" } }
end


function Compiler:procedure_call(node, proc, ctx, parent)
  local caller = ctx.current_proc
  local locals = nil
  if caller and proc and recursion.call_can_reenter(caller, proc) then
    locals = recursion.active_locals(ctx)
  end
  local first, last = nil, nil
  local prev = parent
  if locals and #locals > 0 then
    local f, l = recursion.emit_save(self, ctx, prev, locals)
    first, last = f, l
    prev = l
  end
  local id = self.builder:add("procedures_call", prev, {
    mutation = {
      tagName = "mutation", children = array({}),
      proccode = proc.proccode,
      argumentids = json.encode(array(proc.argument_ids or {})),
      warp = proc.warp and "true" or "false",
    },
  })
  if last then self.builder:link(last, id) else first = id end
  last = id
  local inputs = {}
  for i, argid in ipairs(proc.argument_ids or {}) do
    if node.args[i] then inputs[argid] = self:value_input(node.args[i], ctx, id, 4) end
  end
  self.builder:set_inputs(id, inputs)
  if locals and #locals > 0 then
    local _, l = recursion.emit_restore(self, ctx, id, locals)
    last = l
  end
  return { kind = "block", id = first, last = last }
end

function Compiler:add_comment(target, block_id, text)
  target.comments = target.comments or {}
  target._comment_counter = (target._comment_counter or 0) + 1
  local id = "comment_" .. target._comment_counter
  target.comments[id] = {
    blockId = block_id or null, x = 0, y = 0, width = 200, height = 100,
    minimized = false, text = text,
  }
  return id
end

function Compiler:attach_comments(ctx, block_id, node)
  if not node or not node._comments then return end
  for _, comment in ipairs(node._comments) do
    if not comment.emitted then
      comment.emitted = true
      self:add_comment(ctx.target, block_id, comment.text)
    end
  end
end

function Compiler:pre_new(parent)
  return { parent = parent, first = nil, last = nil }
end

function Compiler:pre_append(pre, first, last)
  if not first then return end
  if pre.last then
    self.builder:link(pre.last, first)
    self.builder.blocks[first].parent = pre.last
  else
    pre.first = first
  end
  pre.last = last
end

function Compiler:pre_emit(ctx, opcode, opts, build_inputs)
  local pre = ctx.pre
  if not pre then fail(ctx.current_proc or ctx.target, "procedure call cannot be used here") end
  local id = self.builder:add(opcode, pre.last or pre.parent, opts)
  local nested = self:pre_new(pre.last or pre.parent)
  local saved = ctx.pre
  ctx.pre = nested
  local inputs = build_inputs and build_inputs(id) or nil
  ctx.pre = saved
  self:pre_append(pre, nested.first, nested.last)
  self:pre_append(pre, id, id)
  if inputs then self.builder:set_inputs(id, inputs) end
  return id
end

function Compiler:pre_set_var(ctx, var, expr, default_type)
  return self:pre_emit(ctx, "data_setvariableto", {
    fields = { VARIABLE = { var.name, var.id } },
  }, function(id)
    return { VALUE = self:value_input(expr, ctx, id, default_type or 10) }
  end)
end

function Compiler:pre_set_build(ctx, var, build_ref, default_type)
  return self:pre_emit(ctx, "data_setvariableto", {
    fields = { VARIABLE = { var.name, var.id } },
  }, function(id)
    return { VALUE = ref_input(build_ref(id), default_type or 10, false) }
  end)
end

function Compiler:pre_set_ref(ctx, var, ref, default_type)
  return self:pre_set_build(ctx, var, function() return ref end, default_type)
end

local function scan_return_value(stmts, found)
  for _, stmt in ipairs(stmts or {}) do
    if is_node(stmt) then
      local k = stmt.kind
      if k == "return" then
        if stmt.rhs and #stmt.rhs > 0 then found.value = true end
      elseif k == "do" then
        scan_return_value(stmt.body, found)
      elseif k == "if" then
        for _, b in ipairs(stmt.blocks or {}) do scan_return_value(b, found) end
        scan_return_value(stmt.elsebody, found)
      elseif k == "while" or k == "repeat" or k == "numfor" or k == "genfor" then
        scan_return_value(stmt.body, found)
      end
    end
  end
end

function Compiler:procedure_has_return_value(proc)
  if proc._has_return_value ~= nil then return proc._has_return_value end
  local found = { value = false }
  scan_return_value(proc.proto and proc.proto.body, found)
  proc._has_return_value = found.value
  return found.value
end

function Compiler:ensure_return_var(proc, ctx)
  if proc.return_var then return proc.return_var end
  local v = ensure_hidden_var(ctx.target, proc.key .. "_ret", "")
  proc.return_var = v
  return v
end

function Compiler:call_procedure_value(expr, proc, ctx, parent)
  if not self:procedure_has_return_value(proc) then
    fail(expr, "procedure '" .. proc.key .. "' does not return a value")
  end
  if not ctx.pre then
    fail(expr, "procedure '" .. proc.key .. "' cannot be called in an expression here")
  end
  local ret = self:ensure_return_var(proc, ctx)
  local args = expr.args or {}
  local caller = ctx.current_proc
  local locals = nil
  if caller and recursion.call_can_reenter(caller, proc) then
    locals = recursion.active_locals(ctx)
  end
  if locals and #locals > 0 then
    recursion.pre_emit_save(self, ctx, locals)
  end
  local call_id = self:pre_emit(ctx, "procedures_call", {
    mutation = {
      tagName = "mutation", children = array({}),
      proccode = proc.proccode,
      argumentids = json.encode(array(proc.argument_ids or {})),
      warp = proc.warp and "true" or "false",
    },
  }, function(id)
    local inputs = {}
    for i, argid in ipairs(proc.argument_ids or {}) do
      if args[i] then inputs[argid] = self:value_input(args[i], ctx, id, 4) end
    end
    return inputs
  end)
  local tmp = ensure_hidden_var(ctx.target, proc.key .. "_call", "")
  self:pre_emit(ctx, "data_setvariableto", {
    fields = { VARIABLE = { tmp.name, tmp.id } },
  }, function(id)
    return { VALUE = ref_input({ kind = "var", name = ret.name, id = ret.id }, 10, false) }
  end)
  if locals and #locals > 0 then
    recursion.pre_emit_restore(self, ctx, locals)
  end
  return { kind = "var", name = tmp.name, id = tmp.id }
end

local function is_yield_stmt(stmt, ctx)
  if not (stmt and stmt.kind == "expr" and stmt.e) then return false end
  local e = stmt.e
  if e.kind == "call" and e.fn and e.fn.kind == "index" and e.fn.obj
      and e.fn.obj.kind == "name" and e.fn.obj.name == "scratch"
      and e.fn.key and e.fn.key.value == "yield" then
    return true
  end
  if e.kind == "methodcall" and e.name == "yield" and #(e.args or {}) == 0 then
    if ctx and ctx.target then
      for _, target in ipairs({ ctx.target, project.stage }) do
        for _, p in ipairs(target.procedures or {}) do
          if p.key == "yield" then return false end
        end
      end
    end
    return true
  end
  return false
end

local function strip_last_yield(stmts, ctx)
  local last = stmts[#stmts]
  if last and is_yield_stmt(last, ctx) then
    local copy = {}
    for i = 1, #stmts - 1 do copy[i] = stmts[i] end
    return copy
  end
  return stmts
end

local break_cache = setmetatable({}, { __mode = "k" })
local list_may_break
local function stmt_may_break(stmt)
  if not is_node(stmt) then return false end
  local cached = break_cache[stmt]
  if cached ~= nil then return cached end
  local result = false
  local k = stmt.kind
  if k == "break" then result = true
  elseif k == "do" then result = list_may_break(stmt.body)
  elseif k == "if" then
    local blocks = stmt.blocks or {}
    for i = 1, #blocks do
      if list_may_break(blocks[i]) then result = true; break end
    end
    if not result then result = list_may_break(stmt.elsebody) end
  end
  break_cache[stmt] = result
  return result
end
list_may_break = function(stmts)
  if not stmts then return false end
  local cached = break_cache[stmts]
  if cached ~= nil then return cached end
  local result = false
  for i = 1, #stmts do
    if stmt_may_break(stmts[i]) then result = true; break end
  end
  break_cache[stmts] = result
  return result
end

function Compiler:flag_zero_block(flag, parent)
  local id = self.builder:add("operator_equals", parent)
  self.builder:set_inputs(id, {
    OPERAND1 = ref_input({ kind = "var", name = flag.name, id = flag.id }, 10, false),
    OPERAND2 = { 1, { 10, "0" } },
  })
  return { kind = "block", id = id }
end

function Compiler:return_stmt(stmt, ctx, parent, terminal)
  local rhs = stmt.rhs or {}
  local top = ctx.return_stack and ctx.return_stack[#ctx.return_stack]
  local proc = top and top.proc
  if top and top.inline then fail(stmt, "return from a nested function is not supported here") end
  if #rhs > 1 then fail(stmt, "multiple return values are not supported") end
  if #rhs > 0 and not proc then
    fail(stmt, "returning a value is only supported inside a procedure")
  end
  local pre = self:pre_new(parent)
  local saved = ctx.pre
  ctx.pre = pre
  if proc and (#rhs > 0 or self:procedure_has_return_value(proc)) then
    local ret = self:ensure_return_var(proc, ctx)
    local value = #rhs > 0 and rhs[1] or { kind = "str", value = "", line = stmt.line }
    self:pre_set_var(ctx, ret, value, 10)
  end
  ctx.pre = saved
  local f, l = pre.first, pre.last
  if not terminal then
    local id = self.builder:add("control_stop", l or parent, {
      fields = { STOP_OPTION = { "this script", null } },
      mutation = { tagName = "mutation", children = array({}), hasnext = "false" },
    })
    if l then self.builder:link(l, id) else f = id end
    l = id
  end
  return f, l
end

function Compiler:sequence(stmts, ctx, parent, opts)
  opts = opts or {}
  local list = opts.strip_yield and strip_last_yield(stmts, ctx) or stmts
  local first, last = nil, nil
  local i = 1
  while i <= #list do
    local stmt = list[i]
    local pending = ctx.pending_comments
    if pending then
      local merged = {}
      for _, c in ipairs(pending) do merged[#merged + 1] = c end
      for _, c in ipairs(stmt._comments or {}) do merged[#merged + 1] = c end
      stmt._comments = merged
      ctx.pending_comments = nil
    end
    local f, l = nil, nil
    if stmt.kind == "return" then
      f, l = self:return_stmt(stmt, ctx, last or parent, opts.terminal_return and i == #list)
    else
      local saved_pre = ctx.pre
      local pre = self:pre_new(last or parent)
      ctx.pre = pre
      f, l = self:stmt(stmt, ctx, last or parent)
      ctx.pre = saved_pre
      if pre.first then
        if f then
          self.builder:link(pre.last, f)
          self.builder.blocks[f].parent = pre.last
          f = pre.first
        else
          f, l = pre.first, pre.last
        end
      end
    end
    if f then
      self:attach_comments(ctx, f, stmt)
      if last then self.builder:link(last, f) else first = f end
      last = l
    elseif stmt._comments then
      ctx.pending_comments = stmt._comments
    end
    if opts.break_flag and i < #list and stmt_may_break(stmt) then
      local rest = {}
      for j = i + 1, #list do rest[#rest + 1] = list[j] end
      local ifid = self.builder:add("control_if", last or parent)
      local cond = self:flag_zero_block(opts.break_flag, ifid)
      local rest_first = self:sequence(rest, ctx, ifid, opts)
      local inputs = { CONDITION = { 2, cond.id } }
      if rest_first then inputs.SUBSTACK = { 2, rest_first } end
      self.builder:set_inputs(ifid, inputs)
      if last then self.builder:link(last, ifid) else first = ifid end
      last = ifid
      break
    end
    i = i + 1
  end
  return first, last
end


function Compiler:compile_procedure(proc, ctx, index)
  local b = self.builder
  local def = b:add("procedures_definition", nil, { topLevel = true, x = 0, y = index * 400 })
  self:attach_comments(ctx, def, { _comments = proc.comments })
  local shadows = {}
  proc.argument_ids = {}
  for i, param in ipairs(proc.params) do
    local argid = "argid_" .. i
    proc.argument_ids[i] = argid
    local opcode = param.type == "boolean" and "argument_reporter_boolean" or "argument_reporter_string_number"
    local sid = b:add(opcode, nil, { shadow = true, fields = { VALUE = { param.name, null } } })
    shadows[#shadows + 1] = sid
  end
  local mutation = {
    tagName = "mutation", children = array({}), proccode = proc.proccode,
    argumentids = json.encode(array(proc.argument_ids)),
    argumentnames = json.encode(array((function()
      local n = {}; for i, p in ipairs(proc.params) do n[i] = p.name end; return n
    end)())),
    argumentdefaults = json.encode(array((function()
      local n = {}; for i, p in ipairs(proc.params) do n[i] = p.default or "" end; return n
    end)())),
    argumenttypes = json.encode(array((function()
      local n = {}; for i, p in ipairs(proc.params) do n[i] = p.type end; return n
    end)())),
    warp = proc.warp and "true" or "false",
  }
  local proto = b:add("procedures_prototype", def, { shadow = true, mutation = mutation })
  for _, sid in ipairs(shadows) do b.blocks[sid].parent = proto end
  local proto_inputs = {}
  for i, sid in ipairs(shadows) do proto_inputs[proc.argument_ids[i]] = { 1, sid } end
  b:set_inputs(proto, proto_inputs)
  b:set_inputs(def, { custom_block = { 1, proto } })

  ctx:push()
  ctx.current_proc = proc
  local self_ref = { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  local stage_ref = { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  ctx:bind("self", self_ref)
  ctx:bind("stage", stage_ref)
  local body_names = proc.proto and proc.proto.params or {}
  local offset = 0
  if proc.receiver and body_names[1] == proc.receiver then offset = 1
  elseif body_names[1] == "self" or body_names[1] == "stage" then offset = 1 end
  if offset == 1 and body_names[1] then
    ctx:bind(body_names[1], body_names[1] == "stage" and stage_ref or self_ref)
  end
  for i, param in ipairs(proc.params) do
    local binding = { kind = "param", name = param.name, typ = param.type }
    ctx:bind(param.name, binding)
    local body_name = body_names[offset + i]
    if body_name and body_name ~= param.name then ctx:bind(body_name, binding) end
  end
  local entry = nil
  if self:procedure_has_return_value(proc) then
    local ret = self:ensure_return_var(proc, ctx)
    local setid = b:add("data_setvariableto", def, { fields = { VARIABLE = { ret.name, ret.id } } })
    b:set_inputs(setid, { VALUE = { 1, { 10, "" } } })
    b:link(def, setid)
    entry = setid
  end
  ctx.return_stack[#ctx.return_stack + 1] = { proc = proc }
  ctx.pending_comments = nil
  local first = self:sequence(proc.proto.body or {}, ctx, entry or def, { terminal_return = true })
  if ctx.pending_comments then
    self:attach_comments(ctx, def, { _comments = ctx.pending_comments })
    ctx.pending_comments = nil
  end
  ctx.return_stack[#ctx.return_stack] = nil
  ctx:pop()
  ctx.current_proc = nil
  if first then b:link(entry or def, first) end
  return def
end

local HAT_OPCODES = {
  when_green_flag = "event_whenflagclicked",
  when_key_pressed = "event_whenkeypressed",
  when_this_sprite_clicked = "event_whenthisspriteclicked",
  when_stage_clicked = "event_whenstageclicked",
  when_broadcast = "event_whenbroadcastreceived",
  when_backdrop_switches_to = "event_whenbackdropswitchesto",
  when_greater_than = "event_whengreaterthan",
  when_cloned = "control_start_as_clone",
}

function Compiler:compile_script(script, ctx, index)
  local b = self.builder
  local hat = script.hat
  local opcode = HAT_OPCODES[hat]
  if not opcode then fail(script, "unknown hat '" .. tostring(hat) .. "'") end
  local id = b:add(opcode, nil, { topLevel = true, x = 0, y = index * 400 })
  self:attach_comments(ctx, id, { _comments = script.comments })
  local fields, inputs = {}, {}
  if hat == "when_key_pressed" then
    fields.KEY_OPTION = { const_str(script.args[1], self.env, "key"), null }
  elseif hat == "when_broadcast" then
    local name = const_str(script.args[1], self.env, "broadcast")
    local bid = ensure_broadcast(name)
    fields.BROADCAST_OPTION = { canonical_broadcast(name), bid }
  elseif hat == "when_backdrop_switches_to" then
    fields.BACKDROP = { const_str(script.args[1], self.env, "backdrop"), null }
  elseif hat == "when_greater_than" then
    fields.WHENGREATERTHANMENU = { const_str(script.args[1], self.env, "greater-than option"), null }
    inputs.VALUE = self:value_input(script.args[2], ctx, id, 4)
  end
  b.blocks[id].fields = fields
  b:set_inputs(id, inputs)

  local params = script.proto and script.proto.params or {}
  if #params > 1 then
    fail(script, "script functions may take at most one parameter (the target), got " .. #params)
  end
  if script.proto and script.proto.is_vararg then
    fail(script, "vararg script functions are not supported")
  end
  ctx:push()
  ctx.current_proc = nil
  local self_ref = { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  local stage_ref = { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  ctx:bind("self", self_ref)
  ctx:bind("stage", stage_ref)
  if params[1] then ctx:bind(params[1], params[1] == "stage" and stage_ref or self_ref) end
  ctx.pending_comments = nil
  local first = self:sequence(script.proto.body or {}, ctx, id, { terminal_return = true })
  if ctx.pending_comments then
    self:attach_comments(ctx, id, { _comments = ctx.pending_comments })
    ctx.pending_comments = nil
  end
  ctx:pop()
  if first then b:link(id, first) end
  return id
end

function Compiler:compile_target(target)
  self.builder = Builder.new()
  self.target = target
  recursion.prepare(self, target)
  local ctx = Ctx.new(self, target)
  for i, proc in ipairs(target.procedures) do
    self:compile_procedure(proc, ctx, i - 1)
  end
  for i, script in ipairs(target.scripts) do
    self:compile_script(script, ctx, #target.procedures + i - 1)
  end
  comments_mod.emit_workspace(self, target)
  target.blocks = self.builder.blocks
  target._block_count = self.builder.n
  target._uses_pen = self.builder.uses_pen
end

M.Ctx = Ctx
M.Compiler = Compiler
M.METHODS = METHODS
M.METHOD_NAMES = METHOD_NAMES
M.method_args = method_args
M.same_path = same_path
M.numeric_only_name = numeric_only_name
M.strip_last_yield = strip_last_yield
M.list_may_break = list_may_break
return M
end
