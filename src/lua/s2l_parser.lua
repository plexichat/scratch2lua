-- Scratch project/block parsing, procedure discovery, and input/expression/
-- statement parsing.

local S = require("s2l_state")
local emit_util = S.emit_util
local util = require("s2l_util")
local as_bool = util.as_bool
local as_number = util.as_number
local as_string = util.as_string
local clean_number = util.clean_number
local ordered_keys = util.ordered_keys
local sanitize_identifier = util.sanitize_identifier
local unique_identifier = util.unique_identifier
local ast = require("s2l_ast")
local lit = ast.lit
local var = ast.var
local list = ast.list
local prop = ast.prop
local len = ast.len
local bin = ast.bin
local un = ast.un
local call = ast.call
local method = ast.method
local bool = ast.bool
local param = ast.param
local unsupported = ast.unsupported
local stmt_call = ast.stmt_call
local stmt_method = ast.stmt_method
local stmt_tcall = ast.stmt_tcall
local stmt_setvar = ast.stmt_setvar
local stmt_changevar = ast.stmt_changevar
local stmt_assign = ast.stmt_assign
local stmt_if = ast.stmt_if
local stmt_repeat = ast.stmt_repeat
local stmt_forever = ast.stmt_forever
local stmt_repeat_until = ast.stmt_repeat_until
local stmt_while = ast.stmt_while
local stmt_wait_until = ast.stmt_wait_until
local stmt_foreach = ast.stmt_foreach
local stmt_callproc = ast.stmt_callproc
local stmt_unsupported = ast.stmt_unsupported
local types = require("s2l_types")
local static_type = types.static_type
local tables = require("s2l_parser_tables")
local MENU_FIELDS = tables.MENU_FIELDS
local PRIMITIVE_SHADOWS = tables.PRIMITIVE_SHADOWS
local BOOLEAN_OPCODES = tables.BOOLEAN_OPCODES
local NOOP_OPCODES = tables.NOOP_OPCODES
local UNMAPPED_OPCODES = tables.UNMAPPED_OPCODES
local PROPERTY_READERS = tables.PROPERTY_READERS
local PROPERTY_WRITERS = tables.PROPERTY_WRITERS
local STMT_MAP = tables.STMT_MAP
local EXPR_MAP = tables.EXPR_MAP
local HAT_MAP = tables.HAT_MAP
local json_list = tables.json_list
local numeric_literal = tables.numeric_literal
local color_literal = tables.color_literal
local literal_index = tables.literal_index
local field_pair = tables.field_pair
local field = tables.field
local input_block_id = tables.input_block_id
local negate = tables.negate
local numeric_operand = tables.numeric_operand
local input_is_empty = tables.input_is_empty

local M = {}

-- Names emitted scripts rely on as functions, receivers, or Lua library
-- tables.  A custom block parameter must not shadow them, so parameter Lua
-- names avoid this fixed set (in addition to scalars and parameters in scope).
local RESERVED_PARAM_NAMES = {
  self = true, stage = true, runtime = true, helpers = true,
  math = true, string = true, table = true, os = true, io = true,
  tonumber = true, tostring = true, ipairs = true, pairs = true,
  next = true, select = true, type = true, error = true,
  to_number = true, to_string = true, num = true, bool = true, truthy = true,
  join = true, eq = true, neq = true, lt = true, gt = true, le = true, ge = true,
  letter_of = true, length = true, contains = true,
  list_index_of = true, list_item = true, list_contains = true, list_contents = true,
  list_add = true, list_delete = true, list_insert = true, list_remove = true,
  list_set = true, list_delete_all = true, list_length = true, list_replace = true,
  sin = true, cos = true, tan = true, asin = true, acos = true, atan = true,
  round = true, num_wrap = true, mod = true,
}

-- Target fields and runtime methods are resolved on `self` before custom
-- procedures, so a procedure key with one of these names would be shadowed by
-- (or shadow) a built-in method.  Reserve them when naming procedure keys.
local RESERVED_PROCEDURE_KEYS = {
  vars = true, vars_raw = true, lists = true, n = true, s = true, name = true,
  stage = true, x = true, y = true, direction = true, size = true,
  visible = true, volume = true, costume_number = true, costume_name = true,
  backdrop_number = true, backdrop_name = true,
  move = true, turn_right = true, turn_left = true, goto_ = true, goto_xy = true,
  glide_to = true, glide_to_xy = true, point_in_direction = true,
  point_towards = true, change_x = true, set_x = true, change_y = true,
  set_y = true, bounce_on_edge = true, set_rotation_style = true, say = true,
  say_for = true, think = true, think_for = true, show = true, hide = true,
  switch_costume_to = true, next_costume = true, switch_backdrop_to = true,
  switch_backdrop_to_and_wait = true, next_backdrop = true, change_size = true,
  set_size = true, change_effect = true, set_effect = true,
  clear_graphic_effects = true, go_to_front_back = true,
  go_forward_backward = true, play_sound = true, play_sound_until_done = true,
  stop_all_sounds = true, set_volume = true, change_volume = true,
  set_sound_effect = true, change_sound_effect = true, clear_sound_effects = true,
  touching = true, touching_color = true, color_touching_color = true,
  distance_to = true, ask_and_wait = true, set_drag_mode = true, of = true,
  create_clone_of = true, create_clone = true, delete_this_clone = true,
  delete_clone = true, pen_clear = true, stamp = true, pen_down = true,
  pen_up = true, set_pen_color = true, change_pen_color_param = true,
  set_pen_color_param = true, change_pen_size = true, set_pen_size = true,
  set_pen_shade = true, change_pen_shade = true, set_pen_hue = true,
  change_pen_hue = true, set_var = true, get_var = true, proc = true,
  wait = true, yield = true, broadcast = true, broadcast_and_wait = true,
  stop_all = true, stop_this_script = true, stop_other_scripts = true,
  reset_timer = true, timer = true, mouse_x = true, mouse_y = true,
  mouse_down = true, key_pressed = true, answer = true, username = true,
  days_since_2000 = true, current = true, loudness = true, random = true,
  switch_costume = true, switch_backdrop = true, switch_backdrop_and_wait = true,
  warp_tick = true, ["goto"] = true,
}

