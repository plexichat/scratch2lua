-- Opcode/field/property/menu tables and literal/field/input helpers for the
-- Scratch block parser.

local util = require("s2l_util")
local clean_number = util.clean_number
local ast = require("s2l_ast")
local lit = ast.lit
local hex = ast.hex
local bin = ast.bin

local M = {}

-- -- parser -----------------------------------------------------------------

local MENU_FIELDS = {
  motion_goto_menu = 'TO',
  motion_glideto_menu = 'TO',
  motion_pointtowards_menu = 'TOWARDS',
  looks_costume = 'COSTUME',
  looks_backdrop = 'BACKDROP',
  looks_backdrops = 'BACKDROP',
  sound_sounds_menu = 'SOUND_MENU',
  sound_effects_menu = 'EFFECT',
  sound_beats_menu = 'BEATS',
  sensing_touchingobjectmenu = 'TOUCHINGOBJECTMENU',
  event_touchingobjectmenu = 'TOUCHINGOBJECTMENU',
  sensing_distancetomenu = 'DISTANCETOMENU',
  sensing_keyoptions = 'KEY_OPTION',
  sensing_of_object_menu = 'OBJECT',
  control_create_clone_of_menu = 'CLONE_OPTION',
  event_broadcast_menu = 'BROADCAST_OPTION',
  pen_menu_colorParam = 'colorParam',
}

local PRIMITIVE_SHADOWS = {
  math_number = { 'NUM', 'number' },
  math_positive_number = { 'NUM', 'number' },
  math_whole_number = { 'NUM', 'number' },
  math_integer = { 'NUM', 'number' },
  math_angle = { 'NUM', 'number' },
  text = { 'TEXT', 'string' },
  colour_picker = { 'COLOUR', 'color' },
}

local BOOLEAN_OPCODES = {
  operator_and = true, operator_or = true, operator_not = true,
  operator_lt = true, operator_gt = true, operator_equals = true,
  operator_contains = true, data_listcontainsitem = true,
  sensing_touchingobject = true, sensing_touchingcolor = true,
  sensing_coloristouchingcolor = true, sensing_keypressed = true,
  sensing_mousedown = true, sensing_loud = true, argument_reporter_boolean = true,
}

local NOOP_OPCODES = {
  motion_scroll_right = true, motion_scroll_up = true, motion_align_scene = true,
  motion_xscroll = true, motion_yscroll = true, looks_hideallsprites = true,
  looks_changestretchby = true, looks_setstretchto = true,
  sensing_userid = true,
}

local UNMAPPED_OPCODES = {}

local PROPERTY_READERS = {
  motion_xposition = 'x', motion_yposition = 'y', motion_direction = 'direction',
  looks_size = 'size', sound_volume = 'volume',
}

local PROPERTY_WRITERS = {
  motion_setx = { 'x', 'X' }, motion_sety = { 'y', 'Y' },
  motion_pointindirection = { 'direction', 'DIRECTION' },
  looks_setsizeto = { 'size', 'SIZE' }, looks_setsize = { 'size', 'SIZE' },
}

