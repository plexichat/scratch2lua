-- Minimal native-Lua scratch runtime stub for sb3_to_lua tests.
--
-- It implements just enough of docs/SPEC.md section 3 to execute generated
-- project.lua files and record the calls they make.  Set S2L_CALLS to a path
-- to capture one line per call, S2L_STATE to dump final variables/properties,
-- S2L_FRAMES/S2L_SEED/S2L_TRACE to exercise main.lua's environment parsing.

local M = {}

local calls
local project_obj
local call_depth = 0
local yield_budget = 50
local clone_requested = false
local broadcast_scripts = {}
local clone_scripts = {}
local frame_inputs = {}

local BACKING = setmetatable({}, {__mode = "k"})

local function fmt(value)
  local kind = type(value)
  if kind == "string" then
    local escaped = value:gsub('[%z\1-\31\\"]', function(ch)
      if ch == "\\" then
        return "\\\\"
      elseif ch == '"' then
        return '\\"'
      end
      return string.format("\\%03d", string.byte(ch))
    end)
    return '"' .. escaped .. '"'
  elseif kind == "number" then
    if value == math.floor(value) and math.abs(value) < 1e15 then
      return string.format("%d", value)
    end
    return tostring(value)
  elseif kind == "boolean" then
    return tostring(value)
  elseif kind == "nil" then
    return "nil"
  elseif kind == "table" then
    return "<table>"
  elseif kind == "function" then
    return "<function>"
  end
  return tostring(value)
end

local function record(name, ...)
  if not calls then
    return
  end
  local count = select("#", ...)
  while count > 0 and select(count, ...) == nil do
    count = count - 1
  end
  local parts = {}
  for index = 1, count do
    parts[index] = fmt(select(index, ...))
  end
  calls:write(name, "(", table.concat(parts, ", "), ")\n")
end

local function truthy(value)
  local kind = type(value)
  if kind == "number" then
    return value ~= 0 and value == value
  elseif kind == "string" then
    return value ~= "" and value ~= "0" and value:lower() ~= "false"
  end
  return not not value
end

local function num(value)
  if type(value) == "number" then
    return value
  end
  local parsed = tonumber(value)
  return parsed or 0
end

local function str(value)
  local kind = type(value)
  if kind == "string" then
    return value
  elseif kind == "number" then
    if value == math.floor(value) and math.abs(value) < 1e15 then
      return string.format("%d", value)
    end
    return tostring(value)
  elseif kind == "boolean" then
    return value and "true" or "false"
  end
  return ""
end

local function compare(left, right)
  local left_number, right_number = tonumber(left), tonumber(right)
  if left_number and right_number then
    return left_number, right_number
  end
  return str(left):lower(), str(right):lower()
end

local function make_vars_proxy(target_name, initial)
  local backing = {}
  for key, value in pairs(initial or {}) do
    backing[key] = value
  end
  local proxy = {}
  BACKING[proxy] = backing
  return setmetatable(proxy, {
    __index = function(_, key)
      record(target_name .. ".get", key)
      return backing[key]
    end,
    __newindex = function(_, key, value)
      record(target_name .. ".set", key, value)
      backing[key] = value
    end,
  })
end

local TargetMT = {}
local TargetMethods = {}

local function method(name, body)
  TargetMethods[name] = function(self, ...)
    record(self.name .. ":" .. name, ...)
    if body then
      return body(self, ...)
    end
  end
end

local function find_target(name)
  for _, target in ipairs(M._targets or {}) do
    if target.name == name then
      return target
    end
  end
  return nil
end

local function list_index(list, index)
  if index == "last" then
    return #list
  elseif index == "random" then
    if #list == 0 then
      return 0
    end
    return 1
  elseif index == "all" then
    return -1
  end
  return math.floor(num(index) + 0.5)
end

local function run_script(script, target)
  yield_budget = tonumber(os.getenv("S2L_YIELD_BUDGET") or "") or 50
  local ok, err = pcall(script.fn, target)
  if not ok and not (type(err) == "table" and err.stop) then
    error(err, 0)
  end
end

local function run_broadcast(message)
  local key = str(message):lower()
  local scripts = broadcast_scripts[key]
  if not scripts or M._broadcast_depth >= 5 then
    return
  end
  M._broadcast_depth = (M._broadcast_depth or 0) + 1
  for _, script in ipairs(scripts) do
    record("when_broadcast", script.target.name, script.args[1])
    run_script(script, script.target)
  end
  M._broadcast_depth = M._broadcast_depth - 1