local Parser = {}
Parser.__index = Parser

local function new_parser(raw, target, stage, register_broadcast)
  local self = setmetatable({}, Parser)
  self.raw = raw
  self.target = target
  self.name = target.name
  self.blocks = raw.blocks or {}
  if type(self.blocks) ~= 'table' then self.blocks = {} end
  self.stage = stage
  self.register_broadcast = register_broadcast
  self.local_vars_by_id = {}
  self.local_vars_by_name = {}
  for _, variable in ipairs(target.variables or {}) do
    self.local_vars_by_id[variable.id] = variable
    if self.local_vars_by_name[variable.name] == nil then
      self.local_vars_by_name[variable.name] = variable
    end
  end
  self.local_lists_by_id = {}
  self.local_lists_by_name = {}
  for _, item in ipairs(target.lists or {}) do
    self.local_lists_by_id[item.id] = item
    if self.local_lists_by_name[item.name] == nil then
      self.local_lists_by_name[item.name] = item
    end
  end
  self.scripts = {}
  self.procedures = {}
  self.block_nodes = {}
  self.workspace_comments = {}
  self.proc_by_proccode = {}
  self.proc_by_def_id = {}
  self.used_proc_keys = {}
  for name in pairs(RESERVED_PROCEDURE_KEYS) do self.used_proc_keys[name] = true end
  self.param_map = {}
  self.param_types = {}
  self.param_refs = {}
  self.expr_depth = 0
  self.stack_depth = 0
  self.active_blocks = {}
  return self
end

