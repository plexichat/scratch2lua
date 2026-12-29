-- ---------------------------------------------------------------------------
-- Constant evaluation used by the project specification
-- ---------------------------------------------------------------------------

return function(deps)
local core = deps.core
local fail = core.fail
local is_node = core.is_node
local get_field = core.get_field
local positional = core.positional
local keyed = core.keyed
local scratch_string = core.scratch_string
local project_inline = deps.project_inline
local meta = deps.project_meta
local procedures_mod = deps.project_procedures
local resolve_top_file = project_inline.resolve_top_file
local resolve = project_inline.resolve
local undeclared_mod = deps.undeclared

local M = {}

local const_where = "?"
local function const(expr, env)
  if expr == nil then return nil end
  if type(expr) ~= "table" then
    error("constant expression is not a node", 0)
  end
  local k = expr.kind
  if k == "nil" then return nil end
  if k == "true" then return true end
  if k == "false" then return false end
  if k == "int" or k == "num" then return expr.value end
  if k == "str" then return expr.value end
  if k == "call" then
    -- The decompiler guards a warp loop's trace-only yield with
    -- `if scratch.warp_tick() then ... end`. Real Scratch has no warp budget
    -- reporter, so the guard is constant false and folds away.
    local fn = expr.fn
    if is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name"
        and fn.obj.name == "scratch" and fn.key and fn.key.value == "warp_tick" then
      return false
    end
  end
  if k == "methodcall" and expr.name == "warp_tick" and #(expr.args or {}) == 0 then
    local obj = expr.obj
    if is_node(obj) and obj.kind == "name" and (obj.name == "self" or obj.name == "stage" or obj.name == "runtime") then
      return false
    end
  end
  if k == "paren" then return const(expr.e, env) end
  if k == "name" then
    local v = env[expr.name]
    if v == nil then fail(expr, "unknown constant '" .. tostring(expr.name) .. "'") end
    return v
  end
  if k == "unop" then
    if expr.op == "-" then return -const(expr.a, env) end
    if expr.op == "not" then return not const(expr.a, env) end
    if expr.op == "#" then
      local value = const(expr.a, env)
      if type(value) == "string" then return #value end
      fail(expr, "'#' needs a string constant")
    end
    fail(expr, "unsupported constant operator '" .. tostring(expr.op) .. "'")
  end
  if k == "binop" then
    local a, b = const(expr.a, env), const(expr.b, env)
    local op = expr.op
    local function number(value)
      if type(value) == "number" then return value + 0.0 end
      if type(value) == "string" then
        local n = tonumber(value)
        if n ~= nil then return n + 0.0 end
      end
      return nil
    end
    if op == "+" or op == "-" or op == "*" or op == "/" or op == "//" or op == "^" or op == "%" then
      local na, nb = number(a), number(b)
      if na == nil or nb == nil then
        fail(expr, "arithmetic constant needs numbers")
      end
      if op == "+" then return na + nb end
      if op == "-" then return na - nb end
      if op == "*" then return na * nb end
      if op == "/" then return na / nb end
      if op == "//" then return math.floor(na / nb) end
      if op == "^" then return na ^ nb end
      if nb == 0 then return 0 / 0 end
      local result = math.fmod(na, nb)
      if result / nb < 0 then result = result + nb end
      return result
    end
    if op == ".." then return scratch_string(a) .. scratch_string(b) end
    if op == "==" then return a == b end
    if op == "~=" then return a ~= b end
    if op == "<" then return a < b end
    if op == "<=" then return a <= b end
    if op == ">" then return a > b end
    if op == ">=" then return a >= b end
    if op == "and" then
      if not a then return a end
      return b
    end
    if op == "or" then
      if a then return a end
      return b
    end
    fail(expr, "unsupported constant operator '" .. tostring(op) .. "'")
  end
  if k == "table" then
    if expr._literal_value ~= nil then return expr._literal_value end
    local all_pos, all_key = true, true
    local items = {}
    local n = 0
    local fields = expr.fields or {}
    for i = 1, #fields do
      local f = fields[i]
      local fkind = f.fkind
      if fkind == 0 then
        all_key = false
        local v = f.value
        local vk = type(v) == "table" and v.kind or nil
        if vk == "str" or vk == "int" or vk == "num" then
          n = n + 1
          items[n] = v.value
        elseif vk == "true" then
          n = n + 1
          items[n] = true
        elseif vk == "false" then
          n = n + 1
          items[n] = false
        elseif vk ~= "nil" then
          local value = const(v, env)
          if value ~= nil then
            n = n + 1
            items[n] = value
          end
        end
      elseif fkind == 1 then
        all_pos = false
        local key_node = f.key
        local kk = type(key_node) == "table" and key_node.kind or nil
        local key
        if kk == "str" or kk == "int" or kk == "num" then
          key = key_node.value
        elseif kk == "true" then
          key = true
        elseif kk == "false" then
          key = false
        elseif kk == "nil" then
          key = nil
        else
          key = const(key_node, env)
        end
        if key == nil then fail(key_node or f, "table key cannot be nil") end
        local v = f.value
        local vk = type(v) == "table" and v.kind or nil
        if vk == "str" or vk == "int" or vk == "num" then
          items[key] = v.value
        elseif vk == "true" then
          items[key] = true
        elseif vk == "false" then
          items[key] = false
        elseif vk == "nil" then
          items[key] = nil
        else
          items[key] = const(v, env)
        end
      else
        fail(f, "unsupported table field")
      end
    end
    if all_pos then return items end
    if all_key then return items end
    fail(expr, "mixed array/keyed table constants are not supported")
  end
  if k == "index" then
    local obj = const(expr.obj, env)
    local key = const(expr.key, env)
    if type(obj) ~= "table" then fail(expr, "indexing a non-table constant") end
    return obj[key]
  end
  fail(expr, "expression is not a constant")
