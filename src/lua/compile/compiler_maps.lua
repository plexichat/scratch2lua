-- Dynamic-key map tables backed by hidden key/value lists.

return function(deps)
local type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math = type, pairs, ipairs, next, tostring, tonumber, setmetatable, getmetatable, string, table, math
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local null = core.null
local scratch_string = core.scratch_string
local project_mod = deps.project
local const = project_mod.const
local const_str = project_mod.const_str
local find_var = project_mod.find_var
local find_list = project_mod.find_list
local project = project_mod.project
local ensure_hidden_var = project_mod.ensure_hidden_var
local ensure_list = project_mod.ensure_list
local builder_mod = deps.builder
local ref_input = builder_mod.ref_input
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler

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
  point_in_direction = true,
  glide_to_xy = true, glide_to = true, bounce_on_edge = true, next_backdrop = true,
  think_for = true, of = true, change_volume = true, set_sound_effect = true,
  change_sound_effect = true, clear_sound_effects = true, stop_all_sounds = true,
  switch_costume = true, switch_costume_to = true, switch_backdrop = true,
  switch_backdrop_to = true, switch_backdrop_and_wait = true,
  switch_backdrop_to_and_wait = true,
  go_to_front_back = true, go_forward_backward = true, change_effect = true,
  set_effect = true, touching = true, touching_color = true,
  color_touching_color = true, distance_to = true, ask_and_wait = true,
  set_drag_mode = true, play_sound = true, play_sound_until_done = true,
  set_volume = true, clear_graphic_effects = true, broadcast = true,
  broadcast_and_wait = true, show_variable = true, hide_variable = true,
  show_list = true, hide_list = true,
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

compiler_mod.METHODS = METHODS
compiler_mod.METHOD_NAMES = METHOD_NAMES
compiler_mod.method_args = method_args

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

local LITERAL_KINDS = { str = true, int = true, num = true, ["true"] = true, ["false"] = true }
local TARGET_MENU_MODES = {
  control_create_clone_of_menu = "clone", sensing_of_object_menu = "of",
  motion_goto_menu = "sprite", motion_glideto_menu = "sprite",
  motion_pointtowards_menu = "sprite", sensing_touchingobjectmenu = "sprite",
  sensing_distancetomenu = "sprite", event_touchingobjectmenu = "sprite",
}
local NUMERIC_MENUS = { looks_costume = true, looks_backdrops = true }

function Compiler:menu_input(expr, ctx, owner, menu_opcode, field_name, default)
  if expr == nil then expr = { kind = "str", value = default or "null" } end
  if type(expr) == "table" and expr.kind == "nil" then
    expr = { kind = "str", value = "null", line = expr.line }
  end
  local literal = nil
  if type(expr) == "table" and expr.kind and LITERAL_KINDS[expr.kind] then
    literal = const(expr, self.env)
  end
  if literal ~= nil then
    local id = self.builder:add(menu_opcode, owner, {
      shadow = true, fields = { [field_name] = { scratch_string(literal), null } },
    })
    if type(literal) == "number" and NUMERIC_MENUS[menu_opcode] then
      local add = self.builder:add("operator_add", owner)
      self.builder:set_inputs(add, {
        NUM1 = { 1, { 4, "0" } },
        NUM2 = { 1, { 4, scratch_string(literal) } },
      })
      return { 3, add, id }, id
    end
    return { 1, id }, id
  end
  local ref = self:expr(expr, ctx, owner)
  if ref.kind == "target" then
    local mode = TARGET_MENU_MODES[menu_opcode]
    if not mode then fail(expr, "menu does not accept a target") end
    local value = ref.value or ""
    if mode == "clone" then
      if ref.spec and ref.spec.is_stage then fail(expr, "cannot clone the stage") end
      value = "_myself_"
    elseif mode == "of" then
      value = ref.spec and ref.spec.is_stage and "_stage_" or (ref.spec and ref.spec.name or value)
    elseif mode == "sprite" then
      if ref.spec and ref.spec.is_stage then fail(expr, "menu does not accept the stage") end
      value = ref.spec and ref.spec.name or value
    end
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
  elseif ref.kind == "nil" then slot = { 10, "null" }
  else slot = { 10, scratch_string(ref.value) } end
  return { 3, slot, id }, id
