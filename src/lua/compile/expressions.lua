return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local null = core.null
local project_mod = deps.project
local project = project_mod.project
local const = project_mod.const
local const_str = project_mod.const_str
local find_var = project_mod.find_var
local builder_mod = deps.builder
local ref_prim = builder_mod.ref_prim
local ref_input = builder_mod.ref_input
local compiler_mod = deps.compiler
local Compiler = compiler_mod.Compiler
local METHODS = compiler_mod.METHODS
local method_args = compiler_mod.method_args

local M = {}

function Compiler:method_block(call, ctx, parent)
  local name = call.name
  local b = self.builder
  if name == "create_clone" then
    local id = b:add("control_create_clone_of", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "control_create_clone_of_menu", "CLONE_OPTION", "_myself_")
    b:set_inputs(id, { CLONE_OPTION = menu })
    return { kind = "block", id = id }
  end
  if name == "goto" or name == "goto_" or name == "go_to" then
    local id = b:add("motion_goto", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "motion_goto_menu", "TO", "")
    b:set_inputs(id, { TO = menu })
    return { kind = "block", id = id }
  end
  if name == "pen_clear" then
    return { kind = "block", id = b:add("pen_clear", parent) }
  end
  if name == "stamp" then
    return { kind = "block", id = b:add("pen_stamp", parent) }
  end
  if name == "pen_down" then
    return { kind = "block", id = b:add("pen_penDown", parent) }
  end
  if name == "pen_up" then
    return { kind = "block", id = b:add("pen_penUp", parent) }
  end
  if name == "set_pen_color" then
    local id = b:add("pen_setPenColorToColor", parent)
    b:set_inputs(id, { COLOR = self:color_input(call.args[1], ctx, id) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_size" then
    local id = b:add("pen_setPenSizeTo", parent)
    b:set_inputs(id, { SIZE = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_shade" then
    local id = b:add("pen_setPenShadeToNumber", parent)
    b:set_inputs(id, { SHADE = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_hue" then
    local id = b:add("pen_setPenHueToNumber", parent)
    b:set_inputs(id, { HUE = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "change_pen_size" or name == "change_pen_shade" or name == "change_pen_hue" then
    local spec = ({
      change_pen_size = { "pen_changePenSizeBy", "SIZE" },
      change_pen_shade = { "pen_changePenShadeBy", "SHADE" },
      change_pen_hue = { "pen_changePenHueBy", "HUE" },
    })[name]
    local id = b:add(spec[1], parent)
    b:set_inputs(id, { [spec[2]] = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_pen_color_param" or name == "change_pen_color_param" then
    local opcode = name == "set_pen_color_param" and "pen_setPenColorParamTo" or "pen_changePenColorParamBy"
    local id = b:add(opcode, parent)
    b.blocks[id].fields = { COLOR_PARAM = { const_str(call.args[1], self.env, "pen color parameter"), null } }
    b:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "next_costume" then
    return { kind = "block", id = b:add("looks_nextcostume", parent) }
  end
  if name == "set_rotation_style" then
    local id = b:add("motion_setrotationstyle", parent)
    b.blocks[id].fields = { STYLE = { const_str(call.args[1], self.env, "rotation style"), null } }
    return { kind = "block", id = id }
  end
  if name == "point_towards" then
    local id = b:add("motion_pointtowards", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "motion_pointtowards_menu", "TOWARDS", "_mouse_")
    b:set_inputs(id, { TOWARDS = menu })
    return { kind = "block", id = id }
  end
  if name == "glide_to_xy" then
    local id = b:add("motion_glidesecstoxy", parent)
    b:set_inputs(id, {
      SECS = self:value_input(call.args[1], ctx, id, 4),
      X = self:value_input(call.args[2], ctx, id, 4),
      Y = self:value_input(call.args[3], ctx, id, 4),
    })
    return { kind = "block", id = id }
  end
  if name == "glide_to" then
    local id = b:add("motion_glideto", parent)
    local menu = self:menu_input(call.args[2], ctx, id, "motion_glideto_menu", "TO", "_mouse_")
    b:set_inputs(id, { SECS = self:value_input(call.args[1], ctx, id, 4), TO = menu })
    return { kind = "block", id = id }
  end
  if name == "bounce_on_edge" then
    return { kind = "block", id = b:add("motion_ifonedgebounce", parent) }
  end
  if name == "next_backdrop" then
    return { kind = "block", id = b:add("looks_nextbackdrop", parent) }
  end
  if name == "think_for" then
    local id = b:add("looks_thinkforsecs", parent)
    b:set_inputs(id, {
      MESSAGE = self:value_input(call.args[1], ctx, id, 10),
      SECS = self:value_input(call.args[2], ctx, id, 4),
    })
    return { kind = "block", id = id }
  end
  if name == "of" then
    local id = b:add("sensing_of", parent)
    b.blocks[id].fields = { PROPERTY = { const_str(call.args[1], self.env, "sensed property"), null } }
    local menu = self:menu_input(call.args[2], ctx, id, "sensing_of_object_menu", "OBJECT", "_stage_")
    b:set_inputs(id, { OBJECT = menu })
    return { kind = "block", id = id }
  end
  if name == "change_volume" then
    local id = b:add("sound_changevolumeby", parent)
    b:set_inputs(id, { VOLUME = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "set_sound_effect" or name == "change_sound_effect" then
    local opcode = name == "set_sound_effect" and "sound_seteffectto" or "sound_changeeffectby"
    local id = b:add(opcode, parent)
    b.blocks[id].fields = { EFFECT = { const_str(call.args[1], self.env, "sound effect"), null } }
    b:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "clear_sound_effects" then
    return { kind = "block", id = b:add("sound_cleareffects", parent) }
  end
  if name == "stop_all_sounds" then
    return { kind = "block", id = b:add("sound_stopallsounds", parent) }
  end
  if name == "switch_costume" then
    local id = b:add("looks_switchcostumeto", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "looks_costume", "COSTUME", "costume1")
    b:set_inputs(id, { COSTUME = menu })
    return { kind = "block", id = id }
  end
  if name == "switch_backdrop" or name == "switch_backdrop_and_wait" then
    local opcode = name == "switch_backdrop" and "looks_switchbackdropto" or "looks_switchbackdroptoandwait"
    local id = b:add(opcode, parent)
    local menu = self:menu_input(call.args[1], ctx, id, "looks_backdrops", "BACKDROP", "backdrop1")
    b:set_inputs(id, { BACKDROP = menu })
    return { kind = "block", id = id }
  end
  if name == "go_to_front_back" then
    local id = b:add("looks_gotofrontback", parent)
    local v = const_str(call.args[1], self.env, "layer position")
    b.blocks[id].fields = { FRONT_BACK = { v, null } }
    return { kind = "block", id = id }
  end
  if name == "go_forward_backward" then
    local id = b:add("looks_goforwardbackwardlayers", parent)
    local amount = call.args[1]
    local direction = "forward"
    local folded_ok, folded = pcall(const, amount, self.env)
    if not folded_ok then folded = nil end
    if type(folded) == "number" and folded < 0 then
      direction = "backward"
      amount = { kind = "num", value = -folded, line = amount and amount.line }
    end
    b.blocks[id].fields = { FORWARD_BACKWARD = { direction, null } }
    b:set_inputs(id, { NUM = self:value_input(amount, ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "change_effect" or name == "set_effect" then
    local opcode = name == "change_effect" and "looks_changeeffectby" or "looks_seteffectto"
    local id = b:add(opcode, parent)
    local v = const_str(call.args[1], self.env, "effect")
    b.blocks[id].fields = { EFFECT = { v, null } }
    local input = name == "change_effect" and "CHANGE" or "VALUE"
    b:set_inputs(id, { [input] = self:value_input(call.args[2], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "touching" then
    local id = b:add("sensing_touchingobject", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "sensing_touchingobjectmenu", "TOUCHINGOBJECTMENU", "_mouse_")
    b:set_inputs(id, { TOUCHINGOBJECTMENU = menu })
    return { kind = "block", id = id }
  end
  if name == "touching_color" then
    local id = b:add("sensing_touchingcolor", parent)
    b:set_inputs(id, { COLOR = self:color_input(call.args[1], ctx, id) })
    return { kind = "block", id = id }
  end
  if name == "color_touching_color" then
    local id = b:add("sensing_coloristouchingcolor", parent)
    b:set_inputs(id, {
      COLOR = self:color_input(call.args[1], ctx, id),
      COLOR2 = self:color_input(call.args[2], ctx, id),
    })
    return { kind = "block", id = id }
  end
  if name == "distance_to" then
    local id = b:add("sensing_distanceto", parent)
    local menu = self:menu_input(call.args[1], ctx, id, "sensing_distancetomenu", "DISTANCETOMENU", "_mouse_")
    b:set_inputs(id, { DISTANCETOMENU = menu })
    return { kind = "block", id = id }
  end
  if name == "ask_and_wait" then
    local id = b:add("sensing_askandwait", parent)
    b:set_inputs(id, { QUESTION = self:value_input(call.args[1], ctx, id, 10) })
    return { kind = "block", id = id }
  end
  if name == "set_drag_mode" then
    local id = b:add("sensing_setdragmode", parent)
    b.blocks[id].fields = { DRAG_MODE = { const_str(call.args[1], self.env, "drag mode"), null } }
    return { kind = "block", id = id }
  end
  if name == "play_sound" or name == "play_sound_until_done" then
    local opcode = name == "play_sound" and "sound_play" or "sound_playuntildone"
    local id = b:add(opcode, parent)
    local menu = self:menu_input(call.args[1], ctx, id, "sound_sounds_menu", "SOUND_MENU", "sound1")
    b:set_inputs(id, { SOUND_MENU = menu })
    return { kind = "block", id = id }
  end
  if name == "set_volume" then
    local id = b:add("sound_setvolumeto", parent)
    b:set_inputs(id, { VOLUME = self:value_input(call.args[1], ctx, id, 4) })
    return { kind = "block", id = id }
  end
  if name == "clear_graphic_effects" then
    return { kind = "block", id = b:add("looks_cleargraphiceffects", parent) }
  end
  local spec = METHODS[name]
  if not spec then fail(call, "unknown method '" .. name .. "'") end
  local id = b:add(spec[1], parent)
  local inputs = {}
  for i, key in ipairs(method_args(spec)) do
    local kind = spec[2][key]
    inputs[key] = self:value_input(call.args[i], ctx, id, kind == "value10" and 10 or 4)
  end
  b:set_inputs(id, inputs)
  return { kind = "block", id = id }
end

local function fold_expr(expr, env)
  local k = expr.kind
  if k == "name" or k == "index" or k == "call" or k == "methodcall"
      or k == "table" or k == "function" then
    return nil, false
  end
  if k == "binop" and (expr.op == "and" or expr.op == "or") then
    return nil, false
  end
  local ok, value = pcall(const, expr, env)
  if not ok then return nil, false end
  if value == nil then return "", true end
  -- Booleans stay unfolded: a Scratch boolean is a block, not a text literal.
  if type(value) == "string" then return value, true end
  if type(value) == "number" then
    if value ~= value or value == math.huge or value == -math.huge then
      return nil, false
    end
    return value, true
  end
  return nil, false
end

function Compiler:expr(expr, ctx, parent)
  if not is_node(expr) then fail(expr, "expected expression") end
  local k = expr.kind
  local folded, did_fold = fold_expr(expr, self.env)
  if did_fold then
    if type(folded) == "number" then return ref_prim(folded, 4) end
    return ref_prim(folded, 10)
  end
  if k == "nil" then return ref_prim("", 10) end
  if k == "true" or k == "false" then
    local id = self.builder:add("operator_equals", parent)
    self.builder:set_inputs(id, {
      OPERAND1 = { 1, { 10, "1" } },
      OPERAND2 = { 1, { 10, k == "true" and "1" or "0" } },
    })
    return { kind = "block", id = id }
  end
  if k == "int" or k == "num" then return ref_prim(expr.value, 4) end
  if k == "str" then return ref_prim(expr.value, 10) end
  if k == "paren" then return self:expr(expr.e, ctx, parent) end
  if k == "name" then
    local binding = ctx:lookup(expr.name)
    if binding then
      if binding.kind == "param" then
        local opcode = binding.typ == "boolean" and "argument_reporter_boolean" or "argument_reporter_string_number"
        local id = self.builder:add(opcode, parent, { fields = { VALUE = { binding.name, null } } })
        return { kind = "block", id = id }
      end
      return binding
    end
    local v = self.env[expr.name]
    if v ~= nil then
      if type(v) == "number" then return ref_prim(v, 4) end
      if type(v) == "string" or type(v) == "boolean" then return ref_prim(v, 10) end
      fail(expr, "constant '" .. expr.name .. "' is not a Scratch value")
    end
    if expr.name == "self" then return self:resolve_target(expr, ctx) end
    if expr.name == "stage" then return self:resolve_target(expr, ctx) end
    local t = self:resolve_target(expr, ctx); if t then return t end
    local v2 = find_var(ctx.target, expr.name)
    if v2 then return { kind = "var", name = v2.name, id = v2.id } end
    v2 = find_var(project.stage, expr.name)
    if v2 then return { kind = "var", name = v2.name, id = v2.id } end
    fail(expr, "unknown identifier '" .. expr.name .. "'")
  end
  if k == "index" then
    local var = self:resolve_var(expr, ctx); if var then return var end
    local target = self:resolve_target(expr, ctx); if target then return target end
    local prop = self:read_property(expr, ctx, parent); if prop then return prop end
    if is_node(expr.obj) and expr.obj.kind == "name" and expr.obj.name == "math"
        and expr.key and expr.key.kind == "str" and expr.key.value == "pi" then
      return ref_prim(math.pi, 4)
    end
    local obj = self:expr(expr.obj, ctx, parent)
    if obj.kind == "listobj" or obj.kind == "list" then
      local key = expr.key
      if obj.fields and key.kind == "str" then
        local index = obj.fields[key.value]
        if not index then fail(expr, "unknown table field '" .. key.value .. "'") end
        key = { kind = "int", value = index }
      end
      local id = self.builder:add("data_itemoflist", parent, {
        fields = { LIST = { obj.name, obj.id } },
      })
      self.builder:set_inputs(id, { INDEX = self:value_input(key, ctx, id, 4) })
      return { kind = "block", id = id }
    end
    fail(expr, "unsupported index expression")
  end
  if k == "call" then
    local fn = expr.fn
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "scratch" then
      local name = fn.key.value
      if name == "random" then
        local id = self.builder:add("operator_random", parent)
        self.builder:set_inputs(id, {
          FROM = self:value_input(expr.args[1], ctx, id, 4),
          TO = self:value_input(expr.args[2], ctx, id, 4),
        })
        return { kind = "block", id = id }
      end
      if name == "eq" or name == "lt" or name == "gt" or name == "le" or name == "ge" then
        local opcode = ({ eq = "operator_equals", lt = "operator_lt", gt = "operator_gt" })[name]
        if not opcode then
          local inv = name == "le" and "operator_gt" or "operator_lt"
          local id = self.builder:add(inv, parent)
          self.builder:set_inputs(id, {
            OPERAND1 = self:value_input(expr.args[1], ctx, id, 10),
            OPERAND2 = self:value_input(expr.args[2], ctx, id, 10),
          })
          local notid = self.builder:add("operator_not", parent)
          self.builder:set_inputs(notid, { OPERAND = { 2, id } })
          return { kind = "block", id = notid }
        end
        local id = self.builder:add(opcode, parent)
        self.builder:set_inputs(id, {
          OPERAND1 = self:value_input(expr.args[1], ctx, id, 10),
          OPERAND2 = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      if name == "add" or name == "sub" or name == "mul" or name == "div" then
        local opcode = ({ add = "operator_add", sub = "operator_subtract",
          mul = "operator_multiply", div = "operator_divide" })[name]
        local id = self.builder:add(opcode, parent)
        self.builder:set_inputs(id, {
          NUM1 = self:value_input(expr.args[1], ctx, id, 4),
          NUM2 = self:value_input(expr.args[2], ctx, id, 4),
        })
        return { kind = "block", id = id }
      end
      if name == "list_length" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_lengthoflist", parent, { fields = { LIST = { l.name, l.id } } })
        return { kind = "block", id = id }
      end
      if name == "list_item" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_itemoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { INDEX = self:value_input(expr.args[2], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if name == "list_contains" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_listcontainsitem", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(expr.args[2], ctx, id, 10) })
        return { kind = "block", id = id }
      end
      if name == "contains" then
        local id = self.builder:add("operator_contains", parent)
        self.builder:set_inputs(id, {
          STRING1 = self:value_input(expr.args[1], ctx, id, 10),
          STRING2 = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      if name == "num" then return self:expr(expr.args[1], ctx, parent) end
      if name == "days_since_2000" then
        local id = self.builder:add("sensing_dayssince2000", parent)
        return { kind = "block", id = id }
      end
      if name == "list_index_of" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_itemnumoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(expr.args[2], ctx, id, 10) })
        return { kind = "block", id = id }
      end
      if name == "list_contents" then
        local l = self:list_from(expr.args[1], ctx, parent)
        local id = self.builder:add("data_listcontents", parent, { fields = { LIST = { l.name, l.id } } })
        return { kind = "block", id = id }
      end
      if name == "get" then
        local global = false
        if #expr.args >= 3 and expr.args[3].kind == "str" and expr.args[3].value == "global" then global = true end
        local v = self:var_from_name(expr.args[1], ctx, global)
        return { kind = "var", name = v.name, id = v.id }
      end
      if name == "round" then
        local id = self.builder:add("operator_round", parent)
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if name == "length" then
        local id = self.builder:add("operator_length", parent)
        self.builder:set_inputs(id, { STRING = self:value_input(expr.args[1], ctx, id, 10) })
        return { kind = "block", id = id }
      end
      if name == "letter_of" then
        local id = self.builder:add("operator_letter_of", parent)
        self.builder:set_inputs(id, {
          LETTER = self:value_input(expr.args[1], ctx, id, 4),
          STRING = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      if name == "mathop" then
        local op = const_str(expr.args[1], self.env, "mathop")
        local id = self.builder:add("operator_mathop", parent)
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[2], ctx, id, 4) })
        self.builder.blocks[id].fields = { OPERATOR = { op, null } }
        return { kind = "block", id = id }
      end
      if name == "current" then
        local unit = const_str(expr.args[1], self.env, "current unit")
        local id = self.builder:add("sensing_current", parent)
        self.builder.blocks[id].fields = { CURRENTMENU = { unit, null } }
        return { kind = "block", id = id }
      end
      if name == "key_pressed" then
        local id = self.builder:add("sensing_keypressed", parent)
        local menu = self:menu_input(expr.args[1], ctx, id, "sensing_keyoptions", "KEY_OPTION", "space")
        self.builder:set_inputs(id, { KEY_OPTION = menu })
        return { kind = "block", id = id }
      end
      if name == "mouse_down" then
        return { kind = "block", id = self.builder:add("sensing_mousedown", parent) }
      end
      if name == "mouse_x" then
        return { kind = "block", id = self.builder:add("sensing_mousex", parent) }
      end
      if name == "mouse_y" then
        return { kind = "block", id = self.builder:add("sensing_mousey", parent) }
      end
      if name == "answer" then
        return { kind = "block", id = self.builder:add("sensing_answer", parent) }
      end
      if name == "username" then
        return { kind = "block", id = self.builder:add("sensing_username", parent) }
      end
      if name == "loudness" then
        return { kind = "block", id = self.builder:add("sensing_loudness", parent) }
      end
      if name == "timer" then
        return { kind = "block", id = self.builder:add("sensing_timer", parent) }
      end
      if name == "join" then
        local id = self.builder:add("operator_join", parent)
        self.builder:set_inputs(id, {
          STRING1 = self:value_input(expr.args[1], ctx, id, 10),
          STRING2 = self:value_input(expr.args[2], ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      local mathop_alias = ({
        abs = "abs", floor = "floor", ceil = "ceiling", sqrt = "sqrt",
        sin = "sin", cos = "cos", tan = "tan", asin = "asin", acos = "acos",
        atan = "atan", ln = "ln", log = "log", exp = "e ^", pow10 = "10 ^",
      })[name]
      if mathop_alias then
        if #expr.args ~= 1 then fail(expr, "scratch." .. name .. " expects one argument") end
        local id = self.builder:add("operator_mathop", parent)
        self.builder.blocks[id].fields = { OPERATOR = { mathop_alias, null } }
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      if name == "bool" then return self:expr(expr.args[1], ctx, parent) end
      fail(expr, "unknown scratch function '" .. name .. "'")
    end
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "math" then
      local fname = fn.key and fn.key.value
      local op = ({
        floor = "floor", ceil = "ceiling", abs = "abs", sqrt = "sqrt",
        sin = "sin", cos = "cos", tan = "tan", asin = "asin", acos = "acos",
        atan = "atan", log = "ln", log10 = "log", exp = "e ^",
      })[fname]
      if op then
        if #expr.args ~= 1 then fail(expr, "math." .. tostring(fname) .. " expects one argument") end
        local id = self.builder:add("operator_mathop", parent)
        self.builder.blocks[id].fields = { OPERATOR = { op, null } }
        self.builder:set_inputs(id, { NUM = self:value_input(expr.args[1], ctx, id, 4) })
        return { kind = "block", id = id }
      end
      fail(expr, "unsupported math function '" .. tostring(fname) .. "' (use scratch.mathop)")
    end
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "table" and fn.key.value == "concat" then
      local l = self:list_from(expr.args[1], ctx, parent)
      if #expr.args < 2 then
        fail(expr, "table.concat needs a separator of ' ' (Scratch joins list items with spaces)")
      end
      local sep = const(expr.args[2], self.env)
      if sep ~= " " then fail(expr, "table.concat separator must be a single space") end
      return { kind = "block", id = self.builder:add("data_listcontents", parent, { fields = { LIST = { l.name, l.id } } }) }
    end
    fail(expr, "unsupported call expression")
  end
  if k == "methodcall" then
    local target = self:resolve_target(expr.obj, ctx)
    if not target then fail(expr, "method target must be self/stage") end
    local proc = nil
    for _, p in ipairs(ctx.target.procedures) do if p.key == expr.name then proc = p end end
    if proc then return self:procedure_call(expr, proc, ctx, parent) end
    if expr.name == "get_var" then
      local v = self:var_from_name(expr.args[1], ctx, not target.is_self)
      return { kind = "var", name = v.name, id = v.id }
    end
    return self:method_block(expr, ctx, parent)
  end
  if k == "binop" then
    local op = expr.op
    if op == "//" then
      local id = self.builder:add("operator_mathop", parent)
      self.builder.blocks[id].fields = { OPERATOR = { "floor", null } }
      local division = { kind = "binop", op = "/", a = expr.a, b = expr.b, line = expr.line }
      self.builder:set_inputs(id, { NUM = self:value_input(division, ctx, id, 4) })
      return { kind = "block", id = id }
    end
    local map = { ["+"] = "operator_add", ["-"] = "operator_subtract",
      ["*"] = "operator_multiply", ["/"] = "operator_divide",
      ["%"] = "operator_mod" }
    if map[op] then
      local id = self.builder:add(map[op], parent)
      self.builder:set_inputs(id, {
        NUM1 = self:value_input(expr.a, ctx, id, 4),
        NUM2 = self:value_input(expr.b, ctx, id, 4),
      })
      return { kind = "block", id = id }
    end
    if op == ".." then
      local id = self.builder:add("operator_join", parent)
      self.builder:set_inputs(id, {
        STRING1 = self:value_input(expr.a, ctx, id, 10),
        STRING2 = self:value_input(expr.b, ctx, id, 10),
      })
      return { kind = "block", id = id }
    end
    if op == "or" then
      -- `(item of list or "")`: a Scratch list already yields "" past the end, so
      -- the decompiler's fallback is redundant and compiles to the value alone.
      local fallback = fold_expr(expr.b, self.env)
      local value = self:expr(expr.a, ctx, parent)
      if fallback == "" and value and (value.kind == "block" or value.kind == "var") then
        return value
      end
    end
    if op == "and" or op == "or" then
      local id = self.builder:add(op == "and" and "operator_and" or "operator_or", parent)
      self.builder:set_inputs(id, {
        OPERAND1 = self:bool_input(expr.a, ctx, id),
        OPERAND2 = self:bool_input(expr.b, ctx, id),
      })
      return { kind = "block", id = id }
    end
    if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
      local opcode = ({ ["=="] = "operator_equals", ["<"] = "operator_lt", [">"] = "operator_gt" })[op]
      if opcode then
        local id = self.builder:add(opcode, parent)
        self.builder:set_inputs(id, {
          OPERAND1 = self:value_input(expr.a, ctx, id, 10),
          OPERAND2 = self:value_input(expr.b, ctx, id, 10),
        })
        return { kind = "block", id = id }
      end
      local inv = (op == "~=" and "operator_equals") or (op == "<=" and "operator_gt") or "operator_lt"
      local id = self.builder:add(inv, parent)
      self.builder:set_inputs(id, {
        OPERAND1 = self:value_input(expr.a, ctx, id, 10),
        OPERAND2 = self:value_input(expr.b, ctx, id, 10),
      })
      local notid = self.builder:add("operator_not", parent)
      self.builder:set_inputs(notid, { OPERAND = { 2, id } })
      return { kind = "block", id = notid }
    end
    fail(expr, "unsupported operator '" .. tostring(op) .. "'")
  end
  if k == "unop" then
    if expr.op == "-" then
      local id = self.builder:add("operator_subtract", parent)
      self.builder:set_inputs(id, {
        NUM1 = { 1, { 4, "0" } }, NUM2 = self:value_input(expr.a, ctx, id, 4),
      })
      return { kind = "block", id = id }
    end
    if expr.op == "not" then
      local id = self.builder:add("operator_not", parent)
      self.builder:set_inputs(id, { OPERAND = self:bool_input(expr.a, ctx, id) })
      return { kind = "block", id = id }
    end
    if expr.op == "#" then
      local l = self:expr(expr.a, ctx, parent)
      if l.kind == "listobj" or l.kind == "list" then
        local id = self.builder:add("data_lengthoflist", parent, { fields = { LIST = { l.name, l.id } } })
        return { kind = "block", id = id }
      end
      local id = self.builder:add("operator_length", parent)
      self.builder:set_inputs(id, { STRING = ref_input(l, 10) })
      return { kind = "block", id = id }
    end
    fail(expr, "unsupported unary operator '" .. tostring(expr.op) .. "'")
  end
  fail(expr, "unsupported expression '" .. tostring(k) .. "'")
end

M.fold_expr = fold_expr
return M
end