end

local function const_str(expr, env, what)
  const_where = "string " .. tostring(what or "value")
  local v = const(expr, env)
  if type(v) ~= "string" then fail(expr, (what or "value") .. " must be a string") end
  return v
end

local function const_num(expr, env, what)
  const_where = "number " .. tostring(what or "value")
  local v = const(expr, env)
  if type(v) ~= "number" then fail(expr, (what or "value") .. " must be a number") end
  return v
end

-- ---------------------------------------------------------------------------
-- Project specification
-- ---------------------------------------------------------------------------

local project = {
  name = "Scratch project", fps = 30, broadcasts = {}, env = {},
  stage = nil, sprites = {}, monitors = {},
  next_var = 1, next_list = 1, next_broadcast = 1,
  assets = {}, asset_set = {},
}

local function parse_variables(tbl, names_node, order_node)
  local display_names = meta.parse_names(names_node, const, project.env, "variable")
  local order = meta.parse_order(order_node, const, project.env, "variable")
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "variable " .. entry.name
    local display = display_names and display_names[entry.name] or entry.name
    out[#out + 1] = {
      name = display, lua_name = entry.name,
      value = const(entry.value, project.env), id = nil,
    }
  end
  return meta.apply(out, display_names, order, names_node, order_node, "variable")
end

