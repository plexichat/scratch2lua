-- Run a native-Lua Scratch project directly under the Lua stdlib runtime.
--
--   lua tests/lua_to_sb3/run_project.lua PROJECT.lua
--
-- Environment:
--   S2L_FRAMES  number of frames to run (default: until all threads finish)
--   S2L_SEED    deterministic PRNG seed
--   S2L_TRACE   "1" prints one JSON trace line per frame
--   S2L_INPUTS  optional Lua file returning frame -> input table

local script = arg[0] or "tests/lua_to_sb3/run_project.lua"
local dir = script:match("^(.*)[/\\][^/\\]*$") or "."
local root = dir .. "/../.."
package.path = root .. "/stdlib/?.lua;" .. root .. "/stdlib/?/init.lua;" .. package.path

local scratch = require("scratch")
local project_path = arg[1] or os.getenv("S2L_PROJECT")
if not project_path then
  io.stderr:write("usage: lua run_project.lua PROJECT.lua\n")
  os.exit(2)
end

-- Idiomatic projects use plain tables, plain functions and bare variable
-- names. The compiler lowers that surface to Scratch blocks; here we
-- normalize the same surface into the canonical scratch.project form so the
-- Lua runtime can run the project directly. Canonical scratch.project{...}
-- files pass through untouched.
local function normalize_costume_list(list)
  local result = {}
  for i, item in ipairs(list or {}) do
    if type(item) == "string" then
      result[i] = { name = item }
    else
      result[i] = item
    end
  end
  return result
end

local function normalize_script_list(list)
  local result = {}
  for i, item in ipairs(list or {}) do
    if type(item) == "function" then
      result[i] = scratch.when_green_flag(item)
    elseif type(item) == "table" and item.when ~= nil then
      local run = item.run
      if type(run) ~= "function" then
        error("script " .. i .. ": event table needs a run function", 0)
      end
      local when = item.when
      if when == "green_flag" then
        result[i] = scratch.when_green_flag(run)
      elseif when == "key_pressed" then
        result[i] = scratch.when_key_pressed(item.key, run)
      elseif when == "clicked" then
        result[i] = scratch.when_this_sprite_clicked(run)
      elseif when == "stage_clicked" then
        result[i] = scratch.when_stage_clicked(run)
      elseif when == "broadcast" then
        result[i] = scratch.when_broadcast(item.message, run)
      elseif when == "backdrop_switches_to" then
        result[i] = scratch.when_backdrop_switches_to(item.name, run)
      elseif when == "greater_than" then
        result[i] = scratch.when_greater_than(item.what, item.value, run)
      elseif when == "touching" then
        result[i] = scratch.when_touching(item.object, run)
      elseif when == "clone" then
        result[i] = scratch.when_cloned(run)
      else
        error("script " .. i .. ": unknown event when='" .. tostring(when) .. "'", 0)
      end
    elseif type(item) == "table" and item.kind ~= nil then
      result[i] = item
    else
      error("script " .. i .. ": expected a function or event table", 0)
    end
  end
  return result
end

-- Plain-function procedures receive the target as their first parameter.
-- The runtime calls body(target, ...) positionally, so a fixed parameter
-- list lets any arity up to the limit pass through unchanged.
local PROCEDURE_ARITY = 16

local function normalize_procedure_list(map)
  local result = {}
  for key, spec in pairs(map or {}) do
    if type(spec) == "function" then
      local params = {}
      local parts = { tostring(key) }
      for i = 1, PROCEDURE_ARITY do
        params[i] = { name = "p" .. i, type = "number", default = "" }
        parts[i + 1] = "%s"
      end
      result[key] = {
        proccode = table.concat(parts, " "),
        params = params,
        warp = false,
        body = spec,
      }
    elseif type(spec) == "table" then
      result[key] = spec
    else
      error("procedure '" .. tostring(key) .. "' must be a function or table", 0)
    end
  end
  return result
end

local function normalize_target_spec(spec)
  local result = {}
  for key, value in pairs(spec or {}) do
    if key == "costumes" or key == "sounds" then
      result[key] = normalize_costume_list(value)
    elseif key == "scripts" then
      result.scripts = normalize_script_list(value)
    elseif key == "procedures" then
      result.procedures = normalize_procedure_list(value)
    else
      result[key] = value
    end
  end
  return result
end

local function normalize_project_spec(spec)
  local result = {}
  for key, value in pairs(spec) do
    if key == "stage" then
      result.stage = normalize_target_spec(value)
    elseif key == "sprites" then
      local sprites = {}
      for i, sprite in ipairs(value) do
        sprites[i] = normalize_target_spec(sprite)
      end
      result.sprites = sprites
    else
      result[key] = value
    end
  end
  return result
end

local function current_target()
  local ok, target = pcall(scratch.self)
  if ok then return target end
  return nil
end

local function lookup_global(key)
  if key == "scratch" then return scratch end
  if key == "stage" then return scratch.stage end
  local target = current_target()
  if target ~= nil then
    local vars = target.vars
    if vars ~= nil and vars[key] ~= nil then return vars[key] end
  end
  local stage = scratch.stage
  if stage ~= nil then
    local vars = stage.vars
    if vars ~= nil and vars[key] ~= nil then return vars[key] end
  end
  if target ~= nil then
    local lists = target.lists
    if lists ~= nil and lists[key] ~= nil then return lists[key] end
  end
  if stage ~= nil then
    local lists = stage.lists
    if lists ~= nil and lists[key] ~= nil then return lists[key] end
  end
  return rawget(_G, key)