end

function Compiler:go_forward_backward_block(call, ctx, parent)
  local b = self.builder
  local args = call.args or {}
  if #args < 1 or #args > 2 then fail(call, "go_forward_backward expects one or two arguments") end
  local id = b:add("looks_goforwardbackwardlayers", parent)
  local direction, amount
  if #args == 2 then
    local ok, dir = pcall(const, args[1], self.env)
    if not ok then fail(args[1], "layer direction must be a constant") end
    direction = dir == "forward" and "forward" or "backward"
    local ok2, layers = pcall(const, args[2], self.env)
    if ok2 and type(layers) == "number" then
      local delta = math.floor(layers)
      if direction == "backward" then delta = -delta end
      if delta < 0 then
        direction = "backward"
        amount = { kind = "num", value = -delta, line = args[2] and args[2].line }
      else
        direction = "forward"
        amount = { kind = "num", value = delta, line = args[2] and args[2].line }
      end
    else
      amount = args[2]
    end
  else
    local ok, folded = pcall(const, args[1], self.env)
    if ok and type(folded) == "number" then
      local delta = math.floor(folded)
      if delta < 0 then
        direction = "backward"
        amount = { kind = "num", value = -delta, line = args[1] and args[1].line }
      else
        direction = "forward"
        amount = { kind = "num", value = delta, line = args[1] and args[1].line }
      end
    else
      direction = "forward"
      amount = args[1]
    end
  end
  b.blocks[id].fields = { FORWARD_BACKWARD = { direction, null } }
  b:set_inputs(id, { NUM = self:value_input(amount, ctx, id, 4) })
  return { kind = "block", id = id }
end

function Compiler:show_hide_stmt(name, args, ctx, parent, global_default)
  local arg = args[1]
  if arg == nil then fail(nil, name .. " expects a name") end
  local is_var = name == "show_variable" or name == "hide_variable"
  local global = global_default or false
  if args[2] ~= nil then
    local scope = const_str(args[2], self.env, "scope")
    if scope ~= "global" then fail(args[2], "scope must be \"global\" or omitted") end
    global = true
  end
  if is_var then
    local v
    if is_node(arg) and arg.kind == "str" then
      v = self:var_from_name(arg, ctx, global)
    else
      local ref = self:resolve_var(arg, ctx)
      if not (ref and ref.kind == "var") then fail(arg, "expected a variable name or variable reference") end
      if global then
        local found = find_var(project.stage, ref.name)
        if not found then fail(arg, "unknown global variable '" .. ref.name .. "'") end
        v = found
      else
        v = ref
      end
    end
    local opcode = name == "show_variable" and "data_showvariable" or "data_hidevariable"
    local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
    return id, id
  end
  local l
  if global then
    local name_value
    if is_node(arg) and arg.kind == "str" then
      name_value = arg.value
    else
      local ref = self:expr(arg, ctx, parent)
      if not (ref.kind == "listobj" or ref.kind == "list") then fail(arg, "expected a list") end
      name_value = ref.name
    end
    local found = find_list(project.stage, name_value)
    if not found then fail(arg, "unknown global list '" .. name_value .. "'") end
    l = { kind = "listobj", name = found.name, id = found.id }
  else
    l = self:list_from(arg, ctx, parent)
  end
  local opcode = name == "show_list" and "data_showlist" or "data_hidelist"
  local id = self.builder:add(opcode, parent, { fields = { LIST = { l.name, l.id } } })
  return id, id
end

return { METHODS = METHODS, METHOD_NAMES = METHOD_NAMES, method_args = method_args }
end