end

local function dump_state()
  local path = os.getenv("S2L_STATE")
  if not path or path == "" or not project_obj then
    return
  end
  local file = assert(io.open(path, "w"))
  for _, target in ipairs(project_obj._targets or {}) do
    local backing = BACKING[target.vars] or {}
    for name, value in pairs(backing) do
      file:write(target.name, ".", name, "=", fmt(value), "\n")
    end
    for name, items in pairs(target.lists or {}) do
      local parts = {}
      for index, item in ipairs(items) do
        parts[index] = fmt(item)
      end
      file:write(target.name, ".", name, "=[", table.concat(parts, ","), "]\n")
    end
    file:write(target.name, "..x=", fmt(target.x), "\n")
    file:write(target.name, "..y=", fmt(target.y), "\n")
    file:write(target.name, "..direction=", fmt(target.direction), "\n")
    file:write(target.name, "..size=", fmt(target.size), "\n")
    file:write(target.name, "..visible=", fmt(target.visible), "\n")
    file:write(target.name, "..volume=", fmt(target.volume), "\n")
  end
  file:close()
end

local function make_target(spec, is_stage)
  local target = {
    name = spec.name or (is_stage and "Stage" or "Target"),
    is_stage = spec.is_stage or false,
    _procedures = spec.procedures or {},
    _scripts = spec.scripts or {},
    _costumes = spec.costumes or {},
    _sounds = spec.sounds or {},
  }
  target.vars = make_vars_proxy(target.name, spec.variables or {})
  target.lists = {}
  for name, items in pairs(spec.lists or {}) do
    target.lists[name] = items
  end
  target.x = spec.x or 0
  target.y = spec.y or 0
  target.direction = spec.direction or 90
  target.size = spec.size or 100
  target.visible = spec.visible ~= false
  target.volume = spec.volume or 100
  target.rotation_style = spec.rotation_style or "all around"
  target.draggable = spec.draggable or false
  target.costume_number = (spec.current_costume or 0) + 1
  target.costume_name = (spec.costumes and spec.costumes[1] and spec.costumes[1].name) or ""
  target.backdrop_number = 1
  target.backdrop_name = (spec.costumes and spec.costumes[1] and spec.costumes[1].name) or ""
  target._say = nil
  return setmetatable(target, TargetMT)
end

TargetMT.__index = function(target, key)
  local procedure = target._procedures[key]
  if procedure then
    return function(self, ...)
      record(self.name .. ":" .. key, ...)
      if call_depth >= 50 then
        return
      end
      call_depth = call_depth + 1
      procedure.body(self, ...)
      call_depth = call_depth - 1
    end
  end
  return TargetMethods[key]
end

-- -- project / run ----------------------------------------------------------

function M.project(spec)
  assert(type(spec) == "table", "scratch.project expects a table")
  local stage = make_target(spec.stage or {}, true)
  stage.is_stage = true
  local sprites = {}
  for _, sprite_spec in ipairs(spec.sprites or {}) do
    table.insert(sprites, make_target(sprite_spec, false))
  end
  local normalized = {
    name = spec.name,
    fps = spec.fps,
    broadcasts = spec.broadcasts or {},
    stage = stage,
    sprites = sprites,
  }
  normalized._targets = {stage}
  for _, sprite in ipairs(sprites) do
    table.insert(normalized._targets, sprite)
  end
  M.stage = stage
  M._targets = normalized._targets
  M._broadcast_depth = 0
  broadcast_scripts = {}
  clone_scripts = {}
  for _, target in ipairs(normalized._targets) do
    for _, script in ipairs(target._scripts) do
      script.target = target
      if script.hat == "when_broadcast" then
        local key = str(script.args[1]):lower()
        broadcast_scripts[key] = broadcast_scripts[key] or {}
        table.insert(broadcast_scripts[key], script)
      elseif script.hat == "when_cloned" then
        table.insert(clone_scripts, script)
      end
    end
  end
  return normalized
end

