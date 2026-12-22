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
local ensure_broadcast = project_mod.ensure_broadcast
local canonical_broadcast = project_mod.canonical_broadcast
local builder_mod = deps.builder
local Builder = builder_mod.Builder
local ref_input = builder_mod.ref_input

local M = {}

local Ctx = {}
Ctx.__index = Ctx

function Ctx.new(compiler, target)
  return setmetatable({
    compiler = compiler, target = target, scopes = {}, env = project.env,
    builder = compiler.builder, current_proc = nil,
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

local function method_args(spec)
  local keys = {}
  for k in pairs(spec[2]) do keys[#keys + 1] = k end
  table.sort(keys)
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

function Compiler:target_for_path(path, ctx)
  if path[1] == "self" then return ctx.target, 2 end
  if path[1] == "stage" then return project.stage, 2 end
  if path[1] == "scratch" and path[2] == "stage" then return project.stage, 3 end
  return nil, 0
end

function Compiler:resolve_var(expr, ctx)
  local path = self:path_of(expr)
  if not path then return nil end
  local target, at = self:target_for_path(path, ctx)
  if not target then return nil end
  if #path == at + 1 and (path[at] == "vars" or path[at] == "n" or path[at] == "s") then
    local v = find_var(target, path[at + 1])
    if not v then fail(expr, "unknown variable '" .. tostring(path[at + 1]) .. "'") end
    return { kind = "var", name = v.name, id = v.id, target = target }
  end
  if #path == at + 1 and path[at] == "lists" then
    local l = find_list(target, path[at + 1])
    if not l then fail(expr, "unknown list '" .. tostring(path[at + 1]) .. "'") end
    return { kind = "listobj", name = l.name, id = l.id, binding = l, target = target }
  end
  return nil
end

function Compiler:resolve_target(expr, ctx)
  local path = self:path_of(expr)
  if not path then return nil end
  if path[1] == "self" and #path == 1 then
    return { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true }
  end
  if path[1] == "stage" and #path == 1 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  if path[1] == "scratch" and path[2] == "stage" and #path == 2 then
    return { kind = "target", value = project.stage.name, spec = project.stage, is_self = false }
  end
  return nil
end

function Compiler:read_property(expr, ctx, parent)
  local path = self:path_of(expr)
  if not path then return nil end
  local target = nil
  if path[1] == "self" and #path == 2 then target = ctx.target
  elseif path[1] == "stage" and #path == 2 then target = project.stage end
  if not target then return nil end
  local prop = path[2]
  local opcode = ({ x = "motion_xposition", y = "motion_yposition",
    direction = "motion_direction", size = "looks_size", volume = "sound_volume",
    costume_number = "looks_costumenumbername", costume_name = "looks_costumenumbername",
    backdrop_number = "looks_backdropnumbername", backdrop_name = "looks_backdropnumbername" })[prop]
  if not opcode then return nil end
  local id = self.builder:add(opcode, parent)
  if prop == "costume_number" or prop == "costume_name" then
    self.builder.blocks[id].fields = { NUMBER_NAME = { prop == "costume_number" and "number" or "name", null } }
  elseif prop == "backdrop_number" or prop == "backdrop_name" then
    self.builder.blocks[id].fields = { NUMBER_NAME = { prop == "backdrop_number" and "number" or "name", null } }
  end
  return { kind = "block", id = id }
end

function Compiler:value_input(expr, ctx, owner, default_type)
  local ref = self:expr(expr, ctx, owner)
  return ref_input(ref, default_type or 4, false)
end

function Compiler:bool_input(expr, ctx, owner)
  if is_node(expr) and expr.kind == "call" and expr.fn and expr.fn.kind == "index"
      and expr.fn.obj and expr.fn.obj.kind == "name" and expr.fn.obj.name == "scratch"
      and expr.fn.key.value == "bool" then
    expr = expr.args[1]
  end
  if is_node(expr) and (expr.kind == "true" or expr.kind == "false" or expr.kind == "int"
      or expr.kind == "num" or expr.kind == "str") then
    return { 1, { 10, scratch_string(const(expr, self.env)) } }
  end
  local ref = self:expr(expr, ctx, owner)
  return ref_input(ref, 10, true)
end

function Compiler:menu_input(expr, ctx, owner, menu_opcode, field_name, default)
  local literal = nil
  local literal_kinds = { str = true, int = true, num = true, ["true"] = true, ["false"] = true }
  if type(expr) == "table" and expr.kind and literal_kinds[expr.kind] then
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
  if ref.kind == "listobj" or ref.kind == "list" then return ref end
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
  local id = self.builder:add("procedures_call", parent, {
    mutation = {
      tagName = "mutation", children = array({}),
      proccode = proc.proccode,
      argumentids = json.encode(array(proc.argument_ids or {})),
      warp = "false",
    },
  })
  local inputs = {}
  for i, argid in ipairs(proc.argument_ids or {}) do
    if node.args[i] then inputs[argid] = self:value_input(node.args[i], ctx, id, 4) end
  end
  self.builder:set_inputs(id, inputs)
  return { kind = "block", id = id }
end

local function strip_last_yield(stmts)
  local copy = {}
  for i, s in ipairs(stmts) do copy[i] = s end
  local last = copy[#copy]
  if last and last.kind == "expr" and last.e and last.e.kind == "call"
      and last.e.fn and last.e.fn.kind == "index" and last.e.fn.obj
      and last.e.fn.obj.kind == "name" and last.e.fn.obj.name == "scratch"
      and last.e.fn.key.value == "yield" then
    copy[#copy] = nil
  end
  return copy
end

function Compiler:sequence(stmts, ctx, parent, opts)
  opts = opts or {}
  local list = opts.strip_yield and strip_last_yield(stmts) or stmts
  local first, last = nil, nil
  for index, stmt in ipairs(list) do
    if stmt.kind == "return" then
      if stmt.rhs and #stmt.rhs > 0 then fail(stmt, "returning a value is not supported") end
      if not (opts.terminal_return and index == #list) then
        local id = self.builder:add("control_stop", last or parent, {
          fields = { STOP_OPTION = { "this script", null } },
          mutation = { tagName = "mutation", children = array({}), hasnext = "false" },
        })
        if last then self.builder:link(last, id) else first = id end
        last = id
      end
    else
      local f, l = self:stmt(stmt, ctx, last or parent)
      if f then
        if last then self.builder:link(last, f) else first = f end
        last = l
      end
    end
  end
  return first, last
end

function Compiler:compile_procedure(proc, ctx, index)
  local b = self.builder
  local def = b:add("procedures_definition", nil, { topLevel = true, x = 0, y = index * 400 })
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
  ctx:bind("self", { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true })
  ctx:bind("stage", { kind = "target", value = project.stage.name, spec = project.stage, is_self = false })
  local body_names = proc.proto and proc.proto.params or {}
  local offset = 0
  if body_names[1] == "self" or body_names[1] == "stage" then offset = 1 end
  for i, param in ipairs(proc.params) do
    local binding = { kind = "param", name = param.name, typ = param.type }
    ctx:bind(param.name, binding)
    local body_name = body_names[offset + i]
    if body_name and body_name ~= param.name then ctx:bind(body_name, binding) end
  end
  local first = self:sequence(proc.proto.body or {}, ctx, def, { terminal_return = true })
  ctx:pop()
  ctx.current_proc = nil
  if first then b:link(def, first) end
  return def
end

function Compiler:compile_script(script, ctx, index)
  local b = self.builder
  local hat = script.hat
  local opcode = ({
    when_green_flag = "event_whenflagclicked",
    when_key_pressed = "event_whenkeypressed",
    when_this_sprite_clicked = "event_whenthisspriteclicked",
    when_stage_clicked = "event_whenstageclicked",
    when_broadcast = "event_whenbroadcastreceived",
    when_backdrop_switches_to = "event_whenbackdropswitchesto",
    when_greater_than = "event_whengreaterthan",
    when_cloned = "control_start_as_clone",
  })[hat]
  if not opcode then fail(script, "unknown hat '" .. tostring(hat) .. "'") end
  local id = b:add(opcode, nil, { topLevel = true, x = 0, y = index * 400 })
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

  ctx:push()
  ctx.current_proc = nil
  ctx:bind("self", { kind = "target", value = ctx.target.name, spec = ctx.target, is_self = true })
  ctx:bind("stage", { kind = "target", value = project.stage.name, spec = project.stage, is_self = false })
  local first = self:sequence(script.proto.body or {}, ctx, id, { terminal_return = true })
  ctx:pop()
  if first then b:link(id, first) end
  return id
end

function Compiler:compile_target(target)
  self.builder = Builder.new()
  self.target = target
  local ctx = Ctx.new(self, target)
  for i, proc in ipairs(target.procedures) do
    self:compile_procedure(proc, ctx, i - 1)
  end
  for i, script in ipairs(target.scripts) do
    self:compile_script(script, ctx, #target.procedures + i - 1)
  end
  target.blocks = self.builder.blocks
  target._block_count = self.builder.n
end

M.Ctx = Ctx
M.Compiler = Compiler
M.METHODS = METHODS
M.method_args = method_args
M.same_path = same_path
M.strip_last_yield = strip_last_yield
return M
end