local function parse_lists(tbl, names_node, order_node)
  local display_names = meta.parse_names(names_node, const, project.env, "list")
  local order = meta.parse_order(order_node, const, project.env, "list")
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "list " .. entry.name; local items = const(entry.value, project.env)
    if type(items) ~= "table" then fail(entry.value, "list '" .. entry.name .. "' must be a table") end
    local display = display_names and display_names[entry.name] or entry.name
    out[#out + 1] = { name = display, lua_name = entry.name, items = items, id = nil }
  end
  return meta.apply(out, display_names, order, names_node, order_node, "list")
end

-- The decompiler's declaration of the variables it writes through the numeric
-- shadow alone. Those have no canonical write in the emitted Lua, so the
-- shadow assignment is the variable set when the project is compiled back.
local function parse_numeric_only(tbl)
  local value = const(tbl, project.env)
  if type(value) ~= "table" then
    fail(tbl, "numeric_only must be a list of variable names")
  end
  local out = {}
  for i, name in ipairs(value) do
    if type(name) ~= "string" then fail(tbl, "numeric_only[" .. i .. "] must be a string") end
    out[i] = name
  end
  return out
end

local function parse_costumes(tbl)
  local out = {}
  for _, c in ipairs(positional(tbl)) do
    if is_node(c) and c.kind == "str" then
      out[#out + 1] = { name = c.value, asset = nil, resolution = 1, cx = 0, cy = 0 }
    elseif is_node(c) and c.kind == "table" then
      local name = get_field(c, "name")
      local asset = get_field(c, "asset")
      local resolution_node = get_field(c, "resolution")
      local resolution = resolution_node and const_num(resolution_node, project.env, "resolution") or 1
      if resolution <= 0 then fail(resolution_node, "costume resolution must be positive") end
      out[#out + 1] = {
        name = name and const_str(name, project.env, "costume name") or "costume",
        asset = asset and const_str(asset, project.env, "costume asset") or nil,
        resolution = resolution,
        cx = get_field(c, "cx") and const_num(get_field(c, "cx"), project.env, "cx") or 0,
        cy = get_field(c, "cy") and const_num(get_field(c, "cy"), project.env, "cy") or 0,
        w = get_field(c, "w") and const_num(get_field(c, "w"), project.env, "w") or nil,
        h = get_field(c, "h") and const_num(get_field(c, "h"), project.env, "h") or nil,
      }
    else
      fail(c, "costume entries must be names or tables")
    end
  end
  return out
end

local function parse_sounds(tbl)
  local out = {}
  for _, c in ipairs(positional(tbl)) do
    if is_node(c) and c.kind == "str" then
      out[#out + 1] = { name = c.value, asset = nil, rate = 44100, samples = 0, format = "" }
    elseif is_node(c) and c.kind == "table" then
      local name = get_field(c, "name")
      local asset = get_field(c, "asset")
      local format = ""
      local format_node = get_field(c, "format")
      if format_node and not (is_node(format_node) and format_node.kind == "nil") then
        format = const_str(format_node, project.env, "sound format")
      end
      out[#out + 1] = {
        name = name and const_str(name, project.env, "sound name") or "sound",
        asset = asset and const_str(asset, project.env, "sound asset") or nil,
        rate = get_field(c, "rate") and const_num(get_field(c, "rate"), project.env, "rate") or 44100,
        samples = get_field(c, "samples") and const_num(get_field(c, "samples"), project.env, "samples") or 0,
        format = format,
      }
    else
      fail(c, "sound entries must be names or tables")
    end
  end
  return out
end

local function optional_str(node, what)
  if node == nil then return nil end
  if is_node(node) and node.kind == "nil" then return nil end
  return const_str(node, project.env, what)
end

local function optional_num(node, what)
  if node == nil then return nil end
  if is_node(node) and node.kind == "nil" then return nil end
  return const_num(node, project.env, what)
end

local function monitor_target(sprite_name)
  if sprite_name == nil or sprite_name == "" or sprite_name == project.stage.name then
    return project.stage
  end
  for _, sprite in ipairs(project.sprites) do
    if sprite.name == sprite_name then return sprite end
  end
  return nil
end

local function remap_monitor_id(monitor, node)
  local opcode = monitor.opcode
  local is_list = opcode == "data_listcontents"
  if opcode ~= "data_variable" and not is_list then return end
  local field = is_list and "lists" or "variables"
  local kind = is_list and "list" or "variable"
  local display = monitor.params[is_list and "LIST" or "VARIABLE"]
  local key = monitor.key
  local preferred = monitor_target(monitor.sprite_name)
  local all = { project.stage }
  for _, sprite in ipairs(project.sprites) do all[#all + 1] = sprite end
  local function by_key(target, wanted)
    local found = {}
    for _, item in ipairs(target[field] or {}) do
      if (item.lua_name or item.name) == wanted then found[#found + 1] = item end
    end
    return found
  end
  local function by_name(target, wanted)
    local found = {}
    for _, item in ipairs(target[field] or {}) do
      if item.name == wanted then found[#found + 1] = item end
    end
    return found
  end
  local function by_id(target, wanted)
    for _, item in ipairs(target[field] or {}) do
      if item.id == wanted then return item end
    end
    return nil
  end
  local function others(finder, wanted)
    local matches = {}
    for _, target in ipairs(all) do
      if target ~= preferred then
        for _, item in ipairs(finder(target, wanted)) do matches[#matches + 1] = item end
      end
    end
    return matches
  end
  local function ambiguous()
    fail(node, "monitor for " .. kind .. " '" .. tostring(display) ..
      "' is ambiguous; add key = \"<lua key>\"")
  end
  local match = nil
  if key ~= nil then
    if preferred then
      local found = by_key(preferred, key)
      if #found == 1 then match = found[1] end
    end
    if not match then
      local matches = others(by_key, key)
      if #matches == 1 then match = matches[1] end
    end
  end
  if not match and display ~= nil then
    if preferred then
      local found = by_name(preferred, display)
      if #found == 1 then
        match = found[1]
      elseif #found > 1 then
        match = by_id(preferred, monitor.id)
        if not match then ambiguous() end
      end
    end
    if not match then
      local matches = others(by_name, display)
      if #matches == 1 then
        match = matches[1]
      elseif #matches > 1 then
        for _, item in ipairs(matches) do
          if item.id == monitor.id then match = item; break end
        end
        if not match and preferred ~= nil then ambiguous() end
      end
    end
  end
  if not match then
    if preferred then match = by_id(preferred, monitor.id) end
    if not match then
      for _, target in ipairs(all) do
        if target ~= preferred then
          match = by_id(target, monitor.id)
          if match then break end
        end
      end
    end
  end
  if match then
    monitor.id = match.id
  elseif preferred ~= nil then
    fail(node, "monitor for unknown " .. kind .. " '" .. tostring(display or monitor.id) .. "'")
  end
end

local function const_monitor_value(node, is_list)
  if node == nil or (is_node(node) and node.kind == "nil") then return nil end
  local value = const(node, project.env)
  if value == nil then return nil end
  if is_list then
    if type(value) ~= "table" then fail(node, "list monitor value must be a list") end
    local count = 0
    for key in pairs(value) do
      if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
        fail(node, "list monitor value must be a list")
      end
      count = count + 1
    end
    local out = {}
    for i = 1, count do
      local item = value[i]
      local item_type = type(item)
      if item_type ~= "string" and item_type ~= "number" and item_type ~= "boolean" then
        fail(node, "list monitor value items must be strings, numbers or booleans")
      end
      out[i] = item
    end
    return out
  end
  local value_type = type(value)
  if value_type ~= "string" and value_type ~= "number" and value_type ~= "boolean" then
    fail(node, "monitor value must be a string, number or boolean")
  end
  return value
end

local function parse_monitors(tbl)
  local out = {}
  for _, m in ipairs(positional(tbl)) do
    if not is_node(m) or m.kind ~= "table" then
      fail(m, "monitor entries must be tables")
    end
    local id = get_field(m, "id")
    local opcode = get_field(m, "opcode")
    local mode = get_field(m, "mode")
    local params_node = get_field(m, "params")
    local params = {}
    if params_node then
      for _, entry in ipairs(keyed(params_node)) do
        params[entry.name] = const_str(entry.value, project.env, "monitor param")
      end
    end
    local visible = true
    local visible_node = get_field(m, "visible")
    if visible_node and not (is_node(visible_node) and visible_node.kind == "nil") then
      visible = const(visible_node, project.env) and true or false
    end
    local is_discrete = true
    local discrete_node = get_field(m, "is_discrete")
    if discrete_node and not (is_node(discrete_node) and discrete_node.kind == "nil") then
      is_discrete = const(discrete_node, project.env) and true or false
    end
    local opcode_text = opcode and const_str(opcode, project.env, "monitor opcode") or ""
    local monitor = {
      id = id and const_str(id, project.env, "monitor id") or "",
      opcode = opcode_text,
      params = params,
      value = const_monitor_value(get_field(m, "value"), opcode_text == "data_listcontents"),
      key = optional_str(get_field(m, "key"), "monitor key"),
      sprite_name = optional_str(get_field(m, "sprite_name"), "monitor sprite_name"),
      mode = mode and const_str(mode, project.env, "monitor mode") or "default",
      x = optional_num(get_field(m, "x"), "monitor x"),
      y = optional_num(get_field(m, "y"), "monitor y"),
      visible = visible,
      width = optional_num(get_field(m, "width"), "monitor width") or 0,
      height = optional_num(get_field(m, "height"), "monitor height") or 0,
      slider_min = optional_num(get_field(m, "slider_min"), "monitor slider_min") or 0,
      slider_max = optional_num(get_field(m, "slider_max"), "monitor slider_max") or 100,
      is_discrete = is_discrete,
    }
    remap_monitor_id(monitor, m)
    out[#out + 1] = monitor
  end
  return out
end

local function parse_hat(call)
  local fn = call.fn
  if not is_node(fn) or fn.kind ~= "index" then fail(call, "script must call a scratch.when_* hat") end
  local obj = fn.obj
  local name = fn.key and fn.key.value
  if not (is_node(obj) and obj.kind == "name" and obj.name == "scratch") then
    fail(call, "script must call a scratch when_* hat")
  end
  local args = call.args or {}
  local body = args[#args]
  if not is_node(body) or body.kind ~= "function" then
    fail(call, "hat '" .. tostring(name) .. "' needs a function body")
  end
  local hat = {
    hat = name, proto = body.proto, args = {}, line = call.line,
    comments = body._comments or call._comments,
  }
  for i = 1, #args - 1 do hat.args[i] = args[i] end
  return hat
end

local EVENT_HATS = {
  green_flag = "when_green_flag",
  key_pressed = "when_key_pressed",
  clicked = "when_this_sprite_clicked",
  stage_clicked = "when_stage_clicked",
  broadcast = "when_broadcast",
  backdrop_switches_to = "when_backdrop_switches_to",
  greater_than = "when_greater_than",
  touching = "when_touching",
  clone = "when_cloned",
}

local function parse_event_table(tbl)
  local when_node = get_field(tbl, "when")
  if not when_node then fail(tbl, "event table needs a 'when' field") end
  local when = const_str(when_node, project.env, "event 'when'")
  local hat = EVENT_HATS[when]
  if not hat then fail(when_node, "unknown event '" .. when .. "'") end
  local run = get_field(tbl, "run")
  if not is_node(run) or run.kind ~= "function" then
    fail(run or tbl, "event '" .. when .. "' needs a 'run' function")
  end
  local args = {}
  if when == "key_pressed" then
    local key = get_field(tbl, "key")
    if not key then fail(tbl, "key_pressed event needs a 'key' field") end
    args[1] = key
  elseif when == "broadcast" then
    local message = get_field(tbl, "message")
    if not message then fail(tbl, "broadcast event needs a 'message' field") end
    args[1] = message
  elseif when == "backdrop_switches_to" then
    local name = get_field(tbl, "name")
    if not name then fail(tbl, "backdrop_switches_to event needs a 'name' field") end
    args[1] = name
  elseif when == "greater_than" then
    local what = get_field(tbl, "what")
    local value = get_field(tbl, "value")
    if not what then fail(tbl, "greater_than event needs a 'what' field") end
    if not value then fail(tbl, "greater_than event needs a 'value' field") end
    args[1] = what
    args[2] = value
  elseif when == "touching" then
    local object = get_field(tbl, "object")
    if not object then fail(tbl, "touching event needs an 'object' field") end
    args[1] = object
  end
  return { hat = hat, proto = run.proto, args = args, line = tbl.line,
    comments = run._comments or tbl._comments }
end

local function parse_scripts(tbl)
  local out = {}
  for _, value in ipairs(positional(tbl)) do
    if is_node(value) and value.kind == "call" then
      out[#out + 1] = parse_hat(value)
    elseif is_node(value) and value.kind == "function" then
      out[#out + 1] = { hat = "when_green_flag", proto = value.proto, args = {}, line = value.line,
        comments = value._comments }
    elseif is_node(value) and value.kind == "table" then
      out[#out + 1] = parse_event_table(value)
    else
      fail(value, "scripts must be when_* calls, event tables, or functions")
    end
  end
  return out
end

local function parse_string_list(node, env, what)
  if not is_node(node) or node.kind ~= "table" then
    fail(node, what .. " must be a list of strings")
  end
  local value = const(node, env)
  if type(value) ~= "table" then fail(node, what .. " must be a list of strings") end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
      fail(node, what .. " must be a list of strings")
    end
    count = count + 1
  end
  local out = {}
  for i = 1, count do
    local item = value[i]
    if type(item) ~= "string" then fail(node, what .. "[" .. i .. "] must be a string") end
    if item == "" then fail(node, what .. "[" .. i .. "] must not be empty") end
    out[i] = item
  end
  return out
end

local function parse_comment_meta(tbl)
  local out = {}
  for _, entry in ipairs(positional(tbl)) do
    if not is_node(entry) or entry.kind ~= "table" then
      fail(entry, "comment_meta entries must be tables")
    end
    for _, f in ipairs(entry.fields or {}) do
      if f.fkind == 1 and f.key and f.key.kind == "str" then
        local key = f.key.value
        if key ~= "text" and key ~= "x" and key ~= "y" and key ~= "width"
            and key ~= "height" and key ~= "minimized" then
          fail(entry, "unknown comment_meta field '" .. key .. "'")
        end
      end
    end
    local text_node = get_field(entry, "text")
    if not text_node then fail(entry, "comment_meta entries need a text field") end
    local meta = {
      _node = entry,
      text = const_str(text_node, project.env, "comment text"),
      x = optional_num(get_field(entry, "x"), "comment x") or 0,
      y = optional_num(get_field(entry, "y"), "comment y") or 0,
      width = optional_num(get_field(entry, "width"), "comment width") or 200,
      height = optional_num(get_field(entry, "height"), "comment height") or 100,
      minimized = false,
    }
    local minimized = get_field(entry, "minimized")
    if minimized and not (is_node(minimized) and minimized.kind == "nil") then
      meta.minimized = const(minimized, project.env) and true or false
    end
    out[#out + 1] = meta
  end
  return out
end

local function parse_target(tbl, is_stage)
  local t = {
    is_stage = is_stage,
    name = is_stage and "Stage" or "Sprite1",
    variables = {}, lists = {}, procedures = {}, scripts = {},
    costumes = {}, sounds = {},
    x = 0, y = 0, direction = 90, size = 100, visible = true,
    rotation_style = "all around", layer_order = is_stage and 0 or 1,
    volume = 100, tempo = 60, draggable = false,
  }
  if not is_node(tbl) then return t end
  local function add_workspace_comments(node)
    if not is_node(node) or not node._workspace_comments then return end
    t.workspace_comments = t.workspace_comments or {}
    for _, comment in ipairs(node._workspace_comments) do
      t.workspace_comments[#t.workspace_comments + 1] = comment
    end
  end
  add_workspace_comments(tbl)
  add_workspace_comments(get_field(tbl, "procedures"))
  add_workspace_comments(get_field(tbl, "scripts"))
  local n = get_field(tbl, "name")
  if n then t.name = const_str(n, project.env, "target name") end
  local function field_num(name, default)
    local e = get_field(tbl, name)
    if e then return const_num(e, project.env, name) end
    return default
  end
  t.x = field_num("x", t.x)
  t.y = field_num("y", t.y)
  t.direction = field_num("direction", t.direction)
  t.size = field_num("size", t.size)
  t.layer_order = field_num("layer_order", t.layer_order)
  t.current_costume = field_num("current_costume", 0)
  t.volume = field_num("volume", t.volume)
  t.tempo = field_num("tempo", t.tempo)
  if is_stage then
    local vt = get_field(tbl, "video_transparency")
    if vt then
      t.video_transparency = const_num(vt, project.env, "video_transparency")
      if t.video_transparency < 0 or t.video_transparency > 100 then
        fail(vt, "video_transparency must be between 0 and 100")
      end
    end
    local vs = get_field(tbl, "video_state")
    if vs then
      local value = const_str(vs, project.env, "video_state")
      if value ~= "on" and value ~= "off" and value ~= "on-flipped" then
        fail(vs, "video_state must be \"on\", \"off\" or \"on-flipped\"")
      end
      t.video_state = value
    end
    local tts = get_field(tbl, "text_to_speech_language")
    if tts then
      if is_node(tts) and tts.kind == "nil" then
        t.text_to_speech_language = nil
      else
        t.text_to_speech_language = const_str(tts, project.env, "text_to_speech_language")
      end
    end
  end
  local drag = get_field(tbl, "draggable")
  if drag then t.draggable = const(drag, project.env) and true or false end
  local vis = get_field(tbl, "visible")
  if vis then const_where = "visible " .. t.name; t.visible = const(vis, project.env) and true or false end
  local rot = get_field(tbl, "rotation_style")
  if rot then t.rotation_style = const_str(rot, project.env, "rotation_style") end
  local v = get_field(tbl, "variables")
  local vn = get_field(tbl, "variable_names")
  local vo = get_field(tbl, "variable_order")
  if v or vn or vo then
    t.variables = parse_variables(v, vn, vo)
    t.variable_order_applied = vo ~= nil
  end
  local l = get_field(tbl, "lists")
  local ln = get_field(tbl, "list_names")
  local lo = get_field(tbl, "list_order")
  if l or ln or lo then
    t.lists = parse_lists(l, ln, lo)
    t.list_order_applied = lo ~= nil
  end
  local no = get_field(tbl, "numeric_only"); if no then t.numeric_only = parse_numeric_only(no) end
  local p = get_field(tbl, "procedures")
  local pn = get_field(tbl, "procedure_names")
  local po = get_field(tbl, "procedure_order")
  local pm = get_field(tbl, "procedure_meta")
  if p or pn or po or pm then
    t.procedures = procedures_mod.parse_procedures(p, pn, po, pm,
      { const = const, const_str = const_str, project = project })
  end
  local s = get_field(tbl, "scripts"); if s then t.scripts = parse_scripts(s) end
  local c = get_field(tbl, "costumes"); if c then t.costumes = parse_costumes(c) end
  local so = get_field(tbl, "sounds"); if so then t.sounds = parse_sounds(so) end
  local cm = get_field(tbl, "comment_meta"); if cm then t.comment_meta = parse_comment_meta(cm) end
  return t
end

local function parse_project(ast)
  local body = ast.body or {}
  for _, stmt in ipairs(body) do
    if stmt.kind == "expr" and is_node(stmt.e) and stmt.e.kind == "call" then
      local fn = stmt.e.fn
      while is_node(fn) and fn.kind == "paren" do fn = fn.e end
      if is_node(fn) and fn.kind == "name" and fn.name == "print" then
        fail(stmt, "print is not supported in Scratch projects; use self:say(...) or scratch.debug(...) instead")
      end
    end
  end
  local ret, env = resolve_top_file(ast, {})
  project.env = env or {}
  if not ret then fail(ast, "expected a project table or scratch.project{...}") end
  local tbl = nil
  if is_node(ret) and ret.kind == "table" then
    tbl = ret
  elseif is_node(ret) and ret.kind == "call" then
    local fn = ret.fn
    if not (is_node(fn) and fn.kind == "index" and fn.key and fn.key.value == "project") then
      fail(ret, "expected a project table or scratch.project{...}")
    end
    tbl = (ret.args or {})[1]
    if not is_node(tbl) or tbl.kind ~= "table" then fail(ret, "scratch.project needs a table") end
  else
    fail(ret or ast, "expected a project table or scratch.project{...}")
  end
  tbl = resolve(tbl, {})
  local n = get_field(tbl, "name")
  if n then project.name = const_str(n, env, "project name") end
  local f = get_field(tbl, "fps")
  if f then project.fps = const_num(f, env, "fps") end
  local b = get_field(tbl, "broadcasts")
  if b then
    for _, v in ipairs(positional(b)) do
      project.broadcasts[#project.broadcasts + 1] = const_str(v, env, "broadcast")
    end
  end
  local ext = get_field(tbl, "extensions")
  if ext then project.extensions = parse_string_list(ext, env, "extensions") end
  local meta_tbl = get_field(tbl, "meta")
  if meta_tbl then
    if not is_node(meta_tbl) or meta_tbl.kind ~= "table" then
      fail(meta_tbl, "meta must be a table")
    end
    local value = const(meta_tbl, env)
    if type(value) ~= "table" then fail(meta_tbl, "meta must be a table") end
    local out = {}
    for key, item in pairs(value) do
      if key ~= "semver" and key ~= "vm" and key ~= "agent" then
        fail(meta_tbl, "unknown meta field '" .. tostring(key) .. "'")
      end
      if type(item) ~= "string" then fail(meta_tbl, "meta." .. key .. " must be a string") end
      out[key] = item
    end
    project.meta = out
  end
  project.stage = parse_target(get_field(tbl, "stage"), true)
  local sprites = get_field(tbl, "sprites")
  if sprites then
    for idx, st in ipairs(positional(sprites)) do
      local t = parse_target(st, false)
      if not get_field(st, "layer_order") then t.layer_order = idx end
      project.sprites[#project.sprites + 1] = t
    end
  end

  -- assign stable ids in source order
  local function assign_ids(t)
    local width = 0
    if t.variable_order_applied and #t.variables > 0 then
      width = #tostring(project.next_var + #t.variables - 1)
    end
    for _, v in ipairs(t.variables) do
      local text = tostring(project.next_var)
      if width > 0 and #text < width then
        text = string.rep("0", width - #text) .. text
      end
      v.id = "var_" .. text
      project.next_var = project.next_var + 1
    end
    local list_width = 0
    if t.list_order_applied and #t.lists > 0 then
      list_width = #tostring(project.next_list + #t.lists - 1)
    end
    for _, l in ipairs(t.lists) do
      local text = tostring(project.next_list)
      if list_width > 0 and #text < list_width then
        text = string.rep("0", list_width - #text) .. text
      end
      l.id = "list_" .. text
      project.next_list = project.next_list + 1
    end
  end
  assign_ids(project.stage)
  for _, t in ipairs(project.sprites) do assign_ids(t) end
  project.broadcast_ids = project.broadcast_ids or {}
  project.broadcast_canon = project.broadcast_canon or {}
  local declared = {}
  for _, name in ipairs(project.broadcasts) do
    local key = name:lower()
    if not project.broadcast_canon[key] then
      project.broadcast_canon[key] = name
      project.broadcast_ids[name] = "broadcast_" .. project.next_broadcast
      project.next_broadcast = project.next_broadcast + 1
      declared[#declared + 1] = name
    end
  end
  project.broadcasts = declared
  project.monitors = {}
  local monitors_node = get_field(tbl, "monitors")
  if monitors_node then project.monitors = parse_monitors(monitors_node) end
end

local function var_lookup(target)
  local map = target._var_map
  if map then return map end
  map = {}
  for _, v in ipairs(target.variables) do
    local key = v.lua_name or v.name
    if map[key] == nil then map[key] = v end
  end
  for _, v in ipairs(target.variables) do
    if map[v.name] == nil then map[v.name] = v end
  end
  target._var_map = map
  return map
end

local function list_lookup(target)
  local map = target._list_map
  if map then return map end
  map = {}
  for _, l in ipairs(target.lists) do
    local key = l.lua_name or l.name
    if map[key] == nil then map[key] = l end
  end
  for _, l in ipairs(target.lists) do
    if map[l.name] == nil then map[l.name] = l end
  end
  target._list_map = map
  return map
end

local function find_var(target, name)
  return var_lookup(target)[name]
end

local function find_list(target, name)
  return list_lookup(target)[name]
end

local function ensure_var(target, name, initial)
  local map = var_lookup(target)
  local v = map[name]
  if v then return v end
  v = { name = name, lua_name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  map[name] = v
  return v
end

local function hidden_name(target, base)
  local vmap = var_lookup(target)
  local lmap = list_lookup(target)
  target.hidden_counter = (target.hidden_counter or 0) + 1
  local candidate = base .. "$" .. target.hidden_counter
  while vmap[candidate] or lmap[candidate] do
    target.hidden_counter = target.hidden_counter + 1
    candidate = base .. "$" .. target.hidden_counter
  end
  return candidate
end

local function ensure_hidden_var(target, base, initial)
  local name = hidden_name(target, base)
  local v = { name = name, lua_name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  target._var_map[name] = v
  return v
end

local function ensure_list(target, base, items)
  local name = hidden_name(target, base)
  local l = { name = name, lua_name = name, items = items or {}, id = "list_" .. project.next_list }
  project.next_list = project.next_list + 1
  target.lists[#target.lists + 1] = l
  target._list_map[name] = l
  return l
end

local function ensure_broadcast(name)
  project.broadcast_ids = project.broadcast_ids or {}
  project.broadcast_canon = project.broadcast_canon or {}
  local key = name:lower()
  local canonical = project.broadcast_canon[key]
  if not canonical then
    canonical = name
    project.broadcast_canon[key] = canonical
    local id = "broadcast_" .. project.next_broadcast
    project.next_broadcast = project.next_broadcast + 1
    project.broadcast_ids[canonical] = id
    project.broadcasts[#project.broadcasts + 1] = canonical
  end
  return project.broadcast_ids[canonical]
end

local function canonical_broadcast(name)
  return project.broadcast_canon and project.broadcast_canon[name:lower()] or name
end
M.project = project
M.const = const
M.const_str = const_str
M.const_num = const_num
M.parse_project = parse_project
M.find_var = find_var
M.find_list = find_list
M.ensure_var = ensure_var
M.ensure_undeclared_var = function(target, name)
  return undeclared_mod.ensure_var(target, name, var_lookup, project)
end
M.ensure_undeclared_list = function(target, name)
  return undeclared_mod.ensure_list(target, name, list_lookup, project)
end
M.hidden_name = hidden_name
M.ensure_hidden_var = ensure_hidden_var
M.ensure_list = ensure_list
M.ensure_broadcast = ensure_broadcast
M.canonical_broadcast = canonical_broadcast
return M
end