function M.run(project, options)
  options = options or {}
  local out = os.getenv("S2L_CALLS")
  if out and out ~= "" then
    calls = assert(io.open(out, "w"))
  end
  record("run", options.frames, options.seed, options.trace)
  if type(options.inputs) == "function" then
    frame_inputs = options.inputs(0) or {}
  else
    frame_inputs = {}
  end
  project_obj = project
  clone_requested = false
  for _, target in ipairs(project._targets or {}) do
    for _, script in ipairs(target._scripts or {}) do
      if script.hat == "when_green_flag" then
        record("when_green_flag", target.name)
        run_script(script, target)
      end
    end
  end
  if clone_requested then
    for _, script in ipairs(clone_scripts) do
      record("when_cloned", script.target.name)
      run_script(script, script.target)
    end
  end
  dump_state()
  if calls then
    calls:close()
    calls = nil
  end
end

function M.step(project)
  return M.run(project, {frames = 1})
end

function M.trace()
  return {}
end

function M.stop()
end

-- -- hats ------------------------------------------------------------------

local function hat(name, ...)
  return {hat = name, args = {...}}
end

function M.when_green_flag(fn)
  local descriptor = hat("when_green_flag")
  descriptor.fn = fn
  return descriptor
end

function M.when_key_pressed(key, fn)
  local descriptor = hat("when_key_pressed", key)
  descriptor.fn = fn
  return descriptor
end

function M.when_this_sprite_clicked(fn)
  local descriptor = hat("when_this_sprite_clicked")
  descriptor.fn = fn
  return descriptor
end

function M.when_stage_clicked(fn)
  local descriptor = hat("when_stage_clicked")
  descriptor.fn = fn
  return descriptor
end

function M.when_broadcast(message, fn)
  local descriptor = hat("when_broadcast", message)
  descriptor.fn = fn
  return descriptor
end

function M.when_backdrop_switches_to(name, fn)
  local descriptor = hat("when_backdrop_switches_to", name)
  descriptor.fn = fn
  return descriptor
end

function M.when_greater_than(menu, value, fn)
  local descriptor = hat("when_greater_than", menu, value)
  descriptor.fn = fn
  return descriptor
end

function M.when_cloned(fn)
  local descriptor = hat("when_cloned")
  descriptor.fn = fn
  return descriptor
end

-- -- free functions --------------------------------------------------------

function M.wait(seconds)
  record("scratch.wait", seconds)
end

function M.broadcast(message)
  record("scratch.broadcast", message)
  run_broadcast(message)
end

function M.broadcast_and_wait(message)
  record("scratch.broadcast_and_wait", message)
  run_broadcast(message)
end

function M.stop_all()
  record("scratch.stop_all")
end

function M.stop_this_script()
  record("scratch.stop_this_script")
end

function M.stop_other_scripts()
  record("scratch.stop_other_scripts")
end

function M.create_clone(target)
  record("scratch.create_clone", target)
  clone_requested = true
end

function M.delete_clone()
  record("scratch.delete_clone")
end

function M.ask_and_wait(question)
  record("scratch.ask_and_wait", question)
end

function M.answer()
  record("scratch.answer")
  return ""
end

function M.key_pressed(key)
  record("scratch.key_pressed", key)
  local wanted = str(key):lower()
  for _, pressed in ipairs(frame_inputs.keys or {}) do
    if str(pressed):lower() == wanted then
      return true
    end
  end
  return false
end

function M.mouse_down()
  record("scratch.mouse_down")
  return frame_inputs.mouse_down == true
end

function M.mouse_x()
  record("scratch.mouse_x")
  return frame_inputs.mouse_x or 0
end

function M.mouse_y()
  record("scratch.mouse_y")
  return frame_inputs.mouse_y or 0
end

function M.timer()
  record("scratch.timer")
  return 0
end

function M.reset_timer()
  record("scratch.reset_timer")
end

function M.loudness()
  record("scratch.loudness")
  return 0
end

function M.username()
  record("scratch.username")
  return ""
end

function M.current(unit)
  record("scratch.current", unit)
  return 0
end

function M.days_since_2000()
  record("scratch.days_since_2000")
  return 0
end

function M.random(low, high)
  record("scratch.random", low, high)
  return low
end

function M.round(value)
  record("scratch.round", value)
  return math.floor(num(value) + 0.5)
end

