-- Lua -> Scratch 3 compiler for the C s2l host.
--
-- The C side exports the engine's parsed AST as Lua tables (s2l_parse); this
-- module turns that AST into a project.json block graph and writes a store-only
-- .sb3. It is deliberately self-contained: no Python, no external Lua modules.

local base = (arg[0]:match("^(.*/)") or "")
local json = dofile(base .. "json.lua")
local null = json.null
local array = json.array

local input_path = arg[1] or "<input>"
local output_path = arg[2] or "out.sb3"
local assets_dir = arg[3] and arg[3] ~= "--stats" and arg[3] or nil
local want_stats = false
for i = 1, #arg do if arg[i] == "--stats" then want_stats = true end end

local function fail(node, message)
  local line = node and node.line or 0
  error(string.format("%s:%d: %s", input_path, line, message), 0)
end

local function is_node(v) return type(v) == "table" and v.kind ~= nil end

local function get_field(tbl, name)
  if not is_node(tbl) or tbl.kind ~= "table" then return nil end
  local found = nil
  for _, f in ipairs(tbl.fields or {}) do
    if found == nil and f.fkind == 1 and f.key and f.key.kind == "str" and f.key.value == name then
      found = f.value
    end
  end
  return found
end

local function positional(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 0 then out[#out + 1] = f.value end
  end
  return out
end

local function keyed(tbl)
  local out = {}
  if not is_node(tbl) or tbl.kind ~= "table" then return out end
  for _, f in ipairs(tbl.fields or {}) do
    if f.fkind == 1 and f.key and f.key.kind == "str" then
      out[#out + 1] = { name = f.key.value, value = f.value }
    end
  end
  return out
end

local function numstr(v)
  if type(v) ~= "number" then return tostring(v) end
  v = v + 0.0
  if v ~= v then return "NaN" end
  if v == math.huge then return "Infinity" end
  if v == -math.huge then return "-Infinity" end
  if v == 0 then return "0" end
  local negative = v < 0
  local magnitude = math.abs(v)
  local text
  if magnitude < 1e16 and magnitude == math.floor(magnitude) then
    local integer = math.tointeger and math.tointeger(magnitude)
    text = integer ~= nil and tostring(integer) or string.format("%.0f", magnitude)
  else
    local low, high = 1, 17
    while low <= high do
      local mid = (low + high) // 2
      local candidate = string.format("%." .. mid .. "g", magnitude)
      if tonumber(candidate) == magnitude then
        text = candidate
        high = mid - 1
      else
        low = mid + 1
      end
    end
    if text == nil then text = string.format("%.17g", magnitude) end
    local mantissa, exponent = text:match("^(.-)[eE]([-+]?%d+)$")
    if mantissa ~= nil then
      local exponent_number = tonumber(exponent)
      if exponent_number >= -6 and exponent_number <= 20 then
        local integer_part, fraction_part = mantissa:match("^(%d+)%.?(%d*)$")
        if integer_part == nil then integer_part, fraction_part = "0", mantissa end
        local digits = integer_part .. fraction_part
        local point = #integer_part + exponent_number
        if point <= 0 then
          text = "0." .. string.rep("0", -point) .. digits
        elseif point >= #digits then
          text = digits .. string.rep("0", point - #digits)
        else
          text = digits:sub(1, point) .. "." .. digits:sub(point + 1)
        end
        text = text:gsub("(%..-)0+$", "%1")
        text = text:gsub("%.$", "")
      else
        local sign = exponent_number >= 0 and "+" or "-"
        text = mantissa .. "e" .. sign .. tostring(math.abs(exponent_number))
      end
    end
  end
  if negative then return "-" .. text end
  return text
end

local function scratch_string(v)
  if v == nil or v == null then return "" end
  if v == true then return "true" end
  if v == false then return "false" end
  if type(v) == "number" then return numstr(v) end
  return tostring(v)
end

-- ---------------------------------------------------------------------------
-- Constant evaluation used by the project specification
-- ---------------------------------------------------------------------------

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
    if op == "+" or op == "-" or op == "*" or op == "/" or op == "//" or op == "%" then
      local na, nb = number(a), number(b)
      if na == nil or nb == nil then
        fail(expr, "arithmetic constant needs numbers")
      end
      if op == "+" then return na + nb end
      if op == "-" then return na - nb end
      if op == "*" then return na * nb end
      if op == "/" then return na / nb end
      if op == "//" then return math.floor(na / nb) end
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
    local all_pos, all_key = true, true
    local items = {}
    for _, f in ipairs(expr.fields or {}) do
      if f.fkind == 0 then all_key = false; items[#items + 1] = const(f.value, env)
      elseif f.fkind == 1 then all_pos = false; items[f.key.value] = const(f.value, env)
      else fail(f, "unsupported table field") end
    end
    if all_pos then return items end
    if all_key then return items end
    fail(expr, "mixed array/keyed table constants are not supported")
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

local PLACEHOLDER_SVG = '<svg xmlns="http://www.w3.org/2000/svg" version="1.1" width="1" height="1" viewBox="0 0 1 1"><rect width="1" height="1" fill="#ffffff"/></svg>'
local PLACEHOLDER_MD5 = "8eb1b6c33e8df4193b7480a1900e9ff6"
local PLACEHOLDER_WAV = "RIFF" .. string.char(36, 0, 0, 0) .. "WAVEfmt " ..
  string.char(16, 0, 0, 0, 1, 0, 1, 0, 68, 172, 0, 0, 136, 88, 1, 0, 2, 0, 16, 0) ..
  "data" .. string.char(0, 0, 0, 0)

local project = {
  name = "Scratch project", fps = 30, broadcasts = {}, env = {},
  stage = nil, sprites = {}, next_var = 1, next_list = 1, next_broadcast = 1,
  assets = {}, asset_set = {},
}

local function add_asset(name, data)
  if project.asset_set[name] then return end
  project.asset_set[name] = true
  project.assets[#project.assets + 1] = { name = name, data = data }
end

local function parse_variables(tbl)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "variable " .. entry.name; out[#out + 1] = { name = entry.name, value = const(entry.value, project.env), id = nil }
  end
  return out
end

local function parse_lists(tbl)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    const_where = "list " .. entry.name; local items = const(entry.value, project.env)
    if type(items) ~= "table" then fail(entry.value, "list '" .. entry.name .. "' must be a table") end
    out[#out + 1] = { name = entry.name, items = items, id = nil }
  end
  return out
end

local function parse_params(tbl)
  local out = {}
  for _, p in ipairs(positional(tbl)) do
    local name = const_str(get_field(p, "name"), project.env, "parameter name")
    local ptype = const_str(get_field(p, "type") or { kind = "str", value = "number" }, project.env, "parameter type")
    local default = get_field(p, "default")
    const_where = "param default " .. name; local d = default and const(default, project.env) or ""
    out[#out + 1] = { name = name, type = ptype, default = d }
  end
  return out
end

local function parse_procedures(tbl)
  local out = {}
  for _, entry in ipairs(keyed(tbl)) do
    local spec = entry.value
    local proccode = const_str(get_field(spec, "proccode"), project.env, "proccode")
    project.proccode_used = project.proccode_used or {}
    if project.proccode_used[proccode] then
      local n = 2
      while project.proccode_used[proccode .. " (" .. n .. ")"] do n = n + 1 end
      proccode = proccode .. " (" .. n .. ")"
    end
    project.proccode_used[proccode] = true
    local params = parse_params(get_field(spec, "params") or { kind = "table", fields = {} })
    local warp = get_field(spec, "warp")
    const_where = "warp " .. entry.name; local w = warp and const(warp, project.env) or false
    local fn = get_field(spec, "body")
    if not is_node(fn) or fn.kind ~= "function" then
      fail(spec, "procedure '" .. entry.name .. "' needs a function body")
    end
    local argument_ids = {}
    for i = 1, #params do argument_ids[i] = "argid_" .. i end
    out[#out + 1] = {
      key = entry.name, proccode = proccode, params = params, warp = w and true or false,
      proto = fn.proto, argument_ids = argument_ids,
    }
  end
  return out
end

local function parse_costumes(tbl)
  local out = {}
  for _, c in ipairs(positional(tbl)) do
    local name = get_field(c, "name")
    local asset = get_field(c, "asset")
    out[#out + 1] = {
      name = name and const_str(name, project.env, "costume name") or "costume",
      asset = asset and const_str(asset, project.env, "costume asset") or nil,
      resolution = get_field(c, "resolution") and const_num(get_field(c, "resolution"), project.env, "resolution") or 1,
      cx = get_field(c, "cx") and const_num(get_field(c, "cx"), project.env, "cx") or 0,
      cy = get_field(c, "cy") and const_num(get_field(c, "cy"), project.env, "cy") or 0,
      w = get_field(c, "w") and const_num(get_field(c, "w"), project.env, "w") or nil,
      h = get_field(c, "h") and const_num(get_field(c, "h"), project.env, "h") or nil,
    }
  end
  return out
end

local function parse_sounds(tbl)
  local out = {}
  for _, c in ipairs(positional(tbl)) do
    local name = get_field(c, "name")
    local asset = get_field(c, "asset")
    out[#out + 1] = {
      name = name and const_str(name, project.env, "sound name") or "sound",
      asset = asset and const_str(asset, project.env, "sound asset") or nil,
      rate = get_field(c, "rate") and const_num(get_field(c, "rate"), project.env, "rate") or 44100,
      samples = get_field(c, "samples") and const_num(get_field(c, "samples"), project.env, "samples") or 0,
    }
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
    hat = name, proto = body.proto, args = {},
  }
  for i = 1, #args - 1 do hat.args[i] = args[i] end
  return hat
end

local function parse_scripts(tbl)
  local out = {}
  for _, value in ipairs(positional(tbl)) do
    if is_node(value) and value.kind == "call" then
      out[#out + 1] = parse_hat(value)
    else
      fail(value, "scripts must be when_* calls")
    end
  end
  return out
end

-- -- project modules ---------------------------------------------------------

-- A decompiled project is split across stage.lua, sprites/<name>.lua and
-- sprites/<name>/<group>.lua; project.lua assembles them with require, and a
-- split target assembles its scripts with scratch.scripts{...} or
-- scratch.merge{...}.  Resolve all of that here so the rest of the compiler
-- sees one table, exactly as it did for the single-file layout.

local function module_dir()
  return input_path:match("^(.*[/\\])") or ""
end

local function module_file(name)
  return module_dir() .. (name:gsub("%.", "/")) .. ".lua"
end

local function module_name(node)
  if not is_node(node) then return nil end
  if node.kind == "paren" then return module_name(node.e) end
  if node.kind ~= "call" then return nil end
  local fn = node.fn
  if not (is_node(fn) and fn.kind == "name" and fn.name == "require") then return nil end
  local arg = (node.args or {})[1]
  if not (is_node(arg) and arg.kind == "str") then return nil end
  return arg.value
end

local resolve
local collect_helpers
local inline_helpers

local function load_module(name, node, stack)
  if stack[name] then fail(node, "circular require of '" .. name .. "'") end
  local path = module_file(name)
  local ok, ast = pcall(s2l_parse, path)
  if not ok or type(ast) ~= "table" or ast.body == nil then
    fail(node, "cannot read module '" .. name .. "' (" .. path .. ")")
  end
  local ret = nil
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "return" then ret = (stmt.rhs or {})[1] end
  end
  if not ret then fail(node, "module '" .. name .. "' must end with a return value") end
  stack[name] = true
  local resolved = resolve(ret, stack)
  local helpers = collect_helpers(ast, stack)
  if next(helpers) then resolved = inline_helpers(resolved, helpers) end
  stack[name] = nil
  return resolved
end

local function combine_modules(kind, tbl, node, stack)
  local fields = {}
  for _, f in ipairs(tbl.fields or {}) do
    local name = nil
    if f.fkind ~= 1 then
      if is_node(f.value) and f.value.kind == "str" then
        name = f.value.value
      else
        name = module_name(f.value)
      end
    end
    if not name then fail(node, "scratch." .. kind .. " takes a list of module names") end
    local resolved = load_module(name, node, stack)
    if not (is_node(resolved) and resolved.kind == "table") then
      fail(node, "module '" .. name .. "' must return a table")
    end
    for _, inner in ipairs(resolved.fields or {}) do
      if kind == "scripts" then
        if inner.fkind == 1 then
          fail(node, "script module '" .. name .. "' must return a list of scripts")
        end
      elseif inner.fkind ~= 1 then
        fail(node, "merge module '" .. name .. "' must return a keyed table")
      end
      fields[#fields + 1] = inner
    end
  end
  return { kind = "table", fields = fields, line = node.line }
end

resolve = function(node, stack)
  if not is_node(node) then return node end
  local name = module_name(node)
  if name then return load_module(name, node, stack) end
  if node.kind == "call" then
    local fn = node.fn
    if is_node(fn) and fn.kind == "index" and is_node(fn.obj) and fn.obj.kind == "name" and
        fn.obj.name == "scratch" and is_node(fn.key) and
        (fn.key.value == "scripts" or fn.key.value == "merge") then
      local arg = (node.args or {})[1]
      if is_node(arg) and arg.kind == "table" then
        return combine_modules(fn.key.value, arg, node, stack)
      end
    end
  end
  if node.kind == "table" then
    local fields = {}
    for _, f in ipairs(node.fields or {}) do
      fields[#fields + 1] = { fkind = f.fkind, key = f.key, value = resolve(f.value, stack) }
    end
    return { kind = "table", fields = fields, line = node.line }
  end
  return node
end

-- A script too long for one file is emitted as a hat that calls `part_N`, with
-- each part a module returning a function.  Inline them here so the compiler
-- sees one ordinary script body instead of unknown function calls.
local function inline_block(body, helpers)
  local out = {}
  for _, stmt in ipairs(body or {}) do
    local helper = nil
    if stmt.kind == "expr" and is_node(stmt.e) and stmt.e.kind == "call" then
      local fn = stmt.e.fn
      if is_node(fn) and fn.kind == "name" then helper = helpers[fn.name] end
    end
    if helper then
      for _, inner in ipairs(inline_block(helper.proto and helper.proto.body or {}, helpers)) do
        out[#out + 1] = inner
      end
    else
      out[#out + 1] = stmt
    end
  end
  return out
end

inline_helpers = function(node, helpers)
  if not is_node(node) then return node end
  if node.kind == "name" and helpers[node.name] then return helpers[node.name] end
  if node.kind == "function" and node.proto then
    node.proto.body = inline_block(node.proto.body, helpers)
    return node
  end
  if node.kind == "table" then
    for _, f in ipairs(node.fields or {}) do
      f.value = inline_helpers(f.value, helpers)
    end
    return node
  end
  if node.kind == "call" then
    for index, arg in ipairs(node.args or {}) do
      node.args[index] = inline_helpers(arg, helpers)
    end
    return node
  end
  return node
end

collect_helpers = function(ast, stack)
  local helpers = {}
  for _, stmt in ipairs(ast.body or {}) do
    if stmt.kind == "local" and #(stmt.names or {}) == 1 and #(stmt.rhs or {}) == 1 then
      local module = module_name(stmt.rhs[1])
      if module and module ~= "scratch" then
        local resolved = load_module(module, stmt, stack)
        if is_node(resolved) and resolved.kind == "function" then
          helpers[stmt.names[1]] = resolved
        end
      elseif is_node(stmt.rhs[1]) and stmt.rhs[1].kind == "function" then
        -- local function: a body the module table refers to by name
        helpers[stmt.names[1]] = stmt.rhs[1]
      end
    end
    if (stmt.kind == "localfunc" or stmt.kind == "function") and type(stmt.proto) == "table"
        and stmt.names and stmt.names[1] then
      -- A named body the module table refers to by name.
      helpers[stmt.names[1]] = { kind = "function", proto = stmt.proto, line = stmt.line }
    end
  end
  return helpers
end

local function parse_target(tbl, is_stage)
  local t = {
    is_stage = is_stage,
    name = is_stage and "Stage" or "Sprite1",
    variables = {}, lists = {}, procedures = {}, scripts = {},
    costumes = {}, sounds = {},
    x = 0, y = 0, direction = 90, size = 100, visible = true,
    rotation_style = "all around", layer_order = is_stage and 0 or 1,
  }
  if not is_node(tbl) then return t end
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
  local vis = get_field(tbl, "visible")
  if vis then const_where = "visible " .. t.name; t.visible = const(vis, project.env) and true or false end
  local rot = get_field(tbl, "rotation_style")
  if rot then t.rotation_style = const_str(rot, project.env, "rotation_style") end
  local v = get_field(tbl, "variables"); if v then t.variables = parse_variables(v) end
  local l = get_field(tbl, "lists"); if l then t.lists = parse_lists(l) end
  local p = get_field(tbl, "procedures"); if p then t.procedures = parse_procedures(p) end
  local s = get_field(tbl, "scripts"); if s then t.scripts = parse_scripts(s) end
  local c = get_field(tbl, "costumes"); if c then t.costumes = parse_costumes(c) end
  local so = get_field(tbl, "sounds"); if so then t.sounds = parse_sounds(so) end
  return t
end

local function parse_project(ast)
  local body = ast.body or {}
  local env = project.env
  local ret = nil
  for _, stmt in ipairs(body) do
    local k = stmt.kind
    if k == "local" then
      for i, name in ipairs(stmt.names or {}) do
        local rhs = (stmt.rhs or {})[i]
        if name == "scratch" and rhs and rhs.kind == "call" then
          -- module binding
        elseif rhs then
          const_where = "top local " .. name; env[name] = const(rhs, env)
        else
          env[name] = nil
        end
      end
    elseif k == "assign" then
      local lhs = (stmt.lhs or {})[1]
      if lhs and lhs.kind == "name" and (stmt.rhs or {})[1] then
        const_where = "top assign " .. lhs.name; env[lhs.name] = const(stmt.rhs[1], env)
      end
    elseif k == "return" then
      ret = (stmt.rhs or {})[1]
    end
  end
  if not ret then fail(ast, "expected return scratch.project{...}") end
  if ret.kind ~= "call" then fail(ret, "expected scratch.project{...}") end
  local fn = ret.fn
  if not (is_node(fn) and fn.kind == "index" and fn.key and fn.key.value == "project") then
    fail(ret, "expected scratch.project{...}")
  end
  local tbl = (ret.args or {})[1]
  if not is_node(tbl) or tbl.kind ~= "table" then fail(ret, "scratch.project needs a table") end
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
    for _, v in ipairs(t.variables) do
      v.id = "var_" .. project.next_var
      project.next_var = project.next_var + 1
    end
    for _, l in ipairs(t.lists) do
      l.id = "list_" .. project.next_list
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
end

local function find_var(target, name)
  local found = nil
  for _, v in ipairs(target.variables) do
    if found == nil and v.name == name then found = v end
  end
  return found
end

local function find_list(target, name)
  local found = nil
  for _, l in ipairs(target.lists) do
    if found == nil and l.name == name then found = l end
  end
  return found
end

local function ensure_var(target, name, initial)
  local v = find_var(target, name)
  if v then return v end
  v = { name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  return v
end

local function hidden_name(target, base)
  target.hidden_counter = (target.hidden_counter or 0) + 1
  local candidate = base .. "$" .. target.hidden_counter
  while find_var(target, candidate) or find_list(target, candidate) do
    target.hidden_counter = target.hidden_counter + 1
    candidate = base .. "$" .. target.hidden_counter
  end
  return candidate
end

local function ensure_hidden_var(target, base, initial)
  local name = hidden_name(target, base)
  local v = { name = name, value = initial or "", id = "var_" .. project.next_var }
  project.next_var = project.next_var + 1
  target.variables[#target.variables + 1] = v
  return v
end

local function ensure_list(target, base, items)
  local name = hidden_name(target, base)
  local l = { name = name, items = items or {}, id = "list_" .. project.next_list }
  project.next_list = project.next_list + 1
  target.lists[#target.lists + 1] = l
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

-- ---------------------------------------------------------------------------
-- Block builder and input encoding
-- ---------------------------------------------------------------------------

local Builder = {}
Builder.__index = Builder

function Builder.new()
  return setmetatable({ blocks = {}, n = 0 }, Builder)
end

function Builder:add(opcode, parent, opts)
  self.n = self.n + 1
  local id = string.format("b%08d", self.n)
  opts = opts or {}
  local b = {
    opcode = opcode, next = null, parent = parent or null,
    inputs = {}, fields = {}, shadow = opts.shadow and true or false,
    topLevel = opts.topLevel and true or false,
  }
  if opts.topLevel then b.x = opts.x or 0; b.y = opts.y or 0 end
  if opts.mutation then b.mutation = opts.mutation end
  if opts.fields then b.fields = opts.fields end
  if opts.inputs then b.inputs = opts.inputs end
  self.blocks[id] = b
  return id
end

function Builder:link(prev, nxt)
  if prev and self.blocks[prev] then self.blocks[prev].next = nxt end
end

function Builder:set_inputs(id, inputs)
  self.blocks[id].inputs = inputs or {}
end

local function ref_prim(value, typ)
  return { kind = "prim", value = value, typ = typ or 4 }
end

local function ref_input(ref, default_type, boolean)
  if ref.kind == "listobj" then ref = { kind = "list", name = ref.name, id = ref.id } end
  if ref.kind == "prim" then
    local typ = (ref.typ == 4 or ref.typ == 10) and ref.typ or default_type
    return { 1, { typ, scratch_string(ref.value) } }
  end
  if boolean then
    if ref.kind == "block" then return { 2, ref.id } end
    if ref.kind == "var" then return { 2, { 12, ref.name, ref.id } } end
    if ref.kind == "list" then return { 2, { 13, ref.name, ref.id } } end
    if ref.kind == "target" then return { 1, { 10, ref.value or "" } } end
    return { 1, { 10, "" } }
  end
  if ref.kind == "block" then return { 3, ref.id, { default_type, "" } } end
  if ref.kind == "var" then return { 3, { 12, ref.name, ref.id }, { default_type, "" } } end
  if ref.kind == "list" then return { 3, { 13, ref.name, ref.id }, { default_type, "" } } end
  if ref.kind == "target" then return { 1, { 10, ref.value or "" } } end
  return { 1, { default_type, "" } }
end

-- ---------------------------------------------------------------------------
-- Compiler
-- ---------------------------------------------------------------------------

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

function Compiler:stmt(stmt, ctx, parent)
  local k = stmt.kind
  if k == "expr" then
    return self:call_stmt(stmt.e, ctx, parent)
  elseif k == "assign" then
    return self:assign(stmt, ctx, parent)
  elseif k == "local" then
    local first, last = nil, nil
    for i, name in ipairs(stmt.names or {}) do
      local rhs = (stmt.rhs or {})[i]
      -- A local that names an existing variable or list is an alias, which is
      -- what the decompiler emits when a script touches a stage list: the
      -- alias has to resolve to the list, not become one of its own.
      local alias = rhs and self:resolve_var(rhs, ctx) or nil
      if alias and (alias.kind == "listobj" or alias.kind == "var") then
        ctx:bind(name, alias)
      elseif rhs and rhs.kind == "table" then
        local l = ensure_list(ctx.target, name, {})
        local fields = nil
        local values = {}
        local all_pos = true
        for _, f in ipairs(rhs.fields or {}) do if f.fkind ~= 0 then all_pos = false end end
        if all_pos then
          for _, f in ipairs(rhs.fields or {}) do values[#values + 1] = f.value end
        else
          fields = {}
          for _, f in ipairs(rhs.fields or {}) do
            if f.fkind == 0 then fail(rhs, "mixed array/keyed table initializers are not supported") end
            local key = f.fkind == 1 and f.key.value or const_str(f.key, self.env, "table field key")
            if fields[key] then fail(rhs, "duplicate table field '" .. key .. "'") end
            fields[key] = #values + 1
            values[#values + 1] = f.value
          end
        end
        local del = self.builder:add("data_deletealloflist", last or parent, {
          fields = { LIST = { l.name, l.id } },
        })
        if last then self.builder:link(last, del) else first = del end
        last = del
        for _, value in ipairs(values) do
          local add = self.builder:add("data_addtolist", last, {
            fields = { LIST = { l.name, l.id } },
          })
          self.builder:set_inputs(add, { ITEM = self:value_input(value, ctx, add, 10) })
          self.builder:link(last, add)
          last = add
        end
        ctx:bind(name, { kind = "listobj", name = l.name, id = l.id, binding = l, fields = fields })
      else
        local alias = rhs and self:resolve_var(rhs, ctx)
        if alias and alias.kind == "listobj" then
          ctx:bind(name, alias)
        else
          local v = ensure_hidden_var(ctx.target, name, "")
          ctx:bind(name, { kind = "var", name = v.name, id = v.id })
          local id = self.builder:add("data_setvariableto", last or parent, {
            fields = { VARIABLE = { v.name, v.id } },
          })
          self.builder:set_inputs(id, { VALUE = self:value_input(rhs, ctx, id, 10) })
          if last then self.builder:link(last, id) else first = id end
          last = id
        end
      end
    end
    return first, last
  elseif k == "numfor" then
    return self:numfor(stmt, ctx, parent)
  elseif k == "if" then
    return self:if_stmt(stmt, ctx, parent)
  elseif k == "while" then
    return self:while_stmt(stmt, ctx, parent)
  elseif k == "repeat" then
    return self:repeat_stmt(stmt, ctx, parent)
  elseif k == "return" then
    if stmt.rhs and #stmt.rhs > 0 then fail(stmt, "returning a value is not supported") end
    return nil, nil
  elseif k == "break" then
    fail(stmt, "break is not supported")
  elseif k == "do" then
    return self:sequence(stmt.body or {}, ctx, parent)
  end
  fail(stmt, "unsupported statement '" .. tostring(k) .. "'")
end

function Compiler:assign(stmt, ctx, parent)
  if #(stmt.lhs or {}) ~= 1 then fail(stmt, "one assignment target at a time") end
  local target = stmt.lhs[1]
  local value = (stmt.rhs or {})[1]
  -- Writes into the runtime's numeric and string shadows maintain a cache of
  -- the variable, not Scratch state, so they compile to nothing: the
  -- decompiler's fast variable write sets both shadows and the compiled
  -- project must see only the one variable set.
  local shadow_path = self:path_of(target)
  if shadow_path and shadow_path[1] ~= nil then
    local at = shadow_path[1] == "self" and 2
        or (shadow_path[1] == "scratch" and shadow_path[2] == "stage") and 3
        or (shadow_path[1] == "stage") and 2
        or 0
    if at > 0 and shadow_path[at] ~= nil and
        (shadow_path[at] == "n" or shadow_path[at] == "s") then
      return nil, nil
    end
  end
  if target.kind == "name" then
    local binding = ctx:lookup(target.name)
    if binding and binding.kind == "var" then
      local id = self.builder:add("data_setvariableto", parent, {
        fields = { VARIABLE = { binding.name, binding.id } },
      })
      self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
      return id, id
    end
    if binding and binding.kind == "param" then
      -- Scratch parameters are reporters and cannot be written. A decompiled
      -- procedure that overwrites one (the hoisted `flag = scratch.num(flag)`)
      -- shadows it with a hidden variable initialised from the parameter.
      local v = ensure_hidden_var(ctx.target, target.name, "")
      local id = self.builder:add("data_setvariableto", parent, {
        fields = { VARIABLE = { v.name, v.id } },
      })
      self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
      ctx:bind(target.name, { kind = "var", name = v.name, id = v.id })
      return id, id
    end
  end
  local var = self:resolve_var(target, ctx)
  if var and var.kind == "listobj" then
    if value and value.kind == "table" and #(value.fields or {}) == 0 then
      local id = self.builder:add("data_deletealloflist", parent, {
        fields = { LIST = { var.name, var.id } },
      })
      return id, id
    end
    fail(value, "a Scratch list can only be assigned an empty table literal")
  end
  if var then
    local path = self:path_of(target)
    local rhs_path = value and value.kind == "binop" and self:path_of(value.a)
    if value and value.kind == "binop" and (value.op == "+" or value.op == "-")
        and same_path(path, rhs_path) then
      local id = self.builder:add("data_changevariableby", parent, {
        fields = { VARIABLE = { var.name, var.id } },
      })
      local change = value.b
      if value.op == "-" then
        local minus = self.builder:add("operator_subtract", id)
        self.builder:set_inputs(minus, { NUM1 = { 1, { 4, "0" } }, NUM2 = self:value_input(change, ctx, minus, 4) })
        self.builder:set_inputs(id, { VALUE = { 3, minus, { 4, "" } } })
      else
        self.builder:set_inputs(id, { VALUE = self:value_input(change, ctx, id, 4) })
      end
      return id, id
    end
    local id = self.builder:add("data_setvariableto", parent, {
      fields = { VARIABLE = { var.name, var.id } },
    })
    self.builder:set_inputs(id, { VALUE = self:value_input(value, ctx, id, 10) })
    return id, id
  end

  local path = self:path_of(target)
  if path and path[1] == "self" and #path == 2 then
    local prop = path[2]
    if prop == "x" or prop == "y" or prop == "direction" or prop == "size" then
      local opcode = ({ x = "motion_setx", y = "motion_sety", direction = "motion_pointindirection", size = "looks_setsizeto" })[prop]
      local input = ({ x = "X", y = "Y", direction = "DIRECTION", size = "SIZE" })[prop]
      local id = self.builder:add(opcode, parent)
      self.builder:set_inputs(id, { [input] = self:value_input(value, ctx, id, 4) })
      return id, id
    end
    if prop == "visible" then
      local v = const(value, self.env)
      local id = self.builder:add(v and "looks_show" or "looks_hide", parent)
      return id, id
    end
  end

  -- list item or whole-list clear
  local var_target = self:resolve_var(target, ctx)
  if not var_target then
    local obj = target.kind == "index" and self:expr(target.obj, ctx, parent) or nil
    if obj and (obj.kind == "listobj" or obj.kind == "list") then
      if value and value.kind == "table" and #(value.fields or {}) == 0 then
        local id = self.builder:add("data_deletealloflist", parent, {
          fields = { LIST = { obj.name, obj.id } },
        })
        return id, id
      end
      local key = target.key
      if obj.fields and key and key.kind == "str" then
        local index = obj.fields[key.value]
        if not index then fail(target, "unknown table field '" .. key.value .. "'") end
        key = { kind = "int", value = index }
      end
      local append = false
      if key and key.kind == "binop" and key.op == "+" then
        local right = key.b
        append = right.kind == "int" and right.value == 1
      end
      if append then
        local id = self.builder:add("data_addtolist", parent, {
          fields = { LIST = { obj.name, obj.id } },
        })
        self.builder:set_inputs(id, { ITEM = self:value_input(value, ctx, id, 10) })
        return id, id
      end
      local id = self.builder:add("data_replaceitemoflist", parent, {
        fields = { LIST = { obj.name, obj.id } },
      })
      self.builder:set_inputs(id, {
        INDEX = self:value_input(key, ctx, id, 4),
        ITEM = self:value_input(value, ctx, id, 10),
      })
      return id, id
    end
  end
  fail(target, "unsupported assignment target")
end

function Compiler:count_expr(stmt, ctx, parent)
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
  if ok_start and start == 1 and (not stmt.step or (ok_step and step == 1)) then
    return self:expr(stmt.limit, ctx, parent)
  end
  local diff = { kind = "binop", op = "-", a = stmt.limit, b = stmt.start, line = stmt.line }
  local quotient = { kind = "binop", op = "/", a = diff, b = { kind = "num", value = step }, line = stmt.line }
  local mathop = {
    kind = "call",
    fn = { kind = "index", obj = { kind = "name", name = "scratch" }, key = { kind = "str", value = "mathop" } },
    args = { { kind = "str", value = "floor" }, quotient },
    line = stmt.line,
  }
  local plus = { kind = "binop", op = "+", a = mathop, b = { kind = "int", value = 1 }, line = stmt.line }
  return self:expr(plus, ctx, parent)
end

function Compiler:numfor(stmt, ctx, parent)
  local first, last = nil, nil
  local var = stmt.var
  local times = nil
  local ok_start, start = pcall(const, stmt.start, self.env)
  local ok_limit, limit = pcall(const, stmt.limit, self.env)
  local ok_step, step = true, 1
  if stmt.step then ok_step, step = pcall(const, stmt.step, self.env) end
  if ok_start and ok_limit and ok_step and type(start) == "number"
      and type(limit) == "number" and type(step) == "number" then
    times = math.floor((limit - start) / step) + 1
  end
  if var == "_" then
    local id = self.builder:add("control_repeat", parent)
    local times_ref
    if times then
      times_ref = ref_prim(times, 4)
    elseif ok_start and start == 1 and (not stmt.step or (ok_step and step == 1)) then
      times_ref = self:expr(stmt.limit, ctx, id)
    else
      fail(stmt, "dynamic numeric for needs a constant start/step")
    end
    self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4) })
    local sub = self:sequence(stmt.body or {}, ctx, id, { strip_yield = true })
    if sub then self.builder:set_inputs(id, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub } }) end
    return id, id
  end
  local v = ensure_hidden_var(ctx.target, var, "")
  ctx:bind(var, { kind = "var", name = v.name, id = v.id })
  local setid = self.builder:add("data_setvariableto", parent, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(setid, { VALUE = self:value_input(stmt.start, ctx, setid, 4) })
  local rid = self.builder:add("control_repeat", setid)
  self.builder:link(setid, rid)
  local times_ref = times and ref_prim(times, 4) or self:count_expr(stmt, ctx, rid)
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4) })
  local sub, sublast = self:sequence(stmt.body or {}, ctx, rid, { strip_yield = true })
  local change = self.builder:add("data_changevariableby", sublast or rid, {
    fields = { VARIABLE = { v.name, v.id } },
  })
  self.builder:set_inputs(change, { VALUE = { 1, { 4, numstr(step) } } })
  if sublast then self.builder:link(sublast, change) else sub = change end
  self.builder:set_inputs(rid, { TIMES = ref_input(times_ref, 4), SUBSTACK = { 2, sub or change } })
  return setid, rid
end

function Compiler:choose_if_branch(stmt)
  local conds = stmt.conds or {}
  local i = 1
  while i <= #conds do
    local ok, value = pcall(const, conds[i], self.env)
    if not ok then return nil, false end
    if value ~= nil and value ~= false then
      return (stmt.blocks or {})[i] or {}, true
    end
    i = i + 1
  end
  return stmt.elsebody or {}, true
end

function Compiler:if_clause(stmt, index, ctx, parent)
  local conds, blocks = stmt.conds or {}, stmt.blocks or {}
  local last = index == #conds
  local has_else = (not last) or (stmt.elsebody and #stmt.elsebody > 0)
  local id = self.builder:add(has_else and "control_if_else" or "control_if", parent)
  local inputs = { CONDITION = self:bool_input(conds[index], ctx, id) }
  local sub = self:sequence(blocks[index] or {}, ctx, id)
  if sub then inputs.SUBSTACK = { 2, sub } end
  if has_else then
    local nested = nil
    if not last then
      nested = self:if_clause(stmt, index + 1, ctx, id)
    elseif stmt.elsebody and #stmt.elsebody > 0 then
      nested = self:sequence(stmt.elsebody, ctx, id)
    end
    if nested then inputs.SUBSTACK2 = { 2, nested } end
  end
  self.builder:set_inputs(id, inputs)
  return id
end

function Compiler:if_stmt(stmt, ctx, parent)
  local chosen, folded = self:choose_if_branch(stmt)
  if folded then
    if not chosen or #chosen == 0 then return nil, nil end
    return self:sequence(chosen, ctx, parent)
  end
  local id = self:if_clause(stmt, 1, ctx, parent)
  return id, id
end

function Compiler:while_stmt(stmt, ctx, parent)
  local body = strip_last_yield(stmt.body or {})
  if is_node(stmt.e) and stmt.e.kind == "true" then
    local id = self.builder:add("control_forever", parent)
    local sub = self:sequence(body, ctx, id)
    if sub then self.builder:set_inputs(id, { SUBSTACK = { 2, sub } }) end
    return id, id
  end
  if is_node(stmt.e) and stmt.e.kind == "unop" and stmt.e.op == "not" and #body == 0 then
    local id = self.builder:add("control_wait_until", parent)
    self.builder:set_inputs(id, { CONDITION = self:bool_input(stmt.e.a, ctx, id) })
    return id, id
  end
  local id = self.builder:add("control_while", parent)
  local inputs = { CONDITION = self:bool_input(stmt.e, ctx, id) }
  local sub = self:sequence(body, ctx, id)
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  return id, id
end

function Compiler:repeat_stmt(stmt, ctx, parent)
  -- The duplicated first iteration is a do-while body: keep its trailing
  -- yield so it ends the frame there, matching the Lua runtime.  The while
  -- body can drop it because a Scratch loop yields at the end of each branch.
  local raw_body = stmt.body or {}
  local body = strip_last_yield(raw_body)
  local first, last = self:sequence(raw_body, ctx, parent)
  local id = self.builder:add("control_while", parent)
  local negated = { kind = "unop", op = "not", a = stmt.e, line = stmt.line }
  local inputs = { CONDITION = self:bool_input(negated, ctx, id) }
  local sub = self:sequence(body, ctx, id)
  if sub then inputs.SUBSTACK = { 2, sub } end
  self.builder:set_inputs(id, inputs)
  if first then
    self.builder:link(last, id)
    return first, id
  end
  return id, id
end

local function callback_body(fn, what)
  if not is_node(fn) or fn.kind ~= "function" then fail(fn, what .. " must be a function") end
  return fn.proto and fn.proto.body or {}
end

local function condition_fn(fn, what)
  local body = callback_body(fn, what)
  if #body ~= 1 or body[1].kind ~= "return" or #(body[1].rhs or {}) ~= 1 then
    fail(fn, what .. " must contain exactly 'return <condition>'")
  end
  return body[1].rhs[1]
end

function Compiler:call_stmt(call, ctx, parent)
  if call.kind == "methodcall" then
    local target = self:resolve_target(call.obj, ctx)
    if not target then fail(call, "method target must be self/stage") end
    local proc = nil
    for _, p in ipairs(ctx.target.procedures) do if p.key == call.name then proc = p end end
    if proc then
      local ref = self:procedure_call(call, proc, ctx, parent)
      return ref.id, ref.id
    end
    if call.name == "set_var" then
      local global = not target.is_self
      local v = self:var_from_name(call.args[1], ctx, global)
      local id = self.builder:add("data_setvariableto", parent, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    local ref = self:method_block(call, ctx, parent)
    return ref.id, ref.id
  end
  if call.kind ~= "call" then fail(call, "unsupported statement expression") end
  local fn = call.fn
  -- `self["goto"](self, "B")`: keyword-named methods reach the compiler as an
  -- index call that passes the receiver explicitly.
  if is_node(fn) and fn.kind == "index" and fn.key and fn.key.kind == "str" then
    if self:resolve_target(fn.obj, ctx) then
      local args = {}
      for i = 2, #call.args do args[#args + 1] = call.args[i] end
      return self:call_stmt({ kind = "methodcall", obj = fn.obj, name = fn.key.value,
        args = args, line = call.line }, ctx, parent)
    end
  end
  if not (is_node(fn) and fn.kind == "index" and fn.obj and fn.obj.kind == "name") then
    fail(call, "unsupported call statement")
  end
  if fn.obj.name == "scratch" then
    local name = fn.key.value
    if name == "yield" then
      local id = self.builder:add("control_wait", parent)
      self.builder:set_inputs(id, { DURATION = { 1, { 4, "0" } } })
      return id, id
    end
    if name == "wait" then
      local id = self.builder:add("control_wait", parent)
      self.builder:set_inputs(id, { DURATION = self:value_input(call.args[1], ctx, id, 4) })
      return id, id
    end
    if name == "ask_and_wait" then
      local id = self.builder:add("sensing_askandwait", parent)
      self.builder:set_inputs(id, { QUESTION = self:value_input(call.args[1], ctx, id, 10) })
      return id, id
    end
    if name == "set_drag_mode" then
      local id = self.builder:add("sensing_setdragmode", parent)
      self.builder.blocks[id].fields = { DRAG_MODE = { const_str(call.args[1], self.env, "drag mode"), null } }
      return id, id
    end
    if name == "create_clone" then
      local id = self.builder:add("control_create_clone_of", parent)
      local menu, _ = self:menu_input(call.args[1], ctx, id, "control_create_clone_of_menu", "CLONE_OPTION", "_myself_")
      self.builder:set_inputs(id, { CLONE_OPTION = menu })
      return id, id
    end
    if name == "broadcast_and_wait" then
      local bname = const_str(call.args[1], self.env, "broadcast")
      local bid = ensure_broadcast(bname)
      local id = self.builder:add("event_broadcastandwait", parent)
      local mid = self.builder:add("event_broadcast_menu", id, {
        shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
      })
      self.builder:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
      return id, id
    end
    if name == "broadcast" then
      local bname = const_str(call.args[1], self.env, "broadcast")
      local bid = ensure_broadcast(bname)
      local id = self.builder:add("event_broadcast", parent)
      local mid = self.builder:add("event_broadcast_menu", id, {
        shadow = true, fields = { BROADCAST_OPTION = { canonical_broadcast(bname), bid } },
      })
      self.builder:set_inputs(id, { BROADCAST_INPUT = { 1, mid } })
      return id, id
    end
    if name == "set" or name == "change" then
      local global = #call.args >= 3 and call.args[3].kind == "str" and call.args[3].value == "global"
      local v = self:var_from_name(call.args[1], ctx, global)
      local opcode = name == "set" and "data_setvariableto" or "data_changevariableby"
      local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(id, { VALUE = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    if name == "unknown_procedure" then
      -- The decompiler emits this for calls to custom blocks it could not
      -- resolve: a body-less definition and no definition are both no-ops.
      return nil, nil
    end
    if name == "list_set" or name == "list_add" or name == "list_delete"
        or name == "list_remove" or name == "list_insert" or name == "list_replace"
        or name == "list_delete_all" then
      local l = self:list_from(call.args[1], ctx, parent)
      if name == "list_delete_all" then
        local id = self.builder:add("data_deletealloflist", parent, { fields = { LIST = { l.name, l.id } } })
        return id, id
      end
      if name == "list_add" then
        local id = self.builder:add("data_addtolist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { ITEM = self:value_input(call.args[2], ctx, id, 10) })
        return id, id
      end
      if name == "list_delete" or name == "list_remove" then
        local id = self.builder:add("data_deleteoflist", parent, { fields = { LIST = { l.name, l.id } } })
        self.builder:set_inputs(id, { INDEX = self:value_input(call.args[2], ctx, id, 4) })
        return id, id
      end
      local opcode = name == "list_set" and "data_replaceitemoflist" or
        (name == "list_insert" and "data_insertatlist" or "data_replaceitemoflist")
      local id = self.builder:add(opcode, parent, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, {
        INDEX = self:value_input(call.args[2], ctx, id, 4),
        ITEM = self:value_input(call.args[3], ctx, id, 10),
      })
      return id, id
    end
    if name == "if_else" then
      local id = self.builder:add("control_if_else", parent)
      local inputs = { CONDITION = self:bool_input(call.args[1], ctx, id) }
      local thenf = call.args[2]
      local elsef = call.args[3]
      if thenf and thenf.kind == "function" then
        local sub = self:sequence(thenf.proto.body or {}, ctx, id, { strip_yield = true })
        if sub then inputs.SUBSTACK = { 2, sub } end
      end
      if elsef and elsef.kind == "function" then
        local sub = self:sequence(elsef.proto.body or {}, ctx, id, { strip_yield = true })
        if sub then inputs.SUBSTACK2 = { 2, sub } end
      end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "repeat_" then
      local id = self.builder:add("control_repeat", parent)
      local inputs = { TIMES = self:value_input(call.args[1], ctx, id, 4) }
      local sub = self:sequence(callback_body(call.args[2], "repeat_ body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "forever" then
      local id = self.builder:add("control_forever", parent)
      local sub = self:sequence(callback_body(call.args[1], "forever body"), ctx, id, { strip_yield = true })
      if sub then self.builder:set_inputs(id, { SUBSTACK = { 2, sub } }) end
      return id, id
    end
    if name == "repeat_until" then
      local id = self.builder:add("control_repeat_until", parent)
      local inputs = { CONDITION = self:bool_input(condition_fn(call.args[1], "repeat_until condition"), ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "repeat_until body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "wait_until" then
      local id = self.builder:add("control_wait_until", parent)
      self.builder:set_inputs(id, { CONDITION = self:bool_input(condition_fn(call.args[1], "wait_until condition"), ctx, id) })
      return id, id
    end
    if name == "while_" then
      local id = self.builder:add("control_while", parent)
      local inputs = { CONDITION = self:bool_input(condition_fn(call.args[1], "while_ condition"), ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "while_ body"), ctx, id, { strip_yield = true })
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "for_each" then
      local var_name = const_str(call.args[1], self.env, "for_each variable")
      local l = self:list_from(call.args[2], ctx, parent)
      local v = ensure_var(ctx.target, var_name, "")
      local id = self.builder:add("control_for_each", parent, { fields = { VARIABLE = { v.name, v.id } } })
      local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { l.name, l.id } } })
      local inputs = { VALUE = { 3, len, { 4, "" } } }
      -- control_for_each binds its variable to the 1-based index; the helper
      -- iterates list items, so overwrite it with the current item each pass.
      local item = self.builder:add("data_itemoflist", id, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(item, { INDEX = { 3, { 12, v.name, v.id }, { 4, "" } } })
      local set = self.builder:add("data_setvariableto", id, { fields = { VARIABLE = { v.name, v.id } } })
      self.builder:set_inputs(set, { VALUE = { 3, item, { 10, "" } } })
      local sub = self:sequence(callback_body(call.args[3], "for_each body"), ctx, set, { strip_yield = true })
      if sub then self.builder:link(set, sub) end
      inputs.SUBSTACK = { 2, set }
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "if_" then
      local id = self.builder:add("control_if", parent)
      local inputs = { CONDITION = self:bool_input(call.args[1], ctx, id) }
      local sub = self:sequence(callback_body(call.args[2], "if_ body"), ctx, id)
      if sub then inputs.SUBSTACK = { 2, sub } end
      self.builder:set_inputs(id, inputs)
      return id, id
    end
    if name == "call" then
      local key = const_str(call.args[1], self.env, "procedure key")
      local proc = nil
      for _, p in ipairs(ctx.target.procedures) do if p.key == key then proc = p end end
      if not proc then fail(call, "unknown procedure '" .. key .. "'") end
      local node = { args = {} }
      for i = 2, #call.args do node.args[#node.args + 1] = call.args[i] end
      local ref = self:procedure_call(node, proc, ctx, parent)
      return ref.id, ref.id
    end
    if name == "show_variable" or name == "hide_variable" then
      local v = self:var_from_name(call.args[1], ctx, false)
      local opcode = name == "show_variable" and "data_showvariable" or "data_hidevariable"
      local id = self.builder:add(opcode, parent, { fields = { VARIABLE = { v.name, v.id } } })
      return id, id
    end
    if name == "stop_all" or name == "stop_this_script" or name == "stop_other_scripts" then
      local option = ({ stop_all = "all", stop_this_script = "this script", stop_other_scripts = "other scripts in sprite" })[name]
      local id = self.builder:add("control_stop", parent, { fields = { STOP_OPTION = { option, null } } })
      if option == "other scripts in sprite" then
        self.builder.blocks[id].mutation = { tagName = "mutation", children = array({}), hasnext = "true" }
      end
      return id, id
    end
    if name == "reset_timer" then
      local id = self.builder:add("sensing_resettimer", parent)
      return id, id
    end
    if name == "delete_clone" then
      local id = self.builder:add("control_delete_this_clone", parent)
      return id, id
    end
    fail(call, "unknown scratch statement '" .. name .. "'")
  end
  if fn.obj.name == "table" and fn.key.value == "remove" then
    local l = self:expr(call.args[1], ctx, parent)
    if not l or (l.kind ~= "listobj" and l.kind ~= "list") then fail(call, "table.remove expects a list") end
    local id = self.builder:add("data_deleteoflist", parent, { fields = { LIST = { l.name, l.id } } })
    if #call.args >= 2 then
      self.builder:set_inputs(id, { INDEX = self:value_input(call.args[2], ctx, id, 4) })
    else
      local len = self.builder:add("data_lengthoflist", id, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, { INDEX = { 3, len, { 4, "" } } })
    end
    return id, id
  end
  if fn.obj.name == "table" and fn.key.value == "insert" then
    local l = self:expr(call.args[1], ctx, parent)
    if not l or (l.kind ~= "listobj" and l.kind ~= "list") then fail(call, "table.insert expects a list") end
    if #call.args == 2 then
      local id = self.builder:add("data_addtolist", parent, { fields = { LIST = { l.name, l.id } } })
      self.builder:set_inputs(id, { ITEM = self:value_input(call.args[2], ctx, id, 10) })
      return id, id
    end
    local id = self.builder:add("data_insertatlist", parent, { fields = { LIST = { l.name, l.id } } })
    self.builder:set_inputs(id, {
      INDEX = self:value_input(call.args[2], ctx, id, 4),
      ITEM = self:value_input(call.args[3], ctx, id, 10),
    })
    return id, id
  end
  fail(call, "unsupported statement call")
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

-- ---------------------------------------------------------------------------
-- JSON project construction
-- ---------------------------------------------------------------------------

local function variable_map(target)
  local out = {}
  for _, v in ipairs(target.variables) do
    out[v.id] = array({ v.name, v.value == nil and "" or v.value })
  end
  return out
end

local function list_map(target)
  local out = {}
  for _, l in ipairs(target.lists) do
    out[l.id] = array({ l.name, array(l.items or {}) })
  end
  return out
end

-- Assets are content addressed: the file name is the md5 of the bytes plus the
-- format extension. Decompiled projects reference them under an owner folder, so
-- the archive entry (and the assetId) is the base name only.
local function asset_entry(name)
  local base = name:match("([^/\\]+)$") or name
  local ext = base:match("%.([%a%d]+)$") or ""
  local id = base:gsub("%.[^.]*$", "")
  return base, ext, id
end

local function costume_json(costume)
  local asset = costume.asset or (PLACEHOLDER_MD5 .. ".svg")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "svg"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "costume asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not costume.asset then
    add_asset(PLACEHOLDER_MD5 .. ".svg", PLACEHOLDER_SVG)
  else
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = io.open(path, "rb")
    if not f then fail(nil, "cannot read asset '" .. path .. "'") end
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  -- The runtime bounds drop to a centred 1x1 box when w/h are absent, while
  -- scratch-vm's headless bounds fall back to 8x8 around rotationCenter.  Emit
  -- the same 1x1 box so touching and edge bounce agree between the two.
  local w, h = costume.w, costume.h
  local cx, cy = costume.cx, costume.cy
  if w == nil or h == nil then
    w, h, cx, cy = 1, 1, 0.5, 0.5
  end
  return {
    name = costume.name, bitmapResolution = 1, dataFormat = ext,
    assetId = id, md5ext = base,
    rotationCenterX = cx or 0, rotationCenterY = cy or 0,
    w = w, h = h,
  }
end

local function sound_json(sound)
  local asset = sound.asset or (PLACEHOLDER_MD5 .. ".wav")
  local base, ext, id = asset_entry(asset)
  ext = ext ~= "" and ext or "wav"
  if #id ~= 32 or id:match("[^%x]") then
    fail(nil, "sound asset '" .. asset .. "' must be named by its md5 (32 hex digits) plus extension")
  end
  if not sound.asset then add_asset(PLACEHOLDER_MD5 .. ".wav", PLACEHOLDER_WAV)
  else
    local path = (assets_dir and (assets_dir .. "/" .. asset)) or asset
    local f = assert(io.open(path, "rb"))
    local data = f:read("*a"); f:close()
    add_asset(base, data)
  end
  return {
    name = sound.name, assetId = id, dataFormat = ext, md5ext = base,
    rate = sound.rate or 44100, sampleCount = sound.samples or 0,
  }
end

local function target_json(target, layer)
  local costumes = {}
  for _, c in ipairs(target.costumes) do costumes[#costumes + 1] = costume_json(c) end
  if #costumes == 0 then costumes[1] = costume_json({ name = "backdrop1" }) end
  local sounds = {}
  for _, s in ipairs(target.sounds) do sounds[#sounds + 1] = sound_json(s) end
  local out = {
    isStage = target.is_stage, name = target.name,
    variables = variable_map(target), lists = list_map(target), broadcasts = {},
    blocks = target.blocks or {}, comments = {}, currentCostume = target.current_costume or 0,
    costumes = array(costumes), sounds = array(sounds), volume = 100,
    layerOrder = layer,
  }
  if target.is_stage then
    out.tempo = 60; out.videoTransparency = 50; out.videoState = "off"
    out.textToSpeechLanguage = null
    local b = {}
    for name, id in pairs(project.broadcast_ids or {}) do b[id] = name end
    out.broadcasts = b
  else
    out.visible = target.visible and true or false
    out.x = target.x + 0.0; out.y = target.y + 0.0
    out.size = target.size + 0.0; out.direction = target.direction + 0.0
    out.draggable = false
    out.rotationStyle = target.rotation_style or "all around"
  end
  return out
end

local function project_json()
  local targets = { target_json(project.stage, 0) }
  for i, t in ipairs(project.sprites) do targets[#targets + 1] = target_json(t, t.layer_order or i) end
  local extensions = {}
  local function scan(blocks)
    for _, b in pairs(blocks) do
      if type(b) == "table" and b.opcode and b.opcode:match("^pen_") then extensions[1] = "pen" end
    end
  end
  for _, t in ipairs(targets) do scan(t.blocks) end
  return {
    targets = array(targets), monitors = array({}), extensions = array(extensions),
    meta = { semver = "3.0.0", vm = "0.2.0", agent = "s2l-lua-to-sb3" },
  }
end

-- ---------------------------------------------------------------------------
-- Store-only ZIP writer
-- ---------------------------------------------------------------------------

local CRC_TABLE = nil
local function crc32(s)
  if not CRC_TABLE then
    CRC_TABLE = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if c % 2 == 1 then c = ((c // 2) ~ 0xedb88320) & 0xffffffff
        else c = math.floor(c / 2) end
      end
      CRC_TABLE[i] = c
    end
  end
  local c = 0xffffffff
  for i = 1, #s do
    local b = s:byte(i)
    c = CRC_TABLE[(c ~ b) & 0xff] ~ (c // 256)
    c = c & 0xffffffff
  end
  return (c ~ 0xffffffff) & 0xffffffff
end

local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
local function u32(n)
  n = n % 4294967296
  return string.char(n % 256, math.floor(n / 256) % 256,
    math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function write_sb3(path, text, assets)
  s2l_write_sb3(path, text, assets)
end

-- ---------------------------------------------------------------------------
-- Main
-- ---------------------------------------------------------------------------

local ast = s2l_parse(input_path)
parse_project(ast)

-- Attach body parameter names to procedure ASTs so positional parameters can
-- be bound under their source names.
local function scan_functions(node, procs)
  if type(node) ~= "table" then return end
  if node.kind == "function" and node.proto then
    local body = node.proto.body or {}
    -- Names are not exported for proto parameters; rely on spec parameter order.
  end
  for _, v in pairs(node) do scan_functions(v, procs) end
end

local compiler = Compiler.new()
compiler:compile_target(project.stage)
for _, target in ipairs(project.sprites) do
  compiler:compile_target(target)
end

local p = project_json()
local text = json.encode(p, true)
write_sb3(output_path, text, project.assets)

if want_stats then
  local blocks = 0
  local vars, lists, procs, scripts = 0, 0, 0, 0
  for _, t in ipairs(p.targets) do
    for _ in pairs(t.blocks) do blocks = blocks + 1 end
    for _ in pairs(t.variables) do vars = vars + 1 end
    for _ in pairs(t.lists) do lists = lists + 1 end
  end
  for _, t in ipairs({ project.stage, table.unpack(project.sprites) }) do
    procs = procs + #t.procedures
    scripts = scripts + #t.scripts
  end
  print(json.encode({
    targets = #p.targets, blocks = blocks, assets = #project.assets,
    variables = vars, lists = lists, procedures = procs, scripts = scripts,
  }, true))
else
  print(output_path)
end