function Parser:top_level_blocks()
  local result = {}
  local order = S.ORDER[self.blocks]
  if order then
    for _, id in ipairs(order) do
      local block = self.blocks[id]
      if type(block) == 'table' and (block.topLevel or (block.parent == nil and not block.shadow)) then
        result[#result + 1] = { id = id, block = block }
      end
    end
    return result
  end
  for id, block in pairs(self.blocks) do
    if type(block) == 'table' and (block.topLevel or (block.parent == nil and not block.shadow)) then
      result[#result + 1] = { id = id, block = block }
    end
  end
  table.sort(result, function(a, b)
    local ay = as_number(a.block.y, 0)
    local by = as_number(b.block.y, 0)
    if ay ~= by then return ay < by end
    local ax = as_number(a.block.x, 0)
    local bx = as_number(b.block.x, 0)
    if ax ~= bx then return ax < bx end
    return a.id < b.id
  end)
  return result
end

function Parser:prototype_block(block_id, block)
  local raw = (block.inputs or {}).custom_block
  local prototype_id = input_block_id(raw)
  if prototype_id and self.blocks[prototype_id] then
    local candidate = self.blocks[prototype_id]
    if type(candidate) == 'table' then return candidate end
  end
  for _, other in pairs(self.blocks) do
    if type(other) == 'table' and other.opcode == 'procedures_prototype' and
        other.parent == block_id then
      return other
    end
  end
  return nil
end

function Parser:prototype_arg_name(prototype, ident)
  local raw = (prototype.inputs or {})[ident]
  local block_id = input_block_id(raw)
  if not block_id then return '' end
  local block = self.blocks[block_id]
  if type(block) ~= 'table' then return '' end
  return as_string(field_pair(block, 'VALUE'), '')
end

function Parser:parse_params(mutation, prototype)
  local ids = json_list(mutation.argumentids)
  local names = json_list(mutation.argumentnames)
  local defaults = json_list(mutation.argumentdefaults)
  local types = json_list(mutation.argumenttypes)
  local inferred_types = {}
  do
    local proccode = tostring(mutation.proccode or '')
    local index = 1
    while true do
      local start_position = string.find(proccode, '%', index, true)
      if start_position == nil then break end
      local kind = string.sub(proccode, start_position + 1, start_position + 1)
      if kind == 'n' then
        inferred_types[#inferred_types + 1] = 'number'
      elseif kind == 's' then
        inferred_types[#inferred_types + 1] = 'string'
      elseif kind == 'b' then
        inferred_types[#inferred_types + 1] = 'boolean'
      end
      index = start_position + 1
    end
  end
  if #ids == 0 and mutation.argumentids == nil and mutation.argumentnames == nil then
    ids = {}
    for _, ident in ipairs(ordered_keys(prototype.inputs or {})) do
      ids[#ids + 1] = tostring(ident)
    end
  end
  if #names == 0 then
    for _, ident in ipairs(ids) do
      names[#names + 1] = self:prototype_arg_name(prototype, ident)
    end
  end
  while #names < #ids do names[#names + 1] = 'arg' .. (#names + 1) end
  while #defaults < #ids do defaults[#defaults + 1] = '' end
  while #types < #ids do types[#types + 1] = inferred_types[#types + 1] or 'number' end
  local used = {}
  for name in pairs(RESERVED_PARAM_NAMES) do used[name] = true end
  local params = {}
  for index, ident in ipairs(ids) do
    local name = names[index] or ('arg' .. index)
    local raw_type = string.lower(tostring(types[index] or 'number'))
    local ptype = (raw_type == 'boolean' or raw_type == 'string') and raw_type or 'number'
    local default = defaults[index]
    if type(default) == 'boolean' then
      default = default and 'true' or 'false'
    elseif default == nil then
      default = ''
    else
      default = tostring(default)
    end
    local lua_name = unique_identifier(sanitize_identifier(name, 'arg' .. index), used)
    params[#params + 1] = {
      name = tostring(name), type = ptype, default = default,
      lua_name = lua_name, id = tostring(ident),
    }
  end
  return params
end

-- A procedure key is the proccode reduced to a Lua identifier.  Proccodes
-- made only of punctuation (the common `// %s` comment block, `----`
-- separators) have no identifier characters; name them from their role or
-- first parameter instead of falling back to `proc`.
local function procedure_key_base(proccode, params)
  local base = sanitize_identifier(proccode, '')
  if base ~= '' then return base end
  local stripped = string.gsub(proccode, '%%[snb]', '')
  if string.match(stripped, '^%s*//') then return 'comment' end
  if string.match(stripped, '^%s*[%-=*_]+%s*$') then return 'separator' end
  local first = params and params[1] and params[1].name
  if first then
    local from_param = sanitize_identifier(first, '')
    if from_param ~= '' then return from_param end
  end
  return 'proc'
end

function Parser:discover_procedures(top)
  for _, entry in ipairs(top) do
    local block = entry.block
    if block.opcode == 'procedures_definition' then
      local prototype = self:prototype_block(entry.id, block)
      if prototype then
        local mutation = prototype.mutation or {}
        local proccode = tostring(mutation.proccode or '')
        local params = self:parse_params(mutation, prototype)
        local key = unique_identifier(procedure_key_base(proccode, params), self.used_proc_keys)
        local procedure = {
          key = key, proccode = proccode, params = params,
          warp = as_bool(mutation.warp, false), body = {},
        }
        self.procedures[#self.procedures + 1] = procedure
        self.proc_by_def_id[entry.id] = procedure
        if self.proc_by_proccode[proccode] == nil then
          self.proc_by_proccode[proccode] = procedure
        end
      end
    end
  end
end

function Parser:parse_stack(first_id)
  local result = {}
  local seen = {}
  self.stack_depth = (self.stack_depth or 0) + 1
  if self.stack_depth > 200 then
    self.stack_depth = self.stack_depth - 1
    return result
  end
  local block_id = type(first_id) == 'string' and first_id or nil
  while block_id do
    if seen[block_id] then break end
    seen[block_id] = true
    if self.active_blocks[block_id] then
      break
    end
    self.active_blocks[block_id] = true
    local block = self.blocks[block_id]
    if type(block) ~= 'table' then break end
    local statement = self:parse_stmt(block, block_id)
    if type(statement) == 'table' then
      statement.block_id = block_id
      self.block_nodes[block_id] = statement
    end
    if type(statement) == 'table' and statement.k == 'list' then
      for _, item in ipairs(statement.items) do result[#result + 1] = item end
    elseif statement ~= nil then
      result[#result + 1] = statement
    end
    self.active_blocks[block_id] = nil
    block_id = type(block.next) == 'string' and block.next or nil
  end
  self.stack_depth = self.stack_depth - 1
  return result
end

function Parser:parse_substack(block, name)
  local raw = (block.inputs or {})[name]
  local block_id = input_block_id(raw)
  if not block_id then return {} end
  return self:parse_stack(block_id)
end

function Parser:parse()
  local top = self:top_level_blocks()
  self:discover_procedures(top)
  for _, entry in ipairs(top) do
    local block = entry.block
    local opcode = block.opcode
    if opcode == 'procedures_definition' then
      local procedure = self.proc_by_def_id[entry.id]
      if procedure then
        procedure.block_id = entry.id
        self.block_nodes[entry.id] = procedure
        self.param_map = {}
        self.param_types = {}
        self.param_refs = {}
        for _, item in ipairs(procedure.params) do
          self.param_map[item.name] = item.lua_name
          self.param_types[item.name] = item.type
          self.param_refs[item.name] = item
        end
        procedure.body = self:parse_stack(block.next)
        self.param_map = {}
        self.param_types = {}
        self.param_refs = {}
      end
    elseif not block.shadow then
      local hat = HAT_MAP[opcode]
      if hat then
        self.param_map = {}
        self.param_refs = {}
        local args = self:expand_args(hat[2], block)
        local body = self:parse_stack(block.next)
        local script = { hat = hat[1], args = args, body = body, block_id = entry.id }
        self.block_nodes[entry.id] = script
        self.scripts[#self.scripts + 1] = script
      end
    end
  end
  self:attach_comments()
end

function Parser:parse_comments()
  local raw = self.raw and self.raw.comments
  local result = {}
  if type(raw) ~= 'table' then return result end
  local function normalize(value)
    if type(value) ~= 'number' or value ~= value or value == math.huge or value == -math.huge then
      return 0
    end
    return value
  end
  local function add(id, entry)
    if type(entry) ~= 'table' then return end
    local text = entry.text
    if type(text) ~= 'string' then text = '' end
    local block_id = type(entry.blockId) == 'string' and entry.blockId or nil
    result[#result + 1] = {
      id = tostring(id),
      block_id = block_id,
      text = text,
      x = normalize(entry.x),
      y = normalize(entry.y),
    }
  end
  if #raw > 0 then
    for index, entry in ipairs(raw) do
      add(type(entry) == 'table' and entry.id or index, entry)
    end
  else
    for id, entry in pairs(raw) do add(id, entry) end
  end
  table.sort(result, function(a, b)
    if a.y ~= b.y then return a.y < b.y end
    if a.x ~= b.x then return a.x < b.x end
    return a.id < b.id
  end)
  return result
end

function Parser:attach_comments()
  local comments = self:parse_comments()
  if #comments == 0 then
    self.workspace_comments = {}
    return
  end
  local workspace = {}
  local function attach(node, comment)
    if type(node) ~= 'table' then return end
    node.comments = node.comments or {}
    node.comments[#node.comments + 1] = comment
  end
  for _, comment in ipairs(comments) do
    local node = nil
    if comment.block_id ~= nil then
      local id = comment.block_id
      local seen = {}
      while type(id) == 'string' and not seen[id] do
        seen[id] = true
        node = self.block_nodes[id]
        if node ~= nil then break end
        local block = self.blocks[id]
        if type(block) ~= 'table' then break end
        id = type(block.parent) == 'string' and block.parent or nil
      end
    end
    if node ~= nil then
      attach(node, comment)
    else
      workspace[#workspace + 1] = comment
    end
  end
  self.workspace_comments = workspace
end

function Parser:expand_args(args, block)
  local result = {}
  for _, arg in ipairs(args) do
    if arg[1] == 'input' then
      result[#result + 1] = self:input(block, arg[2], arg.boolean)
    elseif arg[1] == 'field' then
      local value = field(block, arg[2], '')
      local text = tostring(value)
      if string.match(text, '^%s*$') then
        -- Some projects serialize the menu as a shadow input instead of a
        -- block field; read the menu's own field in that shape rather than
        -- guessing a parameter name.
        local menu_id = input_block_id((block.inputs or {})[arg[2]])
        local menu_block = menu_id and self.blocks[menu_id] or nil
        local menu_field = menu_block and MENU_FIELDS[menu_block.opcode] or nil
        local menu_value = menu_block and menu_field
            and field(menu_block, menu_field, '') or nil
        if menu_value ~= nil and not string.match(tostring(menu_value), '^%s*$') then
          text = tostring(menu_value)
        elseif arg[2] == 'COLOR_PARAM' then
          text = 'color'
        end
      end
      if arg.lower then text = string.lower(string.match(text, '^%s*(.-)%s*$') or '') end
      result[#result + 1] = lit(text)
    elseif arg[1] == 'broadcast' then
      local name, ident = field_pair(block, 'BROADCAST_OPTION')
      self.register_broadcast(name, ident)
      result[#result + 1] = lit(as_string(name, ''))
    elseif arg[1] == 'str' then
      result[#result + 1] = lit(tostring(arg[2]))
    elseif arg[1] == 'num' then
      result[#result + 1] = lit(arg[2])
    else
      result[#result + 1] = lit('')
    end
  end
  return result
end

function Parser:input(block, name, boolean, default)
  local raw = (block.inputs or {})[name]
  if not boolean and raw ~= nil and
      ((block.opcode == 'looks_switchcostumeto' and name == 'COSTUME') or
       ((block.opcode == 'looks_switchbackdropto' or block.opcode == 'looks_switchbackdroptoandwait') and name == 'BACKDROP')) then
    local child_id = input_block_id(raw)
    local child = child_id and self.blocks[child_id] or nil
    if type(child) == 'table' and child.opcode == 'math_number' then
      return lit(as_string(field(child, 'NUM', ''), ''))
    end
    if type(raw) == 'table' and raw[1] == 1 and type(raw[2]) == 'table' and raw[2][1] >= 4 and raw[2][1] <= 8 then
      return lit(as_string(raw[2][2], ''))
    end
  end
  if raw == nil then
    local fallback = default or lit('')
    if not boolean then return fallback end
    if fallback.k == 'bool' or (fallback.k == 'lit' and type(fallback.value) == 'boolean') then
      return fallback
    end
    return bool(fallback)
  end
  local expr = self:parse_input_raw(raw, block, name)
  if not boolean then return expr end
  return self:as_bool(expr, raw)
end

function Parser:as_bool(expr, raw)
  if expr.k == 'bool' or (expr.k == 'lit' and type(expr.value) == 'boolean') then return expr end
  if expr.k == 'param' and expr.ptype == 'boolean' then return bool(expr) end
  local opcode = self:input_opcode(raw)
  if opcode and BOOLEAN_OPCODES[opcode] then return expr end
  return bool(expr)
end

function Parser:input_opcode(raw)
  local block_id = input_block_id(raw)
  if not block_id then return nil end
  local block = self.blocks[block_id]
  if type(block) ~= 'table' then return nil end
  return block.opcode
end

function Parser:parse_input_raw(raw, block, name)
  if type(raw) ~= 'table' or #raw == 0 then return lit('') end
  local kind = raw[1]
  if kind == 1 then
    local value = raw[2]
    if type(value) == 'string' and self.blocks[value] then
      return self:block_expr(value)
    end
    return self:parse_primitive(value)
  end
  if kind == 2 or kind == 3 then
    for i = 2, #raw do
      local value = raw[i]
      if type(value) == 'string' then
        if value ~= '' then return self:block_expr(value) end
      elseif type(value) == 'table' then
        if #value > 0 then return self:parse_primitive(value) end
      elseif value ~= nil then
        return self:parse_primitive(value)
      end
    end
    return lit('')
  end
  return lit('')
end

function Parser:parse_primitive(value)
  if value == nil then return lit('') end
  if type(value) ~= 'table' then return lit(value) end
  if #value == 0 then return lit('') end
  local code = value[1]
  local payload = value[2] or ''
  if code == 4 or code == 5 or code == 6 or code == 7 or code == 8 then
    return numeric_literal(payload)
  end
  if code == 9 then return color_literal(payload) end
  if code == 10 then return lit(as_string(payload, '')) end
  if code == 11 or code == 14 then
    self.register_broadcast(payload, value[3])
    return lit(as_string(payload, ''))
  end
  if code == 12 then return self:var_expr(payload, value[3]) end
  if code == 13 then
    return call('list_contents', { self:list_expr(payload, value[3]) })
  end
  if code == 1 then return lit(as_string(payload, '')) end
  return lit(as_string(payload, ''))
end

function Parser:menu_expr(block, opcode)
  local field_name = MENU_FIELDS[opcode]
  if not field_name then
    local fields = block.fields or {}
    local keys = ordered_keys(fields)
    if #keys ~= 1 then return lit('') end
    field_name = keys[1]
  end
  local value, ident = field_pair(block, field_name)
  if opcode == 'event_broadcast_menu' then
    self.register_broadcast(value, ident)
    return lit(as_string(value, ''))
  end
  local primitive = PRIMITIVE_SHADOWS[opcode]
  if primitive then
    local kind = primitive[2]
    if kind == 'number' then return numeric_literal(value) end
    if kind == 'color' then return color_literal(value) end
    return lit(as_string(value, ''))
  end
  if type(value) == 'boolean' then return lit(value) end
  if type(value) == 'number' then return lit(clean_number(value)) end
  return lit(as_string(value, ''))
end

function Parser:number_name(block, kind)
  local value = string.lower(string.match(as_string(field(block, 'NUMBER_NAME', 'number'), 'number'), '^%s*(.-)%s*$') or '')
  if value == 'name' then return kind .. '_name' end
  return kind .. '_number'
end

function Parser:resolve_variable(block)
  local value, ident = field_pair(block, 'VARIABLE')
  return self:resolve_var_inline(value, ident)
end

function Parser:resolve_var_inline(value, ident)
  local name = value ~= nil and tostring(value) or ''
  ident = type(ident) == 'string' and ident ~= '' and ident or nil
  if ident and self.stage.vars_by_id[ident] then local v = self.stage.vars_by_id[ident]; return v.lua_name or v.name, 'global' end
  if ident and self.local_vars_by_id[ident] then local v = self.local_vars_by_id[ident]; return v.lua_name or v.name, 'local' end
  if self.local_vars_by_name[name] then local v = self.local_vars_by_name[name]; return v.lua_name or v.name, 'local' end
  if self.stage.vars_by_name[name] then local v = self.stage.vars_by_name[name]; return v.lua_name or v.name, 'global' end
  return name, 'local'
end

function Parser:resolve_list(block)
  local value, ident = field_pair(block, 'LIST')
  return self:resolve_list_inline(value, ident)
end

function Parser:resolve_list_inline(value, ident)
  local name = value ~= nil and tostring(value) or ''
  ident = type(ident) == 'string' and ident ~= '' and ident or nil
  if ident and self.stage.lists_by_id[ident] then local v = self.stage.lists_by_id[ident]; return v.lua_name or v.name, 'global' end
  if ident and self.local_lists_by_id[ident] then local v = self.local_lists_by_id[ident]; return v.lua_name or v.name, 'local' end
  if self.local_lists_by_name[name] then local v = self.local_lists_by_name[name]; return v.lua_name or v.name, 'local' end
  if self.stage.lists_by_name[name] then local v = self.stage.lists_by_name[name]; return v.lua_name or v.name, 'global' end
  return name, 'local'
end

function Parser:var_ref(block)
  local name, owner = self:resolve_variable(block)
  return var(owner, name)
end

function Parser:list_ref(block)
  local name, owner = self:resolve_list(block)
  return list(owner, name)
end

function Parser:var_expr(value, ident)
  local name, owner = self:resolve_var_inline(value, ident)
  return var(owner, name)
end

function Parser:list_expr(value, ident)
  local name, owner = self:resolve_list_inline(value, ident)
  return list(owner, name)
end

function Parser:item_of_list(list_expr, idx)
  local literal = literal_index(idx)
  if type(literal) == 'number' and literal > 0 then
    -- A missing item reads as the empty string in scratch-vm, and the
    -- direct index would surface nil instead.
    return { k = 'listr', list = list_expr, idx = lit(literal) }
  end
  if literal == 'last' then return { k = 'listr', list = list_expr, idx = len(list_expr) } end
  if emit_util.integer_shaped(idx) then return { k = 'listr', list = list_expr, idx = idx } end
  if static_type(idx) == 'number' then
    return { k = 'listr', list = list_expr, idx = idx, floor = true }
  end
  return call('list_item', { list_expr, idx })
end

function Parser:delete_list(list_expr, idx)
  local literal = literal_index(idx)
  if literal == 'all' then return stmt_call('list_delete_all', { list_expr }) end
  if literal == 'last' then return stmt_tcall('remove', { list_expr }) end
  return stmt_call('list_remove', { list_expr, idx })
end

function Parser:insert_list(list_expr, idx, item)
  local literal = literal_index(idx)
  if literal == 'last' then return stmt_tcall('insert', { list_expr, item }) end
  return stmt_call('list_insert', { list_expr, idx, item })
end

function Parser:replace_list(list_expr, idx, item)
  return stmt_call('list_set', { list_expr, idx, item })
end

function Parser:default_argument(param)
  if param == nil then return lit('') end
  if param.type == 'boolean' then
    return lit(string.lower(string.match(param.default, '^%s*(.-)%s*$') or '') == 'true')
  end
  return lit(param.default)
end

function Parser:parse_for_each(block)
  local variable, owner = self:resolve_variable(block)
  local count = self:input(block, 'VALUE', false, lit(0))
  local body = self:parse_substack(block, 'SUBSTACK')
  return stmt_foreach(owner, variable, nil, count, body)
end

function Parser:parse_procedure_call(block)
  local mutation = block.mutation or {}
  local proccode = tostring(mutation.proccode or '')
  local argument_ids = json_list(mutation.argumentids)
  local procedure = self.proc_by_proccode[proccode]
  local inputs = block.inputs or {}
  if procedure == nil then
    local args = { lit(proccode) }
    for _, argument_id in ipairs(argument_ids) do
      local raw = inputs[argument_id]
      if raw == nil then args[#args + 1] = lit('') else args[#args + 1] = self:parse_input_raw(raw, block, argument_id) end
    end
    return stmt_call('unknown_procedure', args)
  end
  if #argument_ids == 0 then
    for _, item in ipairs(procedure.params) do argument_ids[#argument_ids + 1] = item.id end
  end
  local args = {}
  for index, argument_id in ipairs(argument_ids) do
    local param = procedure.params[index]
    local raw = inputs[argument_id]
    if raw ~= nil and not input_is_empty(raw) then
      args[#args + 1] = self:parse_input_raw(raw, block, argument_id)
    else
      args[#args + 1] = self:default_argument(param)
    end
  end
  return stmt_callproc(procedure.key, args)
end

function Parser:parse_stmt(block, block_id)
  local opcode = block.opcode
  if type(opcode) ~= 'string' then return nil end
  if opcode == 'control_if' then
    return stmt_if(self:input(block, 'CONDITION', true, lit(false)), self:parse_substack(block, 'SUBSTACK'), {})
  end
  if opcode == 'control_if_else' then
    return stmt_if(self:input(block, 'CONDITION', true, lit(false)),
      self:parse_substack(block, 'SUBSTACK'), self:parse_substack(block, 'SUBSTACK2'))
  end
  if opcode == 'control_repeat' then
    return stmt_repeat(self:input(block, 'TIMES', false, lit(0)), self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_forever' then
    return stmt_forever(self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_repeat_until' then
    return stmt_repeat_until(self:input(block, 'CONDITION', true, lit(false)), self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_while' then
    return stmt_while(self:input(block, 'CONDITION', true, lit(false)), self:parse_substack(block, 'SUBSTACK'))
  end
  if opcode == 'control_wait_until' then
    return stmt_wait_until(self:input(block, 'CONDITION', true, lit(false)))
  end
  if opcode == 'control_for_each' then
    return self:parse_for_each(block)
  end
  if opcode == 'control_stop' then
    local option = string.lower(string.match(as_string(field(block, 'STOP_OPTION', 'all'), 'all'), '^%s*(.-)%s*$') or '')
    if option == 'all' then return stmt_call('stop_all', {}) end
    if option == 'this script' then return stmt_call('stop_this_script', {}) end
    if string.match(option, '^other scripts') then return stmt_call('stop_other_scripts', {}) end
    return stmt_unsupported(opcode)
  end
  if opcode == 'procedures_call' then return self:parse_procedure_call(block) end
  if opcode == 'procedures_definition' or opcode == 'procedures_prototype' then return nil end
  if opcode == 'looks_goforwardbackwardlayers' or opcode == 'looks_goforwardbackward' then
    local direction = string.lower(string.match(as_string(field(block, 'FORWARD_BACKWARD', 'forward'), 'forward'), '^%s*(.-)%s*$') or '')
    local amount = self:input(block, 'NUM', false, lit(0))
    if direction == 'backward' then amount = negate(amount) end
    return stmt_method('go_forward_backward', { amount })
  end
  if opcode == 'data_setvariableto' then
    local name, owner = self:resolve_variable(block)
    return stmt_setvar(owner, name, self:input(block, 'VALUE'))
  end
  if opcode == 'data_changevariableby' then
    local name, owner = self:resolve_variable(block)
    return stmt_changevar(owner, name, self:input(block, 'VALUE'))
  end
  if opcode == 'data_addtolist' then
    local lr = self:list_ref(block)
    local it = self:input(block, 'ITEM')
    return stmt_tcall('insert', { lr, it })
  end
  if opcode == 'data_deleteoflist' then
    return self:delete_list(self:list_ref(block), self:input(block, 'INDEX'))
  end
  if opcode == 'data_deletealloflist' then
    return stmt_tcall('list_delete_all', { self:list_ref(block) })
  end
  if opcode == 'data_insertatlist' then
    return self:insert_list(self:list_ref(block), self:input(block, 'INDEX'), self:input(block, 'ITEM'))
  end
  if opcode == 'data_replaceitemoflist' then
    return self:replace_list(self:list_ref(block), self:input(block, 'INDEX'), self:input(block, 'ITEM'))
  end
  if opcode == 'data_showvariable' or opcode == 'data_hidevariable' then
    local name, owner = self:resolve_variable(block)
    local args = { lit(name) }
    if owner == 'global' and not self.target.is_stage then args[2] = lit('global') end
    return stmt_call(opcode == 'data_showvariable' and 'show_variable' or 'hide_variable', args)
  end
  if opcode == 'data_showlist' or opcode == 'data_hidelist' then
    local name, owner = self:resolve_list(block)
    local args = { lit(name) }
    if owner == 'global' and not self.target.is_stage then args[2] = lit('global') end
    return stmt_call(opcode == 'data_showlist' and 'show_list' or 'hide_list', args)
  end
  local writer = PROPERTY_WRITERS[opcode]
  if writer then
    return stmt_assign(prop(writer[1]), self:input(block, writer[2]))
  end
  if opcode == 'looks_show' then return stmt_assign(prop('visible'), lit(true)) end
  if opcode == 'looks_hide' then return stmt_assign(prop('visible'), lit(false)) end
  if opcode == 'data_showvariable' or opcode == 'data_hidevariable' then
    local name, owner = self:resolve_variable(block)
    local args = { lit(name) }
    if owner == 'global' then args[2] = lit('global') end
    return stmt_method(opcode == 'data_showvariable' and 'show_variable' or 'hide_variable', args)
  end
  if opcode == 'data_showlist' or opcode == 'data_hidelist' then
    local name, owner = self:resolve_list(block)
    local args = { lit(name) }
    if owner == 'global' then args[2] = lit('global') end
    return stmt_method(opcode == 'data_showlist' and 'show_list' or 'hide_list', args)
  end
  if NOOP_OPCODES[opcode] then return nil end
  if UNMAPPED_OPCODES[opcode] then return stmt_unsupported(opcode) end
  local spec = STMT_MAP[opcode]
  if spec then
    local args = self:expand_args(spec[3], block)
    if spec[1] == 'method' then
      if spec[2] == 'create_clone' then
        local option = args[1]
        local text = type(option) == 'table' and option.k == 'lit' and option.value
        if type(text) ~= 'string' then
          self.target._clone_dynamic = true
        elseif text == '_myself_' then
          self.target._clone_self = true
        else
          local names = self.target._clone_names
          if not names then names = {}; self.target._clone_names = names end
          names[text] = true
        end
      end
      return stmt_method(spec[2], args)
    end
    return stmt_call(spec[2], args)
  end
  if EXPR_MAP[opcode] or BOOLEAN_OPCODES[opcode] or opcode == 'data_variable' or
      opcode == 'data_listcontents' or opcode == 'data_itemoflist' or
      opcode == 'data_itemnumoflist' or opcode == 'data_lengthoflist' or
      opcode == 'data_listcontainsitem' or opcode == 'argument_reporter_string_number' or
      opcode == 'argument_reporter_boolean' or opcode == 'operator_add' or
      opcode == 'operator_subtract' or opcode == 'operator_multiply' or
      opcode == 'operator_divide' or opcode == 'operator_mod' or
      opcode == 'operator_join' or opcode == 'looks_costumenumbername' or
      opcode == 'looks_backdropnumbername' then
    return nil
  end
  return stmt_unsupported(opcode)
end

function Parser:block_expr(block_id)
  if self.expr_depth > 200 then return lit('') end
  self.expr_depth = self.expr_depth + 1
  local block = self.blocks[block_id]
  if type(block) ~= 'table' then
    self.expr_depth = self.expr_depth - 1
    return lit('')
  end
  local opcode = block.opcode
  local result
  if type(opcode) ~= 'string' then
    result = lit('')
  elseif MENU_FIELDS[opcode] or PRIMITIVE_SHADOWS[opcode] then
    result = self:menu_expr(block, opcode)
  elseif opcode == 'argument_reporter_string_number' or opcode == 'argument_reporter_boolean' then
    local value = field_pair(block, 'VALUE')
    local name = tostring(value)
    local lua_name = self.param_map[name]
    if lua_name == nil then
      if opcode == 'argument_reporter_boolean' and string.lower(name) == 'is turbowarp?' then
        result = lit(true)
      elseif opcode == 'argument_reporter_boolean' and string.lower(name) == 'is compiled?' then
        result = lit(false)
      else
        result = lit('')
      end
    else result = param(lua_name, self.param_types[name] or '', self.param_refs[name]) end
  elseif PROPERTY_READERS[opcode] then
    result = prop(PROPERTY_READERS[opcode])
  elseif opcode == 'looks_costumenumbername' then
    result = prop(self:number_name(block, 'costume'))
  elseif opcode == 'looks_backdropnumbername' then
    result = prop(self:number_name(block, 'backdrop'))
  elseif opcode == 'data_variable' then
    result = self:var_ref(block)
  elseif opcode == 'data_listcontents' then
    result = call('list_contents', { self:list_ref(block) })
  elseif opcode == 'data_itemoflist' then
    result = self:item_of_list(self:list_ref(block), self:input(block, 'INDEX'))
  elseif opcode == 'data_itemnumoflist' then
    result = call('list_index_of', { self:list_ref(block), self:input(block, 'ITEM') })
  elseif opcode == 'data_lengthoflist' then
    result = len(self:list_ref(block))
  elseif opcode == 'data_listcontainsitem' then
    result = call('list_contains', { self:list_ref(block), self:input(block, 'ITEM') })
  elseif opcode == 'operator_add' or opcode == 'operator_subtract' or
      opcode == 'operator_multiply' or opcode == 'operator_divide' or opcode == 'operator_mod' then
    local op = ({ operator_add = '+', operator_subtract = '-', operator_multiply = '*',
                  operator_divide = '/', operator_mod = '%' })[opcode]
    result = bin(op, numeric_operand(self:input(block, 'NUM1')), numeric_operand(self:input(block, 'NUM2')))
  elseif opcode == 'operator_lt' or opcode == 'operator_gt' or opcode == 'operator_equals' then
    local left = self:input(block, 'OPERAND1')
    local right = self:input(block, 'OPERAND2')
    if opcode == 'operator_lt' or opcode == 'operator_gt' then
      left = numeric_operand(left)
      right = numeric_operand(right)
    end
    local op = ({ operator_lt = '<', operator_gt = '>', operator_equals = '==' })[opcode]
    if static_type(left) == 'number' and static_type(right) == 'number' then
      result = bin(op, left, right)
    else
      local helper = ({ operator_lt = 'lt', operator_gt = 'gt', operator_equals = 'eq' })[opcode]
      result = call(helper, { left, right })
    end
  elseif opcode == 'operator_and' or opcode == 'operator_or' then
    result = bin(opcode == 'operator_and' and 'and' or 'or',
      self:input(block, 'OPERAND1', true), self:input(block, 'OPERAND2', true))
  elseif opcode == 'operator_not' then
    result = un('not', self:input(block, 'OPERAND', true))
  elseif opcode == 'operator_join' then
    result = bin('..', self:input(block, 'STRING1'), self:input(block, 'STRING2'))
  elseif opcode == 'sensing_loud' then
    result = bin('>', method('loudness', {}), lit(10))
  else
    local spec = EXPR_MAP[opcode]
    if spec then
      local args = self:expand_args(spec[3], block)
      if spec[1] == 'method' then result = method(spec[2], args) else result = call(spec[2], args) end
    elseif STMT_MAP[opcode] then
      result = unsupported(opcode)
    elseif NOOP_OPCODES[opcode] then
      result = lit('')
    else
      result = unsupported(opcode)
    end
  end
  self.expr_depth = self.expr_depth - 1
  return result
end

M.new_parser = new_parser
M.Parser = Parser

return M