function M.mathop(operator, value)
  record("scratch.mathop", operator, value)
  local number = num(value)
  if operator == "abs" then
    return math.abs(number)
  elseif operator == "floor" then
    return math.floor(number)
  elseif operator == "ceiling" then
    return math.ceil(number)
  elseif operator == "sqrt" then
    return math.sqrt(number)
  elseif operator == "sin" then
    return math.sin(math.rad(number))
  elseif operator == "cos" then
    return math.cos(math.rad(number))
  elseif operator == "tan" then
    return math.tan(math.rad(number))
  elseif operator == "asin" then
    return math.deg(math.asin(number))
  elseif operator == "acos" then
    return math.deg(math.acos(number))
  elseif operator == "atan" then
    return math.deg(math.atan(number))
  elseif operator == "ln" then
    return math.log(number)
  elseif operator == "log" then
    return math.log(number, 10)
  elseif operator == "e ^" then
    return math.exp(number)
  elseif operator == "10 ^" then
    return 10 ^ number
  end
  return 0
end

function M.letter_of(index, text)
  record("scratch.letter_of", index, text)
  local position = math.floor(num(index))
  local value = str(text)
  if position < 1 or position > #value then
    return ""
  end
  return value:sub(position, position)
end

function M.length(value)
  record("scratch.length", value)
  return #str(value)
end

function M.contains(text, part)
  record("scratch.contains", text, part)
  return str(text):find(str(part), 1, true) ~= nil
end

function M.eq(left, right)
  record("scratch.eq", left, right)
  local a, b = compare(left, right)
  return a == b
end

function M.lt(left, right)
  record("scratch.lt", left, right)
  local a, b = compare(left, right)
  return a < b
end

function M.gt(left, right)
  record("scratch.gt", left, right)
  local a, b = compare(left, right)
  return a > b
end

function M.add(left, right)
  record("scratch.add", left, right)
  return num(left) + num(right)
end

function M.sub(left, right)
  record("scratch.sub", left, right)
  return num(left) - num(right)
end

function M.mul(left, right)
  record("scratch.mul", left, right)
  return num(left) * num(right)
end

function M.div(left, right)
  record("scratch.div", left, right)
  local divisor = num(right)
  if divisor == 0 then
    return 0
  end
  return num(left) / divisor
end

function M.mod(left, right)
  record("scratch.mod", left, right)
  local divisor = num(right)
  if divisor == 0 then
    return 0
  end
  local value = num(left)
  return value - math.floor(value / divisor) * divisor
end

function M.not_eq(left, right)
  record("scratch.not_eq", left, right)
  local a, b = compare(left, right)
  return a ~= b
end

function M.le(left, right)
  record("scratch.le", left, right)
  local a, b = compare(left, right)
  return a <= b
end

function M.ge(left, right)
  record("scratch.ge", left, right)
  local a, b = compare(left, right)
  return a >= b
end

function M.and_(left, right)
  record("scratch.and_", left, right)
  return truthy(left) and truthy(right)
end

function M.or_(left, right)
  record("scratch.or_", left, right)
  return truthy(left) or truthy(right)
end

function M.not_(value)
  record("scratch.not_", value)
  return not truthy(value)
end

function M.join(left, right)
  record("scratch.join", left, right)
  return str(left) .. str(right)
end

function M.bool(value)
  record("scratch.bool", value)
  return truthy(value)
end

function M.yield()
  record("scratch.yield")
  yield_budget = yield_budget - 1
  if yield_budget <= 0 then
    error({stop = true}, 0)
  end
end

function M.unknown_procedure(proccode, ...)
  record("scratch.unknown_procedure", proccode, ...)
  return 0
end

function M.unsupported(opcode, ...)
  record("scratch.unsupported", opcode, ...)
  return 0
end

function M.noop(opcode, ...)
  record("scratch.noop", opcode, ...)
  return 0
end

function M.sprite(name)
  record("scratch.sprite", name)
  return name
end

-- -- list helpers ----------------------------------------------------------

function M.list_item(list, index)
  record("scratch.list_item", list, index)
  if index == "all" then
    return table.concat(list, " ")
  end
  local position = list_index(list, index)
  if position < 1 or position > #list then
    return ""
  end
  return list[position]
end

function M.list_set(list, index, value)
  record("scratch.list_set", list, index, value)
  local position = list_index(list, index)
  if position >= 1 and position <= #list then
    list[position] = value
  end
end

function M.list_remove(list, index)
  record("scratch.list_remove", list, index)
  if index == "all" then
    for position = #list, 1, -1 do
      list[position] = nil
    end
    return
  end
  local position = list_index(list, index)
  if position >= 1 and position <= #list then
    table.remove(list, position)
  end
end

function M.list_delete(list, index)
  return M.list_remove(list, index)
end