end

local function assign_global(key, value)
  local target = current_target()
  if target ~= nil then
    local vars = target.vars
    if vars ~= nil and vars[key] ~= nil then vars[key] = value; return end
  end
  local stage = scratch.stage
  if stage ~= nil then
    local vars = stage.vars
    if vars ~= nil and vars[key] ~= nil then vars[key] = value; return end
  end
  if target ~= nil then
    local lists = target.lists
    if lists ~= nil and lists[key] ~= nil then lists[key] = value; return end
  end
  if stage ~= nil then
    local lists = stage.lists
    if lists ~= nil and lists[key] ~= nil then lists[key] = value; return end
  end
  rawset(_G, key, value)
end

local env = setmetatable({}, {
  __index = function(_, key) return lookup_global(key) end,
  __newindex = function(_, key, value) assign_global(key, value) end,
})

local TARGET_PROPERTY_KEYS = {
  x = true, y = true, direction = true, size = true, visible = true,
  volume = true, costume_number = true, costume_name = true,
  backdrop_number = true, backdrop_name = true,
}

local function proxy_index(proxy, key)
  local object = rawget(proxy, "__object")
  if type(key) == "number" then return rawget(object, key) end
  if key == "vars" or key == "lists" or key == "n" or key == "s" or key == "name" then
    return object[key]
  end
  if TARGET_PROPERTY_KEYS[key] then return object[key] end
  local vars = object.vars
  if vars ~= nil and vars[key] ~= nil then return vars[key] end
  local lists = object.lists
  if lists ~= nil and lists[key] ~= nil then return lists[key] end
  local value = object[key]
  if type(value) == "function" then
    return function(_, ...) return value(object, ...) end
  end
  if key == "broadcast" then
    return function(_, message) return scratch.broadcast(message) end
  end
  if key == "broadcast_and_wait" then
    return function(_, message) return scratch.broadcast_and_wait(message) end
  end
  if key == "wait" then
    return function(_, seconds) return scratch.wait(seconds) end
  end
  if key == "go_to" or key == "goto" then
    local goto_fn = object.goto_
    return function(_, target) return goto_fn(object, target) end
  end
  return nil
end

local function proxy_newindex(proxy, key, value)
  local object = rawget(proxy, "__object")
  if type(key) == "number" then rawset(object, key, value); return end
  if TARGET_PROPERTY_KEYS[key] then object[key] = value; return end
  local vars = object.vars
  if vars ~= nil and vars[key] ~= nil then vars[key] = value; return end
  local lists = object.lists
  if lists ~= nil and lists[key] ~= nil then lists[key] = value; return end
  object[key] = value
end

local PROXY_MT = { __index = proxy_index, __newindex = proxy_newindex }
local proxies = setmetatable({}, { __mode = "k" })

local function target_proxy(object)
  local proxy = proxies[object]
  if proxy == nil then
    proxy = setmetatable({ __object = object }, PROXY_MT)
    proxies[object] = proxy
  end
  return proxy
end

local function wrap_fn(fn)
  return function(object, ...)
    return fn(target_proxy(object), ...)
  end
end

local function wrap_project(project)
  local function wrap_target(target)
    for _, script in ipairs(target.scripts) do
      script.fn = wrap_fn(script.fn)
    end
    for _, procedure in pairs(target.procedures) do
      procedure.body = wrap_fn(procedure.body)
    end
  end
  wrap_target(project.stage)
  for _, sprite in ipairs(project.sprites) do wrap_target(sprite) end
end

local function install_math_random(project)
  local original = math.random
  math.random = function(a, b)
    if a == nil then
      local runtime = project._rt
      if runtime == nil then return original() end
      runtime.rng_state = (1664525 * runtime.rng_state + 1013904223) % 4294967296
      return runtime.rng_state / 4294967296
    end
    if b == nil then return scratch.random(1, a) end
    return scratch.random(a, b)
  end
end

local chunk, load_err = loadfile(project_path, "t", env)
if not chunk then
  io.stderr:write("run_project: " .. tostring(load_err) .. "\n")
  os.exit(1)
end
local project = chunk()
if type(project) ~= "table" then
  io.stderr:write("run_project: project file must return a table\n")
  os.exit(1)
end
if not project._scratch_project then
  project = scratch.project(normalize_project_spec(project))
  wrap_project(project)
  install_math_random(project)
end

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"
local opts = { frames = frames, seed = seed, trace = trace }

local inputs_path = os.getenv("S2L_INPUTS")
if inputs_path and inputs_path ~= "" then
  local input_table = dofile(inputs_path)
  if type(input_table) == "table" then
    if type(input_table.frames) == "table" then
      local frames = input_table.frames
      opts.inputs = function(frame) return frames[frame] or {} end
      if type(input_table.answers) == "table" then
        opts.answers = input_table.answers
      end
    else
      opts.inputs = function(frame) return input_table[frame] or {} end
    end
  end
end

scratch.run(project, opts)