local STMT_MAP = {
  motion_movesteps = { 'method', 'move', { { 'input', 'STEPS' } } },
  motion_turnright = { 'method', 'turn_right', { { 'input', 'DEGREES' } } },
  motion_turnleft = { 'method', 'turn_left', { { 'input', 'DEGREES' } } },
  motion_goto = { 'method', 'goto', { { 'input', 'TO' } } },
  motion_gotoxy = { 'method', 'goto_xy', { { 'input', 'X' }, { 'input', 'Y' } } },
  motion_glideto = { 'method', 'glide_to', { { 'input', 'SECS' }, { 'input', 'TO' } } },
  motion_glidesecstoxy = { 'method', 'glide_to_xy', { { 'input', 'SECS' }, { 'input', 'X' }, { 'input', 'Y' } } },
  motion_pointtowards = { 'method', 'point_towards', { { 'input', 'TOWARDS' } } },
  motion_changexby = { 'method', 'change_x', { { 'input', 'DX' } } },
  motion_changeyby = { 'method', 'change_y', { { 'input', 'DY' } } },
  motion_ifonedgebounce = { 'method', 'bounce_on_edge', {} },
  motion_setrotationstyle = { 'method', 'set_rotation_style', { { 'field', 'STYLE', lower = true } } },
  looks_say = { 'method', 'say', { { 'input', 'MESSAGE' } } },
  looks_sayforsecs = { 'method', 'say_for', { { 'input', 'MESSAGE' }, { 'input', 'SECS' } } },
  looks_think = { 'method', 'think', { { 'input', 'MESSAGE' } } },
  looks_thinkforsecs = { 'method', 'think_for', { { 'input', 'MESSAGE' }, { 'input', 'SECS' } } },
  looks_nextcostume = { 'method', 'next_costume', {} },
  looks_switchcostumeto = { 'method', 'switch_costume', { { 'input', 'COSTUME' } } },
  looks_switchbackdropto = { 'method', 'switch_backdrop', { { 'input', 'BACKDROP' } } },
  looks_switchbackdroptoandwait = { 'method', 'switch_backdrop_and_wait', { { 'input', 'BACKDROP' } } },
  looks_nextbackdrop = { 'method', 'next_backdrop', {} },
  looks_changesizeby = { 'method', 'change_size', { { 'input', 'CHANGE' } } },
  looks_changesize = { 'method', 'change_size', { { 'input', 'CHANGE' } } },
  looks_changeeffectby = { 'method', 'change_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'CHANGE' } } },
  looks_seteffectto = { 'method', 'set_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'VALUE' } } },
  looks_cleargraphiceffects = { 'method', 'clear_graphic_effects', {} },
  looks_gotofrontback = { 'method', 'go_to_front_back', { { 'field', 'FRONT_BACK', lower = true } } },
  sound_play = { 'method', 'play_sound', { { 'input', 'SOUND_MENU' } } },
  sound_playuntildone = { 'method', 'play_sound_until_done', { { 'input', 'SOUND_MENU' } } },
  sound_stopallsounds = { 'method', 'stop_all_sounds', {} },
  sound_setvolumeto = { 'method', 'set_volume', { { 'input', 'VOLUME' } } },
  sound_changevolumeby = { 'method', 'change_volume', { { 'input', 'VOLUME' } } },
  sound_seteffectto = { 'method', 'set_sound_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'VALUE' } } },
  sound_changeeffectby = { 'method', 'change_sound_effect', { { 'field', 'EFFECT', lower = true }, { 'input', 'VALUE' } } },
  sound_cleareffects = { 'method', 'clear_sound_effects', {} },
  event_broadcast = { 'call', 'broadcast', { { 'input', 'BROADCAST_INPUT' } } },
  event_broadcastandwait = { 'call', 'broadcast_and_wait', { { 'input', 'BROADCAST_INPUT' } } },
  control_wait = { 'call', 'wait', { { 'input', 'DURATION' } } },
  control_create_clone_of = { 'method', 'create_clone', { { 'input', 'CLONE_OPTION' } } },
  control_delete_this_clone = { 'method', 'delete_clone', {} },
  sensing_touchingobject = { 'method', 'touching', { { 'input', 'TOUCHINGOBJECTMENU' } } },
  sensing_touchingcolor = { 'method', 'touching_color', { { 'input', 'COLOR' } } },
  sensing_coloristouchingcolor = { 'method', 'color_touching_color', { { 'input', 'COLOR' }, { 'input', 'COLOR2' } } },
  sensing_distanceto = { 'method', 'distance_to', { { 'input', 'DISTANCETOMENU' } } },
  sensing_askandwait = { 'method', 'ask_and_wait', { { 'input', 'QUESTION' } } },
  sensing_setdragmode = { 'method', 'set_drag_mode', { { 'field', 'DRAG_MODE', lower = true } } },
  sensing_resettimer = { 'call', 'reset_timer', {} },
  pen_clear = { 'method', 'pen_clear', {} },
  pen_stamp = { 'method', 'stamp', {} },
  pen_penDown = { 'method', 'pen_down', {} },
  pen_penUp = { 'method', 'pen_up', {} },
  pen_setPenColorToColor = { 'method', 'set_pen_color', { { 'input', 'COLOR' } } },
  pen_changePenColorParamBy = { 'method', 'change_pen_color_param', { { 'field', 'COLOR_PARAM', lower = true }, { 'input', 'VALUE' } } },
  pen_setPenColorParamTo = { 'method', 'set_pen_color_param', { { 'field', 'COLOR_PARAM', lower = true }, { 'input', 'VALUE' } } },
  pen_changePenSizeBy = { 'method', 'change_pen_size', { { 'input', 'SIZE' } } },
  pen_setPenSizeTo = { 'method', 'set_pen_size', { { 'input', 'SIZE' } } },
  pen_setPenShadeToNumber = { 'method', 'set_pen_shade', { { 'input', 'SHADE' } } },
  pen_changePenShadeBy = { 'method', 'change_pen_shade', { { 'input', 'SHADE' } } },
  pen_setPenHueToNumber = { 'method', 'set_pen_hue', { { 'input', 'HUE' } } },
  pen_changePenHueBy = { 'method', 'change_pen_hue', { { 'input', 'HUE' } } },
}

local EXPR_MAP = {
  sensing_answer = { 'call', 'answer', {} },
  sensing_keypressed = { 'call', 'key_pressed', { { 'input', 'KEY_OPTION' } } },
  sensing_mousedown = { 'call', 'mouse_down', {} },
  sensing_mousex = { 'call', 'mouse_x', {} },
  sensing_mousey = { 'call', 'mouse_y', {} },
  sensing_loudness = { 'call', 'loudness', {} },
  sensing_timer = { 'call', 'timer', {} },
  sensing_of = { 'method', 'of', { { 'field', 'PROPERTY' }, { 'input', 'OBJECT' } } },
  sensing_current = { 'call', 'current', { { 'field', 'CURRENTMENU' } } },
  sensing_dayssince2000 = { 'call', 'days_since_2000', {} },
  sensing_username = { 'call', 'username', {} },
  sensing_touchingobject = { 'method', 'touching', { { 'input', 'TOUCHINGOBJECTMENU' } } },
  sensing_touchingcolor = { 'method', 'touching_color', { { 'input', 'COLOR' } } },
  sensing_coloristouchingcolor = { 'method', 'color_touching_color', { { 'input', 'COLOR' }, { 'input', 'COLOR2' } } },
  sensing_distanceto = { 'method', 'distance_to', { { 'input', 'DISTANCETOMENU' } } },
  operator_random = { 'call', 'random', { { 'input', 'FROM' }, { 'input', 'TO' } } },
  operator_letter_of = { 'call', 'letter_of', { { 'input', 'LETTER' }, { 'input', 'STRING' } } },
  operator_length = { 'call', 'length', { { 'input', 'STRING' } } },
  operator_contains = { 'call', 'contains', { { 'input', 'STRING1' }, { 'input', 'STRING2' } } },
  operator_round = { 'call', 'round', { { 'input', 'NUM' } } },
  operator_mathop = { 'call', 'mathop', { { 'field', 'OPERATOR' }, { 'input', 'NUM' } } },
}

local HAT_MAP = {
  event_whenflagclicked = { 'when_green_flag', {} },
  event_whenkeypressed = { 'when_key_pressed', { { 'field', 'KEY_OPTION' } } },
  event_whenthisspriteclicked = { 'when_this_sprite_clicked', {} },
  event_whenstageclicked = { 'when_stage_clicked', {} },
  event_whenbroadcastreceived = { 'when_broadcast', { { 'broadcast' } } },
  event_whenbackdropswitchesto = { 'when_backdrop_switches_to', { { 'field', 'BACKDROP' } } },
  event_whengreaterthan = { 'when_greater_than', { { 'field', 'WHENGREATERTHANMENU', lower = true }, { 'input', 'VALUE' } } },
  event_whentouchingobject = { 'when_touching', { { 'field', 'TOUCHINGOBJECTMENU' } } },
  control_start_as_clone = { 'when_cloned', {} },
}

local function json_list(value)
  if type(value) == 'table' then return value end
  if type(value) == 'string' and value ~= '' then
    local ok, decoded = pcall(s2l.json_decode, value)
    if ok and type(decoded) == 'table' then return decoded end
  end
  return {}
end

local function numeric_literal(value)
  if type(value) == 'boolean' then return lit(value) end
  if type(value) == 'number' then return lit(clean_number(value)) end
  if type(value) == 'string' then
    local text = string.match(value, '^%s*(.-)%s*$') or ''
    if text == '' then return lit(0) end
    if string.match(text, '^[%+%-]?%d+$') then return lit(tonumber(text)) end
    local number = tonumber(text)
    if number then return lit(clean_number(number)) end
    return lit(value)
  end
  return lit(tostring(value))
end

local function color_literal(value)
  if type(value) == 'string' then
    local text = string.match(value, '^%s*(.-)%s*$') or ''
    local digits = string.match(text, '^#(%x%x%x%x%x%x)$')
    if digits then return hex(tonumber(digits, 16)) end
    digits = string.match(text, '^#(%x%x%x)$')
    if digits then
      local expanded = string.gsub(digits, '(.)', '%1%1')
      return hex(tonumber(expanded, 16))
    end
    digits = string.match(text, '^0x(%x%x%x%x%x%x)$')
    if digits then return hex(tonumber(digits, 16)) end
  end
  return lit(value)
end

local function literal_index(expr)
  if type(expr) ~= 'table' or expr.k ~= 'lit' then return nil end
  local value = expr.value
  if type(value) == 'boolean' then return nil end
  if type(value) == 'number' then
    if value == math.floor(value) then return math.floor(value) end
    return nil
  end
  if type(value) == 'string' then
    local text = string.lower(string.match(value, '^%s*(.-)%s*$') or '')
    if text == 'last' or text == 'all' or text == 'random' then return text end
    if string.match(text, '^[%+%-]?%d+$') then return tonumber(text) end
  end
  return nil
end

local function field_pair(block, name)
  local field = (block.fields or {})[name]
  if type(field) == 'table' then return field[1], field[2] end
  return nil, nil
end

local function field(block, name, default)
  local value = field_pair(block, name)
  if value == nil or value == '' then
    if default ~= nil and default ~= '' then return default end
    return ''
  end
  return value
end

local function input_block_id(raw)
  if type(raw) ~= 'table' then return nil end
  if raw[1] == 2 or raw[1] == 1 then
    if type(raw[2]) == 'string' then return raw[2] end
  elseif raw[1] == 3 then
    if type(raw[2]) == 'string' then return raw[2] end
    if type(raw[3]) == 'string' then return raw[3] end
  end
  return nil
end

local function negate(expr)
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'number' then
    return lit(-expr.value)
  end
  return bin('-', lit(0), expr)
end

local function numeric_operand(expr)
  if type(expr) == 'table' and expr.k == 'lit' and type(expr.value) == 'string' and
      string.match(expr.value, '^%s*$') then
    return lit(0)
  end
  return expr
end

local function input_is_empty(raw)
  if type(raw) ~= 'table' or #raw == 0 then return true end
  local kind = raw[1]
  if kind == 1 then
    local value = raw[2]
    if type(value) == 'string' then return value == '' end
    return value == nil
  end
  if kind == 2 or kind == 3 then
    for i = 2, #raw do
      local value = raw[i]
      if type(value) == 'string' then
        if value ~= '' then return false end
      elseif type(value) == 'table' then
        if #value > 0 then return false end
      elseif value ~= nil then
        return false
      end
    end
    return true
  end
  return true
end

M.MENU_FIELDS = MENU_FIELDS
M.PRIMITIVE_SHADOWS = PRIMITIVE_SHADOWS
M.BOOLEAN_OPCODES = BOOLEAN_OPCODES
M.NOOP_OPCODES = NOOP_OPCODES
M.UNMAPPED_OPCODES = UNMAPPED_OPCODES
M.PROPERTY_READERS = PROPERTY_READERS
M.PROPERTY_WRITERS = PROPERTY_WRITERS
M.STMT_MAP = STMT_MAP
M.EXPR_MAP = EXPR_MAP
M.HAT_MAP = HAT_MAP
M.json_list = json_list
M.numeric_literal = numeric_literal
M.color_literal = color_literal
M.literal_index = literal_index
M.field_pair = field_pair
M.field = field
M.input_block_id = input_block_id
M.negate = negate
M.numeric_operand = numeric_operand
M.input_is_empty = input_is_empty

return M