function M.list_insert(list, index, value)
  record("scratch.list_insert", list, index, value)
  if index == "last" then
    table.insert(list, value)
    return
  end
  local position = list_index(list, index)
  if position >= 1 and position <= #list + 1 then
    table.insert(list, position, value)
  end
end

function M.list_index_of(list, item)
  record("scratch.list_index_of", list, item)
  for position, value in ipairs(list) do
    local a, b = compare(value, item)
    if a == b then
      return position
    end
  end
  return 0
end

function M.list_contains(list, item)
  record("scratch.list_contains", list, item)
  return M.list_index_of(list, item) > 0
end

function M.list_length(list)
  record("scratch.list_length", list)
  return #list
end

function M.list_contents(list)
  record("scratch.list_contents", list)
  return table.concat(list, " ")
end

-- -- target methods --------------------------------------------------------

method("move", function(self, steps)
  local radians = math.rad(self.direction)
  self.x = self.x + num(steps) * math.sin(radians)
  self.y = self.y + num(steps) * math.cos(radians)
end)

method("turn_right", function(self, degrees)
  self.direction = (self.direction + num(degrees)) % 360
end)

method("turn_left", function(self, degrees)
  self.direction = (self.direction - num(degrees)) % 360
end)

method("goto", function(self, target)
  local other = find_target(str(target))
  if other then
    self.x = other.x
    self.y = other.y
  end
end)

method("goto_xy", function(self, x, y)
  self.x = num(x)
  self.y = num(y)
end)

method("glide_to", function(self, seconds, target)
  local other = find_target(str(target))
  if other then
    self.x = other.x
    self.y = other.y
  end
end)

method("glide_to_xy", function(self, seconds, x, y)
  self.x = num(x)
  self.y = num(y)
end)

method("point_towards", function(self, target)
  local other = find_target(str(target))
  if other then
    self.direction = math.deg(math.atan(other.x - self.x, other.y - self.y)) % 360
  end
end)

method("change_x", function(self, value)
  self.x = self.x + num(value)
end)

method("change_y", function(self, value)
  self.y = self.y + num(value)
end)

method("bounce_on_edge", function() end)

method("set_rotation_style", function(self, style)
  self.rotation_style = str(style)
end)

method("say", function(self, message)
  self._say = str(message)
end)

method("say_for", function(self, message, seconds)
  self._say = str(message)
end)

method("think", function(self, message)
  self._say = str(message)
end)

method("think_for", function(self, message, seconds)
  self._say = str(message)
end)

method("show", function(self)
  self.visible = true
end)

method("hide", function(self)
  self.visible = false
end)

method("switch_costume", function(self, name)
  self.costume_name = str(name)
end)

method("next_costume", function(self)
  self.costume_number = self.costume_number + 1
end)

method("switch_backdrop", function(self, name)
  M.stage.backdrop_name = str(name)
end)

method("switch_backdrop_and_wait", function(self, name)
  M.stage.backdrop_name = str(name)
end)

method("next_backdrop", function(self)
  M.stage.backdrop_number = M.stage.backdrop_number + 1
end)

method("change_size", function(self, value)
  self.size = self.size + num(value)
end)

method("change_effect", function() end)
method("set_effect", function() end)
method("clear_graphic_effects", function() end)
method("go_to_front_back", function() end)
method("go_forward_backward", function() end)

method("play_sound", function() end)
method("play_sound_until_done", function() end)
method("stop_all_sounds", function() end)

method("set_volume", function(self, value)
  self.volume = num(value)
end)

method("change_volume", function(self, value)
  self.volume = self.volume + num(value)
end)

method("set_sound_effect", function() end)
method("clear_sound_effects", function() end)

method("create_clone", function(self, target)
  clone_requested = true
end)

method("delete_clone", function() end)

method("touching", function() return false end)
method("touching_color", function() return false end)
method("color_touching_color", function() return false end)
method("distance_to", function() return 0 end)
method("ask_and_wait", function() end)
method("set_drag_mode", function(self, mode) self.draggable = str(mode) == "draggable" end)
method("of", function() return 0 end)

method("pen_clear", function() end)
method("stamp", function() end)
method("pen_down", function() end)
method("pen_up", function() end)
method("set_pen_color", function() end)
method("set_pen_color_param", function() end)
method("change_pen_color_param", function() end)
method("set_pen_size", function() end)
method("change_pen_size", function() end)
method("set_pen_shade", function() end)
method("change_pen_shade", function() end)
method("set_pen_hue", function() end)
method("change_pen_hue", function() end)

return M
